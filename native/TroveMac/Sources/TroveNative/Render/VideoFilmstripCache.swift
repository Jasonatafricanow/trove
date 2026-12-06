import AVFoundation
import CoreGraphics
import Foundation
import Metal

/// Bounded GPU LRU cache (`<= 64 MiB` VRAM) generating horizontal 5-frame Display P3
/// contact-sheet (`VideoFilmstrip`) composite `MTLTexture`s for the Video Workspace Lens Filmstrip mode (`mode = 7`).
///
/// Key invariants (AGENTS.md):
/// - Strictly bounded to `<= 64 MiB` GPU memory; `releaseAll()` immediately drops VRAM to `0 B` outside Filmstrip mode.
/// - Samples at `10% / 30% / 50% / 70% / 90%` (skipping black frame 0 / fade-ins) with `appliesPreferredTrackTransform = true`.
/// - Max 2 concurrent `AVAssetImageGenerator` tasks; cancelled immediately on ballistic scroll (`cancelPendingOnFastScroll()`).
/// - Download-storm Gate 4: strictly checks `ICloudPlatformService.isDataless(path:)` before touching `AVURLAsset`.
final class VideoFilmstripCache: @unchecked Sendable {
    private struct PendingRequest {
        let itemId: String
        let path: String
    }

    static let frameCount: Int = 5
    static let cellWidth: Int = 160
    static let cellHeight: Int = 90
    static let separatorWidth: Int = 1
    static let stripWidth: Int = frameCount * cellWidth + (frameCount - 1) * separatorWidth // 804 px
    static let stripHeight: Int = cellHeight // 90 px
    static let defaultMaxBytes: Int = 64 * 1024 * 1024 // 64 MiB hard VRAM cap
    static let sampleFractions: [Double] = [0.10, 0.30, 0.50, 0.70, 0.90]

    private let device: MTLDevice
    private let maxBytes: Int
    private let maxConcurrent: Int = 2

    private let lock = NSLock()
    private let cache: BoundedLRUCache<String, MTLTexture>
    private var generation: UInt64 = 1

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var pendingQueue: [PendingRequest] = []
    private var pendingIds: Set<String> = []
    private var negativeCache: Set<String> = [] // dataless / unreadable / non-video ids (bounded)
    private let maxPendingQueue = 48
    private let maxNegativeCache = 2048

    private var onTextureReady: (@Sendable () -> Void)?

    init(device: MTLDevice, maxBytes: Int = VideoFilmstripCache.defaultMaxBytes) {
        self.device = device
        let clamped = max(4 * 1024 * 1024, min(Self.defaultMaxBytes, maxBytes))
        self.maxBytes = clamped
        self.cache = BoundedLRUCache<String, MTLTexture>(maxBytes: clamped)
    }

    deinit {
        releaseAll()
    }

    var currentBytes: Int {
        lock.withLock { cache.totalBytes }
    }

    var cachedCount: Int {
        lock.withLock { cache.count }
    }

    func setOnTextureReady(_ cb: (@Sendable () -> Void)?) {
        lock.withLock {
            onTextureReady = cb
        }
    }

    /// O(1) render-thread lookup for a cached 5-frame horizontal Display P3 filmstrip texture.
    /// When `allowEnqueue == true` and the item is not cached (nor negatively cached), schedules
    /// bounded background extraction (max 2 concurrent) and notifies `onTextureReady` on completion.
    func texture(
        for itemId: String,
        originalPathProvider: @escaping () -> String?,
        allowEnqueue: Bool = true
    ) -> MTLTexture? {
        lock.lock()
        if let tex = cache.get(itemId) {
            lock.unlock()
            return tex
        }
        if !allowEnqueue || activeTasks[itemId] != nil || pendingIds.contains(itemId) || negativeCache.contains(itemId) {
            lock.unlock()
            return nil
        }
        lock.unlock()

        guard let path = originalPathProvider(), !path.isEmpty else {
            return nil
        }
        // Download-storm Gate 4: NEVER initiate AVURLAsset / AVAssetImageGenerator on SF_DATALESS files.
        if ICloudPlatformService.isDataless(path: path) || !FileManager.default.fileExists(atPath: path) {
            recordNegative(itemId: itemId)
            return nil
        }

        enqueueRequest(itemId: itemId, path: path)
        return nil
    }

    /// Cancels all queued & in-flight `AVAssetImageGenerator` tasks during ballistic scroll so
    /// decoder throughput is never wasted on scrolled-past video cards, while keeping already-cached tiles warm.
    func cancelPendingOnFastScroll() {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            pendingQueue.removeAll(keepingCapacity: true)
            pendingIds.removeAll(keepingCapacity: true)
            let active = Array(activeTasks.values)
            activeTasks.removeAll(keepingCapacity: true)
            return active
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    /// Clears negative cache (e.g. after cloud hydration completes or files come back online).
    func clearNegativeCache() {
        lock.withLock {
            negativeCache.removeAll(keepingCapacity: false)
        }
    }

    /// Immediately cancels all tasks and evicts all filmstrip GPU textures, dropping VRAM usage to `0 B`.
    /// Must be called when leaving Filmstrip mode, switching libraries, or tearing down the wall.
    func releaseAll() {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            generation &+= 1
            let active = Array(activeTasks.values)
            activeTasks.removeAll(keepingCapacity: false)
            pendingQueue.removeAll(keepingCapacity: false)
            pendingIds.removeAll(keepingCapacity: false)
            cache.removeAll(keepingCapacity: false)
            negativeCache.removeAll(keepingCapacity: false)
            return active
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    // MARK: - Bounded LIFO Scheduling

    private func recordNegative(itemId: String) {
        lock.withLock {
            if negativeCache.count >= maxNegativeCache {
                negativeCache.removeAll(keepingCapacity: true)
            }
            negativeCache.insert(itemId)
        }
    }

    private func enqueueRequest(itemId: String, path: String) {
        lock.lock()
        if cache.contains(itemId) || activeTasks[itemId] != nil || pendingIds.contains(itemId) || negativeCache.contains(itemId) {
            lock.unlock()
            return
        }
        pendingQueue.append(PendingRequest(itemId: itemId, path: path))
        pendingIds.insert(itemId)
        if pendingQueue.count > maxPendingQueue {
            let dropped = pendingQueue.removeFirst()
            pendingIds.remove(dropped.itemId)
        }
        pumpQueueLocked()
        lock.unlock()
    }

    private func pumpQueueLocked() {
        while activeTasks.count < maxConcurrent, let req = pendingQueue.popLast() {
            pendingIds.remove(req.itemId)
            if cache.contains(req.itemId) || negativeCache.contains(req.itemId) {
                continue
            }
            let gen = generation
            let itemId = req.itemId
            let path = req.path
            let task = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.buildFilmstrip(itemId: itemId, path: path, gen: gen)
            }
            activeTasks[itemId] = task
        }
    }

    private func finishTask(itemId: String, gen: UInt64) {
        lock.lock()
        if generation == gen {
            activeTasks.removeValue(forKey: itemId)
            pumpQueueLocked()
        }
        lock.unlock()
    }

    // MARK: - 5-Frame Horizontal Display P3 Composite Extraction

    private func buildFilmstrip(itemId: String, path: String, gen: UInt64) async {
        defer { finishTask(itemId: itemId, gen: gen) }

        guard !Task.isCancelled else { return }

        let asset: AVAsset
        if let apLocalId = ApplePhotosURI.localIdentifier(from: path) {
            let res = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: apLocalId,
                version: .edited,
                allowNetwork: false
            )
            guard !Task.isCancelled, let av = res.avAsset else {
                // Cloud-only video: do NOT record permanent negative so it renders right after hydration.
                if !res.isInCloud {
                    recordNegative(itemId: itemId)
                }
                return
            }
            asset = av
        } else {
            guard !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { return }
            let url = URL(fileURLWithPath: path)
            asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        }

        let durSec: Double
        do {
            let cmDur = try await asset.load(.duration)
            durSec = CMTimeGetSeconds(cmDur)
        } catch {
            recordNegative(itemId: itemId)
            return
        }
        guard !Task.isCancelled else { return }
        guard durSec.isFinite && durSec > 0.04 else {
            recordNegative(itemId: itemId)
            return
        }

        let genImg = AVAssetImageGenerator(asset: asset)
        genImg.appliesPreferredTrackTransform = true
        genImg.maximumSize = CGSize(width: Self.cellWidth * 2, height: Self.cellHeight * 2)
        let tolSec = durSec < 2.0 ? 0.04 : min(0.60, max(0.08, durSec * 0.04))
        let tol = CMTime(seconds: tolSec, preferredTimescale: 600)
        genImg.requestedTimeToleranceBefore = tol
        genImg.requestedTimeToleranceAfter = tol

        let fractions: [Double] = durSec < 0.5 ? [0.05, 0.25, 0.50, 0.75, 0.92] : Self.sampleFractions
        let times = fractions.map { frac in
            CMTime(seconds: max(0.0, min(durSec - 0.02, durSec * frac)), preferredTimescale: 600)
        }

        var frames: [CGImage?] = Array(repeating: nil, count: Self.frameCount)
        var capturedAny = false

        await withTaskCancellationHandler {
            var idx = 0
            for await result in genImg.images(for: times) {
                if Task.isCancelled { break }
                if case .success(requestedTime: let reqTime, image: let cg, actualTime: _) = result {
                    let reqSec = CMTimeGetSeconds(reqTime)
                    let targetSlot: Int
                    if reqSec.isFinite && durSec > 0 {
                        let reqFrac = reqSec / durSec
                        var best = min(idx, Self.frameCount - 1)
                        var bestDiff = Double.greatestFiniteMagnitude
                        for (i, f) in fractions.enumerated() {
                            let d = abs(f - reqFrac)
                            if d < bestDiff {
                                bestDiff = d
                                best = i
                            }
                        }
                        targetSlot = best
                    } else {
                        targetSlot = min(idx, Self.frameCount - 1)
                    }
                    frames[targetSlot] = cg
                    capturedAny = true
                }
                idx += 1
            }
        } onCancel: {
            genImg.cancelAllCGImageGeneration()
        }

        guard !Task.isCancelled else { return }
        guard capturedAny else {
            recordNegative(itemId: itemId)
            return
        }

        // Fill any missing slot with nearest decoded sibling so no slot renders blank black.
        for i in 0..<Self.frameCount where frames[i] == nil {
            for d in 1..<Self.frameCount {
                if i - d >= 0, let left = frames[i - d] {
                    frames[i] = left
                    break
                }
                if i + d < Self.frameCount, let right = frames[i + d] {
                    frames[i] = right
                    break
                }
            }
        }

        guard let tex = compositeFilmstripTexture(frames: frames) else {
            recordNegative(itemId: itemId)
            return
        }

        let byteSize = tex.width * tex.height * 4
        let cb: (@Sendable () -> Void)? = lock.withLock {
            guard generation == gen else { return nil }
            cache.set(itemId, value: tex, cost: byteSize)
            return onTextureReady
        }
        if let cb {
            DispatchQueue.main.async { cb() }
        }
    }

    private func compositeFilmstripTexture(frames: [CGImage?]) -> MTLTexture? {
        let w = Self.stripWidth
        let h = Self.stripHeight
        let bpr = w * 4
        var raw = [UInt8](repeating: 0, count: h * bpr)

        let drew = raw.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = RenderColorSpace.makeP3BGRAContext(data: base, width: w, height: h, bytesPerRow: bpr)
            else { return false }

            // Deep neutral cinema matte backdrop (visible for vertical 9:16 pillarbox & 1px frame dividers).
            ctx.setFillColor(red: 0.045, green: 0.047, blue: 0.055, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = .medium

            let cellW = CGFloat(Self.cellWidth)
            let cellH = CGFloat(Self.cellHeight)
            let sep = CGFloat(Self.separatorWidth)
            let cellAspect = cellW / cellH

            for i in 0..<Self.frameCount {
                guard let cg = frames[i] else { continue }
                let cellRect = CGRect(x: CGFloat(i) * (cellW + sep), y: 0, width: cellW, height: cellH)
                let srcW = max(1.0, CGFloat(cg.width))
                let srcH = max(1.0, CGFloat(cg.height))
                let srcAspect = srcW / srcH

                ctx.saveGState()
                ctx.clip(to: cellRect)
                let drawRect: CGRect
                if srcAspect < 0.75 {
                    // Vertical 9:16 / portrait clips: aspect-fit inside the cell matte so subjects aren't decapitated.
                    let fitW = cellH * srcAspect
                    drawRect = CGRect(
                        x: cellRect.minX + (cellW - fitW) * 0.5,
                        y: cellRect.minY,
                        width: fitW,
                        height: cellH
                    )
                } else if srcAspect > cellAspect {
                    // Ultra-wide / landscape clips: centered aspect-fill.
                    let fillW = cellH * srcAspect
                    drawRect = CGRect(
                        x: cellRect.minX + (cellW - fillW) * 0.5,
                        y: cellRect.minY,
                        width: fillW,
                        height: cellH
                    )
                } else {
                    let fillH = cellW / srcAspect
                    drawRect = CGRect(
                        x: cellRect.minX,
                        y: cellRect.minY + (cellH - fillH) * 0.5,
                        width: cellW,
                        height: fillH
                    )
                }
                ctx.draw(cg, in: drawRect)
                ctx.restoreGState()
            }
            return true
        }
        guard drew else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        // Tag as Display P3 so `CardTextureBinding` suppresses redundant sRGB->P3 shader conversion.
        tex.label = VideoSkimCache.p3TextureLabel
        raw.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bpr
                )
            }
        }
        return tex
    }
}
