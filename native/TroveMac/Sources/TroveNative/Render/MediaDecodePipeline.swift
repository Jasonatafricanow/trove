import AppKit
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import Metal
import QuartzCore

struct TextureKey: Hashable {
    let itemId: String
    let bucketPx: Int

    /// Default L0 cell dimension matching active GPU backend (`128` for ASTC 8×8, `64` for BC7 4×4).
    static var defaultL0CellPx: Int {
        guard let dev = TroveMetalCapabilities.sharedDevice else { return 128 }
        return TroveMetalCapabilities.supportsASTC(for: dev) ? 128 : 64
    }

    /// Exact physical pixel bucket with 1.0x+ sharpness target:
    /// - ASTC (`l0CellPx == 128`): `<= 112 -> 128` (L0 116px Display P3), `<= 240 -> 256` (L1 244px)
    /// - BC7 (`l0CellPx == 64`): `<= 60 -> 64` (L0 56px Display P3), `<= 240 -> 256` (L1 244px — avoids 128px L2 storm!)
    /// - `<= 512 -> 512`, `<= 1024 -> 1024`, `> 1024 -> 2048` (L2/L3 Display P3 / HDR)
    static func bucket(
        forDisplayMaxSide px: Float,
        backingScale: CGFloat,
        l0CellPx: Int = TextureKey.defaultL0CellPx
    ) -> Int {
        let target = Double(px) * Double(max(1.0, backingScale))
        if l0CellPx < 128 {
            if target <= 60.0 { return 64 }
            if target <= 240.0 { return 256 }
        } else {
            if target <= 112.0 { return 128 }
            if target <= 240.0 { return 256 }
        }
        if target <= 512.0 { return 512 }
        if target <= 1024.0 { return 1024 }
        return 2048
    }
}

struct DecodeRequest {
    let itemIdx: UInt32
    let bucketPx: Int
    let mediaKind: UInt8
    let priority: Int // 0 = viewport visible, 1 = inertial landing, 2+ = directional prefetch
    let thumbMaxDim: UInt16
    let sortScore: Float // finer radial/kinematic score within same priority band
    let assetDomain: AssetDomain
    let representation: AssetRepresentation
    let cardGrammar: CardGrammar?
    let compoundKind: CompoundKind
    let traits: AssetTraits

    init(
        itemIdx: UInt32,
        bucketPx: Int,
        mediaKind: UInt8,
        priority: Int,
        thumbMaxDim: UInt16 = 0,
        sortScore: Float = 0.0,
        assetDomain: AssetDomain = .unknown,
        representation: AssetRepresentation = .atomic,
        cardGrammar: CardGrammar? = nil,
        compoundKind: CompoundKind = .none,
        traits: AssetTraits = []
    ) {
        self.itemIdx = itemIdx
        self.bucketPx = bucketPx
        self.mediaKind = mediaKind
        self.priority = priority
        self.thumbMaxDim = thumbMaxDim
        self.sortScore = sortScore
        self.assetDomain = assetDomain
        self.representation = representation
        self.cardGrammar = cardGrammar
        self.compoundKind = compoundKind
        self.traits = traits
    }

    init(
        rect: TroveCardRectV4,
        bucketPx: Int,
        priority: Int,
        sortScore: Float = 0.0
    ) {
        self.init(
            itemIdx: rect.item_idx,
            bucketPx: bucketPx,
            mediaKind: rect.media_kind,
            priority: priority,
            thumbMaxDim: rect.thumb_max_dim,
            sortScore: sortScore,
            assetDomain: rect.assetDomain,
            representation: rect.representation,
            cardGrammar: rect.cardGrammar,
            compoundKind: rect.compoundKind,
            traits: AssetTraits(rawValue: UInt64(rect.media_flags))
        )
    }

    var packedKey: UInt64 {
        (UInt64(itemIdx) << 16) | UInt64(bucketPx & 0xFFFF)
    }
}

struct TextureLookupHit {
    let binding: CardTextureBinding
    let isExact: Bool
}

// MARK: - Pipeline

final class MediaDecodePipeline {
    let device: MTLDevice
    let blitQueue: MTLCommandQueue?
    private let diskCacheDir: URL?
    private let slowCacheRootDir: URL?
    private let slowCacheMaintenanceQueue = DispatchQueue(label: "com.trove.slowcache.lru", qos: .background)
    private var slowCacheWriteCounter: Int = 0
    private let maxSlowDiskCacheBytes: Int64 = 512 * 1024 * 1024 // 512 MiB LRU hard cap

    // Resident multi-tier stores
    private(set) var l0Store: L0AstcAtlasStore?
    private(set) var l1Pool: L1PageArrayPool
    var l2Heap: MTLHeap?
    var l2Heaps: [MTLHeap] = []
    let l2HeapSegmentBytes: Int = 64 * 1024 * 1024 // Lazy 64 MiB segmented growth (up to 4x = 256 MiB)
    let maxL2HeapSegments: Int = 4

    /// Enables HDR Gain Map / 10-bit+ decoding into `.rgba16Float` extended linear Display P3 L2 textures.
    private var _enableHDRDecode: Bool = false
    private var _syncLightweightPreviews: Bool = false

    // Lock protecting background decode state & LRU nodes (NEVER held during FFI or disk I/O!)
    let lock = NSLock()
    var generation: UInt64 = 1
    private var pausedForTransition = false
    var lastRenderedFrame: UInt64 = 1

    // Library index <-> itemId mapping (preserved across lib.rev reloads)
    private var boundLib: TroveLibraryHandle?
    private var boundLibPath: String = ""
    private var boundLibraryId: String = ""
    var itemIdByIdx: [String] = []
    var idxForItemId: [String: UInt32] = [:]

    // Main-thread lock-free slot table indexed directly by `UInt32 item_idx`
    struct MainSlotEntry {
        var itemId: String = ""
        var l0: L0SlotInfo? = nil
        var l1: L1SlotInfo? = nil
        var l2Best: TextureRef? = nil
        var l2BucketPx: Int = 0
        var firstEverLoadedAt: CFTimeInterval = 0.0
        var hiLoadedAt: CFTimeInterval = 0.0
    }
    var mainSlotArray: [MainSlotEntry] = []
    private var mainPendingL0Touches: [String] = []
    private var mainPendingL1Touches: [String] = []
    private var mainPendingL2Touches: [TextureKey] = []
    var dirtyL2SlotItemIds: Set<String> = []
    private var dirtyL0EvictedItemIds: Set<String> = []
    private var dirtyL1EvictedItemIds: Set<String> = []

    // L2 LRU Standalone Texture Cache (512 / 1024 / 2048)
    final class L2Node {
        let key: TextureKey
        let texture: MTLTexture
        let pixelWidth: Int
        let pixelHeight: Int
        let byteCost: Int
        let isSRGBSource: Bool
        let isHDR: Bool
        var uploadedAt: CFTimeInterval
        var lastUsedFrame: UInt64

        init(
            key: TextureKey,
            texture: MTLTexture,
            pixelWidth: Int,
            pixelHeight: Int,
            byteCost: Int,
            isSRGBSource: Bool,
            isHDR: Bool = false,
            uploadedAt: CFTimeInterval,
            lastUsedFrame: UInt64
        ) {
            self.key = key
            self.texture = texture
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.byteCost = byteCost
            self.isSRGBSource = isSRGBSource
            self.isHDR = isHDR
            self.uploadedAt = uploadedAt
            self.lastUsedFrame = lastUsedFrame
        }
    }

    let l2Cache: BoundedLRUCache<TextureKey, L2Node>
    var l2ByItemId: [String: [Int: L2Node]] = [:]
    let maxL2Entries: Int
    let maxL2Bytes: Int

    var retiredL2Textures: [(tex: MTLTexture, expireAfterFrame: UInt64)] = []
    var retiredL2Heaps: [(heap: MTLHeap, expireAfterFrame: UInt64)] = []
    var retiredStagingBuffers: [(buf: MTLBuffer, expireAfterFrame: UInt64)] = []
    var pendingStagingTrim: Bool = false

    struct PendingL2Upload {
        let key: TextureKey
        let itemId: String
        let width: Int
        let height: Int
        let bpr: Int
        let bytes: Data
        let pixelFormat: MTLPixelFormat
        let isSRGBSource: Bool
        let isHDR: Bool
        let gen: UInt64
    }
    var pendingL2Uploads: [PendingL2Upload] = []
    var pendingL2IndexByKey: [TextureKey: Int] = [:]
    var l2StagingBuffers: [MTLBuffer?] = [nil, nil, nil]
    var l2StagingCapacities: [Int] = [0, 0, 0]

    // Track source limits & failure backoff per itemId
    private var lastBoundRev: UInt64 = 0
    private var nativeMaxReachedByItemId: [String: Int] = [:]
    private var failureBackoffUntil: [UInt64: CFTimeInterval] = [:]

    // Decode queues & priority scheduling
    struct QueueEntry {
        let req: DecodeRequest
        let itemId: String
    }
    var pendingByKey: [UInt64: QueueEntry] = [:]
    var slowPendingByKey: [UInt64: (req: DecodeRequest, itemId: String, thumbPath: String?, origPath: String?)] = [:]
    var inFlightKeys: Set<UInt64> = []
    private var activeWorkers = 0
    private var activeSlowWorkers = 0
    private var readyScheduled = false
    private var readyHandler: (() -> Void)?

    // Scratch sets reused across submitBatch calls
    private var keepPackedScratch: Set<UInt64> = []
    private var stalePackedScratch: [UInt64] = []

    private let maxConcurrent: Int
    private let maxConcurrentSlow: Int = 2
    private let decodeQueue: DispatchQueue
    let colorSpaceP3: CGColorSpace
    let colorSpaceSRGB: CGColorSpace
    let colorSpaceExtendedLinearP3: CGColorSpace
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private static let imageIOOnlyRasterExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "heif", "tif", "tiff", "avif", "ico", "jxl"
    ]

    /// Extensions directly decodable by `CGImageSource` in background L0 ASTC baking.
    /// Non-ImageIO assets (audio, video, SVG, PDF, fonts, 3D, code, archives) skip direct L0 baking
    /// and feed L0 cleanly via `l0Store.ingestExternalCGImage` once `decodeSlowFallback` completes.
    private static let directL0ImageIOExts: Set<String> = imageIOOnlyRasterExts
        .union(MediaImageDecoder.rawExts)
        .union(["psd", "psb", "exr", "hdr", "heics", "apng", "jp2", "tga"])

    private static func isDirectL0ImageIOPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if ApplePhotosURI.isApplePhotosPath(path) { return true }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return directL0ImageIOExts.contains(ext)
    }

    /// Active-content / HTML / WebArchive extensions that MUST NEVER be sent to QuickLook
    /// (must be rendered only through pre-baked raster covers or Phase 2 sandboxed WKWebView).
    private static let quickLookBlockedActiveExts: Set<String> = [
        "html", "htm", "xhtml", "webarchive", "mhtml", "mht"
    ]

    /// Non-visual text / code / swatch / LUT / AI-weight / archive / interactive-motion extensions
    /// that must skip QuickLook to avoid blocking the 2-slot slow decode pool with useless generic icons.
    private static let nonVisualNoQuickLookExts: Set<String> = [
        // Plain text, prompts, configs, subtitles, source code
        "txt", "md", "markdown", "prompt", "json", "yaml", "yml", "toml", "xml", "csv", "tsv",
        "ini", "env", "log", "srt", "vtt", "ass", "ssa", "lrc",
        "js", "mjs", "cjs", "ts", "tsx", "jsx", "py", "rs", "swift", "c", "cc", "cpp", "h", "hpp",
        "m", "mm", "java", "kt", "go", "rb", "php", "css", "scss", "less", "sass", "sh", "bash",
        "zsh", "sql", "glsl", "wgsl", "metal", "hlsl", "lua",
        // Swatches, LUTs, AI model weights, workflows
        "ase", "aco", "clr", "swatches", "cube", "3dl", "look",
        "safetensors", "ckpt", "gguf", "onnx", "pt", "pth", "bin",
        // Bookmarks & raw archives
        "url", "webloc", "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz",
        // Interactive motion containers without ImageIO/AVFoundation decoders
        "lottie", "riv", "svga", "pag",
    ]

    /// Non-PCM audio extensions (MIDI) that cannot be decoded by `AVAudioFile` for waveform cover baking.
    private static let audioIconOnlyExts: Set<String> = [
        "mid", "midi"
    ]

    /// Decodable audio formats eligible for Phase 2 64-bar studio waveform cover baking via `AudioWaveformStore`.
    private static let audioWaveformDecodableExts: Set<String> = [
        "wav", "aif", "aiff", "caf", "mp3", "m4a", "aac", "flac", "alac", "ogg", "opus", "wma"
    ]

    /// Paginated / rich document extensions supported by QuickLook even inside `AssetDomain.textCode`.
    private static let visualDocumentExts: Set<String> = [
        "pdf", "epub", "cbz", "cbr", "doc", "docx", "ppt", "pptx", "xls", "xlsx",
        "key", "pages", "numbers", "rtf"
    ]

    // Locked `AssetTraits` bit positions matching `trove-types/src/taxonomy.rs` (bits 0..=63).
    private static let traitInteractiveMotion: UInt64 = 1 << 14
    private static let traitImageSequence: UInt64 = 1 << 15
    private static let traitAudioWaveform: UInt64 = 1 << 16
    private static let traitPbrMaterial: UInt64 = 1 << 20
    private static let traitHdri360: UInt64 = 1 << 21
    private static let traitLut3d: UInt64 = 1 << 22
    private static let traitPromptTemplate: UInt64 = 1 << 25
    private static let traitCodeSnippet: UInt64 = 1 << 26
    private static let traitEbookSpread: UInt64 = 1 << 27
    private static let traitArchiveInspectable: UInt64 = 1 << 28
    private static let traitWebBookmark: UInt64 = 1 << 29
    private static let traitIsVirtual: UInt64 = 1 << 31
    private static let traitLivePhoto: UInt64 = 1 << 37
    private static let traitBrushPack: UInt64 = 1 << 49
    private static let traitPaletteSwatch: UInt64 = 1 << 50
    private static let traitEasingCurve: UInt64 = 1 << 51
    private static let traitDesignTokens: UInt64 = 1 << 52
    private static let traitAigcModel: UInt64 = 1 << 54
    private static let traitWorkflowGraph: UInt64 = 1 << 55
    private static let traitReadableText: UInt64 = 1 << 59
    private static let traitTimedSubtitle: UInt64 = 1 << 60

    static let stateAttachmentPrefix = "state_attachments/"

    init(
        device: MTLDevice,
        maxEntries: Int = 2000,
        maxBytes: Int = 384 * 1024 * 1024,
        diskCacheDir: URL? = nil
    ) {
        self.device = device
        self.blitQueue = device.makeCommandQueue()
        let effectiveL2Bytes = min(
            maxBytes,
            TroveMetalCapabilities.vramBudgetBytes(
                for: device,
                physicalFraction: 0.06,
                vramFraction: 0.15,
                minBytes: min(maxBytes, 64 * 1024 * 1024),
                maxBytes: maxBytes
            )
        )
        self.maxL2Entries = maxEntries
        self.maxL2Bytes = effectiveL2Bytes
        self.l2Cache = BoundedLRUCache<TextureKey, L2Node>(maxCount: maxEntries, maxBytes: effectiveL2Bytes)
        let resolvedThumbDir = diskCacheDir ?? TrovePaths.nativeThumbCacheDir()
        self.diskCacheDir = resolvedThumbDir
        let resolvedSlowRoot: URL
        if let customDir = diskCacheDir {
            resolvedSlowRoot = customDir.appendingPathComponent("slow", isDirectory: true)
        } else {
            resolvedSlowRoot = TrovePaths.stateRoot().appendingPathComponent("thumbcache/slow", isDirectory: true)
        }
        self.slowCacheRootDir = resolvedSlowRoot

        for dir in [resolvedThumbDir, resolvedSlowRoot] {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                fputs("[MediaDecodePipeline] createDirectory failed: \(error.localizedDescription)\n", stderr)
            }
        }

        // Lazy L1 startup: 4 slices (88 MiB) instead of 16 slices (352 MiB); cap 32 on <=16GB Macs, 48 on >16GB,
        // further bounded by `device.recommendedMaxWorkingSetSize` so 1.5 GB Intel iGPUs & 2-4 GB AMD dGPUs never OOM.
        let physGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
        let baseL1Slices = physGB <= 18 ? 32 : 48
        let l1SliceBytes = 22 * 1024 * 1024
        let l1VramBudget = TroveMetalCapabilities.vramBudgetBytes(
            for: device,
            physicalFraction: 0.12,
            vramFraction: 0.25,
            minBytes: 4 * l1SliceBytes,
            maxBytes: baseL1Slices * l1SliceBytes
        )
        let l1MaxSlices = min(baseL1Slices, max(4, l1VramBudget / l1SliceBytes))
        self.l1Pool = L1PageArrayPool(device: device, initialSlices: 4, maxSlices: l1MaxSlices)
        self.l0Store = L0AstcAtlasStore(device: device, expectedItemCount: 2048)

        // Start L2 MTLHeap lazily at 64 MiB (1st segment) instead of eagerly consuming 256 MiB at launch
        let heapDesc = MTLHeapDescriptor()
        heapDesc.storageMode = .private
        heapDesc.cpuCacheMode = .defaultCache
        heapDesc.size = self.l2HeapSegmentBytes
        heapDesc.hazardTrackingMode = .tracked
        if let heap = device.makeHeap(descriptor: heapDesc) {
            heap.label = "L2_Private_Texture_Heap_0"
            self.l2Heap = heap
            self.l2Heaps = [heap]
        }

        let cores = ProcessInfo.processInfo.activeProcessorCount
        self.maxConcurrent = min(10, max(4, cores - 2))
        self.decodeQueue = DispatchQueue(
            label: "com.trove.native.media.decode",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.colorSpaceP3 = RenderColorSpace.displayP3
        self.colorSpaceSRGB = RenderColorSpace.sRGB
        self.colorSpaceExtendedLinearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? RenderColorSpace.displayP3

        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: decodeQueue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            let event = src.data
            if event.contains(.critical) {
                self.trimMemory(targetFraction: 0.15)
            } else if event.contains(.warning) {
                self.trimMemory(targetFraction: 0.50)
            }
        }
        src.resume()
        self.memoryPressureSource = src
        wireL0Callbacks()
    }

    private func wireL0Callbacks() {
        l0Store?.onTilesReady = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let cb = self.scheduleReadyNotifyLocked()
            self.lock.unlock()
            self.dispatchReadyCallback(cb)
        }
    }

    deinit {
        l0Store?.onTilesReady = nil
        memoryPressureSource?.cancel()
    }

    var l0ArrayTexture: MTLTexture? { l0Store?.arrayTexture }
    var l1ArrayTexture: MTLTexture? { l1Pool.arrayTexture }
    var l0CellPx: Int { l0Store?.cellPx ?? 128 }
    var l0LodMaxClamp: Float { l0Store?.lodMaxClamp ?? 3.0 }

    var currentBytes: Int {
        let l2B = lock.withLock { l2Cache.totalBytes }
        return l2B + (l0Store?.gpuBytes ?? 0) + l1Pool.gpuBytes
    }

    var cachedCount: Int {
        let l2C = lock.withLock { l2Cache.count }
        return l2C + (l0Store?.tileCount ?? 0) + l1Pool.occupiedSlotCount
    }

    var enableHDRDecode: Bool {
        get {
            lock.lock()
            let v = _enableHDRDecode
            lock.unlock()
            return v
        }
        set {
            setHDRDecodeEnabled(newValue)
        }
    }

    /// When true on a `.trovelib` library, writes compact (~256px) JPEG previews into
    /// `.trovelib/attachments/previews/` as tiles decode so other Macs can preview cloud-only items offline.
    var syncLightweightPreviews: Bool {
        get {
            lock.lock()
            let v = _syncLightweightPreviews
            lock.unlock()
            return v
        }
        set {
            lock.lock()
            _syncLightweightPreviews = newValue
            lock.unlock()
        }
    }

    func setHDRDecodeEnabled(_ enabled: Bool) {
        lock.lock()
        guard _enableHDRDecode != enabled else {
            lock.unlock()
            return
        }
        _enableHDRDecode = enabled
        generation &+= 1
        let expireFrame = lastRenderedFrame + 3
        if enabled {
            // Re-decode visible L2 assets so HDR originals upgrade cleanly to `.rgba16Float`
            // while keeping Display P3 L0/L1 resident with zero blank flash.
            // O(L2) mainSlotArray clear (<= maxL2Entries, avoids O(500k) full scan)
            for iid in l2ByItemId.keys {
                if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                    mainSlotArray[Int(idx)].l2Best = nil
                    mainSlotArray[Int(idx)].l2BucketPx = 0
                }
            }
            for iid in dirtyL2SlotItemIds {
                if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                    mainSlotArray[Int(idx)].l2Best = nil
                    mainSlotArray[Int(idx)].l2BucketPx = 0
                }
            }
            l2Cache.removeAll(keepingCapacity: true) { _, node, _ in
                self.retiredL2Textures.append((node.texture, expireFrame))
            }
            l2ByItemId.removeAll(keepingCapacity: true)
            dirtyL2SlotItemIds.removeAll(keepingCapacity: true)
            pendingL2Uploads.removeAll(keepingCapacity: true)
            pendingL2IndexByKey.removeAll(keepingCapacity: true)
            nativeMaxReachedByItemId.removeAll(keepingCapacity: true)
        } else {
            // Turning HDR OFF: evict only HDR (`.rgba16Float` / `isHDR`) L2 nodes to reclaim 8Bpp VRAM
            // while preserving SDR Display P3 L2 cache.
            var hdrNodes: [L2Node] = []
            l2Cache.forEachValue { _, node in
                if node.isHDR || node.texture.pixelFormat == .rgba16Float {
                    hdrNodes.append(node)
                }
            }
            for node in hdrNodes {
                retiredL2Textures.append((node.texture, expireFrame))
                removeL2NodeLocked(node)
            }
            pendingL2Uploads.removeAll { $0.isHDR || $0.pixelFormat == .rgba16Float }
            rebuildPendingL2IndexLocked()
            if !dirtyL2SlotItemIds.isEmpty {
                for iid in dirtyL2SlotItemIds {
                    guard let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count else { continue }
                    if let map = l2ByItemId[iid], let best = pickBestL2NodeLocked(map, desiredBucket: 2048) {
                        mainSlotArray[Int(idx)].l2Best = TextureRef(
                            kind: .l2Bindless,
                            uvRect: SIMD4<Float>(0, 0, 1, 1),
                            texOrSliceIndex: 0,
                            texture: best.texture,
                            pixelWidth: best.pixelWidth,
                            pixelHeight: best.pixelHeight,
                            isSRGBSource: best.isSRGBSource,
                            firstLoadedAt: mainSlotArray[Int(idx)].firstEverLoadedAt,
                            isHDR: best.isHDR
                        )
                        mainSlotArray[Int(idx)].l2BucketPx = best.key.bucketPx
                    } else {
                        mainSlotArray[Int(idx)].l2Best = nil
                        mainSlotArray[Int(idx)].l2BucketPx = 0
                    }
                }
                dirtyL2SlotItemIds.removeAll(keepingCapacity: true)
            }
        }
        pendingByKey.removeAll(keepingCapacity: true)
        slowPendingByKey.removeAll(keepingCapacity: true)
        inFlightKeys.removeAll(keepingCapacity: true)
        let cb = scheduleReadyNotifyLocked()
        lock.unlock()
        dispatchReadyCallback(cb)
    }

    func setOnReady(_ handler: (() -> Void)?) {
        lock.lock()
        readyHandler = handler
        lock.unlock()
    }

    func setPausedForTransition(_ paused: Bool) {
        lock.lock()
        let changed = (pausedForTransition != paused)
        pausedForTransition = paused
        if changed && !paused {
            pumpLocked()
            pumpSlowLocked()
        }
        lock.unlock()
    }

    /// Propagates scroll/zoom/resize interaction activity to the thermal-aware L0 baker.
    func setInteractionActive(_ active: Bool) {
        l0Store?.setInteractionActive(active)
    }

    /// Returns the highest-resolution VRAM-resident L2 `MTLTexture` for `itemId` so `MetalMediaStageView`
    /// and Lightbox can perform zero-flash handoff straight from the wall's GPU memory.
    func residentL2Texture(forItemId itemId: String) -> (texture: MTLTexture, pixelWidth: Int, pixelHeight: Int, isSRGBSource: Bool, isHDR: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = l2ByItemId[itemId],
              let best = pickBestL2NodeLocked(map, desiredBucket: 2048)
        else { return nil }
        return (best.texture, best.pixelWidth, best.pixelHeight, best.isSRGBSource, best.isHDR)
    }

    /// Binds a library for the first time or when switching libraries: opens persistent windowed L0 `mmap` atlas
    /// and populates lock-free `mainSlotArray`.
    func bindLibrary(_ lib: TroveLibraryHandle, libPath: String = "", clearDiskCache: Bool = false) {
        let ids = lib.allItemIds()
        let count = max(ids.count, lib.itemCount)

        if l0Store == nil || boundLibPath != libPath || clearDiskCache {
            l0Store = L0AstcAtlasStore(device: device, expectedItemCount: count)
            wireL0Callbacks()
            if !libPath.isEmpty {
                l0Store?.openLibraryCache(libraryPath: libPath, clearExisting: clearDiskCache)
            }
        }

        var committedRestored: [String: L0SlotInfo] = [:]
        if let store = l0Store, store.mmapRestoredCount > 0, let q = blitQueue {
            // Bounded startup blit budget: on <=24k libs all tiles finish in <60ms; on 500k libs only
            // the first 2048 window tiles pre-fault immediately (<35ms) and the rest page in on demand!
            let maxWait = count > 32_000 ? 120.0 : 600.0
            let committed = store.flushAllPendingUploadsSync(commandQueue: q, maxWaitMs: maxWait)
            committedRestored.reserveCapacity(committed.count)
            for (iid, info) in committed {
                committedRestored[iid] = info
            }
        }

        var newSlots: [MainSlotEntry] = []
        newSlots.reserveCapacity(ids.count)
        var newIdxMap: [String: UInt32] = [:]
        newIdxMap.reserveCapacity(ids.count)

        let effectiveLibPath = libPath.isEmpty ? lib.path : libPath
        let resolvedLibId = Self.resolveLibraryId(lib: lib, libPath: effectiveLibPath)

        lock.lock()
        boundLib = lib
        boundLibPath = libPath
        boundLibraryId = resolvedLibId
        lastBoundRev = lib.rev
        itemIdByIdx = ids
        dirtyL2SlotItemIds.removeAll(keepingCapacity: true)
        dirtyL0EvictedItemIds.removeAll(keepingCapacity: true)
        dirtyL1EvictedItemIds.removeAll(keepingCapacity: true)
        for (i, iid) in ids.enumerated() {
            newIdxMap[iid] = UInt32(i)
            var entry = MainSlotEntry(itemId: iid)
            if let l0 = committedRestored[iid] {
                entry.l0 = l0
            }
            if let itemMap = l2ByItemId[iid], let best = pickBestL2NodeLocked(itemMap, desiredBucket: 256) {
                entry.l2Best = TextureRef(
                    kind: .l2Bindless,
                    uvRect: SIMD4<Float>(0, 0, 1, 1),
                    texOrSliceIndex: 0,
                    texture: best.texture,
                    pixelWidth: best.pixelWidth,
                    pixelHeight: best.pixelHeight,
                    isSRGBSource: best.isSRGBSource,
                    firstLoadedAt: 0.0,
                    isHDR: best.isHDR
                )
                entry.l2BucketPx = best.key.bucketPx
            }
            newSlots.append(entry)
        }
        idxForItemId = newIdxMap
        mainSlotArray = newSlots
        lock.unlock()
    }

    /// O(Δ) `< 1 ms` incremental rebind powered by `trove_lib_delta_since_rev` (`item_uid` rev log).
    /// Eliminates 500k `allItemIds()` String array rebuilds on metadata edits and append-only imports.
    func rebindDelta(lib: TroveLibraryHandle, sinceRev: UInt64? = nil) {
        let (prevRev, oldCount, prevLastId): (UInt64, Int, String?) = lock.withLock {
            (sinceRev ?? lastBoundRev, itemIdByIdx.count, itemIdByIdx.last)
        }
        let currentCount = lib.itemCount
        if let delta = lib.deltaSinceRev(prevRev), !delta.fullReset {
            if delta.rev == prevRev && currentCount == oldCount {
                lock.withLock { boundLib = lib }
                return
            }

            // Fast path A: unchanged item count -> inspect ONLY delta.changedIndices (typically 1..64 items)
            if currentCount == oldCount {
                var changedPairs: [(Int, String)] = []
                changedPairs.reserveCapacity(delta.changedIndices.count)
                for rawIdx in delta.changedIndices {
                    let i = Int(rawIdx)
                    if i >= 0 && i < currentCount, let iid = lib.itemId(itemIdx: rawIdx) {
                        changedPairs.append((i, iid))
                    }
                }
                lock.lock()
                boundLib = lib
                lastBoundRev = delta.rev
                var idChanged = false
                for (i, iid) in changedPairs where i < itemIdByIdx.count {
                    if itemIdByIdx[i] != iid {
                        idChanged = true
                        let oldId = itemIdByIdx[i]
                        if idxForItemId[oldId] == UInt32(i) {
                            idxForItemId.removeValue(forKey: oldId)
                        }
                        itemIdByIdx[i] = iid
                        idxForItemId[iid] = UInt32(i)
                        var entry = MainSlotEntry(itemId: iid)
                        if let itemMap = l2ByItemId[iid], let best = pickBestL2NodeLocked(itemMap, desiredBucket: 512) {
                            entry.l2Best = TextureRef(
                                kind: .l2Bindless,
                                uvRect: SIMD4<Float>(0, 0, 1, 1),
                                texOrSliceIndex: 0,
                                texture: best.texture,
                                pixelWidth: best.pixelWidth,
                                pixelHeight: best.pixelHeight,
                                isSRGBSource: best.isSRGBSource,
                                firstLoadedAt: 0.0,
                                isHDR: best.isHDR
                            )
                            entry.l2BucketPx = best.key.bucketPx
                        }
                        if i < mainSlotArray.count {
                            mainSlotArray[i] = entry
                        }
                    }
                }
                if idChanged {
                    pendingByKey.removeAll(keepingCapacity: true)
                    slowPendingByKey.removeAll(keepingCapacity: true)
                }
                lock.unlock()
                return
            }

            // Fast path B: append-only import (`currentCount > oldCount`, existing prefix untouched)
            if currentCount > oldCount {
                let prefixIntact: Bool = {
                    guard oldCount > 0 else { return true }
                    return lib.itemId(itemIdx: UInt32(oldCount - 1)) == prevLastId
                }()
                if prefixIntact {
                    let addedCount = currentCount - oldCount
                    var appendedIds: [String] = []
                    appendedIds.reserveCapacity(addedCount)
                    for i in oldCount..<currentCount {
                        appendedIds.append(lib.itemId(itemIdx: UInt32(i)) ?? "")
                    }
                    lock.lock()
                    boundLib = lib
                    lastBoundRev = delta.rev
                    itemIdByIdx.reserveCapacity(currentCount)
                    mainSlotArray.reserveCapacity(currentCount)
                    for (offset, iid) in appendedIds.enumerated() {
                        let idx = UInt32(oldCount + offset)
                        itemIdByIdx.append(iid)
                        if !iid.isEmpty {
                            idxForItemId[iid] = idx
                        }
                        var entry = MainSlotEntry(itemId: iid)
                        if let itemMap = l2ByItemId[iid], let best = pickBestL2NodeLocked(itemMap, desiredBucket: 512) {
                            entry.l2Best = TextureRef(
                                kind: .l2Bindless,
                                uvRect: SIMD4<Float>(0, 0, 1, 1),
                                texOrSliceIndex: 0,
                                texture: best.texture,
                                pixelWidth: best.pixelWidth,
                                pixelHeight: best.pixelHeight,
                                isSRGBSource: best.isSRGBSource,
                                firstLoadedAt: 0.0,
                                isHDR: best.isHDR
                            )
                            entry.l2BucketPx = best.key.bucketPx
                        }
                        mainSlotArray.append(entry)
                    }
                    lock.unlock()
                    return
                }
            }
        }

        // Full reset / shrink / reorder fallback
        rebindAllFull(lib: lib)
    }

    /// Re-maps `item_idx -> itemId` after `lib.rev` metadata/filter/sort edits WITHOUT wiping GPU textures.
    /// Automatically dispatches through `< 1 ms` incremental `rebindDelta(lib:)` first.
    func rebindItemIndices(lib: TroveLibraryHandle) {
        rebindDelta(lib: lib)
    }

    private func rebindAllFull(lib: TroveLibraryHandle) {
        let ids = lib.allItemIds()
        let curRev = lib.rev

        lock.lock()
        boundLib = lib
        lastBoundRev = curRev
        if ids.count == itemIdByIdx.count && ids == itemIdByIdx {
            // Fast path: pure metadata edit (star/tag/triage) where index ordering did not change!
            pendingByKey.removeAll(keepingCapacity: true)
            slowPendingByKey.removeAll(keepingCapacity: true)
            lock.unlock()
            return
        }
        lock.unlock()

        let l0Snap = l0Store?.slotSnapshot() ?? [:]

        var newSlots: [MainSlotEntry] = []
        newSlots.reserveCapacity(ids.count)
        var newIdxMap: [String: UInt32] = [:]
        newIdxMap.reserveCapacity(ids.count)

        lock.lock()
        boundLib = lib
        lastBoundRev = curRev
        var oldSlotById: [String: MainSlotEntry] = [:]
        oldSlotById.reserveCapacity(mainSlotArray.count)
        for s in mainSlotArray where !s.itemId.isEmpty {
            oldSlotById[s.itemId] = s
        }

        for (i, iid) in ids.enumerated() {
            newIdxMap[iid] = UInt32(i)
            if var prev = oldSlotById[iid] {
                if prev.l0 == nil { prev.l0 = l0Snap[iid] }
                newSlots.append(prev)
            } else {
                var entry = MainSlotEntry(itemId: iid, l0: l0Snap[iid])
                if let itemMap = l2ByItemId[iid], let best = pickBestL2NodeLocked(itemMap, desiredBucket: 512) {
                    entry.l2Best = TextureRef(
                        kind: .l2Bindless,
                        uvRect: SIMD4<Float>(0, 0, 1, 1),
                        texOrSliceIndex: 0,
                        texture: best.texture,
                        pixelWidth: best.pixelWidth,
                        pixelHeight: best.pixelHeight,
                        isSRGBSource: best.isSRGBSource,
                        firstLoadedAt: 0.0,
                        isHDR: best.isHDR
                    )
                    entry.l2BucketPx = best.key.bucketPx
                }
                newSlots.append(entry)
            }
        }
        itemIdByIdx = ids
        idxForItemId = newIdxMap
        pendingByKey.removeAll(keepingCapacity: true)
        slowPendingByKey.removeAll(keepingCapacity: true)
        mainSlotArray = newSlots
        lock.unlock()
    }

    /// Explicit user action "Clear Texture Cache" / library switch — resets volatile L1/L2 (and optionally L0).
    func clear(includeL0: Bool = false) {
        AsyncThumbnailCache.shared.clear()
        lock.lock()
        generation &+= 1
        let capturedPath = boundLibPath
        let capturedCount = max(256, itemIdByIdx.count)
        l1Pool.clear()
        l2Cache.removeAll(keepingCapacity: true)
        l2ByItemId.removeAll(keepingCapacity: true)
        pendingL2Uploads.removeAll(keepingCapacity: true)
        pendingL2IndexByKey.removeAll(keepingCapacity: true)
        retiredL2Textures.removeAll(keepingCapacity: true)
        pendingByKey.removeAll(keepingCapacity: true)
        slowPendingByKey.removeAll(keepingCapacity: true)
        inFlightKeys.removeAll(keepingCapacity: true)
        nativeMaxReachedByItemId.removeAll(keepingCapacity: true)
        failureBackoffUntil.removeAll(keepingCapacity: true)
        dirtyL0EvictedItemIds.removeAll(keepingCapacity: true)
        dirtyL1EvictedItemIds.removeAll(keepingCapacity: true)
        for i in 0..<mainSlotArray.count {
            mainSlotArray[i].l1 = nil
            mainSlotArray[i].l2Best = nil
            mainSlotArray[i].l2BucketPx = 0
            if includeL0 {
                mainSlotArray[i].l0 = nil
            }
        }
        lock.unlock()

        if includeL0 {
            l0Store = L0AstcAtlasStore(device: device, expectedItemCount: capturedCount)
            wireL0Callbacks()
            if !capturedPath.isEmpty {
                l0Store?.openLibraryCache(libraryPath: capturedPath, clearExisting: true)
            }
        }
    }

    /// Clears L0/L1/L2 decode failure backoffs so previously blocked items (e.g. awaiting Photos authorization) retry immediately.
    func clearDecodeFailureBackoff() {
        lock.lock()
        failureBackoffUntil.removeAll(keepingCapacity: true)
        lock.unlock()
        l0Store?.clearFailedBakeBackoff()
    }

    func invalidateItem(itemId: String) {
        lock.lock()
        if let dict = l2ByItemId.removeValue(forKey: itemId) {
            for (_, node) in dict {
                retiredL2Textures.append((node.texture, lastRenderedFrame + 3))
                removeL2NodeLocked(node)
            }
        }
        nativeMaxReachedByItemId.removeValue(forKey: itemId)
        if let idx = idxForItemId[itemId], Int(idx) < mainSlotArray.count {
            mainSlotArray[Int(idx)].l1 = nil
            mainSlotArray[Int(idx)].l2Best = nil
            mainSlotArray[Int(idx)].l2BucketPx = 0
        }
        lock.unlock()
    }

    func itemId(for itemIdx: UInt32, lib: TroveLibraryHandle) -> String? {
        let i = Int(itemIdx)
        lock.lock()
        boundLib = lib
        if i < itemIdByIdx.count {
            let v = itemIdByIdx[i]
            lock.unlock()
            return v
        }
        lock.unlock()
        return lib.itemId(itemIdx: itemIdx)
    }

    // MARK: - Main-Thread Frame Blit Upload & Slot Table Sync

    /// Uploads staged L0 ASTC tiles (baked + mmap page-ins), L1 256px Display P3 tiles, and L2 mipmapped
    /// Display P3/HDR textures in ONE pass on the frame's `MTLCommandBuffer`, then updates `mainSlotArray` lock-free.
    func encodeFrameUploadsAndSync(
        commandBuffer: MTLCommandBuffer,
        ringSlot: Int,
        currentFrame: UInt64,
        completedFrame: UInt64,
        skipHeavyUploads: Bool = false
    ) {
        if skipHeavyUploads {
            if !mainPendingL0Touches.isEmpty || !mainPendingL1Touches.isEmpty || !mainPendingL2Touches.isEmpty {
                if !mainPendingL0Touches.isEmpty {
                    l0Store?.touchGpuSlots(mainPendingL0Touches, currentFrame: currentFrame)
                    mainPendingL0Touches.removeAll(keepingCapacity: true)
                }
                if lock.try() {
                    lastRenderedFrame = currentFrame
                    for iid in mainPendingL1Touches {
                        l1Pool.touch(itemId: iid, currentFrame: currentFrame)
                    }
                    for key in mainPendingL2Touches {
                        if let node = l2Cache.get(key) {
                            node.lastUsedFrame = currentFrame
                        }
                    }
                    lock.unlock()
                }
                mainPendingL1Touches.removeAll(keepingCapacity: true)
                mainPendingL2Touches.removeAll(keepingCapacity: true)
            }
            return
        }

        if !mainPendingL0Touches.isEmpty {
            l0Store?.touchGpuSlots(mainPendingL0Touches, currentFrame: currentFrame)
            mainPendingL0Touches.removeAll(keepingCapacity: true)
        }

        let l0Committed = l0Store?.encodePendingUploads(
            commandBuffer: commandBuffer,
            ringSlot: ringSlot,
            currentFrame: currentFrame,
            completedFrame: completedFrame,
            maxTilesPerFrame: 512
        ) ?? []
        let l0Evicted = l0Store?.drainEvictedItemIds() ?? []

        let l1Result = l1Pool.encodePendingUploads(
            commandBuffer: commandBuffer,
            ringSlot: ringSlot,
            currentFrame: currentFrame,
            completedFrame: completedFrame,
            maxTilesPerFrame: 96
        )

        let l2Result = encodePendingL2Uploads(
            commandBuffer: commandBuffer,
            ringSlot: ringSlot,
            currentFrame: currentFrame,
            completedFrame: completedFrame,
            maxUploadsPerFrame: 32
        )

        let now = CACurrentMediaTime()
        lock.lock()
        lastRenderedFrame = currentFrame
        for iid in mainPendingL1Touches {
            l1Pool.touch(itemId: iid, currentFrame: currentFrame)
        }
        mainPendingL1Touches.removeAll(keepingCapacity: true)

        for key in mainPendingL2Touches {
            if let node = l2Cache.get(key) {
                node.lastUsedFrame = currentFrame
            }
        }
        mainPendingL2Touches.removeAll(keepingCapacity: true)

        // Apply any background memory-pressure evictions for L0/L1 safely on the main thread
        if !dirtyL0EvictedItemIds.isEmpty {
            for iid in dirtyL0EvictedItemIds {
                if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                    mainSlotArray[Int(idx)].l0 = nil
                }
            }
            dirtyL0EvictedItemIds.removeAll(keepingCapacity: true)
        }
        if !dirtyL1EvictedItemIds.isEmpty {
            for iid in dirtyL1EvictedItemIds {
                if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                    mainSlotArray[Int(idx)].l1 = nil
                }
            }
            dirtyL1EvictedItemIds.removeAll(keepingCapacity: true)
        }

        if !dirtyL2SlotItemIds.isEmpty {
            for iid in dirtyL2SlotItemIds {
                guard let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count else { continue }
                if let map = l2ByItemId[iid], let best = pickBestL2NodeLocked(map, desiredBucket: 2048) {
                    mainSlotArray[Int(idx)].l2Best = TextureRef(
                        kind: .l2Bindless,
                        uvRect: SIMD4<Float>(0, 0, 1, 1),
                        texOrSliceIndex: 0,
                        texture: best.texture,
                        pixelWidth: best.pixelWidth,
                        pixelHeight: best.pixelHeight,
                        isSRGBSource: best.isSRGBSource,
                        firstLoadedAt: mainSlotArray[Int(idx)].firstEverLoadedAt,
                        isHDR: best.isHDR
                    )
                    mainSlotArray[Int(idx)].l2BucketPx = best.key.bucketPx
                } else {
                    mainSlotArray[Int(idx)].l2Best = nil
                    mainSlotArray[Int(idx)].l2BucketPx = 0
                }
            }
            dirtyL2SlotItemIds.removeAll(keepingCapacity: true)
        }

        for evictedId in l0Evicted {
            if let idx = idxForItemId[evictedId], Int(idx) < mainSlotArray.count {
                mainSlotArray[Int(idx)].l0 = nil
            }
        }
        for (iid, info) in l0Committed {
            if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                mainSlotArray[Int(idx)].l0 = info
            }
        }
        for (iid, info) in l1Result.committed {
            if let idx = idxForItemId[iid], Int(idx) < mainSlotArray.count {
                let i = Int(idx)
                let wasEmpty = (mainSlotArray[i].l0 == nil && mainSlotArray[i].l1 == nil && mainSlotArray[i].l2Best == nil)
                let hadHi = mainSlotArray[i].l2Best != nil || mainSlotArray[i].l1 != nil
                if wasEmpty && mainSlotArray[i].firstEverLoadedAt == 0.0 {
                    mainSlotArray[i].firstEverLoadedAt = now
                }
                mainSlotArray[i].l1 = info
                if !hadHi {
                    mainSlotArray[i].hiLoadedAt = now
                }
            }
        }
        for evictedId in l1Result.evicted {
            if let idx = idxForItemId[evictedId], Int(idx) < mainSlotArray.count {
                mainSlotArray[Int(idx)].l1 = nil
            }
        }
        for node in l2Result {
            if let idx = idxForItemId[node.key.itemId], Int(idx) < mainSlotArray.count {
                let i = Int(idx)
                if node.key.bucketPx >= mainSlotArray[i].l2BucketPx || node.isHDR {
                    let wasEmpty = (mainSlotArray[i].l0 == nil && mainSlotArray[i].l1 == nil && mainSlotArray[i].l2Best == nil)
                    if wasEmpty && mainSlotArray[i].firstEverLoadedAt == 0.0 {
                        mainSlotArray[i].firstEverLoadedAt = now
                    }
                    let ref = TextureRef(
                        kind: .l2Bindless,
                        uvRect: SIMD4<Float>(0, 0, 1, 1),
                        texOrSliceIndex: 0,
                        texture: node.texture,
                        pixelWidth: node.pixelWidth,
                        pixelHeight: node.pixelHeight,
                        isSRGBSource: node.isSRGBSource,
                        firstLoadedAt: mainSlotArray[i].firstEverLoadedAt,
                        isHDR: node.isHDR
                    )
                    mainSlotArray[i].l2Best = ref
                    mainSlotArray[i].l2BucketPx = node.key.bucketPx
                    mainSlotArray[i].hiLoadedAt = node.uploadedAt
                }
            }
        }
        lock.unlock()
    }

    // MARK: - Lock-Free Render Lookups

    func beginFrameIndexLookup<R>(_ body: (_ lookup: (UInt32, Int) -> TextureLookupHit?) -> R) -> R {
        body { itemIdx, desiredBucket in
            self.lookupSlotFast(itemIdx: itemIdx, desiredBucket: desiredBucket)
        }
    }

    /// Lock-free O(1) main-thread slot resolver returning dual-texture `(base, hi)` binding.
    private func lookupSlotFast(itemIdx: UInt32, desiredBucket: Int) -> TextureLookupHit? {
        let i = Int(itemIdx)
        guard i >= 0 && i < mainSlotArray.count else { return nil }
        let entry = mainSlotArray[i]

        let l0Ref: TextureRef? = entry.l0.map { info in
            mainPendingL0Touches.append(entry.itemId)
            return TextureRef(
                kind: .l0Array,
                uvRect: info.uvRect,
                texOrSliceIndex: Int32(info.sliceIndex),
                texture: l0Store?.arrayTexture,
                pixelWidth: Int(info.contentW),
                pixelHeight: Int(info.contentH),
                isSRGBSource: false,
                firstLoadedAt: 0.0
            )
        }

        let l1Ref: TextureRef? = entry.l1.map { info in
            mainPendingL1Touches.append(entry.itemId)
            return TextureRef(
                kind: .l1Array,
                uvRect: info.uvRect,
                texOrSliceIndex: Int32(info.sliceIndex),
                texture: l1Pool.arrayTexture,
                pixelWidth: Int(info.contentW),
                pixelHeight: Int(info.contentH),
                isSRGBSource: !l1Pool.isDisplayP3, // Display P3 L1 => no sRGB->P3 shift on promotion!
                firstLoadedAt: entry.l0 == nil ? entry.firstEverLoadedAt : 0.0
            )
        }

        let l2Ref = entry.l2Best
        if l2Ref != nil {
            mainPendingL2Touches.append(TextureKey(itemId: entry.itemId, bucketPx: entry.l2BucketPx))
        }

        let empty = TextureRef(kind: .none, uvRect: .zero, texOrSliceIndex: -1, texture: nil, pixelWidth: 0, pixelHeight: 0, isSRGBSource: false, firstLoadedAt: 0)

        let l0Cell = l0Store?.cellPx ?? 128
        var baseRef = l0Ref ?? l1Ref ?? empty
        var hiRef = empty
        var topBucket = l0Ref != nil ? l0Cell : 0

        if desiredBucket <= l0Cell, let l0 = l0Ref {
            baseRef = l0
            topBucket = l0Cell
        } else if desiredBucket <= 256 {
            if let l2 = l2Ref {
                hiRef = l2
                if let l1 = l1Ref {
                    baseRef = l0Ref ?? l1
                } else if baseRef.kind == .none {
                    baseRef = l2
                }
                topBucket = entry.l2BucketPx
            } else if let l1 = l1Ref {
                hiRef = l1
                if baseRef.kind == .none { baseRef = l1 }
                topBucket = 256
            }
        } else {
            if let l2 = l2Ref {
                hiRef = l2
                if let l1 = l1Ref, entry.l2BucketPx > 256 {
                    baseRef = l0Ref ?? l1
                } else if baseRef.kind == .none {
                    baseRef = l2
                }
                topBucket = entry.l2BucketPx
            } else if let l1 = l1Ref {
                hiRef = l1
                if baseRef.kind == .none { baseRef = l1 }
                topBucket = 256
            }
        }

        guard baseRef.kind != .none || hiRef.kind != .none else { return nil }
        let isExact = topBucket >= desiredBucket
        return TextureLookupHit(
            binding: CardTextureBinding(
                base: baseRef,
                hi: hiRef,
                hiLoadedAt: entry.hiLoadedAt,
                desiredPhysPx: desiredBucket
            ),
            isExact: isExact
        )
    }

    // MARK: - Scheduling & Async Decode Workers

    /// Schedules visible, landing-zone, and directional prefetch requests without holding `self.lock` across FFI.
    func submitBatch(
        visible: [DecodeRequest],
        prefetch: [DecodeRequest],
        lib: TroveLibraryHandle,
        preservePendingVisibleL2: Bool = false
    ) {
        let now = CACurrentMediaTime()
        var missingL0Items: [(itemIdx: UInt32, itemId: String, priority: Float)] = []
        missingL0Items.reserveCapacity(64)
        var anyMmapPagedIn = false

        lock.lock()
        boundLib = lib
        keepPackedScratch.removeAll(keepingCapacity: true)
        let l0Cell = l0Store?.cellPx ?? 128
        let curFrame = lastRenderedFrame

        func acceptRequest(_ req: DecodeRequest) {
            guard Int(req.itemIdx) < itemIdByIdx.count else { return }
            let iid = itemIdByIdx[Int(req.itemIdx)]
            keepPackedScratch.insert(req.packedKey)

            if Int(req.itemIdx) < mainSlotArray.count, mainSlotArray[Int(req.itemIdx)].l0 == nil {
                let prio = Float(req.priority) + req.sortScore * 0.001
                if let store = l0Store, store.requestMmapPageIn(itemId: iid, priority: prio, currentFrame: curFrame) {
                    // Already exists on disk mmap — queued zero-allocation GPU Blit page-in!
                    anyMmapPagedIn = true
                } else {
                    // P0-4 fix: skip direct L0 ImageIO baking for virtual payloads and non-visual procedural cards.
                    let isVirtualOrProcedural = (req.representation == .virtual)
                        || ((req.traits.rawValue & Self.traitIsVirtual) != 0)
                        || (req.cardGrammar.map { [2, 3, 4, 6, 7].contains($0.rawValue) } ?? false)
                    if !isVirtualOrProcedural {
                        missingL0Items.append((req.itemIdx, iid, prio))
                    }
                }
            }

            if req.bucketPx <= l0Cell {
                return
            }

            if let nativeCap = nativeMaxReachedByItemId[iid], nativeCap > 0, req.bucketPx > nativeCap {
                if Int(req.itemIdx) < mainSlotArray.count,
                   mainSlotArray[Int(req.itemIdx)].l2BucketPx >= nativeCap || (nativeCap <= 256 && mainSlotArray[Int(req.itemIdx)].l1 != nil) {
                    return
                }
            }

            if Int(req.itemIdx) < mainSlotArray.count {
                let s = mainSlotArray[Int(req.itemIdx)]
                if req.bucketPx <= 256, s.l1 != nil { return }
                if s.l2BucketPx >= req.bucketPx { return }
            }
            if req.bucketPx > 256, let map = l2ByItemId[iid], map[req.bucketPx] != nil {
                return
            }

            if let until = failureBackoffUntil[req.packedKey], now < until {
                return
            }

            enqueueLocked(req, itemId: iid)
        }

        for req in visible {
            acceptRequest(req)
        }
        for req in prefetch {
            if pendingByKey.count >= 320 { break }
            acceptRequest(req)
        }

        if !pendingByKey.isEmpty {
            stalePackedScratch.removeAll(keepingCapacity: true)
            for (k, entry) in pendingByKey where !keepPackedScratch.contains(k) {
                if preservePendingVisibleL2 && entry.req.priority == 0 && entry.req.bucketPx >= 512 {
                    continue
                }
                stalePackedScratch.append(k)
            }
            for k in stalePackedScratch {
                pendingByKey.removeValue(forKey: k)
            }
        }
        if !slowPendingByKey.isEmpty {
            stalePackedScratch.removeAll(keepingCapacity: true)
            for (k, entry) in slowPendingByKey where !keepPackedScratch.contains(k) {
                if preservePendingVisibleL2 && entry.req.priority == 0 && entry.req.bucketPx >= 512 {
                    continue
                }
                stalePackedScratch.append(k)
            }
            for k in stalePackedScratch {
                slowPendingByKey.removeValue(forKey: k)
            }
        }

        pumpLocked()
        pumpSlowLocked()
        let pageInNotify = anyMmapPagedIn ? scheduleReadyNotifyLocked() : nil
        lock.unlock()

        if let cb = pageInNotify {
            dispatchReadyCallback(cb)
        }

        // Resolve L0 FFI paths/mtime OUTSIDE `self.lock` so background decode workers never stall!
        if !missingL0Items.isEmpty, let store = l0Store {
            let libIdSnap = currentBoundLibraryId()
            var l0Backfill: [L0AstcAtlasStore.BakeCandidate] = []
            l0Backfill.reserveCapacity(missingL0Items.count)
            for m in missingL0Items {
                if let info = lib.itemMediaInfo(itemIdx: m.itemIdx) {
                    let rawTp = lib.thumbPath(itemIdx: m.itemIdx)
                    let rawOp = lib.originalPath(itemIdx: m.itemIdx)
                    let tp = Self.resolveStateAttachmentPath(rawTp, libraryId: libIdSnap) ?? ""
                    let opResolved = Self.resolveStateAttachmentPath(rawOp, libraryId: libIdSnap) ?? ""
                    let op = opResolved.hasPrefix("virtual/") ? "" : opResolved
                    if tp.isEmpty && !Self.isDirectL0ImageIOPath(op) {
                        continue
                    }
                    l0Backfill.append(
                        L0AstcAtlasStore.BakeCandidate(
                            itemId: m.itemId,
                            thumbPath: tp,
                            origPath: op,
                            mtimeNs: info.mtimeNs,
                            priority: m.priority
                        )
                    )
                }
            }
            if !l0Backfill.isEmpty {
                store.scheduleStreamingBake(candidates: l0Backfill)
            }
        }
    }

    /// Three-tier linked memory pressure reclamation:
    /// 1) L2 LRU eviction + staging & unused secondary MTLHeap segment release;
    /// 2) Idle L1 slice trim & texture shrink;
    /// 3) Non-viewport L0 GPU slice trim (disk mmap catalog preserved for instant page-in).
    func trimMemory(targetFraction: Double) {
        let clampedFrac = max(0.10, min(1.0, targetFraction))

        lock.lock()
        let curFrame = lastRenderedFrame
        let targetBytes = max(16 * 1024 * 1024, Int(Double(maxL2Bytes) * clampedFrac))
        let expireFrame = curFrame + 3
        l2Cache.evict(toMaxCount: .max, toMaxBytes: targetBytes, onEvict: { _, victim, _ in
            self.retiredL2Textures.append((victim.texture, expireFrame))
            self.detachL2SecondaryIndexLocked(victim)
        })
        // Defer staging buffer retirement to the render thread so we never race `encodePendingL2Uploads`
        // or purge a buffer mid-memcpy / in-flight on GPU.
        pendingStagingTrim = true
        // Defer retirement of completely empty secondary L2 heap segments until in-flight frames complete.
        if l2Heaps.count > 1 {
            var kept: [MTLHeap] = [l2Heaps[0]]
            for idx in 1..<l2Heaps.count {
                let h = l2Heaps[idx]
                if h.usedSize == 0 {
                    retiredL2Heaps.append((h, expireFrame))
                } else {
                    kept.append(h)
                }
            }
            l2Heaps = kept
        }
        lock.unlock()

        // Tier 2: Trim idle L1 slices
        let l1Evicted = l1Pool.trimMemory(targetFraction: clampedFrac, currentFrame: curFrame)

        // Tier 3: Trim non-viewport L0 GPU slices (disk mmap stays intact)
        let l0Evicted = l0Store?.trimGpuMemory(targetFraction: clampedFrac, currentFrame: curFrame) ?? []

        if !l1Evicted.isEmpty || !l0Evicted.isEmpty {
            lock.lock()
            for iid in l1Evicted { dirtyL1EvictedItemIds.insert(iid) }
            for iid in l0Evicted { dirtyL0EvictedItemIds.insert(iid) }
            lock.unlock()
        }
    }

    private func enqueueLocked(_ req: DecodeRequest, itemId: String) {
        let pKey = req.packedKey
        if inFlightKeys.contains(pKey) { return }
        if let existing = pendingByKey[pKey] {
            if req.priority < existing.req.priority || (req.priority == existing.req.priority && req.sortScore < existing.req.sortScore) {
                pendingByKey[pKey] = QueueEntry(req: req, itemId: itemId)
            }
            return
        }
        pendingByKey[pKey] = QueueEntry(req: req, itemId: itemId)
    }

    private func popNextPendingLocked() -> QueueEntry? {
        guard !pendingByKey.isEmpty else { return nil }
        var bestKey: UInt64 = 0
        var bestEntry: QueueEntry? = nil
        for (k, v) in pendingByKey {
            if let cur = bestEntry {
                if v.req.priority < cur.req.priority ||
                    (v.req.priority == cur.req.priority && v.req.sortScore < cur.req.sortScore)
                {
                    bestKey = k
                    bestEntry = v
                }
            } else {
                bestKey = k
                bestEntry = v
            }
        }
        if let bestEntry {
            pendingByKey.removeValue(forKey: bestKey)
            return bestEntry
        }
        return nil
    }

    func pumpLocked() {
        guard let lib = boundLib, !pausedForTransition else { return }
        while activeWorkers < maxConcurrent, let entry = popNextPendingLocked() {
            let pKey = entry.req.packedKey
            inFlightKeys.insert(pKey)
            activeWorkers += 1
            let gen = generation
            decodeQueue.async { [weak self] in
                self?.executeDecode(req: entry.req, itemId: entry.itemId, gen: gen, lib: lib)
            }
        }
    }

    func pumpSlowLocked() {
        guard !pausedForTransition else { return }
        while activeSlowWorkers < maxConcurrentSlow, !slowPendingByKey.isEmpty {
            var bestKey: UInt64 = 0
            var bestTask: (req: DecodeRequest, itemId: String, thumbPath: String?, origPath: String?)?
            for (k, v) in slowPendingByKey {
                if bestTask == nil || v.req.priority < bestTask!.req.priority ||
                    (v.req.priority == bestTask!.req.priority && v.req.sortScore < bestTask!.req.sortScore)
                {
                    bestKey = k
                    bestTask = v
                }
            }
            guard let t = bestTask else { break }
            slowPendingByKey.removeValue(forKey: bestKey)
            activeSlowWorkers += 1
            let gen = generation
            decodeQueue.async { [weak self] in
                self?.executeSlowDecode(req: t.req, itemId: t.itemId, thumbPath: t.thumbPath, originalPath: t.origPath, gen: gen)
            }
        }
    }

    func scheduleReadyNotifyLocked() -> (() -> Void)? {
        guard !readyScheduled, let handler = readyHandler else { return nil }
        readyScheduled = true
        return handler
    }

    func dispatchReadyCallback(_ handler: (() -> Void)?) {
        guard let handler else { return }
        DispatchQueue.main.async { [weak self] in
            if let self {
                self.lock.lock()
                self.readyScheduled = false
                self.lock.unlock()
            }
            handler()
        }
    }

    func chooseImageSourcePath(
        thumbPath: String?,
        originalPath: String?,
        bucketPx: Int,
        thumbMaxDimHint: UInt16,
        mediaKind: UInt8
    ) -> (chosenPath: String?, penetratedOriginal: Bool) {
        // Download-storm Gate 2 & 3: NEVER penetrate to an SF_DATALESS / .icloud original or read a dataless thumb!
        let resolvedThumb = resolveStateAttachmentPathIfNeeded(thumbPath)
        let resolvedOrigRaw = resolveStateAttachmentPathIfNeeded(originalPath)
        let resolvedOrig = (resolvedOrigRaw?.hasPrefix("virtual/") == true) ? nil : resolvedOrigRaw

        let safeThumb: String? = {
            guard let tp = resolvedThumb, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) else { return nil }
            return tp
        }()
        let safeOrig: String? = {
            guard let op = resolvedOrig, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) else { return nil }
            return op
        }()

        if bucketPx > 128, let op = safeOrig, FileManager.default.fileExists(atPath: op) {
            if safeThumb == nil || safeThumb == op {
                return (op, true)
            }
            if mediaKind == MediaKind.image.rawValue {
                if thumbMaxDimHint > 0 && bucketPx > (Int(thumbMaxDimHint) * 115) / 100 {
                    return (op, true)
                }
                if thumbMaxDimHint == 0, let tp = safeThumb, let tDim = MediaImageDecoder.probeMaxDim(atPath: tp),
                   bucketPx > (tDim * 115) / 100
                {
                    return (op, true)
                }
            }
        }
        return (safeThumb ?? safeOrig, false)
    }

    private func executeDecode(req: DecodeRequest, itemId: String, gen: UInt64, lib: TroveLibraryHandle) {
        let pKey = req.packedKey
        let libIdSnap = currentBoundLibraryId()
        let thumbPath = Self.resolveStateAttachmentPath(lib.thumbPath(itemIdx: req.itemIdx), libraryId: libIdSnap)
        let rawOrigPath = Self.resolveStateAttachmentPath(lib.originalPath(itemIdx: req.itemIdx), libraryId: libIdSnap)
        let origPath = (rawOrigPath?.hasPrefix("virtual/") == true) ? nil : rawOrigPath

        lock.lock()
        if gen != generation {
            activeWorkers = max(0, activeWorkers - 1)
            inFlightKeys.remove(pKey)
            pumpLocked()
            lock.unlock()
            return
        }
        let libPathSnap = boundLibPath
        let shouldWriteLightweightPreview = _syncLightweightPreviews
            && !libPathSnap.isEmpty
            && libPathSnap.lowercased().hasSuffix(".trovelib")
        lock.unlock()

        let origIsDataless = ICloudPlatformService.isDataless(path: origPath)
        let thumbIsDataless = ICloudPlatformService.isDataless(path: thumbPath)
        let safeOrigPath: String? = origIsDataless ? nil : origPath
        let safeThumbPath: String? = thumbIsDataless ? nil : thumbPath

        // Zero-download Apple Photos fast path (L1 256px & L2 512/1024/2048px):
        // strictly `allowNetwork: false` so wall browsing NEVER triggers iCloud downloads.
        if let apLocalId = ApplePhotosURI.localIdentifier(from: origPath) {
            let maxPx = req.bucketPx == 256 ? 384 : req.bucketPx
            let decoded = ApplePhotosBridge.shared.requestCGImageSync(
                localIdentifier: apLocalId,
                maxPixelSize: maxPx,
                version: .edited,
                allowNetwork: false
            )
            if let cg = decoded.image {
                if req.bucketPx == 256 {
                    if let tile = l1Pool.preparePendingTile(cgImage: cg, itemId: itemId) {
                        lock.lock()
                        let stillValid = (gen == generation)
                        activeWorkers = max(0, activeWorkers - 1)
                        inFlightKeys.remove(pKey)
                        var cb: (() -> Void)?
                        if stillValid {
                            l1Pool.enqueue(tile)
                            cb = scheduleReadyNotifyLocked()
                        }
                        pumpLocked()
                        lock.unlock()
                        dispatchReadyCallback(cb)
                        return
                    }
                } else {
                    let isHDR = self.enableHDRDecode && Self.isHDRCGImage(cg)
                    let maxSrcSide = max(cg.width, cg.height)
                    if maxSrcSide < (req.bucketPx * 85) / 100 && !decoded.isDegraded {
                        lock.lock()
                        nativeMaxReachedByItemId[itemId] = maxSrcSide
                        lock.unlock()
                    }
                    stageL2Upload(req: req, pKey: pKey, itemId: itemId, image: cg, isHDR: isHDR, gen: gen, isSlowWorker: false)
                    return
                }
            }
            finishDecodeFailure(pKey: pKey, gen: gen, isSlowWorker: false)
            return
        }

        // Phase 2/3/4 specialized cover fast routing (O(1) compound/trait bit check; zero overhead on normal raster cards):
        let isLivePhoto = (req.compoundKind == .livePhoto) || ((req.traits.rawValue & Self.traitLivePhoto) != 0)
        let isImageSeq = (req.compoundKind == .imageSequence) || ((req.traits.rawValue & Self.traitImageSequence) != 0)
        let isPbrMaterial = (req.compoundKind == .pbrMaterialSet) || ((req.traits.rawValue & Self.traitPbrMaterial) != 0)
        let isHdri360 = (req.traits.rawValue & Self.traitHdri360) != 0
        if isLivePhoto, let op = safeOrigPath, TroveFormat.isVideoExt(URL(fileURLWithPath: op).pathExtension.lowercased()) {
            enqueueSlowFallback(req: req, pKey: pKey, itemId: itemId, thumbPath: safeThumbPath, origPath: safeOrigPath, gen: gen)
            return
        }
        if (isImageSeq || isPbrMaterial || isHdri360) {
            let hdrWanted = self.enableHDRDecode && (isImageSeq || isHdri360)
            let hasCached = (hdrWanted && validSlowCachedThumbURL(itemId: itemId, maxPixel: req.bucketPx, sourcePath: safeOrigPath ?? safeThumbPath, isHDR: true) != nil)
                || (!hdrWanted && validSlowCachedThumbURL(itemId: itemId, maxPixel: req.bucketPx, sourcePath: safeOrigPath ?? safeThumbPath, isHDR: false) != nil)
            if !hasCached {
                enqueueSlowFallback(req: req, pKey: pKey, itemId: itemId, thumbPath: safeThumbPath, origPath: safeOrigPath, gen: gen)
                return
            }
        }

        let pick = chooseImageSourcePath(
            thumbPath: safeThumbPath,
            originalPath: safeOrigPath,
            bucketPx: req.bucketPx,
            thumbMaxDimHint: req.thumbMaxDim,
            mediaKind: req.mediaKind
        )
        let lightweightPreviewPath: String? = {
            guard pick.chosenPath == nil, !libPathSnap.isEmpty else { return nil }
            return ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: itemId)
        }()

        // P1-1: Fast-path resolution for RAW+JPEG / Project+Preview companion files & PSD/PSB embedded 8BIM previews.
        let companionPreviewURL: URL? = {
            guard req.compoundKind == .rawJpgPair || req.compoundKind == .projectPreviewPair else { return nil }
            return resolveCompanionPreviewURL(itemIdx: req.itemIdx, itemId: itemId, primaryPath: safeOrigPath)
        }()
        let embeddedPreviewLoc: EmbeddedPreviewLoc? = {
            guard safeThumbPath == nil,
                  let op = safeOrigPath,
                  !op.isEmpty
            else { return nil }
            let ext = URL(fileURLWithPath: op).pathExtension.lowercased()
            guard ext == "psd" || ext == "psb" else { return nil }
            return resolveEmbeddedPreviewLoc(itemIdx: req.itemIdx)
        }()

        // L1 Tier (256px) goes straight to L1PageArrayPool (Display P3 extruded Lanczos3 + mips)
        if req.bucketPx == 256 {
            var prepared: L1PageArrayPool.PendingL1Tile?
            if let compURL = companionPreviewURL {
                prepared = l1Pool.preparePendingTile(url: compURL, itemId: itemId)
            }
            if prepared == nil, let loc = embeddedPreviewLoc, let op = safeOrigPath,
               let embCG = MediaImageDecoder.loadEmbeddedPreviewCGImage(at: URL(fileURLWithPath: op), loc: loc, maxPixelSize: 512)
            {
                prepared = l1Pool.preparePendingTile(cgImage: embCG, itemId: itemId)
            }
            if prepared == nil, let p = pick.chosenPath, FileManager.default.fileExists(atPath: p) {
                prepared = l1Pool.preparePendingTile(url: URL(fileURLWithPath: p), itemId: itemId)
            }
            if prepared == nil, let op = safeOrigPath, op != pick.chosenPath, FileManager.default.fileExists(atPath: op) {
                prepared = l1Pool.preparePendingTile(url: URL(fileURLWithPath: op), itemId: itemId)
            }
            if prepared == nil, let lp = lightweightPreviewPath {
                prepared = l1Pool.preparePendingTile(url: URL(fileURLWithPath: lp), itemId: itemId)
            }
            if prepared == nil, let cachedURL = validSlowCachedThumbURL(itemId: itemId, maxPixel: 256, sourcePath: safeOrigPath ?? safeThumbPath) {
                prepared = l1Pool.preparePendingTile(url: cachedURL, itemId: itemId)
            }
            if let tile = prepared {
                lock.lock()
                let stillValid = (gen == generation)
                activeWorkers = max(0, activeWorkers - 1)
                inFlightKeys.remove(pKey)
                var cb: (() -> Void)?
                if stillValid {
                    l1Pool.enqueue(tile)
                    cb = scheduleReadyNotifyLocked()
                }
                pumpLocked()
                lock.unlock()
                dispatchReadyCallback(cb)
                return
            }
            if canUseSlowFallback(
                thumbPath: safeThumbPath,
                originalPath: safeOrigPath,
                mediaKind: req.mediaKind,
                assetDomain: req.assetDomain,
                representation: req.representation,
                cardGrammar: req.cardGrammar,
                compoundKind: req.compoundKind,
                traits: req.traits
            ) {
                enqueueSlowFallback(req: req, pKey: pKey, itemId: itemId, thumbPath: safeThumbPath, origPath: safeOrigPath, gen: gen)
                return
            }
            finishDecodeFailure(pKey: pKey, gen: gen, isSlowWorker: false)
            return
        }

        // L2 Tier (512 / 1024 / 2048): check HDR Gain Map decode when enabled (NEVER probe HDR on dataless files!)
        // Include MediaKind.raw so Apple ProRAW (.dng) files penetrate EDR HDR cleanly.
        let hdrEnabled = self.enableHDRDecode
        var decodePath = companionPreviewURL?.path ?? pick.chosenPath ?? lightweightPreviewPath
        if hdrEnabled,
           (req.mediaKind == MediaKind.image.rawValue || req.mediaKind == MediaKind.raw.rawValue),
           let op = safeOrigPath,
           op != decodePath,
           Self.isCandidateHDRPath(op),
           FileManager.default.fileExists(atPath: op),
           MediaImageDecoder.isHDRImage(atPath: op)
        {
            decodePath = op
        }

        var cgImg: CGImage?
        var decodedHDR = false
        if let loc = embeddedPreviewLoc, let op = safeOrigPath {
            cgImg = MediaImageDecoder.loadEmbeddedPreviewCGImage(
                at: URL(fileURLWithPath: op),
                loc: loc,
                maxPixelSize: req.bucketPx
            )
        }
        if cgImg == nil, let p = decodePath {
            if hdrEnabled && MediaImageDecoder.isHDRImage(atPath: p),
               let hdrCG = MediaImageDecoder.loadHDRCGImage(atPath: p, maxPixelSize: req.bucketPx)
            {
                cgImg = hdrCG
                decodedHDR = Self.isHDRCGImage(hdrCG)
            } else {
                cgImg = MediaImageDecoder.loadCGImage(atPath: p, maxPixelSize: req.bucketPx)
                if hdrEnabled, let img = cgImg {
                    decodedHDR = Self.isHDRCGImage(img)
                }
            }
        }
        if cgImg == nil, let op = safeOrigPath, op != decodePath {
            if hdrEnabled && MediaImageDecoder.isHDRImage(atPath: op),
               let hdrCG = MediaImageDecoder.loadHDRCGImage(atPath: op, maxPixelSize: req.bucketPx)
            {
                cgImg = hdrCG
                decodedHDR = Self.isHDRCGImage(hdrCG)
            } else {
                cgImg = MediaImageDecoder.loadCGImage(atPath: op, maxPixelSize: req.bucketPx)
                if hdrEnabled, let img = cgImg {
                    decodedHDR = Self.isHDRCGImage(img)
                }
            }
        }
        if cgImg == nil && hdrEnabled,
           let cachedHDR = validSlowCachedThumbURL(itemId: itemId, maxPixel: req.bucketPx, sourcePath: safeOrigPath ?? safeThumbPath, isHDR: true),
           let hdrImg = MediaImageDecoder.loadHDRCGImage(atPath: cachedHDR.path, maxPixelSize: req.bucketPx)
        {
            cgImg = hdrImg
            decodedHDR = Self.isHDRCGImage(hdrImg)
        }
        if cgImg == nil, let cachedURL = validSlowCachedThumbURL(itemId: itemId, maxPixel: req.bucketPx, sourcePath: safeOrigPath ?? safeThumbPath, isHDR: false) {
            cgImg = MediaImageDecoder.loadCGImage(atPath: cachedURL.path, maxPixelSize: req.bucketPx)
        }
        if cgImg == nil, (origIsDataless || thumbIsDataless), let cloudPath = origPath ?? thumbPath {
            // Non-materializing QuickLook cloud thumbnail fallback for evicted iCloud items.
            cgImg = ICloudPlatformService.nonMaterializingQuickLookThumbnail(atPath: cloudPath, maxPixelSize: min(512, req.bucketPx))
        }

        if let image = cgImg {
            if shouldWriteLightweightPreview && !origIsDataless && lightweightPreviewPath == nil,
               ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: itemId) == nil
            {
                _ = ICloudPlatformService.writeLightweightPreview(cgImage: image, libraryPath: libPathSnap, itemId: itemId)
            }
            let maxSrcSide = max(image.width, image.height)
            if maxSrcSide < (req.bucketPx * 85) / 100 {
                lock.lock()
                nativeMaxReachedByItemId[itemId] = maxSrcSide
                lock.unlock()
            }
            stageL2Upload(req: req, pKey: pKey, itemId: itemId, image: image, isHDR: decodedHDR, gen: gen, isSlowWorker: false)
            return
        }

        if canUseSlowFallback(
            thumbPath: safeThumbPath,
            originalPath: safeOrigPath,
            mediaKind: req.mediaKind,
            assetDomain: req.assetDomain,
            representation: req.representation,
            cardGrammar: req.cardGrammar,
            compoundKind: req.compoundKind,
            traits: req.traits
        ) {
            enqueueSlowFallback(req: req, pKey: pKey, itemId: itemId, thumbPath: safeThumbPath, origPath: safeOrigPath, gen: gen)
            return
        }

        finishDecodeFailure(pKey: pKey, gen: gen, isSlowWorker: false)
    }

    private func enqueueSlowFallback(
        req: DecodeRequest,
        pKey: UInt64,
        itemId: String,
        thumbPath: String?,
        origPath: String?,
        gen: UInt64
    ) {
        lock.lock()
        activeWorkers = max(0, activeWorkers - 1)
        if gen == generation, slowPendingByKey.count < 160 {
            slowPendingByKey[pKey] = (req, itemId, thumbPath, origPath)
            pumpSlowLocked()
        } else {
            inFlightKeys.remove(pKey)
        }
        pumpLocked()
        lock.unlock()
    }

    private func executeSlowDecode(
        req: DecodeRequest,
        itemId: String,
        thumbPath: String?,
        originalPath: String?,
        gen: UInt64
    ) {
        let pKey = req.packedKey
        if let img = decodeSlowFallback(
            itemId: itemId,
            thumbPath: thumbPath,
            originalPath: originalPath,
            mediaKind: req.mediaKind,
            maxPixel: req.bucketPx,
            assetDomain: req.assetDomain,
            representation: req.representation,
            cardGrammar: req.cardGrammar,
            compoundKind: req.compoundKind,
            traits: req.traits,
            itemIdx: req.itemIdx
        ) {
            // Also feed slow-channel thumbnails (video poster, PDF, SVG, 3D, font specimen) directly into L0 ASTC!
            if let store = l0Store, store.lookup(itemId: itemId) == nil {
                let mtime = Self.fileMtimeNs(atPath: originalPath ?? thumbPath)
                store.ingestExternalCGImage(itemId: itemId, cgImage: img, mtimeNs: mtime)
            }
            if req.bucketPx == 256, let tile = l1Pool.preparePendingTile(cgImage: img, itemId: itemId) {
                lock.lock()
                let stillValid = (gen == generation)
                activeSlowWorkers = max(0, activeSlowWorkers - 1)
                inFlightKeys.remove(pKey)
                var cb: (() -> Void)?
                if stillValid {
                    l1Pool.enqueue(tile)
                    cb = scheduleReadyNotifyLocked()
                }
                pumpSlowLocked()
                lock.unlock()
                dispatchReadyCallback(cb)
                return
            }
            let isHDR = self.enableHDRDecode && Self.isHDRCGImage(img)
            stageL2Upload(req: req, pKey: pKey, itemId: itemId, image: img, isHDR: isHDR, gen: gen, isSlowWorker: true)
            return
        }
        finishDecodeFailure(pKey: pKey, gen: gen, isSlowWorker: true)
    }

    func finishDecodeFailure(pKey: UInt64, gen: UInt64, isSlowWorker: Bool) {
        let retryAt = CACurrentMediaTime() + 3.0
        lock.lock()
        if isSlowWorker {
            activeSlowWorkers = max(0, activeSlowWorkers - 1)
            pumpSlowLocked()
        } else {
            activeWorkers = max(0, activeWorkers - 1)
            pumpLocked()
        }
        inFlightKeys.remove(pKey)
        failureBackoffUntil[pKey] = retryAt
        lock.unlock()
    }

    private func stageL2Upload(
        req: DecodeRequest,
        pKey: UInt64,
        itemId: String,
        image: CGImage,
        isHDR: Bool,
        gen: UInt64,
        isSlowWorker: Bool
    ) {
        let upload: PendingL2Upload
        let key = TextureKey(itemId: itemId, bucketPx: req.bucketPx)
        if isHDR, let hdrPixels = extractHDRUploadBytes(from: image, maxSide: req.bucketPx) {
            upload = PendingL2Upload(
                key: key,
                itemId: itemId,
                width: hdrPixels.width,
                height: hdrPixels.height,
                bpr: hdrPixels.bytesPerRow,
                bytes: hdrPixels.data,
                pixelFormat: .rgba16Float,
                isSRGBSource: false,
                isHDR: true,
                gen: gen
            )
        } else if let pixels = extractUploadBytes(from: image, maxSide: req.bucketPx) {
            upload = PendingL2Upload(
                key: key,
                itemId: itemId,
                width: pixels.width,
                height: pixels.height,
                bpr: pixels.bytesPerRow,
                bytes: pixels.data,
                pixelFormat: .bgra8Unorm_srgb,
                isSRGBSource: pixels.isSRGBSource,
                isHDR: false,
                gen: gen
            )
        } else {
            finishDecodeFailure(pKey: pKey, gen: gen, isSlowWorker: isSlowWorker)
            return
        }

        lock.lock()
        if gen == generation {
            if let idx = pendingL2IndexByKey[key], idx < pendingL2Uploads.count {
                pendingL2Uploads[idx] = upload
            } else {
                pendingL2IndexByKey[key] = pendingL2Uploads.count
                pendingL2Uploads.append(upload)
            }
        }
        if isSlowWorker {
            activeSlowWorkers = max(0, activeSlowWorkers - 1)
            pumpSlowLocked()
        } else {
            activeWorkers = max(0, activeWorkers - 1)
            pumpLocked()
        }
        inFlightKeys.remove(pKey)
        let cb = scheduleReadyNotifyLocked()
        lock.unlock()
        dispatchReadyCallback(cb)
    }

    // MARK: - Per-Library 256-Sharded Slow Fallback Disk Cache (`STATE_DIR/thumbcache/slow/<libraryId>/<shard2>/`, 512 MiB LRU + mtime check)

    private static func shardHex(for itemId: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in itemId.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return String(format: "%02x", UInt8(h & 0xFF))
    }

    private func resolvedSlowCacheLibraryFolder() -> String {
        let (libId, libPath): (String, String) = lock.withLock { (boundLibraryId, boundLibPath) }
        let trimmed = libId.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isSafeLibraryId(trimmed) {
            return trimmed
        }
        if !libPath.isEmpty {
            let fallback = TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))
            if Self.isSafeLibraryId(fallback) {
                return fallback
            }
        }
        return "default"
    }

    private static func fileMtimeNs(atPath path: String?) -> Int64 {
        guard let path, !path.isEmpty else { return 1 }
        var st = stat()
        guard stat(path, &st) == 0 else { return 1 }
        return Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    func diskCachedThumbURL(itemId: String, maxPixel: Int, isHDR: Bool = false) -> URL? {
        guard let root = slowCacheRootDir ?? diskCacheDir else { return nil }
        let libFolder = resolvedSlowCacheLibraryFolder()
        let shard = Self.shardHex(for: itemId)
        let fileName = isHDR ? "\(itemId)_\(maxPixel)_hdr.tiff" : "\(itemId)_\(maxPixel).png"
        return root
            .appendingPathComponent(libFolder, isDirectory: true)
            .appendingPathComponent(shard, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private func validSlowCachedThumbURL(
        itemId: String,
        maxPixel: Int,
        sourcePath: String?,
        isHDR: Bool = false
    ) -> URL? {
        guard let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel, isHDR: isHDR),
              FileManager.default.fileExists(atPath: cachedURL.path)
        else { return nil }

        // Validate cached thumbnail is not older than source file's mtime
        if let src = sourcePath, !src.isEmpty {
            var srcSt = stat()
            var cacheSt = stat()
            if stat(src, &srcSt) == 0 && stat(cachedURL.path, &cacheSt) == 0 {
                if srcSt.st_mtimespec.tv_sec > cacheSt.st_mtimespec.tv_sec {
                    try? FileManager.default.removeItem(at: cachedURL)
                    return nil
                }
            }
        }
        // Touch access time lazily for LRU accounting
        utime(cachedURL.path, nil)
        return cachedURL
    }

    private func cacheSlowThumb(image: CGImage, itemId: String?, maxPixel: Int) {
        guard let itemId else { return }
        let hdr = Self.isHDRCGImage(image)
        if let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel, isHDR: hdr) {
            writeDiskThumb(image: image, to: cachedURL)
        }
    }

    private func writeDiskThumb(image: CGImage, to url: URL) {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let uti: CFString = url.pathExtension.lowercased() == "tiff"
            ? ("public.tiff" as CFString)
            : ("public.png" as CFString)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)

        let shouldPrune: Bool = lock.withLock {
            slowCacheWriteCounter += 1
            return (slowCacheWriteCounter % 64) == 0
        }
        if shouldPrune, let root = slowCacheRootDir {
            let cap = maxSlowDiskCacheBytes
            slowCacheMaintenanceQueue.async {
                Self.enforceSlowCacheLRUCap(root: root, maxBytes: cap)
            }
        }
    }

    private static func enforceSlowCacheLRUCap(root: URL, maxBytes: Int64) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .contentAccessDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .contentAccessDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true
            else { continue }
            let sz = Int64(vals.fileSize ?? 0)
            let dt = vals.contentAccessDate ?? vals.contentModificationDate ?? .distantPast
            totalBytes += sz
            entries.append((fileURL, sz, dt))
        }
        guard totalBytes > maxBytes else { return }
        let targetBytes = (maxBytes * 80) / 100
        entries.sort { $0.date < $1.date }
        for e in entries {
            if totalBytes <= targetBytes { break }
            try? fm.removeItem(at: e.url)
            totalBytes -= e.size
        }
    }

    // MARK: - Out-of-Library In-Place `state_attachments/` Prefix Resolution (Zero In-Place Pollution)

    private func currentBoundLibraryId() -> String {
        lock.withLock { boundLibraryId }
    }

    private static func isSafeLibraryId(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0")
        else { return false }
        return true
    }

    private static func resolveLibraryId(lib: TroveLibraryHandle, libPath: String) -> String {
        if let summary = lib.summaryDict() {
            for key in ["library_id", "libraryId", "library_key"] {
                if let val = summary[key] as? String, isSafeLibraryId(val) {
                    return val.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        if !libPath.isEmpty {
            if let regId = lookupInPlaceRegistryLibraryId(forPath: libPath) {
                return regId
            }
            let fallbackKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))
            if isSafeLibraryId(fallbackKey) {
                return fallbackKey
            }
        }
        return ""
    }

    private static func lookupInPlaceRegistryLibraryId(forPath libPath: String) -> String? {
        let regFile = TrovePaths.inPlaceRegistryFile()
        guard let data = try? Data(contentsOf: regFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let roots = obj["roots"] as? [[String: Any]]
        else { return nil }

        let targetURL = URL(fileURLWithPath: libPath).standardizedFileURL
        let stdPath = targetURL.path
        let resolvedPath = targetURL.resolvingSymlinksInPath().path
        let targets = Set([stdPath, resolvedPath].map {
            $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0
        })

        for entry in roots {
            let absP = (entry["abs_path"] as? String) ?? ""
            let normP = (entry["norm_path"] as? String) ?? ""
            let cleanAbs = absP.hasSuffix("/") && absP.count > 1 ? String(absP.dropLast()) : absP
            let cleanNorm = normP.hasSuffix("/") && normP.count > 1 ? String(normP.dropLast()) : normP
            if targets.contains(cleanAbs) || targets.contains(cleanNorm),
               let lid = entry["library_id"] as? String,
               isSafeLibraryId(lid)
            {
                return lid.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// Resolves `"state_attachments/<rel>"` sentinels strictly into `<STATE_DIR>/inplace/<libraryId>/attachments/<rel>`
    /// with fail-closed path-traversal & symlink containment checks. Non-prefixed paths pass through unchanged.
    static func resolveStateAttachmentPath(
        _ rawPath: String?,
        libraryId: String?,
        stateRoot: URL = TrovePaths.stateRoot()
    ) -> String? {
        guard let rawPath, !rawPath.isEmpty else { return rawPath }
        guard rawPath.hasPrefix(stateAttachmentPrefix) else { return rawPath }

        guard let rawLibId = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines),
              isSafeLibraryId(rawLibId)
        else { return nil }

        let rel = String(rawPath.dropFirst(stateAttachmentPrefix.count))
        guard !rel.isEmpty,
              !rel.contains("\0"),
              !rel.contains("\\"),
              !rel.hasPrefix("/")
        else { return nil }

        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
        }

        let attachmentsRoot = stateRoot
            .appendingPathComponent("inplace", isDirectory: true)
            .appendingPathComponent(rawLibId, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
            .standardizedFileURL
        let rootPath = attachmentsRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")

        let candidate = attachmentsRoot.appendingPathComponent(rel).standardizedFileURL
        guard candidate.path.hasPrefix(rootPrefix) else {
            return nil
        }

        // Fail-closed symlink escape check when the attachment already exists on disk.
        if FileManager.default.fileExists(atPath: candidate.path) {
            let realRoot = attachmentsRoot.resolvingSymlinksInPath().standardizedFileURL.path
            let realRootPrefix = realRoot.hasSuffix("/") ? realRoot : (realRoot + "/")
            let realCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard realCandidate.hasPrefix(realRootPrefix) else {
                return nil
            }
        }

        return candidate.path
    }

    func resolveStateAttachmentPathIfNeeded(_ rawPath: String?) -> String? {
        Self.resolveStateAttachmentPath(rawPath, libraryId: currentBoundLibraryId())
    }

    // MARK: - Domain / Traits / Grammar Slow Fallback Dispatch

    private func resolveCompoundMembers(itemIdx: UInt32?, itemId: String?) -> [AssetMemberRecord] {
        let (libSnap, resolvedIdx): (TroveLibraryHandle?, UInt32?) = lock.withLock {
            let idx = itemIdx ?? itemId.flatMap { idxForItemId[$0] }
            return (boundLib, idx)
        }
        guard let lib = libSnap, let idx = resolvedIdx else { return [] }
        let detail = lib.itemDetailDict(itemIdx: idx)
        return TroveLibraryHandle.parseMembers(from: detail)
    }

    /// Resolves `embeddedPreviewJson` (e.g. PSD `8BIM` JPEG slice or ZIP preview entry) exported by Rust FFI.
    private func resolveEmbeddedPreviewLoc(itemIdx: UInt32?) -> EmbeddedPreviewLoc? {
        guard let idx = itemIdx else { return nil }
        let libSnap: TroveLibraryHandle? = lock.withLock { boundLib }
        guard let lib = libSnap,
              let detail = lib.itemDetailDict(itemIdx: idx)
        else { return nil }
        if let jsonStr = detail["embeddedPreviewJson"] as? String, !jsonStr.isEmpty {
            return EmbeddedPreviewLoc(jsonString: jsonStr)
        }
        if let jsonDict = detail["embeddedPreviewJson"] as? [String: Any] {
            return EmbeddedPreviewLoc(jsonDict: jsonDict)
        }
        if let jsonStr = detail["embedded_preview_json"] as? String, !jsonStr.isEmpty {
            return EmbeddedPreviewLoc(jsonString: jsonStr)
        }
        return nil
    }

    /// Resolves a lightweight JPEG/HEIC/PNG companion preview file for `.rawJpgPair` / `.projectPreviewPair` compounds.
    private func resolveCompanionPreviewURL(itemIdx: UInt32?, itemId: String?, primaryPath: String?) -> URL? {
        let members = resolveCompoundMembers(itemIdx: itemIdx, itemId: itemId)
        guard !members.isEmpty else { return nil }
        let primaryCanonical = primaryPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? ""
        for m in members where !m.isMissing {
            guard let p = resolveStateAttachmentPathIfNeeded(m.resolvedPath),
                  !p.isEmpty,
                  !ICloudPlatformService.isDataless(path: p)
            else { continue }
            let url = URL(fileURLWithPath: p)
            if url.standardizedFileURL.path == primaryCanonical { continue }
            let ext = url.pathExtension.lowercased()
            if Self.imageIOOnlyRasterExts.contains(ext),
               FileManager.default.fileExists(atPath: p)
            {
                return url
            }
        }
        return nil
    }

    /// Fetches Rust SQLite `audio_waveforms.peaks` via single-item slab query when baking audio covers.
    private func resolveSlabAudioPeaks(itemIdx: UInt32?) -> [UInt8]? {
        guard let idx = itemIdx else { return nil }
        let libSnap: TroveLibraryHandle? = lock.withLock { boundLib }
        guard let lib = libSnap,
              let meta = lib.itemsCardMetaSlab(itemIndices: [idx], fieldsMask: CardMetaSlabMask.audioSummary).first ?? nil,
              !meta.audioPeaks.isEmpty
        else { return nil }
        return meta.audioPeaks
    }

    func canUseSlowFallback(
        thumbPath: String?,
        originalPath: String?,
        mediaKind: UInt8,
        assetDomain: AssetDomain = .unknown,
        representation: AssetRepresentation = .atomic,
        cardGrammar: CardGrammar? = nil,
        compoundKind: CompoundKind = .none,
        traits: AssetTraits = []
    ) -> Bool {
        let resolvedThumb = resolveStateAttachmentPathIfNeeded(thumbPath)
        let resolvedOrigRaw = resolveStateAttachmentPathIfNeeded(originalPath)
        let resolvedOrig = (resolvedOrigRaw?.hasPrefix("virtual/") == true) ? nil : resolvedOrigRaw

        let thumbExt = resolvedThumb.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
        let thumbUsable = resolvedThumb.map {
            !ICloudPlatformService.isDataless(path: $0) && FileManager.default.fileExists(atPath: $0)
        } ?? false
        let hasNonRasterThumb = thumbUsable && !thumbExt.isEmpty
            && !Self.imageIOOnlyRasterExts.contains(thumbExt)
            && !Self.quickLookBlockedActiveExts.contains(thumbExt)

        // 1. Virtual / inline payloads have no disk original; never invoke QuickLook on synthetic paths.
        if representation == .virtual || (traits.rawValue & Self.traitIsVirtual) != 0 {
            return hasNonRasterThumb
        }

        // 2. Non-visual / procedural card grammars skip QuickLook (rendered directly by GPU TextAtlas / Overlay shaders).
        // CardGrammar rawValue mapping (locked SSoT):
        //   0=VisualCanvas, 1=AudioWaveform, 2=TypoText, 3=CodeSnippet,
        //   4=SwatchAtom, 5=FontSpecimen, 6=LutFilter, 7=ArchiveContainer
        if let grammarRaw = cardGrammar?.rawValue {
            switch grammarRaw {
            case 2, 3, 4, 6, 7:
                return hasNonRasterThumb
            case 1: // AudioWaveform -> 64-bar studio waveform cover baker (AudioWaveformStore)
                let audioTarget = resolvedOrig ?? resolvedThumb
                guard let audioTarget, !audioTarget.isEmpty, !ICloudPlatformService.isDataless(path: audioTarget) else {
                    return false
                }
                let aExt = URL(fileURLWithPath: audioTarget).pathExtension.lowercased()
                return !Self.audioIconOnlyExts.contains(aExt) && !Self.quickLookBlockedActiveExts.contains(aExt)
            case 5: // FontSpecimen -> CoreText fast specimen (zero QuickLook latency)
                let fontTarget = resolvedOrig ?? resolvedThumb
                guard let fontTarget, !fontTarget.isEmpty, !ICloudPlatformService.isDataless(path: fontTarget) else {
                    return false
                }
                return true
            default:
                break
            }
        }

        guard let target = resolvedOrig ?? resolvedThumb,
              !target.isEmpty,
              !ICloudPlatformService.isDataless(path: target)
        else {
            return false
        }
        let ext = URL(fileURLWithPath: target).pathExtension.lowercased()

        // 3. Hard security gate: NEVER hand active HTML/WebArchive/MHTML files to QuickLook.
        if !ext.isEmpty && Self.quickLookBlockedActiveExts.contains(ext) {
            return hasNonRasterThumb
        }

        // 3b. Phase 2/3/4 specialized covers: Image Sequence, Live Photo, PBR Material Sphere, 360° HDRI,
        // ZIP-packaged embedded covers (.procreate/.sketch/.fig/.kra/.brushset/.cbz/.epub/.docx/.pptx/.xlsx), and .abr.
        if compoundKind == .imageSequence
            || (traits.rawValue & Self.traitImageSequence) != 0
            || compoundKind == .livePhoto
            || (traits.rawValue & Self.traitLivePhoto) != 0
            || compoundKind == .pbrMaterialSet
            || (traits.rawValue & Self.traitPbrMaterial) != 0
            || (traits.rawValue & Self.traitHdri360) != 0
            || (!ext.isEmpty && MediaImageDecoder.zipPackagedCoverExts.contains(ext))
            || ext == "abr"
        {
            return true
        }

        // 4. Domain & Traits priority routing.
        switch assetDomain {
        case .typography:
            return true
        case .motionVideo:
            if (traits.rawValue & Self.traitInteractiveMotion) != 0
                || (!ext.isEmpty && Self.nonVisualNoQuickLookExts.contains(ext))
            {
                return hasNonRasterThumb
            }
            return true
        case .textCode:
            if (traits.rawValue & Self.traitEbookSpread) != 0 || Self.visualDocumentExts.contains(ext) {
                return true
            }
            if (traits.rawValue & (Self.traitPromptTemplate | Self.traitCodeSnippet | Self.traitTimedSubtitle | Self.traitReadableText)) != 0
                || Self.nonVisualNoQuickLookExts.contains(ext)
            {
                return hasNonRasterThumb
            }
        case .creativeAi:
            if (traits.rawValue & (Self.traitLut3d | Self.traitPaletteSwatch | Self.traitEasingCurve | Self.traitDesignTokens | Self.traitAigcModel | Self.traitWorkflowGraph)) != 0
                || Self.nonVisualNoQuickLookExts.contains(ext)
            {
                return hasNonRasterThumb
            }
        case .webArchive:
            if (traits.rawValue & (Self.traitArchiveInspectable | Self.traitWebBookmark)) != 0
                || Self.nonVisualNoQuickLookExts.contains(ext)
            {
                return hasNonRasterThumb
            }
            return hasNonRasterThumb
        case .audioSound:
            if Self.audioWaveformDecodableExts.contains(ext) {
                return true
            }
            if Self.audioIconOnlyExts.contains(ext) || Self.nonVisualNoQuickLookExts.contains(ext) {
                return hasNonRasterThumb
            }
        case .visual2d, .spatial3d, .unknown:
            break
        }

        // 5. Legacy / fallback checks for visual2d, spatial3d, audio waveform cover, and unknown (v0.8.0 compat).
        if mediaKind == MediaKind.audio.rawValue || Self.audioWaveformDecodableExts.contains(ext) {
            return !Self.audioIconOnlyExts.contains(ext)
        }
        if mediaKind == MediaKind.video.rawValue || TroveFormat.isVideoExt(ext) {
            return true
        }
        if !ext.isEmpty && Self.imageIOOnlyRasterExts.contains(ext) {
            return false
        }
        if !ext.isEmpty && Self.nonVisualNoQuickLookExts.contains(ext) {
            return hasNonRasterThumb
        }
        return true
    }

    func decodeSlowFallback(
        itemId: String?,
        thumbPath: String?,
        originalPath: String?,
        mediaKind: UInt8,
        maxPixel: Int,
        assetDomain: AssetDomain = .unknown,
        representation: AssetRepresentation = .atomic,
        cardGrammar: CardGrammar? = nil,
        compoundKind: CompoundKind = .none,
        traits: AssetTraits = [],
        itemIdx: UInt32? = nil
    ) -> CGImage? {
        let resolvedThumb = resolveStateAttachmentPathIfNeeded(thumbPath)
        let resolvedOrigRaw = resolveStateAttachmentPathIfNeeded(originalPath)
        let resolvedOrig = (resolvedOrigRaw?.hasPrefix("virtual/") == true) ? nil : resolvedOrigRaw

        let isVirtualOrNonVisual = (representation == .virtual)
            || ((traits.rawValue & Self.traitIsVirtual) != 0)
            || (cardGrammar.map { [2, 3, 4, 6, 7].contains($0.rawValue) } ?? false)
        let targetPath = isVirtualOrNonVisual ? resolvedThumb : (resolvedOrig ?? resolvedThumb)
        guard let targetPath, !targetPath.isEmpty else { return nil }
        let ext = URL(fileURLWithPath: targetPath).pathExtension.lowercased()

        // Hard security gate against QuickLook on active HTML/WebArchive/MHTML.
        if Self.quickLookBlockedActiveExts.contains(ext) {
            return nil
        }

        // 1. Check per-library 256-sharded mtime-validated slow disk cache first (HDR TIFF preferred when HDR enabled)
        let hdrEnabled = self.enableHDRDecode
        let isLivePhoto = (compoundKind == .livePhoto) || ((traits.rawValue & Self.traitLivePhoto) != 0)
        let isImageSequence = (compoundKind == .imageSequence) || ((traits.rawValue & Self.traitImageSequence) != 0)
        let isHdri360 = ((traits.rawValue & Self.traitHdri360) != 0) || ext == "hdr"
        let mayProduceHDR = hdrEnabled && (isLivePhoto || isImageSequence || isHdri360 || Self.isCandidateHDRPath(targetPath))

        if let itemId {
            if hdrEnabled,
               let cachedHDR = validSlowCachedThumbURL(itemId: itemId, maxPixel: maxPixel, sourcePath: targetPath, isHDR: true),
               let cachedHDRImg = MediaImageDecoder.loadHDRCGImage(atPath: cachedHDR.path, maxPixelSize: maxPixel)
            {
                return cachedHDRImg
            }
            if !mayProduceHDR,
               let cachedURL = validSlowCachedThumbURL(itemId: itemId, maxPixel: maxPixel, sourcePath: targetPath, isHDR: false),
               let cachedImg = MediaImageDecoder.loadCGImage(atPath: cachedURL.path, maxPixelSize: maxPixel)
            {
                return cachedImg
            }
        }

        // Download-storm Gate 3: NEVER decode video/SVG/font/audio/QuickLook content from an SF_DATALESS file.
        if ICloudPlatformService.isDataless(path: targetPath) {
            return ICloudPlatformService.nonMaterializingQuickLookThumbnail(atPath: targetPath, maxPixelSize: min(512, maxPixel))
        }

        // 1b. Phase 2 Live Photo still-frame priority cover (decode HEIC/JPG/DNG still before companion MOV; preserves HDR)
        if isLivePhoto {
            let members = resolveCompoundMembers(itemIdx: itemIdx, itemId: itemId)
            let memberPairs: [(role: String, path: String)] = members.compactMap { m in
                guard !m.isMissing, let p = resolveStateAttachmentPathIfNeeded(m.resolvedPath), !p.isEmpty else { return nil }
                return (m.role, p)
            }
            if let img = MediaImageDecoder.decodeLivePhotoStillCoverCGImage(
                primaryPath: resolvedOrig ?? targetPath,
                memberPaths: memberPairs,
                maxPixelSize: maxPixel,
                preferHDR: hdrEnabled
            ) {
                cacheSlowThumb(image: img, itemId: itemId, maxPixel: maxPixel)
                return img
            }
        }

        // 1c. Phase 2 Image Sequence first/middle frame cover (promotes middle frame if frame 0 is black fade-in; preserves HDR)
        if isImageSequence {
            let members = resolveCompoundMembers(itemIdx: itemIdx, itemId: itemId)
            let orderedFrames: [String] = members
                .filter { !$0.isMissing && ($0.role == "frame" || $0.role == "primary") }
                .sorted { lhs, rhs in
                    let li = lhs.frameIndex ?? lhs.sortOrder
                    let ri = rhs.frameIndex ?? rhs.sortOrder
                    return li < ri
                }
                .compactMap { resolveStateAttachmentPathIfNeeded($0.resolvedPath) }
                .filter { !$0.isEmpty }
            let frameCandidates = orderedFrames.isEmpty ? [targetPath] : orderedFrames
            if let img = MediaImageDecoder.decodeImageSequenceCoverCGImage(
                framePaths: frameCandidates,
                maxPixelSize: maxPixel,
                preferHDR: hdrEnabled
            ) {
                cacheSlowThumb(image: img, itemId: itemId, maxPixel: maxPixel)
                return img
            }
        }

        // 1d. Phase 2 Audio cover: prefers embedded album artwork (ID3 APIC / MP4 covr / FLAC PICTURE),
        // falling back to 64-bar studio waveform reusing Rust SQLite slab peaks (`AudioWaveformStore`).
        let isAudioCoverCandidate = !Self.audioIconOnlyExts.contains(ext) && (
            assetDomain == .audioSound
                || cardGrammar == .audioWaveform
                || mediaKind == MediaKind.audio.rawValue
                || (traits.rawValue & Self.traitAudioWaveform) != 0
                || Self.audioWaveformDecodableExts.contains(ext)
        )
        if isAudioCoverCandidate {
            let wfAssetId = itemId ?? targetPath
            let slabPeaks = resolveSlabAudioPeaks(itemIdx: itemIdx)
            let hasSlabPeaks = !(slabPeaks?.isEmpty ?? true)
            if let img = MediaImageDecoder.renderAudioWaveformCoverCGImage(
                atPath: targetPath,
                assetId: wfAssetId,
                cachedPeaks: slabPeaks,
                isWritable: hasSlabPeaks,
                pixelSize: max(256, min(512, maxPixel)),
                preferEmbeddedArtwork: true
            ) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 1e. Phase 3/4 ZIP-packaged embedded covers (.procreate/.sketch/.fig/.kra/.brushset/.cbz/.epub/.docx/.pptx/.xlsx/.lottie)
        // Extracted directly via `ZipEmbeddedDecoder` (bypassing slow QuickLook, 4-tier zip-bomb & zip-slip guarded).
        if MediaImageDecoder.zipPackagedCoverExts.contains(ext) {
            if let img = MediaImageDecoder.decodeZipContainerCoverCGImage(atPath: targetPath, maxPixelSize: maxPixel) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 1f. Phase 3 Adobe `.abr` brush pack lightweight preview fallback
        if ext == "abr" || ((traits.rawValue & Self.traitBrushPack) != 0 && ext == "abr") {
            if let img = MediaImageDecoder.renderABRBrushPreviewCGImage(atPath: targetPath, pixelSize: max(256, min(512, maxPixel))) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 1g. Phase 3 PBR Material offscreen Display P3 sphere cover (0 live SceneKit/Metal views on wall)
        let isPbrMaterial = (compoundKind == .pbrMaterialSet) || ((traits.rawValue & Self.traitPbrMaterial) != 0)
        if isPbrMaterial {
            let members = resolveCompoundMembers(itemIdx: itemIdx, itemId: itemId)
            let maps = AICoreMLSupport.PBRMaterialTexturePaths.fromMembers(members, fallbackPrimaryPath: resolvedOrig ?? targetPath)
            if let img = AICoreMLSupport.renderPBRMaterialSnapshots(
                maps: maps,
                size: max(256, min(512, maxPixel)),
                aiIndexingAllowed: true
            ).first {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 1h. Phase 3 360° HDRI ACES Filmic rectilinear viewport cover (0 live Metal views on wall)
        if isHdri360 {
            if hdrEnabled && ext == "exr",
               let hdrImg = MediaImageDecoder.loadHDRCGImage(atPath: targetPath, maxPixelSize: max(256, min(1024, maxPixel)))
            {
                cacheSlowThumb(image: hdrImg, itemId: itemId, maxPixel: maxPixel)
                return hdrImg
            }
            if let img = AICoreMLSupport.renderHDRI360Snapshots(
                url: URL(fileURLWithPath: targetPath),
                size: max(256, min(512, maxPixel)),
                aiIndexingAllowed: true
            ).first {
                cacheSlowThumb(image: img, itemId: itemId, maxPixel: maxPixel)
                return img
            }
        }

        // 2. Video poster with brightness-variance black-frame avoidance (including native MKV/WebM VideoToolbox)
        let isInteractiveMotion = (traits.rawValue & Self.traitInteractiveMotion) != 0
        let isVid = (!isInteractiveMotion && !Self.nonVisualNoQuickLookExts.contains(ext))
            && (assetDomain == .motionVideo || mediaKind == MediaKind.video.rawValue || TroveFormat.isVideoExt(ext))
        if isVid {
            if let img = MediaImageDecoder.decodeVideoPoster(atPath: targetPath, maxPixelSize: maxPixel) {
                cacheSlowThumb(image: img, itemId: itemId, maxPixel: maxPixel)
                return img
            }
        }

        // 3. SVG crisp vector rasterization (mandatory `SVGSanitizer` cleaning inside `MediaImageDecoder.rasterizeSVG`)
        if ext == "svg" {
            if let img = MediaImageDecoder.rasterizeSVG(atPath: targetPath, targetPixelSize: max(256, maxPixel)) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
            return nil
        }

        // 4. Font CoreText "Aa" specimen wall card (zero QuickLook latency)
        if assetDomain == .typography || cardGrammar?.rawValue == 5 || LightboxMediaKind.fontExts.contains(ext) {
            if let img = MediaImageDecoder.renderFontSpecimenCGImage(atPath: targetPath, pixelSize: max(256, min(512, maxPixel))) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 4b. Fast embedded preview extraction for PSD/PSB (`8BIM` JPEG) before slow QuickLook XPC
        if ext == "psd" || ext == "psb",
           let loc = resolveEmbeddedPreviewLoc(itemIdx: itemIdx),
           let img = MediaImageDecoder.loadEmbeddedPreviewCGImage(
               at: URL(fileURLWithPath: targetPath),
               loc: loc,
               maxPixelSize: max(256, maxPixel)
           )
        {
            if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                writeDiskThumb(image: img, to: cachedURL)
            }
            return img
        }

        // 4c. Native `CGPDFDocument` first-page fast rasterizer for `.pdf` and PDF-compatible `.ai`
        // (bypasses the 2-worker QuickLook XPC pool; falls through cleanly if `.ai` lacks PDF stream).
        if ext == "pdf" || ext == "ai" {
            if let img = MediaImageDecoder.renderPDFPageCGImage(atPath: targetPath, maxPixelSize: max(256, maxPixel)) {
                if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                    writeDiskThumb(image: img, to: cachedURL)
                }
                return img
            }
        }

        // 5. Guard against blocking QuickLook on non-visual / virtual / archive / weight files
        guard !Self.nonVisualNoQuickLookExts.contains(ext),
              !Self.imageIOOnlyRasterExts.contains(ext),
              !Self.audioIconOnlyExts.contains(ext),
              canUseSlowFallback(
                thumbPath: resolvedThumb,
                originalPath: resolvedOrig,
                mediaKind: mediaKind,
                assetDomain: assetDomain,
                representation: representation,
                cardGrammar: cardGrammar,
                compoundKind: compoundKind,
                traits: traits
              )
        else { return nil }

        // 6. QuickLook fallback (PDF / PSD / AI / 3D / Office docs / embedded album art)
        if let img = MediaImageDecoder.decodeQuickLookCGImage(atPath: targetPath, maxPixelSize: maxPixel) {
            if let itemId, let cachedURL = diskCachedThumbURL(itemId: itemId, maxPixel: maxPixel) {
                writeDiskThumb(image: img, to: cachedURL)
            }
            return img
        }
        return nil
    }
}
