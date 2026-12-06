import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Video Stage Keyboard Shortcut Dispatch

enum VideoStageShortcutAction: String, Sendable {
    case toggleLUTBypass
    case cycleGuides
    case toggleFlipHorizontal
    case toggleZoom
    case copyCurrentFrame
    case rotateClockwise
}

extension Notification.Name {
    static let troveVideoStageAction = Notification.Name("trove.videoStageAction")
}

// MARK: - VFX Blend Modes, Channel Inspection & Backdrops

enum MotionChannelMode: Int32, CaseIterable, Identifiable, Sendable {
    case normal = 0
    case rgbOnly = 1
    case alphaMatte = 2

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .normal: return TroveL10n.t("video.channel.normal", fallback: "标准 RGBA")
        case .rgbOnly: return TroveL10n.t("video.channel.rgb_only", fallback: "仅 RGB（忽略透明）")
        case .alphaMatte: return TroveL10n.t("video.channel.alpha_matte", fallback: "Alpha 灰度遮罩")
        }
    }

    var shortBadge: String {
        switch self {
        case .normal: return "RGBA"
        case .rgbOnly: return "RGB"
        case .alphaMatte: return "ALPHA"
        }
    }
}

enum MotionVFXBlendMode: Int32, CaseIterable, Identifiable, Sendable {
    case normal = 0
    case screen = 1
    case add = 2
    case lumaMatte = 3

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .normal: return TroveL10n.t("motion.vfx.blend_normal", fallback: "Normal")
        case .screen: return TroveL10n.t("motion.vfx.blend_screen", fallback: "Screen")
        case .add: return TroveL10n.t("motion.vfx.blend_add", fallback: "Add")
        case .lumaMatte: return TroveL10n.t("motion.vfx.blend_luma_matte", fallback: "Luma Matte")
        }
    }
}

enum MotionVFXBackdrop: Int32, CaseIterable, Identifiable, Sendable {
    case dark = 0
    case light = 1
    case checkerboard = 2
    case testPlate = 3

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .dark: return TroveL10n.t("motion.vfx.bg_dark", fallback: "暗底")
        case .light: return TroveL10n.t("motion.vfx.bg_light", fallback: "亮底")
        case .checkerboard: return TroveL10n.t("motion.vfx.bg_checker", fallback: "棋盘格")
        case .testPlate: return TroveL10n.t("motion.vfx.bg_test_plate", fallback: "测试图底")
        }
    }
}

// MARK: - Unified Pro Metal VFX / 3D LUT / EDR HDR / Transform Shader Surface
// (CubeLUT3DData unified as typealias to LUT3DAsset in StageSharedPrimitives.swift)

private struct MotionStageUniformsGPU {
    var viewportSize: SIMD2<Float>        // offset 0
    var sourceSize: SIMD2<Float>          // offset 8
    var domainMinIntensity: SIMD4<Float>  // offset 16: xyz = domainMin, w = lutIntensity
    var domainMaxSize: SIMD4<Float>       // offset 32: xyz = domainMax, w = lutSize
    var zoomPanSplit: SIMD4<Float>        // offset 48: x = zoomScale, y = panX (norm), z = panY (norm), w = lutSplitX (<0 off, 0..1 wipe)
    var blendMode: Int32                  // offset 64: 0=Normal, 1=Screen, 2=Add, 3=LumaMatte
    var backdropMode: Int32               // offset 68: 0=Dark, 1=Light, 2=Checker, 3=TestPlate
    var lutEnabled: Int32                 // offset 72
    var channelMode: Int32                // offset 76: 0=Normal, 1=RGB Only, 2=Alpha Matte
    var totalRotationTurns: Int32         // offset 80: (preferredTurns + userTurns) % 4
    var flipHorizontal: Int32             // offset 84: 0 or 1
    var isHDRDrawable: Int32              // offset 88: 1 when EDR rgba16Float linear Display P3 drawable
    var _pad: Int32 = 0                   // offset 92 -> 96 bytes (16B aligned)
}

private final class MotionMetalPipelineCache: @unchecked Sendable {
    static let shared = MotionMetalPipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let shaderLibrary: MTLLibrary?
        let pipelineStateSDR: MTLRenderPipelineState?
        let linearSampler: MTLSamplerState?
        let identityLUTTex: MTLTexture?

        var edrCompiled: Bool = false
        var pipelineStateEDR: MTLRenderPipelineState?

        init(device: MTLDevice, mslSource: String) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.linearSampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            self.identityLUTTex = CubeLUT3DData.makeIdentity(size: 2).makeMetal3DTexture(device: device)
            if let lib = try? device.makeLibrary(source: mslSource, options: nil) {
                self.shaderLibrary = lib
                self.pipelineStateSDR = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "motion_fs"
                )
            } else {
                self.shaderLibrary = nil
                self.pipelineStateSDR = nil
            }
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    func bundle(for device: MTLDevice, mslSource: String) -> DeviceBundle {
        let key = ObjectIdentifier(device)
        lock.lock()
        if let existing = bundles[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = DeviceBundle(device: device, mslSource: mslSource)
        lock.lock()
        if let raced = bundles[key] {
            lock.unlock()
            return raced
        }
        bundles[key] = created
        lock.unlock()
        return created
    }

    func edrPipeline(for device: MTLDevice, mslSource: String) -> MTLRenderPipelineState? {
        let b = bundle(for: device, mslSource: mslSource)
        lock.lock()
        if b.edrCompiled {
            let pso = b.pipelineStateEDR
            lock.unlock()
            return pso
        }
        lock.unlock()

        let built: MTLRenderPipelineState?
        if let lib = b.shaderLibrary {
            built = TroveStageMetalHelpers.makeRenderPipeline(
                device: device,
                library: lib,
                fragmentName: "motion_fs",
                pixelFormat: .rgba16Float
            )
        } else {
            built = nil
        }

        lock.lock()
        if !b.edrCompiled {
            b.pipelineStateEDR = built
            b.edrCompiled = true
        }
        let result = b.pipelineStateEDR
        lock.unlock()
        return result
    }
}

private final class MotionMetalPreviewNSView: NSView {
    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MotionUniforms {
        float2 viewportSize;
        float2 sourceSize;
        float4 domainMinIntensity;
        float4 domainMaxSize;
        float4 zoomPanSplit;
        int    blendMode;
        int    backdropMode;
        int    lutEnabled;
        int    channelMode;
        int    totalRotationTurns;
        int    flipHorizontal;
        int    isHDRDrawable;
        int    _pad;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)

    static float3 makeBackdrop(float2 fragPx, float2 uv, int mode) {
        if (mode == 1) {
            return float3(0.94, 0.94, 0.96); // Light
        } else if (mode == 2) {
            int2 cell = int2(floor(fragPx / 16.0));
            bool odd = ((cell.x + cell.y) & 1) != 0;
            return odd ? float3(0.24, 0.24, 0.26) : float3(0.14, 0.14, 0.16);
        } else if (mode == 3) {
            // Studio test plate: top 22% color bars, bottom 78% tonal gradient + calibration grid
            if (uv.y < 0.22) {
                float idx = floor(uv.x * 7.0);
                if (idx < 1.0) return float3(0.78, 0.78, 0.78);
                if (idx < 2.0) return float3(0.82, 0.78, 0.16);
                if (idx < 3.0) return float3(0.16, 0.76, 0.80);
                if (idx < 4.0) return float3(0.18, 0.72, 0.24);
                if (idx < 5.0) return float3(0.76, 0.18, 0.76);
                if (idx < 6.0) return float3(0.80, 0.18, 0.18);
                return float3(0.16, 0.24, 0.80);
            }
            float3 grad = mix(float3(0.08, 0.11, 0.16), float3(0.32, 0.36, 0.44), uv.x);
            grad *= mix(0.65, 1.15, 1.0 - uv.y);
            float gx = fmod(fragPx.x, 48.0);
            float gy = fmod(fragPx.y, 48.0);
            if (gx < 1.0 || gy < 1.0) {
                grad += float3(0.10, 0.11, 0.13);
            }
            return clamp(grad, 0.0, 1.0);
        }
        return float3(0.055, 0.055, 0.065); // Dark
    }

    fragment float4 motion_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant MotionUniforms& u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        texture3d<float> lutTex [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 vp = max(u.viewportSize, float2(1.0));
        float2 src = max(u.sourceSize, float2(1.0));
        float2 fragPx = in.uv * vp;
        float3 bg = makeBackdrop(fragPx, in.uv, u.backdropMode);
        if (u.isHDRDrawable != 0) {
            bg = pow(max(bg, float3(0.0)), float3(2.2));
        }

        // Apply rotation (preferredTransform + user rotation) before aspect-fit
        int turns = ((u.totalRotationTurns % 4) + 4) % 4;
        float2 rotSrc = (turns == 1 || turns == 3) ? float2(src.y, src.x) : src;

        float fitScale = min(vp.x / rotSrc.x, vp.y / rotSrc.y);
        float zoom = max(1.0, u.zoomPanSplit.x);
        float2 drawSize = rotSrc * fitScale * zoom;
        float2 panPx = u.zoomPanSplit.yz * vp;
        float2 origin = (vp - drawSize) * 0.5 + panPx;
        float2 viewUV = (fragPx - origin) / max(drawSize, float2(1.0));

        if (viewUV.x < 0.0 || viewUV.x > 1.0 || viewUV.y < 0.0 || viewUV.y > 1.0) {
            return float4(bg, 1.0);
        }

        // Flip horizontally in viewer space (after rotation, so portrait flips intuitively left/right)
        float2 sampleUV = viewUV;
        if (u.flipHorizontal != 0) {
            sampleUV.x = 1.0 - sampleUV.x;
        }

        // Un-rotate viewer UV back into raw decoded video buffer UV
        float2 texUV = sampleUV;
        if (turns == 1) {
            texUV = float2(sampleUV.y, 1.0 - sampleUV.x);
        } else if (turns == 2) {
            texUV = float2(1.0 - sampleUV.x, 1.0 - sampleUV.y);
        } else if (turns == 3) {
            texUV = float2(1.0 - sampleUV.y, sampleUV.x);
        }

        float4 fg = srcTex.sample(samp, texUV);

        // Channel Mode 2: Alpha Matte grayscale inspection
        if (u.channelMode == 2) {
            float a = clamp(fg.a, 0.0, 1.0);
            float matte = (u.isHDRDrawable != 0) ? pow(a, 2.2) : a;
            return float4(float3(matte), 1.0);
        }

        // Optional 3D LUT with Before/After Split-Wipe (splitX < 0 => full frame; >= 0 => LUT on right of splitX)
        float splitX = u.zoomPanSplit.w;
        bool applyLUTHere = (splitX < 0.0) || (in.uv.x >= splitX);
        if (u.lutEnabled != 0 && applyLUTHere && u.domainMaxSize.w >= 2.0) {
            float3 domMin = u.domainMinIntensity.xyz;
            float3 domMax = u.domainMaxSize.xyz;
            float lutSz = u.domainMaxSize.w;
            float3 span = max(domMax - domMin, float3(0.0001));
            float3 baseRGB = fg.rgb;
            float3 headroom = (u.isHDRDrawable != 0) ? max(baseRGB - float3(1.0), float3(0.0)) : float3(0.0);
            float3 normRGB = clamp((baseRGB - domMin) / span, 0.0, 1.0);
            float halfTexel = 0.5 / lutSz;
            float3 lutCoord = normRGB * ((lutSz - 1.0) / lutSz) + halfTexel;
            float3 graded = lutTex.sample(samp, lutCoord).rgb + headroom;
            fg.rgb = mix(fg.rgb, graded, clamp(u.domainMinIntensity.w, 0.0, 1.0));
        }

        // Channel Mode 1: Raw RGB ignoring alpha channel / blend compositing
        if (u.channelMode == 1) {
            return float4(fg.rgb, 1.0);
        }

        float3 composed = fg.rgb;
        float alpha = clamp(fg.a, 0.0, 1.0);
        if (u.blendMode == 1) {
            // Screen
            float3 srcPremul = clamp(fg.rgb * alpha, 0.0, 1.0);
            composed = 1.0 - (1.0 - clamp(bg, 0.0, 1.0)) * (1.0 - srcPremul);
        } else if (u.blendMode == 2) {
            // Add
            float3 added = bg + fg.rgb * alpha;
            composed = (u.isHDRDrawable != 0) ? max(added, float3(0.0)) : clamp(added, 0.0, 1.0);
        } else if (u.blendMode == 3) {
            // Luma Matte
            float luma = clamp(dot(fg.rgb, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
            composed = mix(bg, fg.rgb, luma);
        } else {
            // Normal alpha-over
            composed = mix(bg, fg.rgb, alpha);
        }

        return float4(composed, 1.0);
    }
    """

    private struct LiveTextureSlot {
        let cvTexture: CVMetalTexture
        let mtlTexture: MTLTexture
    }

    private enum HDROutputTier: Int {
        case rgba64Half = 0
        case ycbcr10BiPlanar = 1
        case bgra32 = 2
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var shaderLibrary: MTLLibrary?
    private var pipelineStateSDR: MTLRenderPipelineState?
    private var pipelineStateEDR: MTLRenderPipelineState?
    private var linearSampler: MTLSamplerState?
    private var textureCache: CVMetalTextureCache?

    private var identityLUTTex: MTLTexture?
    private var activeLUTTex: MTLTexture?
    private var activeLUTData: CubeLUT3DData? = nil
    private var currentSourceTex: MTLTexture? = nil
    private var currentSourceSize: SIMD2<Float> = SIMD2<Float>(16, 9)
    private var lastUploadedCGImageId: ObjectIdentifier? = nil
    /// Retain 3 in-flight `CVMetalTexture` slots so GPU command buffers finish before
    /// CoreVideo recycles the backing IOSurface (prevents tearing on discrete AMD GPUs).
    private var liveTextureRing: [LiveTextureSlot] = []
    private var hdrOutputTier: HDROutputTier = .rgba64Half
    private var hasReceivedVideoFrame: Bool = false
    private var hdrEmptyPumpTicks: Int = 0
    private var hdrFallbackCIContext: CIContext? = nil
    private var ciFallbackTextures: [MTLTexture] = []
    private var ciFallbackCursor: Int = 0
    private var ciFallbackSpec: (width: Int, height: Int, pixelFormat: MTLPixelFormat) = (0, 0, .rgba16Float)

    private weak var attachedPlayer: AVPlayer? = nil
    private var attachedItem: AVPlayerItem? = nil
    private var attachedOutputIsHDR: Bool = false
    private var videoOutput: AVPlayerItemVideoOutput? = nil
    private var renderTimer: Timer? = nil
    private var pausedSeekTask: Task<Void, Never>? = nil
    private var rateObservation: NSKeyValueObservation? = nil
    private var timeControlObservation: NSKeyValueObservation? = nil
    private var lastRefreshToken: UInt64 = 0

    var blendMode: MotionVFXBlendMode = .normal { didSet { if blendMode != oldValue { renderNow() } } }
    var backdropMode: MotionVFXBackdrop = .dark { didSet { if backdropMode != oldValue { renderNow() } } }
    var channelMode: MotionChannelMode = .normal { didSet { if channelMode != oldValue { renderNow() } } }
    var lutEnabled: Bool = false { didSet { if lutEnabled != oldValue { renderNow() } } }
    var lutIntensity: Float = 1.0 { didSet { if lutIntensity != oldValue { renderNow() } } }
    var lutSplitX: Float = -1.0 { didSet { if lutSplitX != oldValue { renderNow() } } }
    var totalRotationTurns: Int32 = 0 { didSet { if totalRotationTurns != oldValue { renderNow() } } }
    var flipHorizontal: Bool = false { didSet { if flipHorizontal != oldValue { renderNow() } } }
    var zoomScale: Float = 1.0 { didSet { if zoomScale != oldValue { renderNow() } } }
    var panNormalized: SIMD2<Float> = .zero { didSet { if panNormalized != oldValue { renderNow() } } }
    var isHDR: Bool = false {
        didSet {
            if isHDR != oldValue {
                configureMetalLayerFormat()
                if let p = attachedPlayer {
                    attachPlayer(p, forceReattachOutput: true)
                }
                renderNow()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let cached = MotionMetalPipelineCache.shared.bundle(for: dev, mslSource: Self.mslSource)
            self.commandQueue = cached.commandQueue
            self.shaderLibrary = cached.shaderLibrary
            self.pipelineStateSDR = cached.pipelineStateSDR
            self.linearSampler = cached.linearSampler
            self.identityLUTTex = cached.identityLUTTex
        } else {
            self.commandQueue = nil
        }
        super.init(frame: frameRect)
        wantsLayer = true
        setupMetal()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func setupMetal() {
        guard let device else { return }
        metalLayer?.device = device
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        configureMetalLayerFormat()
    }

    private func activePipelineState(for pixelFormat: MTLPixelFormat) -> MTLRenderPipelineState? {
        if pixelFormat == .rgba16Float {
            if pipelineStateEDR == nil, let device {
                pipelineStateEDR = MotionMetalPipelineCache.shared.edrPipeline(for: device, mslSource: Self.mslSource)
            }
            // NEVER fall back to SDR `.bgra8Unorm` PSO on an `.rgba16Float` drawable.
            return pipelineStateEDR
        }
        return pipelineStateSDR
    }

    private func configureMetalLayerFormat() {
        guard let ml = metalLayer else { return }
        if isHDR {
            if ml.pixelFormat != .rgba16Float { ml.pixelFormat = .rgba16Float }
            if !ml.wantsExtendedDynamicRangeContent { ml.wantsExtendedDynamicRangeContent = true }
            if ml.colorspace?.name != CGColorSpace.extendedLinearDisplayP3 {
                ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                    ?? CGColorSpace(name: CGColorSpace.extendedSRGB)
            }
        } else {
            if ml.pixelFormat != .bgra8Unorm { ml.pixelFormat = .bgra8Unorm }
            if ml.wantsExtendedDynamicRangeContent { ml.wantsExtendedDynamicRangeContent = false }
            if ml.colorspace?.name != CGColorSpace.displayP3 {
                ml.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
                    ?? CGColorSpace(name: CGColorSpace.sRGB)
            }
        }
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        requestRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        requestRender()
    }

    private func updateDrawableSize() {
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
    }

    func setLUT(_ lut: CubeLUT3DData?) {
        if activeLUTData == lut { return }
        activeLUTData = lut
        if let lut, let device {
            activeLUTTex = lut.makeMetal3DTexture(device: device)
        } else {
            activeLUTTex = nil
        }
        renderNow()
    }

    func setStaticImage(_ cgImage: CGImage?) {
        detachPlayerOutput()
        guard let cgImage, let device else {
            currentSourceTex = nil
            lastUploadedCGImageId = nil
            return
        }
        let imgId = ObjectIdentifier(cgImage)
        if lastUploadedCGImageId == imgId && currentSourceTex != nil {
            renderNow()
            return
        }
        lastUploadedCGImageId = imgId
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        currentSourceTex = tex
        currentSourceSize = SIMD2<Float>(Float(w), Float(h))
        renderNow()
    }

    private var prefersSingle64RGBAHalfHDR: Bool {
        if #available(macOS 14.0, *) {
            if let device, !TroveMetalCapabilities.simulateNonAppleGPU && device.supportsFamily(.apple1) {
                return true
            }
        }
        return false
    }

    func attachPlayer(_ player: AVPlayer?, forceReattachOutput: Bool = false) {
        let nextItem = player?.currentItem
        if !forceReattachOutput,
           attachedPlayer === player,
           attachedItem === nextItem,
           attachedOutputIsHDR == isHDR,
           videoOutput != nil
        {
            syncRenderTimerForPlaybackState()
            return
        }
        let isNewItem = (attachedItem !== nextItem)
        detachPlayerOutput()
        if isNewItem || !isHDR {
            hdrOutputTier = .rgba64Half
        }
        guard let player, let item = nextItem else { return }

        let pixelFormatAttr: Any
        if isHDR {
            switch hdrOutputTier {
            case .rgba64Half:
                if prefersSingle64RGBAHalfHDR {
                    pixelFormatAttr = kCVPixelFormatType_64RGBAHalf
                } else {
                    // Intel / AMD / macOS 13: request 64RGBAHalf with ordered VideoToolbox fallbacks
                    // when direct 64RGBAHalf output is unsupported by the hardware decoder.
                    pixelFormatAttr = [
                        NSNumber(value: kCVPixelFormatType_64RGBAHalf),
                        NSNumber(value: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                        NSNumber(value: kCVPixelFormatType_32BGRA),
                    ]
                }
            case .ycbcr10BiPlanar:
                pixelFormatAttr = [
                    NSNumber(value: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                    NSNumber(value: kCVPixelFormatType_32BGRA),
                ]
            case .bgra32:
                pixelFormatAttr = kCVPixelFormatType_32BGRA
            }
        } else {
            pixelFormatAttr = kCVPixelFormatType_32BGRA
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormatAttr,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        attachedPlayer = player
        attachedItem = item
        attachedOutputIsHDR = isHDR
        videoOutput = output

        // Zero 60Hz idle CPU: only run the display timer while AVPlayer is actively playing.
        rateObservation = player.observe(\.rate, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncRenderTimerForPlaybackState()
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncRenderTimerForPlaybackState()
            }
        }
        pumpForPausedSeek()
    }

    func bumpRefreshToken(_ token: UInt64) {
        guard token != lastRefreshToken else { return }
        lastRefreshToken = token
        pumpForPausedSeek()
    }

    private func syncRenderTimerForPlaybackState() {
        guard let player = attachedPlayer, videoOutput != nil else {
            renderTimer?.invalidate()
            renderTimer = nil
            return
        }
        let isActive = abs(player.rate) > 0.001 || player.timeControlStatus == .playing
        if isActive {
            if renderTimer == nil {
                renderTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.pumpVideoFrame()
                    }
                }
            }
        } else {
            renderTimer?.invalidate()
            renderTimer = nil
            pumpForPausedSeek()
        }
    }

    private func pumpForPausedSeek() {
        pumpVideoFrame()
        pausedSeekTask?.cancel()
        pausedSeekTask = Task { @MainActor [weak self] in
            for delayNs in [35_000_000 as UInt64, 70_000_000 as UInt64] {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                self?.pumpVideoFrame()
            }
        }
    }

    func detachPlayerOutput() {
        renderTimer?.invalidate()
        renderTimer = nil
        pausedSeekTask?.cancel()
        pausedSeekTask = nil
        rateObservation?.invalidate()
        rateObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let out = videoOutput, let item = attachedItem {
            item.remove(out)
        }
        videoOutput = nil
        attachedItem = nil
        attachedPlayer = nil
        liveTextureRing.removeAll(keepingCapacity: false)
        ciFallbackTextures.removeAll(keepingCapacity: false)
        ciFallbackCursor = 0
        ciFallbackSpec = (0, 0, .rgba16Float)
        hasReceivedVideoFrame = false
        hdrEmptyPumpTicks = 0
    }

    private func advanceHDROutputFallbackTier() {
        guard let player = attachedPlayer else { return }
        switch hdrOutputTier {
        case .rgba64Half:
            hdrOutputTier = .ycbcr10BiPlanar
        case .ycbcr10BiPlanar:
            hdrOutputTier = .bgra32
        case .bgra32:
            return
        }
        hdrEmptyPumpTicks = 0
        attachPlayer(player, forceReattachOutput: true)
    }

    private func convertFallbackPixelBufferToMetal(_ pb: CVPixelBuffer, width w: Int, height h: Int) -> MTLTexture? {
        guard let device, let commandQueue else { return nil }
        let ciCtx: CIContext
        if let existing = hdrFallbackCIContext {
            ciCtx = existing
        } else {
            let created = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
            hdrFallbackCIContext = created
            ciCtx = created
        }
        let targetFmt: MTLPixelFormat = (isHDR && metalLayer?.pixelFormat == .rgba16Float)
            ? .rgba16Float
            : .bgra8Unorm
        if ciFallbackSpec.width != w || ciFallbackSpec.height != h || ciFallbackSpec.pixelFormat != targetFmt {
            ciFallbackTextures.removeAll(keepingCapacity: false)
            ciFallbackCursor = 0
            ciFallbackSpec = (w, h, targetFmt)
        }
        let targetTex: MTLTexture
        if ciFallbackTextures.count < 3 {
            let td = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: targetFmt,
                width: w,
                height: h,
                mipmapped: false
            )
            td.usage = [.shaderRead, .shaderWrite]
            td.storageMode = .private
            guard let created = device.makeTexture(descriptor: td) else { return nil }
            ciFallbackTextures.append(created)
            targetTex = created
        } else {
            ciFallbackCursor = (ciFallbackCursor + 1) % ciFallbackTextures.count
            targetTex = ciFallbackTextures[ciFallbackCursor]
        }
        guard let cmdBuf = commandQueue.makeCommandBuffer() else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pb)
        let dest = CIRenderDestination(mtlTexture: targetTex, commandBuffer: cmdBuf)
        dest.isFlipped = true
        if targetFmt == .rgba16Float {
            dest.colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpace(name: CGColorSpace.extendedSRGB)
        } else {
            dest.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
                ?? CGColorSpace(name: CGColorSpace.sRGB)
        }
        guard (try? ciCtx.startTask(toRender: ciImage, to: dest)) != nil else { return nil }
        cmdBuf.commit()
        return targetTex
    }

    private func pumpVideoFrame() {
        guard let output = videoOutput, let cache = textureCache else { return }
        let hostTime = CACurrentMediaTime()
        var itemTime = output.itemTime(forHostTime: hostTime)
        if !itemTime.isValid, let cur = attachedPlayer?.currentTime(), cur.isValid {
            itemTime = cur
        }
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let pb = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        else {
            if isHDR,
               !hasReceivedVideoFrame,
               let player = attachedPlayer,
               (abs(player.rate) > 0.001 || player.timeControlStatus == .playing),
               hdrOutputTier != .bgra32
            {
                hdrEmptyPumpTicks += 1
                if hdrEmptyPumpTicks >= 24 {
                    advanceHDROutputFallbackTier()
                }
            }
            return
        }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return }
        let pbFmt = CVPixelBufferGetPixelFormatType(pb)

        if pbFmt == kCVPixelFormatType_64RGBAHalf || pbFmt == kCVPixelFormatType_32BGRA {
            let fmt: MTLPixelFormat
            if pbFmt == kCVPixelFormatType_64RGBAHalf {
                fmt = .rgba16Float
            } else if isHDR && metalLayer?.pixelFormat == .rgba16Float {
                fmt = .bgra8Unorm_srgb
            } else {
                fmt = .bgra8Unorm
            }
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pb,
                nil,
                fmt,
                w,
                h,
                0,
                &cvTex
            )
            if status == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
                hasReceivedVideoFrame = true
                hdrEmptyPumpTicks = 0
                liveTextureRing.append(LiveTextureSlot(cvTexture: cvTex, mtlTexture: mtlTex))
                // Retain 3 frames in flight so GPU command buffers finish before IOSurface is recycled.
                if liveTextureRing.count > 3 {
                    liveTextureRing.removeFirst(liveTextureRing.count - 3)
                }
                currentSourceTex = mtlTex
                currentSourceSize = SIMD2<Float>(Float(w), Float(h))
                renderNow()
                return
            }
            if pbFmt == kCVPixelFormatType_64RGBAHalf, isHDR {
                advanceHDROutputFallbackTier()
                return
            }
        }

        // Bi-planar 10-bit YCbCr fallback (`kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`, etc.)
        if let converted = convertFallbackPixelBufferToMetal(pb, width: w, height: h) {
            hasReceivedVideoFrame = true
            hdrEmptyPumpTicks = 0
            currentSourceTex = converted
            currentSourceSize = SIMD2<Float>(Float(w), Float(h))
            renderNow()
        } else if isHDR, hdrOutputTier != .bgra32 {
            advanceHDROutputFallbackTier()
        }
    }

    func requestRender() {
        if videoOutput != nil {
            pumpVideoFrame()
        }
        renderNow()
    }

    private func renderNow() {
        guard let ml = metalLayer,
              let commandQueue,
              let linearSampler,
              let srcTex = currentSourceTex,
              let lutTex = (lutEnabled ? activeLUTTex : nil) ?? identityLUTTex
        else { return }
        updateDrawableSize()
        guard ml.drawableSize.width >= 1, ml.drawableSize.height >= 1,
              let drawable = ml.nextDrawable(),
              let pipelineState = activePipelineState(for: drawable.texture.pixelFormat),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        enc.setRenderPipelineState(pipelineState)

        let activeLut = lutEnabled ? activeLUTData : nil
        let dMin = activeLut?.domainMin ?? .zero
        let dMax = activeLut?.domainMax ?? SIMD3<Float>(1, 1, 1)
        let usingEDR = (drawable.texture.pixelFormat == .rgba16Float)
        var uniforms = MotionStageUniformsGPU(
            viewportSize: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            sourceSize: currentSourceSize,
            domainMinIntensity: SIMD4<Float>(dMin.x, dMin.y, dMin.z, lutIntensity),
            domainMaxSize: SIMD4<Float>(dMax.x, dMax.y, dMax.z, Float(activeLut?.size ?? 2)),
            zoomPanSplit: SIMD4<Float>(zoomScale, panNormalized.x, panNormalized.y, lutSplitX),
            blendMode: blendMode.rawValue,
            backdropMode: backdropMode.rawValue,
            lutEnabled: (lutEnabled && activeLUTTex != nil) ? 1 : 0,
            channelMode: channelMode.rawValue,
            totalRotationTurns: totalRotationTurns,
            flipHorizontal: flipHorizontal ? 1 : 0,
            isHDRDrawable: usingEDR ? 1 : 0
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MotionStageUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutTex, index: 1)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    deinit {
        renderTimer?.invalidate()
        rateObservation?.invalidate()
        timeControlObservation?.invalidate()
    }
}

private struct MotionMetalPreviewRepresentable: NSViewRepresentable {
    var player: AVPlayer?
    var cgImage: CGImage?
    var blendMode: MotionVFXBlendMode
    var backdropMode: MotionVFXBackdrop
    var channelMode: MotionChannelMode = .normal
    var lutData: CubeLUT3DData?
    var lutEnabled: Bool
    var lutIntensity: Float
    var lutSplitX: Float = -1.0
    var totalRotationTurns: Int32 = 0
    var flipHorizontal: Bool = false
    var zoomScale: Float = 1.0
    var panNormalized: SIMD2<Float> = .zero
    var isHDR: Bool = false
    var renderRefreshToken: UInt64 = 0

    func makeNSView(context: Context) -> MotionMetalPreviewNSView {
        let view = MotionMetalPreviewNSView(frame: .zero)
        applyState(to: view)
        return view
    }

    func updateNSView(_ nsView: MotionMetalPreviewNSView, context: Context) {
        applyState(to: nsView)
    }

    static func dismantleNSView(_ nsView: MotionMetalPreviewNSView, coordinator: ()) {
        nsView.detachPlayerOutput()
    }

    private func applyState(to view: MotionMetalPreviewNSView) {
        view.isHDR = isHDR
        view.blendMode = blendMode
        view.backdropMode = backdropMode
        view.channelMode = channelMode
        view.lutEnabled = lutEnabled
        view.lutIntensity = lutIntensity
        view.lutSplitX = lutSplitX
        view.totalRotationTurns = totalRotationTurns
        view.flipHorizontal = flipHorizontal
        view.zoomScale = zoomScale
        view.panNormalized = panNormalized
        view.setLUT(lutData)
        if let player {
            view.attachPlayer(player)
            view.bumpRefreshToken(renderRefreshToken)
        } else {
            view.setStaticImage(cgImage)
        }
    }
}

// MARK: - Image Sequence Frame Player Controller

@MainActor
private final class ImageSequencePlayerController: ObservableObject {
    struct FrameEntry: Identifiable, Sendable {
        let id: String
        let frameIndex: Int
        let path: String
    }

    static let fpsPresets: [Double] = [24, 25, 30, 60]

    @Published private(set) var frames: [FrameEntry] = []
    @Published var currentIndex: Int = 0
    @Published var currentCGImage: CGImage? = nil
    @Published var fps: Double = 24
    @Published var isPlaying: Bool = true
    @Published var isLooping: Bool = true
    @Published var isLoading: Bool = false

    private var frameCache: [Int: CGImage] = [:]
    private var cacheOrder: [Int] = []
    private let maxCachedFrames = 12
    private var playbackTask: Task<Void, Never>? = nil
    private var loadTask: Task<Void, Never>? = nil

    func configure(members: [AssetMemberRecord], fallbackPrimaryURL: URL) {
        teardown()
        var seqMembers = members.filter { $0.role.lowercased() == "frame" && !($0.resolvedPath ?? "").isEmpty }
        if seqMembers.isEmpty {
            seqMembers = members.filter { !($0.resolvedPath ?? "").isEmpty }
        }
        seqMembers.sort { a, b in
            let fa = a.frameIndex ?? a.sortOrder
            let fb = b.frameIndex ?? b.sortOrder
            if fa != fb { return fa < fb }
            return a.relPath < b.relPath
        }

        var list: [FrameEntry] = seqMembers.enumerated().compactMap { idx, m in
            guard let p = m.resolvedPath, !p.isEmpty else { return nil }
            return FrameEntry(id: m.id, frameIndex: m.frameIndex ?? (idx + 1), path: p)
        }
        if list.isEmpty {
            list = [FrameEntry(id: "primary", frameIndex: 1, path: fallbackPrimaryURL.path)]
        }

        frames = list
        currentIndex = 0
        isLoading = true

        loadTask = Task { [weak self] in
            guard let self, let first = list.first else { return }
            let img = await Self.decodeFrame(path: first.path)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.storeCachedFrame(img, at: 0)
                self.currentCGImage = img
                self.isLoading = false
                if list.count > 1 && self.isPlaying {
                    self.startPlaybackLoop()
                }
            }
        }
    }

    func togglePlayPause() {
        guard frames.count > 1 else { return }
        isPlaying.toggle()
        if isPlaying {
            startPlaybackLoop()
        } else {
            playbackTask?.cancel()
            playbackTask = nil
        }
    }

    func setFPS(_ nextFPS: Double) {
        fps = max(1, min(120, nextFPS))
        if isPlaying {
            startPlaybackLoop()
        }
    }

    func stepFrame(_ delta: Int) {
        guard !frames.isEmpty else { return }
        isPlaying = false
        playbackTask?.cancel()
        playbackTask = nil
        let n = frames.count
        let target = ((currentIndex + delta) % n + n) % n
        seek(toIndex: target)
    }

    func seek(toIndex index: Int) {
        guard !frames.isEmpty else { return }
        let clamped = max(0, min(frames.count - 1, index))
        currentIndex = clamped
        if let cached = frameCache[clamped] {
            currentCGImage = cached
            return
        }
        let path = frames[clamped].path
        Task { [weak self] in
            let decoded = await Self.decodeFrame(path: path)
            await MainActor.run {
                guard let self else { return }
                self.storeCachedFrame(decoded, at: clamped)
                if self.currentIndex == clamped, let decoded {
                    self.currentCGImage = decoded
                }
            }
        }
    }

    func teardown() {
        playbackTask?.cancel()
        playbackTask = nil
        loadTask?.cancel()
        loadTask = nil
        frameCache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        frames = []
        currentCGImage = nil
        currentIndex = 0
        isLoading = false
    }

    private func startPlaybackLoop() {
        playbackTask?.cancel()
        guard isPlaying, frames.count > 1 else { return }
        playbackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying, self.frames.count > 1 else { break }
                let intervalNs = UInt64((1_000_000_000.0 / max(1.0, self.fps)).rounded())
                try? await Task.sleep(nanoseconds: intervalNs)
                if Task.isCancelled || !self.isPlaying { break }

                var nextIdx = self.currentIndex + 1
                if nextIdx >= self.frames.count {
                    if self.isLooping {
                        nextIdx = 0
                    } else {
                        self.isPlaying = false
                        break
                    }
                }
                let path = self.frames[nextIdx].path
                let img: CGImage?
                if let cached = self.frameCache[nextIdx] {
                    img = cached
                } else {
                    img = await Self.decodeFrame(path: path)
                    self.storeCachedFrame(img, at: nextIdx)
                }
                if Task.isCancelled || !self.isPlaying { break }
                self.currentIndex = nextIdx
                if let img {
                    self.currentCGImage = img
                }
                // Prefetch +1 ahead off-main
                let ahead = (nextIdx + 1) % self.frames.count
                if self.frameCache[ahead] == nil {
                    let aheadPath = self.frames[ahead].path
                    Task.detached(priority: .utility) { [weak self] in
                        let pre = await Self.decodeFrame(path: aheadPath)
                        await MainActor.run { [weak self] in
                            self?.storeCachedFrame(pre, at: ahead)
                        }
                    }
                }
            }
        }
    }

    private func storeCachedFrame(_ img: CGImage?, at index: Int) {
        guard let img else { return }
        if frameCache[index] == nil {
            cacheOrder.append(index)
        }
        frameCache[index] = img
        while cacheOrder.count > maxCachedFrames {
            let victim = cacheOrder.removeFirst()
            frameCache.removeValue(forKey: victim)
        }
    }

    private nonisolated static func decodeFrame(path: String) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard !ICloudPlatformService.isDataless(path: path) else { return nil }
            let url = URL(fileURLWithPath: path)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        }.value
    }
}

// MARK: - Live Photo Companion Video Host

private struct LivePhotoAVLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> LivePhotoAVLayerView {
        let v = LivePhotoAVLayerView()
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: LivePhotoAVLayerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class LivePhotoAVLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Phase 2 D2 Professional Motion & Video Inspection Stage

/// Unified Pro Video & Motion Inspection Stage supporting:
/// 1. **Image Sequence Player** (`members(role="frame")` sorted by `frame_index`, 24/25/30/60 fps, step, loop)
/// 2. **Live Photo Stage** (crisp still image + press-and-hold / toggle playback of companion `motion_video`)
/// 3. **Unified Pro Video Stage** (single persistent viewport + waveform timeline + pro transport; seamless GPU Metal surface for VFX blend, Alpha/RGB channel inspection, EDR HDR, 6 Camera Log curves + Library 3D LUTs with Before/After split-wipe & `\` bypass, Mirror/Rotate/Zoom, 8 Composition Guides, Shot Markers & Transcript drawers, and native Outbound Exports)
struct MotionVideoStageView: View {
    private enum VideoSideDrawer: Equatable {
        case markers
        case transcript
    }

    let context: AssetStageContext
    let primaryURL: URL
    @ObservedObject var videoController: LightboxVideoController
    let canImportFrame: Bool
    let readOnlyReason: String
    let onCaptureFrame: () -> Void
    let onOpenQuickLook: () -> Void
    let onOpenDefaultApp: () -> Void
    let onToast: (String, ToastSeverity) -> Void
    var appState: AppState? = nil
    var aiPrivacy: Int = 0
    var folderAllowed: Bool = true
    var onSaveFrameImage: ((CGImage, Double) -> Void)? = nil

    @StateObject private var seqController = ImageSequencePlayerController()

    // Live Photo state
    @ViewState private var liveStillImage: NSImage? = nil
    @ViewState private var livePlayer: AVPlayer? = nil
    @ViewState private var liveEndObserver: NSObjectProtocol? = nil
    @ViewState private var isLivePlaying: Bool = false
    @ViewState private var isLiveLoopToggleOn: Bool = false
    @ViewState private var isLiveMuted: Bool = false

    // Unified Pro Video / VFX / 3D LUT / Transform / Guides / Drawer state
    @ViewState private var showMotionTools: Bool = false
    @ViewState private var vfxBlendMode: MotionVFXBlendMode = .normal
    @ViewState private var vfxBackdrop: MotionVFXBackdrop = .dark
    @ViewState private var channelMode: MotionChannelMode = .normal
    @ViewState private var mountedLUT: CubeLUT3DData? = nil
    @ViewState private var lutEnabled: Bool = false
    @ViewState private var lutIntensity: Double = 1.0
    @ViewState private var lutSplitEnabled: Bool = false
    @ViewState private var lutSplitPosition: Double = 0.5

    @ViewState private var flipHorizontal: Bool = false
    @ViewState private var userRotationTurns: Int = 0
    @ViewState private var zoomScale: Double = 1.0
    @ViewState private var panNormalized: SIMD2<Float> = .zero
    @ViewState private var panDragOrigin: SIMD2<Float> = .zero
    @ViewState private var isPanning: Bool = false

    @ViewState private var activeGuide: VideoCompositionGuide = .none
    @ViewState private var timecodeMode: VideoTimecodeDisplayMode = .smpte
    @ViewState private var activeSideDrawer: VideoSideDrawer? = nil
    @ViewState private var showVFXPopover: Bool = false
    @ViewState private var showLUTPopover: Bool = false
    @ViewState private var showVolumePopover: Bool = false
    @ViewState private var didUserChangeBackdrop: Bool = false
    @ViewState private var isSavingFrameQuick: Bool = false
    @ViewState private var showContactPeekSheet: Bool = false

    // Pure-Swift Matroska/WebM EBML + VideoToolbox hardware preview state
    @ViewState private var mkvPreviewResult: MatroskaWebMDecoder.PreviewResult? = nil
    @ViewState private var mkvSelectedFrameIdx: Int = 0
    @ViewState private var mkvIsDecoding: Bool = false
    @ViewState private var mkvDecodedPath: String = ""

    private var isImageSequence: Bool {
        context.compoundKind == .imageSequence
            || context.traits.contains(.imageSequence)
            || context.members.contains(where: { $0.role.lowercased() == "frame" })
    }

    private var companionMotionURL: URL? {
        if let m = context.members.first(where: { member in
            let r = member.role.lowercased()
            let e = AssetTaxonomy.normalizeExt(member.ext)
            guard let p = member.resolvedPath, !p.isEmpty, p != primaryURL.path else { return false }
            return r.contains("motion") || r.contains("video") || r.contains("live") || e == "mov" || e == "mp4"
        }), let p = m.resolvedPath {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    private var isLivePhoto: Bool {
        !isImageSequence && (context.compoundKind == .livePhoto || context.traits.contains(.livePhoto)) && companionMotionURL != nil
    }

    private var detectedLogProfileHint: String? {
        let probe = "\(context.name) \(primaryURL.lastPathComponent)"
        if let curve = BuiltInCameraLogCurve.detect(fromProfile: probe) {
            return curve.title
        }
        return context.traits.contains(.logColorSpace) ? "Log" : nil
    }

    /// True whenever the GPU Metal surface should render instead of plain borderless AVPlayerView.
    /// Keeping Metal mounted while `mountedLUT != nil` makes `\` bypass 0-flicker & instant.
    private var isMetalFXActive: Bool {
        vfxBlendMode != .normal
            || vfxBackdrop != .dark
            || channelMode != .normal
            || mountedLUT != nil
            || flipHorizontal
            || userRotationTurns != 0
            || zoomScale > 1.001
            || videoController.hasAlphaChannel
    }

    private var hasNonDefaultVFXOrChannel: Bool {
        vfxBlendMode != .normal || vfxBackdrop != .dark || channelMode != .normal
    }

    private var totalMetalRotationTurns: Int32 {
        Int32((Int(videoController.preferredRotationQuarterTurns) + userRotationTurns) % 4)
    }

    private var effectiveMediaAspect: CGFloat {
        let sz = videoController.naturalPixelSize
        var aspect: CGFloat = (sz.width > 1 && sz.height > 1) ? (sz.width / sz.height) : (16.0 / 9.0)
        if userRotationTurns % 2 != 0 {
            aspect = 1.0 / max(0.05, aspect)
        }
        return aspect
    }

    var body: some View {
        Group {
            if isImageSequence {
                imageSequenceStage
            } else if isLivePhoto {
                livePhotoStage
            } else {
                proVideoVFXLUTStage
            }
        }
        .onAppear {
            configureInitialTools()
        }
        .troveOnChange(of: context.itemId) { _, _ in
            configureInitialTools()
        }
        .troveOnChange(of: videoController.hasAlphaChannel) { _, hasAlpha in
            if hasAlpha && !didUserChangeBackdrop {
                vfxBackdrop = .checkerboard
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveVideoStageAction)) { note in
            guard !isImageSequence && !isLivePhoto,
                  let raw = note.userInfo?["action"] as? String,
                  let action = VideoStageShortcutAction(rawValue: raw)
            else { return }
            handleVideoStageShortcut(action)
        }
        .onReceive(NotificationCenter.default.publisher(for: .trovePauseActiveVideo)) { _ in
            stopLiveMotionPlayback()
            if seqController.isPlaying {
                seqController.togglePlayPause()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveStageTogglePlayPause)) { _ in
            if isImageSequence {
                seqController.togglePlayPause()
            } else if isLivePhoto {
                if isLivePlaying || isLiveLoopToggleOn {
                    isLiveLoopToggleOn = false
                    stopLiveMotionPlayback()
                } else {
                    isLiveLoopToggleOn = true
                    startLiveMotionPlayback(loop: true)
                }
            }
        }
        .sheet(isPresented: $showContactPeekSheet) {
            VideoContactPeekSheet(
                itemId: context.itemId,
                title: context.name,
                filePath: primaryURL.path,
                fallbackDuration: videoController.durationSeconds,
                fallbackWidth: Int(videoController.naturalPixelSize.width.rounded()),
                fallbackHeight: Int(videoController.naturalPixelSize.height.rounded()),
                onSelectTimestamp: { sec in
                    videoController.seek(toSeconds: sec)
                },
                onDownloadCloudFile: appState != nil ? {
                    let iid = context.itemId
                    Task { @MainActor in
                        _ = await appState?.hydrateItem(id: iid)
                    }
                } : nil
            )
        }
        .onDisappear {
            seqController.teardown()
            teardownLivePhoto()
        }
    }

    private func configureInitialTools() {
        let shouldExpand = context.traits.contains(.vfxOverlay) || context.traits.contains(.logColorSpace)
        showMotionTools = shouldExpand
        didUserChangeBackdrop = false
        vfxBackdrop = context.traits.contains(.vfxOverlay) ? .checkerboard : .dark
        vfxBlendMode = .normal
        channelMode = .normal
        flipHorizontal = false
        userRotationTurns = 0
        zoomScale = 1.0
        panNormalized = .zero
        lutSplitEnabled = false
        lutSplitPosition = 0.5

        if context.traits.contains(.logColorSpace) {
            let probe = "\(context.name) \(primaryURL.lastPathComponent)"
            if let cam = BuiltInCameraLogCurve.detect(fromProfile: probe) {
                mountedLUT = cam.makeLUT()
            } else {
                mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
            }
            lutEnabled = true
            lutIntensity = 1.0
        } else {
            mountedLUT = nil
            lutEnabled = false
            lutIntensity = 1.0
        }
    }

    private func handleVideoStageShortcut(_ action: VideoStageShortcutAction) {
        switch action {
        case .toggleLUTBypass:
            if mountedLUT != nil {
                lutEnabled.toggle()
                onToast(
                    lutEnabled
                        ? TroveL10n.t("video.lut.bypass_active_on", fallback: "3D LUT 预览：开")
                        : TroveL10n.t("video.lut.bypass_active_off", fallback: "3D LUT 预览：原片直通"),
                    .info
                )
            } else {
                // Convenient fallback: mount built-in Rec.709 Log restoration curve
                mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
                lutEnabled = true
                lutIntensity = 1.0
                onToast(TroveL10n.t("video.lut.mounted_rec709", fallback: "已快速挂载内置 Log → Rec.709"), .info)
            }
        case .cycleGuides:
            activeGuide = activeGuide.next
            onToast(activeGuide.label, .info)
        case .toggleFlipHorizontal:
            flipHorizontal.toggle()
        case .toggleZoom:
            if zoomScale > 1.05 {
                zoomScale = 1.0
                panNormalized = .zero
            } else {
                zoomScale = 2.0
                panNormalized = .zero
            }
        case .rotateClockwise:
            userRotationTurns = (userRotationTurns + 1) % 4
            panNormalized = .zero
        case .copyCurrentFrame:
            copyCurrentFrameQuick()
        }
    }

    // MARK: - A. Image Sequence Player Stage

    private var imageSequenceStage: some View {
        VStack(spacing: 10) {
            ZStack {
                if isMetalFXActive || seqController.currentCGImage != nil {
                    MotionMetalPreviewRepresentable(
                        player: nil,
                        cgImage: seqController.currentCGImage,
                        blendMode: vfxBlendMode,
                        backdropMode: vfxBackdrop,
                        lutData: mountedLUT,
                        lutEnabled: lutEnabled,
                        lutIntensity: Float(lutIntensity)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    )
                } else if seqController.isLoading {
                    ProgressView(TroveL10n.t("motion.seq.loading", fallback: "正在加载图像序列…"))
                        .controlSize(.large)
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Label(
                        TroveL10n.f("motion.seq.badge", fallback: "图像序列 · %d 帧", seqController.frames.count),
                        systemImage: "square.stack.3d.forward.dottedline"
                    )
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.58), in: Capsule())

                    Text("\(Int(seqController.fps)) fps")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.58), in: Capsule())
                }
                .padding(12)
            }

            if showMotionTools {
                motionVFXLUTBar
            }

            // Image Sequence Transport Bar
            HStack(spacing: 8) {
                Button {
                    seqController.stepFrame(-1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("motion.seq.prev_frame", fallback: "上一帧"))
                .help(TroveL10n.t("motion.seq.prev_frame", fallback: "上一帧"))

                Button {
                    seqController.togglePlayPause()
                } label: {
                    Image(systemName: seqController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))
                .help(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))

                Button {
                    seqController.stepFrame(1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("motion.seq.next_frame", fallback: "下一帧"))
                .help(TroveL10n.t("motion.seq.next_frame", fallback: "下一帧"))

                // Frame Scrubber
                if seqController.frames.count > 1 {
                    Slider(
                        value: Binding(
                            get: { Double(seqController.currentIndex) },
                            set: { next in seqController.seek(toIndex: Int(next.rounded())) }
                        ),
                        in: 0...Double(max(1, seqController.frames.count - 1)),
                        step: 1
                    )
                    .controlSize(.small)
                    .frame(minWidth: 140)
                }

                let curFrameNum = seqController.frames.indices.contains(seqController.currentIndex)
                    ? seqController.frames[seqController.currentIndex].frameIndex
                    : (seqController.currentIndex + 1)
                Text(String(format: "#%04d / %d", curFrameNum, seqController.frames.count))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                // FPS Selector (24 / 25 / 30 / 60 fps)
                Menu {
                    ForEach(ImageSequencePlayerController.fpsPresets, id: \.self) { f in
                        Button("\(Int(f)) fps") {
                            seqController.setFPS(f)
                        }
                    }
                } label: {
                    Text("\(Int(seqController.fps)) fps")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Button {
                    seqController.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(seqController.isLooping ? Color.accentColor : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(seqController.isLooping ? Color.accentColor.opacity(0.20) : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("audio.dock.loop", fallback: "循环播放"))
                .help(TroveL10n.t("audio.dock.loop", fallback: "循环播放"))

                Button {
                    showMotionTools.toggle()
                } label: {
                    Label(TroveL10n.t("motion.tools.toggle", fallback: "VFX / LUT"), systemImage: "camera.filters")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle((showMotionTools || isMetalFXActive) ? Color.orange : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            (showMotionTools || isMetalFXActive) ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onAppear {
            seqController.configure(members: context.members, fallbackPrimaryURL: primaryURL)
        }
        .troveOnChange(of: context.itemId) { _, _ in
            seqController.configure(members: context.members, fallbackPrimaryURL: primaryURL)
        }
    }

    // MARK: - B. Live Photo Stage

    private var livePhotoStage: some View {
        VStack(spacing: 10) {
            ZStack {
                if let still = liveStillImage {
                    Image(nsImage: still)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(isLivePlaying ? 0.0 : 1.0)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }

                if let player = livePlayer {
                    LivePhotoAVLayerRepresentable(player: player)
                        .opacity(isLivePlaying ? 1.0 : 0.0)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isLivePlaying && !isLiveLoopToggleOn {
                            startLiveMotionPlayback(loop: false)
                        }
                    }
                    .onEnded { _ in
                        if !isLiveLoopToggleOn {
                            stopLiveMotionPlayback()
                        }
                    }
            )
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Image(systemName: isLivePlaying ? "livephoto.play" : "livephoto")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isLivePlaying ? .yellow : .white)
                    Text(isLivePlaying ? "LIVE" : TroveL10n.t("motion.live.hold_hint", fallback: "LIVE · 按住实播"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isLivePlaying ? Color.yellow.opacity(0.28) : Color.black.opacity(0.58),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(isLivePlaying ? Color.yellow.opacity(0.7) : Color.white.opacity(0.2), lineWidth: 0.75))
                .padding(12)
            }

            // Live Photo Control Bar
            HStack(spacing: 10) {
                Button {
                    isLiveLoopToggleOn.toggle()
                    if isLiveLoopToggleOn {
                        startLiveMotionPlayback(loop: true)
                    } else {
                        stopLiveMotionPlayback()
                    }
                } label: {
                    Label(
                        isLiveLoopToggleOn
                            ? TroveL10n.t("motion.live.stop_loop", fallback: "停止实况播放")
                            : TroveL10n.t("motion.live.play_toggle", fallback: "循环播放实况视频"),
                        systemImage: isLiveLoopToggleOn ? "stop.circle.fill" : "livephoto.play"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isLiveLoopToggleOn ? Color.orange : Color.primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(isLiveLoopToggleOn ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    isLiveMuted.toggle()
                    livePlayer?.isMuted = isLiveMuted
                } label: {
                    Image(systemName: isLiveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 26)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isLiveMuted ? TroveL10n.t("motion.live.unmute", fallback: "取消静音") : TroveL10n.t("motion.live.mute", fallback: "静音"))
                .help(isLiveMuted ? TroveL10n.t("motion.live.unmute", fallback: "取消静音") : TroveL10n.t("motion.live.mute", fallback: "静音"))
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onAppear { loadLivePhotoAssets() }
        .troveOnChange(of: context.itemId) { _, _ in loadLivePhotoAssets() }
    }

    private func loadLivePhotoAssets() {
        teardownLivePhoto()
        let stillURL = primaryURL
        Task.detached(priority: .userInitiated) {
            guard !ICloudPlatformService.isDataless(path: stillURL.path) else { return }
            let img = NSImage(contentsOf: stillURL)
            await MainActor.run {
                self.liveStillImage = img
            }
        }
        guard let movURL = companionMotionURL, !ICloudPlatformService.isDataless(path: movURL.path) else { return }
        let item = AVPlayerItem(url: movURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = isLiveMuted
        livePlayer = player
        liveEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                if self.isLiveLoopToggleOn {
                    self.livePlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                    self.livePlayer?.play()
                } else {
                    self.isLivePlaying = false
                }
            }
        }
    }

    private func startLiveMotionPlayback(loop: Bool) {
        guard let player = livePlayer else { return }
        player.isMuted = isLiveMuted
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        isLivePlaying = true
        player.play()
        _ = loop
    }

    private func stopLiveMotionPlayback() {
        livePlayer?.pause()
        livePlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        isLivePlaying = false
    }

    private func teardownLivePhoto() {
        if let obs = liveEndObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        liveEndObserver = nil
        livePlayer?.pause()
        livePlayer?.replaceCurrentItem(with: nil)
        livePlayer = nil
        isLivePlaying = false
        isLiveLoopToggleOn = false
    }

    // MARK: - C. Unified Pro Video Inspection Stage (Single Persistent Viewport + Waveform Timeline + Drawers)

    private var proVideoVFXLUTStage: some View {
        VStack(spacing: 8) {
            proVideoTopToolbar

            HStack(spacing: 10) {
                proVideoViewport
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let drawer = activeSideDrawer {
                    Group {
                        switch drawer {
                        case .markers:
                            VideoMarkersDrawerView(
                                primaryURL: primaryURL,
                                assetTitle: context.name,
                                controller: videoController,
                                isWritable: appState?.isWritable ?? true,
                                readOnlyReason: appState?.readOnlyReasonMessage ?? "",
                                onToast: onToast,
                                onClose: { activeSideDrawer = nil }
                            )
                        case .transcript:
                            VideoTranscriptDrawerView(
                                itemId: context.itemId,
                                primaryURL: primaryURL,
                                aiPrivacy: aiPrivacy,
                                folderAllowed: folderAllowed,
                                controller: videoController,
                                onToast: onToast,
                                onClose: { activeSideDrawer = nil }
                            )
                        }
                    }
                    .frame(width: 280)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !videoController.playbackFailed {
                VideoStageTimelineView(
                    itemId: context.itemId,
                    primaryURL: primaryURL,
                    controller: videoController,
                    timecodeMode: $timecodeMode,
                    libHandle: appState?.libHandle,
                    itemIdx: context.itemIdx,
                    assetTitle: context.name,
                    searchQuery: appState?.searchText ?? "",
                    highlightReel: appState?.highlightReel,
                    onToast: onToast
                )

                proVideoTransportBar
            }
        }
        .onAppear {
            loadCurrentVideoAsset()
        }
        .troveOnChange(of: primaryURL) { _, _ in
            loadCurrentVideoAsset()
        }
        .troveOnChange(of: context.itemId) { _, _ in
            loadCurrentVideoAsset()
        }
    }

    private func loadCurrentVideoAsset() {
        if let state = appState {
            videoController.watchTrackingLib = state.libHandle
            videoController.watchTrackingIsReadOnly = (state.activeReadOnlyReason != nil)
        }
        var initialSeek: Double? = nil
        if let reel = appState?.highlightReel,
           reel.isActive,
           let entry = reel.currentEntry,
           (entry.itemId == context.itemId || (entry.itemIdx >= 0 && UInt32(entry.itemIdx) == context.itemIdx))
        {
            initialSeek = entry.startSeconds
        }
        videoController.load(url: primaryURL, itemId: context.itemId, initialSeekSeconds: initialSeek)
    }

    // MARK: - Top Compact Pro Video Toolbar

    private var proVideoTopToolbar: some View {
        HStack(spacing: 6) {
            proVideoTopBadges
            Spacer(minLength: 6)
            HStack(spacing: 5) {
                proVideoTopVFXLUTButtons
                proVideoTopTransformGuideButtons
                proVideoTopDrawerOutboundButtons
            }
        }
    }

    private var proVideoTopBadges: some View {
        HStack(spacing: 5) {
            if videoController.isHDRContent {
                Text("HDR")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.yellow.opacity(0.18), in: Capsule())
            }
            if context.traits.contains(.logColorSpace) || detectedLogProfileHint != nil {
                Text("LOG")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.orange.opacity(0.20), in: Capsule())
            }
            if videoController.hasAlphaChannel || context.traits.contains(.vfxOverlay) {
                Text("ALPHA")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.purple.opacity(0.20), in: Capsule())
            }
            if videoController.naturalPixelSize.width > 1 && videoController.naturalPixelSize.height > 1 {
                let w = Int(videoController.naturalPixelSize.width.rounded())
                let h = Int(videoController.naturalPixelSize.height.rounded())
                let fpsVal = videoController.nominalFrameRate
                let fpsStr = abs(fpsVal - fpsVal.rounded()) < 0.05
                    ? "\(Int(fpsVal.rounded()))fps"
                    : String(format: "%.2ffps", fpsVal)
                Text("\(w)×\(h) · \(fpsStr)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var proVideoTopVFXLUTButtons: some View {
        HStack(spacing: 5) {
            // 1. VFX Blend / Channel (Normal / RGB / Alpha Matte) / Backdrop Popover
            Button {
                showVFXPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: channelMode == .alphaMatte ? "circle.lefthalf.filled" : "checkerboard.rectangle")
                        .font(.system(size: 11, weight: .semibold))
                    Text(channelMode == .normal
                         ? TroveL10n.t("video.toolbar.vfx_channel", fallback: "通道 / 混合")
                         : channelMode.shortBadge)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(hasNonDefaultVFXOrChannel ? Color.purple : Color.primary)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 4)
                .background(
                    hasNonDefaultVFXOrChannel ? Color.purple.opacity(0.18) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        hasNonDefaultVFXOrChannel ? Color.purple.opacity(0.38) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.5
                    )
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showVFXPopover, arrowEdge: .bottom) {
                vfxAndChannelPopover
            }
            .help(TroveL10n.t("video.toolbar.vfx_channel_help", fallback: "Alpha 遮罩 / RGB 通道 / 混合模式 / 棋盘格底图"))

            // 2. 3D LUT / Camera Log Popover + Quick `\` Bypass Pill
            HStack(spacing: 2) {
                Button {
                    showLUTPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "camera.filters")
                            .font(.system(size: 11, weight: .semibold))
                        Text(mountedLUT?.title ?? TroveL10n.t("video.toolbar.lut", fallback: "3D LUT"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: 118, alignment: .leading)
                    }
                    .foregroundStyle((lutEnabled && mountedLUT != nil) ? Color.orange : Color.primary)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(
                        (lutEnabled && mountedLUT != nil) ? Color.orange.opacity(0.18) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            (lutEnabled && mountedLUT != nil) ? Color.orange.opacity(0.38) : TroveGlassTokens.darkStageBorder,
                            lineWidth: 0.5
                        )
                    )
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLUTPopover, arrowEdge: .bottom) {
                    VideoLUTPickerPopoverView(
                        libHandle: appState?.libHandle,
                        detectedLogProfile: detectedLogProfileHint,
                        mountedLUT: $mountedLUT,
                        lutEnabled: $lutEnabled,
                        lutIntensity: $lutIntensity,
                        lutSplitEnabled: $lutSplitEnabled,
                        lutSplitPosition: $lutSplitPosition,
                        onBrowseCustomLUT: { openCubeLUTPanel() },
                        onToast: onToast
                    )
                }

                if mountedLUT != nil {
                    Button {
                        lutEnabled.toggle()
                    } label: {
                        Text(lutEnabled ? "LUT" : TroveL10n.t("video.toolbar.lut_orig", fallback: "原片"))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(lutEnabled ? Color.white : Color.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(lutEnabled ? Color.orange : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.toolbar.lut_bypass_help", fallback: "按 \\ 快速切换 3D LUT / 原片对比"))
                }
            }
        }
    }

    private var proVideoTopTransformGuideButtons: some View {
        HStack(spacing: 5) {
            // 3. Flip H (F)
            Button {
                flipHorizontal.toggle()
            } label: {
                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(flipHorizontal ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        flipHorizontal ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.flip_h_help", fallback: "水平镜像翻转 (F)"))
            .help(TroveL10n.t("video.toolbar.flip_h_help", fallback: "水平镜像翻转 (F)"))

            // 4. Rotate 90° CW
            Button {
                userRotationTurns = (userRotationTurns + 1) % 4
                panNormalized = .zero
            } label: {
                Image(systemName: "rotate.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(userRotationTurns != 0 ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        userRotationTurns != 0 ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.rotate_help", fallback: "顺时针旋转 90°"))
            .help(TroveL10n.t("video.toolbar.rotate_help", fallback: "顺时针旋转 90°"))

            // 5. Zoom (Z) Menu 1x / 2x / 4x / 8x
            Menu {
                ForEach([1.0, 2.0, 4.0, 8.0], id: \.self) { z in
                    Button {
                        zoomScale = z
                        if z <= 1.01 { panNormalized = .zero }
                    } label: {
                        HStack {
                            Text("\(Int(z))×")
                            if abs(zoomScale - z) < 0.05 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(zoomScale > 1.05 ? String(format: "%.0f×", zoomScale) : "1×")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(zoomScale > 1.05 ? Color.accentColor : Color.primary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 4)
                .background(
                    zoomScale > 1.05 ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.toolbar.zoom_help", fallback: "画面缩放 (Z 键在 1× / 2× 间切换)"))

            // 6. Composition & Safe-Area Guides (G)
            Menu {
                ForEach(VideoCompositionGuide.allCases) { guide in
                    Button {
                        activeGuide = guide
                    } label: {
                        HStack {
                            Text(guide.label)
                            if activeGuide == guide {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "grid")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(activeGuide != .none ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        activeGuide != .none ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.toolbar.guides_help", fallback: "构图参考线与社媒安全区 (G 键轮换)"))
        }
    }

    private var proVideoTopDrawerOutboundButtons: some View {
        HStack(spacing: 5) {
            // 6b. 16-Frame Storyboard Quick Peek
            Button {
                showContactPeekSheet = true
            } label: {
                Image(systemName: "rectangle.grid.3x2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(showContactPeekSheet ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        showContactPeekSheet ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("video.toolbar.contact_peek_help", fallback: "全片关键帧速览（点击画面跳转时间点）"))
            .accessibilityLabel(TroveL10n.t("video.toolbar.contact_peek", fallback: "关键帧速览"))

            // 7. Shot Markers Drawer Toggle
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeSideDrawer = (activeSideDrawer == .markers) ? nil : .markers
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !videoController.bookmarks.isEmpty {
                        Text("\(videoController.bookmarks.count)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                }
                .foregroundStyle(activeSideDrawer == .markers ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    activeSideDrawer == .markers ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("video.toolbar.markers_help", fallback: "展开/收起镜头标记抽屉"))

            // 8. Subtitles & On-Device Transcript Drawer Toggle
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeSideDrawer = (activeSideDrawer == .transcript) ? nil : .transcript
                }
            } label: {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(activeSideDrawer == .transcript ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        activeSideDrawer == .transcript ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.transcript_help", fallback: "展开/收起字幕与端侧语音转写抽屉"))
            .help(TroveL10n.t("video.toolbar.transcript_help", fallback: "展开/收起字幕与端侧语音转写抽屉"))

            // 9. Outbound Actions Menu (Copy/Export/Import Frame, Trim Subclip, GIF, Contact Sheet, Markers)
            VideoOutboundActionsMenu(
                primaryURL: primaryURL,
                assetTitle: context.name,
                controller: videoController,
                activeLUT: mountedLUT,
                lutEnabled: lutEnabled,
                lutIntensity: Float(lutIntensity),
                mirrorHorizontal: flipHorizontal,
                userRotationDeg: userRotationTurns * 90,
                canImportFrame: canImportFrame,
                readOnlyReason: readOnlyReason,
                onSaveFrameToLibrary: { cg, sec in
                    if let onSaveFrameImage {
                        onSaveFrameImage(cg, sec)
                    } else {
                        onCaptureFrame()
                    }
                },
                onOpenQuickLook: onOpenQuickLook,
                onOpenDefaultApp: onOpenDefaultApp,
                onToast: onToast,
                onDistillHighlight: appState.map { state in
                    let srcIdx = Int(context.itemIdx)
                    return { trimmedURL, markOriginalReject in
                        await state.distillHighlightSubclip(
                            sourceItemIdx: srcIdx,
                            trimmedURL: trimmedURL,
                            markOriginalReject: markOriginalReject
                        )
                    }
                }
            )
        }
    }

    // MARK: - VFX Blend / Channel / Backdrop Popover

    private var vfxAndChannelPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(TroveL10n.t("video.vfx.popover_title", fallback: "通道检查与 VFX 合成"))
                    .font(.callout.weight(.semibold))
                Spacer()
                if hasNonDefaultVFXOrChannel {
                    Button(TroveL10n.t("video.vfx.reset", fallback: "重置")) {
                        vfxBlendMode = .normal
                        vfxBackdrop = .dark
                        channelMode = .normal
                        didUserChangeBackdrop = true
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("video.channel.section", fallback: "通道视图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionChannelMode.allCases) { mode in
                        let active = channelMode == mode
                        Button(mode.label) {
                            channelMode = mode
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("motion.vfx.blend_label", fallback: "混合"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionVFXBlendMode.allCases) { mode in
                        let active = vfxBlendMode == mode
                        Button(mode.label) {
                            vfxBlendMode = mode
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.purple : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("motion.vfx.bg_label", fallback: "底图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionVFXBackdrop.allCases) { bg in
                        let active = vfxBackdrop == bg
                        Button(bg.label) {
                            vfxBackdrop = bg
                            didUserChangeBackdrop = true
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 316)
    }

    // MARK: - Single Persistent Video Viewport (Surface Swap Only, Zero Reloads)

    private var proVideoViewport: some View {
        GeometryReader { geo in
            ZStack {
                if videoController.playbackFailed {
                    videoPlaybackFailureView
                } else {
                    if isMetalFXActive {
                        MotionMetalPreviewRepresentable(
                            player: videoController.player,
                            cgImage: nil,
                            blendMode: vfxBlendMode,
                            backdropMode: vfxBackdrop,
                            channelMode: channelMode,
                            lutData: mountedLUT,
                            lutEnabled: lutEnabled,
                            lutIntensity: Float(lutIntensity),
                            lutSplitX: (lutEnabled && mountedLUT != nil && lutSplitEnabled) ? Float(lutSplitPosition) : -1.0,
                            totalRotationTurns: totalMetalRotationTurns,
                            flipHorizontal: flipHorizontal,
                            zoomScale: Float(zoomScale),
                            panNormalized: panNormalized,
                            isHDR: videoController.isHDRContent,
                            renderRefreshToken: videoController.renderRefreshToken
                        )
                    } else {
                        LightboxAVPlayerHostView(controller: videoController, controlsStyle: .none)
                    }

                    // Non-interactive Composition & Safe-Area Guides Overlay
                    VideoCompositionGuidesOverlay(
                        guide: activeGuide,
                        mediaAspect: effectiveMediaAspect
                    )

                    // Interactive Before / After LUT Split-Wipe Divider
                    if lutEnabled, mountedLUT != nil, lutSplitEnabled {
                        lutSplitWipeOverlay(size: geo.size)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard zoomScale > 1.05 else { return }
                        if !isPanning {
                            panDragOrigin = panNormalized
                            isPanning = true
                        }
                        let w = max(1, geo.size.width)
                        let h = max(1, geo.size.height)
                        let limit = Float(max(0.0, (zoomScale - 1.0) * 0.5))
                        let nx = max(-limit, min(limit, panDragOrigin.x + Float(value.translation.width / w)))
                        let ny = max(-limit, min(limit, panDragOrigin.y + Float(value.translation.height / h)))
                        panNormalized = SIMD2<Float>(nx, ny)
                    }
                    .onEnded { _ in
                        isPanning = false
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if zoomScale > 1.05 {
                        zoomScale = 1.0
                        panNormalized = .zero
                    } else {
                        videoController.togglePlayPause()
                    }
                }
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
        .overlay(alignment: .topLeading) {
            viewportStatusBadges
                .padding(10)
        }
        .overlay(alignment: .top) {
            if let state = appState {
                HighlightReelStageOverlay(
                    appState: state,
                    highlightReel: state.highlightReel,
                    videoController: videoController,
                    currentItemId: context.itemId,
                    currentItemIdx: context.itemIdx
                )
                .padding(.top, 10)
                .padding(.horizontal, 12)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if zoomScale > 1.05 {
                Button {
                    zoomScale = 1.0
                    panNormalized = .zero
                } label: {
                    Text(String(format: "%.0f× · %@", zoomScale, TroveL10n.t("video.zoom.reset_hint", fallback: "重置 (Z)")))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.66), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(10)
            }
        }
    }

    private func lutSplitWipeOverlay(size: CGSize) -> some View {
        let x = max(16, min(size.width - 16, size.width * CGFloat(lutSplitPosition)))
        return ZStack(alignment: .topLeading) {
            // Vertical divider line
            Rectangle()
                .fill(Color.white.opacity(0.88))
                .frame(width: 1.5, height: size.height)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .position(x: x, y: size.height * 0.5)
                .allowsHitTesting(false)

            // BEFORE / AFTER micro labels
            HStack(spacing: 12) {
                Text(TroveL10n.t("video.lut.split_before", fallback: "原片"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.62), in: Capsule())
                Text(TroveL10n.t("video.lut.split_after", fallback: "LUT"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.62), in: Capsule())
            }
            .position(x: x, y: 20)
            .allowsHitTesting(false)

            // Draggable circular grabber
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.2))
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
            .position(x: x, y: size.height * 0.5)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let frac = Double(val.location.x / max(1, size.width))
                        lutSplitPosition = max(0.04, min(0.96, frac))
                    }
            )
        }
    }

    private var viewportStatusBadges: some View {
        HStack(spacing: 6) {
            if abs(videoController.shuttleRate) > 0.05 {
                let isRev = videoController.shuttleRate < 0
                let mag = Int(abs(videoController.shuttleRate).rounded())
                Text(isRev ? "◄◄ \(mag)×" : "►► \(mag)×")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.85), in: Capsule())
            }
            if let lut = mountedLUT {
                Text(
                    lutEnabled
                        ? "3D LUT · \(lut.title) (\(Int((lutIntensity * 100).rounded()))%)"
                        : TroveL10n.t("video.hud.lut_bypassed", fallback: "原片直通 (\\)")
                )
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(lutEnabled ? .orange : .white.opacity(0.88))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.65), in: Capsule())
            }
            if channelMode != .normal {
                Text(channelMode.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if vfxBlendMode != .normal {
                Text(vfxBlendMode.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if flipHorizontal {
                Text(TroveL10n.t("video.hud.mirrored", fallback: "镜像"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if userRotationTurns != 0 {
                Text("\(userRotationTurns * 90)°")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
        }
        .allowsHitTesting(false)
    }

    private var videoPlaybackFailureView: some View {
        let isMatroska = MatroskaWebMDecoder.isMatroskaOrWebM(path: primaryURL.path)
        return Group {
            if isMatroska, let preview = mkvPreviewResult, !preview.keyframes.isEmpty, mkvDecodedPath == primaryURL.path {
                mkvVideoToolboxPreviewView(preview: preview)
            } else {
                VStack(spacing: 14) {
                    if isMatroska && mkvIsDecoding {
                        ProgressView()
                            .controlSize(.regular)
                        Text(TroveL10n.t("video.mkv.vt_decoding", fallback: "正在通过 VideoToolbox 硬解 MKV/WebM 关键帧…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 38, weight: .light))
                            .foregroundStyle(.secondary)

                        if let ext = videoController.unsupportedContainerExt, !ext.isEmpty {
                            Text(ext)
                                .font(.caption.monospaced().weight(.bold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                        }

                        Text(
                            videoController.failureReason
                                ?? TroveL10n.t("video.error.decode_failed", fallback: "系统 AVFoundation 无法播放该视频编码，可尝试 QuickLook 或默认应用打开。")
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    }

                    HStack(spacing: 10) {
                        Button {
                            onOpenQuickLook()
                        } label: {
                            Label(TroveL10n.t("video.outbound.quicklook", fallback: "系统 QuickLook 预览"), systemImage: "eye")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            onOpenDefaultApp()
                        } label: {
                            Label(TroveL10n.t("video.outbound.open_default", fallback: "使用默认应用打开"), systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([primaryURL])
                        } label: {
                            Label(TroveL10n.t("video.outbound.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.35))
            }
        }
        .task(id: "\(primaryURL.path)|\(videoController.playbackFailed)") {
            guard videoController.playbackFailed,
                  MatroskaWebMDecoder.isMatroskaOrWebM(path: primaryURL.path)
            else { return }
            if mkvDecodedPath == primaryURL.path && mkvPreviewResult != nil {
                return
            }
            let targetPath = primaryURL.path
            mkvIsDecoding = true
            mkvPreviewResult = nil
            mkvSelectedFrameIdx = 0
            let decoded = await Task.detached(priority: .userInitiated) {
                MatroskaWebMDecoder.probeAndDecodePreview(
                    atPath: targetPath,
                    maxKeyframes: 6,
                    maxPixelSize: 2048
                )
            }.value
            guard !Task.isCancelled, targetPath == primaryURL.path else { return }
            mkvDecodedPath = targetPath
            mkvPreviewResult = decoded
            mkvSelectedFrameIdx = 0
            mkvIsDecoding = false
        }
    }

    @ViewBuilder
    private func mkvVideoToolboxPreviewView(preview: MatroskaWebMDecoder.PreviewResult) -> some View {
        let clampedIdx = max(0, min(preview.keyframes.count - 1, mkvSelectedFrameIdx))
        let activeFrame = preview.keyframes[clampedIdx]
        let containerLabel = primaryURL.pathExtension.isEmpty ? "MKV" : primaryURL.pathExtension.uppercased()
        let activeNSImage = NSImage(
            cgImage: activeFrame.image,
            size: NSSize(width: activeFrame.image.width, height: activeFrame.image.height)
        )

        VStack(spacing: 10) {
            ZStack {
                Color.black.opacity(0.88)

                Image(nsImage: activeNSImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("video.mkv.vt_badge", fallback: "VideoToolbox 硬解预览"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.88), in: Capsule())

                    Text("\(containerLabel) · \(preview.codecName)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.66), in: Capsule())

                    if preview.pixelWidth > 0 && preview.pixelHeight > 0 {
                        Text("\(preview.pixelWidth)×\(preview.pixelHeight)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.66), in: Capsule())
                    }

                    if let dur = preview.durationSeconds, dur > 0.05 {
                        Text(formatMKVTimestamp(dur))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.66), in: Capsule())
                    }

                    if preview.isHDR {
                        Text("HDR")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.yellow.opacity(0.20), in: Capsule())
                    }
                }
                .padding(10)
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([activeNSImage])
                        onToast(TroveL10n.t("video.mkv.frame_copied", fallback: "已复制当前硬解关键帧到剪贴板"), .success)
                    } label: {
                        Label(TroveL10n.t("video.mkv.copy_frame", fallback: "复制帧"), systemImage: "doc.on.doc")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onOpenQuickLook()
                    } label: {
                        Label(TroveL10n.t("video.outbound.quicklook", fallback: "系统 QuickLook 预览"), systemImage: "eye")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onOpenDefaultApp()
                    } label: {
                        Label(TroveL10n.t("video.outbound.open_default", fallback: "使用默认应用打开"), systemImage: "arrow.up.forward.app")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(10)
            }

            if preview.keyframes.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(preview.keyframes.enumerated()), id: \.offset) { idx, kf in
                            let selected = (idx == clampedIdx)
                            let thumb = NSImage(
                                cgImage: kf.image,
                                size: NSSize(width: kf.image.width, height: kf.image.height)
                            )
                            Button {
                                mkvSelectedFrameIdx = idx
                            } label: {
                                VStack(spacing: 3) {
                                    Image(nsImage: thumb)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 88, height: 50)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.18), lineWidth: selected ? 2 : 0.75)
                                        )
                                    Text(formatMKVTimestamp(kf.timestampSeconds))
                                        .font(.system(size: 9.5, weight: selected ? .semibold : .regular).monospacedDigit())
                                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(height: 68)
                .padding(.vertical, 4)
                .troveDarkStageGlassCard(cornerRadius: 8, interactive: false)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.32))
    }

    private func formatMKVTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    // MARK: - Unified Pro Video Transport Bar

    private var proVideoTransportBar: some View {
        HStack(spacing: 6) {
            transportShuttleAndStepCluster
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            transportSpeedAndLoopCluster
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            transportVolumeAndQuickActionsCluster
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var transportShuttleAndStepCluster: some View {
        HStack(spacing: 6) {
            // 1. J / K / L Shuttle + Play/Pause Cluster
            HStack(spacing: 2) {
                Button {
                    videoController.shuttleBackward()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(videoController.shuttleRate < -0.05 ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.shuttle_back", fallback: "倒放穿梭 (J: -1× / -2× / -4×)"))
                .help(TroveL10n.t("video.transport.shuttle_back", fallback: "倒放穿梭 (J: -1× / -2× / -4×)"))

                Button {
                    videoController.togglePlayPause()
                } label: {
                    Image(systemName: videoController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))
                .help(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))

                Button {
                    videoController.shuttleForward()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(videoController.shuttleRate > 1.05 ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.shuttle_fwd", fallback: "快进穿梭 (L: 1× / 2× / 4× / 8×)"))
                .help(TroveL10n.t("video.transport.shuttle_fwd", fallback: "快进穿梭 (L: 1× / 2× / 4× / 8×)"))
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            // 2. Frame-Accurate Stepping (-10f / -1f / +1f / +10f)
            HStack(spacing: 2) {
                Button {
                    videoController.stepFrame(-10)
                } label: {
                    Text("-10f")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 24)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.step_back_10", fallback: "后退 10 帧 (⇧,)"))

                Button {
                    videoController.stepFrame(-1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.step_back_1", fallback: "上一帧 (,)"))
                .help(TroveL10n.t("video.transport.step_back_1", fallback: "上一帧 (,)"))

                Button {
                    videoController.stepFrame(1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.step_fwd_1", fallback: "下一帧 (.)"))
                .help(TroveL10n.t("video.transport.step_fwd_1", fallback: "下一帧 (.)"))

                Button {
                    videoController.stepFrame(10)
                } label: {
                    Text("+10f")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 24)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.step_fwd_10", fallback: "前进 10 帧 (⇧.)"))
            }
        }
    }

    private var transportSpeedAndLoopCluster: some View {
        MotionTransportSpeedAndLoopClusterView(videoController: videoController)
    }

    private var transportVolumeAndQuickActionsCluster: some View {
        MotionTransportVolumeAndActionsClusterView(
            videoController: videoController,
            showVolumePopover: $showVolumePopover,
            isWritable: appState?.isWritable ?? true,
            readOnlyReason: appState?.readOnlyReasonMessage ?? readOnlyReason,
            canImportFrame: canImportFrame,
            isSavingFrameQuick: isSavingFrameQuick,
            onAddBookmark: {
                if let st = appState, !st.isWritable {
                    onToast(st.readOnlyReasonMessage, .warning)
                    return
                }
                _ = videoController.addBookmarkAtCurrentTime()
                if activeSideDrawer == nil {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeSideDrawer = .markers
                    }
                }
            },
            onCopyCurrentFrame: { copyCurrentFrameQuick() },
            onSaveCurrentFrame: { saveCurrentFrameQuick() }
        )
    }

    private func formatSpeedLabel(_ rate: Float) -> String {
        TroveViewFormatters.speedLabel(rate)
    }

    private func copyCurrentFrameQuick() {
        let url = primaryURL
        let sec = videoController.currentTimeSeconds
        let lut = (lutEnabled ? mountedLUT?.toLUT3DAsset() : nil)
        let intensity = Float(lutIntensity)
        let mirror = flipHorizontal
        let rot = userRotationTurns * 90
        Task {
            do {
                try await VideoOutboundExporter.copyFrameToPasteboard(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirror: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    onToast(TroveL10n.t("video.outbound.frame_copied", fallback: "已复制当前视频帧到剪贴板"), .success)
                }
            } catch {
                await MainActor.run {
                    onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    private func saveCurrentFrameQuick() {
        guard canImportFrame else {
            onToast(readOnlyReason, .warning)
            return
        }
        guard let onSaveFrameImage else {
            onCaptureFrame()
            return
        }
        let url = primaryURL
        let sec = videoController.currentTimeSeconds
        let lut = (lutEnabled ? mountedLUT?.toLUT3DAsset() : nil)
        let intensity = Float(lutIntensity)
        let mirror = flipHorizontal
        let rot = userRotationTurns * 90
        isSavingFrameQuick = true
        Task {
            do {
                let cg = try await VideoOutboundExporter.extractFrame(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirrorHorizontal: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    isSavingFrameQuick = false
                    onSaveFrameImage(cg, sec)
                }
            } catch {
                await MainActor.run {
                    isSavingFrameQuick = false
                    onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    // MARK: - Image Sequence VFX Blend + 3D LUT Bar

    private var motionVFXLUTBar: some View {
        MotionVFXLUTBarView(
            vfxBlendMode: $vfxBlendMode,
            vfxBackdrop: $vfxBackdrop,
            didUserChangeBackdrop: $didUserChangeBackdrop,
            mountedLUT: $mountedLUT,
            lutEnabled: $lutEnabled,
            lutIntensity: $lutIntensity,
            lutSplitEnabled: $lutSplitEnabled,
            onOpenCubeLUTPanel: { openCubeLUTPanel() }
        )
    }

    private func openCubeLUTPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = TroveL10n.t("motion.lut.panel_title", fallback: "选择临时挂载的 3D LUT (.cube / .3dl / .look)")
        let lutTypes = ["cube", "3dl", "look"].compactMap { UTType(filenameExtension: $0) }
        if !lutTypes.isEmpty {
            panel.allowedContentTypes = lutTypes
        }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            Task.detached(priority: .userInitiated) {
                do {
                    let asset = try LUT3DLoader.load(fromFileURL: url)
                    let parsed = CubeLUT3DData(from: asset)
                    await MainActor.run {
                        self.mountedLUT = parsed
                        self.lutEnabled = true
                        self.lutIntensity = 1.0
                        self.onToast(
                            TroveL10n.f("motion.lut.mounted_toast", fallback: "已挂载 3D LUT：%@ (%d³)", parsed.title, parsed.size),
                            .success
                        )
                    }
                } catch {
                    await MainActor.run {
                        self.onToast(error.localizedDescription, .warning)
                    }
                }
            }
        }
    }
}

// MARK: - Highlight Reel Floating Stage Overlay & Auto-Advance Driver

/// Slim floating glass pill & playback coordinator for Highlight Reel mode inside `MotionVideoStageView`.
/// Observes `HighlightReelState` directly so queue/index/loop changes update immediately without forcing full stage re-renders.
private struct HighlightReelStageOverlay: View {
    @ObservedObject var appState: AppState
    @ObservedObject var highlightReel: HighlightReelState
    @ObservedObject var videoController: LightboxVideoController
    let currentItemId: String
    let currentItemIdx: UInt32

    @ViewState private var appliedEntryKey: String = ""
    @ViewState private var lastAdvancedEntryKey: String = ""
    @ViewState private var seekGraceUntilUptime: TimeInterval = 0

    var body: some View {
        Group {
            if highlightReel.isActive, let entry = highlightReel.currentEntry {
                highlightPill(entry: entry)
            }
        }
        .onAppear {
            syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: false)
        }
        .troveOnChange(of: highlightReel.isActive) { _, active in
            appliedEntryKey = ""
            lastAdvancedEntryKey = ""
            if active {
                syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: true)
            }
        }
        .troveOnChange(of: highlightReel.currentIndex) { _, _ in
            appliedEntryKey = ""
            lastAdvancedEntryKey = ""
            syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: true)
        }
        .troveOnChange(of: videoController.currentItemId) { _, _ in
            syncToCurrentEntry(allowCrossItemSwitch: false, forceSeek: false)
        }
        .troveOnChange(of: videoController.currentTimeSeconds) { _, nowSec in
            checkAutoAdvance(currentTime: nowSec)
        }
        .troveOnChange(of: videoController.isPlaying) { _, playing in
            if !playing {
                checkEndOfClipFallback()
            }
        }
    }

    private func highlightPill(entry: HighlightReelEntry) -> some View {
        let trimmedLabel = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let dotColor = VideoBookmarkColor.resolve(entry.color).swiftUIColor
        let rangeText = "\(TroveFormat.duration(entry.startSeconds))–\(TroveFormat.duration(entry.endSeconds))"

        return HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            Text(
                TroveL10n.f(
                    "video.reel.pill_progress",
                    fallback: "高光连播 %d/%d",
                    highlightReel.currentIndex + 1,
                    highlightReel.count
                )
            )
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)

            if !trimmedLabel.isEmpty {
                Text("· \(trimmedLabel)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Text(rangeText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: true, vertical: false)

            Divider()
                .frame(height: 12)
                .overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 3) {
                Button {
                    stepPreviousEntry()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(highlightReel.count <= 1 && !highlightReel.isLooping)
                .help(TroveL10n.t("video.reel.prev", fallback: "上一个高光片段"))
                .accessibilityLabel(TroveL10n.t("video.reel.prev", fallback: "上一个高光片段"))

                Button {
                    advanceToNextEntry()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.reel.next", fallback: "下一个高光片段"))
                .accessibilityLabel(TroveL10n.t("video.reel.next", fallback: "下一个高光片段"))

                Button {
                    highlightReel.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(highlightReel.isLooping ? Color.accentColor : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            highlightReel.isLooping ? Color.accentColor.opacity(0.20) : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.reel.loop", fallback: "循环高光连播"))
                .help(
                    highlightReel.isLooping
                        ? TroveL10n.t("video.reel.loop_on_help", fallback: "高光连播循环：开")
                        : TroveL10n.t("video.reel.loop_off_help", fallback: "高光连播循环：关")
                )

                Button {
                    appState.stopHighlightReel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
                .accessibilityLabel(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .frame(maxWidth: 560)
        .troveDarkStageGlassPill(interactive: false)
    }

    private func entryKey(for entry: HighlightReelEntry) -> String {
        "\(highlightReel.currentIndex):\(entry.id)"
    }

    private func entryMatchesCurrentVideo(_ entry: HighlightReelEntry) -> Bool {
        if !entry.itemId.isEmpty && !currentItemId.isEmpty && entry.itemId == currentItemId {
            return true
        }
        return entry.itemIdx >= 0 && UInt32(entry.itemIdx) == currentItemIdx
    }

    private func syncToCurrentEntry(allowCrossItemSwitch: Bool, forceSeek: Bool) {
        guard highlightReel.isActive, let entry = highlightReel.currentEntry else { return }

        if !entryMatchesCurrentVideo(entry) {
            if allowCrossItemSwitch && entry.itemIdx >= 0 {
                let targetIdx = UInt32(entry.itemIdx)
                if appState.lightboxItemIdx != targetIdx {
                    appState.openLightbox(itemIdx: targetIdx)
                }
            }
            return
        }

        // Wait until the video controller has loaded the matching asset
        guard videoController.player != nil,
              !videoController.playbackFailed,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else {
            return
        }

        let key = entryKey(for: entry)
        guard forceSeek || appliedEntryKey != key else { return }
        appliedEntryKey = key
        lastAdvancedEntryKey = ""
        seekGraceUntilUptime = ProcessInfo.processInfo.systemUptime + 0.35

        if videoController.isABLoopEnabled {
            videoController.isABLoopEnabled = false
        }

        let alreadyAtStart = videoController.isPlaying
            && abs(videoController.currentTimeSeconds - entry.startSeconds) <= 0.25
        if forceSeek || !alreadyAtStart {
            videoController.seekAndPlay(toSeconds: entry.startSeconds)
        }
    }

    private func checkAutoAdvance(currentTime: Double) {
        guard highlightReel.isActive,
              let entry = highlightReel.currentEntry,
              entryMatchesCurrentVideo(entry),
              videoController.isPlaying,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else { return }

        let key = entryKey(for: entry)
        guard appliedEntryKey == key,
              lastAdvancedEntryKey != key,
              ProcessInfo.processInfo.systemUptime >= seekGraceUntilUptime
        else { return }

        if currentTime >= entry.endSeconds - 0.08 {
            lastAdvancedEntryKey = key
            advanceToNextEntry()
        }
    }

    private func checkEndOfClipFallback() {
        guard highlightReel.isActive,
              let entry = highlightReel.currentEntry,
              entryMatchesCurrentVideo(entry),
              !videoController.playbackFailed,
              videoController.durationSeconds > 0,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else { return }

        let key = entryKey(for: entry)
        guard appliedEntryKey == key,
              lastAdvancedEntryKey != key,
              ProcessInfo.processInfo.systemUptime >= seekGraceUntilUptime
        else { return }

        let clipEnd = min(entry.endSeconds, videoController.durationSeconds)
        if videoController.currentTimeSeconds >= clipEnd - 0.20 {
            lastAdvancedEntryKey = key
            advanceToNextEntry()
        }
    }

    private func advanceToNextEntry() {
        appliedEntryKey = ""
        lastAdvancedEntryKey = ""
        if let next = highlightReel.advanceNext() {
            activateEntry(next)
        } else {
            videoController.pause()
            appState.stopHighlightReel()
        }
    }

    private func stepPreviousEntry() {
        appliedEntryKey = ""
        lastAdvancedEntryKey = ""
        if let prev = highlightReel.stepPrevious() {
            activateEntry(prev)
        }
    }

    private func activateEntry(_ target: HighlightReelEntry) {
        if entryMatchesCurrentVideo(target) {
            syncToCurrentEntry(allowCrossItemSwitch: false, forceSeek: true)
        } else if target.itemIdx >= 0 {
            let targetIdx = UInt32(target.itemIdx)
            if appState.lightboxItemIdx != targetIdx {
                appState.openLightbox(itemIdx: targetIdx)
            }
        }
    }
}

// MARK: - Extracted Motion Video Subviews (Shrinks MotionVideoStageView.__swift5_typeref & body __text)

private struct MotionTransportSpeedAndLoopClusterView: View {
    @ObservedObject var videoController: LightboxVideoController

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(LightboxVideoController.speedPresets, id: \.self) { rate in
                    Button {
                        videoController.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(TroveViewFormatters.speedLabel(rate))
                            if rate <= 0.15 || rate >= 3.5 {
                                Text(TroveL10n.t("video.speed.auto_mute_tag", fallback: "(自动静音)"))
                            }
                            if abs(videoController.playbackRate - rate) < 0.02 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(TroveViewFormatters.speedLabel(videoController.playbackRate))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    if videoController.isAutoMutedForExtremeSpeed {
                        Image(systemName: "speaker.slash")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                }
                .foregroundStyle(abs(videoController.playbackRate - 1.0) > 0.02 ? Color.accentColor : Color.primary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.transport.speed_help", fallback: "倍速播放 (0.1× – 4×，保持音高，极速自动静音)"))

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 3) {
                Button {
                    videoController.setLoopIn()
                } label: {
                    Text("I")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(videoController.loopInSeconds != nil ? Color.orange : Color.primary)
                        .frame(width: 22, height: 22)
                        .background(
                            videoController.loopInSeconds != nil ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.set_in", fallback: "设置入点 In (I)"))

                Button {
                    videoController.setLoopOut()
                } label: {
                    Text("O")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(videoController.loopOutSeconds != nil ? Color.orange : Color.primary)
                        .frame(width: 22, height: 22)
                        .background(
                            videoController.loopOutSeconds != nil ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.set_out", fallback: "设置出点 Out (O)"))

                if videoController.loopInSeconds != nil || videoController.loopOutSeconds != nil {
                    Button {
                        videoController.clearABLoop()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.transport.clear_io", fallback: "清除入/出点"))
                    .help(TroveL10n.t("video.transport.clear_io", fallback: "清除入/出点"))
                }

                Button {
                    if videoController.loopInSeconds != nil && videoController.loopOutSeconds != nil {
                        videoController.toggleABLoop()
                    } else {
                        videoController.toggleLoop()
                    }
                } label: {
                    let abActive = videoController.isABLoopEnabled
                    let loopActive = videoController.isLooping
                    Image(systemName: abActive ? "repeat.1" : "repeat")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(abActive ? Color.orange : (loopActive ? Color.accentColor : Color.secondary))
                        .frame(width: 24, height: 24)
                        .background(
                            abActive ? Color.orange.opacity(0.18) : (loopActive ? Color.accentColor.opacity(0.18) : Color.clear),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.loop_help", fallback: "循环播放 / A-B 区间循环"))
                .help(TroveL10n.t("video.transport.loop_help", fallback: "循环播放 / A-B 区间循环"))
            }
        }
    }
}

private struct MotionTransportVolumeAndActionsClusterView: View {
    @ObservedObject var videoController: LightboxVideoController
    @Binding var showVolumePopover: Bool
    let isWritable: Bool
    let readOnlyReason: String
    let canImportFrame: Bool
    let isSavingFrameQuick: Bool
    let onAddBookmark: () -> Void
    let onCopyCurrentFrame: () -> Void
    let onSaveCurrentFrame: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button {
                    videoController.toggleMute()
                } label: {
                    let icon: String = {
                        if !videoController.hasAudioTrack { return "speaker.slash" }
                        if videoController.isEffectivelyMuted || videoController.volume <= 0.01 { return "speaker.slash.fill" }
                        if videoController.volume < 0.5 { return "speaker.wave.1.fill" }
                        return "speaker.wave.2.fill"
                    }()
                    Image(systemName: icon)
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            !videoController.hasAudioTrack
                                ? Color.secondary.opacity(0.4)
                                : (videoController.isAutoMutedForExtremeSpeed ? Color.orange : Color.primary)
                        )
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(!videoController.hasAudioTrack)
                .accessibilityLabel(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                .help(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))

                if videoController.hasAudioTrack {
                    Button {
                        showVolumePopover.toggle()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                    .help(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                    .popover(isPresented: $showVolumePopover, arrowEdge: .top) {
                        HStack(spacing: 8) {
                            Image(systemName: "speaker.fill").font(.caption2).foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { Double(videoController.volume) },
                                    set: { videoController.setVolume(Float($0)) }
                                ),
                                in: 0...1
                            )
                            .controlSize(.small)
                            .frame(width: 110)
                            Text("\(Int((videoController.volume * 100).rounded()))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button(action: onAddBookmark) {
                    Image(systemName: "bookmark.badge.plus")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 24)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
                .accessibilityLabel(TroveL10n.t("video.transport.add_marker", fallback: "添加镜头标记 (M 点标记 / ⇧M 区间标记)"))
                .help(
                    isWritable
                        ? TroveL10n.t("video.transport.add_marker", fallback: "添加镜头标记 (M 点标记 / ⇧M 区间标记)")
                        : readOnlyReason
                )

                Button(action: onCopyCurrentFrame) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 24)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"))
                .help(TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"))

                Button(action: onSaveCurrentFrame) {
                    if isSavingFrameQuick {
                        ProgressView().controlSize(.mini).frame(width: 26, height: 24)
                    } else {
                        Image(systemName: "camera")
                            .font(.system(size: 11.5))
                            .foregroundStyle(canImportFrame ? Color.primary : Color.secondary.opacity(0.4))
                            .frame(width: 26, height: 24)
                            .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canImportFrame || isSavingFrameQuick)
                .accessibilityLabel(TroveL10n.t("motion.capture_frame", fallback: "截取当前帧入库"))
                .help(canImportFrame ? TroveL10n.t("motion.capture_frame", fallback: "截取当前帧入库") : readOnlyReason)
            }
        }
    }
}

private struct MotionVFXLUTBarView: View {
    @Binding var vfxBlendMode: MotionVFXBlendMode
    @Binding var vfxBackdrop: MotionVFXBackdrop
    @Binding var didUserChangeBackdrop: Bool
    @Binding var mountedLUT: CubeLUT3DData?
    @Binding var lutEnabled: Bool
    @Binding var lutIntensity: Double
    @Binding var lutSplitEnabled: Bool
    let onOpenCubeLUTPanel: () -> Void

    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 6) {
            HStack(spacing: 3) {
                Text(TroveL10n.t("motion.vfx.blend_label", fallback: "混合"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 3)
                ForEach(MotionVFXBlendMode.allCases) { mode in
                    let active = vfxBlendMode == mode
                    Button(mode.label) {
                        vfxBlendMode = mode
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(active ? Color.purple.opacity(0.82) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
            }

            HStack(spacing: 3) {
                Text(TroveL10n.t("motion.vfx.bg_label", fallback: "底图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 3)
                ForEach(MotionVFXBackdrop.allCases) { bg in
                    let active = vfxBackdrop == bg
                    Button(bg.label) {
                        vfxBackdrop = bg
                        didUserChangeBackdrop = true
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(active ? Color.accentColor.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
            }

            HStack(spacing: 6) {
                Button(action: onOpenCubeLUTPanel) {
                    Label(
                        mountedLUT?.title ?? TroveL10n.t("motion.lut.mount_cube", fallback: "挂载 3D LUT…"),
                        systemImage: "cube.fill"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)

                if mountedLUT == nil {
                    Button {
                        mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
                        lutEnabled = true
                        lutIntensity = 1.0
                    } label: {
                        Text(TroveL10n.t("motion.lut.rec709_quick", fallback: "Rec.709 还原"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        lutEnabled.toggle()
                    } label: {
                        Text(lutEnabled ? TroveL10n.t("motion.lut.bypass_on", fallback: "LUT 开") : TroveL10n.t("motion.lut.bypass_off", fallback: "原片 A/B"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(lutEnabled ? Color.white : Color.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(lutEnabled ? Color.orange : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Slider(value: $lutIntensity, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 68)

                    Text("\(Int((lutIntensity * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .trailing)

                    Button {
                        mountedLUT = nil
                        lutEnabled = false
                        lutSplitEnabled = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("motion.lut.unload", fallback: "卸载 LUT"))
                    .help(TroveL10n.t("motion.lut.unload", fallback: "卸载 LUT"))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}
