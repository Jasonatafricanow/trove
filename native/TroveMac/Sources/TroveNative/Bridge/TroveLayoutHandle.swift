import CTroveFFI
import Foundation

/// Bitmask constants matching `trove_types::taxonomy::AssetTraits` low 32 bits (`TroveCardRectV4.media_flags`).
/// Bits `0..=6` preserve v0.8.0 `MEDIA_FLAG_*` exact bit positions; bits `7..=31` cover hot-path wall rendering & badges.
enum TroveMediaFlags {
    // --- Bits 0..=6 (immutable v0.8.0 parity) ---
    static let animated: UInt32           = 1 << 0
    static let hdr: UInt32                = 1 << 1
    static let wideGamut: UInt32          = 1 << 2
    static let raw: UInt32                = 1 << 3
    static let hasAlpha: UInt32           = 1 << 4
    static let hasGPS: UInt32             = 1 << 5
    static let hasAI: UInt32              = 1 << 6

    // --- Bits 7..=31 (v0.9.0 hot-path render & badge subset) ---
    static let vector: UInt32             = 1 << 7
    static let pixelArt: UInt32           = 1 << 8
    static let tileable: UInt32           = 1 << 9
    static let multiArtboard: UInt32      = 1 << 10
    static let rawJpgPair: UInt32         = 1 << 11
    static let logColorSpace: UInt32      = 1 << 12
    static let vfxOverlay: UInt32         = 1 << 13
    static let interactiveMotion: UInt32  = 1 << 14
    static let imageSequence: UInt32      = 1 << 15
    static let audioWaveform: UInt32      = 1 << 16
    static let audioStems: UInt32         = 1 << 17
    static let hasTranscript: UInt32      = 1 << 18
    static let scene3D: UInt32            = 1 << 19
    static let pbrMaterial: UInt32        = 1 << 20
    static let hdri360: UInt32            = 1 << 21
    static let lut3D: UInt32              = 1 << 22
    static let variableFont: UInt32       = 1 << 23
    static let fontFamily: UInt32         = 1 << 24
    static let promptTemplate: UInt32     = 1 << 25
    static let codeSnippet: UInt32        = 1 << 26
    static let ebookSpread: UInt32        = 1 << 27
    static let archiveInspectable: UInt32 = 1 << 28
    static let webBookmark: UInt32        = 1 << 29
    static let isCompound: UInt32         = 1 << 30
    static let isVirtual: UInt32          = 1 << 31
}

/// Zero-allocation O(1) lookup table backed by `AssetTaxonomy` (runtime-hydrated from `summary_json["extTable"]`
/// with compiled 184-entry static fallback matching `trove-types::KNOWN_EXT_TABLE`).
enum TroveExtCodeTable {
    @inline(__always)
    static func uppercasedExt(for code: UInt16) -> String? {
        AssetTaxonomy.uppercasedExt(forCode: code)
    }
}

extension TroveCardRect {
    /// Byte 47 of locked 52-byte `TroveCardRect` (`domain_repr`: bits `0..3` domain, `4..5` representation).
    @inline(__always)
    var domainReprByte: UInt8 { domain_repr }

    /// Byte 50 of locked 52-byte `TroveCardRect` (`grammar_compound`: bits `0..3` grammar, `4..7` compound kind).
    @inline(__always)
    var grammarCompoundByte: UInt8 { grammar_compound }

    /// Byte 51 of locked 52-byte `TroveCardRect` (`traits_lo8`: low 8 bits of `AssetTraits`).
    @inline(__always)
    var traitsLo8Byte: UInt8 { traits_lo8 }

    @inline(__always)
    var assetDomain: AssetDomain {
        AssetDomain(rawValue: domain_repr & 0x0F) ?? .unknown
    }

    @inline(__always)
    var representation: AssetRepresentation {
        AssetRepresentation(rawValue: (domain_repr >> 4) & 0x03) ?? .atomic
    }

    @inline(__always)
    var cardGrammar: CardGrammar {
        CardGrammar(rawValue: grammar_compound & 0x0F) ?? .visualCanvas
    }

    @inline(__always)
    var compoundKind: CompoundKind {
        CompoundKind(rawValue: (grammar_compound >> 4) & 0x0F) ?? .none
    }
}

extension TroveCardRectV4 {
    /// Byte 70 of locked 72-byte `TroveCardRectV4` (`domain_repr`: bits `0..3` domain, `4..5` representation).
    @inline(__always)
    var domainReprByte: UInt8 { domain_repr }

    /// Byte 71 of locked 72-byte `TroveCardRectV4` (`grammar_compound`: bits `0..3` grammar, `4..7` compound kind).
    @inline(__always)
    var grammarCompoundByte: UInt8 { grammar_compound }

    /// Raw packed domain (`0..=8`) from byte 70 without lazy extension fallback.
    @inline(__always)
    var rawAssetDomain: AssetDomain {
        AssetDomain(rawValue: domain_repr & 0x0F) ?? .unknown
    }

    /// Resolved `AssetDomain` (`1..=8`), lazily falling back to `ext_code` / `media_kind` when `domain == 0`.
    @inline(__always)
    var assetDomain: AssetDomain {
        let raw = rawAssetDomain
        if raw != .unknown { return raw }
        if ext_code != 0, let ext = AssetTaxonomy.lowercasedExt(forCode: ext_code) {
            let inferred = AssetTaxonomy.domain(forExt: ext)
            if inferred != .unknown { return inferred }
        }
        switch media_kind {
        case MediaKind.image.rawValue, MediaKind.design.rawValue, MediaKind.raw.rawValue: return .visual2d
        case MediaKind.video.rawValue: return .motionVideo
        case MediaKind.audio.rawValue: return .audioSound
        case MediaKind.model3d.rawValue: return .spatial3d
        case MediaKind.font.rawValue: return .typography
        case MediaKind.doc.rawValue: return .textCode
        default: return .unknown
        }
    }

    /// Storage carrier representation (`0=atomic, 1=compound, 2=virtual, 3=reference`).
    @inline(__always)
    var representation: AssetRepresentation {
        AssetRepresentation(rawValue: (domain_repr >> 4) & 0x03) ?? .atomic
    }

    /// Heterogeneous GPU card grammar (`0..=7`).
    @inline(__always)
    var cardGrammar: CardGrammar {
        CardGrammar(rawValue: grammar_compound & 0x0F) ?? .visualCanvas
    }

    /// Multi-file compound bundle kind (`0..=15`).
    @inline(__always)
    var compoundKind: CompoundKind {
        CompoundKind(rawValue: (grammar_compound >> 4) & 0x0F) ?? .none
    }

    /// Low 32-bit render/badge traits mirrored from `TroveCardRectV4.media_flags`.
    @inline(__always)
    var renderTraits: AssetTraits {
        AssetTraits(low32: media_flags)
    }

    @inline(__always)
    var isCompound: Bool {
        representation == .compound
            || (media_flags & TroveMediaFlags.isCompound) != 0
            || compoundKind != .none
    }

    @inline(__always)
    var isVirtual: Bool {
        representation == .virtual
            || (media_flags & TroveMediaFlags.isVirtual) != 0
    }

    @inline(__always)
    static func fromLegacy(_ r: TroveCardRect) -> TroveCardRectV4 {
        var mflags: UInt32 = UInt32(r.traits_lo8)
        if (r.flags & (1 << 2)) != 0 { mflags |= TroveMediaFlags.hasAlpha }
        if r.media_kind == MediaKind.raw.rawValue { mflags |= TroveMediaFlags.raw }
        var out = TroveCardRectV4()
        out.item_uid = 0
        out.y = Double(r.y)
        out.item_idx = r.item_idx
        out.x = r.x
        out.w = r.w
        out.h = r.h
        out.aspect = r.aspect
        out.duration = r.duration
        out.width_px = r.width_px
        out.height_px = r.height_px
        out.media_flags = mflags
        out.ext_code = 0
        out.stack_count = r.stack_count
        out.thumb_max_dim = r.thumb_max_dim
        out.r = r.r
        out.g = r.g
        out.b = r.b
        out.has_thumb = r.has_thumb
        out.star = r.star
        out.is_deleted = r.is_deleted
        out.media_kind = r.media_kind
        out.flags = r.flags
        out.triage_flag = r.triage_flag
        out.focal_x = 128
        out.focal_y = 128
        out.rotation_q = 0
        out.domain_repr = r.domain_repr
        out.grammar_compound = r.grammar_compound
        return out
    }

    @inline(__always)
    func toLegacyRect() -> TroveCardRect {
        var out = TroveCardRect()
        out.item_idx = item_idx
        out.x = x
        out.y = Float(y)
        out.w = w
        out.h = h
        out.aspect = aspect
        out.r = r
        out.g = g
        out.b = b
        out.has_thumb = has_thumb
        out.star = star
        out.is_deleted = is_deleted
        out.media_kind = media_kind
        out.flags = flags
        out.duration = duration
        out.width_px = width_px
        out.height_px = height_px
        out.stack_count = stack_count
        out.triage_flag = triage_flag
        out.domain_repr = domain_repr
        out.thumb_max_dim = thumb_max_dim
        out.grammar_compound = grammar_compound
        out.traits_lo8 = UInt8(truncatingIfNeeded: media_flags)
        return out
    }

    /// Normalized focal point `(fx, fy)` in `[0, 1]` (`(0.5, 0.5)` when centered/default `128`).
    @inline(__always)
    var normalizedFocalX: Float {
        focal_x == 128 ? 0.5 : (Float(focal_x) / 255.0)
    }

    @inline(__always)
    var normalizedFocalY: Float {
        focal_y == 128 ? 0.5 : (Float(focal_y) / 255.0)
    }
}

struct LayoutSectionHeader: Sendable, Identifiable {
    let key: String
    let label: String
    let y64: Double
    let h: Float
    let itemCount: Int
    let firstRectIdx: Int
    let collapsed: Bool
    var y: Float { Float(y64) }
    var id: String { key }

    init(
        key: String,
        label: String,
        y64: Double,
        h: Float,
        itemCount: Int,
        firstRectIdx: Int,
        collapsed: Bool
    ) {
        self.key = key
        self.label = label
        self.y64 = y64
        self.h = h
        self.itemCount = itemCount
        self.firstRectIdx = firstRectIdx
        self.collapsed = collapsed
    }

    init(
        key: String,
        label: String,
        y: Float,
        h: Float,
        itemCount: Int,
        firstRectIdx: Int,
        collapsed: Bool
    ) {
        self.key = key
        self.label = label
        self.y64 = Double(y)
        self.h = h
        self.itemCount = itemCount
        self.firstRectIdx = firstRectIdx
        self.collapsed = collapsed
    }
}

final class TroveLayoutHandle: @unchecked Sendable {
    /// Non-nil for legacy V3 layouts (used by `computeLayoutV3` and Verify); nil for pure V4 layouts.
    let ptr: UnsafeMutablePointer<TroveLayoutResult>?

    /// High-precision V4 backing storage (`f64` Y coordinates, `u64 item_uid`, `ext_code`, `focal_x/y`, `media_flags`).
    private let v4RectsStorage: [TroveCardRectV4]?
    private let v4TotalHeight: Double
    private let v4Cols: Int
    private let v4BucketH: Double
    private let v4BucketOffsets: [UInt32]
    private let v4BucketIndices: [UInt32]
    private let v4ItemToRectPos: [UInt32]

    private let sectionsLock = NSLock()
    private var cachedSections: [LayoutSectionHeader]?
    private var cachedLegacyRects: [TroveCardRect]?

    var isV4: Bool { v4RectsStorage != nil }

    init(ptr: UnsafeMutablePointer<TroveLayoutResult>) {
        self.ptr = ptr
        self.v4RectsStorage = nil
        self.v4TotalHeight = Double(ptr.pointee.total_height)
        self.v4Cols = Int(ptr.pointee.cols)
        self.v4BucketH = Double(max(1.0, ptr.pointee.bucket_h))
        self.v4BucketOffsets = []
        self.v4BucketIndices = []
        self.v4ItemToRectPos = []
    }

    init(
        v4Rects: [TroveCardRectV4],
        totalHeight64: Double,
        cols: Int,
        captionHeight: Float,
        modeRaw: UInt8,
        itemCapacity: Int,
        sections: [LayoutSectionHeader] = []
    ) {
        self.ptr = nil
        self.v4RectsStorage = v4Rects
        self.v4TotalHeight = max(0.0, totalHeight64)
        self.v4Cols = max(1, cols)

        let built = Self.buildSpatialBucketsV4(
            rects: v4Rects,
            totalHeight64: totalHeight64,
            captionHeight: captionHeight,
            modeRaw: modeRaw,
            cols: max(1, cols)
        )
        self.v4BucketH = built.bucketH
        self.v4BucketOffsets = built.offsets
        self.v4BucketIndices = built.indices

        var maxIdx = max(0, itemCapacity - 1)
        for r in v4Rects {
            let idx = Int(r.item_idx)
            if idx > maxIdx { maxIdx = idx }
        }
        var rev = [UInt32](repeating: UInt32.max, count: v4Rects.isEmpty ? 0 : (maxIdx + 1))
        for (pos, r) in v4Rects.enumerated() {
            let idx = Int(r.item_idx)
            if idx < rev.count {
                rev[idx] = UInt32(pos)
            }
        }
        self.v4ItemToRectPos = rev
        self.cachedSections = sections
    }

    deinit {
        if let ptr {
            trove_layout_free(ptr)
        }
    }

    private static func buildSpatialBucketsV4(
        rects: [TroveCardRectV4],
        totalHeight64: Double,
        captionHeight: Float,
        modeRaw: UInt8,
        cols: Int
    ) -> (offsets: [UInt32], indices: [UInt32], bucketH: Double) {
        guard !rects.isEmpty else {
            return ([0], [], 512.0)
        }
        let extraH = modeRaw == 3 ? 0.0 : Double(max(0.0, captionHeight))
        var maxY = max(0.0, totalHeight64)
        for r in rects {
            let end = r.y + Double(r.h) + extraH
            if end > maxY { maxY = end }
        }
        if !maxY.isFinite { maxY = 0.0 }
        let avgRows = max(1.0, Double(rects.count) / Double(max(1, cols)))
        let avgRowH = max(16.0, maxY / avgRows)
        var bucketH = min(512.0, max(96.0, avgRowH * 3.0))
        if maxY / bucketH > 65530.0 {
            bucketH = max(1.0, ceil(maxY / 65530.0))
        }
        let invBucketH = 1.0 / bucketH
        let bucketCount = min(65536, max(1, Int(maxY * invBucketH) + 1))
        let lastB = bucketCount - 1

        var counts = [UInt32](repeating: 0, count: bucketCount)
        counts.withUnsafeMutableBufferPointer { cBuf in
            guard let cPtr = cBuf.baseAddress else { return }
            rects.withUnsafeBufferPointer { rBuf in
                guard let rPtr = rBuf.baseAddress else { return }
                for i in 0..<rBuf.count {
                    let r = rPtr[i]
                    let y0 = max(0.0, r.y)
                    let y1 = max(y0, r.y + Double(r.h) + extraH)
                    let b0 = min(lastB, Int(y0 * invBucketH))
                    let b1 = min(lastB, Int(y1 * invBucketH))
                    if b0 == b1 {
                        cPtr[b0] &+= 1
                    } else {
                        for b in b0...b1 {
                            cPtr[b] &+= 1
                        }
                    }
                }
            }
        }

        var offsets = [UInt32](repeating: 0, count: bucketCount + 1)
        var running: UInt32 = 0
        for b in 0..<bucketCount {
            offsets[b] = running
            running = running &+ counts[b]
        }
        offsets[bucketCount] = running

        var cursor = Array(offsets.prefix(bucketCount))
        var indices = [UInt32](repeating: 0, count: Int(running))
        indices.withUnsafeMutableBufferPointer { iBuf in
            cursor.withUnsafeMutableBufferPointer { curBuf in
                rects.withUnsafeBufferPointer { rBuf in
                    guard let iPtr = iBuf.baseAddress,
                          let curPtr = curBuf.baseAddress,
                          let rPtr = rBuf.baseAddress
                    else { return }
                    let iLen = iBuf.count
                    for ri in 0..<rBuf.count {
                        let r = rPtr[ri]
                        let y0 = max(0.0, r.y)
                        let y1 = max(y0, r.y + Double(r.h) + extraH)
                        let b0 = min(lastB, Int(y0 * invBucketH))
                        let b1 = min(lastB, Int(y1 * invBucketH))
                        let riU32 = UInt32(ri)
                        if b0 == b1 {
                            let pos = Int(curPtr[b0])
                            if pos < iLen {
                                iPtr[pos] = riU32
                                curPtr[b0] = UInt32(pos + 1)
                            }
                        } else {
                            for b in b0...b1 {
                                let pos = Int(curPtr[b])
                                if pos < iLen {
                                    iPtr[pos] = riU32
                                    curPtr[b] = UInt32(pos + 1)
                                }
                            }
                        }
                    }
                }
            }
        }
        return (offsets, indices, bucketH)
    }

    var totalHeight64: Double {
        if v4RectsStorage != nil {
            return v4TotalHeight
        }
        return Double(ptr?.pointee.total_height ?? 0.0)
    }

    var totalHeight: Float {
        Float(totalHeight64)
    }

    var cols: Int {
        if v4RectsStorage != nil {
            return v4Cols
        }
        return Int(ptr?.pointee.cols ?? 1)
    }

    var count: Int {
        if let v4 = v4RectsStorage {
            return v4.count
        }
        return Int(ptr?.pointee.len ?? 0)
    }

    var firstItemIdx: UInt32? {
        if let v4 = v4RectsStorage {
            return v4.first?.item_idx
        }
        return withRects { $0.first?.item_idx }
    }

    func itemIdx(at pos: Int) -> UInt32? {
        guard pos >= 0 else { return nil }
        if let v4 = v4RectsStorage {
            return pos < v4.count ? v4[pos].item_idx : nil
        }
        return withRects { rs in
            pos < rs.count ? rs[pos].item_idx : nil
        }
    }

    var bucketH: Float {
        Float(bucketH64)
    }

    var bucketH64: Double {
        if v4RectsStorage != nil {
            return max(1.0, v4BucketH)
        }
        return Double(max(1.0, ptr?.pointee.bucket_h ?? 512.0))
    }

    var bucketCount: Int {
        if v4RectsStorage != nil {
            return max(0, v4BucketOffsets.count - 1)
        }
        return Int(ptr?.pointee.bucket_count ?? 0)
    }

    /// Zero-copy view into V4 rects (empty when created from legacy V3 `ptr`).
    func withRectsV4<R>(_ body: (UnsafeBufferPointer<TroveCardRectV4>) throws -> R) rethrows -> R {
        if let v4 = v4RectsStorage {
            return try v4.withUnsafeBufferPointer(body)
        }
        return try body(UnsafeBufferPointer(start: nil, count: 0))
    }

    /// Scoped zero-copy view into Rust-owned V3 layout rects (or lazily adapted buffer for V4 handles).
    /// Replaces the old escaping `rects` property to guarantee buffer lifetime safety.
    func withRects<R>(_ body: (UnsafeBufferPointer<TroveCardRect>) throws -> R) rethrows -> R {
        if let ptr {
            return try withExtendedLifetime(self) {
                try body(UnsafeBufferPointer(start: ptr.pointee.rects, count: Int(ptr.pointee.len)))
            }
        }
        let arr: [TroveCardRect] = sectionsLock.withLock {
            if let existing = cachedLegacyRects { return existing }
            let built = v4RectsStorage?.map { $0.toLegacyRect() } ?? []
            cachedLegacyRects = built
            return built
        }
        return try arr.withUnsafeBufferPointer(body)
    }

    var sections: [LayoutSectionHeader] {
        if v4RectsStorage != nil {
            return sectionsLock.withLock { cachedSections ?? [] }
        }
        guard let ptr else { return [] }
        let cnt = Int(ptr.pointee.section_count)
        guard cnt > 0, let base = ptr.pointee.sections else { return [] }
        return sectionsLock.withLock {
            if let cachedSections { return cachedSections }
            var out: [LayoutSectionHeader] = []
            out.reserveCapacity(cnt)
            for i in 0..<cnt {
                let s = base[i]
                let key = s.key_ptr.map { String(cString: $0) } ?? ""
                let label = s.label_ptr.map { String(cString: $0) } ?? key
                out.append(LayoutSectionHeader(
                    key: key,
                    label: label,
                    y64: Double(s.y),
                    h: s.h,
                    itemCount: Int(s.item_count),
                    firstRectIdx: Int(s.first_rect_idx),
                    collapsed: s.collapsed != 0
                ))
            }
            cachedSections = out
            return out
        }
    }

    /// O(1) lookup from `item_idx` to index inside `rects` / `v4Rects`.
    func rectPosition(for itemIdx: UInt32) -> Int? {
        if v4RectsStorage != nil {
            let idx = Int(itemIdx)
            guard idx >= 0 && idx < v4ItemToRectPos.count else { return nil }
            let p = v4ItemToRectPos[idx]
            guard p != UInt32.max else { return nil }
            let pos = Int(p)
            return pos < count ? pos : nil
        }
        guard let ptr, let mapPtr = ptr.pointee.item_to_rect_pos else { return nil }
        let idx = Int(itemIdx)
        guard idx >= 0 && idx < ptr.pointee.item_to_rect_len else { return nil }
        let p = mapPtr[idx]
        guard p != UInt32.max else { return nil }
        let pos = Int(p)
        return pos < count ? pos : nil
    }

    func rectV4(at pos: Int) -> TroveCardRectV4? {
        guard pos >= 0 && pos < count else { return nil }
        if let v4 = v4RectsStorage {
            return v4[pos]
        }
        if let ptr, let base = ptr.pointee.rects {
            return TroveCardRectV4.fromLegacy(base[pos])
        }
        return nil
    }

    func rectV4(for itemIdx: UInt32) -> TroveCardRectV4? {
        guard let pos = rectPosition(for: itemIdx) else { return nil }
        return rectV4(at: pos)
    }

    func rect(for itemIdx: UInt32) -> TroveCardRect? {
        guard let pos = rectPosition(for: itemIdx) else { return nil }
        if let v4 = v4RectsStorage {
            return v4[pos].toLegacyRect()
        }
        if let ptr, let base = ptr.pointee.rects {
            return base[pos]
        }
        return nil
    }

    var bucketOffsets: UnsafeBufferPointer<UInt32> {
        guard let ptr else { return UnsafeBufferPointer(start: nil, count: 0) }
        let cnt = Int(ptr.pointee.bucket_count)
        guard cnt > 0, let p = ptr.pointee.bucket_offsets else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: p, count: cnt + 1)
    }

    var bucketIndices: UnsafeBufferPointer<UInt32> {
        guard let ptr else { return UnsafeBufferPointer(start: nil, count: 0) }
        let cnt = Int(ptr.pointee.bucket_indices_len)
        guard cnt > 0, let p = ptr.pointee.bucket_indices else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: p, count: cnt)
    }

    /// Visits every V4 layout rect overlapping `[minY, maxY]` (64-bit `Double` Y precision) once using CSR spatial buckets.
    func forEachVisibleRectV4(
        minY: Double,
        maxY: Double,
        stamp: inout [UInt32],
        stampGen: inout UInt32,
        _ body: (Int, TroveCardRectV4) -> Void
    ) {
        if let v4 = v4RectsStorage {
            let n = v4.count
            guard n > 0 else { return }
            let bCount = max(0, v4BucketOffsets.count - 1)
            guard bCount > 0, !v4BucketIndices.isEmpty else {
                for i in 0..<n {
                    let r = v4[i]
                    if r.y + Double(r.h) >= minY && r.y <= maxY {
                        body(i, r)
                    }
                }
                return
            }

            if stamp.count < n {
                stamp = [UInt32](repeating: 0, count: n)
            }
            stampGen &+= 1
            if stampGen == 0 {
                for i in 0..<stamp.count { stamp[i] = 0 }
                stampGen = 1
            }
            let curStamp = stampGen

            let bh = max(1.0, v4BucketH)
            let b0 = max(0, min(bCount - 1, Int(floor(max(0.0, minY) / bh))))
            let b1 = max(b0, min(bCount - 1, Int(floor(max(0.0, maxY) / bh))))

            stamp.withUnsafeMutableBufferPointer { stampBuf in
                v4.withUnsafeBufferPointer { rBuf in
                    v4BucketOffsets.withUnsafeBufferPointer { offBuf in
                        v4BucketIndices.withUnsafeBufferPointer { idxBuf in
                            guard let stampPtr = stampBuf.baseAddress,
                                  let rPtr = rBuf.baseAddress,
                                  let offPtr = offBuf.baseAddress,
                                  let idxPtr = idxBuf.baseAddress
                            else { return }
                            for b in b0...b1 {
                                let s0 = Int(offPtr[b])
                                let s1 = Int(offPtr[b + 1])
                                if s0 >= s1 { continue }
                                for k in s0..<s1 {
                                    let ri = Int(idxPtr[k])
                                    if stampPtr[ri] == curStamp { continue }
                                    stampPtr[ri] = curStamp
                                    let r = rPtr[ri]
                                    if r.y + Double(r.h) >= minY && r.y <= maxY {
                                        body(ri, r)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return
        }

        // Legacy V3 handle adapter
        forEachVisibleRect(
            minY: Float(minY),
            maxY: Float(maxY),
            stamp: &stamp,
            stampGen: &stampGen
        ) { ri, r in
            body(ri, TroveCardRectV4.fromLegacy(r))
        }
    }

    /// Visits every layout rect overlapping `[minY, maxY]` once using the CSR spatial Y-bucket index.
    func forEachVisibleRect(
        minY: Float,
        maxY: Float,
        stamp: inout [UInt32],
        stampGen: inout UInt32,
        _ body: (Int, TroveCardRect) -> Void
    ) {
        if v4RectsStorage != nil {
            forEachVisibleRectV4(
                minY: Double(minY),
                maxY: Double(maxY),
                stamp: &stamp,
                stampGen: &stampGen
            ) { ri, r4 in
                body(ri, r4.toLegacyRect())
            }
            return
        }

        withRects { rs in
            let n = rs.count
            guard n > 0 else { return }

            let bCount = bucketCount
            let offsets = bucketOffsets
            let indices = bucketIndices
            guard bCount > 0, offsets.count > bCount, !indices.isEmpty else {
                for i in 0..<n {
                    let r = rs[i]
                    if r.y + r.h >= minY && r.y <= maxY {
                        body(i, r)
                    }
                }
                return
            }

            if stamp.count < n {
                stamp = [UInt32](repeating: 0, count: n)
            }
            stampGen &+= 1
            if stampGen == 0 {
                for i in 0..<stamp.count { stamp[i] = 0 }
                stampGen = 1
            }
            let curStamp = stampGen

            let bh = bucketH
            let b0 = max(0, min(bCount - 1, Int(floor(max(0.0, minY) / bh))))
            let b1 = max(b0, min(bCount - 1, Int(floor(max(0.0, maxY) / bh))))

            stamp.withUnsafeMutableBufferPointer { stampBuf in
                guard let stampPtr = stampBuf.baseAddress else { return }
                for b in b0...b1 {
                    let s0 = Int(offsets[b])
                    let s1 = Int(offsets[b + 1])
                    if s0 >= s1 { continue }
                    for k in s0..<s1 {
                        let ri = Int(indices[k])
                        if stampPtr[ri] == curStamp { continue }
                        stampPtr[ri] = curStamp
                        let r = rs[ri]
                        if r.y + r.h >= minY && r.y <= maxY {
                            body(ri, r)
                        }
                    }
                }
            }
        }
    }

    /// O(1) spatial hit-test in 64-bit content coordinates.
    func hitTestItem(x: Float, y: Double) -> UInt32? {
        guard y >= 0 else { return nil }
        if let v4 = v4RectsStorage {
            guard !v4.isEmpty else { return nil }
            let bCount = max(0, v4BucketOffsets.count - 1)
            if bCount > 0, !v4BucketIndices.isEmpty {
                let b = Int(floor(y / max(1.0, v4BucketH)))
                guard b >= 0 && b < bCount else { return nil }
                let s0 = Int(v4BucketOffsets[b])
                let s1 = Int(v4BucketOffsets[b + 1])
                if s0 >= s1 { return nil }
                for k in stride(from: s1 - 1, through: s0, by: -1) {
                    let r = v4[Int(v4BucketIndices[k])]
                    if x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + Double(r.h) {
                        return r.item_idx
                    }
                }
                return nil
            }
            for i in (0..<v4.count).reversed() {
                let r = v4[i]
                if x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + Double(r.h) {
                    return r.item_idx
                }
            }
            return nil
        }

        return withRects { rs in
            let yf = Float(y)
            guard !rs.isEmpty else { return nil }
            let bCount = bucketCount
            let offsets = bucketOffsets
            let indices = bucketIndices

            if bCount > 0, offsets.count > bCount, !indices.isEmpty {
                let b = Int(floor(yf / bucketH))
                guard b >= 0 && b < bCount else { return nil }
                let s0 = Int(offsets[b])
                let s1 = Int(offsets[b + 1])
                if s0 >= s1 { return nil }
                for k in stride(from: s1 - 1, through: s0, by: -1) {
                    let r = rs[Int(indices[k])]
                    if x >= r.x && x <= r.x + r.w && yf >= r.y && yf <= r.y + r.h {
                        return r.item_idx
                    }
                }
                return nil
            }

            for i in (0..<rs.count).reversed() {
                let r = rs[i]
                if x >= r.x && x <= r.x + r.w && yf >= r.y && yf <= r.y + r.h {
                    return r.item_idx
                }
            }
            return nil
        }
    }

    /// Legacy Float convenience overload.
    func hitTestItem(x: Float, y: Float) -> UInt32? {
        hitTestItem(x: x, y: Double(y))
    }

    /// O(K) spatial marquee box query returning item indices overlapping `rect` in content coordinates.
    func itemsIntersecting(rect: CGRect) -> [UInt32] {
        let minX = Float(rect.minX)
        let maxX = Float(rect.maxX)
        let minY64 = Double(rect.minY)
        let maxY64 = Double(rect.maxY)

        if let v4 = v4RectsStorage {
            guard !v4.isEmpty else { return [] }
            let bCount = max(0, v4BucketOffsets.count - 1)
            var out: [UInt32] = []
            if bCount > 0, !v4BucketIndices.isEmpty {
                let bh = max(1.0, v4BucketH)
                let b0 = max(0, min(bCount - 1, Int(floor(max(0.0, minY64) / bh))))
                let b1 = max(b0, min(bCount - 1, Int(floor(max(0.0, maxY64) / bh))))
                var seen = Set<Int>()
                for b in b0...b1 {
                    let s0 = Int(v4BucketOffsets[b])
                    let s1 = Int(v4BucketOffsets[b + 1])
                    if s0 >= s1 { continue }
                    for k in s0..<s1 {
                        let ri = Int(v4BucketIndices[k])
                        if !seen.insert(ri).inserted { continue }
                        let r = v4[ri]
                        if r.x + r.w >= minX && r.x <= maxX && r.y + Double(r.h) >= minY64 && r.y <= maxY64 {
                            out.append(r.item_idx)
                        }
                    }
                }
                return out
            }
            for r in v4 {
                if r.x + r.w >= minX && r.x <= maxX && r.y + Double(r.h) >= minY64 && r.y <= maxY64 {
                    out.append(r.item_idx)
                }
            }
            return out
        }

        return withRects { rs in
            guard !rs.isEmpty else { return [] }
            let minY = Float(minY64)
            let maxY = Float(maxY64)
            let bCount = bucketCount
            let offsets = bucketOffsets
            let indices = bucketIndices

            var out: [UInt32] = []
            if bCount > 0, offsets.count > bCount, !indices.isEmpty {
                let bh = bucketH
                let b0 = max(0, min(bCount - 1, Int(floor(max(0.0, minY) / bh))))
                let b1 = max(b0, min(bCount - 1, Int(floor(max(0.0, maxY) / bh))))
                var seen = Set<Int>()
                for b in b0...b1 {
                    let s0 = Int(offsets[b])
                    let s1 = Int(offsets[b + 1])
                    if s0 >= s1 { continue }
                    for k in s0..<s1 {
                        let ri = Int(indices[k])
                        if !seen.insert(ri).inserted { continue }
                        let r = rs[ri]
                        if r.x + r.w >= minX && r.x <= maxX && r.y + r.h >= minY && r.y <= maxY {
                            out.append(r.item_idx)
                        }
                    }
                }
                return out
            }

            for i in 0..<rs.count {
                let r = rs[i]
                if r.x + r.w >= minX && r.x <= maxX && r.y + r.h >= minY && r.y <= maxY {
                    out.append(r.item_idx)
                }
            }
            return out
        }
    }
}
