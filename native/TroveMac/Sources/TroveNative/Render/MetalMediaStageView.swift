import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI

// MARK: - Unified Metal Media Stage Public Types (Shared by Lightbox & Compare 2.0)

enum StageBackdropStyle: String, CaseIterable, Sendable {
    case black
    case midGray
    case lightGray
    case checkerboard
    case lightCanvas
    case lightCheckerboard
}

enum StageCompareMode: String, CaseIterable, Sendable {
    case single
    case splitWipe
    case onionSkin
    case difference
}

enum StageRAWDecodeMode: String, CaseIterable, Sendable {
    case embeddedPreview
    case linear16BitFull
}

enum StageChannelMode: Int, CaseIterable, Identifiable, Sendable {
    case rgb = 0
    case red = 1
    case green = 2
    case blue = 3
    case alpha = 4
    case luma = 5

    var id: Int { rawValue }

    var shortLabel: String {
        switch self {
        case .rgb: return TroveL10n.t("stage.2d.channel_rgb", fallback: "RGB")
        case .red: return "R"
        case .green: return "G"
        case .blue: return "B"
        case .alpha: return TroveL10n.t("stage.2d.channel_alpha", fallback: "Alpha")
        case .luma: return TroveL10n.t("stage.2d.channel_luma", fallback: "Luma")
        }
    }

    var shortcutHint: String? {
        switch self {
        case .red: return "⇧R"
        case .green: return "⇧G"
        case .blue: return "⇧B"
        case .alpha: return "⇧A"
        default: return nil
        }
    }
}

struct StageHistogramData: Equatable, Sendable {
    let red: [Float]      // 256 normalized bins [0...1]
    let green: [Float]    // 256 normalized bins [0...1]
    let blue: [Float]     // 256 normalized bins [0...1]
    let luma: [Float]     // 256 normalized bins [0...1]
    let clippedHighlightsRatio: Float
    let clippedShadowsRatio: Float
    let isHDR: Bool

    static let empty = StageHistogramData(
        red: [Float](repeating: 0, count: 256),
        green: [Float](repeating: 0, count: 256),
        blue: [Float](repeating: 0, count: 256),
        luma: [Float](repeating: 0, count: 256),
        clippedHighlightsRatio: 0,
        clippedShadowsRatio: 0,
        isHDR: false
    )
}

// MARK: - Metal Media Stage Controller (`ObservableObject` + `@Published`)

@MainActor
final class MetalMediaStageController: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var panOffset: CGSize = .zero // in AppKit points relative to centered Fit
    @Published var isOneToOneMode: Bool = false
    @Published var rotationDegrees: Double = 0.0

    @Published var backdropStyle: StageBackdropStyle = .black
    @Published var hdrDisplayMode: WallHDRDisplayMode = .auto
    @Published var compareMode: StageCompareMode = .single
    @Published var splitPosition: Float = 0.5
    @Published var onionOpacity: Float = 0.5

    @Published var rawDecodeMode: StageRAWDecodeMode = .embeddedPreview
    @Published var rawExposureEV: Float = 0.0
    @Published var isRAWAsset: Bool = false
    @Published var isSVGAsset: Bool = false
    @Published var svgRecolorMode: SVGRecolorMode = .original
    @Published var isHDRAsset: Bool = false
    @Published var isTiledPyramidActive: Bool = false

    @Published var showLoupe: Bool = true
    @Published var showHistogram: Bool = false
    @Published var showZebras: Bool = false
    @Published var showFocusPeaking: Bool = false
    @Published var focusPeakingSensitivity: Float = 0.45

    // Phase 1 D1 Visual Depth Inspection Modes
    @Published var channelMode: StageChannelMode = .rgb
    @Published var pixelArtNearest: Bool = false
    @Published var tileMode3x3: Bool = false
    @Published var tileOffset: SIMD2<Float> = .zero
    @Published var showTileSeamCrosshair: Bool = true
    @Published var companionPreviewPath: String? = nil
    @Published var showingCompanionPreview: Bool = false
    @Published var rawPrimaryPath: String? = nil

    @Published var imagePixelSize: CGSize = .zero
    @Published var viewportSize: CGSize = .zero
    @Published var isDecodingFullRes: Bool = false
    @Published var isAwaitingCloudHydration: Bool = false
    @Published var applePhotosVersion: ApplePhotosVersionMode = .edited
    @Published var histogram: StageHistogramData = .empty

    /// Optional callback notifying parent SwiftUI views whenever scale/pan/viewport metrics change.
    var onMetricsChanged: ((CGSize, CGSize, CGFloat, CGSize, Bool) -> Void)?
    /// Optional callback fired when Lightbox encounters an evicted iCloud (`SF_DATALESS`) asset
    /// so the UI can trigger explicit on-demand hydration without blocking the Metal stage.
    var onDatalessAssetEncountered: ((String, String?) -> Void)?
    /// Optional callback fired once the primary image has presented (cache hit or Stage-1 decode)
    /// so Lightbox can safely kick off `.utility` neighbor preloading without startup contention.
    var onPrimaryPresented: ((String) -> Void)?

    weak var stageView: MetalMediaStageNSView?

    fileprivate(set) var primaryPath: String?
    fileprivate(set) var primaryItemId: String?
    fileprivate var secondaryPath: String?
    fileprivate var secondaryItemId: String?
    fileprivate var pendingPrimaryHandoff: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
    fileprivate var pendingSecondaryHandoff: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?

    fileprivate func attachStageView(_ view: MetalMediaStageNSView) {
        let isNew = (stageView !== view)
        stageView = view
        guard isNew else { return }
        if let p = primaryPath, !p.isEmpty {
            let h = pendingPrimaryHandoff
            pendingPrimaryHandoff = nil
            view.loadPrimaryAsset(
                path: p,
                handoffTexture: h?.tex,
                handoffIsSRGB: h?.isSRGB ?? false,
                handoffIsHDR: h?.isHDR ?? false,
                rawMode: rawDecodeMode,
                rawExposureEV: rawExposureEV
            )
        }
        if let s = secondaryPath, !s.isEmpty {
            let h = pendingSecondaryHandoff
            pendingSecondaryHandoff = nil
            view.loadSecondaryAsset(
                path: s,
                handoffTexture: h?.tex,
                handoffIsSRGB: h?.isSRGB ?? false,
                handoffIsHDR: h?.isHDR ?? false
            )
        }
        view.syncFromController()
    }

    func loadPrimary(
        path: String,
        itemId: String? = nil,
        mediaPipeline: MediaDecodePipeline? = nil,
        initialTexture: MTLTexture? = nil,
        resetView: Bool = true
    ) {
        primaryPath = path
        primaryItemId = itemId
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let nextRaw = MediaImageDecoder.isRAWExt(ext)
        let nextSvg = (ext == "svg")
        if isRAWAsset != nextRaw { isRAWAsset = nextRaw }
        if isSVGAsset != nextSvg { isSVGAsset = nextSvg }
        if resetView {
            if zoomScale != 1.0 { zoomScale = 1.0 }
            if panOffset != .zero { panOffset = .zero }
            if isOneToOneMode { isOneToOneMode = false }
            if svgRecolorMode != .original { svgRecolorMode = .original }
        }
        let targetDevice = stageView?.device ?? TroveMetalCapabilities.sharedDevice
        let handoffTex: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
        if let initTex = initialTexture, targetDevice == nil || initTex.device === targetDevice {
            handoffTex = (initTex, false, initTex.pixelFormat == .rgba16Float)
        } else if let iid = itemId,
                  let res = mediaPipeline?.residentL2Texture(forItemId: iid),
                  targetDevice == nil || res.texture.device === targetDevice
        {
            handoffTex = (res.texture, res.isSRGBSource, res.isHDR)
        } else {
            handoffTex = nil
        }
        if let view = stageView {
            pendingPrimaryHandoff = nil
            view.loadPrimaryAsset(
                path: path,
                handoffTexture: handoffTex?.tex,
                handoffIsSRGB: handoffTex?.isSRGB ?? false,
                handoffIsHDR: handoffTex?.isHDR ?? false,
                rawMode: rawDecodeMode,
                rawExposureEV: rawExposureEV
            )
        } else {
            pendingPrimaryHandoff = handoffTex
        }
    }

    func preloadStaticNeighbor(path: String, viewportMaxPx: Int) {
        let allowHDR = (hdrDisplayMode != .sdrReference)
        MetalStageTextureCache.shared.preloadStaticImage(
            path: path,
            viewportMaxPx: viewportMaxPx,
            allowHDR: allowHDR
        )
    }

    func loadSecondary(
        path: String?,
        itemId: String? = nil,
        mediaPipeline: MediaDecodePipeline? = nil,
        initialTexture: MTLTexture? = nil
    ) {
        secondaryPath = path
        secondaryItemId = itemId
        guard let path, !path.isEmpty else {
            pendingSecondaryHandoff = nil
            stageView?.clearSecondaryAsset()
            if compareMode != .single { compareMode = .single }
            return
        }
        let targetDevice = stageView?.device ?? TroveMetalCapabilities.sharedDevice
        let handoffTex: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
        if let initTex = initialTexture, targetDevice == nil || initTex.device === targetDevice {
            handoffTex = (initTex, false, initTex.pixelFormat == .rgba16Float)
        } else if let iid = itemId,
                  let res = mediaPipeline?.residentL2Texture(forItemId: iid),
                  targetDevice == nil || res.texture.device === targetDevice
        {
            handoffTex = (res.texture, res.isSRGBSource, res.isHDR)
        } else {
            handoffTex = nil
        }
        if let view = stageView {
            pendingSecondaryHandoff = nil
            view.loadSecondaryAsset(
                path: path,
                handoffTexture: handoffTex?.tex,
                handoffIsSRGB: handoffTex?.isSRGB ?? false,
                handoffIsHDR: handoffTex?.isHDR ?? false
            )
        } else {
            pendingSecondaryHandoff = handoffTex
        }
    }

    func reloadPrimaryWithRAWSettings() {
        guard let path = primaryPath else { return }
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: isHDRAsset,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    func setApplePhotosVersion(_ version: ApplePhotosVersionMode) {
        guard applePhotosVersion != version else { return }
        applePhotosVersion = version
        guard let path = primaryPath, ApplePhotosURI.isApplePhotosPath(path) else { return }
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: false,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    /// Updates live SVG canvas recolor mode and re-rasterizes the active SVG in memory
    /// without mutating the source file on disk or resetting zoom/pan.
    func setSVGRecolorMode(_ mode: SVGRecolorMode) {
        guard svgRecolorMode != mode else { return }
        svgRecolorMode = mode
        guard isSVGAsset, let path = primaryPath, !path.isEmpty else { return }
        stageView?.reloadSVGWithRecolor(path: path, recolor: mode)
    }

    func reloadPrimaryAfterHydration() {
        guard let path = primaryPath, !path.isEmpty else { return }
        isAwaitingCloudHydration = false
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: isHDRAsset,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    func zoomToFit() {
        zoomScale = 1.0
        panOffset = .zero
        isOneToOneMode = false
        stageView?.requestRender()
        onMetricsChanged?(viewportSize, imagePixelSize, zoomScale, panOffset, isOneToOneMode)
    }

    func zoomToOneToOne(anchorInView anchor: CGPoint? = nil) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        zoom(toScale: metrics.oneToOneZoomScale, anchorInView: anchor, markOneToOne: true)
    }

    func toggleOneToOne(anchorInView anchor: CGPoint? = nil) {
        if isOneToOneMode || zoomScale > 1.04 {
            zoomToFit()
        } else {
            zoomToOneToOne(anchorInView: anchor)
        }
    }

    /// Mathematically pins the exact image pixel under `anchorInView` (error < 0.5 px) while zooming.
    func zoom(toScale nextRaw: CGFloat, anchorInView anchor: CGPoint? = nil, markOneToOne: Bool? = nil) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let minZoom = min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5))
        let maxZoom = max(16.0, metrics.oneToOneZoomScale * 8.0)
        let nextZoom = min(maxZoom, max(minZoom, nextRaw))
        let oldZoom = max(0.001, zoomScale)

        var nextPan = panOffset
        if let anchor, viewportSize.width > 1, viewportSize.height > 1 {
            // Cursor offset from viewport center (flipped Y down matches panOffset sign)
            let cx = anchor.x - viewportSize.width * 0.5
            let cy = anchor.y - viewportSize.height * 0.5
            let ratio = nextZoom / oldZoom
            nextPan = CGSize(
                width: cx - (cx - panOffset.width) * ratio,
                height: cy - (cy - panOffset.height) * ratio
            )
        } else {
            let ratio = nextZoom / oldZoom
            nextPan = CGSize(width: panOffset.width * ratio, height: panOffset.height * ratio)
        }

        if abs(nextZoom - 1.0) <= 0.015 && markOneToOne != true {
            zoomScale = 1.0
            panOffset = .zero
            isOneToOneMode = false
        } else {
            zoomScale = nextZoom
            panOffset = clampPan(nextPan, forZoom: nextZoom, metrics: metrics)
            isOneToOneMode = markOneToOne ?? (abs(nextZoom - metrics.oneToOneZoomScale) <= 0.025)
        }
        if zoomScale > 1.05 || isOneToOneMode {
            stageView?.ensureFullResolutionLoaded(priority: .userInitiated)
        }
        stageView?.scheduleDynamicSVGAndTileRefresh()
        onMetricsChanged?(viewportSize, imagePixelSize, zoomScale, panOffset, isOneToOneMode)
    }

    func clampPan(_ raw: CGSize, forZoom z: CGFloat, metrics: LightboxScaleMetrics) -> CGSize {
        let visW = metrics.fittedPointSize.width * z
        let visH = metrics.fittedPointSize.height * z
        let maxX = max(0.0, (visW - viewportSize.width) * 0.5 + 36.0)
        let maxY = max(0.0, (visH - viewportSize.height) * 0.5 + 36.0)
        if visW <= viewportSize.width + 2 && visH <= viewportSize.height + 2 {
            return .zero
        }
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }

    func setPan(_ raw: CGSize) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        panOffset = clampPan(raw, forZoom: zoomScale, metrics: metrics)
        stageView?.scheduleDynamicSVGAndTileRefresh()
        onMetricsChanged?(viewportSize, imagePixelSize, zoomScale, panOffset, isOneToOneMode)
    }

    func requestHistogramUpdate() {
        stageView?.requestHistogramCompute()
    }

    // MARK: - Phase 1 D1 Inspection Actions (Channel Isolation, Pixel-Art Integer Zoom, 3x3 Tile, RAW+JPG Companion)

    func resetInspectModes(pixelArtHint: Bool = false) {
        if channelMode != .rgb { channelMode = .rgb }
        if pixelArtNearest != pixelArtHint { pixelArtNearest = pixelArtHint }
        if tileMode3x3 { tileMode3x3 = false }
        if tileOffset != .zero { tileOffset = .zero }
        if !showTileSeamCrosshair { showTileSeamCrosshair = true }
        if companionPreviewPath != nil { companionPreviewPath = nil }
        if showingCompanionPreview { showingCompanionPreview = false }
        if rawPrimaryPath != nil { rawPrimaryPath = nil }
        if compareMode != .single {
            compareMode = .single
        }
        stageView?.clearSecondaryAsset()
        stageView?.syncFromController()
    }

    func toggleChannel(_ target: StageChannelMode) {
        channelMode = (channelMode == target) ? .rgb : target
        stageView?.syncFromController()
    }

    func togglePixelArtNearest() {
        pixelArtNearest.toggle()
        if pixelArtNearest {
            snapToNearestIntegerZoom()
        } else {
            stageView?.syncFromController()
        }
    }

    func snapToNearestIntegerZoom() {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let oneX = max(0.01, metrics.oneToOneZoomScale)
        let curMultiple = zoomScale / oneX
        let steps: [CGFloat] = [1, 2, 3, 4, 6, 8, 12, 16]
        let nearest = steps.min(by: { abs($0 - curMultiple) < abs($1 - curMultiple) }) ?? 2
        zoom(toScale: oneX * nearest, markOneToOne: nearest == 1)
    }

    func stepIntegerZoom(direction: Int) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let oneX = max(0.01, metrics.oneToOneZoomScale)
        let steps: [CGFloat] = [1, 2, 3, 4, 6, 8, 12, 16]
        let curMult = zoomScale / oneX
        let nextMult: CGFloat
        if direction > 0 {
            nextMult = steps.first(where: { $0 > curMult + 0.08 }) ?? steps.last ?? 16
        } else {
            nextMult = steps.last(where: { $0 < curMult - 0.08 }) ?? steps.first ?? 1
        }
        zoom(toScale: oneX * nextMult, markOneToOne: nextMult == 1)
    }

    func toggleTileMode3x3() {
        tileMode3x3.toggle()
        tileOffset = .zero
        if tileMode3x3 {
            zoomScale = 1.0
            panOffset = .zero
            isOneToOneMode = false
        }
        stageView?.syncFromController()
    }

    func adjustTileOffset(deltaU: Float, deltaV: Float) {
        let nu = (tileOffset.x + deltaU).truncatingRemainder(dividingBy: 1.0)
        let nv = (tileOffset.y + deltaV).truncatingRemainder(dividingBy: 1.0)
        tileOffset = SIMD2<Float>(nu < 0 ? nu + 1.0 : nu, nv < 0 ? nv + 1.0 : nv)
        stageView?.requestRender()
    }

    func configureRAWCompanion(
        rawPath: String,
        companionJpgPath: String?,
        itemId: String?,
        mediaPipeline: MediaDecodePipeline?
    ) {
        rawPrimaryPath = rawPath
        companionPreviewPath = companionJpgPath
        showingCompanionPreview = false
        if let jpg = companionJpgPath, !jpg.isEmpty {
            loadSecondary(path: jpg, itemId: itemId, mediaPipeline: mediaPipeline)
        } else {
            loadSecondary(path: nil)
        }
    }

    func switchRAWCompanionSource(showCompanion: Bool, itemId: String? = nil, mediaPipeline: MediaDecodePipeline? = nil) {
        guard let rawP = rawPrimaryPath, let jpgP = companionPreviewPath, !jpgP.isEmpty else { return }
        showingCompanionPreview = showCompanion
        if compareMode != .single { compareMode = .single }
        let targetPath = showCompanion ? jpgP : rawP
        loadPrimary(path: targetPath, itemId: itemId, mediaPipeline: mediaPipeline, resetView: false)
    }

    func toggleCompanionSplitCompare(itemId: String? = nil, mediaPipeline: MediaDecodePipeline? = nil) {
        guard let rawP = rawPrimaryPath, let jpgP = companionPreviewPath, !jpgP.isEmpty else { return }
        if compareMode == .splitWipe {
            compareMode = .single
            stageView?.syncFromController()
            return
        }
        if showingCompanionPreview {
            showingCompanionPreview = false
            loadPrimary(path: rawP, itemId: itemId, mediaPipeline: mediaPipeline, resetView: false)
        }
        if secondaryPath != jpgP {
            loadSecondary(path: jpgP, itemId: itemId, mediaPipeline: mediaPipeline)
        }
        splitPosition = 0.5
        compareMode = .splitWipe
        stageView?.syncFromController()
    }
}

// MARK: - Metal Stage Shader Source (Stage Quad + Tiled Overlay + Compare + Zebras + Focus Peaking + Compute Histogram)

private let kMetalMediaStageShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct StageUniforms {
    float4 viewportAndScale;   // vw, vh, backingScale, timeSec
    float4 imageRect;          // centerX, centerY, drawW, drawH (in screen pt, unrotated)
    float4 uvSubRect;          // u0, v0, uSpan, vSpan (for tiled chunk draws; (0,0,1,1) for full image)
    float4 colorParams;        // isSRGBPrimary, isHDRPrimary, isSRGBSecondary, isHDRSecondary
    float4 compareParams;      // mode (0=single,1=split,2=onion,3=diff), splitPos, onionAlpha, hasSecondary
    float4 toolParams;         // showZebras, showFocusPeaking, peakingSens, backdropKind (0=black,1=mid,2=light,3=checker,4=lightCanvas,5=lightChecker)
    float4 edrParams;          // edrHeadroom, isEDRTarget, rotationRad, isTileOverlay
    float4 inspectParams;      // channelMode (0=RGB,1=R,2=G,3=B,4=A,5=Luma), tileMode3x3 (0/1), showSeamCrosshair (0/1), pixelArtNearest (0/1)
    float4 tileParams;         // tileOffsetU, tileOffsetV, 0, 0
};

struct StageVertOut {
    float4 position [[position]];
    float2 screenPt;
    float2 uv;
    float2 fullUV;
};

constant float2 kStageQuad[4] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 1.0)
};

constant float3x3 kStageSRGBToP3 = float3x3(
    float3(0.8224621, 0.0331942, 0.0170827),
    float3(0.1775380, 0.9668058, 0.0723974),
    float3(0.0000000, 0.0000000, 0.9105199)
);

inline float3 stageTonemap(float3 rgb, bool isHDR, float headroom, bool isEDRTarget) {
    if (!isHDR) { return rgb; }
    if (isEDRTarget) {
        return clamp(rgb, float3(0.0), float3(max(1.0, headroom)));
    }
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    if (peak <= 0.85) { return rgb; }
    float knee = 0.85;
    float comp = knee + (1.0 - knee) * (1.0 - exp(-(peak - knee) / max(0.001, 1.0 - knee)));
    return rgb * (comp / max(peak, 1e-5));
}

vertex StageVertOut troveStageBackdropVertex(
    uint vid [[vertex_id]],
    constant StageUniforms &u [[buffer(0)]]
) {
    StageVertOut out;
    float2 unit = kStageQuad[vid];
    out.screenPt = unit * u.viewportAndScale.xy;
    out.position = float4(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
    out.uv = unit;
    out.fullUV = unit;
    return out;
}

fragment float4 troveStageBackdropFragment(
    StageVertOut in [[stage_in]],
    constant StageUniforms &u [[buffer(0)]]
) {
    int bg = int(u.toolParams.w + 0.5);
    if (bg == 0) {
        return float4(0.006, 0.006, 0.008, 1.0);
    } else if (bg == 1) {
        return float4(0.214, 0.214, 0.214, 1.0); // 50% perceptual neutral gray in linear
    } else if (bg == 2) {
        return float4(0.74, 0.74, 0.75, 1.0);    // light gallery backdrop
    } else if (bg == 4) {
        return float4(0.8963, 0.8963, 0.8963, 1.0); // matches TroveGlassTokens.canvasNSColor light (243/255)
    } else if (bg == 5) {
        float2 cell = floor(in.screenPt / 12.0);
        float chk = fmod(cell.x + cell.y, 2.0);
        float3 c = mix(float3(0.76), float3(0.92), chk);
        return float4(c, 1.0);
    }
    float2 cell = floor(in.screenPt / 12.0);
    float chk = fmod(cell.x + cell.y, 2.0);
    float3 c = mix(float3(0.040), float3(0.074), chk);
    return float4(c, 1.0);
}

vertex StageVertOut troveStageImageVertex(
    uint vid [[vertex_id]],
    constant StageUniforms &u [[buffer(0)]]
) {
    StageVertOut out;
    float2 unit = kStageQuad[vid];
    float2 subUV = u.uvSubRect.xy + unit * u.uvSubRect.zw;

    // Local coordinates centered on full image
    float2 local = (subUV - 0.5) * u.imageRect.zw;
    float rad = u.edrParams.z;
    float cs = cos(rad);
    float sn = sin(rad);
    float2 rot = float2(local.x * cs - local.y * sn, local.x * sn + local.y * cs);
    float2 screenPt = u.imageRect.xy + rot;

    float ndcX = (screenPt.x / max(u.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (screenPt.y / max(u.viewportAndScale.y, 1.0)) * 2.0;

    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.screenPt = screenPt;
    out.fullUV = subUV;
    if (u.edrParams.w > 0.5) {
        out.uv = unit;
    } else if (u.inspectParams.y > 0.5) {
        // 3x3 seamless tile inspection with identical 4-vertex quad: expand UV to [-1, 2] + wrap offset
        out.uv = (subUV * 3.0 - float2(1.0)) + u.tileParams.xy;
    } else {
        out.uv = subUV;
    }
    return out;
}

inline float4 sampleStageTex(texture2d<float> tex, sampler samp, float2 uv, bool isSRGB) {
    float4 c = tex.sample(samp, uv);
    if (isSRGB) {
        c.rgb = max(kStageSRGBToP3 * c.rgb, float3(0.0));
    }
    return c;
}

fragment float4 troveStageImageFragment(
    StageVertOut in [[stage_in]],
    texture2d<float> primaryTex [[texture(0)]],
    texture2d<float> secondaryTex [[texture(1)]],
    constant StageUniforms &u [[buffer(0)]],
    sampler samp [[sampler(0)]]
) {
    bool primSRGB = u.colorParams.x > 0.5;
    bool primHDR  = u.colorParams.y > 0.5;
    bool secSRGB  = u.colorParams.z > 0.5;
    bool secHDR   = u.colorParams.w > 0.5;
    bool isEDR    = u.edrParams.y > 0.5;
    float headroom = max(1.0, u.edrParams.x);

    float4 pSample = sampleStageTex(primaryTex, samp, in.uv, primSRGB);
    pSample.rgb = stageTonemap(pSample.rgb, primHDR, headroom, isEDR);

    float4 activeCol = pSample;
    int cmpMode = int(u.compareParams.x + 0.5);
    bool hasSec = (u.compareParams.w > 0.5);

    if (hasSec && cmpMode > 0) {
        float2 secUV = (u.inspectParams.y > 0.5) ? in.uv : in.fullUV;
        float4 sSample = sampleStageTex(secondaryTex, samp, secUV, secSRGB);
        sSample.rgb = stageTonemap(sSample.rgb, secHDR, headroom, isEDR);
        if (cmpMode == 1) {
            float splitX = u.viewportAndScale.x * clamp(u.compareParams.y, 0.0, 1.0);
            activeCol = (in.screenPt.x <= splitX) ? pSample : sSample;
            if (abs(in.screenPt.x - splitX) < 1.0) {
                return float4(1.0, 1.0, 1.0, 0.95);
            }
        } else if (cmpMode == 2) {
            activeCol = mix(pSample, sSample, clamp(u.compareParams.z, 0.0, 1.0));
        } else if (cmpMode == 3) {
            float3 diff = abs(pSample.rgb - sSample.rgb) * 3.0;
            activeCol = float4(diff, max(pSample.a, sSample.a));
        }
    }

    // Phase 1 Channel Isolation (0=RGB, 1=R, 2=G, 3=B, 4=Alpha Matte, 5=Rec.709 Luma)
    int chMode = int(u.inspectParams.x + 0.5);
    if (chMode == 4) {
        float aVal = clamp(activeCol.a, 0.0, 1.0);
        activeCol = float4(float3(aVal), 1.0);
    } else {
        // Transparent checkerboard composite behind alpha pixels
        if (activeCol.a < 0.998) {
            float2 cell = floor(in.screenPt / 10.0);
            float chk = fmod(cell.x + cell.y, 2.0);
            float3 chkCol = mix(float3(0.05), float3(0.095), chk);
            activeCol.rgb = activeCol.rgb + chkCol * (1.0 - activeCol.a);
            activeCol.a = 1.0;
        }
        if (chMode == 1) {
            activeCol.rgb = float3(activeCol.r);
        } else if (chMode == 2) {
            activeCol.rgb = float3(activeCol.g);
        } else if (chMode == 3) {
            activeCol.rgb = float3(activeCol.b);
        } else if (chMode == 5) {
            float y = dot(activeCol.rgb, float3(0.2126, 0.7152, 0.0722));
            activeCol.rgb = float3(y);
        }
    }

    // Optional 3x3 Seamless Tile Seam Crosshair Guides along wrapped UV integer boundaries
    if (u.inspectParams.y > 0.5 && u.inspectParams.z > 0.5) {
        float2 fuv = fract(in.uv);
        float2 edgeDist = min(fuv, 1.0 - fuv);
        float2 dU = max(fwidth(in.uv), float2(1e-5));
        float2 pxDist = edgeDist / dU;
        float lineX = 1.0 - smoothstep(0.45, 1.15, pxDist.x);
        float lineY = 1.0 - smoothstep(0.45, 1.15, pxDist.y);
        float seamMask = max(lineX, lineY);
        if (seamMask > 0.01) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.22, 0.85, 1.0), seamMask * 0.48);
        }
    }

    // Optional Focus Peaking (Sobel edge magnitude on luminance)
    if (u.toolParams.y > 0.5) {
        float2 texSize = float2(max(1u, primaryTex.get_width()), max(1u, primaryTex.get_height()));
        float2 stepUV = 1.0 / texSize;
        const float3 lumaW = float3(0.2126, 0.7152, 0.0722);
        float tl = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x, -stepUV.y)).rgb, lumaW);
        float tc = dot(primaryTex.sample(samp, in.uv + float2( 0.0,      -stepUV.y)).rgb, lumaW);
        float tr = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x, -stepUV.y)).rgb, lumaW);
        float ml = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x,  0.0)).rgb, lumaW);
        float mr = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x,  0.0)).rgb, lumaW);
        float bl = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x,  stepUV.y)).rgb, lumaW);
        float bc = dot(primaryTex.sample(samp, in.uv + float2( 0.0,       stepUV.y)).rgb, lumaW);
        float br = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x,  stepUV.y)).rgb, lumaW);
        float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
        float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
        float edge = sqrt(gx * gx + gy * gy);
        float thresh = mix(0.42, 0.08, clamp(u.toolParams.z, 0.0, 1.0));
        float peak = smoothstep(thresh, thresh * 1.8, edge);
        activeCol.rgb = mix(activeCol.rgb, float3(0.08, 0.96, 0.32), peak * 0.82);
    }

    // Optional Highlight / Shadow Clipping Zebras
    if (u.toolParams.x > 0.5) {
        float hiThresh = isEDR ? max(0.985, headroom * 0.985) : 0.985;
        float maxC = max(activeCol.r, max(activeCol.g, activeCol.b));
        float minC = min(activeCol.r, min(activeCol.g, activeCol.b));
        float stripe = step(0.5, fract((in.screenPt.x + in.screenPt.y + u.viewportAndScale.w * 28.0) / 10.0));
        if (maxC >= hiThresh && stripe > 0.5) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.98, 0.16, 0.12), 0.78);
        } else if (minC <= 0.004 && stripe > 0.5) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.10, 0.65, 0.98), 0.72);
        }
    }

    return float4(activeCol.rgb, 1.0);
}

// Compute Shader: Real-Time 256-Bin RGB + Luminance Histogram (1024 uint atomic counters)
kernel void troveStageHistogramKernel(
    texture2d<float, access::read> srcTex [[texture(0)]],
    device atomic_uint *bins [[buffer(0)]],
    constant float4 &params [[buffer(1)]], // x=sampleStride, y=headroom, z=0, w=0
    uint2 gid [[thread_position_in_grid]]
) {
    uint stride = max(1u, uint(params.x + 0.5));
    uint2 coord = gid * stride;
    if (coord.x >= srcTex.get_width() || coord.y >= srcTex.get_height()) {
        return;
    }
    float4 px = srcTex.read(coord);
    float norm = max(1.0, params.y);
    // Display gamma encode so linear textures map cleanly to perceptual 0..255 histogram bins
    float3 c = clamp(px.rgb / norm, float3(0.0), float3(1.0));
    float3 enc = pow(c, float3(1.0 / 2.2));
    float luma = dot(enc, float3(0.2126, 0.7152, 0.0722));

    uint rBin = min(255u, uint(enc.r * 255.0 + 0.5));
    uint gBin = min(255u, uint(enc.g * 255.0 + 0.5));
    uint bBin = min(255u, uint(enc.b * 255.0 + 0.5));
    uint yBin = min(255u, uint(luma  * 255.0 + 0.5));

    atomic_fetch_add_explicit(&bins[rBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[256u + gBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[512u + bBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[768u + yBin], 1u, memory_order_relaxed);
}
"""

// MARK: - Gigapixel Multi-Level Mip & HDR (.rgba16Float) Tiled Pyramid Cache (>8192 px, 1024x1024 On-Demand Regions)

private final class StageTiledPyramid: @unchecked Sendable {
    struct TileKey: Hashable {
        let level: Int
        let col: Int
        let row: Int
    }

    struct TileEntry {
        let key: TileKey
        let texture: MTLTexture
        let uvSubRect: SIMD4<Float> // u0, v0, uSpan, vSpan in full image space
        let isHDR: Bool
        let byteCost: Int
        var lastTick: UInt64
    }

    let device: MTLDevice
    let tileSize: Int = 1024
    let maxResidentTiles: Int = 36
    let maxResidentBytes: Int = 192 * 1024 * 1024
    let fullPixelWidth: Int
    let fullPixelHeight: Int
    let maxMipLevel: Int
    let isHDR: Bool

    private let sourceURL: URL?
    private let isRawLinear16: Bool
    private let rawExposureEV: Float
    private let ciContext: CIContext

    private let lock = NSLock()
    private var lazyBaseCI: CIImage?
    private var didAttemptBaseCILoad: Bool = false
    private var fallbackCGImage: CGImage?
    private var tiles: [TileKey: TileEntry] = [:]
    private var residentBytes: Int = 0
    private var inFlight: Set<TileKey> = []
    private var tick: UInt64 = 0
    private var cancelled: Bool = false
    private let decodeQueue = DispatchQueue(label: "com.trove.stage.tiles", qos: .userInitiated, attributes: .concurrent)
    private var colorSpaceP3: CGColorSpace { RenderColorSpace.displayP3 }
    private var colorSpaceExtendedLinearP3: CGColorSpace { RenderColorSpace.extendedLinearDisplayP3 }

    /// Region-on-demand disk-backed pyramid (never keeps a 100MP `CGImage` resident in RAM).
    init(
        device: MTLDevice,
        sourceURL: URL,
        fullPixelSize: CGSize,
        isHDR: Bool,
        isRawLinear16: Bool = false,
        rawExposureEV: Float = 0.0
    ) {
        self.device = device
        self.sourceURL = sourceURL
        self.isRawLinear16 = isRawLinear16
        self.rawExposureEV = rawExposureEV
        self.fallbackCGImage = nil
        self.fullPixelWidth = max(1, Int(fullPixelSize.width.rounded()))
        self.fullPixelHeight = max(1, Int(fullPixelSize.height.rounded()))
        self.isHDR = isHDR
        self.maxMipLevel = Self.computeMaxMipLevel(width: self.fullPixelWidth, height: self.fullPixelHeight)
        self.ciContext = Self.makeCIContext(device: device)
    }

    /// Fallback initializer for non-file sources (e.g. Apple Photos URI) with multi-level mip & HDR support.
    init(device: MTLDevice, fullCGImage: CGImage, isHDR: Bool = false) {
        self.device = device
        self.sourceURL = nil
        self.isRawLinear16 = false
        self.rawExposureEV = 0.0
        self.fallbackCGImage = fullCGImage
        self.fullPixelWidth = max(1, fullCGImage.width)
        self.fullPixelHeight = max(1, fullCGImage.height)
        self.isHDR = isHDR
        self.maxMipLevel = Self.computeMaxMipLevel(width: self.fullPixelWidth, height: self.fullPixelHeight)
        self.ciContext = Self.makeCIContext(device: device)
    }

    private static func computeMaxMipLevel(width: Int, height: Int) -> Int {
        var longEdge = max(width, height)
        var lvl = 0
        while longEdge > 4096 && lvl < 4 {
            longEdge = (longEdge + 1) / 2
            lvl += 1
        }
        return lvl
    }

    private static func makeCIContext(device: MTLDevice) -> CIContext {
        CIContext(
            mtlDevice: device,
            options: [
                .workingColorSpace: RenderColorSpace.extendedLinearDisplayP3,
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false,
            ]
        )
    }

    private func levelDimensions(for level: Int) -> (width: Int, height: Int, cols: Int, rows: Int, scaleFactor: Int) {
        let clamped = max(0, min(maxMipLevel, level))
        let scaleFactor = 1 << clamped
        let lw = max(1, (fullPixelWidth + scaleFactor - 1) / scaleFactor)
        let lh = max(1, (fullPixelHeight + scaleFactor - 1) / scaleFactor)
        let c = (lw + tileSize - 1) / tileSize
        let r = (lh + tileSize - 1) / tileSize
        return (lw, lh, c, r, scaleFactor)
    }

    func invalidate() {
        lock.lock()
        cancelled = true
        lazyBaseCI = nil
        fallbackCGImage = nil
        tiles.removeAll()
        residentBytes = 0
        inFlight.removeAll()
        lock.unlock()
    }

    func visibleTiles(
        forNormalizedRect normRect: CGRect,
        drawPixelSize: CGSize,
        onTileReady: @escaping @Sendable () -> Void
    ) -> [TileEntry] {
        let clampedMinX = max(0.0, min(1.0, normRect.minX))
        let clampedMaxX = max(0.0, min(1.0, normRect.maxX))
        let clampedMinY = max(0.0, min(1.0, normRect.minY))
        let clampedMaxY = max(0.0, min(1.0, normRect.maxY))
        guard clampedMaxX > clampedMinX && clampedMaxY > clampedMinY else { return [] }

        let ratio = max(
            Double(fullPixelWidth) / max(1.0, Double(drawPixelSize.width)),
            Double(fullPixelHeight) / max(1.0, Double(drawPixelSize.height))
        )
        let targetLevel: Int
        if ratio <= 1.35 {
            targetLevel = 0
        } else {
            targetLevel = min(maxMipLevel, max(0, Int(floor(log2(ratio)))))
        }

        let dims = levelDimensions(for: targetLevel)
        let c0 = max(0, min(dims.cols - 1, Int(floor(clampedMinX * Double(dims.width) / Double(tileSize)))))
        let c1 = max(c0, min(dims.cols - 1, Int(floor(clampedMaxX * Double(dims.width) / Double(tileSize)))))
        let r0 = max(0, min(dims.rows - 1, Int(floor(clampedMinY * Double(dims.height) / Double(tileSize)))))
        let r1 = max(r0, min(dims.rows - 1, Int(floor(clampedMaxY * Double(dims.height) / Double(tileSize)))))

        var readyCoarse: [TileEntry] = []
        var seenCoarse = Set<TileKey>()
        var readyFine: [TileEntry] = []
        var missing: [TileKey] = []

        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return []
        }
        tick &+= 1
        let curTick = tick
        for row in r0...r1 {
            for col in c0...c1 {
                let k = TileKey(level: targetLevel, col: col, row: row)
                if var hit = tiles[k] {
                    hit.lastTick = curTick
                    tiles[k] = hit
                    readyFine.append(hit)
                } else {
                    // Paint any resident coarser ancestor tile underneath while this fine tile decodes.
                    if targetLevel < maxMipLevel {
                        for parentLvl in (targetLevel + 1)...maxMipLevel {
                            let shift = parentLvl - targetLevel
                            let pk = TileKey(level: parentLvl, col: col >> shift, row: row >> shift)
                            if var pHit = tiles[pk], seenCoarse.insert(pk).inserted {
                                pHit.lastTick = curTick
                                tiles[pk] = pHit
                                readyCoarse.append(pHit)
                                break
                            }
                        }
                    }
                    if !inFlight.contains(k) {
                        missing.append(k)
                    }
                }
            }
        }
        let canDecode = (sourceURL != nil || fallbackCGImage != nil)
        var toDispatch: [TileKey] = []
        if canDecode, !missing.isEmpty {
            // Prioritize tiles closest to viewport center for snappy panning
            let midCol = Double(c0 + c1) * 0.5
            let midRow = Double(r0 + r1) * 0.5
            missing.sort { lhs, rhs in
                let dl = hypot(Double(lhs.col) - midCol, Double(lhs.row) - midRow)
                let dr = hypot(Double(rhs.col) - midCol, Double(rhs.row) - midRow)
                return dl < dr
            }
            toDispatch = Array(missing.prefix(8))
            for key in toDispatch {
                inFlight.insert(key)
            }
        }
        lock.unlock()

        if !toDispatch.isEmpty {
            for key in toDispatch {
                decodeQueue.async { [weak self] in
                    self?.buildTile(key: key, onReady: onTileReady)
                }
            }
        }
        // Coarser ancestor tiles paint first (descending level), then crisp target-level tiles on top.
        if readyCoarse.count > 1 {
            readyCoarse.sort { $0.key.level > $1.key.level }
        }
        return readyCoarse + readyFine
    }

    private func resolveBaseCIImage() -> CIImage? {
        lock.lock()
        if cancelled {
            lock.unlock()
            return nil
        }
        if didAttemptBaseCILoad {
            let cached = lazyBaseCI
            lock.unlock()
            return cached
        }
        lock.unlock()

        var built: CIImage?
        if let url = sourceURL, !ICloudPlatformService.isDataless(path: url.path) {
            if isRawLinear16, let filter = CIRAWFilter(imageURL: url) {
                filter.exposure = rawExposureEV
                filter.boostAmount = 1.0
                filter.isDraftModeEnabled = false
                filter.extendedDynamicRangeAmount = 1.0
                built = filter.outputImage
            } else {
                var opts: [CIImageOption: Any] = [.applyOrientationProperty: true]
                if isHDR {
                    if #available(macOS 14.0, *) {
                        opts[.expandToHDR] = true
                    }
                }
                built = CIImage(contentsOf: url, options: opts)
                    ?? CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
            }
        }

        if var ci = built, !ci.extent.isEmpty {
            if ci.extent.origin.x != 0 || ci.extent.origin.y != 0 {
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
            }
            let sx = Double(fullPixelWidth) / max(1.0, Double(ci.extent.width))
            let sy = Double(fullPixelHeight) / max(1.0, Double(ci.extent.height))
            if abs(sx - 1.0) > 0.002 || abs(sy - 1.0) > 0.002 {
                ci = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
            built = ci
        }

        lock.lock()
        if !cancelled && !didAttemptBaseCILoad {
            didAttemptBaseCILoad = true
            lazyBaseCI = built
        }
        let resolved = cancelled ? nil : lazyBaseCI
        lock.unlock()
        return resolved
    }

    private func renderTileCGImage(
        key: TileKey,
        lx0: Int,
        ly0: Int,
        lw: Int,
        lh: Int,
        levelW: Int,
        levelH: Int,
        scaleFactor: Int
    ) -> CGImage? {
        // 1. Primary path: CoreImage lazy region-on-demand decode (zero full-res CGImage in RAM!)
        if let baseCI = resolveBaseCIImage() {
            let levelCI: CIImage
            if scaleFactor > 1 {
                let s = 1.0 / Double(scaleFactor)
                levelCI = baseCI.clampedToExtent().transformed(by: CGAffineTransform(scaleX: s, y: s))
            } else {
                levelCI = baseCI
            }
            // CoreImage uses bottom-left origin; Metal tile rows run top-down (v=0 at top).
            let ciY = Double(max(0, levelH - (ly0 + lh)))
            let ciRect = CGRect(x: Double(lx0), y: ciY, width: Double(lw), height: Double(lh))
            let fmt: CIFormat = isHDR ? .RGBAh : .BGRA8
            let cs: CGColorSpace = isHDR ? colorSpaceExtendedLinearP3 : colorSpaceP3
            if let tileCG = ciContext.createCGImage(levelCI, from: ciRect, format: fmt, colorSpace: cs, deferred: false) {
                return tileCG
            }
        }

        // 2. Fallback path: non-file CGImage source (e.g. Apple Photos URI)
        let fbCG: CGImage? = lock.withLock { cancelled ? nil : fallbackCGImage }
        if let fbCG {
            let fx0 = lx0 * scaleFactor
            let fy0 = ly0 * scaleFactor
            let fw = min(lw * scaleFactor, fullPixelWidth - fx0)
            let fh = min(lh * scaleFactor, fullPixelHeight - fy0)
            guard fw > 0, fh > 0 else { return nil }
            return fbCG.cropping(to: CGRect(x: fx0, y: fy0, width: fw, height: fh))
        }
        return nil
    }

    private func buildTile(key: TileKey, onReady: @escaping @Sendable () -> Void) {
        let dims = levelDimensions(for: key.level)
        let lx0 = key.col * tileSize
        let ly0 = key.row * tileSize
        let lw = min(tileSize, dims.width - lx0)
        let lh = min(tileSize, dims.height - ly0)
        guard lw > 0, lh > 0,
              let tileCG = renderTileCGImage(
                  key: key,
                  lx0: lx0,
                  ly0: ly0,
                  lw: lw,
                  lh: lh,
                  levelW: dims.width,
                  levelH: dims.height,
                  scaleFactor: dims.scaleFactor
              )
        else {
            lock.withLock { _ = inFlight.remove(key) }
            return
        }

        let uploadedTex: MTLTexture?
        let tileIsHDR: Bool
        let tileByteCost: Int

        if isHDR {
            let bpr = lw * 8
            var bytes = Data(count: lh * bpr)
            let drew: Bool = bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: lw,
                          height: lh,
                          bitsPerComponent: 16,
                          bytesPerRow: bpr,
                          space: colorSpaceExtendedLinearP3,
                          bitmapInfo: RenderColorSpace.rgba16FloatBitmapInfo
                      )
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(tileCG, in: CGRect(x: 0, y: 0, width: lw, height: lh))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float,
                    width: lw,
                    height: lh,
                    mipmapped: false
                )
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    bytes.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(
                                region: MTLRegionMake2D(0, 0, lw, lh),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: bpr
                            )
                        }
                    }
                    uploadedTex = tex
                    tileIsHDR = true
                    tileByteCost = lh * bpr
                } else {
                    uploadedTex = nil
                    tileIsHDR = false
                    tileByteCost = 0
                }
            } else {
                uploadedTex = nil
                tileIsHDR = false
                tileByteCost = 0
            }
        } else {
            let bpr = lw * 4
            var bytes = Data(count: lh * bpr)
            let drew: Bool = bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = RenderColorSpace.makeP3BGRAContext(
                          data: base,
                          width: lw,
                          height: lh,
                          bytesPerRow: bpr
                      )
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(tileCG, in: CGRect(x: 0, y: 0, width: lw, height: lh))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm_srgb,
                    width: lw,
                    height: lh,
                    mipmapped: false
                )
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    bytes.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(
                                region: MTLRegionMake2D(0, 0, lw, lh),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: bpr
                            )
                        }
                    }
                    uploadedTex = tex
                    tileIsHDR = false
                    tileByteCost = lh * bpr
                } else {
                    uploadedTex = nil
                    tileIsHDR = false
                    tileByteCost = 0
                }
            } else {
                uploadedTex = nil
                tileIsHDR = false
                tileByteCost = 0
            }
        }

        guard let tex = uploadedTex else {
            lock.withLock { _ = inFlight.remove(key) }
            return
        }

        let fullX0 = lx0 * dims.scaleFactor
        let fullY0 = ly0 * dims.scaleFactor
        let fullSpanW = min(lw * dims.scaleFactor, fullPixelWidth - fullX0)
        let fullSpanH = min(lh * dims.scaleFactor, fullPixelHeight - fullY0)
        let uvRect = SIMD4<Float>(
            Float(fullX0) / Float(fullPixelWidth),
            Float(fullY0) / Float(fullPixelHeight),
            Float(fullSpanW) / Float(fullPixelWidth),
            Float(fullSpanH) / Float(fullPixelHeight)
        )

        var shouldNotify = false
        lock.lock()
        inFlight.remove(key)
        if !cancelled {
            tick &+= 1
            if let old = tiles.removeValue(forKey: key) {
                residentBytes = max(0, residentBytes - old.byteCost)
            }
            tiles[key] = TileEntry(
                key: key,
                texture: tex,
                uvSubRect: uvRect,
                isHDR: tileIsHDR,
                byteCost: tileByteCost,
                lastTick: tick
            )
            residentBytes += tileByteCost
            while tiles.count > maxResidentTiles || residentBytes > maxResidentBytes {
                if let victim = tiles.min(by: { $0.value.lastTick < $1.value.lastTick }) {
                    tiles.removeValue(forKey: victim.key)
                    residentBytes = max(0, residentBytes - victim.value.byteCost)
                } else { break }
            }
            shouldNotify = true
        }
        lock.unlock()

        if shouldNotify {
            DispatchQueue.main.async { onReady() }
        }
    }
}

// MARK: - Process-Wide Cached Metal Stage Pipelines & Bounded GPU Texture Cache

private final class MetalStagePipelineCache: @unchecked Sendable {
    static let shared = MetalStagePipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let library: MTLLibrary?
        let sdrBackdropPSO: MTLRenderPipelineState?
        let sdrImagePSO: MTLRenderPipelineState?
        let linearSampler: MTLSamplerState?
        let nearestSampler: MTLSamplerState?
        let repeatLinearSampler: MTLSamplerState?
        let repeatNearestSampler: MTLSamplerState?
        let fallbackTex: MTLTexture?

        var edrCompiled: Bool = false
        var edrBackdropPSO: MTLRenderPipelineState?
        var edrImagePSO: MTLRenderPipelineState?

        var histogramCompiled: Bool = false
        var histogramComputePSO: MTLComputePipelineState?

        init(device: MTLDevice) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()

            let opts = MTLCompileOptions()
            opts.languageVersion = .version2_4
            let lib = try? device.makeLibrary(source: kMetalMediaStageShaderSource, options: opts)
            self.library = lib

            self.sdrBackdropPSO = Self.buildPSO(
                device: device, library: lib,
                v: "troveStageBackdropVertex", f: "troveStageBackdropFragment",
                fmt: .bgra8Unorm_srgb, blend: false
            )
            self.sdrImagePSO = Self.buildPSO(
                device: device, library: lib,
                v: "troveStageImageVertex", f: "troveStageImageFragment",
                fmt: .bgra8Unorm_srgb, blend: true
            )

            let linDesc = MTLSamplerDescriptor()
            linDesc.minFilter = .linear
            linDesc.magFilter = .linear
            linDesc.mipFilter = .linear
            linDesc.sAddressMode = .clampToEdge
            linDesc.tAddressMode = .clampToEdge
            self.linearSampler = device.makeSamplerState(descriptor: linDesc)

            let nearDesc = MTLSamplerDescriptor()
            nearDesc.minFilter = .nearest
            nearDesc.magFilter = .nearest
            nearDesc.mipFilter = .notMipmapped
            nearDesc.sAddressMode = .clampToEdge
            nearDesc.tAddressMode = .clampToEdge
            self.nearestSampler = device.makeSamplerState(descriptor: nearDesc)

            let repLinDesc = MTLSamplerDescriptor()
            repLinDesc.minFilter = .linear
            repLinDesc.magFilter = .linear
            repLinDesc.mipFilter = .linear
            repLinDesc.sAddressMode = .repeat
            repLinDesc.tAddressMode = .repeat
            self.repeatLinearSampler = device.makeSamplerState(descriptor: repLinDesc)

            let repNearDesc = MTLSamplerDescriptor()
            repNearDesc.minFilter = .nearest
            repNearDesc.magFilter = .nearest
            repNearDesc.mipFilter = .notMipmapped
            repNearDesc.sAddressMode = .repeat
            repNearDesc.tAddressMode = .repeat
            self.repeatNearestSampler = device.makeSamplerState(descriptor: repNearDesc)

            let fDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false)
            fDesc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
            if let fb = device.makeTexture(descriptor: fDesc) {
                var px: [UInt8] = [0, 0, 0, 0]
                fb.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
                self.fallbackTex = fb
            } else {
                self.fallbackTex = nil
            }
        }

        static func buildPSO(
            device: MTLDevice,
            library: MTLLibrary?,
            v: String,
            f: String,
            fmt: MTLPixelFormat,
            blend: Bool
        ) -> MTLRenderPipelineState? {
            guard let lib = library, let vf = lib.makeFunction(name: v), let ff = lib.makeFunction(name: f) else {
                return nil
            }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vf
            d.fragmentFunction = ff
            d.colorAttachments[0].pixelFormat = fmt
            d.colorAttachments[0].isBlendingEnabled = blend
            if blend {
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: d)
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    func bundle(for device: MTLDevice) -> DeviceBundle {
        let key = ObjectIdentifier(device)
        lock.lock()
        if let existing = bundles[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = DeviceBundle(device: device)
        lock.lock()
        if let raced = bundles[key] {
            lock.unlock()
            return raced
        }
        bundles[key] = created
        lock.unlock()
        return created
    }

    func edrPipelines(for device: MTLDevice) -> (backdrop: MTLRenderPipelineState?, image: MTLRenderPipelineState?) {
        let b = bundle(for: device)
        lock.lock()
        if b.edrCompiled {
            let res = (b.edrBackdropPSO, b.edrImagePSO)
            lock.unlock()
            return res
        }
        lock.unlock()

        let bg = DeviceBundle.buildPSO(
            device: device, library: b.library,
            v: "troveStageBackdropVertex", f: "troveStageBackdropFragment",
            fmt: .rgba16Float, blend: false
        )
        let img = DeviceBundle.buildPSO(
            device: device, library: b.library,
            v: "troveStageImageVertex", f: "troveStageImageFragment",
            fmt: .rgba16Float, blend: true
        )
        lock.lock()
        if !b.edrCompiled {
            b.edrBackdropPSO = bg
            b.edrImagePSO = img
            b.edrCompiled = true
        }
        let res = (b.edrBackdropPSO, b.edrImagePSO)
        lock.unlock()
        return res
    }

    func histogramPipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        let b = bundle(for: device)
        lock.lock()
        if b.histogramCompiled {
            let pso = b.histogramComputePSO
            lock.unlock()
            return pso
        }
        lock.unlock()

        let pso: MTLComputePipelineState?
        if let histFn = b.library?.makeFunction(name: "troveStageHistogramKernel") {
            pso = try? device.makeComputePipelineState(function: histFn)
        } else {
            pso = nil
        }
        lock.lock()
        if !b.histogramCompiled {
            b.histogramComputePSO = pso
            b.histogramCompiled = true
        }
        let result = b.histogramComputePSO
        lock.unlock()
        return result
    }
}

/// Bounded LRU GPU texture cache shared across Lightbox reopen and `←`/`→` neighbor navigation.
/// Strictly memory-bounded (max 5 textures / 192 MiB) and auto-trimmed on macOS memory pressure.
final class MetalStageTextureCache: @unchecked Sendable {
    static let shared = MetalStageTextureCache()

    struct CacheKey: Hashable, Sendable {
        let path: String
        let mtimeNs: Int64
        let rawMode: StageRAWDecodeMode
        let rawExposureBucket: Int
        let svgRecolor: SVGRecolorMode
        let applePhotosVersion: ApplePhotosVersionMode
        let allowHDR: Bool
    }

    struct Entry {
        let texture: MTLTexture
        let pixelSize: CGSize
        let isSRGB: Bool
        let isHDR: Bool
        let isFullRes: Bool
        let byteCost: Int
        var lastTick: UInt64
    }

    private let lock = NSLock()
    private var entries: [CacheKey: Entry] = [:]
    private var totalBytes: Int = 0
    private var tick: UInt64 = 0
    private var inFlightPreloads: Set<CacheKey> = []
    private let maxEntries: Int = 5
    private let maxBytes: Int = 192 * 1024 * 1024
    private let preloadQueue = DispatchQueue(label: "com.trove.stage.preload", qos: .utility, attributes: .concurrent)
    private var pressureSource: DispatchSourceMemoryPressure?

    private init() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: preloadQueue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            if src.data.contains(.critical) {
                self.clear()
            } else {
                self.trim(maxTargetBytes: self.maxBytes / 3)
            }
        }
        src.resume()
        self.pressureSource = src
    }

    static func fileMtimeNs(path: String) -> Int64 {
        guard !path.isEmpty, !ApplePhotosURI.isApplePhotosPath(path) else { return 0 }
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
    }

    static func makeKey(
        path: String,
        rawMode: StageRAWDecodeMode = .embeddedPreview,
        rawExposureEV: Float = 0.0,
        svgRecolor: SVGRecolorMode = .original,
        applePhotosVersion: ApplePhotosVersionMode = .edited,
        allowHDR: Bool = true
    ) -> CacheKey {
        CacheKey(
            path: path,
            mtimeNs: fileMtimeNs(path: path),
            rawMode: rawMode,
            rawExposureBucket: Int((rawExposureEV * 10.0).rounded()),
            svgRecolor: svgRecolor,
            applePhotosVersion: applePhotosVersion,
            allowHDR: allowHDR
        )
    }

    static func estimatedByteCost(for texture: MTLTexture) -> Int {
        let bpp = (texture.pixelFormat == .rgba16Float) ? 8 : 4
        let base = max(1, texture.width * texture.height * bpp)
        return texture.mipmapLevelCount > 1 ? ((base * 4) / 3) : base
    }

    func lookup(key: CacheKey) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard var hit = entries[key] else { return nil }
        tick &+= 1
        hit.lastTick = tick
        entries[key] = hit
        return hit
    }

    func store(
        key: CacheKey,
        texture: MTLTexture,
        pixelSize: CGSize,
        isSRGB: Bool,
        isHDR: Bool,
        isFullRes: Bool
    ) {
        let cost = Self.estimatedByteCost(for: texture)
        guard cost <= maxBytes else { return }
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] {
            // Never overwrite a full-res cached texture with a smaller Stage-1 preview of the same key.
            if existing.isFullRes && !isFullRes {
                return
            }
            totalBytes -= existing.byteCost
        }
        tick &+= 1
        entries[key] = Entry(
            texture: texture,
            pixelSize: pixelSize,
            isSRGB: isSRGB,
            isHDR: isHDR,
            isFullRes: isFullRes,
            byteCost: cost,
            lastTick: tick
        )
        totalBytes += cost
        evictLocked(maxTargetEntries: maxEntries, maxTargetBytes: maxBytes)
    }

    func trim(maxTargetBytes: Int) {
        lock.lock()
        evictLocked(maxTargetEntries: maxEntries, maxTargetBytes: max(0, maxTargetBytes))
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        totalBytes = 0
        inFlightPreloads.removeAll()
        lock.unlock()
    }

    private func evictLocked(maxTargetEntries: Int, maxTargetBytes: Int) {
        while entries.count > maxTargetEntries || totalBytes > maxTargetBytes {
            guard let victim = entries.min(by: { $0.value.lastTick < $1.value.lastTick })?.key else {
                break
            }
            if let removed = entries.removeValue(forKey: victim) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    /// Warms a viewport-sized GPU texture for a neighbor static image off-main at `.utility` priority.
    func preloadStaticImage(
        path: String,
        viewportMaxPx: Int,
        allowHDR: Bool
    ) {
        guard !path.isEmpty,
              !ApplePhotosURI.isApplePhotosPath(path),
              !ICloudPlatformService.isDataless(path: path),
              let dev = TroveMetalCapabilities.sharedDevice
        else { return }

        let key = Self.makeKey(path: path, allowHDR: allowHDR)
        lock.lock()
        if entries[key] != nil || !inFlightPreloads.insert(key).inserted {
            lock.unlock()
            return
        }
        lock.unlock()

        let targetPx = min(4096, max(2048, viewportMaxPx))
        preloadQueue.async { [weak self] in
            defer {
                self?.lock.withLock { _ = self?.inFlightPreloads.remove(key) }
            }
            guard let self, !ICloudPlatformService.isDataless(path: path) else { return }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            let isSvg = (ext == "svg")
            let isRaw = MediaImageDecoder.isRAWExt(ext)
            let bundle = MetalStagePipelineCache.shared.bundle(for: dev)

            var decodedCG: CGImage?
            var isHDR = false
            var nativePx: CGSize?
            var isFullRes = false

            if isSvg {
                decodedCG = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: targetPx)
                if let cg = decodedCG {
                    nativePx = CGSize(width: cg.width, height: cg.height)
                    isFullRes = true
                }
            } else if isRaw {
                nativePx = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: targetPx)
                if let cg = decodedCG {
                    let nat = nativePx ?? CGSize(width: cg.width, height: cg.height)
                    nativePx = nat
                    isFullRes = (nat.width <= CGFloat(cg.width) + 2 && nat.height <= CGFloat(cg.height) + 2)
                }
            } else {
                nativePx = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePx?.width ?? 0, nativePx?.height ?? 0)
                let wantsHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)
                if natMax > 0 && natMax <= CGFloat(targetPx) {
                    if wantsHDR, let hcg = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) {
                        decodedCG = hcg
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    isFullRes = true
                } else {
                    if wantsHDR, let hcg = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: targetPx) {
                        decodedCG = hcg
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: targetPx)
                    }
                    if let cg = decodedCG {
                        let nat = nativePx ?? CGSize(width: cg.width, height: cg.height)
                        nativePx = nat
                        isFullRes = (nat.width <= CGFloat(cg.width) + 2 && nat.height <= CGFloat(cg.height) + 2)
                    }
                }
            }

            guard let cg = decodedCG else { return }
            let finalPx = (nativePx != nil && nativePx!.width > 0 && nativePx!.height > 0)
                ? nativePx!
                : CGSize(width: cg.width, height: cg.height)
            let maxGPU = min(4096, max(cg.width, cg.height))
            guard let tex = MetalMediaStageNSView.makeMetalTexture(
                device: dev,
                commandQueue: bundle.commandQueue,
                from: cg,
                maxDimension: maxGPU,
                asHDR: isHDR
            ) else { return }

            self.store(
                key: key,
                texture: tex,
                pixelSize: finalPx,
                isSRGB: false,
                isHDR: isHDR && (tex.pixelFormat == .rgba16Float),
                isFullRes: isFullRes
            )
        }
    }
}

// MARK: - Native AppKit + Metal Stage NSView

final class MetalMediaStageNSView: NSView {
    struct StageUniformsGPU {
        var viewportAndScale: SIMD4<Float>
        var imageRect: SIMD4<Float>
        var uvSubRect: SIMD4<Float>
        var colorParams: SIMD4<Float>
        var compareParams: SIMD4<Float>
        var toolParams: SIMD4<Float>
        var edrParams: SIMD4<Float>
        var inspectParams: SIMD4<Float>
        var tileParams: SIMD4<Float>
    }

    weak var controller: MetalMediaStageController?
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var sdrBackdropPSO: MTLRenderPipelineState?
    private var sdrImagePSO: MTLRenderPipelineState?
    private var edrBackdropPSO: MTLRenderPipelineState?
    private var edrImagePSO: MTLRenderPipelineState?
    private var histogramComputePSO: MTLComputePipelineState?
    private var linearSampler: MTLSamplerState?
    private var nearestSampler: MTLSamplerState?
    private var repeatLinearSampler: MTLSamplerState?
    private var repeatNearestSampler: MTLSamplerState?
    private var fallbackTex: MTLTexture?
    private var histogramBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var histogramSlotBusy: [Bool] = [false, false, false]
    private var histogramRingCursor: Int = 0
    private var histogramRequestSeq: UInt64 = 0

    private var primaryTexture: MTLTexture?
    private var primaryIsSRGB: Bool = false
    private var primaryIsHDR: Bool = false
    private var primaryPathLoaded: String?
    private var primaryIsFullRes: Bool = false
    private var primaryCanUpgradeFullRes: Bool = false
    private var primaryUpgradeIsHighPriority: Bool = false
    private var primaryNativePixelSize: CGSize = .zero
    private var primaryRawMode: StageRAWDecodeMode = .embeddedPreview
    private var primaryRawExposureEV: Float = 0.0
    private var primaryApplePhotosVersion: ApplePhotosVersionMode = .edited
    private var primaryAllowHDR: Bool = true

    private var secondaryTexture: MTLTexture?
    private var secondaryIsSRGB: Bool = false
    private var secondaryIsHDR: Bool = false
    private var tiledPyramid: StageTiledPyramid?
    private var lastSVGRasterTargetPx: Int = 0
    private var svgDebounceWork: DispatchWorkItem?

    private var primaryDecodeTask: Task<Void, Never>?
    private var primaryUpgradeTask: Task<Void, Never>?
    private var secondaryDecodeTask: Task<Void, Never>?
    private var displayLink: TroveDisplayLink?
    private var needsRender: Bool = true
    private var isDraggingSplitHandle: Bool = false
    private var isDraggingLoupe: Bool = false
    private var dragStartPoint: CGPoint = .zero
    private var dragStartPan: CGSize = .zero

    private var isEDRActive: Bool = false
    private var currentEDRHeadroom: CGFloat = 1.0
    private var lastAppliedBackdropStyle: StageBackdropStyle? = nil
    private var lastAppliedHDRMode: WallHDRDisplayMode? = nil
    private weak var lastAppliedScreen: NSScreen? = nil

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var effectiveBackingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0 }

    init(frame frameRect: NSRect, controller: MetalMediaStageController) {
        self.controller = controller
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let cached = MetalStagePipelineCache.shared.bundle(for: dev)
            self.commandQueue = cached.commandQueue
            self.sdrBackdropPSO = cached.sdrBackdropPSO
            self.sdrImagePSO = cached.sdrImagePSO
            self.linearSampler = cached.linearSampler
            self.nearestSampler = cached.nearestSampler
            self.repeatLinearSampler = cached.repeatLinearSampler
            self.repeatNearestSampler = cached.repeatNearestSampler
            self.fallbackTex = cached.fallbackTex
        } else {
            self.commandQueue = nil
        }
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        syncLayerBackdropColor()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        teardown()
    }

    func teardown() {
        NotificationCenter.default.removeObserver(self)
        svgDebounceWork?.cancel()
        primaryDecodeTask?.cancel()
        primaryUpgradeTask?.cancel()
        secondaryDecodeTask?.cancel()
        tiledPyramid?.invalidate()
        displayLink?.invalidate()
        displayLink = nil
    }

    override func makeBackingLayer() -> CALayer {
        let ml = CAMetalLayer()
        ml.device = device ?? TroveMetalCapabilities.sharedDevice
        ml.pixelFormat = .bgra8Unorm_srgb
        ml.colorspace = RenderColorSpace.displayP3
        ml.isOpaque = true
        ml.framebufferOnly = true
        ml.maximumDrawableCount = 3
        ml.allowsNextDrawableTimeout = false
        return ml
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            lastAppliedScreen = nil
            updateDynamicRange()
            updateDrawableSize()
            setupDisplayLinkIfNeeded()
            requestRender()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        if let ctrl = controller,
           abs(ctrl.viewportSize.width - newSize.width) > 0.5 || abs(ctrl.viewportSize.height - newSize.height) > 0.5
        {
            DispatchQueue.main.async { [weak ctrl] in
                guard let ctrl else { return }
                if abs(ctrl.viewportSize.width - newSize.width) > 0.5 || abs(ctrl.viewportSize.height - newSize.height) > 0.5 {
                    ctrl.viewportSize = newSize
                }
            }
        }
        requestRender()
    }

    @objc private func handleScreenChange() {
        lastAppliedScreen = nil
        displayLink?.updateDisplay(for: self)
        updateDynamicRange()
        updateDrawableSize()
        requestRender()
    }

    private func ensureEDRPipelinesIfNeeded() {
        guard edrBackdropPSO == nil || edrImagePSO == nil, let dev = device else { return }
        let edr = MetalStagePipelineCache.shared.edrPipelines(for: dev)
        edrBackdropPSO = edr.backdrop
        edrImagePSO = edr.image
    }

    func updateDynamicRange() {
        let mode = controller?.hdrDisplayMode ?? .auto
        let screen = window?.screen ?? NSScreen.main
        let potential = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        let current = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        let enableEDR = (mode == .edr) || (mode == .auto && potential > 1.05)

        if lastAppliedHDRMode == mode && lastAppliedScreen === screen && isEDRActive == enableEDR {
            currentEDRHeadroom = max(1.0, current)
            return
        }
        lastAppliedHDRMode = mode
        lastAppliedScreen = screen

        let ml = metalLayer
        if enableEDR {
            ensureEDRPipelinesIfNeeded()
            if ml.pixelFormat != .rgba16Float { ml.pixelFormat = .rgba16Float }
            if let ext = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
               ml.colorspace?.name != CGColorSpace.extendedLinearDisplayP3
            {
                ml.colorspace = ext
            }
            if !ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = true
            }
        } else {
            if ml.pixelFormat != .bgra8Unorm_srgb { ml.pixelFormat = .bgra8Unorm_srgb }
            if ml.colorspace?.name != CGColorSpace.displayP3 {
                ml.colorspace = RenderColorSpace.displayP3
            }
            if ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = false
            }
        }
        isEDRActive = enableEDR
        currentEDRHeadroom = max(1.0, current)
    }

    private func updateDrawableSize() {
        let scale = effectiveBackingScale
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let w = max(2.0, bounds.width * scale)
        let h = max(2.0, bounds.height * scale)
        if abs(metalLayer.drawableSize.width - w) > 1.0 || abs(metalLayer.drawableSize.height - h) > 1.0 {
            metalLayer.drawableSize = CGSize(width: w, height: h)
        }
    }

    private func setupDisplayLinkIfNeeded() {
        guard displayLink == nil, window != nil else { return }
        displayLink = TroveDisplayLink(view: self, paused: false) { [weak self] in
            self?.onDisplayLinkTick()
        }
    }

    func requestRender() {
        needsRender = true
        displayLink?.isPaused = false
    }

    private func syncLayerBackdropColor() {
        let style = controller?.backdropStyle ?? .black
        guard lastAppliedBackdropStyle != style else { return }
        lastAppliedBackdropStyle = style
        switch style {
        case .black, .checkerboard:
            metalLayer.backgroundColor = NSColor(srgbRed: 16.0 / 255.0, green: 16.0 / 255.0, blue: 16.0 / 255.0, alpha: 1.0).cgColor
        case .midGray:
            metalLayer.backgroundColor = NSColor(white: 0.50, alpha: 1.0).cgColor
        case .lightGray:
            metalLayer.backgroundColor = NSColor(white: 0.88, alpha: 1.0).cgColor
        case .lightCanvas, .lightCheckerboard:
            metalLayer.backgroundColor = NSColor(srgbRed: 243.0 / 255.0, green: 243.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0).cgColor
        }
    }

    func syncFromController() {
        syncLayerBackdropColor()
        updateDynamicRange()
        requestRender()
    }

    // MARK: - Asset Loading, Zero-Flash Cache/L2 Handoff & 2-Stage Progressive Decode

    func loadPrimaryAsset(
        path: String,
        handoffTexture: MTLTexture?,
        handoffIsSRGB: Bool,
        handoffIsHDR: Bool,
        rawMode: StageRAWDecodeMode,
        rawExposureEV: Float
    ) {
        primaryDecodeTask?.cancel()
        primaryUpgradeTask?.cancel()
        primaryUpgradeTask = nil
        primaryUpgradeIsHighPriority = false
        svgDebounceWork?.cancel()
        tiledPyramid?.invalidate()
        tiledPyramid = nil
        primaryPathLoaded = path
        primaryIsFullRes = false
        primaryCanUpgradeFullRes = false
        primaryNativePixelSize = .zero
        lastSVGRasterTargetPx = 0

        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let apLocalId = ApplePhotosURI.localIdentifier(from: path)
        let apVersion = controller?.applePhotosVersion ?? .edited
        let isRaw = (apLocalId == nil) && MediaImageDecoder.isRAWExt(ext)
        let isSvg = (apLocalId == nil) && (ext == "svg")
        let svgRecolor = isSvg ? (controller?.svgRecolorMode ?? .original) : .original
        let allowHDR = (controller?.hdrDisplayMode != .sdrReference)

        primaryRawMode = rawMode
        primaryRawExposureEV = rawExposureEV
        primaryApplePhotosVersion = apVersion
        primaryAllowHDR = allowHDR

        let cacheKey = MetalStageTextureCache.makeKey(
            path: path,
            rawMode: isRaw ? rawMode : .embeddedPreview,
            rawExposureEV: (isRaw && rawMode == .linear16BitFull) ? rawExposureEV : 0.0,
            svgRecolor: svgRecolor,
            applePhotosVersion: apVersion,
            allowHDR: allowHDR
        )

        if let cached = MetalStageTextureCache.shared.lookup(key: cacheKey) {
            primaryTexture = cached.texture
            primaryIsSRGB = cached.isSRGB
            primaryIsHDR = cached.isHDR
            primaryIsFullRes = cached.isFullRes
            primaryNativePixelSize = cached.pixelSize
            let canUpgrade = !cached.isFullRes
                && !isSvg
                && !(isRaw && rawMode == .embeddedPreview)
                && max(cached.pixelSize.width, cached.pixelSize.height) > CGFloat(max(cached.texture.width, cached.texture.height)) + 4
            primaryCanUpgradeFullRes = canUpgrade
            lastSVGRasterTargetPx = isSvg ? max(cached.texture.width, cached.texture.height) : 0
            if controller?.isAwaitingCloudHydration == true { controller?.isAwaitingCloudHydration = false }
            if controller?.isDecodingFullRes == true { controller?.isDecodingFullRes = false }
            if controller?.isTiledPyramidActive == true { controller?.isTiledPyramidActive = false }
            if controller?.imagePixelSize != cached.pixelSize { controller?.imagePixelSize = cached.pixelSize }
            if controller?.isHDRAsset != cached.isHDR { controller?.isHDRAsset = cached.isHDR }
            requestRender()
            if controller?.showHistogram == true {
                requestHistogramCompute()
            }
            controller?.onPrimaryPresented?(path)
            if canUpgrade {
                if (controller?.zoomScale ?? 1.0) > 1.05 || (controller?.isOneToOneMode == true) {
                    ensureFullResolutionLoaded(priority: .userInitiated)
                } else {
                    scheduleIdleFullResUpgradeIfNeeded()
                }
            }
            return
        }

        if let handoffTexture, let dev = device, handoffTexture.device === dev {
            // Frame-0 zero-flash handoff straight from the wall's resident L2 GPU texture!
            primaryTexture = handoffTexture
            primaryIsSRGB = handoffIsSRGB
            primaryIsHDR = handoffIsHDR
            requestRender()
        } else {
            // Clear any stale texture from a previously viewed asset so aspect ratios never ghost-stretch.
            primaryTexture = nil
            primaryIsSRGB = false
            primaryIsHDR = false
            requestRender()
        }

        guard let dev = device else { return }
        // Download-storm Gate 5: keep handoff preview visible and notify Lightbox to hydrate on demand
        // instead of synchronously blocking decode threads on an SF_DATALESS iCloud stub.
        if ICloudPlatformService.isDataless(path: path) {
            controller?.isDecodingFullRes = false
            controller?.isAwaitingCloudHydration = true
            controller?.isTiledPyramidActive = false
            controller?.onDatalessAssetEncountered?(path, controller?.primaryItemId)
            return
        }
        if controller?.isAwaitingCloudHydration == true { controller?.isAwaitingCloudHydration = false }
        if controller?.isTiledPyramidActive == true { controller?.isTiledPyramidActive = false }
        controller?.isDecodingFullRes = (primaryTexture == nil)

        let screenMaxPx = Int(max(
            max(bounds.width, bounds.height),
            max(NSScreen.main?.frame.width ?? 1440, NSScreen.main?.frame.height ?? 900) * 0.85
        ) * effectiveBackingScale)
        let initViewportPx = bounds.width > 10 && bounds.height > 10
            ? max(1024, Int(max(bounds.width, bounds.height) * effectiveBackingScale))
            : max(1536, screenMaxPx)
        let stage1TargetPx = min(4096, max(2048, initViewportPx))
        let mipQueue = self.commandQueue

        primaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            var decodedCG: CGImage?
            var isHDR = false
            var apNeedsHydration = false
            var nativePixelSize: CGSize?
            var decodedIsFullRes = true

            if let apLocalId {
                nativePixelSize = ApplePhotosBridge.shared.probePixelSize(forPath: path)
                let apRes = ApplePhotosBridge.shared.requestCGImageSync(
                    localIdentifier: apLocalId,
                    maxPixelSize: stage1TargetPx,
                    version: apVersion,
                    allowNetwork: false
                )
                decodedCG = apRes.image
                apNeedsHydration = apRes.isInCloud
                if allowHDR, let cg = decodedCG {
                    isHDR = MediaDecodePipeline.isHDRCGImage(cg)
                }
                if let cg = decodedCG {
                    let nat = nativePixelSize ?? CGSize(width: cg.width, height: cg.height)
                    nativePixelSize = nat
                    decodedIsFullRes = (nat.width <= CGFloat(cg.width) + 4 && nat.height <= CGFloat(cg.height) + 4)
                }
            } else if isSvg {
                let targetPx = min(4096, max(1024, initViewportPx))
                if svgRecolor != .original,
                   let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: svgRecolor)
                {
                    decodedCG = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: targetPx)
                } else {
                    decodedCG = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: targetPx)
                }
                decodedIsFullRes = true
            } else if isRaw && rawMode == .linear16BitFull {
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePixelSize?.width ?? 0, nativePixelSize?.height ?? 0)
                if natMax > 8192 {
                    decodedCG = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                        ?? MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                        ?? MediaImageDecoder.decodeRAWLinear16Bit(atPath: path, exposureEV: rawExposureEV, draftMode: true)
                    isHDR = (decodedCG != nil)
                    decodedIsFullRes = true
                } else {
                    decodedCG = MediaImageDecoder.decodeRAWLinear16Bit(
                        atPath: path,
                        exposureEV: rawExposureEV
                    )
                    isHDR = (decodedCG != nil)
                    decodedIsFullRes = true
                }
            } else if isRaw {
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                    ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                decodedIsFullRes = true
            } else {
                // Progressive 2-stage raster path: fast viewport-sized Stage 1, lazy full-res Stage 2.
                // Gigapixel (>8192px) disk images bind directly to the on-demand multi-level StageTiledPyramid
                // without ever materializing a 100MP CGImage in RAM.
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePixelSize?.width ?? 0, nativePixelSize?.height ?? 0)
                let wantsHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)

                if natMax > 0 && natMax <= CGFloat(stage1TargetPx) {
                    if wantsHDR, let hdrCG = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) {
                        decodedCG = hdrCG
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    decodedIsFullRes = true
                } else {
                    if wantsHDR, let hdrThumb = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: stage1TargetPx) {
                        decodedCG = hdrThumb
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                            ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    if let cg = decodedCG {
                        let nat = nativePixelSize ?? CGSize(width: cg.width, height: cg.height)
                        nativePixelSize = nat
                        if max(nat.width, nat.height) > 8192 {
                            decodedIsFullRes = true
                        } else {
                            decodedIsFullRes = (nat.width <= CGFloat(cg.width) + 4 && nat.height <= CGFloat(cg.height) + 4)
                        }
                    }
                }
            }

            guard !Task.isCancelled, let cg = decodedCG else {
                let needsHydrationFail = apNeedsHydration
                await MainActor.run { [weak self] in
                    self?.controller?.isDecodingFullRes = false
                    if needsHydrationFail {
                        self?.controller?.isAwaitingCloudHydration = true
                        self?.controller?.onDatalessAssetEncountered?(path, self?.controller?.primaryItemId)
                    }
                }
                return
            }

            let resolvedPx: CGSize = {
                if let nat = nativePixelSize, nat.width > 0, nat.height > 0 {
                    return nat
                }
                return CGSize(width: cg.width, height: cg.height)
            }()

            let resolvedMax = max(resolvedPx.width, resolvedPx.height)
            let canDiskPyramid = (apLocalId == nil) && !isSvg && !(isRaw && rawMode == .embeddedPreview)
            let needsDiskPyramid = canDiskPyramid && resolvedMax > 8192
            let needsMemoryPyramid = !needsDiskPyramid && decodedIsFullRes && max(cg.width, cg.height) > 8192
            let baseTexture: MTLTexture?
            let outIsSRGB = false
            let outIsHDR: Bool
            let pyramid: StageTiledPyramid?

            if needsDiskPyramid {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float || allowHDR)
                outIsHDR = hdrActive
                pyramid = StageTiledPyramid(
                    device: dev,
                    sourceURL: URL(fileURLWithPath: path),
                    fullPixelSize: resolvedPx,
                    isHDR: hdrActive,
                    isRawLinear16: isRaw && rawMode == .linear16BitFull,
                    rawExposureEV: rawExposureEV
                )
            } else if needsMemoryPyramid {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                outIsHDR = hdrActive
                pyramid = StageTiledPyramid(device: dev, fullCGImage: cg, isHDR: hdrActive)
            } else {
                let maxGPU = min(16384, max(cg.width, cg.height))
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: maxGPU, asHDR: isHDR)
                outIsHDR = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                pyramid = nil
            }

            guard !Task.isCancelled else {
                pyramid?.invalidate()
                return
            }

            if let tex = baseTexture, pyramid == nil {
                MetalStageTextureCache.shared.store(
                    key: cacheKey,
                    texture: tex,
                    pixelSize: resolvedPx,
                    isSRGB: outIsSRGB,
                    isHDR: outIsHDR,
                    isFullRes: decodedIsFullRes
                )
            }

            let needsHydrationSnap = apNeedsHydration
            let finalIsFullRes = decodedIsFullRes
            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path else {
                    pyramid?.invalidate()
                    return
                }
                if let tex = baseTexture {
                    self.primaryTexture = tex
                    self.primaryIsSRGB = outIsSRGB
                    self.primaryIsHDR = outIsHDR
                }
                self.tiledPyramid = pyramid
                self.primaryIsFullRes = finalIsFullRes
                self.primaryNativePixelSize = resolvedPx
                let canUpgrade = !finalIsFullRes
                    && !isSvg
                    && !(isRaw && rawMode == .embeddedPreview)
                    && max(resolvedPx.width, resolvedPx.height) > CGFloat(max(baseTexture?.width ?? 0, baseTexture?.height ?? 0)) + 4
                self.primaryCanUpgradeFullRes = canUpgrade
                self.lastSVGRasterTargetPx = isSvg ? max(cg.width, cg.height) : 0
                if self.controller?.imagePixelSize != resolvedPx {
                    self.controller?.imagePixelSize = resolvedPx
                }
                if self.controller?.isHDRAsset != outIsHDR {
                    self.controller?.isHDRAsset = outIsHDR
                }
                let hasPyr = (pyramid != nil)
                if self.controller?.isTiledPyramidActive != hasPyr {
                    self.controller?.isTiledPyramidActive = hasPyr
                }
                if self.controller?.isDecodingFullRes == true {
                    self.controller?.isDecodingFullRes = false
                }
                if needsHydrationSnap {
                    self.controller?.isAwaitingCloudHydration = true
                    self.controller?.onDatalessAssetEncountered?(path, self.controller?.primaryItemId)
                }
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
                self.controller?.onPrimaryPresented?(path)
                if canUpgrade {
                    if (self.controller?.zoomScale ?? 1.0) > 1.05 || (self.controller?.isOneToOneMode == true) {
                        self.ensureFullResolutionLoaded(priority: .userInitiated)
                    } else {
                        self.scheduleIdleFullResUpgradeIfNeeded()
                    }
                }
            }
        }
    }

    /// Schedules a gentle background Stage-2 full-res upgrade after initial Fit paint settles.
    /// Gigapixel (>8192px) images stay on their crisp Stage-1 overview until the user zooms in.
    private func scheduleIdleFullResUpgradeIfNeeded() {
        guard primaryCanUpgradeFullRes, !primaryIsFullRes, primaryUpgradeTask == nil else { return }
        let natMax = max(primaryNativePixelSize.width, primaryNativePixelSize.height)
        guard natMax <= 8192 else { return }
        ensureFullResolutionLoaded(priority: .utility, delayNanoseconds: 420_000_000)
    }

    /// Upgrades the current Stage-1 viewport texture to true native full resolution (or gigapixel pyramid).
    func ensureFullResolutionLoaded(priority: TaskPriority = .userInitiated, delayNanoseconds: UInt64 = 0) {
        guard primaryCanUpgradeFullRes, !primaryIsFullRes,
              let path = primaryPathLoaded, !path.isEmpty,
              let dev = device
        else { return }

        let wantsHigh = (priority == .userInitiated)
        if primaryUpgradeTask != nil {
            if primaryUpgradeIsHighPriority || !wantsHigh {
                return
            }
            primaryUpgradeTask?.cancel()
            primaryUpgradeTask = nil
        }

        primaryUpgradeIsHighPriority = wantsHigh
        if wantsHigh {
            controller?.isDecodingFullRes = true
        }

        let apLocalId = ApplePhotosURI.localIdentifier(from: path)
        let apVersion = primaryApplePhotosVersion
        let allowHDR = primaryAllowHDR
        let rawMode = primaryRawMode
        let rawEV = primaryRawExposureEV
        let mipQueue = self.commandQueue
        let cacheKey = MetalStageTextureCache.makeKey(
            path: path,
            rawMode: rawMode,
            rawExposureEV: rawMode == .linear16BitFull ? rawEV : 0.0,
            svgRecolor: .original,
            applePhotosVersion: apVersion,
            allowHDR: allowHDR
        )

        primaryUpgradeTask = Task.detached(priority: priority) { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled else { return }

            var decodedCG: CGImage?
            var isHDR = false
            if let apLocalId {
                let apRes = ApplePhotosBridge.shared.requestCGImageSync(
                    localIdentifier: apLocalId,
                    maxPixelSize: 0,
                    version: apVersion,
                    allowNetwork: false
                )
                decodedCG = apRes.image
                if allowHDR, let cg = decodedCG {
                    isHDR = MediaDecodePipeline.isHDRCGImage(cg)
                }
            } else if allowHDR && MediaImageDecoder.isHDRImage(atPath: path),
                      let hdrCG = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path)
            {
                decodedCG = hdrCG
                isHDR = true
            } else {
                decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
            }

            guard !Task.isCancelled, let cg = decodedCG else {
                await MainActor.run { [weak self] in
                    guard let self, self.primaryPathLoaded == path else { return }
                    self.primaryUpgradeTask = nil
                    self.primaryUpgradeIsHighPriority = false
                    if self.controller?.isDecodingFullRes == true {
                        self.controller?.isDecodingFullRes = false
                    }
                }
                return
            }

            let fullW = cg.width
            let fullH = cg.height
            let fullPx = CGSize(width: fullW, height: fullH)
            let needsTiling = max(fullW, fullH) > 8192

            let baseTexture: MTLTexture?
            let outIsHDR: Bool
            let pyramid: StageTiledPyramid?
            if needsTiling {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                outIsHDR = hdrActive
                if apLocalId == nil {
                    pyramid = StageTiledPyramid(
                        device: dev,
                        sourceURL: URL(fileURLWithPath: path),
                        fullPixelSize: fullPx,
                        isHDR: hdrActive
                    )
                } else {
                    pyramid = StageTiledPyramid(device: dev, fullCGImage: cg, isHDR: hdrActive)
                }
            } else {
                let maxGPU = min(16384, max(fullW, fullH))
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: maxGPU, asHDR: isHDR)
                outIsHDR = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                pyramid = nil
            }

            guard !Task.isCancelled else {
                pyramid?.invalidate()
                return
            }

            if let tex = baseTexture, pyramid == nil {
                MetalStageTextureCache.shared.store(
                    key: cacheKey,
                    texture: tex,
                    pixelSize: fullPx,
                    isSRGB: false,
                    isHDR: outIsHDR,
                    isFullRes: true
                )
            }

            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path else {
                    pyramid?.invalidate()
                    return
                }
                self.primaryUpgradeTask = nil
                self.primaryUpgradeIsHighPriority = false
                if let tex = baseTexture {
                    self.primaryTexture = tex
                    self.primaryIsSRGB = false
                    self.primaryIsHDR = outIsHDR
                }
                self.tiledPyramid = pyramid
                self.primaryIsFullRes = true
                self.primaryCanUpgradeFullRes = false
                self.primaryNativePixelSize = fullPx
                if self.controller?.imagePixelSize != fullPx {
                    self.controller?.imagePixelSize = fullPx
                }
                if self.controller?.isHDRAsset != outIsHDR {
                    self.controller?.isHDRAsset = outIsHDR
                }
                let hasPyr = (pyramid != nil)
                if self.controller?.isTiledPyramidActive != hasPyr {
                    self.controller?.isTiledPyramidActive = hasPyr
                }
                if self.controller?.isDecodingFullRes == true {
                    self.controller?.isDecodingFullRes = false
                }
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
            }
        }
    }

    func loadSecondaryAsset(
        path: String,
        handoffTexture: MTLTexture?,
        handoffIsSRGB: Bool,
        handoffIsHDR: Bool
    ) {
        secondaryDecodeTask?.cancel()
        if let handoffTexture, let dev = device, handoffTexture.device === dev {
            secondaryTexture = handoffTexture
            secondaryIsSRGB = handoffIsSRGB
            secondaryIsHDR = handoffIsHDR
            requestRender()
        }
        guard let dev = device else { return }
        if ICloudPlatformService.isDataless(path: path) {
            controller?.onDatalessAssetEncountered?(path, controller?.secondaryItemId)
            return
        }
        let allowHDR = (controller?.hdrDisplayMode != .sdrReference)
        let mipQueue = self.commandQueue
        secondaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let isHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)
            let probed = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
            let isOversized = max(probed?.width ?? 0, probed?.height ?? 0) > 8192
            let cg: CGImage?
            if isOversized {
                cg = isHDR
                    ? (MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: 8192) ?? MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 8192))
                    : MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 8192)
            } else {
                cg = isHDR
                    ? (MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path))
                    : MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
            }
            guard !Task.isCancelled, let cg else { return }
            let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 8192, asHDR: isHDR)
            guard !Task.isCancelled, let tex else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.secondaryTexture = tex
                self.secondaryIsSRGB = false
                self.secondaryIsHDR = (tex.pixelFormat == .rgba16Float)
                self.requestRender()
            }
        }
    }

    func clearSecondaryAsset() {
        secondaryDecodeTask?.cancel()
        secondaryTexture = nil
        secondaryIsSRGB = false
        secondaryIsHDR = false
        requestRender()
    }

    /// Re-rasterizes the currently loaded SVG immediately with `recolor` applied in memory
    /// at the current viewport + zoom pixel density without disturbing zoom/pan.
    func reloadSVGWithRecolor(path: String, recolor: SVGRecolorMode) {
        guard primaryPathLoaded == path, let dev = device else { return }
        svgDebounceWork?.cancel()
        primaryDecodeTask?.cancel()
        let zoom = controller?.zoomScale ?? 1.0
        let desiredPx = min(8192, max(1024, Int((max(bounds.width, bounds.height) * zoom * effectiveBackingScale).rounded())))
        let mipQueue = self.commandQueue
        primaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let cg: CGImage?
            if recolor != .original,
               let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: recolor)
            {
                cg = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: desiredPx)
            } else {
                cg = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: desiredPx)
            }
            guard !Task.isCancelled, let cg,
                  let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: desiredPx, asHDR: false)
            else { return }
            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path, self.controller?.svgRecolorMode == recolor else { return }
                self.primaryTexture = tex
                self.primaryIsSRGB = false
                self.primaryIsHDR = false
                self.lastSVGRasterTargetPx = max(cg.width, cg.height)
                self.controller?.imagePixelSize = CGSize(width: cg.width, height: cg.height)
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
            }
        }
    }

    /// Re-rasterizes SVG at crisp `zoomScale * backingScale` resolution when zoomed in,
    /// and wakes tile pyramid rendering when zoomed on >8192px gigapixel images.
    func scheduleDynamicSVGAndTileRefresh() {
        requestRender()
        guard let ctrl = controller, ctrl.isSVGAsset, let path = primaryPathLoaded, let dev = device else { return }
        let desiredPx = min(8192, max(1024, Int((max(bounds.width, bounds.height) * ctrl.zoomScale * effectiveBackingScale).rounded())))
        guard abs(desiredPx - lastSVGRasterTargetPx) > max(256, lastSVGRasterTargetPx / 4) else { return }

        let recolor = ctrl.svgRecolorMode
        let mipQueue = self.commandQueue
        svgDebounceWork?.cancel()
        let wi = DispatchWorkItem { [weak self] in
            Task.detached(priority: .userInitiated) {
                let cg: CGImage?
                if recolor != .original,
                   let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: recolor)
                {
                    cg = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: desiredPx)
                } else {
                    cg = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: desiredPx)
                }
                guard let cg,
                      let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: desiredPx, asHDR: false)
                else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.primaryPathLoaded == path, self.controller?.svgRecolorMode == recolor else { return }
                    self.primaryTexture = tex
                    self.lastSVGRasterTargetPx = desiredPx
                    self.requestRender()
                }
            }
        }
        svgDebounceWork = wi
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: wi)
    }

    fileprivate nonisolated static func makeMetalTexture(
        device: MTLDevice,
        commandQueue: MTLCommandQueue?,
        from cgImage: CGImage,
        maxDimension: Int,
        asHDR: Bool
    ) -> MTLTexture? {
        let srcW = max(1, cgImage.width)
        let srcH = max(1, cgImage.height)
        var w = srcW
        var h = srcH
        if maxDimension > 0 && max(srcW, srcH) > maxDimension {
            let ratio = Double(maxDimension) / Double(max(srcW, srcH))
            w = max(1, Int((Double(srcW) * ratio).rounded()))
            h = max(1, Int((Double(srcH) * ratio).rounded()))
        }

        if asHDR {
            let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()
            let bpr = w * 8
            var data = Data(count: h * bpr)
            let bi = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let drew: Bool = data.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 16, bytesPerRow: bpr, space: extP3, bitmapInfo: bi)
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: true)
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    data.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
                        }
                    }
                    if tex.mipmapLevelCount > 1, let q = commandQueue ?? device.makeCommandQueue(), let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
                        blit.generateMipmaps(for: tex)
                        blit.endEncoding()
                        cb.commit()
                    }
                    return tex
                }
            }
        }

        let bpr = w * 4
        var data = Data(count: h * bpr)
        let drew: Bool = data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = RenderColorSpace.makeP3BGRAContext(data: base, width: w, height: h, bytesPerRow: bpr)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: true)
        td.usage = [.shaderRead]
        td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
            }
        }
        if tex.mipmapLevelCount > 1, let q = commandQueue ?? device.makeCommandQueue(), let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
        }
        return tex
    }

    // MARK: - GPU Metal Compute Real-Time RGB + Luma Histogram

    func requestHistogramCompute() {
        guard let tex = primaryTexture,
              let dev = device,
              let queue = commandQueue
        else { return }

        if histogramComputePSO == nil {
            histogramComputePSO = MetalStagePipelineCache.shared.histogramPipeline(for: dev)
        }
        var chosenSlot: Int? = nil
        for offset in 0..<histogramBuffers.count {
            let idx = (histogramRingCursor + offset) % histogramBuffers.count
            if !histogramSlotBusy[idx] {
                chosenSlot = idx
                break
            }
        }
        guard let slotIdx = chosenSlot else { return }
        if histogramBuffers[slotIdx] == nil {
            histogramBuffers[slotIdx] = dev.makeBuffer(
                length: 1024 * MemoryLayout<UInt32>.stride,
                options: [.storageModeShared]
            )
        }
        guard let pso = histogramComputePSO,
              let buf = histogramBuffers[slotIdx],
              let cb = queue.makeCommandBuffer()
        else { return }

        histogramSlotBusy[slotIdx] = true
        histogramRingCursor = (slotIdx + 1) % histogramBuffers.count
        histogramRequestSeq &+= 1
        let reqSeq = histogramRequestSeq

        memset(buf.contents(), 0, 1024 * MemoryLayout<UInt32>.stride)
        guard let enc = cb.makeComputeCommandEncoder() else {
            histogramSlotBusy[slotIdx] = false
            return
        }
        enc.label = "StageHistogramCompute"
        enc.setComputePipelineState(pso)
        enc.setTexture(tex, index: 0)
        enc.setBuffer(buf, offset: 0, index: 0)

        let strideVal = max(1, max(tex.width, tex.height) / 512)
        let normHeadroom: Float = primaryIsHDR ? Float(max(1.0, currentEDRHeadroom)) : 1.0
        var p = SIMD4<Float>(Float(strideVal), normHeadroom, 0, 0)
        enc.setBytes(&p, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)

        let gridW = max(1, (tex.width + strideVal - 1) / strideVal)
        let gridH = max(1, (tex.height + strideVal - 1) / strideVal)
        let tgW = min(16, pso.threadExecutionWidth)
        let tgH = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tgW))
        let groupsW = max(1, (gridW + tgW - 1) / tgW)
        let groupsH = max(1, (gridH + tgH - 1) / tgH)
        enc.dispatchThreadgroups(
            MTLSize(width: groupsW, height: groupsH, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
        enc.endEncoding()

        let isHDRFlag = primaryIsHDR
        cb.addCompletedHandler { [weak self] _ in
            let ptr = buf.contents().bindMemory(to: UInt32.self, capacity: 1024)
            var r = [Float](repeating: 0, count: 256)
            var g = [Float](repeating: 0, count: 256)
            var b = [Float](repeating: 0, count: 256)
            var y = [Float](repeating: 0, count: 256)
            var peak: UInt32 = 1
            var totalSamples: UInt64 = 0
            for i in 0..<256 {
                let rv = ptr[i], gv = ptr[256 + i], bv = ptr[512 + i], yv = ptr[768 + i]
                totalSamples += UInt64(yv)
                // Ignore extreme 0 / 255 spikes when normalizing curve height so midtones remain readable
                if i > 2 && i < 253 {
                    peak = max(peak, max(max(rv, gv), max(bv, yv)))
                }
            }
            let invPeak = 1.0 / Float(max(1, peak))
            for i in 0..<256 {
                r[i] = min(1.0, Float(ptr[i]) * invPeak)
                g[i] = min(1.0, Float(ptr[256 + i]) * invPeak)
                b[i] = min(1.0, Float(ptr[512 + i]) * invPeak)
                y[i] = min(1.0, Float(ptr[768 + i]) * invPeak)
            }
            let hiClip = totalSamples > 0 ? Float(ptr[768 + 255]) / Float(totalSamples) : 0
            let shClip = totalSamples > 0 ? Float(ptr[768 + 0]) / Float(totalSamples) : 0
            let result = StageHistogramData(
                red: r, green: g, blue: b, luma: y,
                clippedHighlightsRatio: hiClip,
                clippedShadowsRatio: shClip,
                isHDR: isHDRFlag
            )
            DispatchQueue.main.async {
                guard let self else { return }
                if slotIdx < self.histogramSlotBusy.count {
                    self.histogramSlotBusy[slotIdx] = false
                }
                if reqSeq == self.histogramRequestSeq {
                    self.controller?.histogram = result
                }
            }
        }
        cb.commit()
    }

    // MARK: - 120Hz Metal Stage Render Pass

    private func onDisplayLinkTick() {
        guard needsRender || (controller?.showZebras == true) else {
            displayLink?.isPaused = true
            return
        }
        renderStageFrame()
        needsRender = (controller?.showZebras == true)
    }

    private func renderStageFrame() {
        guard let queue = commandQueue,
              bounds.width >= 2, bounds.height >= 2,
              let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer()
        else { return }

        let style = controller?.backdropStyle ?? .black
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        switch style {
        case .black, .checkerboard:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.006, green: 0.006, blue: 0.008, alpha: 1.0)
        case .midGray:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.214, green: 0.214, blue: 0.214, alpha: 1.0)
        case .lightGray:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.74, green: 0.74, blue: 0.75, alpha: 1.0)
        case .lightCanvas, .lightCheckerboard:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.8963, green: 0.8963, blue: 0.8963, alpha: 1.0)
        }

        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }

        let useEDR = (drawable.texture.pixelFormat == .rgba16Float)
        if useEDR && (edrBackdropPSO == nil || edrImagePSO == nil) {
            ensureEDRPipelinesIfNeeded()
        }
        // NEVER bind an SDR `.bgra8Unorm*` PSO onto an `.rgba16Float` EDR drawable (triggers Metal validation crash).
        let bgPSO = useEDR ? edrBackdropPSO : sdrBackdropPSO
        let imgPSO = useEDR ? edrImagePSO : sdrImagePSO
        if useEDR && bgPSO == nil && imgPSO == nil {
            enc.endEncoding()
            return
        }

        let scale = effectiveBackingScale
        let vw = Float(bounds.width)
        let vh = Float(bounds.height)
        let ctrl = controller
        let pxSize: CGSize = {
            if let c = ctrl, c.imagePixelSize.width > 0 && c.imagePixelSize.height > 0 {
                return c.imagePixelSize
            }
            if let t = primaryTexture {
                return CGSize(width: t.width, height: t.height)
            }
            return CGSize(width: 1, height: 1)
        }()

        let rotDeg = ctrl?.rotationDegrees ?? 0.0
        let zoom = ctrl?.zoomScale ?? 1.0
        let pan = ctrl?.panOffset ?? .zero
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: pxSize,
            viewportSize: bounds.size,
            backingScaleFactor: scale,
            rotationDegrees: rotDeg
        )
        let drawW = Float(max(1.0, metrics.unrotatedFittedPointSize.width * zoom))
        let drawH = Float(max(1.0, metrics.unrotatedFittedPointSize.height * zoom))
        let centerX = vw * 0.5 + Float(pan.width)
        let centerY = vh * 0.5 + Float(pan.height)

        let bgKind: Float = {
            switch ctrl?.backdropStyle ?? .black {
            case .black: return 0
            case .midGray: return 1
            case .lightGray: return 2
            case .checkerboard: return 3
            case .lightCanvas: return 4
            case .lightCheckerboard: return 5
            }
        }()
        let cmpKind: Float = {
            switch ctrl?.compareMode ?? .single {
            case .single: return 0
            case .splitWipe: return 1
            case .onionSkin: return 2
            case .difference: return 3
            }
        }()

        let isTile3x3 = ctrl?.tileMode3x3 == true
        let isPixelNearest = ctrl?.pixelArtNearest == true
        let tileOffset = ctrl?.tileOffset ?? .zero

        var uniforms = StageUniformsGPU(
            viewportAndScale: SIMD4<Float>(vw, vh, Float(scale), Float(CACurrentMediaTime().truncatingRemainder(dividingBy: 3600.0))),
            imageRect: SIMD4<Float>(centerX, centerY, drawW, drawH),
            uvSubRect: SIMD4<Float>(0, 0, 1, 1),
            colorParams: SIMD4<Float>(primaryIsSRGB ? 1 : 0, primaryIsHDR ? 1 : 0, secondaryIsSRGB ? 1 : 0, secondaryIsHDR ? 1 : 0),
            compareParams: SIMD4<Float>(cmpKind, ctrl?.splitPosition ?? 0.5, ctrl?.onionOpacity ?? 0.5, secondaryTexture != nil ? 1 : 0),
            toolParams: SIMD4<Float>(
                ctrl?.showZebras == true ? 1 : 0,
                ctrl?.showFocusPeaking == true ? 1 : 0,
                ctrl?.focusPeakingSensitivity ?? 0.45,
                bgKind
            ),
            edrParams: SIMD4<Float>(Float(currentEDRHeadroom), useEDR ? 1 : 0, Float(rotDeg * .pi / 180.0), 0),
            inspectParams: SIMD4<Float>(
                Float(ctrl?.channelMode.rawValue ?? 0),
                isTile3x3 ? 1 : 0,
                (ctrl?.showTileSeamCrosshair ?? true) ? 1 : 0,
                isPixelNearest ? 1 : 0
            ),
            tileParams: SIMD4<Float>(tileOffset.x, tileOffset.y, 0, 0)
        )

        if let bgPSO {
            enc.setRenderPipelineState(bgPSO)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if let imgPSO, let pTex = primaryTexture {
            let useNearest = isPixelNearest || (ctrl?.isOneToOneMode == true) || (zoom >= metrics.oneToOneZoomScale * 1.95)
            let activeSamp: MTLSamplerState?
            if isTile3x3 {
                activeSamp = useNearest ? (repeatNearestSampler ?? repeatLinearSampler ?? linearSampler) : (repeatLinearSampler ?? linearSampler)
            } else {
                activeSamp = useNearest ? (nearestSampler ?? linearSampler) : linearSampler
            }
            enc.setRenderPipelineState(imgPSO)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentTexture(pTex, index: 0)
            enc.setFragmentTexture(secondaryTexture ?? fallbackTex ?? pTex, index: 1)
            if let s = activeSamp { enc.setFragmentSamplerState(s, index: 0) }
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

            // Gigapixel >8192px multi-level mip & HDR (.rgba16Float) tiled detail overlay
            // Compatible with Split Wipe / Onion Skin / Difference Compare modes via full-image secondary UVs.
            if let pyramid = tiledPyramid,
               !isTile3x3,
               max(drawW, drawH) * Float(scale) > Float(max(pTex.width, pTex.height)) * 1.05
            {
                let rad = -Float(rotDeg * .pi / 180.0)
                let cs = cos(rad)
                let sn = sin(rad)
                let corners: [(Float, Float)] = [(0, 0), (vw, 0), (0, vh), (vw, vh)]
                var minU = Double.greatestFiniteMagnitude
                var maxU = -Double.greatestFiniteMagnitude
                var minV = Double.greatestFiniteMagnitude
                var maxV = -Double.greatestFiniteMagnitude
                for (sx, sy) in corners {
                    let dx = sx - centerX
                    let dy = sy - centerY
                    let lx = dx * cs - dy * sn
                    let ly = dx * sn + dy * cs
                    let u = Double(lx / max(1.0, drawW) + 0.5)
                    let v = Double(ly / max(1.0, drawH) + 0.5)
                    minU = min(minU, u)
                    maxU = max(maxU, u)
                    minV = min(minV, v)
                    maxV = max(maxV, v)
                }
                let visNorm = CGRect(
                    x: minU,
                    y: minV,
                    width: max(0.001, maxU - minU),
                    height: max(0.001, maxV - minV)
                )
                let drawPxSize = CGSize(width: CGFloat(drawW) * scale, height: CGFloat(drawH) * scale)
                let readyTiles = pyramid.visibleTiles(forNormalizedRect: visNorm, drawPixelSize: drawPxSize) { [weak self] in
                    DispatchQueue.main.async {
                        self?.requestRender()
                    }
                }
                for tile in readyTiles {
                    var tu = uniforms
                    tu.uvSubRect = tile.uvSubRect
                    tu.colorParams.x = 0.0 // tiles are always Display P3 / Extended Linear P3
                    tu.colorParams.y = tile.isHDR ? 1.0 : 0.0
                    tu.edrParams.w = 1.0 // tile overlay mode
                    enc.setVertexBytes(&tu, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
                    enc.setFragmentBytes(&tu, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
                    enc.setFragmentTexture(tile.texture, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
        }

        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Cursor-Anchored Mouse / Trackpad / Split-Wipe Interactions

    override func magnify(with event: NSEvent) {
        guard let ctrl = controller else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        ctrl.zoom(toScale: ctrl.zoomScale * factor, anchorInView: pt)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let ctrl = controller else { return }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let pt = convert(event.locationInWindow, from: nil)
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06)
            ctrl.zoom(toScale: ctrl.zoomScale * exp(delta), anchorInView: pt)
        } else if ctrl.zoomScale > 1.02 {
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            ctrl.setPan(CGSize(width: ctrl.panOffset.width + dx, height: ctrl.panOffset.height + dy))
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let ctrl = controller else { return }
        let pt = convert(event.locationInWindow, from: nil)

        if event.clickCount == 2 {
            ctrl.toggleOneToOne(anchorInView: pt)
            return
        }

        if ctrl.compareMode == .splitWipe {
            let splitX = CGFloat(ctrl.splitPosition) * bounds.width
            if abs(pt.x - splitX) <= 18.0 {
                isDraggingSplitHandle = true
                return
            }
        }

        isDraggingSplitHandle = false
        dragStartPoint = pt
        dragStartPan = ctrl.panOffset
    }

    override func mouseDragged(with event: NSEvent) {
        guard let ctrl = controller else { return }
        let pt = convert(event.locationInWindow, from: nil)

        if isDraggingSplitHandle {
            let frac = Float(max(0.02, min(0.98, pt.x / max(1.0, bounds.width))))
            ctrl.splitPosition = frac
            requestRender()
            return
        }

        if ctrl.tileMode3x3 && (ctrl.zoomScale <= 1.05 || event.modifierFlags.contains(.option)) {
            let dx = Float(pt.x - dragStartPoint.x)
            let dy = Float(pt.y - dragStartPoint.y)
            dragStartPoint = pt
            let scaleDenom = max(120.0, Float(min(bounds.width, bounds.height)) / 3.0)
            ctrl.adjustTileOffset(deltaU: -dx / scaleDenom, deltaV: -dy / scaleDenom)
            return
        }

        let dx = pt.x - dragStartPoint.x
        let dy = pt.y - dragStartPoint.y
        ctrl.setPan(CGSize(width: dragStartPan.width + dx, height: dragStartPan.height + dy))
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingSplitHandle = false
    }
}

// MARK: - SwiftUI Wrapper + Built-In Interactive Loupe Minimap & RGB Histogram HUD

private struct MetalMediaStageHostRepresentable: NSViewRepresentable {
    @ObservedObject var controller: MetalMediaStageController

    @MainActor
    final class Coordinator {
        struct RenderSyncSnapshot: Equatable {
            let controllerID: ObjectIdentifier
            let backdropStyle: StageBackdropStyle
            let hdrDisplayMode: WallHDRDisplayMode
            let compareMode: StageCompareMode
            let splitPosition: Float
            let onionOpacity: Float
            let showZebras: Bool
            let showFocusPeaking: Bool
            let focusPeakingSensitivity: Float
            let channelMode: StageChannelMode
            let pixelArtNearest: Bool
            let tileMode3x3: Bool
            let tileOffsetX: Float
            let tileOffsetY: Float
            let showTileSeamCrosshair: Bool
            let rotationDegrees: Double
        }

        var lastSnapshot: RenderSyncSnapshot?

        static func capture(_ controller: MetalMediaStageController) -> RenderSyncSnapshot {
            RenderSyncSnapshot(
                controllerID: ObjectIdentifier(controller),
                backdropStyle: controller.backdropStyle,
                hdrDisplayMode: controller.hdrDisplayMode,
                compareMode: controller.compareMode,
                splitPosition: controller.splitPosition,
                onionOpacity: controller.onionOpacity,
                showZebras: controller.showZebras,
                showFocusPeaking: controller.showFocusPeaking,
                focusPeakingSensitivity: controller.focusPeakingSensitivity,
                channelMode: controller.channelMode,
                pixelArtNearest: controller.pixelArtNearest,
                tileMode3x3: controller.tileMode3x3,
                tileOffsetX: controller.tileOffset.x,
                tileOffsetY: controller.tileOffset.y,
                showTileSeamCrosshair: controller.showTileSeamCrosshair,
                rotationDegrees: controller.rotationDegrees
            )
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MetalMediaStageNSView {
        let view = MetalMediaStageNSView(frame: .zero, controller: controller)
        context.coordinator.lastSnapshot = Coordinator.capture(controller)
        controller.attachStageView(view)
        return view
    }

    func updateNSView(_ nsView: MetalMediaStageNSView, context: Context) {
        let snapshot = Coordinator.capture(controller)
        let controllerChanged = (nsView.controller !== controller)
        if controllerChanged {
            nsView.controller = controller
            controller.attachStageView(nsView)
        }
        guard controllerChanged || context.coordinator.lastSnapshot != snapshot else {
            return
        }
        context.coordinator.lastSnapshot = snapshot
        nsView.syncFromController()
    }

    static func dismantleNSView(_ nsView: MetalMediaStageNSView, coordinator: Coordinator) {
        nsView.teardown()
    }
}

private struct MetalMediaStageOverlaysView: View {
    @ObservedObject var controller: MetalMediaStageController
    var loupeThumbnail: NSImage? = nil

    var body: some View {
        ZStack {
            // Bottom-left real-time Compute RGB + Luma Histogram HUD
            if controller.showHistogram {
                VStack {
                    Spacer()
                    HStack {
                        StageHistogramHUDView(data: controller.histogram)
                            .padding(14)
                        Spacer()
                    }
                }
                .allowsHitTesting(false)
            }

            // Bottom-right interactive Loupe navigation minimap (visible when zoomed past Fit)
            if controller.showLoupe && controller.zoomScale > 1.05 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        StageLoupeMinimapView(
                            controller: controller,
                            thumbnail: loupeThumbnail
                        )
                        .padding(14)
                    }
                }
            }
        }
    }
}

/// Unified high-performance Metal media stage for Lightbox static inspection and Compare 2.0.
/// Features: L2 shared-texture zero-flash handoff, cursor-anchored 1:1 zoom, >8192px tiled pyramid,
/// HDR/EDR `.rgba16Float`, Compute RGB histogram, clipping zebras, focus peaking, Loupe minimap,
/// and Split Wipe / Onion Skin / Difference comparison modes.
struct MetalMediaStageView: View {
    let controller: MetalMediaStageController
    var loupeThumbnail: NSImage? = nil

    var body: some View {
        ZStack {
            MetalMediaStageHostRepresentable(controller: controller)
            MetalMediaStageOverlaysView(controller: controller, loupeThumbnail: loupeThumbnail)
        }
    }
}

// MARK: - Real-Time RGB Histogram HUD View

struct StageHistogramHUDView: View {
    let data: StageHistogramData
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("RGB 直方图")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                if data.isHDR {
                    Text("HDR")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isDark ? .yellow : .orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                }
                Spacer()
                if data.clippedHighlightsRatio > 0.01 {
                    Text(String(format: "高光 %.1f%%", data.clippedHighlightsRatio * 100))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.red.opacity(0.9))
                }
                if data.clippedShadowsRatio > 0.01 {
                    Text(String(format: "暗部 %.1f%%", data.clippedShadowsRatio * 100))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(isDark ? Color.cyan.opacity(0.9) : Color.blue.opacity(0.9))
                }
            }

            Canvas { ctx, size in
                func drawChannel(_ bins: [Float], color: Color) {
                    guard bins.count == 256 else { return }
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: size.height))
                    for i in 0..<256 {
                        let x = CGFloat(i) / 255.0 * size.width
                        let y = size.height * (1.0 - CGFloat(min(1.0, max(0.0, bins[i]))))
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                    ctx.fill(path, with: .color(color))
                }
                drawChannel(data.luma, color: isDark ? .white.opacity(0.22) : .black.opacity(0.16))
                drawChannel(data.red, color: .red.opacity(0.42))
                drawChannel(data.green, color: .green.opacity(0.42))
                drawChannel(data.blue, color: .blue.opacity(0.42))
            }
            .frame(width: 204, height: 68)
        }
        .padding(10)
        .frame(width: 224)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}

// MARK: - Interactive Loupe Navigation Minimap

struct StageLoupeMinimapView: View {
    @ObservedObject var controller: MetalMediaStageController
    let thumbnail: NSImage?
    @ViewState private var lazyThumbnail: NSImage? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        let aspect = max(0.35, min(2.8, controller.imagePixelSize.width / max(1.0, controller.imagePixelSize.height)))
        let mapW: CGFloat = aspect >= 1.0 ? 148.0 : max(68.0, 112.0 * aspect)
        let mapH: CGFloat = aspect >= 1.0 ? max(64.0, 148.0 / aspect) : 112.0

        let visFracW = min(1.0, max(0.06, 1.0 / max(1.0, controller.zoomScale)))
        let visFracH = min(1.0, max(0.06, 1.0 / max(1.0, controller.zoomScale)))
        let boxW = mapW * visFracW
        let boxH = mapH * visFracH

        let fitW = max(1.0, controller.viewportSize.width * controller.zoomScale)
        let fitH = max(1.0, controller.viewportSize.height * controller.zoomScale)
        let normPanX = -controller.panOffset.width / fitW
        let normPanY = -controller.panOffset.height / fitH
        let boxCenterX = max(boxW * 0.5, min(mapW - boxW * 0.5, mapW * (0.5 + normPanX)))
        let boxCenterY = max(boxH * 0.5, min(mapH - boxH * 0.5, mapH * (0.5 + normPanY)))
        let activeThumb = thumbnail ?? lazyThumbnail
        let thumbTaskId = "\(controller.primaryItemId ?? "")|\(controller.primaryPath ?? "")|\(thumbnail != nil ? 1 : 0)"

        ZStack {
            if let thumb = activeThumb {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: mapW, height: mapH)
                    .clipped()
            } else {
                TroveGlassTokens.stageWellFill
                    .frame(width: mapW, height: mapH)
            }

            Rectangle()
                .strokeBorder(Color.accentColor, lineWidth: 1.75)
                .background(Color.accentColor.opacity(0.14))
                .frame(width: boxW, height: boxH)
                .position(x: boxCenterX, y: boxCenterY)
        }
        .frame(width: mapW, height: mapH)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 8, y: 3)
        .task(id: thumbTaskId) {
            guard thumbnail == nil, let path = controller.primaryPath, !path.isEmpty else {
                lazyThumbnail = nil
                return
            }
            let itemId = controller.primaryItemId ?? path
            if let hit = AsyncThumbnailCache.shared.cachedImage(itemId: itemId, maxPixel: 256) {
                lazyThumbnail = hit
                return
            }
            let decoded = await AsyncThumbnailCache.shared.loadThumbnail(itemId: itemId, path: path, maxPixel: 256)
            if !Task.isCancelled {
                lazyThumbnail = decoded
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let nx = max(0.0, min(1.0, val.location.x / max(1.0, mapW))) - 0.5
                    let ny = max(0.0, min(1.0, val.location.y / max(1.0, mapH))) - 0.5
                    controller.setPan(CGSize(width: -nx * fitW, height: -ny * fitH))
                }
        )
    }
}
