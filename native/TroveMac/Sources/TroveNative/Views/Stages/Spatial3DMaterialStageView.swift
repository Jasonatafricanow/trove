import AppKit
import Combine
import Foundation
import ImageIO
import Metal
import MetalKit
import ModelIO
import QuickLookUI
import SceneKit
import simd
import SwiftUI

// MARK: - Shared 3D / PBR Stage HDRI Lighting Environment

/// Shared environment state allowing any 360° HDRI asset inspected in Trove to be
/// applied live as the IBL lighting environment for 3D Model and PBR Material stages.
@MainActor
final class SpatialStageEnvironment: ObservableObject {
    static let shared = SpatialStageEnvironment()

    @Published private(set) var activeHDRIPath: String? = nil
    @Published private(set) var activeHDRITitle: String? = nil
    @Published var environmentExposureEV: Float = 0.0
    @Published var environmentIntensity: Float = 1.15

    private var cachedPath: String? = nil
    private var cachedImage: CGImage? = nil

    private init() {}

    func setActiveHDRI(path: String, title: String) {
        guard !path.isEmpty else { return }
        activeHDRIPath = path
        activeHDRITitle = title.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : title
        if cachedPath != path {
            cachedPath = nil
            cachedImage = nil
        }
    }

    func clearActiveHDRI() {
        activeHDRIPath = nil
        activeHDRITitle = nil
        cachedPath = nil
        cachedImage = nil
    }

    func isActiveHDRI(path: String) -> Bool {
        guard let cur = activeHDRIPath else { return false }
        return cur == path
    }

    func cachedEnvironmentCGImage(for path: String) -> CGImage? {
        guard cachedPath == path else { return nil }
        return cachedImage
    }

    func storeCachedEnvironmentCGImage(_ image: CGImage, for path: String) {
        guard activeHDRIPath == path else { return }
        cachedPath = path
        cachedImage = image
    }

    func loadActiveEnvironmentCGImage(maxPixelSize: Int = 1024) -> CGImage? {
        guard let path = activeHDRIPath, !path.isEmpty else { return nil }
        if cachedPath == path, let img = cachedImage {
            return img
        }
        if let img = Self.decodeEnvironmentCGImageOffThread(path: path, maxPixelSize: maxPixelSize) {
            cachedPath = path
            cachedImage = img
            return img
        }
        return nil
    }

    nonisolated static func decodeEnvironmentCGImageOffThread(path: String, maxPixelSize: Int = 1024) -> CGImage? {
        guard !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        if let img = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: maxPixelSize)
            ?? MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: maxPixelSize)
        {
            return img
        }
        let url = URL(fileURLWithPath: path)
        if url.pathExtension.lowercased() == "hdr" {
            return RadianceHDRDecoder.decodeToCGImage(url: url, maxPixel: maxPixelSize)
        }
        return nil
    }
}

// MARK: - Stage Mode, Load States & Options

enum Spatial3DStageMode: String, Equatable, Sendable {
    case pbrMaterial
    case hdri360
    case flat2DImage
    case datalessStub
    case model3D
    case gaussianSplat
}

enum PBRPrimitiveShape: String, CaseIterable, Identifiable, Sendable {
    case sphere
    case cube
    case plane

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sphere: return TroveL10n.t("spatial.pbr.shape.sphere", fallback: "材质球")
        case .cube: return TroveL10n.t("spatial.pbr.shape.cube", fallback: "立方体")
        case .plane: return TroveL10n.t("spatial.pbr.shape.plane", fallback: "平铺平面")
        }
    }
}

enum PBRChannelInspect: Int32, CaseIterable, Identifiable, Sendable {
    case final = 0
    case albedo = 1
    case normal = 2
    case roughness = 3
    case metallic = 4
    case ao = 5
    case emissive = 6

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .final: return "Final"
        case .albedo: return "Albedo"
        case .normal: return "Normal"
        case .roughness: return "Roughness"
        case .metallic: return "Metallic"
        case .ao: return "AO"
        case .emissive: return "Emissive"
        }
    }
}

enum PBRNamingStandard: String, CaseIterable, Identifiable, Sendable {
    case blender = "Blender"
    case unreal = "UE"
    case unity = "Unity"

    var id: String { rawValue }

    func filename(base: String, slot: String, ext: String) -> String {
        let cleanExt = ext.isEmpty ? "png" : ext.lowercased()
        switch self {
        case .blender:
            let suffix: String
            switch slot {
            case "albedo": suffix = "Color"
            case "normal": suffix = "NormalGL"
            case "roughness": suffix = "Roughness"
            case "metallic": suffix = "Metallic"
            case "ao": suffix = "AmbientOcclusion"
            case "orm": suffix = "ORM"
            case "emissive": suffix = "Emission"
            default: suffix = "Displacement"
            }
            return "\(base)_\(suffix).\(cleanExt)"
        case .unreal:
            let suffix: String
            switch slot {
            case "albedo": suffix = "BC"
            case "normal": suffix = "N"
            case "roughness": suffix = "R"
            case "metallic": suffix = "M"
            case "ao": suffix = "AO"
            case "orm": suffix = "ORM"
            case "emissive": suffix = "E"
            default: suffix = "H"
            }
            return "T_\(base)_\(suffix).\(cleanExt)"
        case .unity:
            let suffix: String
            switch slot {
            case "albedo": suffix = "Albedo"
            case "normal": suffix = "Normal"
            case "roughness": suffix = "Roughness"
            case "metallic": suffix = "Metallic"
            case "ao": suffix = "AO"
            case "orm": suffix = "ORM"
            case "emissive": suffix = "Emission"
            default: suffix = "Height"
            }
            return "\(base)_\(suffix).\(cleanExt)"
        }
    }
}

enum Model3DShadingMode: String, CaseIterable, Identifiable, Sendable {
    case shaded
    case wireframe
    case clay
    case normals

    var id: String { rawValue }

    var label: String {
        switch self {
        case .shaded: return TroveL10n.t("spatial.3d.mode.shaded", fallback: "材质")
        case .wireframe: return TroveL10n.t("spatial.3d.mode.wireframe", fallback: "线框")
        case .clay: return TroveL10n.t("spatial.3d.mode.clay", fallback: "白模")
        case .normals: return TroveL10n.t("spatial.3d.mode.normals", fallback: "法线")
        }
    }
}

enum HDRIViewMode: String, CaseIterable, Identifiable, Sendable {
    case sphere360
    case flat2D

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sphere360: return TroveL10n.t("spatial.hdri.view.sphere", fallback: "360° 球面")
        case .flat2D: return TroveL10n.t("spatial.hdri.view.flat2d", fallback: "2D 展开")
        }
    }
}

struct Spatial3DGeometryStats: Equatable, Sendable {
    let meshNodeCount: Int
    let triangleCount: Int
    let vertexCount: Int
    let materialCount: Int
    let animationCount: Int
    let maxAnimationDuration: Double
    let boundsWidth: Float
    let boundsHeight: Float
    let boundsDepth: Float

    var hasAnimations: Bool { animationCount > 0 && maxAnimationDuration > 0.01 }
}

enum Spatial3DLoadState: Equatable, Sendable {
    case loading
    case loaded(Spatial3DGeometryStats)
    case fallbackQuickLook(reason: String)
    case failed(reason: String)
}

struct SpatialKeyValue: Equatable, Sendable, Identifiable {
    let key: String
    let value: String
    var id: String { "\(key)=\(value)" }
}

struct SpatialPBRTextureSet: Equatable, Sendable {
    var albedo: String?
    var normal: String?
    var roughness: String?
    var metallic: String?
    var ao: String?
    var height: String?
    var emissive: String?
    var ormPacked: String?
    var roughnessUsesGreen: Bool = false
    var metallicUsesBlue: Bool = false

    var hasAnyRenderableTexture: Bool {
        albedo != nil || normal != nil || roughness != nil || metallic != nil
            || ao != nil || height != nil || emissive != nil || ormPacked != nil
    }

    var mapCount: Int {
        var unique = Set<String>()
        for path in [albedo, normal, roughness, metallic, ao, height, emissive, ormPacked].compactMap({ $0 }) where !path.isEmpty {
            unique.insert(path)
        }
        return unique.count
    }

    static func isORMFilename(_ path: String) -> Bool {
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.lowercased()
        let tokens = stem.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if tokens.contains("orm") || tokens.contains("arm") || tokens.contains("rma") {
            return true
        }
        return stem.contains("_orm") || stem.contains("_arm") || stem.contains("_rma")
            || stem.contains("occlusionroughnessmetallic")
            || stem.contains("metallicroughness")
    }

    static func isEmissiveToken(_ token: String) -> Bool {
        token.contains("emissive") || token.contains("emission") || token.contains("_emit") || token.contains("_glow")
    }

    static func from(members: [AssetMemberRecord], primaryURL: URL) -> SpatialPBRTextureSet {
        let primaryExt = primaryURL.pathExtension.lowercased()
        let primaryIsMaterialContainer = (primaryExt == "mtlx" || primaryExt == "sbsar")
        let base = AICoreMLSupport.PBRMaterialTexturePaths.fromMembers(
            members,
            fallbackPrimaryPath: primaryIsMaterialContainer ? nil : primaryURL.path
        )

        var set = SpatialPBRTextureSet(
            albedo: base.albedo,
            normal: base.normal,
            roughness: base.roughness,
            metallic: base.metallic,
            ao: base.ao,
            height: base.height,
            emissive: nil,
            ormPacked: nil,
            roughnessUsesGreen: false,
            metallicUsesBlue: false
        )

        var candidates: [(role: String, path: String)] = []
        for m in members where !m.isMissing {
            if let p = m.resolvedPath, !p.isEmpty {
                candidates.append((m.role.lowercased(), p))
            }
        }
        if !primaryIsMaterialContainer && !primaryURL.path.isEmpty {
            candidates.append(("primary", primaryURL.path))
        }

        for entry in candidates {
            let stem = URL(fileURLWithPath: entry.path).deletingPathExtension().lastPathComponent.lowercased()
            let token = entry.role + " " + stem
            if set.emissive == nil && (entry.role == "emissive" || entry.role == "emission" || isEmissiveToken(token)) {
                set.emissive = entry.path
                if set.albedo == entry.path && candidates.count > 1 {
                    set.albedo = nil
                }
            }
            if set.ormPacked == nil && (entry.role == "orm" || entry.role == "arm" || entry.role == "rma" || isORMFilename(entry.path)) {
                set.ormPacked = entry.path
                if set.albedo == entry.path && candidates.count > 1 {
                    set.albedo = nil
                }
            }
        }

        set.finalizeORMChannels()
        return set
    }

    mutating func finalizeORMChannels() {
        if let orm = ormPacked, !orm.isEmpty {
            if ao == nil { ao = orm }
            if roughness == nil {
                roughness = orm
                roughnessUsesGreen = true
            }
            if metallic == nil {
                metallic = orm
                metallicUsesBlue = true
            }
        }

        if let r = roughness, !r.isEmpty, Self.isORMFilename(r) {
            roughnessUsesGreen = true
        }
        if let m = metallic, !m.isEmpty, Self.isORMFilename(m) {
            metallicUsesBlue = true
        }
        // Shared texture across roughness and metallic (glTF / Unreal packed channel layout: R=AO, G=Roughness, B=Metallic)
        if let r = roughness, let m = metallic, !r.isEmpty, r == m {
            roughnessUsesGreen = true
            metallicUsesBlue = true
        }
    }
}

struct MaterialXInspectionResult: Equatable, Sendable {
    let version: String?
    let colorSpace: String?
    let materialNames: [String]
    let shaderTypes: [String]
    let nodeSummary: [String]
    let referencedImages: [String]
    let missingImages: [String]
    let scalarParams: [SpatialKeyValue]
    let resolvedMaps: SpatialPBRTextureSet
}

struct SubstanceArchiveInspectionResult: Equatable, Sendable {
    let fileSizeBytes: Int64
    let entryCount: Int
    let packageName: String?
    let graphNames: [String]
    let sampleEntries: [String]
    let embeddedPreviewData: Data?
}

enum SpatialPBRSourceState: Equatable, Sendable {
    case loading
    case textures(maps: SpatialPBRTextureSet, subtitle: String?)
    case materialXSummary(MaterialXInspectionResult)
    case substanceArchive(SubstanceArchiveInspectionResult)
}

enum SpatialSplatLoadState: Equatable, Sendable {
    case loading
    case loaded(summary: String)
    case failed(reason: String)
}

// MARK: - Unified Phase 3 D4 Spatial / PBR / HDRI / 3DGS Inspection Stage

struct Spatial3DMaterialStageView: View {
    let context: AssetStageContext
    let primaryURL: URL
    let onOpenQuickLook: (() -> Void)?
    let onOpenDefaultApp: (() -> Void)?
    let onToast: ((String, ToastSeverity) -> Void)?

    @ObservedObject private var stageEnv = SpatialStageEnvironment.shared
    @StateObject private var keyMonitorController = TroveLocalKeyMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Async mode & per-asset state (keyed by assetTaskKey so asset switches never flash stale state)
    @ViewState private var resolvedModeEntry: (key: String, mode: Spatial3DStageMode)? = nil
    @ViewState private var modelLoadEntry: (key: String, state: Spatial3DLoadState)? = nil
    @ViewState private var pbrSourceEntry: (key: String, state: SpatialPBRSourceState)? = nil
    @ViewState private var splatLoadEntry: (key: String, state: SpatialSplatLoadState)? = nil
    @ViewState private var hdriErrorEntry: (key: String, reason: String?)? = nil

    // PBR state
    @ViewState private var pbrShape: PBRPrimitiveShape = .sphere
    @ViewState private var pbrChannel: PBRChannelInspect = .final
    @ViewState private var pbrTiling: Float = 1.0
    @ViewState private var pbrFlipNormalY: Bool = false
    @ViewState private var pbrLightAzimuthDeg: Float = 42.0
    @ViewState private var pbrExportStandard: PBRNamingStandard = .blender
    @ViewState private var pbrIsLoading: Bool = false

    // HDRI 360 state
    @ViewState private var hdriExposureEV: Float = 0.0
    @ViewState private var hdriShowProbes: Bool = true
    @ViewState private var hdriViewMode: HDRIViewMode = .sphere360
    @ViewState private var hdriIsLoading: Bool = false

    // 3D Model state
    @ViewState private var modelShadingMode: Model3DShadingMode = .shaded
    @ViewState private var modelAutoRotate: Bool = false
    @ViewState private var modelIsAnimPlaying: Bool = true
    @ViewState private var modelResetCameraToken: Int = 0

    // 3DGS Splat state
    @ViewState private var splatPointSize: Float = 4.0
    @ViewState private var splatResetToken: Int = 0

    init(
        context: AssetStageContext,
        primaryURL: URL,
        onOpenQuickLook: (() -> Void)? = nil,
        onOpenDefaultApp: (() -> Void)? = nil,
        onToast: ((String, ToastSeverity) -> Void)? = nil
    ) {
        self.context = context
        self.primaryURL = primaryURL
        self.onOpenQuickLook = onOpenQuickLook
        self.onOpenDefaultApp = onOpenDefaultApp
        self.onToast = onToast
    }

    private var assetTaskKey: String {
        "\(context.itemId)|\(primaryURL.path)"
    }

    /// Pure in-memory mode resolution (zero disk I/O). Returns `nil` only for `.ply` and `.exr`
    /// which require an asynchronous off-thread header probe.
    private static func fastModeWithoutDiskIO(context: AssetStageContext, url: URL) -> Spatial3DStageMode? {
        if ICloudPlatformService.isDataless(path: url.path) {
            return .datalessStub
        }
        let ext = url.pathExtension.lowercased()
        if ext == "splat" || context.traits.contains(.gaussianSplat) {
            return .gaussianSplat
        }
        if ext == "exr" {
            // Always verify 2:1 equirectangular ratio off-thread so non-2:1 VFX EXR never falls into `.model3D`.
            return nil
        }
        if context.traits.contains(.hdri360) || ext == "hdr" {
            return .hdri360
        }
        if context.compoundKind == .pbrMaterialSet || context.traits.contains(.pbrMaterial) || ext == "mtlx" || ext == "sbsar" {
            return .pbrMaterial
        }
        if ext == "ply" {
            return nil
        }
        return .model3D
    }

    /// Zero-I/O active mode computed from pure metadata or the async `.task` probe cache.
    private var activeMode: Spatial3DStageMode? {
        if let fast = Self.fastModeWithoutDiskIO(context: context, url: primaryURL) {
            return fast
        }
        if let cached = resolvedModeEntry, cached.key == assetTaskKey {
            return cached.mode
        }
        return nil
    }

    private var effectiveModelLoadState: Spatial3DLoadState {
        if let entry = modelLoadEntry, entry.key == assetTaskKey {
            return entry.state
        }
        return .loading
    }

    private var effectivePBRSourceState: SpatialPBRSourceState {
        if let entry = pbrSourceEntry, entry.key == assetTaskKey {
            return entry.state
        }
        return .loading
    }

    private var effectiveSplatLoadState: SpatialSplatLoadState {
        if let entry = splatLoadEntry, entry.key == assetTaskKey {
            return entry.state
        }
        return .loading
    }

    private var effectiveHDRIError: String? {
        if let entry = hdriErrorEntry, entry.key == assetTaskKey {
            return entry.reason
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 10) {
            stageHeaderBar
            stageViewport
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
                )
            stageControlsBar
        }
        .padding(16)
        .task(id: assetTaskKey) {
            await resolveAssetStateAsync()
        }
        .onAppear {
            installKeyboardMonitor()
        }
        .onChange(of: assetTaskKey) { _, _ in
            updateKeyboardMonitorHandler()
        }
        .onChange(of: modelShadingMode) { _, _ in
            updateKeyboardMonitorHandler()
        }
        .onDisappear {
            keyMonitorController.detach()
        }
    }

    // MARK: - Async Mode & Material Container Resolution (Off Main Thread)

    @MainActor
    private func resolveAssetStateAsync() async {
        let key = assetTaskKey
        let url = primaryURL
        let ctx = context
        let ext = url.pathExtension.lowercased()

        // Reset transient per-asset toggles cleanly
        modelAutoRotate = false
        modelIsAnimPlaying = true
        modelResetCameraToken = 0
        pbrIsLoading = false
        hdriExposureEV = 0.0
        hdriViewMode = .sphere360
        hdriIsLoading = false
        hdriErrorEntry = (key, nil)

        // 1. Resolve mode off-main-thread for .ply / .exr
        let resolved: Spatial3DStageMode
        if let fast = Self.fastModeWithoutDiskIO(context: ctx, url: url) {
            resolved = fast
        } else {
            let probed = await Task.detached(priority: .userInitiated) { () -> Spatial3DStageMode in
                if ICloudPlatformService.isDataless(path: url.path) {
                    return .datalessStub
                }
                if ext == "ply" {
                    return GaussianSplatLoader.looksLikeGaussianPLY(url: url) ? .gaussianSplat : .model3D
                }
                if ext == "exr" {
                    return Self.isLikelyEquirectangularHDRIOffThread(url: url) ? .hdri360 : .flat2DImage
                }
                return .model3D
            }.value
            guard !Task.isCancelled else { return }
            resolvedModeEntry = (key, probed)
            resolved = probed
        }

        // 2. For PBR material mode, inspect .mtlx / .sbsar containers off-main-thread
        if resolved == .pbrMaterial {
            if ext == "mtlx" {
                pbrSourceEntry = (key, .loading)
                let result = await Task.detached(priority: .userInitiated) {
                    MaterialXParser.inspect(url: url)
                }.value
                guard !Task.isCancelled else { return }
                if result.resolvedMaps.hasAnyRenderableTexture {
                    let versionPart = result.version.map { "MaterialX v\($0)" } ?? "MaterialX"
                    let subtitle = TroveL10n.f(
                        "spatial.mtlx.loaded_maps_subtitle",
                        fallback: "%@ · 已绑定 %d 张同目录贴图",
                        versionPart,
                        result.resolvedMaps.mapCount
                    )
                    pbrSourceEntry = (key, .textures(maps: result.resolvedMaps, subtitle: subtitle))
                } else {
                    pbrSourceEntry = (key, .materialXSummary(result))
                }
            } else if ext == "sbsar" {
                pbrSourceEntry = (key, .loading)
                let result = await Task.detached(priority: .userInitiated) {
                    SubstanceArchiveInspector.inspect(url: url)
                }.value
                guard !Task.isCancelled else { return }
                pbrSourceEntry = (key, .substanceArchive(result))
            } else {
                let set = SpatialPBRTextureSet.from(members: ctx.members, primaryURL: url)
                pbrSourceEntry = (key, .textures(maps: set, subtitle: nil))
            }
        }

        updateKeyboardMonitorHandler()
    }

    private nonisolated static func isLikelyEquirectangularHDRIOffThread(url: URL) -> Bool {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let sz = MediaImageDecoder.probeOrientedPixelSize(atPath: url.path),
              sz.width > 0, sz.height > 0
        else { return false }
        let aspect = sz.width / sz.height
        return aspect >= 1.85 && aspect <= 2.15
    }

    // MARK: - Keyboard Shortcuts (W Wireframe / R Reset Camera)

    private func installKeyboardMonitor() {
        keyMonitorController.attach(makeKeyboardEventHandler())
    }

    private func updateKeyboardMonitorHandler() {
        keyMonitorController.updateHandler(makeKeyboardEventHandler())
    }

    private func makeKeyboardEventHandler() -> (NSEvent) -> NSEvent? {
        return { event in
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return event
            }
            if let responder = NSApp.keyWindow?.firstResponder {
                if responder is NSTextView || responder is NSTextField || responder.isKind(of: NSText.self) {
                    return event
                }
            }
            guard activeMode == .model3D else { return event }
            guard case .loaded = effectiveModelLoadState else { return event }

            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "w" {
                modelShadingMode = (modelShadingMode == .wireframe) ? .shaded : .wireframe
                return nil
            }
            if chars == "r" {
                modelResetCameraToken += 1
                return nil
            }
            return event
        }
    }

    // MARK: - Header

    private var stageHeaderBar: some View {
        HStack(spacing: 10) {
            Image(systemName: modeSymbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.cyan)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(context.name.isEmpty ? primaryURL.lastPathComponent : context.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(modeBadge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.18), in: Capsule())
                }

                headerSubtitleView
            }

            Spacer(minLength: 8)

            if let envTitle = stageEnv.activeHDRITitle,
               (activeMode == .model3D || activeMode == .pbrMaterial)
            {
                Button {
                    stageEnv.clearActiveHDRI()
                } label: {
                    Label(
                        TroveL10n.f("spatial.env.reset_with_title", fallback: "重置环境光（%@）", envTitle),
                        systemImage: "sun.max.trianglebadge.exclamationmark"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let onOpenQuickLook {
                Button {
                    onOpenQuickLook()
                } label: {
                    Image(systemName: "eye")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(TroveL10n.termQuickLook)
                .help(TroveL10n.termQuickLook)
            }

            if let onOpenDefaultApp {
                Button {
                    onOpenDefaultApp()
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(TroveL10n.t("stage.action.open_default", fallback: "外部应用打开"))
                .help(TroveL10n.t("stage.action.open_default", fallback: "外部应用打开"))
            }
        }
    }

    @ViewBuilder
    private var headerSubtitleView: some View {
        switch activeMode {
        case .model3D:
            switch effectiveModelLoadState {
            case .loading:
                Text(TroveL10n.t("spatial.3d.loading", fallback: "正在加载 3D 模型…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .loaded(let stats):
                Text(
                    TroveL10n.f(
                        "spatial.3d.header_stats",
                        fallback: "%d 网格 · %@ 三角面 · %@ 顶点",
                        stats.meshNodeCount,
                        TroveFormat.count(stats.triangleCount),
                        TroveFormat.count(stats.vertexCount)
                    )
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            case .fallbackQuickLook:
                Text(TroveL10n.t("spatial.3d.fallback.subtitle", fallback: "系统 QuickLook 预览模式"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .failed(let reason):
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

        case .gaussianSplat:
            switch effectiveSplatLoadState {
            case .loading:
                Text(TroveL10n.t("spatial.splat.loading", fallback: "正在解析 3DGS 高斯点云…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .loaded(let summary):
                Text(summary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            case .failed(let reason):
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

        case .pbrMaterial:
            if case .textures(_, let subtitle) = effectivePBRSourceState, let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let envTitle = stageEnv.activeHDRITitle {
                Text("IBL: \(envTitle)")
                    .font(.caption2)
                    .foregroundStyle(.mint.opacity(0.85))
                    .lineLimit(1)
            }

        case .hdri360:
            if stageEnv.isActiveHDRI(path: primaryURL.path) {
                Text(TroveL10n.t("spatial.hdri.active_env", fallback: "当前为 3D 环境光"))
                    .font(.caption2)
                    .foregroundStyle(.mint.opacity(0.85))
            }

        case .flat2DImage:
            Text(TroveL10n.t("spatial.exr.flat2d.subtitle", fallback: "非 2:1 全景高动态 EXR · 2D 曝光检视模式"))
                .font(.caption2)
                .foregroundStyle(.secondary)

        case .datalessStub:
            Text(TroveL10n.t("spatial.icloud.dataless_subtitle", fallback: "原文件位于 iCloud 云端，下载后可开启 3D / HDRI 交互预览"))
                .font(.caption2)
                .foregroundStyle(.secondary)

        case nil:
            Text(TroveL10n.t("spatial.probing", fallback: "正在识别资产格式…"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Main Viewport

    @ViewBuilder
    private var stageViewport: some View {
        switch activeMode {
        case nil:
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                ProgressView(TroveL10n.t("spatial.probing", fallback: "正在识别资产格式…"))
                    .controlSize(.regular)
            }

        case .pbrMaterial:
            switch effectivePBRSourceState {
            case .loading:
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    ProgressView(TroveL10n.t("spatial.pbr.loading", fallback: "正在解析 PBR 材质贴图…"))
                        .controlSize(.regular)
                }

            case .textures(let maps, _):
                ZStack {
                    MetalPBRMaterialViewport(
                        maps: maps,
                        shape: pbrShape,
                        channel: pbrChannel,
                        tiling: pbrTiling,
                        flipNormalY: pbrFlipNormalY,
                        lightAzimuthDeg: pbrLightAzimuthDeg,
                        envHDRIPath: stageEnv.activeHDRIPath,
                        onLoadingChanged: { loading in
                            pbrIsLoading = loading
                        }
                    )

                    if pbrIsLoading {
                        ProgressView(TroveL10n.t("spatial.pbr.loading_textures", fallback: "正在解码贴图…"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .troveDarkStageGlassPill(interactive: false)
                    }
                }

            case .materialXSummary(let info):
                MaterialXSummaryCardView(
                    url: primaryURL,
                    info: info,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )

            case .substanceArchive(let info):
                SubstanceArchiveCardView(
                    url: primaryURL,
                    info: info,
                    onOpenQuickLook: onOpenQuickLook,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )
            }

        case .hdri360:
            if let err = effectiveHDRIError {
                SpatialLoadErrorCardView(
                    url: primaryURL,
                    reason: err,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )
            } else {
                let currentKey = assetTaskKey
                ZStack {
                    MetalHDRI360Viewport(
                        hdriURL: primaryURL,
                        exposureEV: hdriExposureEV,
                        showLightProbes: hdriShowProbes,
                        viewMode: hdriViewMode,
                        onLoadingChanged: { loading in
                            hdriIsLoading = loading
                        },
                        onLoadFailed: { reason in
                            hdriErrorEntry = (currentKey, reason)
                        }
                    )

                    if hdriIsLoading {
                        ProgressView(TroveL10n.t("spatial.hdri.loading", fallback: "正在解码 32-bit HDRI…"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .troveDarkStageGlassPill(interactive: false)
                    }
                }
            }

        case .flat2DImage:
            if let err = effectiveHDRIError {
                SpatialLoadErrorCardView(
                    url: primaryURL,
                    reason: err,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )
            } else {
                let currentKey = assetTaskKey
                ZStack {
                    MetalHDRI360Viewport(
                        hdriURL: primaryURL,
                        exposureEV: hdriExposureEV,
                        showLightProbes: false,
                        viewMode: .flat2D,
                        onLoadingChanged: { loading in
                            hdriIsLoading = loading
                        },
                        onLoadFailed: { reason in
                            hdriErrorEntry = (currentKey, reason)
                        }
                    )

                    if hdriIsLoading {
                        ProgressView(TroveL10n.t("spatial.exr.loading", fallback: "正在解码 2D EXR 图像…"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .troveDarkStageGlassPill(interactive: false)
                    }
                }
            }

        case .datalessStub:
            VStack(spacing: 14) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 42))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("spatial.icloud.dataless_title", fallback: "原文件尚未下载到本地（iCloud 云端占位）"))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(TroveL10n.t("spatial.icloud.dataless_body", fallback: "为避免自动触发 iCloud 下载风暴，请在底部点按「下载原文件」后再进行 3D / HDRI 渲染。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))

        case .model3D:
            let currentKey = assetTaskKey
            switch effectiveModelLoadState {
            case .fallbackQuickLook(let reason):
                SpatialQuickLookFallbackView(
                    url: primaryURL,
                    reason: reason,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )

            case .failed(let reason):
                SpatialLoadErrorCardView(
                    url: primaryURL,
                    reason: reason,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )

            case .loading, .loaded:
                ZStack {
                    SpatialEnhanced3DViewport(
                        modelURL: primaryURL,
                        shadingMode: modelShadingMode,
                        autoRotate: modelAutoRotate && !reduceMotion,
                        isAnimationPlaying: modelIsAnimPlaying,
                        resetCameraToken: modelResetCameraToken,
                        reduceMotion: reduceMotion,
                        envHDRIPath: stageEnv.activeHDRIPath,
                        onLoadStateChanged: { state in
                            modelLoadEntry = (currentKey, state)
                        }
                    )

                    if case .loading = effectiveModelLoadState {
                        ProgressView(TroveL10n.t("spatial.3d.loading", fallback: "正在加载 3D 模型…"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .troveDarkStageGlassPill(interactive: false)
                    }

                    if case .loaded(let stats) = effectiveModelLoadState {
                        VStack {
                            Spacer()
                            HStack {
                                Spatial3DGeometryHUDPill(stats: stats)
                                Spacer()
                            }
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                    }
                }
            }

        case .gaussianSplat:
            let currentKey = assetTaskKey
            switch effectiveSplatLoadState {
            case .failed(let reason):
                SpatialQuickLookFallbackView(
                    url: primaryURL,
                    reason: reason,
                    onOpenDefaultApp: onOpenDefaultApp,
                    onRevealInFinder: { revealInFinder(primaryURL) }
                )

            case .loading, .loaded:
                ZStack {
                    MetalGaussianSplatViewport(
                        splatURL: primaryURL,
                        pointSize: splatPointSize,
                        resetCameraToken: splatResetToken,
                        onLoadStateChanged: { state in
                            splatLoadEntry = (currentKey, state)
                        }
                    )

                    if case .loading = effectiveSplatLoadState {
                        ProgressView(TroveL10n.t("spatial.splat.loading", fallback: "正在解析 3DGS 高斯点云…"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .troveDarkStageGlassPill(interactive: false)
                    }
                }
            }
        }
    }

    // MARK: - Bottom Control Bar

    @ViewBuilder
    private var stageControlsBar: some View {
        ViewThatFits(in: .horizontal) {
            stageControlsContent
            ScrollView(.horizontal, showsIndicators: false) {
                stageControlsContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
    }

    @ViewBuilder
    private var stageControlsContent: some View {
        HStack(spacing: 12) {
            switch activeMode {
            case nil:
                Spacer()
                Text(TroveL10n.t("spatial.probing", fallback: "正在识别资产格式…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()

            case .pbrMaterial:
                if case .textures(let maps, _) = effectivePBRSourceState {
                    Picker("", selection: $pbrShape) {
                        ForEach(PBRPrimitiveShape.allCases) { s in
                            Text(s.label).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)

                    Picker(TroveL10n.t("spatial.pbr.channel", fallback: "通道"), selection: $pbrChannel) {
                        ForEach(PBRChannelInspect.allCases) { ch in
                            Text(ch.label).tag(ch)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 132)

                    HStack(spacing: 6) {
                        Text(TroveL10n.f("spatial.pbr.tiling", fallback: "平铺 %.0f×", pbrTiling))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                            .frame(minWidth: 54, alignment: .leading)
                        Slider(value: $pbrTiling, in: 1.0...4.0, step: 1.0)
                            .frame(width: 72)
                    }

                    HStack(spacing: 5) {
                        Image(systemName: "sun.max")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(String(format: "%.0f°", pbrLightAzimuthDeg))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                            .frame(width: 32, alignment: .leading)
                        Slider(value: $pbrLightAzimuthDeg, in: 0.0...360.0, step: 5.0)
                            .frame(width: 78)
                    }
                    .help(TroveL10n.t("spatial.pbr.light_azimuth.help", fallback: "旋转主光源方位角（也可按住 ⌥ 拖拽画布）"))

                    Toggle(isOn: $pbrFlipNormalY) {
                        Text(TroveL10n.t("spatial.pbr.flip_normal_y", fallback: "法线 Y 翻转"))
                            .font(.caption)
                    }
                    .toggleStyle(.checkbox)
                    .help(TroveL10n.t("spatial.pbr.flip_normal_y.help", fallback: "切换 OpenGL (+Y) 与 DirectX (-Y) 法线贴图绿色通道方向"))

                    Spacer(minLength: 4)

                    Picker("", selection: $pbrExportStandard) {
                        ForEach(PBRNamingStandard.allCases) { std in
                            Text(std.rawValue).tag(std)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 92)

                    Button {
                        exportPBRPackage(maps: maps)
                    } label: {
                        Label(TroveL10n.t("spatial.pbr.export_pack", fallback: "规范命名导出…"), systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Text(TroveL10n.t("spatial.pbr.container_hint", fallback: "程序化材质容器不含离线烘焙贴图时，展示节点与归档元数据"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button {
                        revealInFinder(primaryURL)
                    } label: {
                        Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let onOpenDefaultApp {
                        Button {
                            onOpenDefaultApp()
                        } label: {
                            Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

            case .hdri360:
                Picker("", selection: $hdriViewMode) {
                    ForEach(HDRIViewMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                HStack(spacing: 6) {
                    Text(TroveL10n.f("spatial.hdri.exposure", fallback: "曝光 %+.1f EV", hdriExposureEV))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .frame(minWidth: 84, alignment: .leading)
                    Slider(value: $hdriExposureEV, in: -4.0...4.0, step: 0.1)
                        .frame(width: 140)
                    Button("0 EV") { hdriExposureEV = 0 }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Toggle(isOn: $hdriShowProbes) {
                    Text(TroveL10n.t("spatial.hdri.probes", fallback: "镀铬 / 漫反射光照探针"))
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .toggleStyle(.checkbox)

                Spacer(minLength: 4)

                let isActive = stageEnv.isActiveHDRI(path: primaryURL.path)
                Button {
                    if isActive {
                        stageEnv.clearActiveHDRI()
                        onToast?(TroveL10n.t("spatial.hdri.toast.reset_env", fallback: "已恢复默认 3D 影棚环境光"), .info)
                    } else {
                        stageEnv.setActiveHDRI(
                            path: primaryURL.path,
                            title: context.name.isEmpty ? primaryURL.lastPathComponent : context.name
                        )
                        onToast?(TroveL10n.t("spatial.hdri.toast.set_env", fallback: "已设为 3D 舞台环境光 (IBL)"), .success)
                    }
                } label: {
                    Label(
                        isActive
                            ? TroveL10n.t("spatial.hdri.active_env", fallback: "当前为 3D 环境光")
                            : TroveL10n.t("spatial.hdri.set_as_env", fallback: "设为 3D 舞台环境光"),
                        systemImage: isActive ? "checkmark.circle.fill" : "sun.max.fill"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(isActive ? .green : .accentColor)
                .controlSize(.small)

            case .flat2DImage:
                HStack(spacing: 6) {
                    Text(TroveL10n.f("spatial.hdri.exposure", fallback: "曝光 %+.1f EV", hdriExposureEV))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .frame(minWidth: 84, alignment: .leading)
                    Slider(value: $hdriExposureEV, in: -4.0...4.0, step: 0.1)
                        .frame(width: 140)
                    Button("0 EV") { hdriExposureEV = 0 }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Spacer(minLength: 4)

                Text(TroveL10n.t("spatial.exr.flat2d.hint", fallback: "线性 32-bit 浮点 EXR 2D 预览"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

            case .datalessStub:
                Text(TroveL10n.t("spatial.icloud.dataless_footer", fallback: "iCloud 云端文件未下载到本地，已暂停自动解析"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button {
                    revealInFinder(primaryURL)
                } label: {
                    Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

            case .model3D:
                switch effectiveModelLoadState {
                case .loaded(let stats):
                    Picker("", selection: $modelShadingMode) {
                        ForEach(Model3DShadingMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)

                    Button {
                        modelResetCameraToken += 1
                    } label: {
                        Label(TroveL10n.t("spatial.3d.reset_view", fallback: "复位视角"), systemImage: "arrow.counterclockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(TroveL10n.t("spatial.3d.reset_view.help", fallback: "复位默认影棚视角（快捷键 R 或双击画布）"))

                    Button {
                        modelAutoRotate.toggle()
                    } label: {
                        Label(TroveL10n.t("spatial.3d.turntable", fallback: "自动旋转"), systemImage: "rotate.3d")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .tint(modelAutoRotate ? .accentColor : nil)
                    .controlSize(.small)
                    .help(TroveL10n.t("spatial.3d.turntable.help", fallback: "开启或关闭 360° 转台自动旋转（拖拽时自动暂停）"))

                    if stats.hasAnimations {
                        Button {
                            modelIsAnimPlaying.toggle()
                        } label: {
                            Label(
                                modelIsAnimPlaying
                                    ? TroveL10n.t("spatial.3d.anim.pause", fallback: "暂停动画")
                                    : TroveL10n.t("spatial.3d.anim.play", fallback: "播放动画"),
                                systemImage: modelIsAnimPlaying ? "pause.fill" : "play.fill"
                            )
                            .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .tint(modelIsAnimPlaying ? .accentColor : nil)
                        .controlSize(.small)
                    }

                    Spacer(minLength: 4)

                    Text(TroveL10n.t("spatial.3d.hint_shortcuts", fallback: "拖拽旋转 · 滚轮缩放 · 双击 / R 复位 · W 线框"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                case .loading:
                    Spacer()
                    Text(TroveL10n.t("spatial.3d.hint", fallback: "左键轨道旋转 · 滚轮缩放 · 双击复位视角"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()

                case .fallbackQuickLook, .failed:
                    Text(TroveL10n.t("spatial.3d.fallback.footer_hint", fallback: "原生交互支持 GLB / glTF / USDZ / OBJ / STL / DAE / SCN / PLY / ABC"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button {
                        revealInFinder(primaryURL)
                    } label: {
                        Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let onOpenDefaultApp {
                        Button {
                            onOpenDefaultApp()
                        } label: {
                            Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

            case .gaussianSplat:
                HStack(spacing: 6) {
                    Text(TroveL10n.f("spatial.splat.point_size", fallback: "点径 %.1f px", splatPointSize))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .frame(minWidth: 74, alignment: .leading)
                    Slider(value: $splatPointSize, in: 1.5...10.0, step: 0.5)
                        .frame(width: 120)
                }

                Button {
                    splatResetToken += 1
                } label: {
                    Label(TroveL10n.t("spatial.3d.reset_view", fallback: "复位视角"), systemImage: "arrow.counterclockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Text(TroveL10n.t("spatial.splat.hint", fallback: "左键旋转 · 右键/⇧拖拽平移 · 滚轮缩放 · 双击复位（180k 点云上限保护）"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var modeSymbol: String {
        switch activeMode {
        case .pbrMaterial: return "circle.hexagongrid.fill"
        case .hdri360: return "globe.americas.fill"
        case .flat2DImage: return "photo.on.rectangle.angled"
        case .datalessStub: return "icloud.and.arrow.down"
        case .model3D, nil: return "cube.transparent"
        case .gaussianSplat: return "sparkles"
        }
    }

    private var modeBadge: String {
        switch activeMode {
        case .pbrMaterial: return TroveL10n.t("spatial.badge.pbr", fallback: "PBR 材质球")
        case .hdri360: return TroveL10n.t("spatial.badge.hdri", fallback: "360° HDRI")
        case .flat2DImage: return TroveL10n.t("spatial.badge.exr2d", fallback: "2D EXR")
        case .datalessStub: return TroveL10n.t("spatial.badge.icloud_stub", fallback: "iCloud 云端")
        case .model3D, nil: return TroveL10n.t("spatial.badge.model3d", fallback: "3D 模型")
        case .gaussianSplat: return TroveL10n.t("spatial.badge.splat", fallback: "3DGS 点云快速预览（180k）")
        }
    }

    private func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func exportPBRPackage(maps: SpatialPBRTextureSet) {
        guard let destRoot = TroveFilePanel.chooseDirectory(
            title: TroveL10n.f(
                "spatial.pbr.export.panel_title",
                fallback: "选择 PBR 规范命名导出目标目录（%@）",
                pbrExportStandard.rawValue
            )
        ) else { return }

        let rawBase = (context.name.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : context.name)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = rawBase.isEmpty ? "Material" : rawBase
        let std = pbrExportStandard

        let ormCanonical: String? = {
            guard let orm = maps.ormPacked, !orm.isEmpty else { return nil }
            return URL(fileURLWithPath: orm).standardizedFileURL.path
        }()
        var entries: [(slot: String, path: String?)] = [
            ("albedo", maps.albedo),
            ("normal", maps.normal),
        ]
        if let orm = maps.ormPacked, !orm.isEmpty {
            entries.append(("orm", orm))
        }
        // Only export separate Roughness / Metallic / AO maps if they are distinct files from packed ORM.
        for (slot, rawPath) in [("roughness", maps.roughness), ("metallic", maps.metallic), ("ao", maps.ao)] {
            if let p = rawPath, !p.isEmpty {
                let canon = URL(fileURLWithPath: p).standardizedFileURL.path
                if ormCanonical == nil || canon != ormCanonical {
                    entries.append((slot, p))
                }
            }
        }
        entries.append(("height", maps.height))
        entries.append(("emissive", maps.emissive))

        let packDir = destRoot.appendingPathComponent("\(baseName)_\(std.rawValue)", isDirectory: true)
        let toastCallback = onToast
        Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: packDir, withIntermediateDirectories: true)
                var exported = 0
                var copiedSources = Set<String>()
                for entry in entries {
                    guard let srcPath = entry.path, !srcPath.isEmpty,
                          !ICloudPlatformService.isDataless(path: srcPath),
                          fm.fileExists(atPath: srcPath)
                    else { continue }
                    let canonPath = URL(fileURLWithPath: srcPath).standardizedFileURL.path
                    guard copiedSources.insert(canonPath).inserted else { continue }
                    let srcURL = URL(fileURLWithPath: srcPath)
                    let dstName = std.filename(base: baseName, slot: entry.slot, ext: srcURL.pathExtension)
                    let dstURL = packDir.appendingPathComponent(dstName)
                    if fm.fileExists(atPath: dstURL.path) {
                        try fm.removeItem(at: dstURL)
                    }
                    try fm.copyItem(at: srcURL, to: dstURL)
                    exported += 1
                }
                let finalExported = exported
                await MainActor.run {
                    if finalExported > 0 {
                        NSWorkspace.shared.activateFileViewerSelecting([packDir])
                        toastCallback?(
                            TroveL10n.f(
                                "spatial.pbr.export.success",
                                fallback: "已按 %@ 规范导出 %d 张贴图至 %@",
                                std.rawValue,
                                finalExported,
                                packDir.lastPathComponent
                            ),
                            .success
                        )
                    } else {
                        toastCallback?(TroveL10n.t("spatial.pbr.export.empty", fallback: "没有可导出的本地 PBR 贴图文件"), .warning)
                    }
                }
            } catch {
                let errMsg = error.localizedDescription
                await MainActor.run {
                    toastCallback?(
                        TroveL10n.f("spatial.pbr.export.failed", fallback: "PBR 导出失败：%@", errMsg),
                        .error
                    )
                }
            }
        }
    }
}

// MARK: - Compact 3D Geometry HUD Pill

private struct Spatial3DGeometryHUDPill: View, Equatable {
    let stats: Spatial3DGeometryStats

    var body: some View {
        HStack(spacing: 10) {
            hudMetric(
                label: TroveL10n.t("spatial.hud.bounds", fallback: "包围盒"),
                value: String(format: "%.2f × %.2f × %.2f", stats.boundsWidth, stats.boundsHeight, stats.boundsDepth)
            )
            divider
            hudMetric(
                label: TroveL10n.t("spatial.hud.tris", fallback: "三角面"),
                value: TroveFormat.count(stats.triangleCount)
            )
            divider
            hudMetric(
                label: TroveL10n.t("spatial.hud.verts", fallback: "顶点"),
                value: TroveFormat.count(stats.vertexCount)
            )
            divider
            hudMetric(
                label: TroveL10n.t("spatial.hud.mats", fallback: "材质"),
                value: "\(stats.materialCount)"
            )
            if stats.animationCount > 0 {
                divider
                hudMetric(
                    label: TroveL10n.t("spatial.hud.anims", fallback: "动画"),
                    value: "\(stats.animationCount)"
                )
            }
        }
        .font(.caption2.monospacedDigit())
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.18))
            .frame(width: 1, height: 10)
    }

    private func hudMetric(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(.primary)
                .fontWeight(.medium)
        }
    }
}

// MARK: - Native 3D Fallback Metadata & Embedded Thumbnail Inspector

private struct Spatial3DFallbackMetadata: @unchecked Sendable {
    let formatBadge: String
    let fileSizeBytes: Int64
    let details: [SpatialKeyValue]
    let extensionsUsed: [String]
    let embeddedThumbnail: NSImage?
    let prefersMetadataCard: Bool
}

private enum Spatial3DFallbackInspector {
    private static let genericQuickLookExts: Set<String> = ["fbx", "blend", "c4d", "3mf", "vdb", "max", "ma", "mb", "zpr", "ztl", "glb", "gltf"]

    static func inspect(url: URL) -> Spatial3DFallbackMetadata {
        let ext = url.pathExtension.lowercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        var details: [SpatialKeyValue] = []
        var extensionsUsed: [String] = []
        var thumb: NSImage? = nil
        var formatBadge = ext.uppercased()

        if size > 0 {
            details.append(SpatialKeyValue(key: "文件大小", value: TroveFormat.formatStorageBytes(size)))
        }

        guard !ICloudPlatformService.isDataless(path: url.path) else {
            return Spatial3DFallbackMetadata(
                formatBadge: formatBadge,
                fileSizeBytes: size,
                details: details,
                extensionsUsed: [],
                embeddedThumbnail: nil,
                prefersMetadataCard: true
            )
        }

        switch ext {
        case "glb", "gltf":
            formatBadge = (ext == "glb") ? "glTF 2.0 Binary (GLB)" : "glTF 2.0 JSON"
            if let json = readGLTFJSON(url: url, isGLB: ext == "glb") {
                if let asset = json["asset"] as? [String: Any] {
                    if let ver = asset["version"] as? String {
                        details.append(SpatialKeyValue(key: "glTF 版本", value: ver))
                    }
                    if let gen = asset["generator"] as? String, !gen.isEmpty {
                        details.append(SpatialKeyValue(key: "导出工具", value: gen))
                    }
                }
                if let meshes = json["meshes"] as? [Any] {
                    details.append(SpatialKeyValue(key: "网格数 (Meshes)", value: "\(meshes.count)"))
                }
                if let mats = json["materials"] as? [Any] {
                    details.append(SpatialKeyValue(key: "材质数 (Materials)", value: "\(mats.count)"))
                }
                if let texs = json["textures"] as? [Any] {
                    details.append(SpatialKeyValue(key: "贴图数 (Textures)", value: "\(texs.count)"))
                }
                if let nodes = json["nodes"] as? [Any] {
                    details.append(SpatialKeyValue(key: "节点数 (Nodes)", value: "\(nodes.count)"))
                }
                if let anims = json["animations"] as? [Any], !anims.isEmpty {
                    details.append(SpatialKeyValue(key: "动画轨道", value: "\(anims.count)"))
                }
                if let exts = json["extensionsUsed"] as? [String] {
                    extensionsUsed = exts
                }
            }

        case "3mf":
            formatBadge = "3D Manufacturing Format (.3mf)"
            let entries = ZipEmbeddedDecoder.listEntries(atPath: url.path, maxEntries: 256)
            details.append(SpatialKeyValue(key: "包内条目", value: "\(entries.count)"))
            let modelEntries = entries.filter { $0.name.lowercased().hasSuffix(".model") }
            if !modelEntries.isEmpty {
                details.append(SpatialKeyValue(key: "3D 模型组件", value: "\(modelEntries.count)"))
            }
            if let thumbEntry = entries.first(where: {
                let low = $0.name.lowercased()
                return !($0.isDirectory) && (low.contains("thumbnail") || low.contains("preview")) && (low.hasSuffix(".png") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg"))
            }), let data = ZipEmbeddedDecoder.extractEntryData(atPath: url.path, entryName: thumbEntry.name, maxBytes: 8 * 1024 * 1024),
               let cg = MediaImageDecoder.loadCGImage(fromData: data, maxPixelSize: 1024)
            {
                thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }

        case "blend":
            formatBadge = "Blender Scene (.blend)"
            if let fh = try? FileHandle(forReadingFrom: url),
               let hdr = try? fh.read(upToCount: 16)
            {
                try? fh.close()
                if hdr.count >= 12, String(bytes: hdr.prefix(7), encoding: .ascii) == "BLENDER" {
                    let ptrBits = (hdr[7] == UInt8(ascii: "-")) ? "64-bit" : "32-bit"
                    let verRaw = String(bytes: hdr[9..<12], encoding: .ascii) ?? ""
                    let verPretty = verRaw.count == 3 ? "v\(verRaw.prefix(1)).\(verRaw.dropFirst())" : verRaw
                    details.append(SpatialKeyValue(key: "Blender 版本", value: verPretty))
                    details.append(SpatialKeyValue(key: "架构", value: ptrBits))
                } else if hdr.count >= 4, hdr[0] == 0x28, hdr[1] == 0xB5, hdr[2] == 0x2F, hdr[3] == 0xFD {
                    details.append(SpatialKeyValue(key: "压缩格式", value: "Zstandard (.blend)"))
                } else if hdr.count >= 2, hdr[0] == 0x1F, hdr[1] == 0x8B {
                    details.append(SpatialKeyValue(key: "压缩格式", value: "Gzip (.blend)"))
                }
            }

        case "fbx":
            formatBadge = "Autodesk FBX (.fbx)"
            if let fh = try? FileHandle(forReadingFrom: url),
               let hdr = try? fh.read(upToCount: 32)
            {
                try? fh.close()
                if hdr.count >= 27, String(bytes: hdr.prefix(18), encoding: .ascii) == "Kaydara FBX Binary" {
                    let ver = hdr.subdata(in: 23..<27).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                    details.append(SpatialKeyValue(key: "编码", value: "Binary FBX"))
                    details.append(SpatialKeyValue(key: "FBX 版本", value: String(format: "v%.1f (%u)", Double(ver) / 1000.0, ver)))
                } else {
                    details.append(SpatialKeyValue(key: "编码", value: "ASCII FBX"))
                }
            }

        case "c4d":
            formatBadge = "Cinema 4D Project (.c4d)"
            details.append(SpatialKeyValue(key: "格式说明", value: "Maxon Cinema 4D 专有工程文件"))

        case "vdb":
            formatBadge = "OpenVDB Volume (.vdb)"
            if let fh = try? FileHandle(forReadingFrom: url),
               let hdr = try? fh.read(upToCount: 24)
            {
                try? fh.close()
                if hdr.count >= 16, hdr[0] == 0x20, hdr[1] == 0x42, hdr[2] == 0x44, hdr[3] == 0x56 {
                    let fileVer = hdr.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                    let gridCount = hdr.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                    details.append(SpatialKeyValue(key: "OpenVDB 格式版本", value: "v\(fileVer)"))
                    details.append(SpatialKeyValue(key: "体素网格", value: "\(gridCount)"))
                }
            }

        default:
            break
        }

        return Spatial3DFallbackMetadata(
            formatBadge: formatBadge,
            fileSizeBytes: size,
            details: details,
            extensionsUsed: extensionsUsed,
            embeddedThumbnail: thumb,
            prefersMetadataCard: genericQuickLookExts.contains(ext) || !extensionsUsed.isEmpty
        )
    }

    private static func readGLTFJSON(url: URL, isGLB: Bool) -> [String: Any]? {
        if !isGLB {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  data.count <= 16 * 1024 * 1024
            else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 20), hdr.count == 20 else { return nil }
        // Magic "glTF" = 0x46546C67 LE
        let magic = hdr.subdata(in: 0..<4).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard magic == 0x46546C67 else { return nil }
        let chunkLen = hdr.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let chunkType = hdr.subdata(in: 16..<20).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard chunkType == 0x4E4F534A, chunkLen > 0, chunkLen <= 16 * 1024 * 1024 else { return nil }
        guard let jsonData = try? fh.read(upToCount: Int(chunkLen)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any]
    }
}

// MARK: - Embedded QuickLook Fallback & Native Metadata Inspection Card

private struct SpatialQuickLookFallbackView: View {
    let url: URL
    let reason: String
    let onOpenDefaultApp: (() -> Void)?
    let onRevealInFinder: () -> Void

    @ViewState private var metadata: Spatial3DFallbackMetadata? = nil
    @ViewState private var showQuickLookCanvas: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "cube.transparent")
                    .foregroundStyle(.cyan)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 8)

                if metadata?.prefersMetadataCard == true {
                    Button {
                        showQuickLookCanvas.toggle()
                    } label: {
                        Label(
                            showQuickLookCanvas
                                ? TroveL10n.t("spatial.3d.show_metadata", fallback: "返回元数据卡")
                                : TroveL10n.t("spatial.3d.try_quicklook", fallback: "尝试 QuickLook"),
                            systemImage: showQuickLookCanvas ? "list.bullet.rectangle" : "eye"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    onRevealInFinder()
                } label: {
                    Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let onOpenDefaultApp {
                    Button {
                        onOpenDefaultApp()
                    } label: {
                        Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.88))

            Divider()

            if let meta = metadata, meta.prefersMetadataCard && !showQuickLookCanvas {
                ScrollView {
                    VStack(spacing: 16) {
                        if let thumb = meta.embeddedThumbnail {
                            Image(nsImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 320, maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
                                )
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.cyan.opacity(0.14))
                                    .frame(width: 78, height: 78)
                                Image(systemName: "cube.transparent.fill")
                                    .font(.system(size: 32, weight: .medium))
                                    .foregroundStyle(.cyan)
                            }
                        }

                        VStack(spacing: 4) {
                            Text(url.lastPathComponent)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            Text(meta.formatBadge)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color.cyan.opacity(0.14), in: Capsule())
                        }

                        if !meta.details.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                                ForEach(meta.details) { item in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.key)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Text(item.value)
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                            .frame(maxWidth: 540)
                        }

                        if !meta.extensionsUsed.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(TroveL10n.t("spatial.3d.gltf_extensions", fallback: "所需 glTF 扩展（压缩 / 编码）"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                FlowLayout(spacing: 6, lineSpacing: 6) {
                                    ForEach(meta.extensionsUsed, id: \.self) { extName in
                                        Text(extName)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color.orange.opacity(0.14), in: Capsule())
                                    }
                                }
                            }
                            .frame(maxWidth: 540, alignment: .leading)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            } else {
                TroveEmbeddedQuickLookView(url: url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .task(id: url.path) {
            showQuickLookCanvas = false
            let target = url
            let result = await Task.detached(priority: .userInitiated) {
                Spatial3DFallbackInspector.inspect(url: target)
            }.value
            if !Task.isCancelled {
                metadata = result
            }
        }
    }
}

private struct SpatialLoadErrorCardView: View {
    let url: URL
    let reason: String
    let onOpenDefaultApp: (() -> Void)?
    let onRevealInFinder: () -> Void

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            TroveEmptyStateCard(
                systemImage: "exclamationmark.triangle",
                title: url.lastPathComponent,
                message: reason,
                tint: .orange,
                maxWidth: 440
            ) {
                HStack(spacing: 10) {
                    Button(action: onRevealInFinder) {
                        Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    if let onOpenDefaultApp {
                        Button(action: onOpenDefaultApp) {
                            Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                }
            }
            .fixedSize()
            .padding(4)
            .troveDarkStageGlassCard(cornerRadius: 18, interactive: false)
        }
    }
}

// MARK: - Honest MaterialX & Substance Archive Summary Cards

private struct MaterialXSummaryCardView: View {
    let url: URL
    let info: MaterialXInspectionResult
    let onOpenDefaultApp: (() -> Void)?
    let onRevealInFinder: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "circle.hexagongrid")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(url.lastPathComponent)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                        HStack(spacing: 8) {
                            Text("MaterialX\(info.version.map { " v\($0)" } ?? "")")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.cyan.opacity(0.16), in: Capsule())
                            if let cs = info.colorSpace, !cs.isEmpty {
                                Text(cs)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                }

                Text(TroveL10n.t("spatial.mtlx.no_textures_notice", fallback: "此 MaterialX 文档未在同目录找到可绑定的本地贴图文件，已展示解析到的着色器与节点结构。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if !info.materialNames.isEmpty || !info.shaderTypes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(TroveL10n.t("spatial.mtlx.section.shaders", fallback: "材质与着色器节点"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowChipsWrap(items: info.materialNames + info.shaderTypes)
                    }
                }

                if !info.nodeSummary.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(TroveL10n.t("spatial.mtlx.section.nodes", fallback: "节点图组成"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowChipsWrap(items: info.nodeSummary)
                    }
                }

                if !info.scalarParams.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("spatial.mtlx.section.params", fallback: "主要参数"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(info.scalarParams.prefix(10)) { kv in
                            HStack {
                                Text(kv.key)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(kv.value)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }

                if !info.missingImages.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("spatial.mtlx.section.missing_images", fallback: "引用的外部贴图（同目录未找到）"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        ForEach(info.missingImages.prefix(8), id: \.self) { path in
                            Text(path)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        onRevealInFinder()
                    } label: {
                        Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    if let onOpenDefaultApp {
                        Button {
                            onOpenDefaultApp()
                        } label: {
                            Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

private struct SubstanceArchiveCardView: View {
    let url: URL
    let info: SubstanceArchiveInspectionResult
    let onOpenQuickLook: (() -> Void)?
    let onOpenDefaultApp: (() -> Void)?
    let onRevealInFinder: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Compact metadata header strip
            HStack(spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.title3)
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(info.packageName ?? url.lastPathComponent)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(verbatim: "Substance Archive (.sbsar)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.16), in: Capsule())
                    }
                    Text(
                        TroveL10n.f(
                            "spatial.sbsar.meta_line",
                            fallback: "体积 %@ · %d 个归档条目%@",
                            TroveFormat.bytes(info.fileSizeBytes),
                            info.entryCount,
                            info.graphNames.isEmpty ? "" : " · \(info.graphNames.prefix(3).joined(separator: ", "))"
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    onRevealInFinder()
                } label: {
                    Label(TroveL10n.t("spatial.action.reveal_finder", fallback: "在访达中显示"), systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let onOpenDefaultApp {
                    Button {
                        onOpenDefaultApp()
                    } label: {
                        Label(TroveL10n.t("spatial.action.open_default_app", fallback: "在默认应用中打开"), systemImage: "arrow.up.forward.app")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.88))

            Divider()

            if let data = info.embeddedPreviewData, let img = NSImage(data: data) {
                VStack(spacing: 12) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 520, maxHeight: 380)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
                        )

                    Text(TroveL10n.t("spatial.sbsar.embedded_preview_caption", fallback: "已提取 Substance 归档内嵌预览图（程序化参数烘焙需使用 Substance 引擎或默认应用）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 14) {
                    TroveEmbeddedQuickLookView(url: url)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !info.graphNames.isEmpty || !info.sampleEntries.isEmpty {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("spatial.sbsar.no_preview_notice", fallback: "SBSAR 程序化材质包未内嵌静态预览贴图，已提供系统 QuickLook 与归档元数据"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let onOpenQuickLook {
                                Button(TroveL10n.termQuickLook) {
                                    onOpenQuickLook()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                    }
                }
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

private struct FlowChipsWrap: View {
    let items: [String]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.prefix(16).enumerated()), id: \.offset) { _, text in
                    Text(text)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
        }
    }
}

