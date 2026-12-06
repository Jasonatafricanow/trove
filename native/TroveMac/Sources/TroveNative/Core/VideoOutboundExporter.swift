import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Outbound Export Types

enum VideoExportError: LocalizedError, Sendable {
    case fileMissing(String)
    case datalessCloudFile(String)
    case invalidTimeRange(Double, Double)
    case frameExtractionFailed
    case imageEncodingFailed
    case exportSessionUnavailable(String)
    case exportFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .fileMissing(let path):
            return String(
                format: TroveL10n.t("video.export.error.missing", fallback: "视频文件不存在：%@"),
                URL(fileURLWithPath: path).lastPathComponent
            )
        case .datalessCloudFile(let path):
            return String(
                format: TroveL10n.t("video.export.error.cloud_only", fallback: "视频仅存于云端，请先下载原文件：%@"),
                URL(fileURLWithPath: path).lastPathComponent
            )
        case .invalidTimeRange(let a, let b):
            return String(
                format: TroveL10n.t("video.export.error.invalid_range", fallback: "无效的导出区间：%.2fs – %.2fs"),
                a,
                b
            )
        case .frameExtractionFailed:
            return TroveL10n.t("video.export.error.frame_failed", fallback: "无法提取当前视频帧")
        case .imageEncodingFailed:
            return TroveL10n.t("video.export.error.image_encode", fallback: "图像编码失败")
        case .exportSessionUnavailable(let preset):
            return String(
                format: TroveL10n.t("video.export.error.session_unavailable", fallback: "当前视频容器不支持此导出预设（%@）"),
                preset
            )
        case .exportFailed(let reason):
            return String(
                format: TroveL10n.t("video.export.error.failed", fallback: "视频导出失败：%@"),
                reason
            )
        case .cancelled:
            return TroveL10n.t("video.export.error.cancelled", fallback: "已取消导出")
        }
    }
}

enum VideoFrameFormat: String, CaseIterable, Identifiable, Sendable {
    case png
    case jpeg
    case heic

    var id: String { rawValue }

    var utTypeIdentifier: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        }
    }
}

enum VideoSubclipPreset: String, CaseIterable, Identifiable, Sendable {
    case passthrough
    case hevc10Bit
    case h264High
    case proRes422

    var id: String { rawValue }

    var avPresetName: String {
        switch self {
        case .passthrough: return AVAssetExportPresetPassthrough
        case .hevc10Bit: return AVAssetExportPresetHEVCHighestQuality
        case .h264High: return AVAssetExportPresetHighestQuality
        case .proRes422: return AVAssetExportPresetAppleProRes422LPCM
        }
    }

    var displayLabel: String {
        switch self {
        case .passthrough:
            return TroveL10n.t("video.export.preset.passthrough", fallback: "无损直通裁剪 (Passthrough)")
        case .hevc10Bit:
            return TroveL10n.t("video.export.preset.hevc", fallback: "HEVC 高画质")
        case .h264High:
            return TroveL10n.t("video.export.preset.h264", fallback: "H.264 高画质")
        case .proRes422:
            return TroveL10n.t("video.export.preset.prores", fallback: "Apple ProRes 422")
        }
    }

    var preferredExtension: String {
        switch self {
        case .proRes422: return "mov"
        case .passthrough, .hevc10Bit, .h264High: return "mp4"
        }
    }
}

/// Canonical marker record accepted by FCPXML v1.10, CMX 3600 EDL, and Premiere/Frame.io CSV exporters.
struct VideoMarkerExportItem: Equatable, Sendable, Identifiable {
    let id: String
    let startSeconds: Double
    let endSeconds: Double?
    let label: String
    let note: String
    let colorName: String

    init(
        id: String = UUID().uuidString,
        startSeconds: Double,
        endSeconds: Double? = nil,
        label: String,
        note: String = "",
        colorName: String = "blue"
    ) {
        self.id = id
        self.startSeconds = max(0, startSeconds)
        if let e = endSeconds, e > self.startSeconds + 0.001 {
            self.endSeconds = e
        } else {
            self.endSeconds = nil
        }
        self.label = label
        self.note = note
        self.colorName = colorName
    }

    init(from bookmark: LightboxVideoBookmark) {
        self.init(
            id: bookmark.id,
            startSeconds: bookmark.timestampSeconds,
            endSeconds: bookmark.endTimestampSeconds,
            label: bookmark.label.isEmpty ? "Marker" : bookmark.label,
            note: bookmark.note,
            colorName: bookmark.color.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "blue" : bookmark.color
        )
    }
}

// MARK: - 100% Native Video Outbound Service (AVFoundation + ImageIO + CoreGraphics + CoreImage)

/// Read-only creative outbound service for video assets:
/// - Frame-exact Copy Frame (`⌘⇧C`) & Export Frame (PNG / JPEG / HEIC) with optional 3D LUT & Mirror look bake
/// - Lossless `AVAssetExportPresetPassthrough` / HEVC / H.264 / ProRes 422 `I..O` Subclip Trim + `NSFilePromiseProvider` drag-out
/// - Pure ImageIO Animated GIF export (zero ffmpeg!)
/// - Pure CoreGraphics Display P3 Contact Sheet Storyboard PNG with SMPTE timecode burn-in
/// - Pure Swift FCPXML v1.10 (Final Cut Pro / DaVinci Resolve), CMX 3600 EDL, and Premiere/Frame.io CSV marker exporters
enum VideoOutboundExporter {
    private static let sharedCIContext: CIContext = CIContext(options: [
        .workingColorSpace: RenderColorSpace.displayP3,
        .outputColorSpace: RenderColorSpace.displayP3,
        .cacheIntermediates: false,
    ])

    private static var displayP3Space: CGColorSpace { RenderColorSpace.displayP3 }

    // MARK: - 1. Frame Extraction, Copy Frame & Export Frame

    /// Extracts an exact video frame at `seconds`, optionally baking an active 3D `.cube` LUT,
    /// horizontal mirror flip, and user rotation via CoreImage.
    static func extractFrame(
        url: URL,
        at seconds: Double,
        lut: LUT3DAsset? = nil,
        lutIntensity: Float = 1.0,
        mirrorHorizontal: Bool = false,
        userRotationDeg: Int = 0,
        maxPixelSize: Int = 0
    ) async throws -> CGImage {
        try validateReadableLocalFile(url)

        let clampedSec = max(0, seconds)
        return try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            if maxPixelSize > 0 {
                gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            }

            let targetTime = CMTime(seconds: clampedSec, preferredTimescale: 600)
            let rawCG: CGImage
            do {
                rawCG = try gen.copyCGImage(at: targetTime, actualTime: nil)
            } catch {
                // Retry with small tolerance for non-index-aligned containers.
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
                guard let fallback = try? gen.copyCGImage(at: targetTime, actualTime: nil) else {
                    throw VideoExportError.frameExtractionFailed
                }
                rawCG = fallback
            }

            let needsLookBake = (lut != nil && lutIntensity > 0.001)
                || mirrorHorizontal
                || (((userRotationDeg % 360) + 360) % 360 != 0)
            guard needsLookBake else { return rawCG }

            return applyLookToFrame(
                rawCG,
                lut: lut,
                lutIntensity: lutIntensity,
                mirrorHorizontal: mirrorHorizontal,
                userRotationDeg: userRotationDeg
            ) ?? rawCG
        }.value
    }

    /// Copies the exact video frame (PNG + TIFF) directly to `NSPasteboard.general` — works even in Read-Only libraries.
    static func copyFrameToPasteboard(
        url: URL,
        at seconds: Double,
        lut: LUT3DAsset? = nil,
        lutIntensity: Float = 1.0,
        mirror: Bool = false,
        userRotationDeg: Int = 0
    ) async throws {
        let cgImage = try await extractFrame(
            url: url,
            at: seconds,
            lut: lut,
            lutIntensity: lutIntensity,
            mirrorHorizontal: mirror,
            userRotationDeg: userRotationDeg
        )

        let pngData = encodeImageData(cgImage, format: .png, quality: 1.0)
        let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let tiffData = nsImg.tiffRepresentation
        guard pngData != nil || tiffData != nil else {
            throw VideoExportError.imageEncodingFailed
        }

        await MainActor.run {
            let pb = NSPasteboard.general
            pb.clearContents()
            let item = NSPasteboardItem()
            if let pngData {
                item.setData(pngData, forType: .png)
            }
            if let tiffData {
                item.setData(tiffData, forType: .tiff)
            }
            pb.writeObjects([item])
        }
    }

    /// Exports the exact video frame to `destinationURL` as PNG, JPEG, or HEIC in Display P3.
    @discardableResult
    static func exportFrame(
        url: URL,
        at seconds: Double,
        to destinationURL: URL,
        format: VideoFrameFormat = .png,
        quality: Double = 0.92,
        lut: LUT3DAsset? = nil,
        lutIntensity: Float = 1.0,
        mirror: Bool = false,
        userRotationDeg: Int = 0
    ) async throws -> URL {
        let cgImage = try await extractFrame(
            url: url,
            at: seconds,
            lut: lut,
            lutIntensity: lutIntensity,
            mirrorHorizontal: mirror,
            userRotationDeg: userRotationDeg
        )

        return try await Task.detached(priority: .userInitiated) {
            try ensureParentDirectory(for: destinationURL)
            guard let dest = CGImageDestinationCreateWithURL(
                destinationURL as CFURL,
                format.utTypeIdentifier,
                1,
                nil
            ) else {
                throw VideoExportError.imageEncodingFailed
            }
            var props: [CFString: Any] = [:]
            if format == .jpeg || format == .heic {
                props[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(1.0, quality))
            }
            CGImageDestinationAddImage(dest, cgImage, props.isEmpty ? nil : (props as CFDictionary))
            guard CGImageDestinationFinalize(dest) else {
                throw VideoExportError.imageEncodingFailed
            }
            return destinationURL
        }.value
    }

    // MARK: - 2. Lossless Passthrough / Re-Encode Subclip Trim + Drag-Out Promise

    /// Trims `[inTime, outTime]` from `url` and writes to `destinationURL`.
    /// Default preset is `AVAssetExportPresetPassthrough` (zero re-encode, completes in ~0.1–0.5s).
    @discardableResult
    static func exportSubclip(
        url: URL,
        inTime: Double,
        outTime: Double,
        to destinationURL: URL,
        preset: VideoSubclipPreset = .passthrough
    ) async throws -> URL {
        try validateReadableLocalFile(url)
        guard inTime.isFinite, outTime.isFinite, outTime > inTime + 0.02 else {
            throw VideoExportError.invalidTimeRange(inTime, outTime)
        }

        let asset = AVURLAsset(url: url)
        let durCM = try await asset.load(.duration)
        let durSec = CMTimeGetSeconds(durCM)
        let startSec = max(0, inTime)
        let endSec = (durSec.isFinite && durSec > 0) ? min(durSec, outTime) : outTime
        guard endSec > startSec + 0.02 else {
            throw VideoExportError.invalidTimeRange(startSec, endSec)
        }

        let chosenPreset = resolveCompatiblePreset(for: asset, requested: preset)
        guard let session = AVAssetExportSession(asset: asset, presetName: chosenPreset) else {
            throw VideoExportError.exportSessionUnavailable(preset.rawValue)
        }

        try ensureParentDirectory(for: destinationURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let fileType = resolveOutputFileType(
            destinationURL: destinationURL,
            supported: session.supportedFileTypes,
            preset: preset
        )
        session.outputURL = destinationURL
        session.outputFileType = fileType
        session.shouldOptimizeForNetworkUse = (preset != .passthrough)
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 600),
            end: CMTime(seconds: endSec, preferredTimescale: 600)
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                session.exportAsynchronously {
                    switch session.status {
                    case .completed:
                        cont.resume(returning: destinationURL)
                    case .cancelled:
                        try? FileManager.default.removeItem(at: destinationURL)
                        cont.resume(throwing: VideoExportError.cancelled)
                    default:
                        try? FileManager.default.removeItem(at: destinationURL)
                        let msg = session.error?.localizedDescription ?? "Unknown AVAssetExportSession error"
                        cont.resume(throwing: VideoExportError.exportFailed(msg))
                    }
                }
            }
        } onCancel: {
            session.cancelExport()
        }
    }

    /// Creates an `NSFilePromiseProvider` for dragging a lossless `I..O` video subclip directly into
    /// DaVinci Resolve / Final Cut Pro / Premiere Pro / Finder (zero writes to source library directory).
    static func makeSubclipDragPromiseProvider(
        url: URL,
        baseName: String,
        inTime: Double,
        outTime: Double,
        preset: VideoSubclipPreset = .passthrough
    ) -> NSFilePromiseProvider? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path),
              inTime.isFinite, outTime.isFinite, outTime > inTime + 0.02
        else { return nil }

        let origExt = url.pathExtension.lowercased()
        let outExt: String = {
            if preset == .proRes422 { return "mov" }
            if preset == .passthrough && ["mov", "mp4", "m4v"].contains(origExt) { return origExt }
            return "mp4"
        }()
        let utType: UTType = (outExt == "mov") ? .quickTimeMovie : .mpeg4Movie
        let safeStem = sanitizedFileStem(baseName.isEmpty ? url.deletingPathExtension().lastPathComponent : baseName)
        let inMs = max(0, Int((inTime * 1000.0).rounded()))
        let outMs = max(inMs + 1, Int((outTime * 1000.0).rounded()))
        let suggestedName = "\(safeStem)_\(inMs)ms-\(outMs)ms.\(outExt)"

        let delegate = VideoSubclipFilePromiseDelegate(
            sourceURL: url,
            inTime: inTime,
            outTime: outTime,
            preset: preset,
            suggestedFileName: suggestedName
        )
        return VideoSubclipPromiseProvider(fileType: utType.identifier, ownedDelegate: delegate)
    }

    // MARK: - 3. Pure ImageIO Animated GIF Export (Zero ffmpeg)

    /// Exports `[inTime, outTime]` as a looping animated GIF using native `AVAssetImageGenerator` + `ImageIO`.
    @discardableResult
    static func exportAnimatedGIF(
        url: URL,
        inTime: Double,
        outTime: Double,
        to destinationURL: URL,
        fps: Double = 12.0,
        maxEdge: Int = 640,
        maxDurationSeconds: Double = 15.0
    ) async throws -> URL {
        try validateReadableLocalFile(url)
        guard inTime.isFinite, outTime.isFinite, outTime > inTime + 0.05 else {
            throw VideoExportError.invalidTimeRange(inTime, outTime)
        }

        let clampedFPS = max(4.0, min(24.0, fps))
        let clampedEdge = max(240, min(960, maxEdge))
        let clampedMaxDur = max(1.0, min(30.0, maxDurationSeconds))

        return try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let durCM = try await asset.load(.duration)
            let assetDur = CMTimeGetSeconds(durCM)
            let startSec = max(0, inTime)
            let boundedEnd = (assetDur.isFinite && assetDur > 0) ? min(assetDur, outTime) : outTime
            let span = min(clampedMaxDur, max(0, boundedEnd - startSec))
            guard span > 0.05 else {
                throw VideoExportError.invalidTimeRange(startSec, boundedEnd)
            }

            let frameCount = max(2, min(360, Int((span * clampedFPS).rounded())))
            let frameDelay = 1.0 / clampedFPS

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: clampedEdge, height: clampedEdge)
            let tol = CMTime(seconds: frameDelay * 0.45, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol

            try ensureParentDirectory(for: destinationURL)
            guard let dest = CGImageDestinationCreateWithURL(
                destinationURL as CFURL,
                UTType.gif.identifier as CFString,
                frameCount,
                nil
            ) else {
                throw VideoExportError.imageEncodingFailed
            }

            let fileProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFLoopCount: 0,
                ],
            ]
            CGImageDestinationSetProperties(dest, fileProps as CFDictionary)

            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: frameDelay,
                    kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                ],
            ]

            var addedFrames = 0
            for i in 0..<frameCount {
                if Task.isCancelled {
                    gen.cancelAllCGImageGeneration()
                    try? FileManager.default.removeItem(at: destinationURL)
                    throw VideoExportError.cancelled
                }
                let t = startSec + (Double(i) / Double(max(1, frameCount - 1))) * span
                let cm = CMTime(seconds: t, preferredTimescale: 600)
                if let frameCG = try? gen.copyCGImage(at: cm, actualTime: nil) {
                    CGImageDestinationAddImage(dest, frameCG, frameProps as CFDictionary)
                    addedFrames += 1
                }
            }

            guard addedFrames > 0, CGImageDestinationFinalize(dest) else {
                try? FileManager.default.removeItem(at: destinationURL)
                throw VideoExportError.imageEncodingFailed
            }
            return destinationURL
        }.value
    }

    // MARK: - 4. Pure CoreGraphics Display P3 Contact Sheet Storyboard PNG

    /// Generates a studio Display P3 storyboard contact sheet PNG (`columns x rows`) with header metadata
    /// and per-frame SMPTE timecode burn-in pills.
    @discardableResult
    static func exportContactSheetPNG(
        url: URL,
        to destinationURL: URL,
        columns: Int = 4,
        rows: Int = 4,
        title: String? = nil,
        metadataLine: String? = nil,
        cellWidth: Int = 360
    ) async throws -> URL {
        try validateReadableLocalFile(url)
        let cols = max(2, min(8, columns))
        let rws = max(2, min(8, rows))
        let totalCells = cols * rws
        let tileW = max(180, min(640, cellWidth))

        return try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let durCM = try await asset.load(.duration)
            let durationSec = max(0.1, CMTimeGetSeconds(durCM))

            var naturalAspect: CGFloat = 16.0 / 9.0
            var fps: Double = 30.0
            var naturalPixelSize = CGSize.zero
            if let vTrack = try? await asset.loadTracks(withMediaType: .video).first {
                let nat = (try? await vTrack.load(.naturalSize)) ?? .zero
                let xf = (try? await vTrack.load(.preferredTransform)) ?? .identity
                let oriented = nat.applying(xf)
                let ow = abs(oriented.width)
                let oh = abs(oriented.height)
                if ow > 1, oh > 1 {
                    naturalPixelSize = CGSize(width: ow, height: oh)
                    naturalAspect = max(0.5, min(2.6, ow / oh))
                }
                if let nom = try? await vTrack.load(.nominalFrameRate), nom.isFinite, nom > 1 {
                    fps = Double(nom)
                }
            }

            let tileH = max(110, Int((CGFloat(tileW) / naturalAspect).rounded()))
            let pad: Int = 24
            let gap: Int = 12
            let headerH: Int = 72
            let canvasW = pad * 2 + cols * tileW + (cols - 1) * gap
            let canvasH = headerH + pad + rws * tileH + (rws - 1) * gap + pad

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: tileW * 2, height: tileH * 2)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)

            var sampledFrames: [(time: Double, image: CGImage?)] = []
            sampledFrames.reserveCapacity(totalCells)
            for i in 0..<totalCells {
                if Task.isCancelled {
                    gen.cancelAllCGImageGeneration()
                    throw VideoExportError.cancelled
                }
                // Sample across 2%..98% to skip black fade-in/fade-out frames cleanly.
                let frac = 0.02 + (0.96 * Double(i) / Double(max(1, totalCells - 1)))
                let t = frac * durationSec
                let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
                sampledFrames.append((t, img))
            }

            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: canvasW,
                height: canvasH,
                bitsPerComponent: 8,
                bytesPerRow: canvasW * 4,
                space: displayP3Space,
                bitmapInfo: bitmapInfo
            ) else {
                throw VideoExportError.imageEncodingFailed
            }

            // Studio dark charcoal backdrop
            ctx.setFillColor(CGColor(colorSpace: displayP3Space, components: [0.085, 0.088, 0.100, 1.0])!)
            ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

            // Header title & metadata line (CoreGraphics origin is bottom-left)
            let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? title!
                : url.lastPathComponent
            let resolvedMeta: String = {
                if let meta = metadataLine, !meta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return meta
                }
                var parts: [String] = []
                if naturalPixelSize.width > 0 {
                    parts.append("\(Int(naturalPixelSize.width))×\(Int(naturalPixelSize.height))")
                }
                parts.append(String(format: "%.2g fps", fps))
                parts.append(TroveFormat.duration(durationSec))
                parts.append("\(cols)×\(rws)")
                return parts.joined(separator: "  ·  ")
            }()

            drawCoreTextLine(
                resolvedTitle,
                in: ctx,
                at: CGPoint(x: CGFloat(pad), y: CGFloat(canvasH - 36)),
                fontSize: 20,
                weight: .semibold,
                color: CGColor(colorSpace: displayP3Space, components: [0.95, 0.96, 0.98, 1.0])!
            )
            drawCoreTextLine(
                resolvedMeta,
                in: ctx,
                at: CGPoint(x: CGFloat(pad), y: CGFloat(canvasH - 58)),
                fontSize: 12.5,
                weight: .regular,
                color: CGColor(colorSpace: displayP3Space, components: [0.64, 0.68, 0.74, 1.0])!
            )

            // Subtle header divider
            ctx.setFillColor(CGColor(colorSpace: displayP3Space, components: [1, 1, 1, 0.10])!)
            ctx.fill(CGRect(x: pad, y: canvasH - headerH, width: canvasW - pad * 2, height: 1))

            // Draw cells top-to-bottom
            ctx.interpolationQuality = .high
            for r in 0..<rws {
                for c in 0..<cols {
                    let idx = r * cols + c
                    let cellX = CGFloat(pad + c * (tileW + gap))
                    let cellTop = CGFloat(canvasH - headerH - pad - r * (tileH + gap))
                    let cellRect = CGRect(x: cellX, y: cellTop - CGFloat(tileH), width: CGFloat(tileW), height: CGFloat(tileH))

                    ctx.saveGState()
                    let clipPath = CGPath(roundedRect: cellRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
                    ctx.addPath(clipPath)
                    ctx.clip()

                    ctx.setFillColor(CGColor(colorSpace: displayP3Space, components: [0.03, 0.032, 0.038, 1.0])!)
                    ctx.fill(cellRect)

                    if let frameCG = sampledFrames[idx].image {
                        let drawRect = aspectFitRect(
                            imageSize: CGSize(width: frameCG.width, height: frameCG.height),
                            in: cellRect
                        )
                        ctx.draw(frameCG, in: drawRect)
                    }

                    // Bottom-right SMPTE timecode burn-in pill
                    let tcText = formatSMPTE(seconds: sampledFrames[idx].time, fps: fps)
                    let pillW: CGFloat = 86
                    let pillH: CGFloat = 19
                    let pillRect = CGRect(x: cellRect.maxX - pillW - 6, y: cellRect.minY + 6, width: pillW, height: pillH)
                    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
                    ctx.setFillColor(CGColor(colorSpace: displayP3Space, components: [0, 0, 0, 0.68])!)
                    ctx.addPath(pillPath)
                    ctx.fillPath()

                    drawCoreTextLine(
                        tcText,
                        in: ctx,
                        at: CGPoint(x: pillRect.minX + 7, y: pillRect.minY + 4.5),
                        fontSize: 10.5,
                        weight: .medium,
                        monospaced: true,
                        color: CGColor(colorSpace: displayP3Space, components: [0.96, 0.97, 0.99, 0.96])!
                    )
                    ctx.restoreGState()

                    // Hairline card border
                    ctx.setStrokeColor(CGColor(colorSpace: displayP3Space, components: [1, 1, 1, 0.12])!)
                    ctx.setLineWidth(1)
                    ctx.addPath(clipPath)
                    ctx.strokePath()
                }
            }

            guard let outCG = ctx.makeImage() else {
                throw VideoExportError.imageEncodingFailed
            }
            try ensureParentDirectory(for: destinationURL)
            guard let dest = CGImageDestinationCreateWithURL(
                destinationURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw VideoExportError.imageEncodingFailed
            }
            CGImageDestinationAddImage(dest, outCG, nil)
            guard CGImageDestinationFinalize(dest) else {
                throw VideoExportError.imageEncodingFailed
            }
            return destinationURL
        }.value
    }

    // MARK: - 5. NLE Marker Exporters (FCPXML v1.10, CMX 3600 EDL, Premiere / Frame.io CSV)

    /// Generates valid **FCPXML v1.10** containing all shot/range markers (imports natively into Final Cut Pro & DaVinci Resolve).
    /// When `destinationURL` is provided, writes atomically to disk and returns the XML string.
    @discardableResult
    static func exportFCPXML(
        markers: [VideoMarkerExportItem],
        assetURL: URL,
        assetTitle: String,
        durationSeconds: Double,
        fps: Double = 30.0,
        startTimecodeSeconds: Double = 0.0,
        to destinationURL: URL? = nil
    ) throws -> String {
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        let (timebaseNum, timebaseDen) = rationalFrameDuration(for: safeFPS)
        let safeDur = max(1.0 / safeFPS, durationSeconds.isFinite ? durationSeconds : 1.0)
        let clipName = xmlEscape(assetTitle.isEmpty ? assetURL.deletingPathExtension().lastPathComponent : assetTitle)
        let srcString = xmlEscape(assetURL.absoluteString)
        let tcStartStr = fcpxmlRational(seconds: max(0, startTimecodeSeconds), frameNum: timebaseNum, frameDen: timebaseDen)
        let durStr = fcpxmlRational(seconds: safeDur, frameNum: timebaseNum, frameDen: timebaseDen)

        let sorted = markers.sorted { $0.startSeconds < $1.startSeconds }
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE fcpxml>",
            "<fcpxml version=\"1.10\">",
            "  <resources>",
            "    <format id=\"r1\" name=\"FFVideoFormatRateUndefined\" frameDuration=\"\(timebaseNum)/\(timebaseDen)s\"/>",
            "    <asset id=\"r2\" name=\"\(clipName)\" start=\"\(tcStartStr)\" duration=\"\(durStr)\" hasVideo=\"1\" hasAudio=\"1\" format=\"r1\">",
            "      <media-rep kind=\"original-media\" src=\"\(srcString)\"/>",
            "    </asset>",
            "  </resources>",
            "  <library>",
            "    <event name=\"Trove Shot Markers\">",
            "      <project name=\"\(clipName)\">",
            "        <sequence format=\"r1\" tcStart=\"\(tcStartStr)\" duration=\"\(durStr)\">",
            "          <spine>",
            "            <asset-clip ref=\"r2\" offset=\"\(tcStartStr)\" name=\"\(clipName)\" start=\"\(tcStartStr)\" duration=\"\(durStr)\">",
        ]

        for m in sorted {
            let startStr = fcpxmlRational(
                seconds: max(0, startTimecodeSeconds + m.startSeconds),
                frameNum: timebaseNum,
                frameDen: timebaseDen
            )
            let spanSec = max(Double(timebaseNum) / Double(timebaseDen), (m.endSeconds ?? m.startSeconds) - m.startSeconds)
            let mDurStr = fcpxmlRational(seconds: spanSec, frameNum: timebaseNum, frameDen: timebaseDen)
            let nameEsc = xmlEscape(m.label.isEmpty ? "Marker" : m.label)
            let noteAttr = m.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ""
                : " note=\"\(xmlEscape(m.note))\""
            lines.append("              <marker start=\"\(startStr)\" duration=\"\(mDurStr)\" value=\"\(nameEsc)\"\(noteAttr)/>")
        }

        lines.append(contentsOf: [
            "            </asset-clip>",
            "          </spine>",
            "        </sequence>",
            "      </project>",
            "    </event>",
            "  </library>",
            "</fcpxml>",
            "",
        ])

        let xml = lines.joined(separator: "\n")
        if let dst = destinationURL {
            try ensureParentDirectory(for: dst)
            try xml.write(to: dst, atomically: true, encoding: .utf8)
        }
        return xml
    }

    /// Generates a **CMX 3600 EDL** with DaVinci Resolve / Avid compatible marker locators.
    @discardableResult
    static func exportEDL(
        markers: [VideoMarkerExportItem],
        assetTitle: String,
        fps: Double = 30.0,
        startTimecodeSeconds: Double = 0.0,
        to destinationURL: URL? = nil
    ) throws -> String {
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        let titleClean = assetTitle.isEmpty ? "TROVE_MARKERS" : assetTitle
        let sorted = markers.sorted { $0.startSeconds < $1.startSeconds }
        var lines: [String] = [
            "TITLE: \(titleClean)",
            "FCM: NON-DROP FRAME",
            "",
        ]

        for (idx, m) in sorted.enumerated() {
            let eventNum = String(format: "%03d", idx + 1)
            let inSec = max(0, startTimecodeSeconds + m.startSeconds)
            let outSec = max(inSec + (1.0 / safeFPS), startTimecodeSeconds + (m.endSeconds ?? (m.startSeconds + 1.0 / safeFPS)))
            let inTC = formatSMPTE(seconds: inSec, fps: safeFPS)
            let outTC = formatSMPTE(seconds: outSec, fps: safeFPS)
            let framesDur = max(1, Int(((outSec - inSec) * safeFPS).rounded()))
            let resolveColor = resolveEDLColor(for: m.colorName)
            let labelClean = m.label.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
            let noteClean = m.note.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")

            lines.append("\(eventNum)  001      V     C        \(inTC) \(outTC) \(inTC) \(outTC)")
            lines.append("* FROM CLIP NAME: \(titleClean)")
            let comment = noteClean.isEmpty ? labelClean : "\(labelClean) - \(noteClean)"
            lines.append(" |C:\(resolveColor) |M:\(comment) |D:\(framesDur)")
            lines.append("")
        }

        let edl = lines.joined(separator: "\n")
        if let dst = destinationURL {
            try ensureParentDirectory(for: dst)
            try edl.write(to: dst, atomically: true, encoding: .utf8)
        }
        return edl
    }

    /// Generates Premiere Pro / Frame.io compatible RFC-4180 CSV marker list.
    @discardableResult
    static func exportCSV(
        markers: [VideoMarkerExportItem],
        assetTitle: String,
        fps: Double = 30.0,
        startTimecodeSeconds: Double = 0.0,
        to destinationURL: URL? = nil
    ) throws -> String {
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        let sorted = markers.sorted { $0.startSeconds < $1.startSeconds }
        var lines: [String] = [
            "Marker Name,Description,In,Out,Duration,Marker Type,Color,Clip Name",
        ]
        for m in sorted {
            let inSec = max(0, startTimecodeSeconds + m.startSeconds)
            let outSec = m.endSeconds.map { max(inSec, startTimecodeSeconds + $0) } ?? inSec
            let durSec = max(0, outSec - inSec)
            let row = [
                csvEscape(m.label.isEmpty ? "Marker" : m.label),
                csvEscape(m.note),
                csvEscape(formatSMPTE(seconds: inSec, fps: safeFPS)),
                csvEscape(formatSMPTE(seconds: outSec, fps: safeFPS)),
                csvEscape(formatSMPTE(seconds: durSec, fps: safeFPS)),
                csvEscape(m.endSeconds != nil ? "Range" : "Comment"),
                csvEscape(m.colorName),
                csvEscape(assetTitle),
            ].joined(separator: ",")
            lines.append(row)
        }
        let csv = lines.joined(separator: "\n") + "\n"
        if let dst = destinationURL {
            try ensureParentDirectory(for: dst)
            try csv.write(to: dst, atomically: true, encoding: .utf8)
        }
        return csv
    }

    /// Formats `seconds` as standard non-drop SMPTE `HH:MM:SS:FF`.
    static func formatSMPTE(seconds: Double, fps: Double = 30.0) -> String {
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let fpsInt = max(1, Int(safeFPS.rounded()))
        let totalFrames = Int((clamped * safeFPS).rounded())
        let ff = totalFrames % fpsInt
        let totalSec = totalFrames / fpsInt
        let ss = totalSec % 60
        let mm = (totalSec / 60) % 60
        let hh = totalSec / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    // MARK: - Private Helpers

    private static func validateReadableLocalFile(_ url: URL) throws {
        let path = url.path
        guard !path.isEmpty else { throw VideoExportError.fileMissing(path) }
        if ICloudPlatformService.isDataless(path: path) {
            throw VideoExportError.datalessCloudFile(path)
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw VideoExportError.fileMissing(path)
        }
    }

    private static func ensureParentDirectory(for url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private static func applyLookToFrame(
        _ cgImage: CGImage,
        lut: LUT3DAsset?,
        lutIntensity: Float,
        mirrorHorizontal: Bool,
        userRotationDeg: Int
    ) -> CGImage? {
        var ci = CIImage(cgImage: cgImage)

        if let lut, lutIntensity > 0.001, let graded = applyLUT(to: ci, lut: lut) {
            let alpha = max(0, min(1, CGFloat(lutIntensity)))
            if alpha >= 0.999 {
                ci = graded
            } else if let blend = CIFilter(name: "CIDissolveTransition") {
                blend.setValue(ci, forKey: kCIInputImageKey)
                blend.setValue(graded, forKey: kCIInputTargetImageKey)
                blend.setValue(alpha, forKey: kCIInputTimeKey)
                if let out = blend.outputImage {
                    ci = out
                }
            }
        }

        if mirrorHorizontal {
            ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ci.extent.width - 2 * ci.extent.origin.x, y: 0))
        }

        let normRot = ((userRotationDeg % 360) + 360) % 360
        if normRot != 0 {
            let rad = -CGFloat(normRot) * .pi / 180.0
            ci = ci.transformed(by: CGAffineTransform(rotationAngle: rad))
        }

        let extent = ci.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        return sharedCIContext.createCGImage(ci, from: extent, format: .RGBA8, colorSpace: displayP3Space)
    }

    private static func applyLUT(to image: CIImage, lut: LUT3DAsset) -> CIImage? {
        let count = lut.entryCount
        guard count > 0, lut.rgbaHalfPixels.count >= count * 4 else { return nil }
        var floatCube = [Float](repeating: 1.0, count: count * 4)
        for i in 0..<(count * 4) {
            floatCube[i] = Float(Float16(bitPattern: lut.rgbaHalfPixels[i]))
        }
        let cubeData = floatCube.withUnsafeBytes { Data($0) }
        guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(lut.size, forKey: "inputCubeDimension")
        filter.setValue(cubeData, forKey: "inputCubeData")
        filter.setValue(displayP3Space, forKey: "inputColorSpace")
        return filter.outputImage
    }

    private static func encodeImageData(_ image: CGImage, format: VideoFrameFormat, quality: Double) -> Data? {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, format.utTypeIdentifier, 1, nil) else {
            return nil
        }
        var props: [CFString: Any] = [:]
        if format == .jpeg || format == .heic {
            props[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(1.0, quality))
        }
        CGImageDestinationAddImage(dest, image, props.isEmpty ? nil : (props as CFDictionary))
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    private static func resolveCompatiblePreset(for asset: AVAsset, requested: VideoSubclipPreset) -> String {
        let compatible = AVAssetExportSession.exportPresets(compatibleWith: asset)
        if compatible.contains(requested.avPresetName) {
            return requested.avPresetName
        }
        if compatible.contains(AVAssetExportPresetPassthrough) {
            return AVAssetExportPresetPassthrough
        }
        if compatible.contains(AVAssetExportPresetHighestQuality) {
            return AVAssetExportPresetHighestQuality
        }
        return compatible.first ?? requested.avPresetName
    }

    private static func resolveOutputFileType(
        destinationURL: URL,
        supported: [AVFileType],
        preset: VideoSubclipPreset
    ) -> AVFileType {
        let ext = destinationURL.pathExtension.lowercased()
        if ext == "mov", supported.contains(.mov) { return .mov }
        if ext == "mp4", supported.contains(.mp4) { return .mp4 }
        if ext == "m4v", supported.contains(.m4v) { return .m4v }
        if preset == .proRes422 && supported.contains(.mov) { return .mov }
        if supported.contains(.mp4) { return .mp4 }
        if supported.contains(.mov) { return .mov }
        return supported.first ?? .mov
    }

    private static func aspectFitRect(imageSize: CGSize, in container: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return container }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: container.midX - w * 0.5,
            y: container.midY - h * 0.5,
            width: w,
            height: h
        )
    }

    private static func drawCoreTextLine(
        _ text: String,
        in ctx: CGContext,
        at origin: CGPoint,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        monospaced: Bool = false,
        color: CGColor
    ) {
        let nsFont: NSFont = monospaced
            ? NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
            : NSFont.systemFont(ofSize: fontSize, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): nsFont as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        CTLineDraw(line, ctx)
    }

    private static func rationalFrameDuration(for fps: Double) -> (Int, Int) {
        if abs(fps - 23.976) < 0.05 { return (1001, 24000) }
        if abs(fps - 29.97) < 0.05 { return (1001, 30000) }
        if abs(fps - 59.94) < 0.05 { return (1001, 60000) }
        let rounded = max(1, Int(fps.rounded()))
        return (100, rounded * 100)
    }

    private static func fcpxmlRational(seconds: Double, frameNum: Int, frameDen: Int) -> String {
        let frameDur = Double(frameNum) / Double(frameDen)
        let frames = max(0, Int((seconds / frameDur).rounded()))
        return "\(frames * frameNum)/\(frameDen)s"
    }

    private static func resolveEDLColor(for colorName: String) -> String {
        switch colorName.lowercased() {
        case "red": return "ResolveColorRed"
        case "orange", "yellow": return "ResolveColorYellow"
        case "green", "mint": return "ResolveColorGreen"
        case "purple", "pink": return "ResolveColorPurple"
        default: return "ResolveColorBlue"
        }
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func csvEscape(_ s: String) -> String {
        let needsQuote = s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r")
        guard needsQuote else { return s }
        return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func sanitizedFileStem(_ raw: String) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        return cleaned.isEmpty ? "video_clip" : String(cleaned.prefix(48))
    }
}

// MARK: - AppKit NSFilePromiseProvider for Video Subclip Drag-Out

private final class VideoSubclipFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let sourceURL: URL
    let inTime: Double
    let outTime: Double
    let preset: VideoSubclipPreset
    let suggestedFileName: String

    private static let exportQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.native.video.subclip.promise"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 1
        return q
    }()

    init(
        sourceURL: URL,
        inTime: Double,
        outTime: Double,
        preset: VideoSubclipPreset,
        suggestedFileName: String
    ) {
        self.sourceURL = sourceURL
        self.inTime = inTime
        self.outTime = outTime
        self.preset = preset
        self.suggestedFileName = suggestedFileName
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        suggestedFileName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.exportQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let src = sourceURL
        let i = inTime
        let o = outTime
        let p = preset

        Task.detached(priority: .userInitiated) {
            do {
                _ = try await VideoOutboundExporter.exportSubclip(
                    url: src,
                    inTime: i,
                    outTime: o,
                    to: url,
                    preset: p
                )
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

private final class VideoSubclipPromiseProvider: NSFilePromiseProvider {
    private let ownedDelegate: VideoSubclipFilePromiseDelegate

    init(fileType: String, ownedDelegate: VideoSubclipFilePromiseDelegate) {
        self.ownedDelegate = ownedDelegate
        super.init(fileType: fileType, delegate: ownedDelegate)
    }
}
