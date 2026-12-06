import AppKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Descriptor for a single cached design-source artboard / page thumbnail (PSD/PSB/Sketch/Fig/Procreate).
struct DesignArtboardEntry: Identifiable, Hashable, Sendable {
    let id: String
    let index: Int
    let title: String
    let imagePath: String
    let widthPx: Int?
    let heightPx: Int?

    var dimensionLabel: String? {
        guard let w = widthPx, let h = heightPx, w > 0, h > 0 else { return nil }
        return "\(w)×\(h)"
    }
}

/// Discovers cached multi-artboard preview images from `<STATE_DIR>/thumbcache/artboards/<itemId>/`
/// (honoring `TrovePaths.stateRoot()` / `TROVE_STATE_DIR`; strictly read-only, zero pollution).
enum DesignArtboardStore {
    private static let supportedExts: Set<String> = ["png", "jpg", "jpeg", "webp", "heic"]
    private static let cacheSchemaVersion = 2

    private struct ManifestCacheInfo {
        let version: Int
        let sourceMtime: Double?
        let sourceSize: Int64?
        let entries: [DesignArtboardEntry]
    }

    static func artboardsDirectory(forItemId itemId: String) -> URL? {
        let safeId = sanitizeIdComponent(itemId)
        guard !safeId.isEmpty else { return nil }
        return TrovePaths.stateRoot()
            .appendingPathComponent("thumbcache", isDirectory: true)
            .appendingPathComponent("artboards", isDirectory: true)
            .appendingPathComponent(safeId, isDirectory: true)
    }

    static func loadArtboards(forItemId itemId: String) -> [DesignArtboardEntry] {
        loadArtboardsWithCacheInfo(forItemId: itemId).entries
    }

    private static func loadArtboardsWithCacheInfo(forItemId itemId: String) -> ManifestCacheInfo {
        guard let dir = artboardsDirectory(forItemId: itemId) else {
            return ManifestCacheInfo(version: 0, sourceMtime: nil, sourceSize: nil, entries: [])
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return ManifestCacheInfo(version: 0, sourceMtime: nil, sourceSize: nil, entries: [])
        }

        // Structured manifest.json (v2: `{"version":2,"sourceMtime":...,"sourceSize":...,"artboards":[...]}`
        // or legacy v1 array `[{"name":"Home","file":"001.png","width":1440,"height":900}]`)
        var manifestMetaByFile: [String: (title: String?, w: Int?, h: Int?)] = [:]
        var orderedManifestFiles: [String] = []
        var version = 1
        var sourceMtime: Double? = nil
        var sourceSize: Int64? = nil

        let manifestURL = dir.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let raw = try? JSONSerialization.jsonObject(with: data)
        {
            let rows: [[String: Any]]
            if let arr = raw as? [[String: Any]] {
                rows = arr
            } else if let obj = raw as? [String: Any] {
                version = (obj["version"] as? NSNumber)?.intValue ?? 1
                sourceMtime = (obj["sourceMtime"] as? NSNumber)?.doubleValue
                sourceSize = (obj["sourceSize"] as? NSNumber)?.int64Value
                rows = (obj["artboards"] as? [[String: Any]]) ?? []
            } else {
                rows = []
            }
            for row in rows {
                guard let file = (row["file"] as? String) ?? (row["filename"] as? String), !file.isEmpty else {
                    continue
                }
                let base = URL(fileURLWithPath: file).lastPathComponent
                let name = (row["name"] as? String) ?? (row["title"] as? String)
                let w = (row["width"] as? NSNumber)?.intValue
                let h = (row["height"] as? NSNumber)?.intValue
                manifestMetaByFile[base] = (name, w, h)
                orderedManifestFiles.append(base)
            }
        }

        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ManifestCacheInfo(version: version, sourceMtime: sourceMtime, sourceSize: sourceSize, entries: [])
        }

        let imageURLs = urls
            .filter { supportedExts.contains($0.pathExtension.lowercased()) }
            .sorted { a, b in
                let na = a.lastPathComponent
                let nb = b.lastPathComponent
                let ia = orderedManifestFiles.firstIndex(of: na)
                let ib = orderedManifestFiles.firstIndex(of: nb)
                if let ia, let ib, ia != ib { return ia < ib }
                if ia != nil && ib == nil { return true }
                if ia == nil && ib != nil { return false }
                return na.localizedStandardCompare(nb) == .orderedAscending
            }

        var entries: [DesignArtboardEntry] = []
        entries.reserveCapacity(imageURLs.count)
        for (idx, url) in imageURLs.enumerated() {
            let fname = url.lastPathComponent
            let meta = manifestMetaByFile[fname]
            let stem = url.deletingPathExtension().lastPathComponent
            let title = (meta?.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? (stem.isEmpty ? "Artboard \(idx + 1)" : stem)
            entries.append(DesignArtboardEntry(
                id: "\(itemId):\(idx):\(fname)",
                index: idx,
                title: title,
                imagePath: url.path,
                widthPx: meta?.w,
                heightPx: meta?.h
            ))
        }
        return ManifestCacheInfo(version: version, sourceMtime: sourceMtime, sourceSize: sourceSize, entries: entries)
    }

    /// On-demand artboard extractor into library-external `<STATE_DIR>/thumbcache/artboards/<itemId>/`
    /// (zero pollution to Managed/In-Place roots; honors iCloud dataless guard and mtime/size invalidation).
    static func ensureArtboardsExtracted(forItemId itemId: String, sourcePath: String?) -> [DesignArtboardEntry] {
        let cached = loadArtboardsWithCacheInfo(forItemId: itemId)
        guard let sourcePath, !sourcePath.isEmpty else {
            return cached.entries
        }
        guard !ICloudPlatformService.isDataless(path: sourcePath),
              FileManager.default.fileExists(atPath: sourcePath),
              let dir = artboardsDirectory(forItemId: itemId)
        else {
            return cached.entries
        }

        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: sourcePath)
        let curMtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
        let curSize = (attrs?[.size] as? NSNumber)?.int64Value

        // Reuse valid v2 cache only when source file mtime + byte size match (invalidates on edit or old v1 cache).
        if !cached.entries.isEmpty,
           cached.version >= cacheSchemaVersion,
           let m0 = cached.sourceMtime, let m1 = curMtime, abs(m0 - m1) < 0.5,
           cached.sourceSize == curSize
        {
            return cached.entries
        }

        let ext = URL(fileURLWithPath: sourcePath).pathExtension.lowercased()
        let supportedExtractExts: Set<String> = ["ai", "sketch", "fig", "procreate", "xd", "kra", "psd", "psb"]
        guard supportedExtractExts.contains(ext) else {
            return cached.entries
        }

        // Clear stale cached images inside STATE_DIR before re-extracting.
        if let oldFiles = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in oldFiles {
                try? fm.removeItem(at: f)
            }
        }

        var extractedManifest: [[String: Any]] = []

        if ext == "ai" {
            guard let pdf = PDFDocument(url: URL(fileURLWithPath: sourcePath)), pdf.pageCount > 1 else {
                return []
            }
            let maxPages = min(pdf.pageCount, 24)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            for idx in 0..<maxPages {
                guard let page = pdf.page(at: idx) else { continue }
                let bounds = page.bounds(for: .mediaBox)
                guard bounds.width > 1, bounds.height > 1 else { continue }
                // High-DPI 2048px cap (lifted from 768px so Lightbox 1:1 inspection stays crisp).
                let scale = min(3.0, 2048.0 / max(bounds.width, bounds.height))
                let pw = max(1, Int((bounds.width * scale).rounded()))
                let ph = max(1, Int((bounds.height * scale).rounded()))
                guard let ctx = CGContext(
                    data: nil,
                    width: pw,
                    height: ph,
                    bitsPerComponent: 8,
                    bytesPerRow: pw * 4,
                    space: p3,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { continue }
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
                ctx.saveGState()
                ctx.scaleBy(x: CGFloat(pw) / bounds.width, y: CGFloat(ph) / bounds.height)
                ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .mediaBox, to: ctx)
                ctx.restoreGState()
                guard let cg = ctx.makeImage() else { continue }
                let fname = String(format: "%03d.png", idx + 1)
                let dst = dir.appendingPathComponent(fname)
                if writePNG(cgImage: cg, to: dst) {
                    let pageTitle = page.label.flatMap { $0.isEmpty ? nil : $0 } ?? "Artboard \(idx + 1)"
                    extractedManifest.append([
                        "name": pageTitle,
                        "file": fname,
                        "width": Int(bounds.width.rounded()),
                        "height": Int(bounds.height.rounded()),
                    ])
                }
            }
        } else if ext == "sketch" {
            // Sketch: inspect `document.json` / `pages/*.json` for real artboard metadata + `previews/` ONLY
            // (never treat embedded bitmap textures in `images/*` as artboards!).
            let entries = ZipEmbeddedDecoder.listEntries(atPath: sourcePath, maxEntries: 1024)
            let sketchBoards = parseSketchArtboardMetadata(sourcePath: sourcePath, entries: entries)
            let previewEntries = entries.filter {
                let low = $0.name.lowercased()
                return !$0.isDirectory
                    && low.hasPrefix("previews/")
                    && (low.hasSuffix(".png") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg"))
            }
            if !previewEntries.isEmpty {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let hasPerArtboardPreviews = previewEntries.count > 1 && previewEntries.count == sketchBoards.count
                for (idx, entry) in previewEntries.prefix(16).enumerated() {
                    guard let data = ZipEmbeddedDecoder.extractEntryData(
                        atPath: sourcePath,
                        entryName: entry.name,
                        maxBytes: 12 * 1024 * 1024
                    ) else { continue }
                    let suffix = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
                    let safeExt = supportedExts.contains(suffix) ? suffix : "png"
                    let fname = String(format: "%03d.%@", idx + 1, safeExt)
                    let dst = dir.appendingPathComponent(fname)
                    if (try? data.write(to: dst, options: .atomic)) != nil {
                        let dims = probeImageDimensions(from: data)
                        let metaBoard = hasPerArtboardPreviews ? sketchBoards[idx] : nil
                        let fallbackLabel: String = {
                            if !hasPerArtboardPreviews && previewEntries.count == 1 {
                                return sketchBoards.isEmpty
                                    ? TroveL10n.t("artboard.sketch.doc_preview", fallback: "文档预览")
                                    : TroveL10n.f("artboard.sketch.doc_preview_count", fallback: "文档预览（含 %d 画板）", sketchBoards.count)
                            }
                            let stem = URL(fileURLWithPath: entry.name).deletingPathExtension().lastPathComponent
                            return stem.isEmpty ? "Preview \(idx + 1)" : stem
                        }()
                        var row: [String: Any] = [
                            "name": metaBoard?.name ?? fallbackLabel,
                            "file": fname,
                        ]
                        if let w = metaBoard?.width ?? dims?.w, let h = metaBoard?.height ?? dims?.h {
                            row["width"] = w
                            row["height"] = h
                        }
                        extractedManifest.append(row)
                    }
                }
            }
        } else if ext == "fig" || ext == "procreate" || ext == "xd" || ext == "kra" {
            let entries = ZipEmbeddedDecoder.listEntries(atPath: sourcePath, maxEntries: 1024)
            let candidates: [ZipEmbeddedDecoder.ZipEntryInfo]
            if ext == "xd" {
                // Adobe XD: `renditions/*.png` (per-artboard renders) + `preview.png` / `thumbnail.png`
                let renditions = entries.filter {
                    let low = $0.name.lowercased()
                    return !$0.isDirectory && (low.hasPrefix("renditions/") || low == "preview.png" || low == "thumbnail.png")
                        && (low.hasSuffix(".png") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg"))
                }
                candidates = renditions
            } else if ext == "kra" {
                // Deduplicate Krita `.kra`: prefer full-res `mergedimage.png` only, falling back to `preview.png` if absent.
                if let merged = entries.first(where: { !$0.isDirectory && $0.name.lowercased() == "mergedimage.png" }) {
                    candidates = [merged]
                } else if let preview = entries.first(where: { !$0.isDirectory && $0.name.lowercased() == "preview.png" }) {
                    candidates = [preview]
                } else {
                    candidates = []
                }
            } else {
                candidates = entries.filter {
                    let low = $0.name.lowercased()
                    return !$0.isDirectory
                        && (low.contains("thumbnail") || low.contains("preview") || low.contains("artboard") || low == "canvas_fig.png")
                        && (low.hasSuffix(".png") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg"))
                }
            }
            let minRequired = 1
            guard candidates.count >= minRequired else { return [] }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (idx, entry) in candidates.prefix(24).enumerated() {
                guard let data = ZipEmbeddedDecoder.extractEntryData(
                    atPath: sourcePath,
                    entryName: entry.name,
                    maxBytes: 12 * 1024 * 1024
                ) else { continue }
                let suffix = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
                let safeExt = supportedExts.contains(suffix) ? suffix : "png"
                let fname = String(format: "%03d.%@", idx + 1, safeExt)
                let dst = dir.appendingPathComponent(fname)
                if (try? data.write(to: dst, options: .atomic)) != nil {
                    let dims = probeImageDimensions(from: data)
                    let label = URL(fileURLWithPath: entry.name).deletingPathExtension().lastPathComponent
                    var row: [String: Any] = [
                        "name": label.isEmpty ? "Artboard \(idx + 1)" : label,
                        "file": fname,
                    ]
                    if let dims {
                        row["width"] = dims.w
                        row["height"] = dims.h
                    }
                    extractedManifest.append(row)
                }
            }
        } else if ext == "psd" || ext == "psb" {
            // PSD / PSB: extract multi-artboard crops when `artb`/`artd` blocks exist, or embedded 8BIM
            // composite preview fallback when multi-image / composite extraction is available.
            extractedManifest = extractPSDArtboardsOrComposite(sourcePath: sourcePath, into: dir)
        }

        if !extractedManifest.isEmpty {
            var payload: [String: Any] = [
                "version": cacheSchemaVersion,
                "artboards": extractedManifest,
            ]
            if let curMtime { payload["sourceMtime"] = curMtime }
            if let curSize { payload["sourceSize"] = curSize }
            if let json = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
                try? json.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
            }
        }
        return loadArtboards(forItemId: itemId)
    }

    // MARK: - Sketch Artboard Metadata Helper

    private struct SketchArtboardMeta {
        let name: String
        let width: Int?
        let height: Int?
    }

    private static func parseSketchArtboardMetadata(
        sourcePath: String,
        entries: [ZipEmbeddedDecoder.ZipEntryInfo]
    ) -> [SketchArtboardMeta] {
        let pageEntries = entries.filter {
            let low = $0.name.lowercased()
            return !$0.isDirectory && low.hasPrefix("pages/") && low.hasSuffix(".json")
        }
        var result: [SketchArtboardMeta] = []
        for entry in pageEntries.prefix(16) {
            guard let data = ZipEmbeddedDecoder.extractEntryData(
                atPath: sourcePath,
                entryName: entry.name,
                maxBytes: 4 * 1024 * 1024
            ),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let layers = obj["layers"] as? [[String: Any]]
            else { continue }

            for layer in layers {
                let cls = (layer["_class"] as? String)?.lowercased() ?? ""
                guard cls == "artboard" || cls == "symbolmaster" else { continue }
                let name = (layer["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let frame = layer["frame"] as? [String: Any]
                let rawW = (frame?["width"] as? NSNumber)?.doubleValue
                let rawH = (frame?["height"] as? NSNumber)?.doubleValue
                let safeW: Int? = rawW.flatMap { v in
                    guard v.isFinite, v >= 0, v <= 1_000_000 else { return nil }
                    return Int(v.rounded())
                }
                let safeH: Int? = rawH.flatMap { v in
                    guard v.isFinite, v >= 0, v <= 1_000_000 else { return nil }
                    return Int(v.rounded())
                }
                result.append(SketchArtboardMeta(
                    name: name.isEmpty ? "Artboard \(result.count + 1)" : name,
                    width: safeW,
                    height: safeH
                ))
                if result.count >= 32 { return result }
            }
        }
        return result
    }

    // MARK: - PSD / PSB Embedded Composite & Artboard Extractor

    private struct PSDArtboardBox {
        let name: String
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int
    }

    /// Extracts Photoshop artboards (`artb`/`artd` rectangles cropped from the merged composite `CGImage`)
    /// or falls back to extracting the embedded 8BIM thumbnail/composite preview when ImageIO reports
    /// multiple sub-images or a large PSB composite.
    private static func extractPSDArtboardsOrComposite(sourcePath: String, into dir: URL) -> [[String: Any]] {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: sourcePath)
        var manifest: [[String: Any]] = []

        // 1. Check multi-image ImageIO PSD/PSB or single merged composite with artboard rects.
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let count = CGImageSourceGetCount(src)
            if count > 1 {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                for idx in 0..<min(count, 24) {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2048,
                    ]
                    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, idx, opts as CFDictionary)
                        ?? CGImageSourceCreateImageAtIndex(src, idx, nil)
                    else { continue }
                    let fname = String(format: "%03d.png", idx + 1)
                    if writePNG(cgImage: cg, to: dir.appendingPathComponent(fname)) {
                        manifest.append([
                            "name": "Artboard \(idx + 1)",
                            "file": fname,
                            "width": cg.width,
                            "height": cg.height,
                        ])
                    }
                }
                if !manifest.isEmpty { return manifest }
            }

            // 2. Scan PSD/PSB binary for Photoshop `artb` / `artd` artboard descriptors & crop composite.
            let boxes = scanPSDArtboardBoxes(atPath: sourcePath)
            if boxes.count >= 2,
               let fullCG = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
            {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let imgW = fullCG.width
                let imgH = fullCG.height
                for (idx, box) in boxes.prefix(24).enumerated() {
                    let x0 = max(0, min(imgW - 1, box.left))
                    let y0 = max(0, min(imgH - 1, box.top))
                    let x1 = max(x0 + 1, min(imgW, box.right))
                    let y1 = max(y0 + 1, min(imgH, box.bottom))
                    let cropRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                    guard cropRect.width >= 8, cropRect.height >= 8,
                          let cropped = fullCG.cropping(to: cropRect)
                    else { continue }
                    let finalCG = downscaleCGImageIfNeeded(cropped, maxEdge: 2048) ?? cropped
                    let fname = String(format: "%03d.png", idx + 1)
                    if writePNG(cgImage: finalCG, to: dir.appendingPathComponent(fname)) {
                        manifest.append([
                            "name": box.name.isEmpty ? "Artboard \(idx + 1)" : box.name,
                            "file": fname,
                            "width": Int(cropRect.width),
                            "height": Int(cropRect.height),
                        ])
                    }
                }
                if !manifest.isEmpty { return manifest }
            }
        }

        // 3. Fallback: extract embedded JPEG thumbnail from PSD/PSB Image Resources (`8BIM` ID 1036 / 0x040C).
        if let thumbJPEG = extractPSDEmbeddedJPEGThumbnail(atPath: sourcePath) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let fname = "001.jpg"
            let dst = dir.appendingPathComponent(fname)
            if (try? thumbJPEG.write(to: dst, options: .atomic)) != nil {
                let dims = probeImageDimensions(from: thumbJPEG)
                var row: [String: Any] = [
                    "name": "Composite Preview",
                    "file": fname,
                ]
                if let dims {
                    row["width"] = dims.w
                    row["height"] = dims.h
                }
                manifest.append(row)
            }
        }
        return manifest
    }

    /// Lightweight bounded scanner for PSD/PSB Image Resource block `0x040C` (JPEG thumbnail resource).
    private static func extractPSDEmbeddedJPEGThumbnail(atPath path: String) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 26), hdr.count == 26 else { return nil }
        // Signature "8BPS", version 1 (PSD) or 2 (PSB)
        guard hdr[0] == 0x38, hdr[1] == 0x42, hdr[2] == 0x50, hdr[3] == 0x53 else { return nil }
        let version = (UInt16(hdr[4]) << 8) | UInt16(hdr[5])
        guard version == 1 || version == 2 else { return nil }

        func readBEUInt32() -> UInt32? {
            guard let d = try? fh.read(upToCount: 4), d.count == 4 else { return nil }
            return (UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3])
        }
        // Skip Color Mode Data section
        guard let colorModeLen = readBEUInt32(), colorModeLen <= 16 * 1024 * 1024 else { return nil }
        try? fh.seek(toOffset: 26 + 4 + UInt64(colorModeLen))

        // Read Image Resources section (capped at 8 MiB)
        guard let resLen = readBEUInt32(), resLen >= 12, resLen <= 8 * 1024 * 1024 else { return nil }
        guard let resData = try? fh.read(upToCount: Int(resLen)), resData.count == Int(resLen) else { return nil }

        var off = 0
        while off + 12 <= resData.count {
            guard resData[off] == 0x38, resData[off + 1] == 0x42, resData[off + 2] == 0x49, resData[off + 3] == 0x4D else {
                break
            }
            let resID = (UInt16(resData[off + 4]) << 8) | UInt16(resData[off + 5])
            let nameLen = Int(resData[off + 6])
            let namePadded = ((nameLen + 1) % 2 == 0) ? (nameLen + 1) : (nameLen + 2)
            let sizeOff = off + 6 + namePadded
            guard sizeOff + 4 <= resData.count else { break }
            let blockLen = Int((UInt32(resData[sizeOff]) << 24) | (UInt32(resData[sizeOff + 1]) << 16) | (UInt32(resData[sizeOff + 2]) << 8) | UInt32(resData[sizeOff + 3]))
            let dataStart = sizeOff + 4
            guard blockLen >= 0, dataStart + blockLen <= resData.count else { break }

            // 0x040C (1036) = Photoshop 5.0+ JPEG thumbnail (28-byte header followed by raw JFIF JPEG)
            if resID == 0x040C, blockLen > 32 {
                let jpegStart = dataStart + 28
                if jpegStart + 2 < dataStart + blockLen,
                   resData[jpegStart] == 0xFF, resData[jpegStart + 1] == 0xD8
                {
                    return Data(resData[jpegStart..<(dataStart + blockLen)])
                }
            }
            let paddedLen = (blockLen % 2 == 0) ? blockLen : (blockLen + 1)
            off = dataStart + paddedLen
        }
        return nil
    }

    /// Bounded scanner for Photoshop `artb`/`artd` descriptor rectangles inside PSD/PSB files (reads <= 8 MiB
    /// of Layer & Mask section without decoding pixel channels).
    private static func scanPSDArtboardBoxes(atPath path: String) -> [PSDArtboardBox] {
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return [] }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 26), hdr.count == 26,
              hdr[0] == 0x38, hdr[1] == 0x42, hdr[2] == 0x50, hdr[3] == 0x53
        else { return [] }
        let version = (UInt16(hdr[4]) << 8) | UInt16(hdr[5])
        guard version == 1 || version == 2 else { return [] }

        func readU32() -> UInt32? {
            guard let d = try? fh.read(upToCount: 4), d.count == 4 else { return nil }
            return (UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3])
        }
        guard let colorLen = readU32(), colorLen <= 16 * 1024 * 1024 else { return [] }
        try? fh.seek(toOffset: 26 + 4 + UInt64(colorLen))
        guard let resLen = readU32(), resLen <= 32 * 1024 * 1024 else { return [] }
        let layerSecOff = 26 + 4 + UInt64(colorLen) + 4 + UInt64(resLen)
        try? fh.seek(toOffset: layerSecOff)

        // Read up to 8 MiB of Layer & Mask section to locate `artb` / `artd` tagged blocks.
        guard let buf = try? fh.read(upToCount: 8 * 1024 * 1024), buf.count > 64 else { return [] }
        let bytes = [UInt8](buf)
        let n = bytes.count

        func readBEInt32(_ p: Int) -> Int? {
            guard p >= 0, p + 4 <= n else { return nil }
            let u = (UInt32(bytes[p]) << 24) | (UInt32(bytes[p + 1]) << 16) | (UInt32(bytes[p + 2]) << 8) | UInt32(bytes[p + 3])
            return Int(Int32(bitPattern: u))
        }
        func readBEDouble(_ p: Int) -> Double? {
            guard p >= 0, p + 8 <= n else { return nil }
            var bits: UInt64 = 0
            for k in 0..<8 { bits = (bits << 8) | UInt64(bytes[p + k]) }
            return Double(bitPattern: bits)
        }
        func matchFourCC(_ p: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
            p >= 0 && p + 4 <= n && bytes[p] == a && bytes[p + 1] == b && bytes[p + 2] == c && bytes[p + 3] == d
        }

        // Look for `artb` (`0x61 0x72 0x74 0x62`) tagged blocks containing `artboardRect` (`Top `, `Left`, `Btom`, `Rght` `doub` values).
        var boxes: [PSDArtboardBox] = []
        var i = 0
        while i + 16 < n && boxes.count < 24 {
            if matchFourCC(i, 0x38, 0x42, 0x49, 0x4D) || matchFourCC(i, 0x38, 0x42, 0x36, 0x34) {
                if matchFourCC(i + 4, 0x61, 0x72, 0x74, 0x62) { // "artb"
                    let windowEnd = min(n, i + 4096)
                    var topV: Int? = nil, leftV: Int? = nil, bottomV: Int? = nil, rightV: Int? = nil
                    var j = i + 8
                    while j + 16 < windowEnd {
                        // Descriptor key (4-byte length == 0, 4-byte key, 4-byte "doub", 8-byte IEEE double)
                        if matchFourCC(j + 4, 0x64, 0x6F, 0x75, 0x62) { // "doub"
                            if matchFourCC(j, 0x54, 0x6F, 0x70, 0x20), let v = readBEDouble(j + 8), v.isFinite, abs(v) <= 1_000_000 { topV = Int(v.rounded()) }
                            else if matchFourCC(j, 0x4C, 0x65, 0x66, 0x74), let v = readBEDouble(j + 8), v.isFinite, abs(v) <= 1_000_000 { leftV = Int(v.rounded()) }
                            else if matchFourCC(j, 0x42, 0x74, 0x6F, 0x6D), let v = readBEDouble(j + 8), v.isFinite, abs(v) <= 1_000_000 { bottomV = Int(v.rounded()) }
                            else if matchFourCC(j, 0x52, 0x67, 0x68, 0x74), let v = readBEDouble(j + 8), v.isFinite, abs(v) <= 1_000_000 { rightV = Int(v.rounded()) }
                        }
                        if topV != nil, leftV != nil, bottomV != nil, rightV != nil { break }
                        j += 1
                    }
                    if let t = topV, let l = leftV, let b = bottomV, let r = rightV, r > l, b > t {
                        let dup = boxes.contains { $0.left == l && $0.top == t && $0.right == r && $0.bottom == b }
                        if !dup {
                            boxes.append(PSDArtboardBox(
                                name: "Artboard \(boxes.count + 1)",
                                left: l, top: t, right: r, bottom: b
                            ))
                        }
                    }
                    i += 12
                    continue
                }
            }
            i += 1
        }
        return boxes
    }

    private static func probeImageDimensions(from data: Data) -> (w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0
        else { return nil }
        return (w, h)
    }

    private static func downscaleCGImageIfNeeded(_ cg: CGImage, maxEdge: Int) -> CGImage? {
        let longest = max(cg.width, cg.height)
        guard longest > maxEdge, longest > 0 else { return cg }
        let scale = CGFloat(maxEdge) / CGFloat(longest)
        let nw = max(1, Int((CGFloat(cg.width) * scale).rounded()))
        let nh = max(1, Int((CGFloat(cg.height) * scale).rounded()))
        let cs = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: nw * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }

    private static func writePNG(cgImage: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private static func sanitizeIdComponent(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.contains("/"), !trimmed.contains("\\") else {
            return ""
        }
        return trimmed
    }
}

/// Horizontal dark-stage multi-artboard strip for PSD / PSB / Sketch / Fig / Procreate files.
/// Clicking any artboard loads it directly into the 120Hz `MetalMediaStageView` for pixel-accurate inspection.
struct DesignArtboardStripView: View {
    let itemId: String
    let primaryImagePath: String?
    @Binding var selectedArtboardPath: String?
    let onSelectPath: (String?) -> Void

    @ViewState private var artboards: [DesignArtboardEntry] = []
    @ViewState private var thumbnails: [String: NSImage] = [:]
    @ViewState private var loadTask: Task<Void, Never>? = nil

    var body: some View {
        Group {
            if !artboards.isEmpty {
                HStack(spacing: 8) {
                    Label(
                        TroveL10n.f("stage.2d.artboards_count", fallback: "画板 (%d)", artboards.count),
                        systemImage: "rectangle.on.rectangle.angled"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, 4)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if let primaryImagePath, !primaryImagePath.isEmpty {
                                artboardCell(
                                    title: TroveL10n.t("stage.2d.artboard_master", fallback: "主封面"),
                                    subtitle: nil,
                                    image: thumbnails[primaryImagePath],
                                    isSelected: selectedArtboardPath == nil
                                ) {
                                    selectedArtboardPath = nil
                                    onSelectPath(nil)
                                }
                            }

                            ForEach(artboards) { board in
                                artboardCell(
                                    title: board.title,
                                    subtitle: board.dimensionLabel,
                                    image: thumbnails[board.imagePath],
                                    isSelected: selectedArtboardPath == board.imagePath
                                ) {
                                    selectedArtboardPath = board.imagePath
                                    onSelectPath(board.imagePath)
                                }
                                .contextMenu {
                                    Button(TroveL10n.t("stage.2d.artboard_copy_image", fallback: "复制画板图像")) {
                                        copyArtboardImageToPasteboard(path: board.imagePath)
                                    }
                                    Button(TroveL10n.t("stage.2d.artboard_export_png", fallback: "导出画板 PNG…")) {
                                        exportArtboardImage(board: board)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: 760)
                .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
            }
        }
        .onAppear { reloadArtboards() }
        .troveOnChange(of: itemId) { _, _ in reloadArtboards() }
        .onDisappear { loadTask?.cancel() }
    }

    @ViewBuilder
    private func artboardCell(
        title: String,
        subtitle: String?,
        image: NSImage?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Group {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(TroveGlassTokens.darkStageSurfaceFill)
                            .overlay(
                                Image(systemName: "rectangle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            )
                    }
                }
                .frame(width: 42, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption2.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.82))
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: 110, alignment: .leading)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.24) : TroveGlassTokens.darkStageSurfaceFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : TroveGlassTokens.darkStageBorder, lineWidth: isSelected ? 1.2 : 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private func reloadArtboards() {
        loadTask?.cancel()
        thumbnails = [:]
        let iid = itemId
        let primary = primaryImagePath
        loadTask = Task.detached(priority: .userInitiated) {
            let found = DesignArtboardStore.ensureArtboardsExtracted(forItemId: iid, sourcePath: primary)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                artboards = found
            }
            guard !found.isEmpty else { return }

            var loaded: [String: NSImage] = [:]
            if let primary, !primary.isEmpty,
               let cg = MediaImageDecoder.loadCGImage(atPath: primary, maxPixelSize: 160)
            {
                loaded[primary] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            for board in found.prefix(24) {
                if Task.isCancelled { return }
                if let cg = MediaImageDecoder.loadCGImage(atPath: board.imagePath, maxPixelSize: 160) {
                    loaded[board.imagePath] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
            guard !Task.isCancelled else { return }
            let finalLoaded = loaded
            await MainActor.run {
                thumbnails = finalLoaded
            }
        }
    }

    private func copyArtboardImageToPasteboard(path: String) {
        guard let img = NSImage(contentsOfFile: path) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
    }

    private func exportArtboardImage(board: DesignArtboardEntry) {
        guard let srcData = try? Data(contentsOf: URL(fileURLWithPath: board.imagePath)) else { return }
        let safeStem = board.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dstURL = TroveFilePanel.saveFile(
            defaultName: "\(safeStem.isEmpty ? "artboard" : safeStem).png",
            allowedContentTypes: [.png]
        ) else { return }
        if board.imagePath.lowercased().hasSuffix(".png") {
            try? srcData.write(to: dstURL, options: .atomic)
        } else if let cg = MediaImageDecoder.loadCGImage(atPath: board.imagePath, maxPixelSize: 4096),
                  let dest = CGImageDestinationCreateWithURL(dstURL as CFURL, UTType.png.identifier as CFString, 1, nil)
        {
            CGImageDestinationAddImage(dest, cg, nil)
            _ = CGImageDestinationFinalize(dest)
        }
    }
}
