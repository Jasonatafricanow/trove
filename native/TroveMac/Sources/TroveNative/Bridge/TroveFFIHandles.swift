import CTroveFFI
import Foundation

// MARK: - Shared C-ABI Codec & Typed Dual-Key JSON Helpers

enum FFIJSON {
    @inline(__always)
    static func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let s, !s.isEmpty else { return body(nil) }
        return s.withCString { body($0) }
    }

    static func encode(_ obj: Any, context: String) -> String? {
        do {
            let data = try JSONSerialization.data(withJSONObject: obj)
            return String(data: data, encoding: .utf8)
        } catch {
            fputs("[TroveBridge] JSON encode failed (\(context)): \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    @inline(__always)
    static func takeString(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { trove_string_free(raw) }
        return String(cString: raw)
    }

    static func decodeDict(_ raw: UnsafeMutablePointer<CChar>?) -> [String: Any]? {
        guard let str = takeString(raw), let data = str.data(using: .utf8) else { return nil }
        do {
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            fputs("[TroveBridge] JSON decode failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    static func decodeArray(_ raw: UnsafeMutablePointer<CChar>?) -> [[String: Any]]? {
        guard let str = takeString(raw), let data = str.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    /// Iterates slices inside a Rust-owned `TroveIdBlob`, guaranteeing `trove_id_blob_free`.
    static func mapIdBlob<T>(
        _ blobPtr: UnsafeMutablePointer<TroveIdBlob>?,
        emptyFallbackCount: Int = 0,
        emptyValue: () -> T,
        transform: (UnsafeBufferPointer<UInt8>) -> T
    ) -> [T] {
        guard let blobPtr else {
            return emptyFallbackCount > 0 ? (0..<emptyFallbackCount).map { _ in emptyValue() } : []
        }
        defer { trove_id_blob_free(blobPtr) }
        let blob = blobPtr.pointee
        let cnt = Int(blob.count)
        guard cnt > 0, let offs = blob.offsets else {
            return emptyFallbackCount > 0 ? (0..<emptyFallbackCount).map { _ in emptyValue() } : []
        }
        let data = blob.data
        var out: [T] = []
        out.reserveCapacity(cnt)
        for i in 0..<cnt {
            let s = Int(offs[i])
            let e = Int(offs[i + 1])
            if e > s, let data {
                out.append(transform(UnsafeBufferPointer(start: data.advanced(by: s), count: e - s)))
            } else {
                out.append(emptyValue())
            }
        }
        return out
    }

    @inline(__always) static func isSuccess(_ res: [String: Any]?) -> Bool {
        (res?["status"] as? String) == "success"
    }

    @inline(__always) static func unwrapData(_ dict: [String: Any]) -> [String: Any] {
        (dict["data"] as? [String: Any]) ?? dict
    }

    static func str(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String { return s }
        }
        return nil
    }

    static func nonEmptyStr(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String, !s.isEmpty { return s }
        }
        return nil
    }

    static func trimmedStr(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func bool(_ d: [String: Any], _ keys: String...) -> Bool? {
        for k in keys {
            if let b = d[k] as? Bool { return b }
        }
        return nil
    }

    static func looseBool(_ d: [String: Any], _ keys: String...) -> Bool? {
        for k in keys {
            if let b = d[k] as? Bool { return b }
            if let n = d[k] as? NSNumber { return n.intValue != 0 }
        }
        return nil
    }

    static func looseInt(_ d: [String: Any], _ keys: String...) -> Int? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.intValue }
            if let s = d[k] as? String, let v = Int(s) { return v }
        }
        return nil
    }

    static func looseDouble(_ d: [String: Any], _ keys: String...) -> Double? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.doubleValue }
            if let s = d[k] as? String, let v = Double(s) { return v }
        }
        return nil
    }

    static func num(_ d: [String: Any], _ keys: String...) -> NSNumber? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n }
        }
        return nil
    }

    static func int(_ d: [String: Any], _ keys: String...) -> Int? {
        for k in keys {
            if let i = d[k] as? Int { return i }
            if let n = d[k] as? NSNumber { return n.intValue }
        }
        return nil
    }

    static func int64(_ d: [String: Any], _ keys: String...) -> Int64? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.int64Value }
        }
        return nil
    }

    static func uint64(_ d: [String: Any], _ keys: String...) -> UInt64? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint64Value }
        }
        return nil
    }

    static func uint32(_ d: [String: Any], _ keys: String...) -> UInt32? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint32Value }
        }
        return nil
    }

    static func uint8(_ d: [String: Any], _ keys: String...) -> UInt8? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint8Value }
        }
        return nil
    }

    static func float(_ d: [String: Any], _ keys: String...) -> Float? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.floatValue }
        }
        return nil
    }

    static func double(_ d: [String: Any], _ keys: String...) -> Double? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.doubleValue }
        }
        return nil
    }

    static func strArray(_ d: [String: Any], _ keys: String...) -> [String]? {
        for k in keys {
            if let arr = d[k] as? [String] { return arr }
            if let arr = d[k] as? [Any] { return arr.compactMap { $0 as? String } }
        }
        return nil
    }

    static func dictArray(_ d: [String: Any], _ keys: String...) -> [[String: Any]]? {
        for k in keys {
            if let arr = d[k] as? [[String: Any]] { return arr }
        }
        return nil
    }

    static func dict(_ d: [String: Any], _ keys: String...) -> [String: Any]? {
        for k in keys {
            if let sub = d[k] as? [String: Any] { return sub }
        }
        return nil
    }

    static func numArray(_ d: [String: Any], _ keys: String...) -> [NSNumber]? {
        for k in keys {
            if let arr = d[k] as? [NSNumber] { return arr }
        }
        return nil
    }
}

// MARK: - Query Handle & Result Types

final class TroveQueryHandle: @unchecked Sendable {
    let ptr: OpaquePointer

    init(ptr: OpaquePointer) {
        self.ptr = ptr
    }

    deinit {
        trove_query_free(ptr)
    }

    var total: Int { Int(trove_query_total(ptr)) }
    var totalBytes: UInt64 { trove_query_total_bytes(ptr) }

    func itemIdx(at pos: Int) -> UInt32? {
        guard pos >= 0 else { return nil }
        let v = trove_query_item_idx(ptr, pos)
        return v == UInt32.max ? nil : v
    }

    func pos(for itemIdx: UInt32) -> Int? {
        let p = trove_query_pos_for_item(ptr, itemIdx)
        return p == UInt32.max ? nil : Int(p)
    }
}

struct ColorSimilarHit: Sendable, Identifiable {
    let idx: UInt32
    let id: String
    let distSq: Double
}

struct TroveLastError: Sendable, Equatable {
    let code: String
    let message: String
    let detail: String?

    var displayText: String {
        if let detail, !detail.isEmpty, !message.contains(detail) {
            return "\(message)（\(detail)）"
        }
        return message
    }
}

struct LibraryRevDelta: Sendable, Equatable {
    let rev: UInt64
    let sinceRev: UInt64
    let fullReset: Bool
    let changedUids: [UInt64]
    let changedIndices: [UInt32]
}

struct TroveVecStats: Sendable, Equatable {
    let dim: Int
    let totalSlots: Int
    let aliveCount: Int
    let tombstones: Int
    let walPending: Int
    let binaryBytes: Int
    let mmapBytes: Int
}

struct TroveVecSearchHit: Sendable, Equatable {
    let itemUid: UInt64
    let score: Float
    let cosine: Float?
    let vecRank: Int?
    let ftsRank: Int?
}

struct TroveVecNearDuplicateGroup: Sendable, Equatable {
    let uids: [UInt64]
    let avgScore: Float
    let minScore: Float
}

struct TroveVecRecipeTerm: Sendable, Equatable, Hashable {
    let itemUid: UInt64
    let weight: Float

    init(itemUid: UInt64, weight: Float = 1.0) {
        self.itemUid = itemUid
        self.weight = weight
    }
}

struct TroveVecRecipeSearchResult: Sendable, Equatable {
    let hits: [TroveVecSearchHit]
    let missingUids: [UInt64]
}

struct TroveVecCluster: Sendable, Equatable {
    let uids: [UInt64]
    let centroidUid: UInt64
    let avgScore: Float
}

struct TroveVecClusterResult: Sendable, Equatable {
    let clusters: [TroveVecCluster]
    let unclusteredUids: [UInt64]
}

// MARK: - v0.9.5 Card Meta Slab Bits 7..=10 (Sparse RAM-Only, Zero SQLite I/O)

extension CardMetaSlabMask {
    static let quality: UInt32       = 1 << 7  // 0x080: qual {ae, sh, bl, ec, ut}
    static let aiEnrichment: UInt32  = 1 << 8  // 0x100: ai {st, lt, md, cap}
    static let revLinks: UInt32      = 1 << 9  // 0x200: rev, lnk
    static let c2pa: UInt32          = 1 << 10 // 0x400: c2pa {src, iss}
    /// Sparse RAM-only bitmask covering v0.9.5 bits 7..=10 (`0x780`).
    static let sparseRAMMask: UInt32 = quality | aiEnrichment | revLinks | c2pa
    /// Full v0.9.5 card-meta slab mask covering bits 0..=10 (`0x7FF`).
    static let allV095: UInt32       = all | sparseRAMMask
}

enum C2PADigitalSourceType: String, CaseIterable, Codable, Hashable, Sendable {
    case camera = "camera"
    case aiGenerated = "ai_generated"
    case edited = "edited"
    case unknown = "unknown"

    init(wireString: String) {
        switch wireString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "camera": self = .camera
        case "ai_generated", "aigenerated": self = .aiGenerated
        case "edited": self = .edited
        default: self = .unknown
        }
    }
}

struct WallCardQualityMeta: Equatable, Hashable, Sendable {
    let aestheticScore: Float?
    let sharpScore: Float?
    let blurScore: Float?
    let eyesClosed: Bool?
    let isUtility: Bool?

    var isEmpty: Bool {
        aestheticScore == nil && sharpScore == nil && blurScore == nil
            && eyesClosed == nil && isUtility == nil
    }

    static func parse(dict: [String: Any]) -> WallCardQualityMeta? {
        let meta = WallCardQualityMeta(
            aestheticScore: FFIJSON.float(dict, "ae", "aestheticScore", "aesthetic_score"),
            sharpScore: FFIJSON.float(dict, "sh", "sharpScore", "sharp_score"),
            blurScore: FFIJSON.float(dict, "bl", "blurScore", "blur_score"),
            eyesClosed: FFIJSON.looseBool(dict, "ec", "eyesClosed", "eyes_closed"),
            isUtility: FFIJSON.looseBool(dict, "ut", "isUtility", "is_utility")
        )
        return meta.isEmpty ? nil : meta
    }
}

struct WallCardAIEnrichmentMeta: Equatable, Hashable, Sendable {
    let style: String?
    let lighting: String?
    let mood: String?
    let caption: String?

    var isEmpty: Bool {
        style == nil && lighting == nil && mood == nil && caption == nil
    }

    static func parse(dict: [String: Any]) -> WallCardAIEnrichmentMeta? {
        let meta = WallCardAIEnrichmentMeta(
            style: FFIJSON.nonEmptyStr(dict, "st", "style"),
            lighting: FFIJSON.nonEmptyStr(dict, "lt", "lighting"),
            mood: FFIJSON.nonEmptyStr(dict, "md", "mood"),
            caption: FFIJSON.nonEmptyStr(dict, "cap", "caption")
        )
        return meta.isEmpty ? nil : meta
    }
}

struct WallCardC2PASummary: Equatable, Hashable, Sendable {
    let digitalSourceType: C2PADigitalSourceType
    let issuer: String?

    static func parse(dict: [String: Any]) -> WallCardC2PASummary? {
        guard let rawSrc = FFIJSON.nonEmptyStr(dict, "src", "digitalSourceType", "digital_source_type") else {
            return nil
        }
        return WallCardC2PASummary(
            digitalSourceType: C2PADigitalSourceType(wireString: rawSrc),
            issuer: FFIJSON.nonEmptyStr(dict, "iss", "issuer")
        )
    }
}

/// Decoded v0.9.5 sparse RAM card metadata (bits 7..=10) returned by `trove_items_card_meta_slab`.
struct WallCardExtendedMeta: Equatable, Hashable, Sendable {
    let quality: WallCardQualityMeta?
    let aiEnrichment: WallCardAIEnrichmentMeta?
    let revisionCount: UInt16?
    let linkCount: UInt16?
    let c2pa: WallCardC2PASummary?

    var isEmpty: Bool {
        quality == nil && aiEnrichment == nil && revisionCount == nil
            && linkCount == nil && c2pa == nil
    }

    static func parse(dict obj: [String: Any]) -> WallCardExtendedMeta? {
        let qual = FFIJSON.dict(obj, "qual", "quality").flatMap(WallCardQualityMeta.parse(dict:))
        let ai = FFIJSON.dict(obj, "ai", "aiEnrichment", "ai_enrichment").flatMap(WallCardAIEnrichmentMeta.parse(dict:))
        let rev: UInt16? = FFIJSON.int(obj, "rev", "revisionCount", "revision_count").flatMap { v in
            v > 0 ? UInt16(clamping: v) : nil
        }
        let lnk: UInt16? = FFIJSON.int(obj, "lnk", "linkCount", "link_count").flatMap { v in
            v > 0 ? UInt16(clamping: v) : nil
        }
        let c2pa = FFIJSON.dict(obj, "c2pa").flatMap(WallCardC2PASummary.parse(dict:))
        let meta = WallCardExtendedMeta(
            quality: qual,
            aiEnrichment: ai,
            revisionCount: rev,
            linkCount: lnk,
            c2pa: c2pa
        )
        return meta.isEmpty ? nil : meta
    }

    static func parse(jsonData: Data) -> WallCardExtendedMeta? {
        guard !jsonData.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              !obj.isEmpty
        else { return nil }
        return parse(dict: obj)
    }
}

/// Combined bits 0..=6 (`WallCardMeta`) and bits 7..=10 (`WallCardExtendedMeta`) slab entry.
struct WallCardSlabEntry: Equatable, Sendable {
    let base: WallCardMeta?
    let extended: WallCardExtendedMeta?
}

/// O(1) bounded viewport cache for v0.9.5 sparse RAM extended card metadata (bits 7..=10).
final class BoundedWallCardExtendedMetaCache: @unchecked Sendable {
    private let lock = NSLock()
    private let lru: BoundedLRUCache<UInt32, WallCardExtendedMeta?>
    private var boundRev: UInt64 = 0

    init(maxEntries: Int = 4096) {
        self.lru = BoundedLRUCache(maxCount: max(64, maxEntries))
    }

    func resetIfNeeded(rev: UInt64) {
        lock.withLock { ensureRevLocked(rev) }
    }

    func clear() {
        lock.withLock {
            boundRev = 0
            lru.removeAll(keepingCapacity: false)
        }
    }

    func lookup(_ itemIdx: UInt32, rev: UInt64) -> WallCardExtendedMeta?? {
        lock.withLock {
            guard boundRev == rev else { return nil }
            return lru.get(itemIdx)
        }
    }

    func collectMissing(from candidates: [UInt32], rev: UInt64, into missingOut: inout [UInt32]) {
        lock.withLock {
            ensureRevLocked(rev)
            for idx in candidates where !lru.contains(idx) {
                missingOut.append(idx)
            }
        }
    }

    func withReadAccess<R>(rev: UInt64, _ body: ((UInt32) -> WallCardExtendedMeta?) -> R) -> R {
        lock.withLock {
            guard boundRev == rev else { return body { _ in nil } }
            return body { idx in lru.peek(idx) ?? nil }
        }
    }

    func storeBatch(indices: [UInt32], values: [WallCardExtendedMeta?], rev: UInt64) {
        lock.withLock {
            ensureRevLocked(rev)
            let n = min(indices.count, values.count)
            for i in 0..<n {
                lru.set(indices[i], value: values[i])
            }
        }
    }

    private func ensureRevLocked(_ rev: UInt64) {
        if boundRev != rev {
            boundRev = rev
            lru.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - v0.9.5 Strongly-Typed Workflow DTOs

struct AssetQualityUpsertInput: Equatable, Hashable, Sendable {
    let assetId: String
    let aestheticScore: Float?
    let isUtility: Bool?
    let blurScore: Float?
    let eyesClosed: Bool?
    let sharpScore: Float?

    init(
        assetId: String,
        aestheticScore: Float? = nil,
        isUtility: Bool? = nil,
        blurScore: Float? = nil,
        eyesClosed: Bool? = nil,
        sharpScore: Float? = nil
    ) {
        self.assetId = assetId
        self.aestheticScore = aestheticScore
        self.isUtility = isUtility
        self.blurScore = blurScore
        self.eyesClosed = eyesClosed
        self.sharpScore = sharpScore
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["assetId": assetId]
        if let aestheticScore, aestheticScore.isFinite { obj["aestheticScore"] = Double(aestheticScore) }
        if let isUtility { obj["isUtility"] = isUtility }
        if let blurScore, blurScore.isFinite { obj["blurScore"] = Double(blurScore) }
        if let eyesClosed { obj["eyesClosed"] = eyesClosed }
        if let sharpScore, sharpScore.isFinite { obj["sharpScore"] = Double(sharpScore) }
        return obj
    }
}

struct AssetAIEnrichmentUpsertInput: Equatable, Hashable, Sendable {
    let assetId: String
    let caption: String?
    let style: String?
    let lighting: String?
    let mood: String?
    let shadowTags: [String]?
    let modelId: String?

    init(
        assetId: String,
        caption: String? = nil,
        style: String? = nil,
        lighting: String? = nil,
        mood: String? = nil,
        shadowTags: [String]? = nil,
        modelId: String? = nil
    ) {
        self.assetId = assetId
        self.caption = caption
        self.style = style
        self.lighting = lighting
        self.mood = mood
        self.shadowTags = shadowTags
        self.modelId = modelId
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["assetId": assetId]
        if let caption { obj["caption"] = caption }
        if let style { obj["style"] = style }
        if let lighting { obj["lighting"] = lighting }
        if let mood { obj["mood"] = mood }
        if let shadowTags { obj["shadowTags"] = shadowTags }
        if let modelId, !modelId.isEmpty { obj["modelId"] = modelId }
        return obj
    }
}

enum AssetTextSourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case transcript = "transcript"
    case subtitle = "subtitle"
    case docPage = "doc_page"
    case body = "body"
    case code = "code"
    case webText = "web_text"
}

struct AssetTextChunkInput: Equatable, Hashable, Sendable {
    let chunkIndex: Int64
    let tsStartSec: Double?
    let tsEndSec: Double?
    let text: String

    init(
        chunkIndex: Int64,
        tsStartSec: Double? = nil,
        tsEndSec: Double? = nil,
        text: String
    ) {
        self.chunkIndex = chunkIndex
        self.tsStartSec = tsStartSec
        self.tsEndSec = tsEndSec
        self.text = text
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "chunkIndex": chunkIndex,
            "text": text,
        ]
        if let tsStartSec, tsStartSec.isFinite { obj["tsStartSec"] = tsStartSec }
        if let tsEndSec, tsEndSec.isFinite { obj["tsEndSec"] = tsEndSec }
        return obj
    }
}

struct AIGCLinksReconcileResult: Equatable, Sendable {
    let created: Int
    let skipped: Int
}

struct StoredVideoKeyframe: Equatable, Hashable, Sendable {
    let frameIdx: Int
    let tsSec: Double
    let thumbRelPath: String?
    let extraJson: String?
}

struct AssetC2PAInfo: Equatable, Hashable, Sendable {
    let assetId: String
    let hasC2PA: Bool
    let issuer: String?
    let digitalSourceType: C2PADigitalSourceType?
    let claimGenerator: String?
    let actions: [String]
    let signedAt: String?
    let verifiedChain: Bool
}

enum AssetRevisionSource: String, CaseIterable, Codable, Hashable, Sendable {
    case manual = "manual"
    case externalEdit = "external_edit"
    case preRestore = "pre_restore"

    init(wireString: String) {
        switch wireString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "external_edit", "externaledit": self = .externalEdit
        case "pre_restore", "prerestore": self = .preRestore
        default: self = .manual
        }
    }
}

struct AssetRevisionRecord: Identifiable, Equatable, Hashable, Sendable {
    let memberId: String
    let revNum: Int64
    let label: String
    let relPath: String
    let sizeBytes: Int64
    let sha256Hex: String?
    let createdAtMs: Int64
    let source: AssetRevisionSource

    var id: String { memberId }
}

struct AssetRevisionCreateResult: Equatable, Sendable {
    let memberId: String
    let revNum: Int64
    let relPath: String
    let sizeBytes: Int64
    let sha256Hex: String?
}

struct AssetRevisionRestoreResult: Equatable, Sendable {
    let restoredMemberId: String
    let backupMemberId: String?
}

struct AssetRevisionDeleteResult: Equatable, Sendable {
    let deletedMemberId: String
}

struct WorkspaceScenePreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var icon: String
    var lens: String
    var layoutMode: String
    var sort: String
    var groupBy: String
    var showSidebar: Bool
    var showInspector: Bool
    var cardMetaMode: String
    var builtIn: Bool
    var updatedAtMs: Int64

    init(
        id: String,
        name: String,
        icon: String = "square.grid.2x2",
        lens: String = "all",
        layoutMode: String = "masonry",
        sort: String = "btime_desc",
        groupBy: String = "none",
        showSidebar: Bool = true,
        showInspector: Bool = true,
        cardMetaMode: String = "standard",
        builtIn: Bool = false,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.lens = lens
        self.layoutMode = layoutMode
        self.sort = sort
        self.groupBy = groupBy
        self.showSidebar = showSidebar
        self.showInspector = showInspector
        self.cardMetaMode = cardMetaMode
        self.builtIn = builtIn
        self.updatedAtMs = updatedAtMs
    }

    init?(dict: [String: Any], fallbackId: String? = nil) {
        guard let pid = FFIJSON.nonEmptyStr(dict, "id") ?? fallbackId, !pid.isEmpty else {
            return nil
        }
        self.id = pid
        self.name = FFIJSON.nonEmptyStr(dict, "name") ?? pid
        self.icon = FFIJSON.nonEmptyStr(dict, "icon") ?? "square.grid.2x2"
        self.lens = FFIJSON.nonEmptyStr(dict, "lens") ?? "all"
        self.layoutMode = FFIJSON.nonEmptyStr(dict, "layoutMode", "layout_mode") ?? "masonry"
        self.sort = FFIJSON.nonEmptyStr(dict, "sort") ?? "btime_desc"
        self.groupBy = FFIJSON.nonEmptyStr(dict, "groupBy", "group_by") ?? "none"
        self.showSidebar = FFIJSON.looseBool(dict, "showSidebar", "show_sidebar") ?? true
        self.showInspector = FFIJSON.looseBool(dict, "showInspector", "show_inspector") ?? true
        self.cardMetaMode = FFIJSON.nonEmptyStr(dict, "cardMetaMode", "card_meta_mode") ?? "standard"
        self.builtIn = FFIJSON.looseBool(dict, "builtIn", "built_in") ?? false
        self.updatedAtMs = FFIJSON.int64(dict, "updatedAtMs", "updated_at_ms") ?? 0
    }

    func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "name": name,
            "icon": icon,
            "lens": lens,
            "layoutMode": layoutMode,
            "sort": sort,
            "groupBy": groupBy,
            "showSidebar": showSidebar,
            "showInspector": showInspector,
            "cardMetaMode": cardMetaMode,
            "builtIn": builtIn,
            "updatedAtMs": updatedAtMs,
        ]
    }
}

/// O(1) bounded viewport cache for heterogeneous card rich metadata fetched via `trove_items_card_meta_slab`.
/// Caches both present records and empty misses (for plain cards) keyed against `libraryRev` so scroll frames do 0 redundant FFI calls.
final class BoundedWallCardMetaCache: @unchecked Sendable {
    private let lock = NSLock()
    private let lru: BoundedLRUCache<UInt32, WallCardMeta?>
    private var boundRev: UInt64 = 0

    init(maxEntries: Int = 4096) {
        self.lru = BoundedLRUCache(maxCount: max(64, maxEntries))
    }

    func resetIfNeeded(rev: UInt64) {
        lock.withLock { ensureRevLocked(rev) }
    }

    func clear() {
        lock.withLock {
            boundRev = 0
            lru.removeAll(keepingCapacity: false)
        }
    }

    /// Returns `.some(metaOrNil)` on cache hit, or `.none` when `itemIdx` has not been fetched for `rev`.
    func lookup(_ itemIdx: UInt32, rev: UInt64) -> WallCardMeta?? {
        lock.withLock {
            guard boundRev == rev else { return nil }
            return lru.get(itemIdx)
        }
    }

    /// Single-lock batch miss check: appends uncached `itemIdx`s from `candidates` into `missingOut`.
    func collectMissing(from candidates: [UInt32], rev: UInt64, into missingOut: inout [UInt32]) {
        lock.withLock {
            ensureRevLocked(rev)
            for idx in candidates where !lru.contains(idx) {
                missingOut.append(idx)
            }
        }
    }

    /// Single-lock read closure for hot 120Hz overlay passes (1 lock acquisition per frame instead of N).
    func withReadAccess<R>(rev: UInt64, _ body: ((UInt32) -> WallCardMeta?) -> R) -> R {
        lock.withLock {
            guard boundRev == rev else { return body { _ in nil } }
            return body { idx in lru.peek(idx) ?? nil }
        }
    }

    func storeBatch(indices: [UInt32], values: [WallCardMeta?], rev: UInt64) {
        lock.withLock {
            ensureRevLocked(rev)
            let n = min(indices.count, values.count)
            for i in 0..<n {
                lru.set(indices[i], value: values[i])
            }
        }
    }

    private func ensureRevLocked(_ rev: UInt64) {
        if boundRev != rev {
            boundRev = rev
            lru.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - Library Handle

final class TroveLibraryHandle: @unchecked Sendable {
    private static let briefDecoder = JSONDecoder()

    let ptr: OpaquePointer
    let path: String
    let cacheDir: String?

    private init(rawPtr: OpaquePointer, path: String, cacheDir: String?) {
        self.ptr = rawPtr
        self.path = path
        self.cacheDir = cacheDir
    }

    init?(path: String, cacheDir: String?) {
        let raw: OpaquePointer? = path.withCString { pPtr in
            FFIJSON.withOptionalCString(cacheDir) { trove_lib_open(pPtr, $0) }
        }
        guard let valid = raw else { return nil }
        self.ptr = valid
        self.path = path
        self.cacheDir = cacheDir
    }

    deinit {
        trove_lib_free(ptr)
    }

    var rev: UInt64 { trove_lib_rev(ptr) }
    var cacheHit: Bool { trove_lib_cache_hit(ptr) != 0 }
    var itemCount: Int { Int(trove_lib_item_count(ptr)) }
    var isWritable: Bool { trove_lib_is_writable(ptr) }
    var lastSelfWriteMs: UInt64 { trove_lib_last_self_write_ms(ptr) }

    @discardableResult
    func reload() -> Bool { trove_lib_reload(ptr) }

    @discardableResult
    func checkpoint(truncate: Bool = true) -> Bool { trove_lib_checkpoint(ptr, truncate) }

    @discardableResult
    func revealItem(itemIdx: UInt32) -> Bool { trove_reveal_item(ptr, itemIdx) }

    // MARK: - In-Place Folder Mount & Reconcile (M3)

    static func openInPlace(
        rootDir: String,
        stateDir: String? = nil,
        options: InPlaceMountOptions = InPlaceMountOptions()
    ) -> TroveLibraryHandle? {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let optsJSON = FFIJSON.encode(options.toJSONObject(), context: "openInPlace.options")
        let raw: OpaquePointer? = rootDir.withCString { rPtr in
            FFIJSON.withOptionalCString(effectiveStateDir) { sPtr in
                FFIJSON.withOptionalCString(optsJSON) { oPtr in
                    trove_lib_open_inplace(rPtr, sPtr, oPtr)
                }
            }
        }
        guard let valid = raw else { return nil }
        return TroveLibraryHandle(rawPtr: valid, path: rootDir, cacheDir: TrovePaths.indexCacheDir().path)
    }

    func reconcilePathsDict(_ changedPaths: [String] = [], fullScan: Bool = false) -> [String: Any]? {
        let pathsJSON = changedPaths.isEmpty ? "[]" : FFIJSON.encode(changedPaths, context: "reconcilePaths")
        let raw = FFIJSON.withOptionalCString(pathsJSON) { trove_lib_reconcile_paths_json(ptr, $0, fullScan) }
        return FFIJSON.decodeDict(raw)
    }

    func reconcilePaths(_ changedPaths: [String] = [], fullScan: Bool = false) -> InPlaceReconcileReport? {
        guard let dict = reconcilePathsDict(changedPaths, fullScan: fullScan),
              (dict["status"] as? String) != "error"
        else { return nil }
        return InPlaceReconcileReport(dict: dict)
    }

    // MARK: - SQLite Workflow Metadata (M3)

    func workflowGet(section: String = "all") -> [String: Any]? {
        let raw = FFIJSON.withOptionalCString(section) { trove_lib_workflow_get_json(ptr, $0) }
        return FFIJSON.decodeDict(raw)
    }

    func workflowMutate(op: String, payload: [String: Any]) -> [String: Any]? {
        guard let payloadStr = FFIJSON.encode(payload, context: "workflowMutate.\(op)") else { return nil }
        let raw = op.withCString { oPtr in
            payloadStr.withCString { trove_lib_workflow_mutate_json(ptr, oPtr, $0) }
        }
        return FFIJSON.decodeDict(raw)
    }

    /// Unpacks / merges a `.trovepack` or `.eaglepack` archive via the zero-slot `"pack.import"` workflow op.
    func importAssetPack(
        path: String,
        merge: Bool = true,
        dstPath: String? = nil,
        dryRun: Bool = false
    ) -> [String: Any]? {
        var payload: [String: Any] = [
            "path": path,
            "merge": merge,
            "dryRun": dryRun,
        ]
        if let dstPath, !dstPath.isEmpty {
            payload["dstPath"] = dstPath
        }
        return workflowMutate(op: "pack.import", payload: payload)
    }

    // MARK: - v0.9.5 Strongly-Typed Workflow Helpers (AI / C2PA / Revisions / Presets)

    private static func workflowSuccessData(_ res: [String: Any]?) -> [String: Any]? {
        guard let res, FFIJSON.isSuccess(res) else { return nil }
        let d = FFIJSON.unwrapData(res)
        if let nested = FFIJSON.dict(d, "result") {
            var merged = d
            for (k, v) in nested { merged[k] = v }
            return merged
        }
        return d
    }

    @discardableResult
    func batchUpsertAssetQuality(_ items: [AssetQualityUpsertInput]) -> Int? {
        guard !items.isEmpty else { return 0 }
        let payload: [String: Any] = ["items": items.map { $0.toJSONObject() }]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_quality.batch_upsert", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "upserted")
            ?? FFIJSON.strArray(d, "touchedAssetIds", "touched_asset_ids")?.count
            ?? items.count
    }

    @discardableResult
    func batchUpsertAIEnrichment(_ items: [AssetAIEnrichmentUpsertInput]) -> Int? {
        guard !items.isEmpty else { return 0 }
        let payload: [String: Any] = ["items": items.map { $0.toJSONObject() }]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_ai_enrichment.batch_upsert", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "upserted")
            ?? FFIJSON.strArray(d, "touchedAssetIds", "touched_asset_ids")?.count
            ?? items.count
    }

    @discardableResult
    func replaceAssetTextChunks(
        assetId: String,
        sourceKind: AssetTextSourceKind,
        lang: String? = nil,
        chunks: [AssetTextChunkInput]
    ) -> Int? {
        guard !assetId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "assetId": assetId,
            "sourceKind": sourceKind.rawValue,
            "chunks": chunks.map { $0.toJSONObject() },
        ]
        if let lang, !lang.isEmpty {
            payload["lang"] = lang
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_text.replace", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "written") ?? chunks.count
    }

    func reconcileAIGCLinks(
        assetIds: [String]? = nil,
        dryRun: Bool = false
    ) -> AIGCLinksReconcileResult? {
        var payload: [String: Any] = ["dryRun": dryRun]
        if let assetIds, !assetIds.isEmpty {
            payload["assetIds"] = assetIds
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "aigc_links.reconcile", payload: payload)) else {
            return nil
        }
        return AIGCLinksReconcileResult(
            created: FFIJSON.int(d, "created") ?? 0,
            skipped: FFIJSON.int(d, "skipped") ?? 0
        )
    }

    func getVideoKeyframes(assetId: String) -> [StoredVideoKeyframe]? {
        guard !assetId.isEmpty else { return [] }
        guard let d = Self.workflowSuccessData(workflowGet(section: "video_keyframes:\(assetId)")) else {
            return nil
        }
        let rawFrames = FFIJSON.dictArray(d, "frames", "keyframes") ?? []
        return rawFrames.enumerated().map { idx, row in
            let extraJson: String? = {
                if let s = FFIJSON.nonEmptyStr(row, "extra", "extraJson", "extra_json") {
                    return s
                }
                if let extraObj = row["extra"], !(extraObj is NSNull) {
                    return FFIJSON.encode(extraObj, context: "videoKeyframes.extra")
                }
                return nil
            }()
            return StoredVideoKeyframe(
                frameIdx: FFIJSON.int(row, "frameIdx", "frame_idx") ?? idx,
                tsSec: FFIJSON.double(row, "tsSec", "ts_sec") ?? 0,
                thumbRelPath: FFIJSON.nonEmptyStr(row, "thumbRelPath", "thumb_rel_path"),
                extraJson: extraJson
            )
        }
    }

    func getC2PA(assetId: String) -> AssetC2PAInfo? {
        guard !assetId.isEmpty else { return nil }
        guard let d = Self.workflowSuccessData(workflowGet(section: "c2pa:\(assetId)")) else {
            return nil
        }
        let rawSrc = FFIJSON.nonEmptyStr(d, "digitalSourceType", "digital_source_type")
        return AssetC2PAInfo(
            assetId: FFIJSON.nonEmptyStr(d, "assetId", "asset_id") ?? assetId,
            hasC2PA: FFIJSON.looseBool(d, "hasC2pa", "has_c2pa", "hasC2PA") ?? false,
            issuer: FFIJSON.nonEmptyStr(d, "issuer"),
            digitalSourceType: rawSrc.map(C2PADigitalSourceType.init(wireString:)),
            claimGenerator: FFIJSON.nonEmptyStr(d, "claimGenerator", "claim_generator"),
            actions: FFIJSON.strArray(d, "actions") ?? [],
            signedAt: FFIJSON.nonEmptyStr(d, "signedAt", "signed_at"),
            verifiedChain: FFIJSON.looseBool(d, "verifiedChain", "verified_chain") ?? false
        )
    }

    func listRevisions(assetId: String) -> [AssetRevisionRecord]? {
        guard !assetId.isEmpty else { return [] }
        guard let d = Self.workflowSuccessData(workflowGet(section: "revisions:\(assetId)")) else {
            return nil
        }
        let rows = FFIJSON.dictArray(d, "revisions") ?? []
        return rows.compactMap { row in
            guard let memberId = FFIJSON.nonEmptyStr(row, "memberId", "member_id") else { return nil }
            let srcRaw = FFIJSON.str(row, "source") ?? "manual"
            return AssetRevisionRecord(
                memberId: memberId,
                revNum: FFIJSON.int64(row, "revNum", "rev_num") ?? 0,
                label: FFIJSON.str(row, "label") ?? "",
                relPath: FFIJSON.str(row, "relPath", "rel_path") ?? "",
                sizeBytes: FFIJSON.int64(row, "sizeBytes", "size_bytes") ?? 0,
                sha256Hex: FFIJSON.nonEmptyStr(row, "sha256Hex", "sha256_hex"),
                createdAtMs: FFIJSON.int64(row, "createdAtMs", "created_at_ms") ?? 0,
                source: AssetRevisionSource(wireString: srcRaw)
            )
        }
    }

    func createRevision(
        assetId: String,
        label: String? = nil,
        source: AssetRevisionSource = .manual
    ) -> AssetRevisionCreateResult? {
        guard !assetId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "assetId": assetId,
            "source": source.rawValue,
        ]
        if let label, !label.isEmpty {
            payload["label"] = label
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.create", payload: payload)),
              let memberId = FFIJSON.nonEmptyStr(d, "memberId", "member_id")
        else { return nil }
        return AssetRevisionCreateResult(
            memberId: memberId,
            revNum: FFIJSON.int64(d, "revNum", "rev_num") ?? 0,
            relPath: FFIJSON.str(d, "relPath", "rel_path") ?? "",
            sizeBytes: FFIJSON.int64(d, "sizeBytes", "size_bytes") ?? 0,
            sha256Hex: FFIJSON.nonEmptyStr(d, "sha256Hex", "sha256_hex")
        )
    }

    func restoreRevision(
        assetId: String,
        memberId: String,
        backupCurrent: Bool = true
    ) -> AssetRevisionRestoreResult? {
        guard !assetId.isEmpty, !memberId.isEmpty else { return nil }
        let payload: [String: Any] = [
            "assetId": assetId,
            "memberId": memberId,
            "backupCurrent": backupCurrent,
        ]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.restore", payload: payload)),
              let restored = FFIJSON.nonEmptyStr(d, "restoredMemberId", "restored_member_id")
        else { return nil }
        return AssetRevisionRestoreResult(
            restoredMemberId: restored,
            backupMemberId: FFIJSON.nonEmptyStr(d, "backupMemberId", "backup_member_id")
        )
    }

    func deleteRevision(
        assetId: String,
        memberId: String
    ) -> AssetRevisionDeleteResult? {
        guard !assetId.isEmpty, !memberId.isEmpty else { return nil }
        let payload: [String: Any] = [
            "assetId": assetId,
            "memberId": memberId,
        ]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.delete", payload: payload)),
              let deleted = FFIJSON.nonEmptyStr(d, "deletedMemberId", "deleted_member_id")
        else { return nil }
        return AssetRevisionDeleteResult(deletedMemberId: deleted)
    }

    /// Loads workspace scene presets stored in `workflow_kv` (`section = "workspace_presets"`).
    /// Returns `nil` for legacy stores where `workflow_get` is unsupported (callers fall back to `UserDefaults`).
    func getWorkspacePresets() -> [WorkspaceScenePreset]? {
        guard let d = Self.workflowSuccessData(workflowGet(section: "kv:workspace_presets")) else {
            return nil
        }
        guard let entries = FFIJSON.dict(d, "entries") else { return [] }
        var out: [WorkspaceScenePreset] = []
        out.reserveCapacity(entries.count)
        for (key, rawVal) in entries {
            if let obj = rawVal as? [String: Any],
               let preset = WorkspaceScenePreset(dict: obj, fallbackId: key)
            {
                out.append(preset)
            } else if let str = rawVal as? String,
                      let data = str.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let preset = WorkspaceScenePreset(dict: obj, fallbackId: key)
            {
                out.append(preset)
            }
        }
        out.sort { lhs, rhs in
            if lhs.builtIn != rhs.builtIn { return lhs.builtIn }
            if lhs.updatedAtMs != rhs.updatedAtMs { return lhs.updatedAtMs > rhs.updatedAtMs }
            return lhs.id < rhs.id
        }
        return out
    }

    @discardableResult
    func setWorkspacePreset(_ preset: WorkspaceScenePreset) -> Bool {
        guard !preset.id.isEmpty else { return false }
        let res = workflowMutate(
            op: "workflow_kv.set",
            payload: [
                "section": "workspace_presets",
                "key": preset.id,
                "value": preset.toJSONObject(),
            ]
        )
        return FFIJSON.isSuccess(res)
    }

    @discardableResult
    func deleteWorkspacePreset(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        let res = workflowMutate(
            op: "workflow_kv.delete",
            payload: [
                "section": "workspace_presets",
                "key": id,
            ]
        )
        return FFIJSON.isSuccess(res)
    }

    // MARK: - Structured Thread-Local FFI Error Diagnostics (v0.8.0)

    static func lastError() -> TroveLastError? {
        guard let dict = FFIJSON.decodeDict(trove_last_error_json()),
              let message = FFIJSON.nonEmptyStr(dict, "message")
        else { return nil }
        return TroveLastError(
            code: FFIJSON.str(dict, "code") ?? "error",
            message: message,
            detail: FFIJSON.nonEmptyStr(dict, "detail")
        )
    }

    /// Deterministic non-zero 64-bit stable item UID matching `trove_core::record::item_uid_for_id` (FNV-1a + SplitMix64).
    @inline(__always)
    static func itemUid(forId id: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        h ^= h >> 30
        h = h &* 0xbf58_476d_1ce4_e5b9
        h ^= h >> 27
        h = h &* 0x94d0_49bb_1331_11eb
        h ^= h >> 31
        return h == 0 ? 1 : h
    }

    // MARK: - Managed `.trovelib` Lifecycle & Probing (M2)

    static func createManagedLibrary(path: String, name: String) -> [String: Any]? {
        let raw = path.withCString { pPtr in
            name.withCString { trove_lib_create_managed_json(pPtr, $0) }
        }
        return FFIJSON.decodeDict(raw)
    }

    static func probeLibraryDict(path: String, stateDir: String? = nil) -> [String: Any]? {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let raw = path.withCString { pPtr in
            FFIJSON.withOptionalCString(effectiveStateDir) { trove_lib_probe_json(pPtr, $0) }
        }
        return FFIJSON.decodeDict(raw)
    }

    static func probeLibrary(path: String, stateDir: String? = nil) -> LibraryProbeResult? {
        guard let top = probeLibraryDict(path: path, stateDir: stateDir) else { return nil }
        let d = FFIJSON.unwrapData(top)
        let rawKind = FFIJSON.str(d, "libraryKind", "library_kind") ?? "plain_dir"
        let resolvedPath = FFIJSON.str(d, "path") ?? path
        return LibraryProbeResult(
            path: resolvedPath,
            exists: FFIJSON.bool(d, "exists") ?? FileManager.default.fileExists(atPath: resolvedPath),
            kind: LibraryKind.fromWireString(rawKind),
            rawLibraryKind: rawKind,
            libraryId: FFIJSON.str(d, "libraryId", "library_id"),
            name: FFIJSON.str(d, "name"),
            formatVersion: FFIJSON.int(d, "formatVersion", "format_version"),
            syncSafeMode: FFIJSON.bool(d, "syncSafeMode", "sync_safe_mode"),
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            catalogPath: FFIJSON.str(d, "catalogPath", "catalog_path"),
            itemCount: FFIJSON.int(d, "itemCount", "item_count"),
            folderCount: FFIJSON.int(d, "folderCount", "folder_count"),
            tagCount: FFIJSON.int(d, "tagCount", "tag_count"),
            cloudProvider: FFIJSON.str(d, "cloudProvider", "cloud_provider"),
            isCatalogDataless: FFIJSON.bool(d, "isCatalogDataless", "is_catalog_dataless") ?? false,
            storeSuspended: FFIJSON.bool(d, "storeSuspended", "store_suspended") ?? false,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            lastWriterDevice: FFIJSON.str(d, "lastWriterDevice", "last_writer_device"),
            lastWriterHost: FFIJSON.str(d, "lastWriterHost", "last_writer_host"),
            lastWriterTsMs: FFIJSON.int64(d, "lastWriterTsMs", "last_writer_ts_ms"),
            writable: FFIJSON.bool(d, "writable") ?? true,
            isCloudSyncedPath: FFIJSON.bool(d, "isCloudSyncedPath", "is_cloud_synced_path") ?? false,
            xmpMode: FFIJSON.nonEmptyStr(d, "xmpMode", "xmp_mode"),
            sourceProvider: FFIJSON.nonEmptyStr(d, "sourceProvider", "source_provider")
        )
    }

    // MARK: - Summary, Query & Facets

    func summaryDict() -> [String: Any]? {
        FFIJSON.decodeDict(trove_lib_summary_json(ptr))
    }

    func queryFacetsDict(query: TroveQueryHandle) -> [String: Any]? {
        FFIJSON.decodeDict(trove_query_facets_json(ptr, query.ptr))
    }

    func runQueryV2(
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        sort: String = "btime_desc",
        idWhitelist: [String]? = nil,
        conditionsJSON: String? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false,
        randSeed: UInt64 = 0x5EED_0700
    ) -> TroveQueryHandle? {
        let wlJSON = idWhitelist.map { FFIJSON.encode($0, context: "idWhitelist") ?? "[]" }
        let raw = FFIJSON.withOptionalCString(q) { qPtr in
            FFIJSON.withOptionalCString(folder) { fPtr in
                FFIJSON.withOptionalCString(tag) { tPtr in
                    FFIJSON.withOptionalCString(ext) { ePtr in
                        sort.withCString { sPtr in
                            FFIJSON.withOptionalCString(wlJSON) { wPtr in
                                FFIJSON.withOptionalCString(conditionsJSON) { cPtr in
                                    trove_query_run_v2(
                                        ptr, qPtr, fPtr, tPtr, ePtr, sPtr, wPtr, cPtr,
                                        includeDeleted, deletedOnly, unfiled, untagged, missing, randSeed
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        return raw.map(TroveQueryHandle.init(ptr:))
    }

    /// Lightweight zero-allocation live count query for Smart Folder editor preview.
    func queryMatchCount(
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        conditionsJSON: String? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false
    ) -> Int? {
        runQueryV2(
            q: q, folder: folder, tag: tag, ext: ext,
            sort: "__count_only__", idWhitelist: nil, conditionsJSON: conditionsJSON,
            includeDeleted: includeDeleted, deletedOnly: deletedOnly,
            unfiled: unfiled, untagged: untagged, missing: missing
        )?.total
    }

    // MARK: - View Metadata & Layout V3 / V4

    @discardableResult
    func setViewMeta(
        collapsedGroups: [String],
        stackCounts: [String: Int],
        hiddenStackMembers: [String],
        triageFlags: [String: Int]
    ) -> UInt64 {
        let collapsedJSON = collapsedGroups.isEmpty ? nil : FFIJSON.encode(collapsedGroups, context: "collapsedGroups")
        let stacksJSON = (stackCounts.isEmpty && hiddenStackMembers.isEmpty)
            ? nil
            : FFIJSON.encode(["counts": stackCounts, "hidden": hiddenStackMembers], context: "stacks")
        let triageJSON = triageFlags.isEmpty ? nil : FFIJSON.encode(triageFlags, context: "triageFlags")
        return FFIJSON.withOptionalCString(collapsedJSON) { cPtr in
            FFIJSON.withOptionalCString(stacksJSON) { sPtr in
                FFIJSON.withOptionalCString(triageJSON) { tPtr in
                    trove_lib_set_view_meta_json(ptr, cPtr, sPtr, tPtr)
                }
            }
        }
    }

    private static func makeLayoutParamsV3(
        viewportWidth: Float,
        cardWidth: Float,
        gapX: Float,
        gapY: Float,
        captionHeight: Float,
        padX: Float,
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float,
        modeRaw: UInt8,
        groupByCode: UInt8,
        lensFlags: UInt8
    ) -> TroveLayoutParamsV3 {
        var params = TroveLayoutParamsV3()
        params.viewport_w = viewportWidth
        params.card_w = cardWidth
        params.gap_x = gapX
        params.gap_y = gapY
        params.caption_h = captionHeight
        params.pad_x = padX
        params.pad_top = padTop
        params.pad_bottom = padBottom
        params.section_header_h = sectionHeaderHeight
        params.mode = modeRaw
        params.group_by_code = groupByCode
        params._pad = (lensFlags, 0)
        return params
    }

    func computeLayoutV3(
        query: TroveQueryHandle,
        viewportWidth: Float,
        cardWidth: Float,
        gapX: Float,
        gapY: Float,
        captionHeight: Float,
        padX: Float,
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0
    ) -> TroveLayoutHandle? {
        var params = Self.makeLayoutParamsV3(
            viewportWidth: viewportWidth, cardWidth: cardWidth, gapX: gapX, gapY: gapY,
            captionHeight: captionHeight, padX: padX, padTop: padTop, padBottom: padBottom,
            sectionHeaderHeight: sectionHeaderHeight,
            modeRaw: modeRawOverride ?? mode.rawValue,
            groupByCode: groupBy.ffiCode, lensFlags: lensFlags
        )
        return trove_layout_compute_v3(ptr, query.ptr, &params).map(TroveLayoutHandle.init(ptr:))
    }

    func computeRungsV3(
        query: TroveQueryHandle,
        viewportWidth: Float,
        specs: [(cols: Int, cardWidth: Float, gapX: Float, gapY: Float, captionHeight: Float, padX: Float)],
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0
    ) -> [Int: TroveLayoutHandle] {
        guard !specs.isEmpty else { return [:] }
        let effMode = modeRawOverride ?? mode.rawValue
        let gbCode = groupBy.ffiCode
        let params = specs.map { sp in
            Self.makeLayoutParamsV3(
                viewportWidth: viewportWidth, cardWidth: sp.cardWidth, gapX: sp.gapX, gapY: sp.gapY,
                captionHeight: sp.captionHeight, padX: sp.padX, padTop: padTop, padBottom: padBottom,
                sectionHeaderHeight: sectionHeaderHeight, modeRaw: effMode, groupByCode: gbCode, lensFlags: lensFlags
            )
        }
        var rawOut = [UnsafeMutablePointer<TroveLayoutResult>?](repeating: nil, count: specs.count)
        let got = params.withUnsafeBufferPointer { pBuf in
            rawOut.withUnsafeMutableBufferPointer { oBuf in
                trove_layout_compute_rungs_v3(ptr, query.ptr, pBuf.baseAddress, specs.count, oBuf.baseAddress)
            }
        }
        var out: [Int: TroveLayoutHandle] = [:]
        out.reserveCapacity(got)
        for i in 0..<min(got, specs.count) {
            if let rp = rawOut[i] { out[specs[i].cols] = TroveLayoutHandle(ptr: rp) }
        }
        return out
    }

    /// High-precision 64-bit `f64` Y layout (`trove_layout_compute_v4`) with `item_uid`, `ext_code`,
    /// `focal_x/y`, `rotation_q`, `domain_repr`, `grammar_compound`, and rich `media_flags`.
    func computeLayoutV4(
        query: TroveQueryHandle,
        viewportWidth: Float,
        cardWidth: Float,
        gapX: Float,
        gapY: Float,
        captionHeight: Float,
        padX: Float,
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0
    ) -> TroveLayoutHandle? {
        let effModeRaw = modeRawOverride ?? mode.rawValue
        var params = Self.makeLayoutParamsV3(
            viewportWidth: viewportWidth, cardWidth: cardWidth, gapX: gapX, gapY: gapY,
            captionHeight: captionHeight, padX: padX, padTop: padTop, padBottom: padBottom,
            sectionHeaderHeight: sectionHeaderHeight, modeRaw: effModeRaw,
            groupByCode: groupBy.ffiCode, lensFlags: lensFlags
        )
        let cap = max(1, query.total)
        var zeroRect = TroveCardRectV4()
        zeroRect.aspect = 1
        zeroRect.r = 48
        zeroRect.g = 52
        zeroRect.b = 60
        zeroRect.focal_x = 128
        zeroRect.focal_y = 128
        var rects = [TroveCardRectV4](repeating: zeroRect, count: cap)
        var summary = TroveLayoutSummaryV4(total_height: 0, total_count: 0, written_count: 0, cols: 1)

        var totalCount = rects.withUnsafeMutableBufferPointer { buf in
            trove_layout_compute_v4(ptr, query.ptr, &params, buf.baseAddress, buf.count, &summary)
        }
        if totalCount > cap {
            rects = [TroveCardRectV4](repeating: zeroRect, count: totalCount)
            totalCount = rects.withUnsafeMutableBufferPointer { buf in
                trove_layout_compute_v4(ptr, query.ptr, &params, buf.baseAddress, buf.count, &summary)
            }
        }
        let written = min(Int(summary.written_count), rects.count)
        if written < rects.count {
            rects.removeLast(rects.count - written)
        }

        // Preserve grouped section headers directly from V4 thread-local cache (zero-slot C-ABI contract,
        // eliminating the redundant V3 layout pass and saving ~50% peak transient RAM at 500k scale).
        var sections: [LayoutSectionHeader] = []
        if groupBy != .none,
           let resp = workflowGet(section: "layout_v4_sections"),
           (resp["status"] as? String) == "success",
           let data = resp["data"] as? [String: Any],
           let rawRows = data["sections"] as? [[String: Any]]
        {
            sections.reserveCapacity(rawRows.count)
            for row in rawRows {
                let key = (row["key"] as? String) ?? ""
                let label = (row["label"] as? String) ?? key
                let y64 = (row["y64"] as? NSNumber)?.doubleValue ?? 0
                let h = (row["h"] as? NSNumber)?.floatValue ?? sectionHeaderHeight
                let itemCount = (row["itemCount"] as? NSNumber)?.intValue ?? 0
                let firstRectIdx = (row["firstRectIdx"] as? NSNumber)?.intValue ?? -1
                let collapsed = (row["collapsed"] as? NSNumber)?.boolValue ?? false
                sections.append(LayoutSectionHeader(
                    key: key,
                    label: label,
                    y64: y64,
                    h: h,
                    itemCount: itemCount,
                    firstRectIdx: firstRectIdx,
                    collapsed: collapsed
                ))
            }
        }

        return TroveLayoutHandle(
            v4Rects: rects,
            totalHeight64: summary.total_height,
            cols: Int(max(1, summary.cols)),
            captionHeight: captionHeight,
            modeRaw: effModeRaw,
            itemCapacity: itemCount,
            sections: sections
        )
    }

    func computeRungsV4(
        query: TroveQueryHandle,
        viewportWidth: Float,
        specs: [(cols: Int, cardWidth: Float, gapX: Float, gapY: Float, captionHeight: Float, padX: Float)],
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0
    ) -> [Int: TroveLayoutHandle] {
        guard !specs.isEmpty else { return [:] }
        var out: [Int: TroveLayoutHandle] = [:]
        out.reserveCapacity(specs.count)
        for sp in specs {
            if let lay = computeLayoutV4(
                query: query, viewportWidth: viewportWidth, cardWidth: sp.cardWidth,
                gapX: sp.gapX, gapY: sp.gapY, captionHeight: sp.captionHeight, padX: sp.padX,
                padTop: padTop, padBottom: padBottom, sectionHeaderHeight: sectionHeaderHeight,
                mode: mode, groupBy: groupBy, modeRawOverride: modeRawOverride, lensFlags: lensFlags
            ) {
                out[sp.cols] = lay
            }
        }
        return out
    }

    // MARK: - Rev Delta & Batch Viewport Slabs (v0.8.0 / #78)

    func deltaSinceRev(_ sinceRev: UInt64) -> LibraryRevDelta? {
        guard let d = FFIJSON.decodeDict(trove_lib_delta_since_rev(ptr, sinceRev)) else { return nil }
        return LibraryRevDelta(
            rev: FFIJSON.uint64(d, "rev") ?? rev,
            sinceRev: FFIJSON.uint64(d, "sinceRev") ?? sinceRev,
            fullReset: FFIJSON.bool(d, "fullReset") ?? true,
            changedUids: FFIJSON.numArray(d, "changedUids")?.map(\.uint64Value) ?? [],
            changedIndices: FFIJSON.numArray(d, "changedIndices")?.map(\.uint32Value) ?? []
        )
    }

    /// Fetches formatted captions for a batch of visible viewport item indices in ONE C-ABI call.
    func itemCaptionsSlab(
        itemIndices: [UInt32],
        includeName: Bool,
        includeDims: Bool,
        includeSize: Bool
    ) -> [String] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_captions_slab(ptr, buf.baseAddress, buf.count, includeName, includeDims, includeSize)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { "" }) { slice in
            String(decoding: slice, as: UTF8.self)
        }
    }

    /// Fetches heterogeneous wall-card rich metadata for visible viewport items in ONE C-ABI call (slot #78).
    /// Pure visual raster cards receive 0-byte slices (`nil` entry) with zero allocation overhead.
    func itemsCardMetaSlab(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.all
    ) -> [WallCardMeta?] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            return WallCardMeta.parse(jsonData: sliceData)
        }
    }

    /// Fetches v0.9.5 sparse RAM card metadata (bits 7..=10: quality, AI enrichment, revision/link counts, C2PA)
    /// in ONE C-ABI call with zero SQLite queries on 500k hot paths.
    func itemsCardExtendedMetaSlab(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.sparseRAMMask
    ) -> [WallCardExtendedMeta?] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            return WallCardExtendedMeta.parse(jsonData: sliceData)
        }
    }

    /// Fetches both base (bits 0..=6) and sparse extended (bits 7..=10) metadata in a single `#78` slab roundtrip.
    func itemsCardSlabEntries(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.allV095
    ) -> [WallCardSlabEntry?] {
        guard !itemIndices.isEmpty else { return [] }
        let wantBase = (fieldsMask & CardMetaSlabMask.all) != 0
        let wantExt = (fieldsMask & CardMetaSlabMask.sparseRAMMask) != 0
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            let baseMeta = wantBase ? WallCardMeta.parse(jsonData: sliceData) : nil
            let extMeta = wantExt ? WallCardExtendedMeta.parse(jsonData: sliceData) : nil
            if baseMeta == nil && extMeta == nil { return nil }
            return WallCardSlabEntry(base: baseMeta, extended: extMeta)
        }
    }

    func allItemIds() -> [String] {
        FFIJSON.mapIdBlob(trove_lib_all_item_ids_blob(ptr), emptyValue: { "" }) { slice in
            String(decoding: slice, as: UTF8.self)
        }
    }

    // MARK: - v0.9.0 Taxonomy Summary & Detail Parsers

    static func parseDomainCounts(from dict: [String: Any]?) -> [DomainStat] {
        guard let dict, let rawList = FFIJSON.dictArray(dict, "domainCounts", "domain_counts") else { return [] }
        return rawList.compactMap { entry in
            let domain = FFIJSON.uint8(entry, "code", "domain").flatMap(AssetDomain.init(rawValue:))
                ?? FFIJSON.str(entry, "key", "domain").flatMap(AssetDomain.init(wireKey:))
            guard let domain, domain != .unknown else { return nil }
            return DomainStat(domain: domain, count: FFIJSON.int(entry, "count") ?? 0)
        }
    }

    static func parseExtTable(from summary: [String: Any]?) -> [String]? {
        guard let summary, let arr = FFIJSON.strArray(summary, "extTable", "ext_table"), !arr.isEmpty else { return nil }
        return arr
    }

    static func parseDomain(from detail: [String: Any]?, fallbackExt: String = "") -> AssetDomain {
        if let detail {
            if let code = FFIJSON.uint8(detail, "domainCode", "domain"),
               let d = AssetDomain(rawValue: code), d != .unknown { return d }
            if let key = FFIJSON.str(detail, "domain"),
               let d = AssetDomain(wireKey: key), d != .unknown { return d }
        }
        return AssetTaxonomy.domain(forExt: fallbackExt)
    }

    static func parseRepresentation(from detail: [String: Any]?) -> AssetRepresentation {
        guard let detail else { return .atomic }
        if let code = FFIJSON.uint8(detail, "representationCode", "representation"),
           let r = AssetRepresentation(rawValue: code) { return r }
        if let key = FFIJSON.str(detail, "representation"),
           let r = AssetRepresentation(wireKey: key) { return r }
        return .atomic
    }

    static func parseTraits(from detail: [String: Any]?) -> AssetTraits {
        guard let detail, let raw = detail["traitsBits"] ?? detail["traits_bits"] ?? detail["traits"] else { return [] }
        return AssetTraits.parse(from: raw)
    }

    static func parseCompoundKind(from detail: [String: Any]?) -> CompoundKind {
        guard let detail else { return .none }
        if let code = FFIJSON.uint8(detail, "compoundKindCode", "compoundKind", "compound_kind"),
           let ck = CompoundKind(rawValue: code) { return ck }
        if let key = FFIJSON.str(detail, "compoundKind", "compound_kind"),
           let ck = CompoundKind(wireKey: key) { return ck }
        return .none
    }

    static func parseMembers(from detail: [String: Any]?) -> [AssetMemberRecord] {
        (detail?["members"] as? [[String: Any]])?.compactMap(AssetMemberRecord.init(dict:)) ?? []
    }

    static func parsePayload(from detail: [String: Any]?) -> AssetPayloadRecord? {
        (detail?["payload"] as? [String: Any]).flatMap(AssetPayloadRecord.init(dict:))
    }

    static func parseDomainMeta(from detail: [String: Any]?) -> AssetDomainMetaRecord? {
        detail.flatMap { FFIJSON.dict($0, "domainMeta", "domain_meta") }.flatMap(AssetDomainMetaRecord.init(dict:))
    }

    static func parseLinks(from detail: [String: Any]?) -> [AssetLinkRecord] {
        (detail?["links"] as? [[String: Any]])?.compactMap(AssetLinkRecord.init(dict:)) ?? []
    }

    // MARK: - Item Accessors

    func itemMediaInfo(itemIdx: UInt32) -> (thumbMaxDim: UInt16, origMaxDim: UInt32, mtimeNs: Int64)? {
        var tDim: UInt16 = 0
        var oDim: UInt32 = 0
        var mtimeNs: Int64 = 0
        guard trove_item_media_info(ptr, itemIdx, &tDim, &oDim, &mtimeNs) else { return nil }
        return (tDim, oDim, mtimeNs)
    }

    func itemCaption(itemIdx: UInt32, includeName: Bool, includeDims: Bool, includeSize: Bool) -> String? {
        FFIJSON.takeString(trove_item_caption_utf8(ptr, itemIdx, includeName, includeDims, includeSize))
    }

    func thumbPath(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_thumb_path(ptr, itemIdx)) }
    func originalPath(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_original_path(ptr, itemIdx)) }
    func itemId(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_id(ptr, itemIdx)) }
    func itemDetailDict(itemIdx: UInt32) -> [String: Any]? { FFIJSON.decodeDict(trove_item_detail_json(ptr, itemIdx)) }

    func itemBrief(itemIdx: UInt32) -> ItemBrief? {
        guard let str = FFIJSON.takeString(trove_item_brief_json(ptr, itemIdx)),
              let data = str.data(using: .utf8)
        else { return nil }
        return try? Self.briefDecoder.decode(ItemBrief.self, from: data)
    }

    static func parseExif(from detail: [String: Any]?) -> ItemExifInfo? {
        (detail?["exif"] as? [String: Any]).flatMap(ItemExifInfo.init(dict:))
    }

    static func parseAIMeta(from detail: [String: Any]?) -> ItemAIMetaInfo? {
        detail.flatMap { FFIJSON.dict($0, "aiMeta", "ai_meta") }.flatMap(ItemAIMetaInfo.init(dict:))
    }

    static func parsePrivacyFlags(from detail: [String: Any]?) -> ItemPrivacyFlags {
        guard let detail else { return [] }
        var combined: ItemPrivacyFlags = []
        if let raw = detail["privacyFlags"] ?? detail["privacy_flags"] {
            combined.formUnion(ItemPrivacyFlags.parse(from: raw))
        }
        if let privacyObj = detail["privacy"] {
            combined.formUnion(ItemPrivacyFlags.parse(from: privacyObj))
        }
        return combined
    }

    static func parseFolderPrivacyMap(from summary: [String: Any]?) -> [String: FolderPrivacyState] {
        guard let summary, let rawMap = FFIJSON.dict(summary, "folderPrivacy", "folder_privacy") else { return [:] }
        var out: [String: FolderPrivacyState] = [:]
        out.reserveCapacity(rawMap.count)
        for (fid, val) in rawMap {
            if let dict = val as? [String: Any] { out[fid] = FolderPrivacyState(dict: dict) }
        }
        return out
    }

    func itemExif(itemIdx: UInt32) -> ItemExifInfo? { Self.parseExif(from: itemDetailDict(itemIdx: itemIdx)) }
    func itemAIMeta(itemIdx: UInt32) -> ItemAIMetaInfo? { Self.parseAIMeta(from: itemDetailDict(itemIdx: itemIdx)) }

    func itemPrivacyFlags(itemIdx: UInt32) -> ItemPrivacyFlags {
        if let brief = itemBrief(itemIdx: itemIdx) { return brief.parsedPrivacyFlags }
        return Self.parsePrivacyFlags(from: itemDetailDict(itemIdx: itemIdx))
    }

    // MARK: - Writes, Actions & Undo/Redo

    private static func normalizeUpdateSpec(_ spec: [String: Any]) -> [String: Any] {
        var out = spec
        let aliasPairs: [(String, String)] = [
            ("tagsAdd", "addTags"), ("tags_add", "addTags"),
            ("tagsRemove", "removeTags"), ("tags_remove", "removeTags"),
            ("foldersAdd", "addFolders"), ("folders_add", "addFolders"),
            ("foldersRemove", "removeFolders"), ("folders_remove", "removeFolders"),
        ]
        for (alias, canonical) in aliasPairs {
            guard let val = out.removeValue(forKey: alias) else { continue }
            if let existing = out[canonical] as? [String], let extra = val as? [String] {
                var seen = Set(existing)
                var merged = existing
                for item in extra where seen.insert(item).inserted { merged.append(item) }
                out[canonical] = merged
            } else if out[canonical] == nil {
                out[canonical] = val
            }
        }
        return out
    }

    func updateItems(ids: [String], spec: [String: Any], journalDir: String?) -> [String: Any]? {
        let normalizedSpec = Self.normalizeUpdateSpec(spec)
        guard let idsStr = FFIJSON.encode(ids, context: "updateItems.ids"),
              let specStr = FFIJSON.encode(normalizedSpec, context: "updateItems.spec")
        else { return nil }
        let raw = idsStr.withCString { iPtr in
            specStr.withCString { sPtr in
                FFIJSON.withOptionalCString(journalDir) { trove_item_update_json(ptr, iPtr, sPtr, $0) }
            }
        }
        return FFIJSON.decodeDict(raw)
    }

    func updateItemsBatch(
        ids: [String],
        tagsAdd: [String]? = nil,
        tagsRemove: [String]? = nil,
        foldersAdd: [String]? = nil,
        foldersRemove: [String]? = nil,
        annotation: String? = nil,
        url: String? = nil,
        star: Int? = nil,
        name: String? = nil,
        journalDir: String? = nil
    ) -> [String: Any]? {
        var spec: [String: Any] = [:]
        if let tagsAdd, !tagsAdd.isEmpty { spec["addTags"] = tagsAdd }
        if let tagsRemove, !tagsRemove.isEmpty { spec["removeTags"] = tagsRemove }
        if let foldersAdd, !foldersAdd.isEmpty { spec["addFolders"] = foldersAdd }
        if let foldersRemove, !foldersRemove.isEmpty { spec["removeFolders"] = foldersRemove }
        if let annotation { spec["annotation"] = annotation }
        if let url { spec["url"] = url }
        if let star { spec["star"] = star }
        if let name { spec["name"] = name }
        guard !spec.isEmpty else { return ["status": "success", "updated": 0] }
        return updateItems(ids: ids, spec: spec, journalDir: journalDir)
    }

    func undo(journalDir: String?) -> [String: Any]? {
        FFIJSON.decodeDict(FFIJSON.withOptionalCString(journalDir) { trove_undo_json(ptr, $0) })
    }

    func redo() -> [String: Any]? { FFIJSON.decodeDict(trove_redo_json(ptr)) }
    func historyStateDict() -> [String: Any]? { FFIJSON.decodeDict(trove_lib_history_state_json(ptr)) }

    func historyState() -> LibraryHistoryState? {
        guard let top = historyStateDict() else { return nil }
        let d = FFIJSON.unwrapData(top)
        return LibraryHistoryState(
            cursor: FFIJSON.int64(d, "cursor") ?? 0,
            canUndo: FFIJSON.bool(d, "canUndo", "can_undo") ?? false,
            canRedo: FFIJSON.bool(d, "canRedo", "can_redo") ?? false,
            undoLabel: FFIJSON.str(d, "undoLabel", "undo_label") ?? "",
            redoLabel: FFIJSON.str(d, "redoLabel", "redo_label") ?? ""
        )
    }

    func runAction(
        name: String,
        params: [String: Any],
        dryRun: Bool = false,
        journalDir: String?
    ) -> [String: Any]? {
        guard let paramsStr = FFIJSON.encode(params, context: "runAction.\(name)") else { return nil }
        let raw = name.withCString { aPtr in
            paramsStr.withCString { pPtr in
                FFIJSON.withOptionalCString(journalDir) { trove_action_run_json(ptr, aPtr, pPtr, dryRun, $0) }
            }
        }
        return FFIJSON.decodeDict(raw)
    }

    /// Runs an action and returns the unwrapped `data` payload when `status == "success"`.
    func runActionOK(
        name: String,
        params: [String: Any] = [:],
        dryRun: Bool = false,
        journalDir: String? = nil
    ) -> [String: Any]? {
        guard let res = runAction(name: name, params: params, dryRun: dryRun, journalDir: journalDir),
              FFIJSON.isSuccess(res)
        else { return nil }
        return FFIJSON.unwrapData(res)
    }

    // MARK: - Typed Action Wrappers (Virtual, Compound, Duplicates, Export, Tags, SmartFolders, Folders, Maintenance)

    func createVirtualAsset(
        kind: VirtualPayloadKind,
        name: String,
        bodyText: String,
        bodyJson: [String: Any]? = nil,
        tags: [String] = [],
        folders: [String] = [],
        url: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "payload_kind": kind.rawValue,
            "name": name,
            "body_text": bodyText,
            "domain": kind.defaultDomain.wireKey,
        ]
        if let bodyJson, let encoded = FFIJSON.encode(bodyJson, context: "virtual.create.bodyJson") {
            params["body_json"] = encoded
        }
        if !tags.isEmpty { params["tags"] = tags }
        if !folders.isEmpty { params["folders"] = folders }
        if let url, !url.isEmpty { params["url"] = url }
        return runAction(name: "virtual.create", params: params, journalDir: journalDir)
    }

    func updateVirtualAsset(
        id: String,
        bodyText: String? = nil,
        bodyJson: [String: Any]? = nil,
        name: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = ["id": id]
        if let bodyText { params["body_text"] = bodyText }
        if let bodyJson, let encoded = FFIJSON.encode(bodyJson, context: "virtual.update.bodyJson") {
            params["body_json"] = encoded
        }
        if let name { params["name"] = name }
        return runAction(name: "virtual.update", params: params, journalDir: journalDir)
    }

    func dissolveCompound(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "compound.dissolve", params: ["id": id], journalDir: journalDir)
    }

    func setCompoundPrimary(parentId: String, memberId: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "compound.set_primary", params: ["id": parentId, "member_id": memberId], journalDir: journalDir)
    }

    func groupCompound(ids: [String], kind: CompoundKind, primaryId: String? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = ["ids": ids, "compound_kind": kind.wireKey]
        if let primaryId, !primaryId.isEmpty { params["primary_id"] = primaryId }
        return runAction(name: "compound.group", params: params, journalDir: journalDir)
    }

    func findDuplicates(mode: String = "exact", threshold: Int = 3, minSize: Int = 1024) -> DuplicateScanResult? {
        let normMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "similar" ? "similar" : "exact"
        var params: [String: Any] = ["mode": normMode, "min_size": max(0, minSize)]
        if normMode == "similar" { params["threshold"] = max(0, min(7, threshold)) }
        guard let data = runActionOK(name: "dup.find", params: params) else { return nil }
        return Self.parseDuplicateScanResult(from: data, requestedMode: normMode, requestedThreshold: threshold)
    }

    static func parseDuplicateScanResult(
        from data: [String: Any],
        requestedMode: String,
        requestedThreshold: Int
    ) -> DuplicateScanResult {
        let mode = FFIJSON.str(data, "mode") ?? requestedMode
        let threshold = FFIJSON.int(data, "threshold") ?? requestedThreshold
        let rawGroups = FFIJSON.dictArray(data, "groups") ?? []

        var parsedGroups: [DuplicateGroupInfo] = []
        parsedGroups.reserveCapacity(rawGroups.count)
        for (idx, g) in rawGroups.enumerated() {
            let groupSize = FFIJSON.uint64(g, "size") ?? 0
            let perItemSizes = FFIJSON.numArray(g, "sizes")?.map(\.int64Value) ?? []
            let rawItems = FFIJSON.dictArray(g, "items") ?? []

            var entries: [DuplicateItemEntry] = []
            entries.reserveCapacity(rawItems.count)
            for (itemPos, itemDict) in rawItems.enumerated() {
                let fallbackSz = itemPos < perItemSizes.count ? perItemSizes[itemPos] : Int64(min(groupSize, UInt64(Int64.max)))
                if let entry = DuplicateItemEntry(dict: itemDict, fallbackSize: fallbackSz) {
                    entries.append(entry)
                }
            }
            guard entries.count >= 2 else { continue }
            let key = FFIJSON.str(g, "sha1", "hash") ?? "dup_\(idx)"
            let fallbackKeep = FFIJSON.str(g, "keep") ?? entries.first?.id ?? ""
            parsedGroups.append(DuplicateGroupInfo(
                id: "\(mode):\(key):\(idx)",
                key: key,
                mode: mode,
                distance: FFIJSON.int(g, "dist") ?? 0,
                size: groupSize,
                wastedBytes: FFIJSON.uint64(g, "wasted") ?? 0,
                recommendedKeepId: DuplicateGroupInfo.chooseRecommendedKeepId(from: entries, fallback: fallbackKeep),
                items: entries
            ))
        }

        return DuplicateScanResult(
            mode: mode,
            threshold: threshold,
            groups: parsedGroups,
            duplicateItemCount: parsedGroups.reduce(0) { $0 + max(0, $1.items.count - 1) },
            totalGroupedItems: parsedGroups.reduce(0) { $0 + $1.items.count },
            wastedBytes: FFIJSON.uint64(data, "wasted") ?? parsedGroups.reduce(0) { $0 &+ $1.wastedBytes },
            scannedCount: FFIJSON.int(data, "scanned") ?? 0,
            hashedCount: FFIJSON.int(data, "hashed") ?? 0,
            cachedCount: FFIJSON.int(data, "cached") ?? 0,
            capped: FFIJSON.bool(data, "capped") ?? false
        )
    }

    func mergeDuplicates(
        keepId: String,
        dropIds: [String],
        mergeTags: Bool = true,
        mergeFolders: Bool = true,
        journalDir: String?
    ) -> [String: Any]? {
        runAction(
            name: "dup.merge",
            params: ["keep": keepId, "ids": dropIds, "merge_tags": mergeTags, "merge_folders": mergeFolders],
            journalDir: journalDir
        )
    }

    func exportTransform(
        ids: [String],
        request: ExportTransformRequest,
        dryRun: Bool = false,
        journalDir: String? = nil
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "out_dir": request.outDir.standardizedFileURL.path,
            "ids": ids,
            "format": request.format.rawValue,
            "preserve_folders": request.preserveFolders,
            "strip_metadata": request.stripMetadata,
            "color_profile": request.colorProfile,
            "keep_original_format_on_resize": request.keepOriginalFormatOnResize,
            "force": true,
        ]
        if let maxSize = request.maxSize, maxSize > 0 { params["max_size"] = min(65_535, maxSize) }
        if request.format.supportsQuality || request.keepOriginalFormatOnResize {
            params["quality"] = max(1, min(100, request.quality))
        }
        if let tpl = request.filenameTemplate?.trimmingCharacters(in: .whitespacesAndNewlines), !tpl.isEmpty {
            params["filename_template"] = tpl
        }
        return runAction(name: "export.transform", params: params, dryRun: dryRun, journalDir: journalDir)
    }

    static func parseExportTransformResult(from res: [String: Any]?) -> ExportTransformResult? {
        guard let res, FFIJSON.isSuccess(res), let d = res["data"] as? [String: Any] else { return nil }
        let parsedItems: [ExportedItemEntry] = (FFIJSON.dictArray(d, "items") ?? []).compactMap { row in
            guard let id = FFIJSON.nonEmptyStr(row, "id") else { return nil }
            return ExportedItemEntry(
                id: id,
                name: FFIJSON.str(row, "name") ?? id,
                targetPath: FFIJSON.str(row, "target") ?? "",
                bytes: FFIJSON.uint64(row, "bytes") ?? 0,
                mode: FFIJSON.str(row, "mode") ?? "original",
                srcWidth: FFIJSON.int(row, "src_w") ?? 0,
                srcHeight: FFIJSON.int(row, "src_h") ?? 0,
                dstWidth: FFIJSON.int(row, "dst_w") ?? 0,
                dstHeight: FFIJSON.int(row, "dst_h") ?? 0
            )
        }
        let parsedErrors: [String] = ((d["errors"] as? [Any]) ?? []).compactMap { entry in
            if let s = entry as? String, !s.isEmpty { return s }
            if let dict = entry as? [String: Any],
               let msg = FFIJSON.nonEmptyStr(dict, "error", "reason", "message")
            {
                if let iid = FFIJSON.nonEmptyStr(dict, "id") { return "\(iid)：\(msg)" }
                return msg
            }
            return nil
        }
        return ExportTransformResult(
            exportedCount: FFIJSON.int(d, "exported") ?? parsedItems.count,
            failedCount: FFIJSON.int(d, "failed") ?? parsedErrors.count,
            skippedCount: FFIJSON.int(d, "skipped") ?? 0,
            totalBytes: FFIJSON.uint64(d, "bytes") ?? 0,
            outDir: FFIJSON.str(d, "out_dir", "outDir") ?? "",
            files: FFIJSON.strArray(d, "files") ?? parsedItems.map(\.targetPath),
            items: parsedItems,
            errors: parsedErrors,
            notes: FFIJSON.strArray(d, "notes") ?? []
        )
    }

    // MARK: - iCloud & Sync Control Plane (Zero-Slot FFI Reuse)

    func syncSuspendStore() -> SyncStoreSuspendResult? {
        guard let res = workflowMutate(op: "sync.suspend_store", payload: [:]) else { return nil }
        let d = FFIJSON.unwrapData(res)
        let ok = FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
        return SyncStoreSuspendResult(
            ok: ok,
            suspended: FFIJSON.bool(d, "suspended", "storeSuspended") ?? ok,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            ino: FFIJSON.uint64(d, "ino") ?? 0
        )
    }

    func syncResumeStore() -> SyncStoreResumeResult? {
        workflowMutate(op: "sync.resume_store", payload: [:]).map(Self.parseSyncStoreResumeResult)
    }

    func syncReopenIfReplaced() -> SyncStoreResumeResult? {
        workflowMutate(op: "sync.reopen_if_replaced", payload: [:]).map(Self.parseSyncStoreResumeResult)
    }

    @discardableResult
    func syncSetDeviceInfo(deviceId: String, hostName: String) -> Bool {
        guard let res = workflowMutate(
            op: "sync.set_device_info",
            payload: ["deviceId": deviceId, "hostName": hostName]
        ) else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
    }

    func syncStatus() -> SyncStatusSnapshot? {
        guard let res = workflowGet(section: "sync_status"), (res["status"] as? String) != "error" else { return nil }
        let d = FFIJSON.unwrapData(res)
        return SyncStatusSnapshot(
            isCloudPath: FFIJSON.bool(d, "isCloudPath", "is_cloud_path") ?? false,
            cloudProvider: FFIJSON.str(d, "cloudProvider", "cloud_provider"),
            syncSafeMode: FFIJSON.bool(d, "syncSafeMode", "sync_safe_mode") ?? false,
            storeSuspended: FFIJSON.bool(d, "storeSuspended", "store_suspended") ?? false,
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            lastWriterDevice: FFIJSON.str(d, "lastWriterDevice", "last_writer_device"),
            lastWriterHost: FFIJSON.str(d, "lastWriterHost", "last_writer_host"),
            lastWriterTsMs: FFIJSON.int64(d, "lastWriterTsMs", "last_writer_ts_ms"),
            isCatalogDataless: FFIJSON.bool(d, "isCatalogDataless", "is_catalog_dataless") ?? false
        )
    }

    func syncDatalessStats() -> SyncDatalessStats? {
        guard let res = workflowGet(section: "sync_dataless_stats"), (res["status"] as? String) != "error" else { return nil }
        let d = FFIJSON.unwrapData(res)
        return SyncDatalessStats(
            evictedCount: FFIJSON.int(d, "evictedCount", "evicted_count") ?? 0,
            evictedBytes: FFIJSON.int64(d, "evictedBytes", "evicted_bytes") ?? 0,
            localCount: FFIJSON.int(d, "localCount", "local_count") ?? 0,
            localBytes: FFIJSON.int64(d, "localBytes", "local_bytes") ?? 0,
            evictedItemIds: FFIJSON.strArray(d, "evictedItemIds", "evicted_item_ids") ?? [],
            truncated: FFIJSON.bool(d, "truncated") ?? false
        )
    }

    private static func parseSyncStoreResumeResult(from res: [String: Any]) -> SyncStoreResumeResult {
        let d = FFIJSON.unwrapData(res)
        let ok = FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
        return SyncStoreResumeResult(
            ok: ok,
            resumed: FFIJSON.bool(d, "resumed") ?? ok,
            reloaded: FFIJSON.bool(d, "reloaded") ?? false,
            inodeChanged: FFIJSON.bool(d, "inodeChanged", "inode_changed") ?? false,
            dataVersionChanged: FFIJSON.bool(d, "dataVersionChanged", "data_version_changed") ?? false,
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            itemCount: FFIJSON.int(d, "itemCount", "item_count") ?? 0,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0
        )
    }

    // MARK: - Cloud Sync Conflict Inspect & Semantic Resolve

    func inspectSyncConflicts(extraConflictPaths: [String] = []) -> SyncConflictInspectReport? {
        var params: [String: Any] = [:]
        if !extraConflictPaths.isEmpty { params["extraConflictPaths"] = extraConflictPaths }
        guard let d = runActionOK(name: "conflict.inspect", params: params) else { return nil }
        let diffs: [SyncConflictSqliteDiff] = (FFIJSON.dictArray(d, "sqliteDiffs", "sqlite_diffs") ?? []).compactMap { row in
            guard let cf = FFIJSON.str(row, "conflictFile", "conflict_file") else { return nil }
            let newerC = FFIJSON.int(row, "newerInConflict", "newer_in_conflict") ?? 0
            let newerP = FFIJSON.int(row, "newerInPrimary", "newer_in_primary") ?? 0
            let sameTs = FFIJSON.int(row, "divergedSameTs", "diverged_same_ts") ?? 0
            return SyncConflictSqliteDiff(
                conflictFile: cf,
                primaryCount: FFIJSON.int(row, "primaryAssets", "primary_assets") ?? 0,
                conflictCount: FFIJSON.int(row, "conflictAssets", "conflict_assets") ?? 0,
                onlyInPrimary: FFIJSON.int(row, "onlyInPrimary", "only_in_primary") ?? 0,
                onlyInConflict: FFIJSON.int(row, "onlyInConflict", "only_in_conflict") ?? 0,
                modifiedBoth: newerC + newerP + sameTs,
                conflictNewerCount: newerC,
                error: FFIJSON.str(row, "error")
            )
        }
        return SyncConflictInspectReport(
            hasConflict: FFIJSON.bool(d, "hasConflict", "has_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            sqliteDiffs: diffs
        )
    }

    func resolveSyncConflicts(
        strategy: String,
        conflictFile: String? = nil,
        extraConflictPaths: [String] = [],
        journalDir: String? = nil
    ) -> (report: SyncConflictResolveReport?, errorMessage: String?) {
        var params: [String: Any] = ["strategy": strategy, "force": true]
        if let conflictFile, !conflictFile.isEmpty { params["conflict_file"] = conflictFile }
        if !extraConflictPaths.isEmpty { params["extraConflictPaths"] = extraConflictPaths }
        guard let res = runAction(name: "conflict.resolve", params: params, journalDir: journalDir) else {
            return (nil, Self.lastError()?.displayText ?? "冲突恢复调用失败")
        }
        guard FFIJSON.isSuccess(res) else {
            return (nil, FFIJSON.str(res, "message") ?? "冲突恢复失败")
        }
        let d = FFIJSON.unwrapData(res)
        return (SyncConflictResolveReport(
            strategy: FFIJSON.str(d, "strategy") ?? strategy,
            archivedFiles: FFIJSON.strArray(d, "archivedFiles", "archived_files") ?? [],
            archiveDir: FFIJSON.str(d, "archiveDir", "archive_dir") ?? "",
            mergedInserted: FFIJSON.int(d, "mergedInserted", "merged_inserted") ?? 0,
            mergedUpdated: FFIJSON.int(d, "mergedUpdated", "merged_updated") ?? 0,
            remainingConflicts: FFIJSON.strArray(d, "remainingConflicts", "remaining_conflicts") ?? []
        ), nil)
    }

    func renameGlobalTag(from oldName: String, to newName: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.rename", params: ["old": oldName, "new": newName], journalDir: journalDir)
    }

    func mergeGlobalTag(source: String, into target: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.merge", params: ["src": source, "dst": target], journalDir: journalDir)
    }

    func mergeGlobalTags(sources: [String], into target: String, journalDir: String?) -> [String: Any]? {
        if sources.count == 1, let single = sources.first {
            return mergeGlobalTag(source: single, into: target, journalDir: journalDir)
        }
        return runAction(name: "tag.merge", params: ["sources": sources, "dst": target], journalDir: journalDir)
    }

    func deleteGlobalTag(_ name: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.delete", params: ["name": name], journalDir: journalDir)
    }

    func createTagGroup(
        name: String,
        color: String?,
        tags: [String],
        description: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = ["name": name, "tags": tags]
        if let color, !color.isEmpty { params["color"] = color }
        if let description, !description.isEmpty { params["description"] = description }
        return runAction(name: "taggroup.create", params: params, journalDir: journalDir)
    }

    func updateTagGroup(
        id: String,
        name: String?,
        color: String?,
        tags: [String]?,
        description: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var patch: [String: Any] = [:]
        if let name { patch["name"] = name }
        if let color { patch["color"] = color }
        if let tags { patch["tags"] = tags }
        if let description { patch["description"] = description }
        return runAction(name: "taggroup.update", params: ["id": id, "patch": patch], journalDir: journalDir)
    }

    func deleteTagGroup(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "taggroup.delete", params: ["id": id], journalDir: journalDir)
    }

    func previewRenameBatch(pairs: [(String, String)], renameDisk: Bool = false, journalDir: String? = nil) -> [String: Any]? {
        var params: [String: Any] = ["pairs": pairs.map { [$0.0, $0.1] }]
        if renameDisk { params["rename_disk"] = true }
        return runAction(name: "rename.batch", params: params, dryRun: true, journalDir: journalDir)
    }

    func executeRenameBatch(pairs: [(String, String)], renameDisk: Bool = false, journalDir: String?) -> [String: Any]? {
        runAction(
            name: "rename.batch",
            params: ["pairs": pairs.map { [$0.0, $0.1] }, "rename_disk": renameDisk],
            journalDir: journalDir
        )
    }

    func createSmartFolder(
        name: String,
        conditions: [[String: Any]],
        icon: String = "",
        iconColor: String = "",
        journalDir: String?
    ) -> [String: Any]? {
        runAction(
            name: "smartfolder.create",
            params: ["name": name, "conditions": conditions, "icon": icon, "icon_color": iconColor],
            journalDir: journalDir
        )
    }

    func updateSmartFolder(id: String, patch: [String: Any], journalDir: String?) -> [String: Any]? {
        runAction(name: "smartfolder.update", params: ["sfid": id, "patch": patch], journalDir: journalDir)
    }

    func deleteSmartFolder(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "smartfolder.delete", params: ["sfid": id], journalDir: journalDir)
    }

    func moveFolder(id: String, newParentId: String?, index: Int? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = [
            "fid": id,
            "parent_id": (newParentId?.isEmpty == false) ? newParentId! : NSNull(),
        ]
        if let index { params["index"] = index }
        return runAction(name: "folder.move", params: params, journalDir: journalDir)
    }

    func sortFolders(parentId: String?, orderedIds: [String], journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = ["order": orderedIds]
        if let parentId, !parentId.isEmpty { params["parent_id"] = parentId }
        return runAction(name: "folder.sort", params: params, journalDir: journalDir)
    }

    func setFolderOrderBy(id: String, orderBy: String, increasing: Bool, journalDir: String?) -> [String: Any]? {
        runAction(
            name: "folder.set_order_by",
            params: ["fid": id, "order_by": orderBy, "sort_increase": increasing],
            journalDir: journalDir
        )
    }

    func emptyTrash(ids: [String]? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = [:]
        if let ids, !ids.isEmpty { params["ids"] = ids }
        return runAction(name: "trash.empty", params: params, journalDir: journalDir)
    }

    func relinkMissingItem(id: String, newPath: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "missing.relink", params: ["iid": id, "path": newPath], journalDir: journalDir)
    }

    func createSnapshot(destinationPath: String, journalDir: String? = nil) -> [String: Any]? {
        runAction(name: "snapshot.create", params: ["path": destinationPath], journalDir: journalDir)
    }

    // MARK: - AI Overlays & OKLab Similarity

    @discardableResult
    func setOCRMap(_ map: [String: String]) -> Int {
        guard !map.isEmpty, let jsonStr = FFIJSON.encode(map, context: "setOCRMap") else { return 0 }
        return Int(jsonStr.withCString { trove_lib_set_ocr_json(ptr, $0) })
    }

    @discardableResult
    func replacePeopleMap(_ map: [String: [String]]) -> Int {
        guard let jsonStr = FFIJSON.encode(map, context: "replacePeopleMap") else { return 0 }
        return Int(jsonStr.withCString { trove_lib_replace_people_json(ptr, $0) })
    }

    func oklabSimilar(itemIdx: UInt32, limit: Int = 24) -> [ColorSimilarHit] {
        guard let arr = FFIJSON.decodeArray(trove_lib_oklab_similar_json(ptr, itemIdx, UInt32(max(1, limit)))) else {
            return []
        }
        return arr.compactMap { obj in
            guard let id = FFIJSON.str(obj, "id") else { return nil }
            return ColorSimilarHit(
                idx: FFIJSON.uint32(obj, "idx") ?? UInt32.max,
                id: id,
                distSq: FFIJSON.double(obj, "distSq") ?? 0
            )
        }
    }
}

// MARK: - Gemma Tokenizer Handle

final class TroveGemmaTokenizer: @unchecked Sendable {
    private let ptr: OpaquePointer

    init?(tokenizerJSONPath: String) {
        guard let raw = tokenizerJSONPath.withCString({ trove_gemma_tok_load($0) }) else { return nil }
        self.ptr = raw
    }

    deinit {
        trove_gemma_tok_free(ptr)
    }

    func encode(_ text: String, lowercase: Bool = true, maxLength: Int = 64) -> [Int32] {
        guard maxLength > 0 else { return [] }
        var buf = [Int32](repeating: 0, count: maxLength)
        let n = text.withCString { cStr in
            buf.withUnsafeMutableBufferPointer { outPtr in
                trove_gemma_tok_encode(ptr, cStr, lowercase, maxLength, outPtr.baseAddress)
            }
        }
        return n == maxLength ? buf : Array(buf.prefix(n))
    }
}

// MARK: - Eagle Migration Handle

final class TroveMigrateHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var ptr: OpaquePointer?

    convenience init?(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        options: MigrationStartOptions = MigrationStartOptions()
    ) {
        self.init(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            stateDir: stateDir,
            optionsDict: options.toJSONObject()
        )
    }

    init?(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        optionsDict: [String: Any]?
    ) {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let optsJSON = optionsDict.flatMap { FFIJSON.encode($0, context: "migrate.options") }
        let raw: OpaquePointer? = sourcePath.withCString { srcPtr in
            destinationPath.withCString { dstPtr in
                FFIJSON.withOptionalCString(effectiveStateDir) { statePtr in
                    FFIJSON.withOptionalCString(optsJSON) { optPtr in
                        trove_migrate_eagle_start(srcPtr, dstPtr, statePtr, optPtr)
                    }
                }
            }
        }
        guard let valid = raw else { return nil }
        self.ptr = valid
    }

    static func start(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        options: MigrationStartOptions = MigrationStartOptions()
    ) -> TroveMigrateHandle? {
        TroveMigrateHandle(sourcePath: sourcePath, destinationPath: destinationPath, stateDir: stateDir, options: options)
    }

    deinit {
        let handleToFree: OpaquePointer? = lock.withLock {
            let p = ptr
            ptr = nil
            return p
        }
        if let handleToFree { trove_migrate_free(handleToFree) }
    }

    func pollDict() -> [String: Any]? {
        let raw: UnsafeMutablePointer<CChar>? = lock.withLock { ptr.flatMap(trove_migrate_poll_json) }
        return FFIJSON.decodeDict(raw)
    }

    func poll() -> MigrationPollSnapshot? {
        guard let top = pollDict() else { return nil }
        let d = FFIJSON.unwrapData(top)
        let rep = (d["report"] as? [String: Any]) ?? d

        func strVal(_ keys: String...) -> String? {
            for k in keys {
                if let s = d[k] as? String, !s.isEmpty { return s }
                if let s = rep[k] as? String, !s.isEmpty { return s }
            }
            return nil
        }
        func boolVal(_ keys: String...) -> Bool? {
            for k in keys {
                if let b = d[k] as? Bool { return b }
                if let b = rep[k] as? Bool { return b }
            }
            return nil
        }
        func intVal(_ keys: String...) -> Int {
            for k in keys {
                if let n = d[k] as? NSNumber { return n.intValue }
                if let n = rep[k] as? NSNumber { return n.intValue }
            }
            return 0
        }

        let phase = strVal("phase", "stage") ?? ""
        let rawStatus = strVal("status", "state") ?? ""
        let lowStatus = rawStatus.lowercased()
        let lowPhase = phase.lowercased()
        let errorMessage = strVal("errorMessage", "error_message", "error")
        let cancelled = boolVal("cancelled", "isCancelled", "is_cancelled") ?? (lowStatus == "cancelled" || lowPhase == "cancelled")
        let succeeded = boolVal("succeeded", "ok") ?? (lowStatus == "completed" || lowStatus == "success" || lowPhase == "completed")
        let isDone = boolVal("isDone", "is_done", "done", "finished")
            ?? (succeeded || cancelled || lowStatus == "failed" || lowStatus == "error" || lowPhase == "failed" || errorMessage != nil)
        let status = !rawStatus.isEmpty ? rawStatus : (cancelled ? "cancelled" : (succeeded ? "completed" : (isDone ? "failed" : "running")))

        return MigrationPollSnapshot(
            status: status,
            phase: phase,
            message: strVal("message", "phaseMessage", "phase_message", "detail") ?? errorMessage ?? phase,
            isDone: isDone,
            succeeded: succeeded,
            cancelled: cancelled,
            errorMessage: errorMessage,
            totalItems: intVal("totalItems", "total_items", "sourceItems", "source_items"),
            processedItems: intVal("processedItems", "processed_items", "migratedItems", "migrated_items"),
            clonedFiles: intVal("clonedFiles", "cloned_files"),
            copiedFiles: intVal("copiedFiles", "copied_files"),
            hardlinkedFiles: intVal("hardlinkedFiles", "hardlinked_files"),
            skippedFiles: intVal("skippedFiles", "skipped_files"),
            folderCount: intVal("folderCount", "folder_count", "folders"),
            tagCount: intVal("tagCount", "tag_count", "tags"),
            smartFolderCount: intVal("smartFolderCount", "smart_folder_count", "smartFolders", "smart_folders"),
            v7MetaMigrated: boolVal("v7MetaMigrated", "v7_meta_migrated") ?? false,
            ocrMigratedCount: intVal("ocrMigratedCount", "ocr_migrated_count"),
            aiCacheMigrated: boolVal("aiCacheMigrated", "ai_cache_migrated") ?? false,
            dstPath: strVal("dstPath", "dst_path", "destinationPath", "destination_path"),
            libraryId: strVal("libraryId", "library_id")
        )
    }

    func cancel() {
        lock.withLock {
            if let ptr { trove_migrate_cancel(ptr) }
        }
    }
}

// MARK: - Pure-Rust mmap Vector Engine Handle (v0.8.0: 4 C-ABI Functions)

final class TroveVecIndexHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var ptr: OpaquePointer?
    let dim: UInt32
    let indexDir: String

    init?(indexDir: String, dim: UInt32) {
        guard dim > 0 && dim <= 4096 else { return nil }
        guard let valid = indexDir.withCString({ trove_vec_open($0, dim) }) else { return nil }
        self.ptr = valid
        self.dim = dim
        self.indexDir = indexDir
    }

    deinit {
        close()
    }

    func close() {
        let toFree: OpaquePointer? = lock.withLock {
            let p = ptr
            ptr = nil
            return p
        }
        if let toFree { trove_vec_free(toFree) }
    }

    @discardableResult
    func upsertBatch(itemUids: [UInt64], vectorsFlat: [Float]) -> Int32 {
        let count = itemUids.count
        guard count > 0, vectorsFlat.count == count * Int(dim) else { return 0 }
        return lock.withLock {
            guard let ptr else { return -1 }
            return itemUids.withUnsafeBufferPointer { uBuf in
                vectorsFlat.withUnsafeBufferPointer { vBuf in
                    trove_vec_upsert_batch(ptr, uBuf.baseAddress, vBuf.baseAddress, count, dim)
                }
            }
        }
    }

    @discardableResult
    func removeBatch(itemUids: [UInt64]) -> Int32 {
        guard !itemUids.isEmpty else { return 0 }
        return lock.withLock {
            guard let ptr else { return -1 }
            return itemUids.withUnsafeBufferPointer { uBuf in
                trove_vec_upsert_batch(ptr, uBuf.baseAddress, nil, uBuf.count, dim)
            }
        }
    }

    @discardableResult
    func compact() -> Int32 {
        lock.withLock {
            guard let ptr else { return -1 }
            return trove_vec_upsert_batch(ptr, nil, nil, 0, dim)
        }
    }

    private func vecQueryData(
        queryVec: [Float]? = nil,
        reqObj: [String: Any],
        context: String
    ) -> [String: Any]? {
        guard let reqStr = FFIJSON.encode(reqObj, context: context) else { return nil }
        let dict: [String: Any]? = lock.withLock {
            guard let ptr else { return nil }
            let raw: UnsafeMutablePointer<CChar>? = reqStr.withCString { rPtr in
                if let queryVec {
                    return queryVec.withUnsafeBufferPointer { qBuf in
                        trove_vec_search_scoped_rrf(ptr, qBuf.baseAddress, dim, rPtr)
                    }
                }
                return trove_vec_search_scoped_rrf(ptr, nil, dim, rPtr)
            }
            return FFIJSON.decodeDict(raw)
        }
        guard FFIJSON.isSuccess(dict), let data = dict?["data"] as? [String: Any] else { return nil }
        return data
    }

    func stats() -> TroveVecStats? {
        guard let d = vecQueryData(reqObj: ["mode": "stats"], context: "vec.stats") else { return nil }
        return TroveVecStats(
            dim: FFIJSON.int(d, "dim") ?? Int(dim),
            totalSlots: FFIJSON.int(d, "totalSlots") ?? 0,
            aliveCount: FFIJSON.int(d, "aliveCount") ?? 0,
            tombstones: FFIJSON.int(d, "tombstones") ?? 0,
            walPending: FFIJSON.int(d, "walPending") ?? 0,
            binaryBytes: FFIJSON.int(d, "binaryBytes") ?? 0,
            mmapBytes: FFIJSON.int(d, "mmapBytes") ?? 0
        )
    }

    func searchScopedRRF(
        queryVec: [Float],
        topK: Int = 240,
        coarseK: Int = 2048,
        minScore: Float? = nil,
        allowedUids: [UInt64]? = nil,
        lexicalUids: [UInt64]? = nil,
        rrfK: Float = 60.0,
        vecWeight: Float = 1.15,
        lexWeight: Float = 0.85
    ) -> [TroveVecSearchHit] {
        guard queryVec.count == Int(dim) else { return [] }
        var reqObj: [String: Any] = [
            "topK": max(1, min(5000, topK)),
            "coarseK": max(64, min(50_000, coarseK)),
            "rrfK": max(1.0, rrfK),
            "vecWeight": max(0.0, vecWeight),
            "lexWeight": max(0.0, lexWeight),
        ]
        if let minScore, minScore.isFinite { reqObj["minScore"] = minScore }
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        if let lexicalUids, !lexicalUids.isEmpty { reqObj["lexicalUids"] = lexicalUids }
        guard let data = vecQueryData(queryVec: queryVec, reqObj: reqObj, context: "vec.searchScopedRRF"),
              let hitsArr = FFIJSON.dictArray(data, "hits")
        else { return [] }

        return Self.parseSearchHits(hitsArr)
    }

    private static func parseSearchHits(_ hitsArr: [[String: Any]]) -> [TroveVecSearchHit] {
        hitsArr.compactMap { h in
            guard let uid = FFIJSON.uint64(h, "itemUid", "uid") else { return nil }
            return TroveVecSearchHit(
                itemUid: uid,
                score: FFIJSON.float(h, "score") ?? 0,
                cosine: FFIJSON.float(h, "cosine"),
                vecRank: FFIJSON.int(h, "vecRank", "vec_rank"),
                ftsRank: FFIJSON.int(h, "ftsRank", "fts_rank")
            )
        }
    }

    /// Deterministic non-zero 64-bit UID for partitioned video keyframe vector indices (`kf:<assetId>:<frameIdx>`).
    @inline(__always)
    static func keyframeUid(assetId: String, frameIdx: Int) -> UInt64 {
        TroveLibraryHandle.itemUid(forId: "kf:\(assetId):\(frameIdx)")
    }

    /// Deterministic non-zero 64-bit UID for partitioned face vector indices (`face:<faceId>`).
    @inline(__always)
    static func faceUid(faceId: String) -> UInt64 {
        TroveLibraryHandle.itemUid(forId: "face:\(faceId)")
    }

    func getVector(itemUid: UInt64) -> [Float]? {
        guard let data = vecQueryData(
            reqObj: ["mode": "get_vector", "itemUid": itemUid],
            context: "vec.getVector"
        ),
              FFIJSON.bool(data, "found") == true,
              let rawVec = FFIJSON.numArray(data, "vector"),
              rawVec.count == Int(dim)
        else { return nil }
        return rawVec.map(\.floatValue)
    }

    /// Batch dequantized vector lookup (`mode = "get_vectors_batch"`), automatically chunked into
    /// `<= 2048` UID requests per C-ABI call.
    func getVectorsBatch(uids: [UInt64]) -> [UInt64: [Float]] {
        guard !uids.isEmpty else { return [:] }
        var seen = Set<UInt64>(minimumCapacity: uids.count)
        var unique: [UInt64] = []
        unique.reserveCapacity(uids.count)
        for u in uids where seen.insert(u).inserted {
            unique.append(u)
        }

        let maxBatch = 2048
        let expectedDim = Int(dim)
        var result: [UInt64: [Float]] = [:]
        result.reserveCapacity(unique.count)

        var start = 0
        while start < unique.count {
            let end = min(start + maxBatch, unique.count)
            let chunk = Array(unique[start..<end])
            start = end
            guard let data = vecQueryData(
                reqObj: ["mode": "get_vectors_batch", "itemUids": chunk],
                context: "vec.getVectorsBatch"
            ),
                  let vecsDict = FFIJSON.dict(data, "vectors")
            else { continue }

            for (key, rawVal) in vecsDict {
                guard let uid = UInt64(key),
                      let nums = rawVal as? [NSNumber],
                      nums.count == expectedDim
                else { continue }
                result[uid] = nums.map(\.floatValue)
            }
        }
        return result
    }

    /// Positive/negative visual recipe search (`w₁·A + w₂·B - w₃·C`) and moodboard centroid retrieval
    /// (`mode = "recipe_search"`), with optional normalized text-vector overlay and Hybrid RRF.
    func recipeSearch(
        terms: [TroveVecRecipeTerm],
        textVec: [Float]? = nil,
        textWeight: Float = 1.0,
        excludeTermUids: Bool = true,
        topK: Int = 240,
        coarseK: Int = 2048,
        minScore: Float? = nil,
        allowedUids: [UInt64]? = nil,
        lexicalUids: [UInt64]? = nil,
        rrfK: Float = 60.0,
        vecWeight: Float = 1.15,
        lexWeight: Float = 0.85
    ) -> TroveVecRecipeSearchResult {
        if let textVec, textVec.count != Int(dim) {
            return TroveVecRecipeSearchResult(hits: [], missingUids: [])
        }
        let termsJSON: [[String: Any]] = terms.map { term in
            [
                "itemUid": term.itemUid,
                "weight": term.weight.isFinite ? Double(term.weight) : 0.0,
            ]
        }
        var reqObj: [String: Any] = [
            "mode": "recipe_search",
            "terms": termsJSON,
            "excludeTermUids": excludeTermUids,
            "topK": max(1, min(5000, topK)),
            "coarseK": max(64, min(50_000, coarseK)),
            "rrfK": rrfK.isFinite ? max(1.0, Double(rrfK)) : 60.0,
            "vecWeight": vecWeight.isFinite ? max(0.0, Double(vecWeight)) : 1.15,
            "lexWeight": lexWeight.isFinite ? max(0.0, Double(lexWeight)) : 0.85,
        ]
        if textWeight.isFinite {
            reqObj["textWeight"] = Double(textWeight)
        }
        if let minScore, minScore.isFinite { reqObj["minScore"] = Double(minScore) }
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        if let lexicalUids, !lexicalUids.isEmpty { reqObj["lexicalUids"] = lexicalUids }

        guard let data = vecQueryData(queryVec: textVec, reqObj: reqObj, context: "vec.recipeSearch") else {
            return TroveVecRecipeSearchResult(hits: [], missingUids: [])
        }
        let hits = Self.parseSearchHits(FFIJSON.dictArray(data, "hits") ?? [])
        let missing = (FFIJSON.numArray(data, "missingUids", "missing_uids") ?? []).map(\.uint64Value)
        return TroveVecRecipeSearchResult(hits: hits, missingUids: missing)
    }

    /// Deterministic greedy semantic clustering of a UID subset into Moodboard frames (`mode = "cluster_uids"`).
    func clusterUids(
        _ itemUids: [UInt64],
        threshold: Float = 0.72,
        maxClusters: Int = 12
    ) -> TroveVecClusterResult {
        guard !itemUids.isEmpty else {
            return TroveVecClusterResult(clusters: [], unclusteredUids: [])
        }
        let safeThreshold: Double = threshold.isFinite ? Double(max(0.0, min(1.0, threshold))) : 0.72
        let reqObj: [String: Any] = [
            "mode": "cluster_uids",
            "itemUids": itemUids,
            "threshold": safeThreshold,
            "maxClusters": max(0, min(512, maxClusters)),
        ]
        guard let data = vecQueryData(reqObj: reqObj, context: "vec.clusterUids") else {
            return TroveVecClusterResult(clusters: [], unclusteredUids: itemUids)
        }
        let rawClusters = FFIJSON.dictArray(data, "clusters") ?? []
        let clusters: [TroveVecCluster] = rawClusters.compactMap { c in
            guard let rawUids = FFIJSON.numArray(c, "uids"), rawUids.count >= 2 else { return nil }
            let uids = rawUids.map(\.uint64Value)
            let centroid = FFIJSON.uint64(c, "centroidUid", "centroid_uid") ?? uids[0]
            let avgScore = FFIJSON.float(c, "avgScore", "avg_score") ?? 0
            return TroveVecCluster(uids: uids, centroidUid: centroid, avgScore: avgScore)
        }
        let unclustered = (FFIJSON.numArray(data, "unclusteredUids", "unclustered_uids") ?? []).map(\.uint64Value)
        return TroveVecClusterResult(clusters: clusters, unclusteredUids: unclustered)
    }

    func findNearDuplicates(
        threshold: Float = 0.93,
        maxGroups: Int = 200,
        allowedUids: [UInt64]? = nil
    ) -> [TroveVecNearDuplicateGroup] {
        var reqObj: [String: Any] = [
            "mode": "near_duplicates",
            "threshold": max(0.0, min(1.0, threshold)),
            "maxGroups": max(1, min(5000, maxGroups)),
        ]
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        guard let data = vecQueryData(reqObj: reqObj, context: "vec.findNearDuplicates"),
              let groupsArr = FFIJSON.dictArray(data, "groups")
        else { return [] }

        return groupsArr.compactMap { g in
            guard let rawUids = FFIJSON.numArray(g, "uids"), rawUids.count >= 2 else { return nil }
            let avgScore = FFIJSON.float(g, "avgScore") ?? 0
            return TroveVecNearDuplicateGroup(
                uids: rawUids.map(\.uint64Value),
                avgScore: avgScore,
                minScore: FFIJSON.float(g, "minScore") ?? avgScore
            )
        }
    }
}
