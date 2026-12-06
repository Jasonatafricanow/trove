import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Private Vault Defense-in-Depth Filter for Multimodal Stage Pickers & Recommenders

/// Carries both the SQLite `runQueryV2` exclusion clause and the exact locked Vault folder IDs
/// so every library-wide picker and recommendation strip excludes Private Vault items fail-closed.
struct StageVaultFilter: Equatable, Sendable {
    let exclusionQuery: String
    let hiddenFolderIds: Set<String>

    static let none = StageVaultFilter(exclusionQuery: "", hiddenFolderIds: [])

    var queryArg: String? {
        let trimmed = exclusionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Defense-in-depth check on `ItemBrief.folders` (fail-closed when vault is locked and brief is unavailable).
    func isAllowed(brief: ItemBrief?) -> Bool {
        guard !hiddenFolderIds.isEmpty else { return true }
        guard let brief else { return false }
        return !brief.folders.contains(where: { hiddenFolderIds.contains($0) })
    }

    @MainActor
    static func from(_ appState: AppState) -> StageVaultFilter {
        let hidden = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let clause = appState.vaultExclusionQueryClause(hiddenIds: hidden)
        return StageVaultFilter(exclusionQuery: clause, hiddenFolderIds: hidden)
    }
}

// MARK: - 1. Dual-LUT Live Metal Split-Wipe Grading Stage (LUT A vs LUT B on Shared Plate)

private struct DualLUTStageUniformsGPU {
    var viewportSize: SIMD2<Float>        // offset 0
    var sourceSize: SIMD2<Float>          // offset 8
    var domMinAIntensity: SIMD4<Float>    // offset 16: xyz = domMinA, w = intensityA
    var domMaxASize: SIMD4<Float>         // offset 32: xyz = domMaxA, w = sizeA
    var domMinBIntensity: SIMD4<Float>    // offset 48: xyz = domMinB, w = intensityB
    var domMaxBSize: SIMD4<Float>         // offset 64: xyz = domMaxB, w = sizeB
    var splitPosition: Float              // offset 80
    var bypass: Int32                     // offset 84
    var interpMode: Int32                 // offset 88: 0 = tetrahedral, 1 = trilinear
    var inputSpace: Int32                 // offset 92: LUTInputColorSpace.rawValue
    var logDirection: Int32               // offset 96: 0 = encodeRefToLog, 1 = decodeLogRefToRec709
    var _pad0: Int32 = 0                  // offset 100
    var _pad1: Int32 = 0                  // offset 104
    var _pad2: Int32 = 0                  // offset 108 -> 112 bytes (16B aligned)
}

private final class DualLUTMetalPipelineCache: @unchecked Sendable {
    static let shared = DualLUTMetalPipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let pipelineState: MTLRenderPipelineState?
        let sampler: MTLSamplerState?

        init(device: MTLDevice, mslSource: String) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.sampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            if let lib = try? device.makeLibrary(source: mslSource, options: nil) {
                self.pipelineState = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "dual_lut_fs"
                )
            } else {
                self.pipelineState = nil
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
}

private final class DualLUTMetalNSView: NSView {
    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DualLUTUniforms {
        float2 viewportSize;
        float2 sourceSize;
        float4 domMinAIntensity;
        float4 domMaxASize;
        float4 domMinBIntensity;
        float4 domMaxBSize;
        float  splitPosition;
        int    bypass;
        int    interpMode;
        int    inputSpace;
        int    logDirection;
        int    _pad0;
        int    _pad1;
        int    _pad2;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)
    \(LutWallRenderer.tetrahedralAndLogMSL)

    fragment float4 dual_lut_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant DualLUTUniforms& u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        texture3d<float> lutATex [[texture(1)]],
        texture3d<float> lutBTex [[texture(2)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 vp = max(u.viewportSize, float2(1.0));
        float2 src = max(u.sourceSize, float2(1.0));
        float2 fragPx = in.uv * vp;

        float scale = min(vp.x / src.x, vp.y / src.y);
        float2 drawSize = src * scale;
        float2 origin = (vp - drawSize) * 0.5;
        float2 imgUV = (fragPx - origin) / max(drawSize, float2(1.0));

        if (imgUV.x < 0.0 || imgUV.x > 1.0 || imgUV.y < 0.0 || imgUV.y > 1.0) {
            return float4(0.055, 0.055, 0.065, 1.0);
        }

        float3 orig = srcTex.sample(samp, imgUV).rgb;
        float3 color = orig;

        if (u.bypass == 0) {
            bool isLeft = (imgUV.x < u.splitPosition);
            float3 lutIn = prepareLUTInput(orig, u.inputSpace, u.logDirection);
            if (isLeft && u.domMaxASize.w >= 2.0) {
                float3 graded = evaluateManagedLUT(
                    lutATex, samp, lutIn,
                    u.domMinAIntensity.xyz, u.domMaxASize.xyz, u.domMaxASize.w, u.interpMode
                );
                color = mix(orig, graded, clamp(u.domMinAIntensity.w, 0.0, 1.0));
            } else if (!isLeft && u.domMaxBSize.w >= 2.0) {
                float3 graded = evaluateManagedLUT(
                    lutBTex, samp, lutIn,
                    u.domMinBIntensity.xyz, u.domMaxBSize.xyz, u.domMaxBSize.w, u.interpMode
                );
                color = mix(orig, graded, clamp(u.domMinBIntensity.w, 0.0, 1.0));
            }
        }

        float splitPxX = origin.x + u.splitPosition * drawSize.x;
        if (u.bypass == 0 && abs(fragPx.x - splitPxX) < 1.3) {
            color = float3(1.0, 1.0, 1.0);
        }

        return float4(color, 1.0);
    }
    """

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let sampler: MTLSamplerState?
    private let renderer: LutWallRenderer?
    private let usesSharedRenderer: Bool

    private var entryA: LutWallRenderer.CachedLUTEntry? = nil
    private var keyA: String = ""
    private var entryB: LutWallRenderer.CachedLUTEntry? = nil
    private var keyB: String = ""
    private var identityTex: MTLTexture? = nil
    private var activeRefTex: MTLTexture? = nil
    private var ownsActiveRefTex: Bool = false
    private var appliedRefPath: String? = "__uninitialized__"
    private var refGen: UInt64 = 0

    private var intensityA: Float = 1.0
    private var intensityB: Float = 1.0
    private var splitPosition: Float = 0.5
    private var bypass: Bool = false
    private var interpMode: LUTInterpolationMode = .tetrahedral
    private var inputSpace: LUTInputColorSpace = .sRGB
    private var logDirection: LUTLogPipelineDirection = .encodeRefToLog

    private var needsRender = false
    private var renderScheduled = false
    private var lastReportedSize: CGSize = .zero
    var onSourceSizeChanged: ((CGSize) -> Void)?

    private let refQueue = DispatchQueue(label: "com.trove.compare.duallut.ref", qos: .userInitiated)

    init(frame frameRect: NSRect, sharedRenderer: LutWallRenderer?) {
        let dev = sharedRenderer?.device ?? TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let bundle = DualLUTMetalPipelineCache.shared.bundle(for: dev, mslSource: Self.mslSource)
            self.commandQueue = bundle.commandQueue
            self.pipelineState = bundle.pipelineState
            self.sampler = bundle.sampler
            self.identityTex = LUT3DAsset.makeIdentity(size: 2).makeMetal3DTexture(device: dev)
        } else {
            self.commandQueue = nil
            self.pipelineState = nil
            self.sampler = nil
        }
        if let sharedRenderer {
            self.renderer = sharedRenderer
            self.usesSharedRenderer = true
        } else if let dev {
            self.renderer = LutWallRenderer(device: dev, maxEntries: 8, maxMemoryBytes: 16 * 1024 * 1024)
            self.usesSharedRenderer = false
        } else {
            self.renderer = nil
            self.usesSharedRenderer = false
        }
        super.init(frame: frameRect)
        wantsLayer = true
        if let dev, let ml = metalLayer {
            ml.device = dev
            ml.colorspace = RenderColorSpace.displayP3
        }
        if let builtIn = renderer?.sharedReferenceTexture() {
            activeRefTex = builtIn
            ownsActiveRefTex = false
            reportSourceSize(builtIn)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override func layout() {
        super.layout()
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
        scheduleRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalLayer?.colorspace = RenderColorSpace.displayP3
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
        scheduleRender()
    }

    func syncState(
        lutA: LUT3DAsset?, keyA: String,
        lutB: LUT3DAsset?, keyB: String,
        referencePath: String?,
        intensityA: Float,
        intensityB: Float,
        splitPosition: Float,
        bypass: Bool,
        interpMode: LUTInterpolationMode,
        inputSpace: LUTInputColorSpace,
        logDirection: LUTLogPipelineDirection
    ) {
        var changed = false
        if abs(self.intensityA - intensityA) > 0.0001 { self.intensityA = intensityA; changed = true }
        if abs(self.intensityB - intensityB) > 0.0001 { self.intensityB = intensityB; changed = true }
        if abs(self.splitPosition - splitPosition) > 0.0001 { self.splitPosition = splitPosition; changed = true }
        if self.bypass != bypass { self.bypass = bypass; changed = true }
        if self.interpMode != interpMode { self.interpMode = interpMode; changed = true }
        if self.inputSpace != inputSpace { self.inputSpace = inputSpace; changed = true }
        if self.logDirection != logDirection { self.logDirection = logDirection; changed = true }

        if let renderer {
            if let lutA {
                if self.entryA?.asset != lutA || self.keyA != keyA {
                    self.entryA = try? renderer.storeAsset(lutA, forKey: keyA, include2DSlice: false)
                    self.keyA = keyA
                    changed = true
                }
            } else if self.entryA != nil {
                self.entryA = nil
                self.keyA = ""
                changed = true
            }
            if let lutB {
                if self.entryB?.asset != lutB || self.keyB != keyB {
                    self.entryB = try? renderer.storeAsset(lutB, forKey: keyB, include2DSlice: false)
                    self.keyB = keyB
                    changed = true
                }
            } else if self.entryB != nil {
                self.entryB = nil
                self.keyB = ""
                changed = true
            }
        }

        if appliedRefPath != referencePath {
            appliedRefPath = referencePath
            loadReferenceAsync(path: referencePath)
            changed = true
        }
        if changed { scheduleRender() }
    }

    private func loadReferenceAsync(path: String?) {
        refGen &+= 1
        let targetGen = refGen
        guard let dev = device else { return }

        guard let path, !path.isEmpty else {
            replaceOwnedRef()
            if let shared = renderer?.sharedReferenceTexture(), renderer?.currentReferencePath == nil {
                activeRefTex = shared
                ownsActiveRefTex = false
                reportSourceSize(shared)
                scheduleRender()
                return
            }
            refQueue.async { [weak self] in
                let chart = LutWallRenderer.makeStudioColorChartTexture(device: dev, width: 640, height: 420)
                DispatchQueue.main.async {
                    guard let self, targetGen == self.refGen else { return }
                    self.replaceOwnedRef()
                    self.activeRefTex = chart
                    self.ownsActiveRefTex = true
                    if let chart { self.reportSourceSize(chart) }
                    self.scheduleRender()
                }
            }
            return
        }

        guard !ICloudPlatformService.isDataless(path: path) else { return }
        refQueue.async { [weak self] in
            let tex = LutWallRenderer.loadImageTexture(atPath: path, maxPixelSize: 1800, device: dev)
            DispatchQueue.main.async {
                guard let self else {
                    _ = tex?.setPurgeableState(.empty)
                    return
                }
                guard targetGen == self.refGen else {
                    _ = tex?.setPurgeableState(.empty)
                    return
                }
                if let tex {
                    self.replaceOwnedRef()
                    self.activeRefTex = tex
                    self.ownsActiveRefTex = true
                    self.reportSourceSize(tex)
                    self.scheduleRender()
                }
            }
        }
    }

    private func replaceOwnedRef() {
        if ownsActiveRefTex, let old = activeRefTex {
            _ = old.setPurgeableState(.empty)
        }
        ownsActiveRefTex = false
    }

    private func reportSourceSize(_ tex: MTLTexture) {
        let sz = CGSize(width: tex.width, height: tex.height)
        guard sz != lastReportedSize, sz.width > 0, sz.height > 0 else { return }
        lastReportedSize = sz
        let cb = onSourceSizeChanged
        DispatchQueue.main.async { cb?(sz) }
    }

    private func scheduleRender() {
        needsRender = true
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            guard self.needsRender else { return }
            self.needsRender = false
            self.renderNow()
        }
    }

    private func renderNow() {
        guard let ml = metalLayer,
              let pipelineState,
              let commandQueue,
              let sampler,
              let srcTex = activeRefTex ?? renderer?.sharedReferenceTexture(),
              let fallbackLUT = identityTex
        else { return }
        reportSourceSize(srcTex)
        TroveStageMetalHelpers.syncDrawableSize(of: ml, in: self)
        guard ml.drawableSize.width >= 1, ml.drawableSize.height >= 1,
              let drawable = ml.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1.0)
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipelineState)

        let dMinA = entryA?.asset.domainMin ?? .zero
        let dMaxA = entryA?.asset.domainMax ?? SIMD3<Float>(1, 1, 1)
        let szA = Float(entryA?.asset.size ?? 0)
        let dMinB = entryB?.asset.domainMin ?? .zero
        let dMaxB = entryB?.asset.domainMax ?? SIMD3<Float>(1, 1, 1)
        let szB = Float(entryB?.asset.size ?? 0)

        var uniforms = DualLUTStageUniformsGPU(
            viewportSize: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            sourceSize: SIMD2<Float>(Float(srcTex.width), Float(srcTex.height)),
            domMinAIntensity: SIMD4<Float>(dMinA.x, dMinA.y, dMinA.z, intensityA),
            domMaxASize: SIMD4<Float>(dMaxA.x, dMaxA.y, dMaxA.z, szA),
            domMinBIntensity: SIMD4<Float>(dMinB.x, dMinB.y, dMinB.z, intensityB),
            domMaxBSize: SIMD4<Float>(dMaxB.x, dMaxB.y, dMaxB.z, szB),
            splitPosition: splitPosition,
            bypass: bypass ? 1 : 0,
            interpMode: interpMode.rawValue,
            inputSpace: inputSpace.rawValue,
            logDirection: logDirection.rawValue
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DualLUTStageUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(entryA?.texture3D ?? fallbackLUT, index: 1)
        enc.setFragmentTexture(entryB?.texture3D ?? fallbackLUT, index: 2)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    func releaseGPU() {
        refGen &+= 1
        entryA = nil
        entryB = nil
        replaceOwnedRef()
        activeRefTex = nil
        if !usesSharedRenderer { renderer?.releaseAll() }
    }

    deinit {
        replaceOwnedRef()
        if !usesSharedRenderer { renderer?.releaseAll() }
    }
}

private struct DualLUTMetalRepresentable: NSViewRepresentable {
    let lutA: LUT3DAsset?
    let keyA: String
    let lutB: LUT3DAsset?
    let keyB: String
    let referencePath: String?
    let sharedRenderer: LutWallRenderer?
    let intensityA: Float
    let intensityB: Float
    let splitPosition: Float
    let bypass: Bool
    let interpMode: LUTInterpolationMode
    let inputSpace: LUTInputColorSpace
    let logDirection: LUTLogPipelineDirection
    let onSourceSizeChanged: (CGSize) -> Void

    func makeNSView(context: Context) -> DualLUTMetalNSView {
        let v = DualLUTMetalNSView(frame: .zero, sharedRenderer: sharedRenderer)
        v.onSourceSizeChanged = onSourceSizeChanged
        v.syncState(
            lutA: lutA, keyA: keyA, lutB: lutB, keyB: keyB,
            referencePath: referencePath,
            intensityA: intensityA, intensityB: intensityB,
            splitPosition: splitPosition, bypass: bypass,
            interpMode: interpMode, inputSpace: inputSpace, logDirection: logDirection
        )
        return v
    }

    func updateNSView(_ nsView: DualLUTMetalNSView, context: Context) {
        nsView.onSourceSizeChanged = onSourceSizeChanged
        nsView.syncState(
            lutA: lutA, keyA: keyA, lutB: lutB, keyB: keyB,
            referencePath: referencePath,
            intensityA: intensityA, intensityB: intensityB,
            splitPosition: splitPosition, bypass: bypass,
            interpMode: interpMode, inputSpace: inputSpace, logDirection: logDirection
        )
    }

    static func dismantleNSView(_ nsView: DualLUTMetalNSView, coordinator: ()) {
        nsView.releaseGPU()
    }
}

struct DualLUTCompareStageView: View {
    struct LibraryImageCandidate: Identifiable, Equatable, Sendable {
        let id: String
        let itemIdx: UInt32
        let title: String
        let path: String
    }

    let lutAId: String
    let lutAURL: URL
    let lutATitle: String
    let lutBId: String
    let lutBURL: URL
    let lutBTitle: String
    let libHandle: TroveLibraryHandle?
    let sharedRenderer: LutWallRenderer?
    let isWritable: Bool
    let readOnlyReason: String
    let journalDir: String?
    var writeQueue: DispatchQueue? = nil
    var vaultFilter: StageVaultFilter = .none
    let onToast: (String, ToastSeverity) -> Void

    @ViewState private var lutAAsset: LUT3DAsset? = nil
    @ViewState private var lutBAsset: LUT3DAsset? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var loadError: String? = nil

    @ViewState private var splitPosition: Double = 0.5
    @ViewState private var intensityA: Double = 1.0
    @ViewState private var intensityB: Double = 1.0
    @ViewState private var bypass: Bool = false
    @ViewState private var interpMode: LUTInterpolationMode = .tetrahedral
    @ViewState private var inputSpace: LUTInputColorSpace = .sRGB
    @ViewState private var logDirection: LUTLogPipelineDirection = .encodeRefToLog

    @ViewState private var referencePath: String? = nil
    @ViewState private var referenceAssetId: String? = nil
    @ViewState private var referenceTitle: String? = nil
    @ViewState private var sourcePixelSize: CGSize = CGSize(width: 640, height: 420)

    @ViewState private var showLibraryPlatePopover: Bool = false
    @ViewState private var libraryPlates: [LibraryImageCandidate] = []
    @ViewState private var isLoadingPlates: Bool = false
    @ViewState private var isLinkingReference: Bool = false
    @ViewState private var didLinkReference: Bool = false

    private static func aspectFitRect(sourceSize: CGSize, in containerSize: CGSize) -> CGRect {
        let sw = max(1.0, sourceSize.width)
        let sh = max(1.0, sourceSize.height)
        let cw = max(1.0, containerSize.width)
        let ch = max(1.0, containerSize.height)
        let s = min(cw / sw, ch / sh)
        let dw = sw * s
        let dh = sh * s
        return CGRect(x: (cw - dw) * 0.5, y: (ch - dh) * 0.5, width: dw, height: dh)
    }

    var body: some View {
        VStack(spacing: 10) {
            // Header: LUT A vs LUT B badges + Shared Plate Pickers + One-Click lut_reference Link
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("A")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                    Text(lutAAsset?.title ?? lutATitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if let a = lutAAsset {
                        Text("\(a.size)³")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Text("vs")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Text("B")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                    Text(lutBAsset?.title ?? lutBTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if let b = lutBAsset {
                        Text("\(b.size)³")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Spacer(minLength: 6)

                if libHandle != nil {
                    Button {
                        showLibraryPlatePopover.toggle()
                        if showLibraryPlatePopover { loadLibraryPlates() }
                    } label: {
                        Label(
                            referenceTitle ?? TroveL10n.t("compare.lut.pick_library_plate", fallback: "库内底图"),
                            systemImage: "photo.stack"
                        )
                        .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .popover(isPresented: $showLibraryPlatePopover, arrowEdge: .bottom) {
                        libraryPlatePickerPopover
                    }
                }

                Button {
                    pickLocalPlate()
                } label: {
                    Label(TroveL10n.t("lut.stage.pick_ref", fallback: "更换测试图…"), systemImage: "photo")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if referencePath != nil {
                    Button(TroveL10n.t("lut.stage.reset_chart", fallback: "恢复色卡")) {
                        referencePath = nil
                        referenceAssetId = nil
                        referenceTitle = nil
                        didLinkReference = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    recordLUTReferenceLink()
                } label: {
                    Label(
                        didLinkReference
                            ? TroveL10n.t("compare.lut.linked_ref", fallback: "已记录 LUT 参考")
                            : TroveL10n.t("compare.lut.link_ref", fallback: "记录 LUT 参考关联"),
                        systemImage: didLinkReference ? "checkmark.circle.fill" : "link.badge.plus"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(didLinkReference ? .green : .orange)
                .controlSize(.small)
                .disabled(isLinkingReference || libHandle == nil || lutAId.isEmpty)
                .help(
                    referenceAssetId != nil
                        ? TroveL10n.t("compare.lut.link_ref_plate_tip", fallback: "通过 asset.link 为当前底图记录 LUT A/B 参考关联 (lut_reference)")
                        : TroveL10n.t("compare.lut.link_ref_pair_tip", fallback: "通过 asset.link 记录 LUT A 与 LUT B 的调色参考关联 (lut_reference)")
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Live Metal Split-Wipe Viewport
            ZStack {
                Color(red: 0.055, green: 0.055, blue: 0.065)
                if isLoading {
                    ProgressView(TroveL10n.t("compare.lut.loading", fallback: "正在加载双 3D LUT 着色管线…"))
                        .tint(.white)
                        .foregroundStyle(.white)
                } else if let loadError {
                    TroveEmptyStateCard(systemImage: "exclamationmark.triangle.fill", title: loadError, tint: .orange)
                } else {
                    GeometryReader { geo in
                        let imgRect = Self.aspectFitRect(sourceSize: sourcePixelSize, in: geo.size)
                        ZStack {
                            DualLUTMetalRepresentable(
                                lutA: lutAAsset,
                                keyA: lutAURL.path,
                                lutB: lutBAsset,
                                keyB: lutBURL.path,
                                referencePath: referencePath,
                                sharedRenderer: sharedRenderer,
                                intensityA: Float(intensityA),
                                intensityB: Float(intensityB),
                                splitPosition: Float(splitPosition),
                                bypass: bypass,
                                interpMode: interpMode,
                                inputSpace: inputSpace,
                                logDirection: logDirection,
                                onSourceSizeChanged: { sourcePixelSize = $0 }
                            )

                            if !bypass {
                                let rawX = imgRect.minX + imgRect.width * CGFloat(splitPosition)
                                let handleX = max(imgRect.minX + 14, min(imgRect.maxX - 14, rawX))
                                VStack {
                                    Spacer()
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                        Image(systemName: "chevron.right")
                                    }
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.92), in: Capsule())
                                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                                    Spacer()
                                }
                                .position(x: handleX, y: imgRect.midY)
                                .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    guard !bypass else { return }
                                    let f = Double((val.location.x - imgRect.minX) / max(1.0, imgRect.width))
                                    splitPosition = max(0.02, min(0.98, f))
                                }
                        )
                    }
                    .overlay(alignment: .topLeading) {
                        Text(
                            bypass
                                ? TroveL10n.t("lut.stage.bypass_active", fallback: "原图 Bypass")
                                : "A · \(lutAAsset?.title ?? lutATitle) (\(Int((intensityA * 100).rounded()))%)"
                        )
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .padding(10)
                    }
                    .overlay(alignment: .topTrailing) {
                        if !bypass {
                            Text("B · \(lutBAsset?.title ?? lutBTitle) (\(Int((intensityB * 100).rounded()))%)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                .padding(10)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
            )

            // Bottom Grading Controls: Interpolation + Camera Log Input + Intensities A/B + Bypass
            HStack(spacing: 10) {
                Picker("", selection: $interpMode) {
                    ForEach(LUTInterpolationMode.allCases) { m in
                        Text(m.shortLabel).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 118)
                .help(TroveL10n.t("lut.color.interp_help", fallback: "四面体 (Tetrahedral) 行业标准 3D LUT 精确插值 / 三线性插值"))

                Picker("", selection: $inputSpace) {
                    ForEach(LUTInputColorSpace.allCases) { sp in
                        Text(sp.shortLabel).tag(sp)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 106)
                .help(TroveL10n.t("lut.color.input_space_help", fallback: "输入色彩管理：支持标准 sRGB 及 S-Log3 / C-Log2 / Apple Log / V-Log 转换"))

                if inputSpace != .sRGB {
                    Picker("", selection: $logDirection) {
                        ForEach(LUTLogPipelineDirection.allCases) { dir in
                            Text(dir.label).tag(dir)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 132)
                }

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                HStack(spacing: 5) {
                    Text("A")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                    Slider(value: $intensityA, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 82)
                    Text("\(Int((intensityA * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }

                HStack(spacing: 5) {
                    Text("B")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                    Slider(value: $intensityB, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 82)
                    Text("\(Int((intensityB * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }

                Spacer(minLength: 4)

                Button {
                    bypass.toggle()
                } label: {
                    Text(
                        bypass
                            ? TroveL10n.t("lut.stage.bypass_active", fallback: "原图 Bypass")
                            : TroveL10n.t("lut.stage.bypass_idle", fallback: "对比原图")
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(bypass ? .orange : nil)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
        }
        .task(id: "\(lutAURL.path)|\(lutBURL.path)") {
            await loadBothLUTs()
        }
        .troveOnChange(of: vaultFilter) { _, _ in
            libraryPlates = []
            if showLibraryPlatePopover { loadLibraryPlates() }
        }
    }

    private var libraryPlatePickerPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(TroveL10n.t("compare.lut.library_plate_title", fallback: "选择库内底图（可一键记录 lut_reference）"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if isLoadingPlates { ProgressView().controlSize(.small) }
            }
            if libraryPlates.isEmpty {
                Text(TroveL10n.t("compare.lut.library_plate_empty", fallback: "当前库暂无可用的常规 2D 图片"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(libraryPlates) { plate in
                            let selected = (referenceAssetId == plate.id)
                            Button {
                                referencePath = plate.path
                                referenceAssetId = plate.id
                                referenceTitle = plate.title
                                didLinkReference = false
                                showLibraryPlatePopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "photo")
                                        .foregroundStyle(selected ? .green : .cyan)
                                    Text(plate.title)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func loadBothLUTs() async {
        isLoading = true
        loadError = nil
        didLinkReference = false
        let urlA = lutAURL
        let urlB = lutBURL
        let outcome: Result<(LUT3DAsset, LUT3DAsset), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let a = try LUT3DLoader.load(fromFileURL: urlA)
                let b = try LUT3DLoader.load(fromFileURL: urlB)
                return .success((a, b))
            } catch {
                return .failure(error)
            }
        }.value
        guard !Task.isCancelled else { return }
        switch outcome {
        case .success(let (a, b)):
            lutAAsset = a
            lutBAsset = b
            if let hint = LUTInputColorSpace.detectHint(from: "\(a.title) \(b.title) \(urlA.lastPathComponent) \(urlB.lastPathComponent)") {
                inputSpace = hint
            }
            isLoading = false
        case .failure(let err):
            lutAAsset = nil
            lutBAsset = nil
            loadError = err.localizedDescription
            isLoading = false
        }
    }

    private func pickLocalPlate() {
        TroveFilePanel.beginChooseFile(
            title: TroveL10n.t("lut.stage.panel_pick_ref", fallback: "选择 LUT 预览测试参考图"),
            allowedContentTypes: [.png, .jpeg, .tiff, .heic, .bmp, .webP, .image]
        ) { url in
            guard !ICloudPlatformService.isDataless(path: url.path) else {
                onToast(TroveL10n.t("icloud.dataless.stub_notice", fallback: "所选文件仅存储在 iCloud 云端，请先下载后再使用"), .warning)
                return
            }
            referencePath = url.path
            referenceAssetId = nil
            referenceTitle = url.lastPathComponent
            didLinkReference = false
        }
    }

    private func loadLibraryPlates() {
        guard let lib = libHandle else { return }
        isLoadingPlates = true
        let filter = vaultFilter
        Task.detached(priority: .userInitiated) {
            var out: [LibraryImageCandidate] = []
            let allowed: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "tif", "tiff"]
            if let q = lib.runQueryV2(q: filter.queryArg, sort: "mtime_desc") {
                let cap = min(q.total, 200)
                for pos in 0..<cap {
                    if out.count >= 24 { break }
                    guard let idx = q.itemIdx(at: pos),
                          let brief = lib.itemBrief(itemIdx: idx),
                          filter.isAllowed(brief: brief),
                          allowed.contains(brief.ext.lowercased()),
                          let path = lib.originalPath(itemIdx: idx),
                          !path.isEmpty,
                          !ICloudPlatformService.isDataless(path: path),
                          FileManager.default.fileExists(atPath: path)
                    else { continue }
                    let id = lib.itemId(itemIdx: idx) ?? brief.id
                    out.append(LibraryImageCandidate(
                        id: id,
                        itemIdx: idx,
                        title: brief.name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : brief.name,
                        path: path
                    ))
                }
            }
            let finalPlates = out
            await MainActor.run {
                libraryPlates = finalPlates
                isLoadingPlates = false
            }
        }
    }

    private func recordLUTReferenceLink() {
        guard isWritable else {
            onToast(readOnlyReason, .warning)
            return
        }
        guard let lib = libHandle, !lutAId.isEmpty else { return }
        isLinkingReference = true
        let targetRefId = referenceAssetId
        let aId = lutAId
        let bId = lutBId
        let splitVal = splitPosition
        let intA = intensityA
        let intB = intensityB
        let spaceStr = inputSpace.rawValue
        let interpStr = interpMode.rawValue
        let jDir = journalDir
        let targetQueue = writeQueue ?? DispatchQueue.global(qos: .userInitiated)

        targetQueue.async {
            var meta: [String: Any] = [
                "source": "dual_lut_compare",
                "split_position": splitVal,
                "intensity_a": intA,
                "intensity_b": intB,
                "input_color_space": spaceStr,
                "interpolation": interpStr,
            ]
            if let refId = targetRefId, !refId.isEmpty {
                meta["plate_asset_id"] = refId
            }
            let metaJSON: String = {
                guard let data = try? JSONSerialization.data(withJSONObject: meta, options: []),
                      let s = String(data: data, encoding: .utf8)
                else { return "{}" }
                return s
            }()

            var okCount = 0
            if let refId = targetRefId, !refId.isEmpty {
                if lib.runActionOK(
                    name: "asset.link",
                    params: ["src_id": aId, "dst_id": refId, "link_kind": "lut_reference", "meta_json": metaJSON],
                    journalDir: jDir
                ) != nil {
                    okCount += 1
                }
                if !bId.isEmpty && bId != aId && bId != refId {
                    if lib.runActionOK(
                        name: "asset.link",
                        params: ["src_id": bId, "dst_id": refId, "link_kind": "lut_reference", "meta_json": metaJSON],
                        journalDir: jDir
                    ) != nil {
                        okCount += 1
                    }
                }
            } else if !bId.isEmpty && bId != aId {
                if lib.runActionOK(
                    name: "asset.link",
                    params: ["src_id": aId, "dst_id": bId, "link_kind": "lut_reference", "meta_json": metaJSON],
                    journalDir: jDir
                ) != nil {
                    okCount += 1
                }
            }

            let linked = okCount > 0
            DispatchQueue.main.async {
                isLinkingReference = false
                if linked {
                    didLinkReference = true
                    onToast(TroveL10n.t("compare.lut.toast.link_success", fallback: "已记录 lut_reference 调色参考关联"), .success)
                } else {
                    onToast(TroveL10n.t("compare.lut.toast.link_failed", fallback: "记录 lut_reference 关联失败，请检查库写权限"), .error)
                }
            }
        }
    }
}

// MARK: - 2. Camelot / BPM / UCS v8.2 Harmonic Compatibility Matcher & Recommendation Strip

struct CamelotCode: Equatable, Hashable, Sendable {
    let number: Int   // 1...12
    let letter: String // "A" (minor) or "B" (major)

    var label: String { "\(number)\(letter)" }

    /// Parses either Camelot (`"8A"`, `"12B"`) or standard musical notation (`"Am"`, `"C major"`, `"F#m"`, `"Bb"`).
    static func parse(_ raw: String?) -> CamelotCode? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let upper = s.uppercased()

        // 1. Direct Camelot notation (e.g. "8A", "12B", "08A")
        if let last = upper.last, last == "A" || last == "B" {
            let numStr = String(upper.dropLast()).trimmingCharacters(in: .whitespaces)
            if let num = Int(numStr), (1...12).contains(num) {
                return CamelotCode(number: num, letter: String(last))
            }
        }

        // 2. Standard musical key notation -> Camelot wheel mapping
        let cleaned = upper
            .replacingOccurrences(of: "MINOR", with: "M")
            .replacingOccurrences(of: "MIN", with: "M")
            .replacingOccurrences(of: "MAJOR", with: "")
            .replacingOccurrences(of: "MAJ", with: "")
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "B")
            .replacingOccurrences(of: " ", with: "")

        let table: [String: (Int, String)] = [
            // Minor (A ring)
            "ABM": (1, "A"), "G#M": (1, "A"),
            "EBM": (2, "A"), "D#M": (2, "A"),
            "BBM": (3, "A"), "A#M": (3, "A"),
            "FM": (4, "A"),
            "CM": (5, "A"),
            "GM": (6, "A"),
            "DM": (7, "A"),
            "AM": (8, "A"),
            "EM": (9, "A"),
            "BM": (10, "A"),
            "F#M": (11, "A"), "GBM": (11, "A"),
            "C#M": (12, "A"), "DBM": (12, "A"),
            // Major (B ring)
            "B": (1, "B"), "CB": (1, "B"),
            "F#": (2, "B"), "GB": (2, "B"),
            "DB": (3, "B"), "C#": (3, "B"),
            "AB": (4, "B"), "G#": (4, "B"),
            "EB": (5, "B"), "D#": (5, "B"),
            "BB": (6, "B"), "A#": (6, "B"),
            "F": (7, "B"),
            "C": (8, "B"),
            "G": (9, "B"),
            "D": (10, "B"),
            "A": (11, "B"),
            "E": (12, "B"),
        ]
        if let hit = table[cleaned] {
            return CamelotCode(number: hit.0, letter: hit.1)
        }
        return nil
    }
}

struct HarmonicTrackMatch: Identifiable, Equatable, Sendable {
    let id: String
    let itemIdx: UInt32
    let title: String
    let path: String
    let bpm: Float?
    let bpmDeltaPercent: Float?
    let camelot: CamelotCode?
    let rawKey: String?
    let lufs: Double?
    let ucsCategory: String?
    let relationBadge: String
    let score: Double
}

enum CamelotHarmonicMatcher {
    static func camelotRelation(_ a: CamelotCode, _ b: CamelotCode) -> (score: Double, badge: String)? {
        if a == b {
            return (1.0, TroveL10n.t("audio.harmonic.same_key", fallback: "同调"))
        }
        if a.number == b.number && a.letter != b.letter {
            return (0.90, TroveL10n.t("audio.harmonic.relative_ring", fallback: "内外圈同调"))
        }
        if a.letter == b.letter {
            let diff = (b.number - a.number + 12) % 12
            if diff == 1 {
                return (0.92, "+1 \(b.label)")
            } else if diff == 11 {
                return (0.92, "-1 \(b.label)")
            }
        }
        return nil
    }

    static func bpmMatchDeltaPercent(_ baseBpm: Float, _ candBpm: Float) -> Float? {
        guard baseBpm > 20, candBpm > 20 else { return nil }
        let candidates = [candBpm, candBpm * 2.0, candBpm * 0.5]
        var bestPct: Float? = nil
        for c in candidates {
            let pct = ((c - baseBpm) / baseBpm) * 100.0
            if abs(pct) <= 6.0 {
                if bestPct == nil || abs(pct) < abs(bestPct!) {
                    bestPct = pct
                }
            }
        }
        return bestPct
    }

    static func ucsPrefix(_ ucs: String?) -> String? {
        guard let ucs else { return nil }
        let t = ucs.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !t.isEmpty else { return nil }
        return t.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " || $0 == "/" }).first.map(String.init)
    }

    nonisolated static func scanCompatibleTracksOffThread(
        lib: TroveLibraryHandle,
        currentItemId: String,
        currentBPM: Float?,
        currentKey: String?,
        currentUCS: String?,
        vaultFilter: StageVaultFilter = .none,
        limit: Int = 16
    ) -> [HarmonicTrackMatch] {
        let baseCamelot = CamelotCode.parse(currentKey)
        let baseUCSPrefix = ucsPrefix(currentUCS)
        guard currentBPM != nil || baseCamelot != nil || baseUCSPrefix != nil else { return [] }

        // Gather audio candidates across the library (bounded scan, zero disk audio decode, Private Vault excluded)
        let audioExts = ["wav", "aif", "aiff", "flac", "mp3", "m4a", "aac", "ogg", "opus"]
        var candidateIndices: [UInt32] = []
        var seenIdx = Set<UInt32>()

        for ext in audioExts {
            guard let q = lib.runQueryV2(q: vaultFilter.queryArg, ext: ext, sort: "mtime_desc") else { continue }
            let cap = min(q.total, 120)
            for pos in 0..<cap {
                if let idx = q.itemIdx(at: pos), seenIdx.insert(idx).inserted {
                    candidateIndices.append(idx)
                }
                if candidateIndices.count >= 480 { break }
            }
            if candidateIndices.count >= 480 { break }
        }
        guard !candidateIndices.isEmpty else { return [] }

        let metas = lib.itemsCardMetaSlab(itemIndices: candidateIndices, fieldsMask: CardMetaSlabMask.audioSummary)
        var matches: [HarmonicTrackMatch] = []

        for (offset, idx) in candidateIndices.enumerated() {
            guard offset < metas.count, let meta = metas[offset] else { continue }
            let id = lib.itemId(itemIdx: idx) ?? ""
            if !currentItemId.isEmpty && id == currentItemId { continue }

            let candCamelot = CamelotCode.parse(meta.audioKey)
            let bpmDelta: Float? = {
                guard let b = currentBPM, let c = meta.audioBpm else { return nil }
                return bpmMatchDeltaPercent(b, c)
            }()
            let keyRel: (score: Double, badge: String)? = {
                guard let a = baseCamelot, let b = candCamelot else { return nil }
                return camelotRelation(a, b)
            }()
            let candUCSPrefix = ucsPrefix(meta.audioUcs)
            let sameUCS = (baseUCSPrefix != nil && candUCSPrefix != nil && baseUCSPrefix == candUCSPrefix)

            // Require at least one harmonic/tempo/UCS match criterion
            var score = 0.0
            var badges: [String] = []
            if let rel = keyRel {
                score += rel.score * 1.6
                badges.append(rel.badge)
            }
            if let pct = bpmDelta {
                let closeness = max(0.0, 1.0 - Double(abs(pct)) / 6.0)
                score += 1.2 + closeness * 0.6
                badges.append(String(format: "%+.1f%% BPM", pct))
            }
            if sameUCS, let u = meta.audioUcs {
                score += 0.75
                badges.append("UCS \(u)")
            }
            // If both BPM and Key exist on current track, reject candidates that fail BOTH BPM ±6% and Camelot ±1/ring
            if currentBPM != nil && baseCamelot != nil && bpmDelta == nil && keyRel == nil && !sameUCS {
                continue
            }
            guard score > 0.5 else { continue }

            let brief = lib.itemBrief(itemIdx: idx)
            guard vaultFilter.isAllowed(brief: brief) else { continue }

            guard let path = lib.originalPath(itemIdx: idx),
                  !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { continue }

            let title = brief?.name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            matches.append(HarmonicTrackMatch(
                id: id.isEmpty ? path : id,
                itemIdx: idx,
                title: title,
                path: path,
                bpm: meta.audioBpm,
                bpmDeltaPercent: bpmDelta,
                camelot: candCamelot,
                rawKey: meta.audioKey,
                lufs: meta.audioLufs,
                ucsCategory: meta.audioUcs,
                relationBadge: badges.joined(separator: " · "),
                score: score
            ))
        }

        matches.sort { a, b in
            if abs(a.score - b.score) > 0.001 { return a.score > b.score }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        return Array(matches.prefix(limit))
    }
}

struct HarmonicCompatibilityStripView: View {
    let libHandle: TroveLibraryHandle?
    let currentItemId: String
    let currentBPM: Float?
    let currentKey: String?
    let currentUCS: String?
    var vaultFilter: StageVaultFilter = .none
    let actionLabel: String
    let onSelectTrack: (HarmonicTrackMatch) -> Void

    @ViewState private var matches: [HarmonicTrackMatch] = []
    @ViewState private var isScanning: Bool = false

    private var currentCamelot: CamelotCode? { CamelotCode.parse(currentKey) }

    private var scanKey: String {
        "\(currentItemId)|\(currentBPM.map { String(format: "%.1f", $0) } ?? "")|\(currentKey ?? "")|\(currentUCS ?? "")|\(vaultFilter.exclusionQuery)|\(vaultFilter.hiddenFolderIds.count)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    TroveL10n.t("audio.harmonic.strip_title", fallback: "谐波兼容推荐 (BPM ±6% · Camelot ±1 / 内外圈 · UCS)"),
                    systemImage: "waveform.path.ecg"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

                if let bpm = currentBPM, bpm > 0 {
                    Text(String(format: "%.0f BPM", bpm))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
                if let cam = currentCamelot {
                    Text(cam.label)
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.16), in: Capsule())
                }
                if let ucs = currentUCS, !ucs.isEmpty {
                    Text(ucs)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.mint.opacity(0.14), in: Capsule())
                }
                Spacer()
                if isScanning {
                    ProgressView().controlSize(.mini)
                }
            }

            if matches.isEmpty {
                Text(
                    (currentBPM == nil && currentCamelot == nil && (currentUCS ?? "").isEmpty)
                        ? TroveL10n.t("audio.harmonic.no_meta", fallback: "当前音频缺少 BPM / Camelot 调性 / UCS 标签，完成声学扫描后将自动推荐兼容曲目")
                        : TroveL10n.t("audio.harmonic.empty", fallback: "当前库中未找到 BPM ±6% 或 Camelot ±1 / 同调兼容音频")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(matches) { m in
                            Button {
                                onSelectTrack(m)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Text(m.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(actionLabel)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    HStack(spacing: 5) {
                                        if let cam = m.camelot {
                                            Text(cam.label)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(.purple)
                                        }
                                        if let bpm = m.bpm {
                                            Text(String(format: "%.0f BPM", bpm))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.cyan)
                                        }
                                        if let lufs = m.lufs {
                                            Text(String(format: "%.1f LUFS", lufs))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.orange)
                                        }
                                        Text(m.relationBadge)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minWidth: 184, maxWidth: 240, alignment: .leading)
                                .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
        .task(id: scanKey) {
            guard let lib = libHandle else {
                matches = []
                return
            }
            isScanning = true
            let id = currentItemId
            let bpm = currentBPM
            let key = currentKey
            let ucs = currentUCS
            let filter = vaultFilter
            let found = await Task.detached(priority: .utility) {
                CamelotHarmonicMatcher.scanCompatibleTracksOffThread(
                    lib: lib,
                    currentItemId: id,
                    currentBPM: bpm,
                    currentKey: key,
                    currentUCS: ucs,
                    vaultFilter: filter
                )
            }.value
            guard !Task.isCancelled else { return }
            matches = found
            isScanning = false
        }
    }
}

// MARK: - 3. Equal-Loudness (LUFS Auto-Compensated) Audio A/B Instant Switcher

@MainActor
final class EqualLoudnessAudioABController: ObservableObject {
    enum Deck: String, CaseIterable, Identifiable {
        case a = "A"
        case b = "B"
        var id: String { rawValue }
    }

    @Published var activeDeck: Deck = .a {
        didSet { applyMixerGains() }
    }
    @Published var equalLoudnessEnabled: Bool = true {
        didSet { applyMixerGains() }
    }
    @Published var isPlaying: Bool = false
    @Published var isLooping: Bool = true
    @Published var currentTime: Double = 0.0
    @Published var durationA: Double = 0.0
    @Published var durationB: Double = 0.0
    @Published var lufsA: Double? = nil
    @Published var lufsB: Double? = nil
    @Published var peaksA: [UInt8] = []
    @Published var peaksB: [UInt8] = []
    @Published var loadError: String? = nil

    private let engine = AVAudioEngine()
    private let playerA = AVAudioPlayerNode()
    private let playerB = AVAudioPlayerNode()
    private let mixerA = AVAudioMixerNode()
    private let mixerB = AVAudioMixerNode()
    private var graphBuilt = false

    private var fileA: AVAudioFile? = nil
    private var fileB: AVAudioFile? = nil
    private var playStartOffset: Double = 0.0
    private var playStartWallTime: CFAbsoluteTime = 0.0
    private var clockTimer: Timer? = nil
    private var loadTask: Task<Void, Never>? = nil

    var sharedDuration: Double { max(durationA, durationB) }

    /// Compensation in dB applied to Deck A & B when `equalLoudnessEnabled == true`.
    /// Attenuates the louder deck to match `min(lufsA, lufsB)` so zero digital clipping ever occurs.
    var gainCompensationDB: (a: Double, b: Double) {
        guard equalLoudnessEnabled, let la = lufsA, let lb = lufsB, la.isFinite, lb.isFinite else {
            return (0.0, 0.0)
        }
        let target = min(la, lb)
        let dbA = max(-24.0, min(12.0, target - la))
        let dbB = max(-24.0, min(12.0, target - lb))
        return (dbA, dbB)
    }

    private func ensureGraphBuilt() {
        guard !graphBuilt else { return }
        engine.attach(playerA)
        engine.attach(playerB)
        engine.attach(mixerA)
        engine.attach(mixerB)
        engine.connect(mixerA, to: engine.mainMixerNode, format: nil)
        engine.connect(mixerB, to: engine.mainMixerNode, format: nil)
        graphBuilt = true
    }

    func loadPair(
        urlA: URL, assetIdA: String, initialLufsA: Double?,
        urlB: URL, assetIdB: String, initialLufsB: Double?
    ) {
        teardownPlaybackOnly()
        loadTask?.cancel()
        loadError = nil
        lufsA = initialLufsA
        lufsB = initialLufsB
        peaksA = []
        peaksB = []

        struct OpenedAudioPair: @unchecked Sendable {
            let fileA: AVAudioFile?
            let fileB: AVAudioFile?
            let error: String?
        }

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let sumA = AudioWaveformStore.shared.analyze(assetId: assetIdA, filePath: urlA.path, barCount: 144)
            async let sumB = AudioWaveformStore.shared.analyze(assetId: assetIdB, filePath: urlB.path, barCount: 144)
            let files = await Task.detached(priority: .userInitiated) {
                let fa = try? AVAudioFile(forReading: urlA)
                let fb = try? AVAudioFile(forReading: urlB)
                var err: String? = nil
                if fa == nil { err = TroveL10n.t("compare.audio.err_a", fallback: "无法打开音频 A 进行同步对比") }
                else if fb == nil { err = TroveL10n.t("compare.audio.err_b", fallback: "无法打开音频 B 进行同步对比") }
                return OpenedAudioPair(fileA: fa, fileB: fb, error: err)
            }.value
            let (sA, sB) = await (sumA, sumB)
            guard !Task.isCancelled else { return }

            self.fileA = files.fileA
            self.fileB = files.fileB
            self.loadError = files.error

            if let fa = files.fileA {
                self.durationA = Double(fa.length) / max(1.0, fa.processingFormat.sampleRate)
            } else {
                self.durationA = sA?.durationSec ?? 0
            }
            if let fb = files.fileB {
                self.durationB = Double(fb.length) / max(1.0, fb.processingFormat.sampleRate)
            } else {
                self.durationB = sB?.durationSec ?? 0
            }
            if let sA {
                self.peaksA = sA.peaks
                if self.lufsA == nil && sA.approxLUFS.isFinite { self.lufsA = sA.approxLUFS }
            }
            if let sB {
                self.peaksB = sB.peaks
                if self.lufsB == nil && sB.approxLUFS.isFinite { self.lufsB = sB.approxLUFS }
            }
            self.currentTime = 0
            self.playStartOffset = 0
            self.applyMixerGains()
        }
    }

    func toggleDeck() {
        activeDeck = (activeDeck == .a) ? .b : .a
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play(from: currentTime)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0.0, min(max(0.0, sharedDuration - 0.02), seconds))
        currentTime = clamped
        playStartOffset = clamped
        if isPlaying {
            play(from: clamped)
        }
    }

    func play(from seconds: Double) {
        guard let fa = fileA, let fb = fileB else { return }
        ensureGraphBuilt()
        AmbientAudioEngine.shared.pause()

        playerA.stop()
        playerB.stop()

        engine.disconnectNodeOutput(playerA)
        engine.disconnectNodeOutput(playerB)
        engine.connect(playerA, to: mixerA, format: fa.processingFormat)
        engine.connect(playerB, to: mixerB, format: fb.processingFormat)

        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                loadError = error.localizedDescription
                return
            }
        }

        let startSec = max(0.0, min(max(0.0, sharedDuration - 0.02), seconds))
        scheduleSegment(player: playerA, file: fa, startSec: startSec)
        scheduleSegment(player: playerB, file: fb, startSec: startSec)

        applyMixerGains()
        // Synchronize both player nodes to the exact same future hardware host time for 0-drift A/B cut
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let leadNs: UInt64 = 50_000_000 // 50ms lead (exact across arm64 24 MHz and x86_64 1 GHz timebases)
        let leadTicks = (leadNs * UInt64(tb.denom)) / max(1, UInt64(tb.numer))
        let startTime = AVAudioTime(hostTime: mach_absolute_time() + leadTicks)
        playerA.play(at: startTime)
        playerB.play(at: startTime)

        playStartOffset = startSec
        playStartWallTime = CFAbsoluteTimeGetCurrent()
        currentTime = startSec
        isPlaying = true
        startClock()
    }

    private func scheduleSegment(player: AVAudioPlayerNode, file: AVAudioFile, startSec: Double) {
        let sr = max(1.0, file.processingFormat.sampleRate)
        let startFrame = AVAudioFramePosition(startSec * sr)
        guard startFrame < file.length else { return }
        let remaining = AVAudioFrameCount(max(0, file.length - startFrame))
        guard remaining > 0 else { return }
        player.scheduleSegment(file, startingFrame: startFrame, frameCount: remaining, at: nil, completionHandler: nil)
    }

    func pause() {
        playerA.pause()
        playerB.pause()
        isPlaying = false
        stopClock()
    }

    private func applyMixerGains() {
        let comp = gainCompensationDB
        let linA = Float(pow(10.0, comp.a / 20.0))
        let linB = Float(pow(10.0, comp.b / 20.0))
        mixerA.outputVolume = (activeDeck == .a) ? linA : 0.0
        mixerB.outputVolume = (activeDeck == .b) ? linB : 0.0
    }

    private func startClock() {
        stopClock()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let elapsed = CFAbsoluteTimeGetCurrent() - self.playStartWallTime
                let t = self.playStartOffset + elapsed
                let dur = self.sharedDuration
                if dur > 0.05 && t >= dur {
                    if self.isLooping {
                        self.play(from: 0.0)
                    } else {
                        self.currentTime = dur
                        self.pause()
                    }
                } else {
                    self.currentTime = t
                }
            }
        }
    }

    private func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    private func teardownPlaybackOnly() {
        stopClock()
        playerA.stop()
        playerB.stop()
        if engine.isRunning { engine.stop() }
        isPlaying = false
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        teardownPlaybackOnly()
        fileA = nil
        fileB = nil
    }
}

extension Notification.Name {
    static let troveAudioABTogglePlay = Notification.Name("trove.audioAB.togglePlay")
    static let troveAudioABToggleDeck = Notification.Name("trove.audioAB.toggleDeck")
}

struct AudioABCompareStageView: View {
    struct AudioTrackSpec: Equatable {
        let itemIdx: UInt32
        let itemId: String
        let title: String
        let url: URL
        let bpm: Float?
        let key: String?
        let lufs: Double?
        let ucs: String?
    }

    let trackA: AudioTrackSpec
    let trackB: AudioTrackSpec
    let libHandle: TroveLibraryHandle?
    var vaultFilter: StageVaultFilter = .none
    let onSwapTracks: () -> Void
    let onReplaceTrackB: (HarmonicTrackMatch) -> Void

    @StateObject private var ab = EqualLoudnessAudioABController()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 12) {
            // Instant A/B Switcher & Equal-Loudness Header
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    deckCutButton(.a, title: "A", subtitle: trackA.title, accent: Color.accentColor)
                    deckCutButton(.b, title: "B", subtitle: trackB.title, accent: Color.orange)
                }
                .padding(3)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Divider().frame(height: 18).overlay(TroveGlassTokens.stageDivider)

                Toggle(isOn: $ab.equalLoudnessEnabled) {
                    Label(
                        TroveL10n.t("compare.audio.lufs_match", fallback: "等响度自动补偿 (LUFS)"),
                        systemImage: "dial.high.fill"
                    )
                    .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                let comp = ab.gainCompensationDB
                if ab.equalLoudnessEnabled && (abs(comp.a) > 0.05 || abs(comp.b) > 0.05) {
                    Text(String(format: "A %+.1f dB · B %+.1f dB", comp.a, comp.b))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.mint.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 6)

                Button {
                    ab.togglePlayPause()
                } label: {
                    Label(
                        ab.isPlaying
                            ? TroveL10n.t("video.transport.pause", fallback: "暂停")
                            : TroveL10n.t("video.transport.play", fallback: "同步播放"),
                        systemImage: ab.isPlaying ? "pause.fill" : "play.fill"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    ab.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .foregroundStyle(ab.isLooping ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    onSwapTracks()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("compare.audio.swap_help", fallback: "交换 A / B 音轨"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            if let err = ab.loadError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }

            // Dual Synchronized Deck Waveform Cards
            VStack(spacing: 10) {
                deckWaveformCard(
                    deck: .a,
                    spec: trackA,
                    peaks: ab.peaksA,
                    lufs: ab.lufsA,
                    gainDB: ab.gainCompensationDB.a,
                    duration: ab.durationA,
                    accent: Color.accentColor
                )
                deckWaveformCard(
                    deck: .b,
                    spec: trackB,
                    peaks: ab.peaksB,
                    lufs: ab.lufsB,
                    gainDB: ab.gainCompensationDB.b,
                    duration: ab.durationB,
                    accent: Color.orange
                )
            }
            .frame(maxHeight: .infinity)

            // Harmonic Compatibility Recommendation Strip (click to audition into Deck B!)
            HarmonicCompatibilityStripView(
                libHandle: libHandle,
                currentItemId: trackA.itemId,
                currentBPM: trackA.bpm,
                currentKey: trackA.key,
                currentUCS: trackA.ucs,
                vaultFilter: vaultFilter,
                actionLabel: TroveL10n.t("compare.audio.load_to_b", fallback: "载入 B 轨"),
                onSelectTrack: { match in
                    onReplaceTrackB(match)
                }
            )
        }
        .onAppear {
            reloadABDecks()
        }
        .troveOnChange(of: trackA) { _, _ in reloadABDecks() }
        .troveOnChange(of: trackB) { _, _ in reloadABDecks() }
        .onDisappear {
            ab.teardown()
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveAudioABTogglePlay)) { _ in
            ab.togglePlayPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveAudioABToggleDeck)) { _ in
            ab.toggleDeck()
        }
        .troveOnKeyPress(.space) {
            ab.togglePlayPause()
            return .handled
        }
        .troveOnKeyPress(.tab) {
            ab.toggleDeck()
            return .handled
        }
    }

    private func reloadABDecks() {
        ab.loadPair(
            urlA: trackA.url, assetIdA: trackA.itemId, initialLufsA: trackA.lufs,
            urlB: trackB.url, assetIdB: trackB.itemId, initialLufsB: trackB.lufs
        )
    }

    private func deckCutButton(_ deck: EqualLoudnessAudioABController.Deck, title: String, subtitle: String, accent: Color) -> some View {
        let active = (ab.activeDeck == deck)
        return Button {
            ab.activeDeck = deck
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(.bold))
                Text(subtitle)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
            }
            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? accent : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func deckWaveformCard(
        deck: EqualLoudnessAudioABController.Deck,
        spec: AudioTrackSpec,
        peaks: [UInt8],
        lufs: Double?,
        gainDB: Double,
        duration: Double,
        accent: Color
    ) -> some View {
        let active = (ab.activeDeck == deck)
        let frac = ab.sharedDuration > 0.05 ? max(0.0, min(1.0, ab.currentTime / ab.sharedDuration)) : 0.0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    ab.activeDeck = deck
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(active ? accent : Color.secondary.opacity(0.35))
                            .frame(width: 8, height: 8)
                        Text(deck == .a ? "DECK A" : "DECK B")
                            .font(.caption2.monospaced().weight(.bold))
                            .foregroundStyle(active ? accent : Color.secondary)
                    }
                }
                .buttonStyle(.plain)

                Text(spec.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                if let bpm = spec.bpm, bpm > 0 {
                    Text(String(format: "%.0f BPM", bpm))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
                if let key = spec.key, !key.isEmpty {
                    let camLabel = CamelotCode.parse(key)?.label ?? key
                    Text(camLabel)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.15), in: Capsule())
                }
                if let lufs, lufs.isFinite {
                    Text(String(format: "%.1f LUFS", lufs))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
                if ab.equalLoudnessEnabled && abs(gainDB) > 0.05 {
                    Text(String(format: "%+.1f dB", gainDB))
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.mint.opacity(0.16), in: Capsule())
                }
                if let ucs = spec.ucs, !ucs.isEmpty {
                    Text(ucs)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text(TroveFormat.duration(duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                Canvas { ctx, size in
                    let bars = peaks.isEmpty ? Array(repeating: UInt8(36), count: 96) : peaks
                    let count = max(1, bars.count)
                    let step = size.width / CGFloat(count)
                    let barW = max(1.5, step * 0.68)
                    let midY = size.height * 0.5
                    let playX = size.width * CGFloat(frac)

                    for i in 0..<count {
                        let norm = max(0.06, CGFloat(bars[i]) / 255.0)
                        let h = norm * (size.height - 8)
                        let x = CGFloat(i) * step
                        let rect = CGRect(x: x, y: midY - h * 0.5, width: barW, height: h)
                        let played = (x + barW * 0.5) <= playX
                        let fill: Color = played
                            ? (active ? accent : accent.opacity(0.45))
                            : (active ? Color.primary.opacity(0.30) : Color.primary.opacity(0.14))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: barW * 0.4), with: .color(fill))
                    }

                    // Playhead line
                    let headRect = CGRect(x: max(0, min(size.width - 2, playX - 1)), y: 0, width: 2, height: size.height)
                    ctx.fill(Path(headRect), with: .color(active ? Color.white : Color.white.opacity(0.45)))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let f = max(0.0, min(1.0, Double(val.location.x / max(1, geo.size.width))))
                            ab.seek(to: f * ab.sharedDuration)
                        }
                )
            }
            .frame(minHeight: 74, maxHeight: 112)
            .padding(6)
            .background(Color.black.opacity(colorScheme == .dark ? 0.30 : 0.05), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(12)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(active ? accent.opacity(0.85) : Color.clear, lineWidth: 1.5)
        )
    }
}

// MARK: - 4. Dual-Font Heading / Body Pairing Workbench

struct DualFontPairingStageView: View {
    enum TypographicScalePreset: String, CaseIterable, Identifiable {
        case minorThird = "1.25×"
        case augmentedFourth = "1.414×"
        case goldenRatio = "1.618×"

        var id: String { rawValue }
        var ratio: Double {
            switch self {
            case .minorThird: return 1.25
            case .augmentedFourth: return 1.414
            case .goldenRatio: return 1.618
            }
        }
    }

    let headingURL: URL
    let headingTitle: String
    let bodyURL: URL
    let bodyTitle: String
    let onSwapFonts: (() -> Void)?
    let onToast: (String, ToastSeverity) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var headingFaces: [FontFaceDescriptorInfo] = []
    @ViewState private var bodyFaces: [FontFaceDescriptorInfo] = []
    @ViewState private var selectedHeadingFaceId: Int = 0
    @ViewState private var selectedBodyFaceId: Int = 0
    @ViewState private var headingVariations: [Int: Double] = [:]
    @ViewState private var bodyVariations: [Int: Double] = [:]

    @ViewState private var headingSize: Double = 36.0
    @ViewState private var bodySize: Double = 16.0
    @ViewState private var bodyLineHeight: Double = 1.60
    @ViewState private var headingTracking: Double = -0.4
    @ViewState private var bodyTracking: Double = 0.0
    @ViewState private var isLightPaper: Bool = true
    @ViewState private var headingSample: String = TroveL10n.t(
        "font.pairing.default_heading",
        fallback: "字体的秩序与呼吸 · Designing Typographic Hierarchy"
    )
    @ViewState private var bodySample: String = TroveL10n.t(
        "font.pairing.default_body",
        fallback: "优秀的标题与正文配对，在对比与统一之间建立清晰的信息节奏。Good typography pairs expressive display contrast with calm, effortless body legibility across Chinese and Latin scripts — 0123456789."
    )
    @ViewState private var isLoading: Bool = true

    private var activeHeadingFace: FontFaceDescriptorInfo? {
        headingFaces.first(where: { $0.id == selectedHeadingFaceId }) ?? headingFaces.first
    }

    private var activeBodyFace: FontFaceDescriptorInfo? {
        bodyFaces.first(where: { $0.id == selectedBodyFaceId }) ?? bodyFaces.first
    }

    var body: some View {
        VStack(spacing: 10) {
            // Controls Bar
            HStack(spacing: 10) {
                // Heading face picker
                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.pairing.heading_tag", fallback: "标题 H1"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())

                    if headingFaces.count > 1 {
                        Picker("", selection: $selectedHeadingFaceId) {
                            ForEach(headingFaces) { face in
                                Text("\(face.familyName) \(face.styleName)").tag(face.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                    } else {
                        Text(activeHeadingFace?.displayName ?? headingTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }

                if let onSwapFonts {
                    Button {
                        onSwapFonts()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(TroveL10n.t("font.pairing.swap_help", fallback: "交换标题与正文字体"))
                }

                // Body face picker
                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.pairing.body_tag", fallback: "正文 Body"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.mint, in: Capsule())

                    if bodyFaces.count > 1 {
                        Picker("", selection: $selectedBodyFaceId) {
                            ForEach(bodyFaces) { face in
                                Text("\(face.familyName) \(face.styleName)").tag(face.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                    } else {
                        Text(activeBodyFace?.displayName ?? bodyTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                // Scale Ratio Presets
                HStack(spacing: 4) {
                    ForEach(TypographicScalePreset.allCases) { preset in
                        Button(preset.rawValue) {
                            headingSize = min(76, max(20, (bodySize * preset.ratio * 1.4).rounded()))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                Button {
                    isLightPaper.toggle()
                } label: {
                    Image(systemName: isLightPaper ? "moon.fill" : "sun.max.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("font.stage.toggle_canvas", fallback: "切换深浅纸面"))

                Button {
                    copyPairingCSS()
                } label: {
                    Label(TroveL10n.t("font.pairing.copy_css", fallback: "复制配对 CSS"), systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Size / LineHeight / Tracking / Variable Axes Controls
            VStack(spacing: 8) {
                HStack(spacing: 14) {
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.h_size", fallback: "标题 %.0fpt", headingSize))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 66, alignment: .leading)
                        Slider(value: $headingSize, in: 20...76, step: 1)
                            .controlSize(.mini)
                            .frame(width: 96)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.b_size", fallback: "正文 %.0fpt", bodySize))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 66, alignment: .leading)
                        Slider(value: $bodySize, in: 11...26, step: 0.5)
                            .controlSize(.mini)
                            .frame(width: 86)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.line_height", fallback: "行距 %.2f", bodyLineHeight))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 62, alignment: .leading)
                        Slider(value: $bodyLineHeight, in: 1.15...2.2, step: 0.05)
                            .controlSize(.mini)
                            .frame(width: 82)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.tracking", fallback: "字距 %+.1f", bodyTracking))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 64, alignment: .leading)
                        Slider(value: $bodyTracking, in: -1.5...4.0, step: 0.1)
                            .controlSize(.mini)
                            .frame(width: 72)
                    }
                    Spacer()
                }

                // Per-font variable axes (if either font is a Variable Font)
                if let hFace = activeHeadingFace, !hFace.variationAxes.isEmpty {
                    variableAxisRow(
                        label: "H1",
                        tint: Color.accentColor,
                        axes: hFace.variationAxes,
                        values: $headingVariations
                    )
                }
                if let bFace = activeBodyFace, !bFace.variationAxes.isEmpty {
                    variableAxisRow(
                        label: "Body",
                        tint: Color.mint,
                        axes: bFace.variationAxes,
                        values: $bodyVariations
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Live Editorial Pairing Specimen Canvas
            let bgColor: Color = isLightPaper
                ? Color(red: 0.975, green: 0.97, blue: 0.955)
                : Color(red: 0.095, green: 0.10, blue: 0.115)
            let primaryInk: Color = isLightPaper ? Color(white: 0.10) : Color(white: 0.95)
            let secondaryInk: Color = isLightPaper ? Color(white: 0.36) : Color(white: 0.68)

            Group {
                if isLoading {
                    ProgressView(TroveL10n.t("font.stage.loading", fallback: "正在解析字体家族与 OpenType 字形…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            // Editable inline specimen bar
                            HStack(spacing: 8) {
                                TextField(TroveL10n.t("font.pairing.edit_heading", fallback: "标题试排文本…"), text: $headingSample)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                TextField(TroveL10n.t("font.pairing.edit_body", fallback: "正文试排文本…"), text: $bodySample)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                            }

                            VStack(alignment: .leading, spacing: 14) {
                                // Eyebrow kicker
                                Text(
                                    "\(activeHeadingFace?.familyName ?? headingTitle)  ×  \(activeBodyFace?.familyName ?? bodyTitle)  ·  \(String(format: "%.0f / %.0f pt (%.2f×)", headingSize, bodySize, headingSize / max(1, bodySize)))"
                                )
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(secondaryInk)

                                // Display Heading (H1)
                                if let hFace = activeHeadingFace {
                                    let hFont = LightboxFontInspector.makeNSFont(
                                        from: hFace.descriptor,
                                        size: CGFloat(headingSize),
                                        variations: headingVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    Text(headingSample)
                                        .font(Font(hFont))
                                        .tracking(headingTracking)
                                        .foregroundStyle(primaryInk)
                                        .fixedSize(horizontal: false, vertical: true)

                                    // Subhead (H2 at 62% of H1)
                                    let h2Font = LightboxFontInspector.makeNSFont(
                                        from: hFace.descriptor,
                                        size: CGFloat(max(16, headingSize * 0.60)),
                                        variations: headingVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    Text(TroveL10n.t("font.pairing.subhead_sample", fallback: "01. 视觉层级与字重节奏 — Scale, Contrast & Rhythm"))
                                        .font(Font(h2Font))
                                        .foregroundStyle(primaryInk.opacity(0.86))
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                Divider()
                                    .overlay(primaryInk.opacity(0.14))

                                // Body Paragraph
                                if let bFace = activeBodyFace {
                                    let bFont = LightboxFontInspector.makeNSFont(
                                        from: bFace.descriptor,
                                        size: CGFloat(bodySize),
                                        variations: bodyVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    let lineSpacing = max(0, CGFloat(bodySize * (bodyLineHeight - 1.0)))
                                    Text(bodySample)
                                        .font(Font(bFont))
                                        .tracking(bodyTracking)
                                        .lineSpacing(lineSpacing)
                                        .foregroundStyle(primaryInk.opacity(0.92))
                                        .fixedSize(horizontal: false, vertical: true)

                                    // Caption / Numeric specimen in Body font
                                    let capFont = LightboxFontInspector.makeNSFont(
                                        from: bFace.descriptor,
                                        size: CGFloat(max(11, bodySize * 0.82)),
                                        variations: bodyVariations,
                                        enabledFeatures: ["liga", "tnum"]
                                    )
                                    Text("FIG. 01 — 2026-12-06 · 1440×900 · Display P3 · 0123456789 · AaBbCcDdEeFfGg")
                                        .font(Font(capFont))
                                        .tracking(bodyTracking + 0.3)
                                        .foregroundStyle(secondaryInk)
                                }
                            }
                            .padding(28)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(bgColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(primaryInk.opacity(0.10), lineWidth: 0.75)
                            )
                        }
                        .padding(8)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            isLightPaper = (colorScheme == .light)
        }
        .task(id: "\(headingURL.path)|\(bodyURL.path)") {
            await loadBothFontFiles()
        }
    }

    private func variableAxisRow(
        label: String,
        tint: Color,
        axes: [FontVariationAxisInfo],
        values: Binding<[Int: Double]>
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(tint)
                ForEach(axes) { axis in
                    HStack(spacing: 5) {
                        Text("\(axis.name) (\(axis.tag))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { values.wrappedValue[axis.id] ?? axis.defaultValue },
                                set: { values.wrappedValue[axis.id] = $0 }
                            ),
                            in: axis.minValue...axis.maxValue
                        )
                        .controlSize(.mini)
                        .frame(width: 84)
                        Text(String(format: "%.0f", values.wrappedValue[axis.id] ?? axis.defaultValue))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 32, alignment: .trailing)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
            }
        }
    }

    private func loadBothFontFiles() async {
        isLoading = true
        let hURL = headingURL
        let bURL = bodyURL
        let result: ([FontFaceDescriptorInfo], [FontFaceDescriptorInfo]) = await Task.detached(priority: .userInitiated) {
            let hf = LightboxFontInspector.inspect(url: hURL)?.faces ?? []
            let bf = LightboxFontInspector.inspect(url: bURL)?.faces ?? []
            return (hf, bf)
        }.value
        guard !Task.isCancelled else { return }
        headingFaces = result.0
        bodyFaces = result.1
        selectedHeadingFaceId = result.0.first?.id ?? 0
        selectedBodyFaceId = result.1.first?.id ?? 0
        headingVariations = Dictionary(uniqueKeysWithValues: (result.0.first?.variationAxes ?? []).map { ($0.id, $0.defaultValue) })
        bodyVariations = Dictionary(uniqueKeysWithValues: (result.1.first?.variationAxes ?? []).map { ($0.id, $0.defaultValue) })
        isLoading = false
    }

    private func copyPairingCSS() {
        let hName = activeHeadingFace?.familyName ?? headingTitle
        let bName = activeBodyFace?.familyName ?? bodyTitle
        let css = """
        :root {
          --font-heading: "\(hName)", sans-serif;
          --font-body: "\(bName)", sans-serif;
          --size-h1: \(Int(headingSize.rounded()))px;
          --size-body: \(String(format: "%.1f", bodySize))px;
          --line-height-body: \(String(format: "%.2f", bodyLineHeight));
          --tracking-body: \(String(format: "%.2f", bodyTracking))px;
        }
        h1 { font-family: var(--font-heading); font-size: var(--size-h1); letter-spacing: \(String(format: "%.2f", headingTracking))px; }
        body { font-family: var(--font-body); font-size: var(--size-body); line-height: var(--line-height-body); letter-spacing: var(--tracking-body); }
        """
        TrovePasteboard.copy(
            css,
            onToast: onToast,
            toastMessage: TroveL10n.t("font.pairing.toast.copied_css", fallback: "已复制双字体配对 CSS 到剪贴板")
        )
    }
}

// MARK: - 5. Dual-3D Model Synchronized Camera Look-Dev Compare Stage

struct Dual3DModelCompareStageView: View {
    let modelAURL: URL
    let modelATitle: String
    let modelBURL: URL
    let modelBTitle: String
    let libHandle: TroveLibraryHandle?
    var vaultFilter: StageVaultFilter = .none
    let onSwapModels: () -> Void
    let onToast: (String, ToastSeverity) -> Void

    @ObservedObject private var stageEnv = SpatialStageEnvironment.shared
    @StateObject private var cameraSync = SpatialSyncedCameraCoordinator()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var shadingMode: Model3DShadingMode = .shaded
    @ViewState private var autoRotate: Bool = false
    @ViewState private var isAnimPlaying: Bool = true
    @ViewState private var resetToken: Int = 0
    @ViewState private var loadStateA: Spatial3DLoadState = .loading
    @ViewState private var loadStateB: Spatial3DLoadState = .loading

    @ViewState private var showLookDevPopover: Bool = false
    @ViewState private var isLoadingLookDev: Bool = false
    @ViewState private var pbrCandidates: [Spatial3DMaterialStageView.LibraryLookDevCandidate] = []
    @ViewState private var hdriCandidates: [Spatial3DMaterialStageView.LibraryLookDevCandidate] = []

    var body: some View {
        VStack(spacing: 10) {
            // Look-Dev & Synced Camera Control Strip
            HStack(spacing: 10) {
                Picker("", selection: $shadingMode) {
                    ForEach(Model3DShadingMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 224)

                Toggle(isOn: $cameraSync.syncEnabled) {
                    Label(TroveL10n.t("compare.3d.sync_camera", fallback: "同步相机"), systemImage: "camera.viewfinder")
                        .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    resetToken += 1
                } label: {
                    Label(TroveL10n.t("spatial.3d.reset_view", fallback: "复位视角"), systemImage: "arrow.counterclockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    autoRotate.toggle()
                } label: {
                    Label(TroveL10n.t("spatial.3d.turntable", fallback: "自动旋转"), systemImage: "rotate.3d")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(autoRotate ? .accentColor : nil)
                .controlSize(.small)

                Button {
                    isAnimPlaying.toggle()
                } label: {
                    Image(systemName: isAnimPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 4)

                Button {
                    showLookDevPopover.toggle()
                    if showLookDevPopover { loadLookDevLibrary() }
                } label: {
                    Label(
                        TroveL10n.t("spatial.lookdev.button", fallback: "Look-Dev 材质/光"),
                        systemImage: "sparkles.rectangle.stack"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint((stageEnv.activePBRTryOn != nil || stageEnv.activeHDRIPath != nil) ? .cyan : nil)
                .controlSize(.small)
                .popover(isPresented: $showLookDevPopover, arrowEdge: .bottom) {
                    dualLookDevPopover
                }

                Button {
                    onSwapModels()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Side-by-side Synced 3D Viewports
            HStack(spacing: 12) {
                modelPane(
                    badge: "A",
                    badgeColor: Color.accentColor,
                    title: modelATitle,
                    url: modelAURL,
                    peerID: "compare_3d_A",
                    loadState: loadStateA,
                    onStateChange: { loadStateA = $0 }
                )
                modelPane(
                    badge: "B",
                    badgeColor: Color.orange,
                    title: modelBTitle,
                    url: modelBURL,
                    peerID: "compare_3d_B",
                    loadState: loadStateB,
                    onStateChange: { loadStateB = $0 }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 3D Geometry Stats Diff Bar
            if case .loaded(let sA) = loadStateA, case .loaded(let sB) = loadStateB {
                HStack(spacing: 16) {
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.tris", fallback: "三角面"),
                        valA: TroveFormat.count(sA.triangleCount),
                        valB: TroveFormat.count(sB.triangleCount)
                    )
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.verts", fallback: "顶点"),
                        valA: TroveFormat.count(sA.vertexCount),
                        valB: TroveFormat.count(sB.vertexCount)
                    )
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.mats", fallback: "材质"),
                        valA: "\(sA.materialCount)",
                        valB: "\(sB.materialCount)"
                    )
                    if sA.boneCount > 0 || sB.boneCount > 0 {
                        diffMetric(
                            label: TroveL10n.t("spatial.hud.bones", fallback: "骨骼"),
                            valA: "\(sA.boneCount)",
                            valB: "\(sB.boneCount)"
                        )
                    }
                    if sA.morphTargetCount > 0 || sB.morphTargetCount > 0 {
                        diffMetric(
                            label: TroveL10n.t("spatial.hud.morphs", fallback: "变形"),
                            valA: "\(sA.morphTargetCount)",
                            valB: "\(sB.morphTargetCount)"
                        )
                    }
                    Spacer()
                    if let tryOn = stageEnv.activePBRTryOn {
                        Text("PBR: \(tryOn.title)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                    }
                    if let hdri = stageEnv.activeHDRITitle {
                        Text("IBL: \(hdri)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
            }
        }
        .troveOnChange(of: vaultFilter) { _, _ in
            pbrCandidates = []
            hdriCandidates = []
            if showLookDevPopover { loadLookDevLibrary() }
        }
    }

    private func modelPane(
        badge: String,
        badgeColor: Color,
        title: String,
        url: URL,
        peerID: String,
        loadState: Spatial3DLoadState,
        onStateChange: @escaping (Spatial3DLoadState) -> Void
    ) -> some View {
        ZStack {
            SpatialEnhanced3DViewport(
                modelURL: url,
                shadingMode: shadingMode,
                autoRotate: autoRotate && !reduceMotion,
                isAnimationPlaying: isAnimPlaying,
                resetCameraToken: resetToken,
                reduceMotion: reduceMotion,
                envHDRIPath: stageEnv.activeHDRIPath,
                envIntensity: stageEnv.environmentIntensity,
                pbrTryOn: stageEnv.activePBRTryOn,
                cameraSync: cameraSync,
                cameraSyncPeerID: peerID,
                onLoadStateChanged: onStateChange
            )

            if case .loading = loadState {
                ProgressView()
                    .padding(12)
                    .troveDarkStageGlassPill(interactive: false)
            } else if case .failed(let msg) = loadState {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(12)
                    .troveDarkStageGlassPill(interactive: false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
        .overlay(alignment: .topLeading) {
            HStack(spacing: 6) {
                Text(badge)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor, in: Capsule())
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.62), in: Capsule())
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    private func diffMetric(label: String, valA: String, valB: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(valA)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.accentColor)
            Text("/")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(valB)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.orange)
        }
    }

    private var dualLookDevPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(TroveL10n.t("spatial.lookdev.title", fallback: "3D Look-Dev 联动试穿"), systemImage: "sparkles.rectangle.stack")
                    .font(.headline)
                Spacer()
                if isLoadingLookDev { ProgressView().controlSize(.small) }
            }

            HStack {
                Text(TroveL10n.t("spatial.lookdev.pbr_section", fallback: "库内 PBR 材质试穿"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if stageEnv.activePBRTryOn != nil {
                    Button(TroveL10n.t("spatial.lookdev.restore_original", fallback: "恢复模型原材质")) {
                        stageEnv.clearActivePBRTryOn()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if pbrCandidates.isEmpty {
                Text(TroveL10n.t("spatial.lookdev.pbr_empty", fallback: "当前库未发现可用 PBR 材质束（支持 PBR 纹理组或 .mtlx）"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(pbrCandidates) { cand in
                            let selected = stageEnv.isActivePBRTryOn(id: cand.id)
                            Button {
                                if let maps = cand.maps {
                                    stageEnv.setActivePBRTryOn(id: cand.id, title: cand.title, maps: maps)
                                    shadingMode = .shaded
                                    onToast(TroveL10n.f("spatial.lookdev.toast.pbr_equipped", fallback: "已将「%@」设为 3D 模型试穿材质", cand.title), .success)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle.hexagongrid")
                                        .foregroundStyle(selected ? .green : .cyan)
                                    Text(cand.title).font(.caption).lineLimit(1)
                                    Spacer()
                                    Text(cand.subtitle).font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(selected ? Color.cyan.opacity(0.15) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }

            Divider()

            HStack {
                Text(TroveL10n.t("spatial.lookdev.hdri_section", fallback: "HDRI 环境光 (IBL)"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if stageEnv.activeHDRIPath != nil {
                    Button(TroveL10n.t("spatial.lookdev.restore_studio_ibl", fallback: "恢复影棚光")) {
                        stageEnv.clearActiveHDRI()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if hdriCandidates.isEmpty {
                Text(TroveL10n.t("spatial.lookdev.hdri_empty", fallback: "当前库未发现 .hdr / .exr 环境贴图"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(hdriCandidates) { cand in
                            let selected = stageEnv.isActiveHDRI(path: cand.path)
                            Button {
                                stageEnv.setActiveHDRI(path: cand.path, title: cand.title)
                                onToast(TroveL10n.t("spatial.hdri.toast.set_env", fallback: "已设为 3D 舞台环境光 (IBL)"), .success)
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "globe.americas")
                                        .foregroundStyle(selected ? .green : .orange)
                                    Text(cand.title).font(.caption).lineLimit(1)
                                    Spacer()
                                    Text(cand.subtitle).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(selected ? Color.orange.opacity(0.15) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(14)
        .frame(width: 330)
    }

    private func loadLookDevLibrary() {
        guard let lib = libHandle else { return }
        isLoadingLookDev = true
        let filter = vaultFilter
        Task.detached(priority: .userInitiated) {
            let res = Spatial3DMaterialStageView.scanLibraryLookDevCandidatesOffThread(lib: lib, vaultFilter: filter)
            await MainActor.run {
                pbrCandidates = res.pbr
                hdriCandidates = res.hdri
                isLoadingLookDev = false
            }
        }
    }
}
