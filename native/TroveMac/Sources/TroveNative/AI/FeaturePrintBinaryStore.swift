import Accelerate
import Foundation
@preconcurrency import Vision

/// Compact mmap-friendly binary store for Apple Vision image FeaturePrint vectors:
/// - macOS 14+: `VNGenerateImageFeaturePrintRequestRevision2` (768-d) in `prints_v8_rev2.bin`
/// - macOS 13:  `VNGenerateImageFeaturePrintRequestRevision1` (2048-d) in `prints_v8_rev1.bin`
/// Replaces the legacy 4× bloated JSON+Base64 `prints_v7.archive` while keeping Rev 1 and Rev 2
/// caches strictly isolated by filename, binary header revision, and vector dimensionality.
///
/// Binary layout (little-endian):
/// - `[0..4]`   Magic `"TVFP"` (`0x54, 0x56, 0x46, 0x50`)
/// - `[4..8]`   Format version `UInt32 = 2`
/// - `[8..12]`  Vision request revision `UInt32` (`2` for Rev 2 on macOS 14+, `1` for Rev 1 on macOS 13)
/// - `[12..16]` Vector dimension `UInt32` (`768` for Rev 2, `2048` for Rev 1)
/// - `[16..20]` Entry count `UInt32`
/// - Per entry (`entryCount` times):
///   - `idLen: UInt16` + UTF-8 `itemId` bytes
/// - Followed by contiguous raw L2-normalized `Float32` matrix (`entryCount * dim * 4` bytes).
final class FeaturePrintBinaryStore: @unchecked Sendable {
    static let rev2BinaryFilename = "prints_v8_rev2.bin"
    static let rev1BinaryFilename = "prints_v8_rev1.bin"
    static let legacyArchiveFilename = "prints_v7.archive"

    /// Active Vision FeaturePrint revision: Rev 2 (768-d) on macOS 14+, Rev 1 (2048-d) on macOS 13.
    static var targetRevision: Int {
        if #available(macOS 14.0, *) {
            return VNGenerateImageFeaturePrintRequestRevision2
        }
        return VNGenerateImageFeaturePrintRequestRevision1
    }

    /// Revision-keyed cache filename so Rev 1 (2048-d) and Rev 2 (768-d) files never collide.
    static var binaryFilename: String {
        binaryFilename(forRevision: targetRevision)
    }

    static func binaryFilename(forRevision revision: Int) -> String {
        if #available(macOS 14.0, *), revision == VNGenerateImageFeaturePrintRequestRevision2 {
            return rev2BinaryFilename
        }
        if revision == VNGenerateImageFeaturePrintRequestRevision1 {
            return rev1BinaryFilename
        }
        return "prints_v8_rev\(revision).bin"
    }

    /// Expected vector dimensionality for `targetRevision` (`768` for Rev 2, `2048` for Rev 1).
    static var expectedVectorDimension: Int {
        expectedVectorDimension(forRevision: targetRevision)
    }

    static func expectedVectorDimension(forRevision revision: Int) -> Int {
        if #available(macOS 14.0, *), revision == VNGenerateImageFeaturePrintRequestRevision2 {
            return 768
        }
        if revision == VNGenerateImageFeaturePrintRequestRevision1 {
            return 2048
        }
        return 0
    }

    static func isValidDimension(_ dim: Int, forRevision revision: Int) -> Bool {
        guard dim > 0, dim <= 8192 else { return false }
        let expected = expectedVectorDimension(forRevision: revision)
        return expected > 0 && dim == expected
    }

    static var revisionDisplayLabel: String {
        if #available(macOS 14.0, *) {
            return "Rev 2"
        }
        return "Rev 1"
    }

    private static let magic: [UInt8] = [0x54, 0x56, 0x46, 0x50] // "TVFP"
    private static let formatVersion: UInt32 = 2

    private let lock = NSLock()
    private var idToRow: [String: Int] = [:]
    private var rowIds: [String] = []
    private var matrix: [Float] = [] // row-major, L2-normalized Float32 vectors [count * dim]
    private var dim: Int = 0
    private var storedRevision: Int = FeaturePrintBinaryStore.targetRevision
    private var loadedDir: URL?
    private var generation: UInt64 = 0

    func currentGeneration() -> UInt64 {
        lock.withLock { generation }
    }

    func count() -> Int {
        lock.withLock { rowIds.count }
    }

    func dimension() -> Int {
        lock.withLock { dim }
    }

    func revision() -> Int {
        lock.withLock { storedRevision }
    }

    func contains(_ itemId: String) -> Bool {
        lock.withLock { idToRow[itemId] != nil }
    }

    func vector(for itemId: String) -> [Float]? {
        lock.withLock {
            guard let row = idToRow[itemId], dim > 0 else { return nil }
            let start = row * dim
            let end = start + dim
            guard start >= 0 && end <= matrix.count else { return nil }
            return Array(matrix[start..<end])
        }
    }

    func setVector(
        _ rawVec: [Float],
        for itemId: String,
        expectedDir: URL?,
        expectedGen: UInt64? = nil,
        revision: Int = FeaturePrintBinaryStore.targetRevision
    ) {
        guard !rawVec.isEmpty,
              !itemId.isEmpty,
              revision == Self.targetRevision,
              Self.isValidDimension(rawVec.count, forRevision: revision)
        else { return }
        let vec = AICoreMLSupport.l2Normalize(rawVec)
        lock.withLock {
            if let expectedDir, loadedDir != expectedDir { return }
            if let expectedGen, generation != expectedGen { return }
            guard storedRevision == revision else { return }
            if dim == 0 {
                dim = vec.count
            } else if vec.count != dim {
                return
            }
            if let existingRow = idToRow[itemId] {
                let start = existingRow * dim
                for i in 0..<dim {
                    matrix[start + i] = vec[i]
                }
            } else {
                let row = rowIds.count
                idToRow[itemId] = row
                rowIds.append(itemId)
                matrix.append(contentsOf: vec)
            }
        }
    }

    func matrixSnapshot() -> (ids: [String], matrix: [Float], dim: Int) {
        lock.withLock { (rowIds, matrix, dim) }
    }

    func clear() {
        lock.withLock {
            generation &+= 1
            loadedDir = nil
            idToRow.removeAll()
            rowIds.removeAll()
            matrix.removeAll()
            dim = 0
            storedRevision = Self.targetRevision
        }
    }

    func clearPrints(for dir: URL?) {
        lock.withLock {
            generation &+= 1
            loadedDir = dir
            idToRow.removeAll()
            rowIds.removeAll()
            matrix.removeAll()
            dim = 0
            storedRevision = Self.targetRevision
        }
    }

    /// Computes a Vision FeaturePrint (Rev 2 on macOS 14+, Rev 1 on macOS 13) L2-normalized Float vector.
    static func computeFeaturePrintVectorSync(imagePath: String) -> [Float]? {
        guard let cgImg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: 512) else { return nil }
        return computeFeaturePrintVectorSync(cgImage: cgImg)
    }

    static func computeFeaturePrintVectorSync(cgImage: CGImage) -> [Float]? {
        let req = VNGenerateImageFeaturePrintRequest()
        let rev = targetRevision
        req.revision = rev
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([req])
        } catch {
            fputs("[FeaturePrintBinaryStore] Vision \(revisionDisplayLabel) feature print failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
        guard let obs = req.results?.first as? VNFeaturePrintObservation,
              obs.requestRevision == rev,
              let vec = extractNormalizedFloatVector(from: obs),
              isValidDimension(vec.count, forRevision: rev)
        else { return nil }
        return vec
    }

    /// Extracts raw float features directly from `VNFeaturePrintObservation.data` (no NSKeyedArchiver bloat).
    static func extractNormalizedFloatVector(from obs: VNFeaturePrintObservation) -> [Float]? {
        let count = obs.elementCount
        guard count > 0 else { return nil }
        let data = obs.data
        var vec = [Float](repeating: 0, count: count)
        switch obs.elementType {
        case .float:
            let byteCount = count * MemoryLayout<Float>.size
            guard data.count >= byteCount else { return nil }
            data.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress else { return }
                vec.withUnsafeMutableBytes { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: srcBase, count: byteCount))
                }
            }
        case .double:
            let byteCount = count * MemoryLayout<Double>.size
            guard data.count >= byteCount else { return nil }
            data.withUnsafeBytes { raw in
                for i in 0..<count {
                    let val = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Double>.size, as: Double.self)
                    vec[i] = Float(val)
                }
            }
        default:
            return nil
        }
        return AICoreMLSupport.l2Normalize(vec)
    }

    /// Loads the revision-keyed binary store (`prints_v8_rev2.bin` on macOS 14+, `prints_v8_rev1.bin`
    /// on macOS 13) or seamlessly migrates matching-revision entries from legacy `prints_v7.archive`.
    func load(from dir: URL) -> Int? {
        let activeRev = Self.targetRevision
        let alreadyLoaded: Int? = lock.withLock {
            if loadedDir == dir && storedRevision == activeRev { return rowIds.count }
            generation &+= 1
            loadedDir = dir
            storedRevision = activeRev
            idToRow.removeAll()
            rowIds.removeAll()
            matrix.removeAll()
            dim = 0
            return nil
        }
        if let c = alreadyLoaded { return c }

        let binURL = dir.appendingPathComponent(Self.binaryFilename(forRevision: activeRev))
        if let parsed = Self.readBinaryFile(at: binURL, expectedRevision: activeRev) {
            return commitLoaded(
                ids: parsed.ids,
                matrix: parsed.matrix,
                dim: parsed.dim,
                revision: parsed.revision,
                expectedDir: dir
            )
        }

        // Seamless one-time migration from legacy JSON+Base64 `prints_v7.archive`.
        let legacyURL = dir.appendingPathComponent(Self.legacyArchiveFilename)
        if FileManager.default.fileExists(atPath: legacyURL.path),
           let migrated = Self.migrateLegacyArchive(from: legacyURL, expectedRevision: activeRev)
        {
            if !migrated.ids.isEmpty && migrated.dim > 0 {
                try? Self.writeBinaryFile(
                    ids: migrated.ids,
                    matrix: migrated.matrix,
                    dim: migrated.dim,
                    revision: activeRev,
                    to: binURL
                )
                try? FileManager.default.removeItem(at: legacyURL)
            } else if #available(macOS 14.0, *) {
                try? FileManager.default.removeItem(at: legacyURL)
            }
            return commitLoaded(
                ids: migrated.ids,
                matrix: migrated.matrix,
                dim: migrated.dim,
                revision: activeRev,
                expectedDir: dir
            )
        }

        return lock.withLock { loadedDir == dir ? rowIds.count : nil }
    }

    private func commitLoaded(
        ids: [String],
        matrix loadedMat: [Float],
        dim loadedDim: Int,
        revision loadedRev: Int,
        expectedDir: URL
    ) -> Int? {
        lock.withLock {
            guard loadedDir == expectedDir else { return nil }
            guard loadedRev == Self.targetRevision,
                  storedRevision == loadedRev,
                  Self.isValidDimension(loadedDim, forRevision: loadedRev)
            else {
                return rowIds.count
            }
            if ids.isEmpty || loadedDim <= 0 || loadedMat.count != ids.count * loadedDim {
                return rowIds.count
            }
            if rowIds.isEmpty {
                dim = loadedDim
                rowIds = ids
                matrix = loadedMat
                idToRow.removeAll(keepingCapacity: true)
                idToRow.reserveCapacity(ids.count)
                for (row, iid) in ids.enumerated() {
                    idToRow[iid] = row
                }
            } else if dim == loadedDim {
                for (idx, iid) in ids.enumerated() where idToRow[iid] == nil {
                    let row = rowIds.count
                    idToRow[iid] = row
                    rowIds.append(iid)
                    let s = idx * loadedDim
                    matrix.append(contentsOf: loadedMat[s..<(s + loadedDim)])
                }
            }
            return rowIds.count
        }
    }

    func save(to dir: URL, expectedGen: UInt64? = nil) {
        let snap: (ids: [String], matrix: [Float], dim: Int, revision: Int)? = lock.withLock {
            guard loadedDir == dir else { return nil }
            if let expectedGen, generation != expectedGen { return nil }
            guard Self.isValidDimension(dim, forRevision: storedRevision),
                  !rowIds.isEmpty,
                  matrix.count == rowIds.count * dim
            else { return nil }
            return (rowIds, matrix, dim, storedRevision)
        }
        guard let snap else { return }
        let file = dir.appendingPathComponent(Self.binaryFilename(forRevision: snap.revision))
        do {
            try Self.writeBinaryFile(
                ids: snap.ids,
                matrix: snap.matrix,
                dim: snap.dim,
                revision: snap.revision,
                to: file
            )
        } catch {
            fputs("[FeaturePrintBinaryStore] failed saving binary prints to \(file.path): \(error.localizedDescription)\n", stderr)
        }
    }

    /// Blazing-fast Accelerate SIMD cosine/L2 similarity search against all stored Rev 2 vectors.
    /// Returns ascending Euclidean distance (`sqrt(max(0, 2 - 2*cos))`, comparable to Vision's distance).
    func searchNearest(
        queryVector: [Float],
        excludeItemId: String? = nil,
        allowedIds: Set<String>? = nil,
        limit: Int = 48
    ) -> [(id: String, distance: Float, cosine: Float)] {
        let snap = matrixSnapshot()
        guard !snap.ids.isEmpty, snap.dim == queryVector.count, snap.matrix.count == snap.ids.count * snap.dim else {
            return []
        }
        let q = AICoreMLSupport.l2Normalize(queryVector)
        let n = snap.ids.count
        let d = snap.dim

        var cosines = [Float](repeating: 0, count: n)
        snap.matrix.withUnsafeBufferPointer { mPtr in
            q.withUnsafeBufferPointer { qPtr in
                cosines.withUnsafeMutableBufferPointer { oPtr in
                    guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                    vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(n), 1, vDSP_Length(d))
                }
            }
        }

        var scored: [(id: String, distance: Float, cosine: Float)] = []
        scored.reserveCapacity(min(n, max(limit * 2, 64)))
        for i in 0..<n {
            let iid = snap.ids[i]
            if iid == excludeItemId { continue }
            if let allowedIds, !allowedIds.contains(iid) { continue }
            let cosVal = max(-1.0, min(1.0, cosines[i]))
            let l2Dist = sqrt(max(0.0, 2.0 - 2.0 * cosVal))
            scored.append((iid, l2Dist, cosVal))
        }
        scored.sort { $0.distance < $1.distance }
        if scored.count > limit {
            return Array(scored.prefix(limit))
        }
        return scored
    }

    // MARK: - Binary Serialization & Legacy Migration

    private static func readBinaryFile(
        at url: URL,
        expectedRevision: Int = FeaturePrintBinaryStore.targetRevision
    ) -> (ids: [String], matrix: [Float], dim: Int, revision: Int)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 20
        else { return nil }

        return data.withUnsafeBytes { raw -> (ids: [String], matrix: [Float], dim: Int, revision: Int)? in
            guard let base = raw.baseAddress else { return nil }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<4 where bytes[i] != magic[i] { return nil }

            func readU32(_ offset: Int) -> UInt32 {
                var v: UInt32 = 0
                withUnsafeMutableBytes(of: &v) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 4))
                }
                return UInt32(littleEndian: v)
            }
            func readU16(_ offset: Int) -> UInt16 {
                var v: UInt16 = 0
                withUnsafeMutableBytes(of: &v) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 2))
                }
                return UInt16(littleEndian: v)
            }

            let ver = readU32(4)
            let rev = readU32(8)
            let d = Int(readU32(12))
            let count = Int(readU32(16))
            guard ver == formatVersion,
                  rev == UInt32(expectedRevision),
                  isValidDimension(d, forRevision: expectedRevision),
                  count >= 0
            else {
                return nil
            }
            if count == 0 {
                return ([], [], d, expectedRevision)
            }

            // Overflow-safe upper bound check BEFORE reserveCapacity so a corrupt 20-byte header cannot OOM.
            let (vecBytesPerRow, ov1) = d.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            let (minBytesPerEntry, ov2) = vecBytesPerRow.addingReportingOverflow(2)
            let (minPayloadBytes, ov3) = count.multipliedReportingOverflow(by: minBytesPerEntry)
            let (minTotalBytes, ov4) = minPayloadBytes.addingReportingOverflow(20)
            guard !ov1, !ov2, !ov3, !ov4, minTotalBytes <= data.count else {
                return nil
            }

            var cursor = 20
            var ids: [String] = []
            ids.reserveCapacity(count)
            for _ in 0..<count {
                guard cursor + 2 <= data.count else { return nil }
                let idLen = Int(readU16(cursor))
                cursor += 2
                guard cursor + idLen <= data.count else { return nil }
                let strData = Data(bytes: base.advanced(by: cursor), count: idLen)
                guard let idStr = String(data: strData, encoding: .utf8) else { return nil }
                ids.append(idStr)
                cursor += idLen
            }

            let (floatCount, ovF) = count.multipliedReportingOverflow(by: d)
            let (matrixBytes, ovM) = floatCount.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            let (endCursor, ovE) = cursor.addingReportingOverflow(matrixBytes)
            guard !ovF, !ovM, !ovE, endCursor <= data.count else { return nil }

            var mat = [Float](repeating: 0, count: floatCount)
            mat.withUnsafeMutableBytes { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: base.advanced(by: cursor), count: matrixBytes))
            }
            return (ids, mat, d, expectedRevision)
        }
    }

    private static func writeBinaryFile(
        ids: [String],
        matrix: [Float],
        dim: Int,
        revision: Int = FeaturePrintBinaryStore.targetRevision,
        to url: URL
    ) throws {
        guard isValidDimension(dim, forRevision: revision),
              matrix.count == ids.count * dim
        else {
            throw NSError(
                domain: "FeaturePrintBinaryStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "FeaturePrint dimension/revision mismatch (rev=\(revision), dim=\(dim))"]
            )
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var header = Data()
        header.reserveCapacity(20 + ids.count * 24)
        header.append(contentsOf: magic)

        func appendU32(_ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        func appendU16(_ val: UInt16) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }

        appendU32(formatVersion)
        appendU32(UInt32(revision))
        appendU32(UInt32(dim))
        appendU32(UInt32(ids.count))

        for iid in ids {
            let utf8 = Array(iid.utf8)
            let clampedLen = min(utf8.count, Int(UInt16.max))
            appendU16(UInt16(clampedLen))
            header.append(contentsOf: utf8.prefix(clampedLen))
        }

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var succeeded = false
        defer {
            close(fd)
            if !succeeded {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }

        func writeAll(_ ptr: UnsafeRawPointer, count: Int) throws {
            var written = 0
            while written < count {
                let chunk = min(count - written, 8 * 1024 * 1024)
                let n = Darwin.write(fd, ptr.advanced(by: written), chunk)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }

        try header.withUnsafeBytes { raw in
            if let base = raw.baseAddress, !header.isEmpty {
                try writeAll(base, count: header.count)
            }
        }
        let matBytes = matrix.count * MemoryLayout<Float>.size
        if matBytes > 0 {
            try matrix.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    try writeAll(base, count: matBytes)
                }
            }
        }

        if Darwin.rename(tmpURL.path, url.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }

    private static func migrateLegacyArchive(
        from url: URL,
        expectedRevision: Int = FeaturePrintBinaryStore.targetRevision
    ) -> (ids: [String], matrix: [Float], dim: Int)? {
        guard let data = try? Data(contentsOf: url),
              let rawDict = try? JSONDecoder().decode([String: Data].self, from: data)
        else { return nil }

        var ids: [String] = []
        var mat: [Float] = []
        var detectedDim = 0
        ids.reserveCapacity(rawDict.count)

        for (iid, blob) in rawDict {
            guard let obs = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: blob),
                  obs.requestRevision == expectedRevision,
                  let vec = extractNormalizedFloatVector(from: obs),
                  isValidDimension(vec.count, forRevision: expectedRevision)
            else { continue }
            if detectedDim == 0 {
                detectedDim = vec.count
            } else if vec.count != detectedDim {
                continue
            }
            ids.append(iid)
            mat.append(contentsOf: vec)
        }
        return (ids, mat, detectedDim)
    }
}
