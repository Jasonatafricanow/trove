import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SceneKit
import simd

/// Pure-Swift, zero-dependency glTF 2.0 (`.glb` binary & `.gltf` JSON) loader producing `SCNScene`.
/// Supports interleaved vertex attributes, U8/U16/U32 indices, auto-generated normals,
/// full PBR metallic-roughness materials (with glTF Green=Roughness / Blue=Metallic channel routing),
/// embedded/external PNG/JPEG/WebP textures, TRS/matrix node hierarchies, skeletal skinning (`SCNSkinner`),
/// morph targets (`SCNMorpher`), and TRS + morph-weight keyframe animations.
enum GlbModelLoader {
    /// Hard file-size safety cap (256 MiB) preventing unbounded RAM allocations on multi-GB scans.
    static let maxFileSizeBytes: Int64 = 256 * 1024 * 1024

    /// Maximum JSON header size read during fast extension probing (16 MiB).
    private static let maxHeaderProbeBytes: Int = 16 * 1024 * 1024

    /// glTF 2.0 extensions requiring external native decoders not bundled in pure-Swift SceneKit loader.
    static let unsupportedRequiredExtensions: [String] = [
        "KHR_draco_mesh_compression",
        "EXT_meshopt_compression",
        "KHR_texture_basisu",
    ]

    struct LoadResult {
        let scene: SCNScene
        let meshNodeCount: Int
        let vertexCount: Int
        let materialCount: Int
        let animationCount: Int
        let skinCount: Int
        let morphTargetCount: Int
    }

    // MARK: - glTF 2.0 Minimal Decodable Schema

    private struct IgnoredJSONValue: Decodable {
        init(from decoder: Decoder) throws {}
    }

    private struct GltfRoot: Decodable {
        let extensionsUsed: [String]?
        let extensionsRequired: [String]?
        let scene: Int?
        let scenes: [GltfScene]?
        let nodes: [GltfNode]?
        let meshes: [GltfMesh]?
        let skins: [GltfSkin]?
        let buffers: [GltfBuffer]?
        let bufferViews: [GltfBufferView]?
        let accessors: [GltfAccessor]?
        let materials: [GltfMaterial]?
        let textures: [GltfTexture]?
        let images: [GltfImage]?
        let samplers: [GltfSampler]?
        let animations: [GltfAnimation]?
    }

    private struct GltfSkin: Decodable {
        let inverseBindMatrices: Int?
        let skeleton: Int?
        let joints: [Int]
        let name: String?
    }

    private struct GltfExtensionProbeRoot: Decodable {
        let extensionsUsed: [String]?
        let extensionsRequired: [String]?
        let meshes: [GltfMesh]?
        let bufferViews: [GltfBufferView]?
        let accessors: [GltfAccessor]?
        let textures: [GltfTexture]?
    }

    private struct GltfScene: Decodable {
        let name: String?
        let nodes: [Int]?
    }

    private struct GltfNode: Decodable {
        let name: String?
        let mesh: Int?
        let skin: Int?
        let weights: [Float]?
        let children: [Int]?
        let matrix: [Float]?
        let translation: [Float]?
        let rotation: [Float]?
        let scale: [Float]?
    }

    private struct GltfMesh: Decodable {
        let name: String?
        let primitives: [GltfPrimitive]
        let weights: [Float]?
    }

    private struct GltfPrimitive: Decodable {
        let attributes: [String: Int]
        let indices: Int?
        let material: Int?
        let mode: Int?
        let targets: [[String: Int]]?
        let extensions: [String: IgnoredJSONValue]?
    }

    private struct GltfBuffer: Decodable {
        let uri: String?
        let byteLength: Int
    }

    private struct GltfBufferView: Decodable {
        let buffer: Int
        let byteOffset: Int?
        let byteLength: Int
        let byteStride: Int?
        let extensions: [String: IgnoredJSONValue]?
    }

    private struct GltfAccessor: Decodable {
        let bufferView: Int?
        let byteOffset: Int?
        let componentType: Int
        let normalized: Bool?
        let count: Int
        let type: String
    }

    private struct GltfTextureInfo: Decodable {
        let index: Int
        let texCoord: Int?
        let scale: Float?
        let strength: Float?
    }

    private struct GltfPbrMetallicRoughness: Decodable {
        let baseColorFactor: [Float]?
        let baseColorTexture: GltfTextureInfo?
        let metallicFactor: Float?
        let roughnessFactor: Float?
        let metallicRoughnessTexture: GltfTextureInfo?
    }

    private struct GltfMaterial: Decodable {
        let name: String?
        let pbrMetallicRoughness: GltfPbrMetallicRoughness?
        let normalTexture: GltfTextureInfo?
        let occlusionTexture: GltfTextureInfo?
        let emissiveTexture: GltfTextureInfo?
        let emissiveFactor: [Float]?
        let alphaMode: String?
        let alphaCutoff: Float?
        let doubleSided: Bool?
    }

    private struct GltfTexture: Decodable {
        let sampler: Int?
        let source: Int?
        let extensions: [String: IgnoredJSONValue]?
    }

    private struct GltfImage: Decodable {
        let uri: String?
        let mimeType: String?
        let bufferView: Int?
    }

    private struct GltfSampler: Decodable {
        let wrapS: Int?
        let wrapT: Int?
    }

    private struct GltfAnimation: Decodable {
        let name: String?
        let channels: [GltfAnimationChannel]
        let samplers: [GltfAnimationSampler]
    }

    private struct GltfAnimationChannel: Decodable {
        let sampler: Int
        let target: GltfAnimationTarget
    }

    private struct GltfAnimationTarget: Decodable {
        let node: Int?
        let path: String
    }

    private struct GltfAnimationSampler: Decodable {
        let input: Int
        let interpolation: String?
        let output: Int
    }

    // MARK: - Fast Extension Probing & Public Entry Point

    /// Quickly inspects the JSON header of a `.glb` / `.gltf` file (without loading the `.bin` payload)
    /// to detect unsupported required compression extensions (`KHR_draco_mesh_compression`,
    /// `EXT_meshopt_compression`, `KHR_texture_basisu`) so callers can switch immediately to QuickLook
    /// with an accurate diagnostic banner.
    static func detectUnsupportedExtension(atPath path: String) -> String? {
        guard !path.isEmpty,
              let jsonData = readGltfJSONHeaderData(atPath: path),
              let probe = try? JSONDecoder().decode(GltfExtensionProbeRoot.self, from: jsonData)
        else {
            return nil
        }
        return findUnsupportedExtension(
            extensionsRequired: probe.extensionsRequired,
            extensionsUsed: probe.extensionsUsed,
            meshes: probe.meshes,
            bufferViews: probe.bufferViews,
            accessors: probe.accessors,
            textures: probe.textures
        )
    }

    private static func readGltfJSONHeaderData(atPath path: String) -> Data? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? Int64,
              fileSize >= 2
        else { return nil }

        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        guard let head = try? fh.read(upToCount: 20), !head.isEmpty else { return nil }
        if head.count >= 20 && readLEUInt32(head, at: 0) == 0x4654_6C67 {
            let version = readLEUInt32(head, at: 4)
            let chunkLen = Int(readLEUInt32(head, at: 12))
            let chunkType = readLEUInt32(head, at: 16)
            guard version == 2,
                  chunkType == 0x4E4F_534A,
                  chunkLen > 0,
                  chunkLen <= maxHeaderProbeBytes,
                  Int64(20 + chunkLen) <= fileSize
            else { return nil }
            return try? fh.read(upToCount: chunkLen)
        }

        // Plain `.gltf` JSON file
        guard fileSize <= Int64(maxHeaderProbeBytes) else { return nil }
        try? fh.seek(toOffset: 0)
        return try? fh.read(upToCount: Int(fileSize))
    }

    private static func findUnsupportedExtension(
        extensionsRequired: [String]?,
        extensionsUsed: [String]?,
        meshes: [GltfMesh]?,
        bufferViews: [GltfBufferView]?,
        accessors: [GltfAccessor]?,
        textures: [GltfTexture]?
    ) -> String? {
        if let req = extensionsRequired {
            for ext in unsupportedRequiredExtensions where req.contains(ext) {
                return ext
            }
        }

        let usedSet = Set(extensionsUsed ?? [])
        if usedSet.contains("KHR_draco_mesh_compression") {
            let hasDracoWithoutRawPos = (meshes ?? []).contains { mesh in
                mesh.primitives.contains { prim in
                    guard prim.extensions?["KHR_draco_mesh_compression"] != nil else { return false }
                    if let posIdx = prim.attributes["POSITION"],
                       let accs = accessors, posIdx >= 0, posIdx < accs.count
                    {
                        return accs[posIdx].bufferView == nil
                    }
                    return true
                }
            }
            if hasDracoWithoutRawPos {
                return "KHR_draco_mesh_compression"
            }
        }

        if usedSet.contains("EXT_meshopt_compression") {
            let hasMeshoptView = (bufferViews ?? []).contains { bv in
                bv.extensions?["EXT_meshopt_compression"] != nil
            }
            if hasMeshoptView {
                return "EXT_meshopt_compression"
            }
        }

        if usedSet.contains("KHR_texture_basisu") {
            let hasBasisWithoutFallback = (textures ?? []).contains { tex in
                tex.extensions?["KHR_texture_basisu"] != nil && tex.source == nil
            }
            if hasBasisWithoutFallback {
                return "KHR_texture_basisu"
            }
        }

        return nil
    }

    static func load(from url: URL) -> LoadResult? {
        guard !ICloudPlatformService.isDataless(path: url.path) else {
            return nil
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? Int64,
              fileSize > 0,
              fileSize <= maxFileSizeBytes
        else {
            return nil
        }

        guard let fileData = try? Data(contentsOf: url, options: .mappedIfSafe), !fileData.isEmpty else {
            return nil
        }

        let ext = url.pathExtension.lowercased()
        let jsonData: Data
        var embeddedBin: Data?

        if ext == "glb" || (fileData.count >= 12 && readLEUInt32(fileData, at: 0) == 0x4654_6C67) {
            guard let parsed = parseGLBContainer(fileData) else { return nil }
            jsonData = parsed.json
            embeddedBin = parsed.bin
        } else {
            jsonData = fileData
        }

        guard let root = try? JSONDecoder().decode(GltfRoot.self, from: jsonData) else {
            return nil
        }

        // Bail out early if the asset depends on unsupported compression extensions (Draco / Meshopt / KTX2-only)
        if findUnsupportedExtension(
            extensionsRequired: root.extensionsRequired,
            extensionsUsed: root.extensionsUsed,
            meshes: root.meshes,
            bufferViews: root.bufferViews,
            accessors: root.accessors,
            textures: root.textures
        ) != nil {
            return nil
        }

        let baseDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let buffers = loadBuffers(root.buffers ?? [], embeddedBin: embeddedBin, baseDir: baseDir)
        let context = DecodeContext(root: root, buffers: buffers, baseDir: baseDir)

        let scene = SCNScene()
        var scnNodesByIndex: [Int: SCNNode] = [:]
        var meshNodeCount = 0
        var totalVertices = 0

        let rootNodeIndices: [Int]
        if let scenes = root.scenes, !scenes.isEmpty {
            let sceneIdx = max(0, min(scenes.count - 1, root.scene ?? 0))
            rootNodeIndices = scenes[sceneIdx].nodes ?? []
        } else if let nodes = root.nodes {
            // Fallback: build all nodes that aren't referenced as children
            var childSet = Set<Int>()
            for n in nodes {
                for c in (n.children ?? []) { childSet.insert(c) }
            }
            rootNodeIndices = (0..<nodes.count).filter { !childSet.contains($0) }
        } else {
            rootNodeIndices = []
        }

        var visited = Set<Int>()
        var pendingSkins: [PendingSkinBinding] = []
        var morphTargetCount = 0

        for nodeIdx in rootNodeIndices {
            if let built = buildNode(
                index: nodeIdx,
                context: context,
                visited: &visited,
                scnNodesByIndex: &scnNodesByIndex,
                meshNodeCount: &meshNodeCount,
                totalVertices: &totalVertices,
                morphTargetCount: &morphTargetCount,
                pendingSkins: &pendingSkins
            ) {
                scene.rootNode.addChildNode(built)
            }
        }

        // Fallback if a glTF defines meshes without scene/node graph — iterate ALL primitives
        if meshNodeCount == 0, let meshes = root.meshes, !meshes.isEmpty {
            for (idx, mesh) in meshes.enumerated() {
                let builtPrimitives = buildPrimitiveNodes(for: mesh, context: context)
                if builtPrimitives.count == 1 {
                    let prim = builtPrimitives[0]
                    let node = SCNNode(geometry: prim.geometry)
                    node.name = mesh.name ?? "mesh_\(idx)"
                    attachMorpherIfNeeded(
                        to: node,
                        targets: prim.morphTargets,
                        defaultWeights: mesh.weights
                    )
                    morphTargetCount += prim.morphTargets.count
                    scene.rootNode.addChildNode(node)
                    meshNodeCount += 1
                    totalVertices += prim.vertexCount
                } else if builtPrimitives.count > 1 {
                    let parent = SCNNode()
                    parent.name = mesh.name ?? "mesh_\(idx)"
                    for (pIdx, prim) in builtPrimitives.enumerated() {
                        let sub = SCNNode(geometry: prim.geometry)
                        sub.name = "\(parent.name ?? "mesh_\(idx)")_prim_\(pIdx)"
                        attachMorpherIfNeeded(
                            to: sub,
                            targets: prim.morphTargets,
                            defaultWeights: mesh.weights
                        )
                        morphTargetCount += prim.morphTargets.count
                        parent.addChildNode(sub)
                        meshNodeCount += 1
                        totalVertices += prim.vertexCount
                    }
                    scene.rootNode.addChildNode(parent)
                }
            }
        }

        guard meshNodeCount > 0 else { return nil }

        // Bind skeletal skinning (SCNSkinner) after full scene hierarchy is instantiated so all joint nodes exist.
        let skinCount = attachSkins(
            pendingSkins: pendingSkins,
            context: context,
            scene: scene,
            visited: &visited,
            scnNodesByIndex: &scnNodesByIndex,
            meshNodeCount: &meshNodeCount,
            totalVertices: &totalVertices,
            morphTargetCount: &morphTargetCount
        )

        let animCount = attachAnimations(root.animations ?? [], context: context, scnNodesByIndex: scnNodesByIndex)

        return LoadResult(
            scene: scene,
            meshNodeCount: meshNodeCount,
            vertexCount: totalVertices,
            materialCount: root.materials?.count ?? 0,
            animationCount: animCount,
            skinCount: skinCount,
            morphTargetCount: morphTargetCount
        )
    }

    // MARK: - GLB Container Parser

    private static func parseGLBContainer(_ data: Data) -> (json: Data, bin: Data?)? {
        guard data.count >= 20 else { return nil }
        let magic = readLEUInt32(data, at: 0)
        let version = readLEUInt32(data, at: 4)
        let totalLength = Int(readLEUInt32(data, at: 8))
        guard magic == 0x4654_6C67, version == 2, totalLength <= data.count else {
            return nil
        }

        var offset = 12
        var jsonChunk: Data?
        var binChunk: Data?

        while offset + 8 <= totalLength {
            let chunkLen = Int(readLEUInt32(data, at: offset))
            let chunkType = readLEUInt32(data, at: offset + 4)
            offset += 8
            guard chunkLen >= 0, offset + chunkLen <= totalLength else { break }
            let slice = data.subdata(in: offset..<(offset + chunkLen))
            if chunkType == 0x4E4F_534A && jsonChunk == nil { // "JSON"
                jsonChunk = slice
            } else if chunkType == 0x004E_4942 && binChunk == nil { // "BIN\0"
                binChunk = slice
            }
            offset += chunkLen
        }

        guard let jsonChunk else { return nil }
        return (jsonChunk, binChunk)
    }

    // MARK: - Buffers & Images

    private final class DecodeContext {
        let root: GltfRoot
        let buffers: [Data]
        let baseDir: URL
        var imageCache: [Int: CGImage] = [:]
        var materialCache: [Int: SCNMaterial] = [:]

        init(root: GltfRoot, buffers: [Data], baseDir: URL) {
            self.root = root
            self.buffers = buffers
            self.baseDir = baseDir
        }
    }

    private static func loadBuffers(_ defs: [GltfBuffer], embeddedBin: Data?, baseDir: URL) -> [Data] {
        var result: [Data] = []
        result.reserveCapacity(defs.count)
        for (idx, buf) in defs.enumerated() {
            if let uri = buf.uri, !uri.isEmpty {
                if let decoded = decodeDataURI(uri) {
                    result.append(decoded)
                } else if let extData = loadSafeRelativeFile(uri: uri, baseDir: baseDir) {
                    result.append(extData)
                } else {
                    result.append(Data())
                }
            } else if idx == 0, let embeddedBin {
                result.append(embeddedBin)
            } else {
                result.append(Data())
            }
        }
        return result
    }

    private static func decodeDataURI(_ uri: String) -> Data? {
        guard uri.hasPrefix("data:"), let commaIdx = uri.firstIndex(of: ",") else {
            return nil
        }
        let header = uri[uri.startIndex..<commaIdx]
        let payload = String(uri[uri.index(after: commaIdx)...])
        if header.contains(";base64") {
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }

    private static func loadSafeRelativeFile(uri: String, baseDir: URL) -> Data? {
        let decodedPath = uri.removingPercentEncoding ?? uri
        guard !decodedPath.isEmpty,
              !decodedPath.hasPrefix("/"),
              !decodedPath.contains("\\"),
              !decodedPath.contains("\0")
        else {
            return nil
        }
        let canonicalBase = baseDir.resolvingSymlinksInPath().standardizedFileURL
        let candidate = canonicalBase.appendingPathComponent(decodedPath).resolvingSymlinksInPath().standardizedFileURL
        // Prevent path traversal and symlink escape outside the glTF asset directory
        guard candidate.path.hasPrefix(canonicalBase.path + "/") || candidate.path == canonicalBase.path else {
            return nil
        }
        guard !ICloudPlatformService.isDataless(path: candidate.path) else {
            return nil
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
              let fileSize = attrs[.size] as? Int64,
              fileSize > 0,
              fileSize <= maxFileSizeBytes
        else {
            return nil
        }
        return try? Data(contentsOf: candidate, options: .mappedIfSafe)
    }

    private static func loadCGImage(imageIndex: Int, context: DecodeContext) -> CGImage? {
        if let cached = context.imageCache[imageIndex] {
            return cached
        }
        guard let images = context.root.images, imageIndex >= 0, imageIndex < images.count else {
            return nil
        }
        let imgDef = images[imageIndex]
        let imgData: Data?
        if let bvIdx = imgDef.bufferView,
           let views = context.root.bufferViews,
           bvIdx >= 0, bvIdx < views.count
        {
            let bv = views[bvIdx]
            let offset = bv.byteOffset ?? 0
            if bv.buffer >= 0, bv.buffer < context.buffers.count {
                let buf = context.buffers[bv.buffer]
                let (end, endOverflow) = offset.addingReportingOverflow(bv.byteLength)
                if offset >= 0, bv.byteLength >= 0, !endOverflow, end <= buf.count {
                    imgData = buf.subdata(in: offset..<end)
                } else {
                    imgData = nil
                }
            } else {
                imgData = nil
            }
        } else if let uri = imgDef.uri, !uri.isEmpty {
            imgData = decodeDataURI(uri) ?? loadSafeRelativeFile(uri: uri, baseDir: context.baseDir)
        } else {
            imgData = nil
        }

        guard let data = imgData,
              let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }

        context.imageCache[imageIndex] = cg
        return cg
    }

    // MARK: - Accessor Readers

    private static func componentByteSize(_ componentType: Int) -> Int {
        switch componentType {
        case 5120, 5121: return 1 // BYTE / UNSIGNED_BYTE
        case 5122, 5123: return 2 // SHORT / UNSIGNED_SHORT
        case 5125, 5126: return 4 // UNSIGNED_INT / FLOAT
        default: return 0
        }
    }

    private static func componentCount(for type: String) -> Int {
        switch type {
        case "SCALAR": return 1
        case "VEC2": return 2
        case "VEC3": return 3
        case "VEC4": return 4
        case "MAT2": return 4
        case "MAT3": return 9
        case "MAT4": return 16
        default: return 0
        }
    }

    private static func resolveAccessorBuffer(
        index: Int,
        context: DecodeContext
    ) -> (buffer: Data, baseOffset: Int, stride: Int, accessor: GltfAccessor, compSize: Int, numComps: Int)? {
        guard let accessors = context.root.accessors, index >= 0, index < accessors.count else { return nil }
        let acc = accessors[index]
        guard acc.count > 0,
              let bvIdx = acc.bufferView,
              let views = context.root.bufferViews,
              bvIdx >= 0, bvIdx < views.count
        else { return nil }

        let bv = views[bvIdx]
        guard bv.buffer >= 0, bv.buffer < context.buffers.count else { return nil }
        let buf = context.buffers[bv.buffer]
        let compSize = componentByteSize(acc.componentType)
        let numComps = componentCount(for: acc.type)
        guard compSize > 0, numComps > 0 else { return nil }

        let elemBytes = compSize * numComps
        let bvOffset = bv.byteOffset ?? 0
        let accOffset = acc.byteOffset ?? 0
        guard bv.byteLength >= 0, bvOffset >= 0, accOffset >= 0 else { return nil }
        if let explicitStride = bv.byteStride, explicitStride < 0 { return nil }
        let stride = max(elemBytes, bv.byteStride ?? elemBytes)
        let (baseOffset, baseOverflow) = bvOffset.addingReportingOverflow(accOffset)
        let (strideSpan, mulOverflow) = (acc.count - 1).multipliedReportingOverflow(by: stride)
        let (totalSpan, spanOverflow) = strideSpan.addingReportingOverflow(elemBytes)
        let (endOffset, endOverflow) = baseOffset.addingReportingOverflow(totalSpan)
        guard !baseOverflow, !mulOverflow, !spanOverflow, !endOverflow,
              baseOffset >= 0,
              endOffset <= buf.count
        else { return nil }
        let (bvEnd, bvEndOverflow) = bvOffset.addingReportingOverflow(bv.byteLength)
        guard !bvEndOverflow, bvEnd <= buf.count, endOffset <= bvEnd else { return nil }

        return (buf, baseOffset, stride, acc, compSize, numComps)
    }

    private static func readComponentAsFloat(
        buffer: Data,
        offset: Int,
        componentType: Int,
        normalized: Bool
    ) -> Float {
        switch componentType {
        case 5126: // FLOAT
            return readLEFloat32(buffer, at: offset)
        case 5121: // UNSIGNED_BYTE
            let v = Float(buffer[buffer.startIndex + offset])
            return normalized ? (v / 255.0) : v
        case 5120: // BYTE
            let v = Float(Int8(bitPattern: buffer[buffer.startIndex + offset]))
            return normalized ? max(-1.0, v / 127.0) : v
        case 5123: // UNSIGNED_SHORT
            let v = Float(readLEUInt16(buffer, at: offset))
            return normalized ? (v / 65535.0) : v
        case 5122: // SHORT
            let v = Float(Int16(bitPattern: readLEUInt16(buffer, at: offset)))
            return normalized ? max(-1.0, v / 32767.0) : v
        case 5125: // UNSIGNED_INT
            return Float(readLEUInt32(buffer, at: offset))
        default:
            return 0
        }
    }

    private static func readFloatArray(accessorIndex: Int, context: DecodeContext) -> [Float]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context) else { return nil }
        let norm = r.accessor.normalized ?? false
        var out: [Float] = []
        out.reserveCapacity(r.accessor.count * r.numComps)
        for i in 0..<r.accessor.count {
            let elemOff = r.baseOffset + i * r.stride
            for c in 0..<r.numComps {
                out.append(readComponentAsFloat(
                    buffer: r.buffer,
                    offset: elemOff + c * r.compSize,
                    componentType: r.accessor.componentType,
                    normalized: norm
                ))
            }
        }
        return out
    }

    private static func readVec3Array(accessorIndex: Int, context: DecodeContext) -> [SIMD3<Float>]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps >= 3 else {
            return nil
        }
        let norm = r.accessor.normalized ?? false
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            let x = readComponentAsFloat(buffer: r.buffer, offset: off, componentType: r.accessor.componentType, normalized: norm)
            let y = readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize, componentType: r.accessor.componentType, normalized: norm)
            let z = readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize * 2, componentType: r.accessor.componentType, normalized: norm)
            out.append(SIMD3<Float>(x, y, z))
        }
        return out
    }

    private static func readVec2Array(accessorIndex: Int, context: DecodeContext) -> [SIMD2<Float>]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps >= 2 else {
            return nil
        }
        let norm = r.accessor.normalized ?? false
        var out: [SIMD2<Float>] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            let u = readComponentAsFloat(buffer: r.buffer, offset: off, componentType: r.accessor.componentType, normalized: norm)
            let v = readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize, componentType: r.accessor.componentType, normalized: norm)
            out.append(SIMD2<Float>(u, v))
        }
        return out
    }

    private static func readVec4Array(accessorIndex: Int, context: DecodeContext, defaultW: Float = 1.0) -> [SIMD4<Float>]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps >= 3 else {
            return nil
        }
        let norm = r.accessor.normalized ?? false
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            let x = readComponentAsFloat(buffer: r.buffer, offset: off, componentType: r.accessor.componentType, normalized: norm)
            let y = readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize, componentType: r.accessor.componentType, normalized: norm)
            let z = readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize * 2, componentType: r.accessor.componentType, normalized: norm)
            let w = r.numComps >= 4
                ? readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize * 3, componentType: r.accessor.componentType, normalized: norm)
                : defaultW
            out.append(SIMD4<Float>(x, y, z, w))
        }
        return out
    }

    private static func readUInt32Indices(accessorIndex: Int, context: DecodeContext) -> [UInt32]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps == 1 else {
            return nil
        }
        var out: [UInt32] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            let idx: UInt32
            switch r.accessor.componentType {
            case 5121: idx = UInt32(r.buffer[r.buffer.startIndex + off])
            case 5123: idx = UInt32(readLEUInt16(r.buffer, at: off))
            case 5125: idx = readLEUInt32(r.buffer, at: off)
            default: idx = 0
            }
            out.append(idx)
        }
        return out
    }

    private static func readMat4Array(accessorIndex: Int, context: DecodeContext) -> [simd_float4x4]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps == 16 else {
            return nil
        }
        let norm = r.accessor.normalized ?? false
        var out: [simd_float4x4] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            func f(_ c: Int) -> Float {
                readComponentAsFloat(
                    buffer: r.buffer,
                    offset: off + c * r.compSize,
                    componentType: r.accessor.componentType,
                    normalized: norm
                )
            }
            out.append(simd_float4x4(
                SIMD4<Float>(f(0), f(1), f(2), f(3)),
                SIMD4<Float>(f(4), f(5), f(6), f(7)),
                SIMD4<Float>(f(8), f(9), f(10), f(11)),
                SIMD4<Float>(f(12), f(13), f(14), f(15))
            ))
        }
        return out
    }

    private static func readJointIndicesUInt16(accessorIndex: Int, context: DecodeContext) -> [SIMD4<UInt16>]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps == 4 else {
            return nil
        }
        var out: [SIMD4<UInt16>] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            func j(_ c: Int) -> UInt16 {
                let cOff = off + c * r.compSize
                switch r.accessor.componentType {
                case 5121: return UInt16(r.buffer[r.buffer.startIndex + cOff])
                case 5123: return readLEUInt16(r.buffer, at: cOff)
                case 5125: return UInt16(min(UInt32(UInt16.max), readLEUInt32(r.buffer, at: cOff)))
                default: return 0
                }
            }
            out.append(SIMD4<UInt16>(j(0), j(1), j(2), j(3)))
        }
        return out
    }

    private static func readBoneWeights(accessorIndex: Int, context: DecodeContext) -> [SIMD4<Float>]? {
        guard let r = resolveAccessorBuffer(index: accessorIndex, context: context), r.numComps == 4 else {
            return nil
        }
        // Per glTF 2.0 spec, UNSIGNED_BYTE and UNSIGNED_SHORT WEIGHTS_0 are normalized to [0, 1]
        let norm = (r.accessor.componentType == 5121 || r.accessor.componentType == 5123)
            ? true
            : (r.accessor.normalized ?? false)
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(r.accessor.count)
        for i in 0..<r.accessor.count {
            let off = r.baseOffset + i * r.stride
            let w0 = max(0, readComponentAsFloat(buffer: r.buffer, offset: off, componentType: r.accessor.componentType, normalized: norm))
            let w1 = max(0, readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize, componentType: r.accessor.componentType, normalized: norm))
            let w2 = max(0, readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize * 2, componentType: r.accessor.componentType, normalized: norm))
            let w3 = max(0, readComponentAsFloat(buffer: r.buffer, offset: off + r.compSize * 3, componentType: r.accessor.componentType, normalized: norm))
            let sum = w0 + w1 + w2 + w3
            if sum > 1e-6 && sum.isFinite {
                let inv = 1.0 / sum
                out.append(SIMD4<Float>(w0 * inv, w1 * inv, w2 * inv, w3 * inv))
            } else {
                out.append(SIMD4<Float>(1.0, 0.0, 0.0, 0.0))
            }
        }
        return out
    }

    // MARK: - Node, Geometry, Skinning & Morph Target Building

    private struct BuiltPrimitive {
        let geometry: SCNGeometry
        let vertexCount: Int
        let jointIndices: [SIMD4<UInt16>]?
        let boneWeights: [SIMD4<Float>]?
        let morphTargets: [SCNGeometry]
    }

    private struct PendingSkinBinding {
        let node: SCNNode
        let geometry: SCNGeometry
        let skinIndex: Int
        let jointIndices: [SIMD4<UInt16>]
        let boneWeights: [SIMD4<Float>]
    }

    private static func buildNode(
        index: Int,
        context: DecodeContext,
        visited: inout Set<Int>,
        scnNodesByIndex: inout [Int: SCNNode],
        meshNodeCount: inout Int,
        totalVertices: inout Int,
        morphTargetCount: inout Int,
        pendingSkins: inout [PendingSkinBinding]
    ) -> SCNNode? {
        guard let nodes = context.root.nodes, index >= 0, index < nodes.count else { return nil }
        guard visited.insert(index).inserted else { return nil }

        let def = nodes[index]
        let node = SCNNode()
        node.name = def.name ?? "node_\(index)"
        scnNodesByIndex[index] = node

        // Apply node transform (matrix takes precedence per glTF 2.0 spec)
        if let m = def.matrix, m.count == 16 {
            node.simdTransform = simd_float4x4(
                SIMD4<Float>(m[0], m[1], m[2], m[3]),
                SIMD4<Float>(m[4], m[5], m[6], m[7]),
                SIMD4<Float>(m[8], m[9], m[10], m[11]),
                SIMD4<Float>(m[12], m[13], m[14], m[15])
            )
        } else {
            if let t = def.translation, t.count == 3 {
                node.simdPosition = SIMD3<Float>(t[0], t[1], t[2])
            }
            if let r = def.rotation, r.count == 4 {
                node.simdOrientation = simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])
            }
            if let s = def.scale, s.count == 3 {
                node.simdScale = SIMD3<Float>(s[0], s[1], s[2])
            }
        }

        if let meshIdx = def.mesh,
           let meshes = context.root.meshes,
           meshIdx >= 0, meshIdx < meshes.count
        {
            let meshDef = meshes[meshIdx]
            let builtPrimitives = buildPrimitiveNodes(for: meshDef, context: context)
            let defaultWeights = def.weights ?? meshDef.weights
            if builtPrimitives.count == 1 {
                let prim = builtPrimitives[0]
                node.geometry = prim.geometry
                attachMorpherIfNeeded(to: node, targets: prim.morphTargets, defaultWeights: defaultWeights)
                morphTargetCount += prim.morphTargets.count
                if let skinIdx = def.skin,
                   let jIdx = prim.jointIndices,
                   let bW = prim.boneWeights,
                   jIdx.count == prim.vertexCount,
                   bW.count == prim.vertexCount
                {
                    pendingSkins.append(PendingSkinBinding(
                        node: node,
                        geometry: prim.geometry,
                        skinIndex: skinIdx,
                        jointIndices: jIdx,
                        boneWeights: bW
                    ))
                }
                meshNodeCount += 1
                totalVertices += prim.vertexCount
            } else if builtPrimitives.count > 1 {
                for (pIdx, prim) in builtPrimitives.enumerated() {
                    let sub = SCNNode(geometry: prim.geometry)
                    sub.name = "\(node.name ?? "mesh")_prim_\(pIdx)"
                    attachMorpherIfNeeded(to: sub, targets: prim.morphTargets, defaultWeights: defaultWeights)
                    morphTargetCount += prim.morphTargets.count
                    if let skinIdx = def.skin,
                       let jIdx = prim.jointIndices,
                       let bW = prim.boneWeights,
                       jIdx.count == prim.vertexCount,
                       bW.count == prim.vertexCount
                    {
                        pendingSkins.append(PendingSkinBinding(
                            node: sub,
                            geometry: prim.geometry,
                            skinIndex: skinIdx,
                            jointIndices: jIdx,
                            boneWeights: bW
                        ))
                    }
                    node.addChildNode(sub)
                    meshNodeCount += 1
                    totalVertices += prim.vertexCount
                }
            }
        }

        for childIdx in (def.children ?? []) {
            if let child = buildNode(
                index: childIdx,
                context: context,
                visited: &visited,
                scnNodesByIndex: &scnNodesByIndex,
                meshNodeCount: &meshNodeCount,
                totalVertices: &totalVertices,
                morphTargetCount: &morphTargetCount,
                pendingSkins: &pendingSkins
            ) {
                node.addChildNode(child)
            }
        }

        return node
    }

    private static func buildPrimitiveNodes(
        for mesh: GltfMesh,
        context: DecodeContext
    ) -> [BuiltPrimitive] {
        var results: [BuiltPrimitive] = []

        for prim in mesh.primitives {
            guard let posAcc = prim.attributes["POSITION"],
                  let positions = readVec3Array(accessorIndex: posAcc, context: context),
                  !positions.isEmpty
            else { continue }

            let rawIndices: [UInt32]
            if let idxAcc = prim.indices, let parsed = readUInt32Indices(accessorIndex: idxAcc, context: context) {
                rawIndices = parsed
            } else {
                rawIndices = (0..<UInt32(positions.count)).map { $0 }
            }

            let mode = prim.mode ?? 4 // 4 = TRIANGLES
            let scnPrimType: SCNGeometryPrimitiveType
            let finalIndices: [UInt32]
            let primCount: Int

            switch mode {
            case 0: // POINTS
                scnPrimType = .point
                finalIndices = rawIndices
                primCount = finalIndices.count

            case 1: // LINES
                let lineCount = rawIndices.count / 2
                guard lineCount > 0 else { continue }
                scnPrimType = .line
                finalIndices = Array(rawIndices.prefix(lineCount * 2))
                primCount = lineCount

            case 2: // LINE_LOOP -> convert to disconnected line pairs
                guard rawIndices.count >= 2 else { continue }
                scnPrimType = .line
                var pairs: [UInt32] = []
                let segCount = rawIndices.count == 2 ? 1 : rawIndices.count
                pairs.reserveCapacity(segCount * 2)
                for i in 0..<(rawIndices.count - 1) {
                    pairs.append(rawIndices[i])
                    pairs.append(rawIndices[i + 1])
                }
                if rawIndices.count >= 3 {
                    pairs.append(rawIndices[rawIndices.count - 1])
                    pairs.append(rawIndices[0])
                }
                finalIndices = pairs
                primCount = pairs.count / 2

            case 3: // LINE_STRIP -> convert to disconnected line pairs
                guard rawIndices.count >= 2 else { continue }
                scnPrimType = .line
                var pairs: [UInt32] = []
                pairs.reserveCapacity((rawIndices.count - 1) * 2)
                for i in 0..<(rawIndices.count - 1) {
                    pairs.append(rawIndices[i])
                    pairs.append(rawIndices[i + 1])
                }
                finalIndices = pairs
                primCount = pairs.count / 2

            case 4: // TRIANGLES
                let triCount = rawIndices.count / 3
                guard triCount > 0 else { continue }
                scnPrimType = .triangles
                finalIndices = Array(rawIndices.prefix(triCount * 3))
                primCount = triCount

            case 5: // TRIANGLE_STRIP
                guard rawIndices.count >= 3 else { continue }
                scnPrimType = .triangleStrip
                finalIndices = rawIndices
                primCount = rawIndices.count - 2

            case 6: // TRIANGLE_FAN -> triangulate around vertex 0
                guard rawIndices.count >= 3 else { continue }
                scnPrimType = .triangles
                let triCount = rawIndices.count - 2
                var tris: [UInt32] = []
                tris.reserveCapacity(triCount * 3)
                let v0 = rawIndices[0]
                for i in 1..<(rawIndices.count - 1) {
                    tris.append(v0)
                    tris.append(rawIndices[i])
                    tris.append(rawIndices[i + 1])
                }
                finalIndices = tris
                primCount = triCount

            default:
                continue
            }
            guard primCount > 0 else { continue }

            // Positions -> SCNVector3
            var scnPositions = [SCNVector3]()
            scnPositions.reserveCapacity(positions.count)
            for p in positions {
                scnPositions.append(SCNVector3(CGFloat(p.x), CGFloat(p.y), CGFloat(p.z)))
            }

            // Normals: read from accessor or synthesize smooth normals for triangle/strip meshes.
            var normalsSIMD: [SIMD3<Float>]
            if let normAcc = prim.attributes["NORMAL"],
               let parsedNorms = readVec3Array(accessorIndex: normAcc, context: context),
               parsedNorms.count == positions.count
            {
                normalsSIMD = parsedNorms
            } else if scnPrimType == .triangles {
                normalsSIMD = computeSmoothNormals(positions: positions, indices: finalIndices)
            } else if scnPrimType == .triangleStrip {
                normalsSIMD = computeSmoothNormalsForStrip(positions: positions, indices: finalIndices)
            } else {
                normalsSIMD = Array(repeating: SIMD3<Float>(0, 1, 0), count: positions.count)
            }

            var scnNormals = [SCNVector3]()
            scnNormals.reserveCapacity(normalsSIMD.count)
            for n in normalsSIMD {
                scnNormals.append(SCNVector3(CGFloat(n.x), CGFloat(n.y), CGFloat(n.z)))
            }

            var sources: [SCNGeometrySource] = [
                SCNGeometrySource(vertices: scnPositions),
                SCNGeometrySource(normals: scnNormals),
            ]

            // Texture coordinates (TEXCOORD_0)
            if let uvAcc = prim.attributes["TEXCOORD_0"],
               let uvs = readVec2Array(accessorIndex: uvAcc, context: context),
               uvs.count == positions.count
            {
                var cgPoints = [CGPoint]()
                cgPoints.reserveCapacity(uvs.count)
                for uv in uvs {
                    cgPoints.append(CGPoint(x: CGFloat(uv.x), y: CGFloat(uv.y)))
                }
                sources.append(SCNGeometrySource(textureCoordinates: cgPoints))
            }

            // Vertex colors (COLOR_0)
            if let colorAcc = prim.attributes["COLOR_0"],
               let colors = readVec4Array(accessorIndex: colorAcc, context: context, defaultW: 1.0),
               colors.count == positions.count
            {
                let colorData = colors.withUnsafeBytes { Data($0) }
                let colorSource = SCNGeometrySource(
                    data: colorData,
                    semantic: .color,
                    vectorCount: colors.count,
                    usesFloatComponents: true,
                    componentsPerVector: 4,
                    bytesPerComponent: MemoryLayout<Float>.size,
                    dataOffset: 0,
                    dataStride: MemoryLayout<SIMD4<Float>>.stride
                )
                sources.append(colorSource)
            }

            // Geometry element
            let element: SCNGeometryElement
            if positions.count <= Int(UInt16.max) {
                var u16 = [UInt16]()
                u16.reserveCapacity(finalIndices.count)
                for idx in finalIndices { u16.append(UInt16(min(idx, UInt32(UInt16.max)))) }
                let idxData = u16.withUnsafeBytes { Data($0) }
                element = SCNGeometryElement(
                    data: idxData,
                    primitiveType: scnPrimType,
                    primitiveCount: primCount,
                    bytesPerIndex: MemoryLayout<UInt16>.size
                )
            } else {
                let idxData = finalIndices.withUnsafeBytes { Data($0) }
                element = SCNGeometryElement(
                    data: idxData,
                    primitiveType: scnPrimType,
                    primitiveCount: primCount,
                    bytesPerIndex: MemoryLayout<UInt32>.size
                )
            }

            let geometry = SCNGeometry(sources: sources, elements: [element])
            let material = resolveMaterial(index: prim.material, context: context)
            geometry.materials = [material]

            // Skeletal skinning attributes (JOINTS_0 / WEIGHTS_0)
            let jointIndices: [SIMD4<UInt16>]?
            let boneWeights: [SIMD4<Float>]?
            if let jAcc = prim.attributes["JOINTS_0"],
               let wAcc = prim.attributes["WEIGHTS_0"],
               let parsedJ = readJointIndicesUInt16(accessorIndex: jAcc, context: context),
               let parsedW = readBoneWeights(accessorIndex: wAcc, context: context),
               parsedJ.count == positions.count,
               parsedW.count == positions.count
            {
                jointIndices = parsedJ
                boneWeights = parsedW
            } else {
                jointIndices = nil
                boneWeights = nil
            }

            // Morph Targets (glTF 2.0 additive POSITION / NORMAL deltas -> normalized absolute SceneKit targets)
            var morphTargets: [SCNGeometry] = []
            if let rawTargets = prim.targets, !rawTargets.isEmpty {
                let cappedTargets = rawTargets.prefix(64)
                morphTargets.reserveCapacity(cappedTargets.count)
                for targetDict in cappedTargets {
                    guard let dPosAcc = targetDict["POSITION"],
                          let deltaPos = readVec3Array(accessorIndex: dPosAcc, context: context),
                          deltaPos.count == positions.count
                    else { continue }

                    var targetPositions = [SCNVector3]()
                    targetPositions.reserveCapacity(positions.count)
                    for i in 0..<positions.count {
                        let p = positions[i] + deltaPos[i]
                        targetPositions.append(SCNVector3(CGFloat(p.x), CGFloat(p.y), CGFloat(p.z)))
                    }

                    var targetSources: [SCNGeometrySource] = [
                        SCNGeometrySource(vertices: targetPositions)
                    ]

                    if let dNormAcc = targetDict["NORMAL"],
                       let deltaNorms = readVec3Array(accessorIndex: dNormAcc, context: context),
                       deltaNorms.count == normalsSIMD.count
                    {
                        var targetNormals = [SCNVector3]()
                        targetNormals.reserveCapacity(normalsSIMD.count)
                        for i in 0..<normalsSIMD.count {
                            let combined = normalsSIMD[i] + deltaNorms[i]
                            let len = simd_length(combined)
                            let n = len > 1e-6 ? (combined / len) : normalsSIMD[i]
                            targetNormals.append(SCNVector3(CGFloat(n.x), CGFloat(n.y), CGFloat(n.z)))
                        }
                        targetSources.append(SCNGeometrySource(normals: targetNormals))
                    } else {
                        targetSources.append(SCNGeometrySource(normals: scnNormals))
                    }

                    let targetGeom = SCNGeometry(sources: targetSources, elements: [])
                    morphTargets.append(targetGeom)
                }
            }

            results.append(BuiltPrimitive(
                geometry: geometry,
                vertexCount: positions.count,
                jointIndices: jointIndices,
                boneWeights: boneWeights,
                morphTargets: morphTargets
            ))
        }

        return results
    }

    private static func attachMorpherIfNeeded(
        to node: SCNNode,
        targets: [SCNGeometry],
        defaultWeights: [Float]?
    ) {
        guard !targets.isEmpty else { return }
        let morpher = SCNMorpher()
        morpher.targets = targets
        // Target geometries encode (base + delta), so SceneKit `.normalized` computes:
        // (1 - sum(w)) * base + sum(w * (base + delta)) = base + sum(w * delta), exact glTF 2.0 math.
        morpher.calculationMode = .normalized
        let weights = defaultWeights ?? []
        for idx in 0..<targets.count {
            let w = idx < weights.count ? weights[idx] : 0.0
            let safeW = w.isFinite ? CGFloat(w) : 0.0
            morpher.setWeight(safeW, forTargetAt: idx)
        }
        node.morpher = morpher
    }

    private static func attachSkins(
        pendingSkins: [PendingSkinBinding],
        context: DecodeContext,
        scene: SCNScene,
        visited: inout Set<Int>,
        scnNodesByIndex: inout [Int: SCNNode],
        meshNodeCount: inout Int,
        totalVertices: inout Int,
        morphTargetCount: inout Int
    ) -> Int {
        guard !pendingSkins.isEmpty, let skins = context.root.skins, !skins.isEmpty else {
            return 0
        }

        // Ensure every referenced joint node exists in the SceneKit hierarchy (even if not in root scene.nodes)
        var extraPending: [PendingSkinBinding] = []
        for skin in skins {
            for jointNodeIdx in skin.joints where scnNodesByIndex[jointNodeIdx] == nil {
                if let built = buildNode(
                    index: jointNodeIdx,
                    context: context,
                    visited: &visited,
                    scnNodesByIndex: &scnNodesByIndex,
                    meshNodeCount: &meshNodeCount,
                    totalVertices: &totalVertices,
                    morphTargetCount: &morphTargetCount,
                    pendingSkins: &extraPending
                ) {
                    scene.rootNode.addChildNode(built)
                }
            }
            if let skelIdx = skin.skeleton, scnNodesByIndex[skelIdx] == nil {
                if let built = buildNode(
                    index: skelIdx,
                    context: context,
                    visited: &visited,
                    scnNodesByIndex: &scnNodesByIndex,
                    meshNodeCount: &meshNodeCount,
                    totalVertices: &totalVertices,
                    morphTargetCount: &morphTargetCount,
                    pendingSkins: &extraPending
                ) {
                    scene.rootNode.addChildNode(built)
                }
            }
        }

        var attachedSkins = 0
        for binding in pendingSkins {
            guard binding.skinIndex >= 0, binding.skinIndex < skins.count else { continue }
            let skinDef = skins[binding.skinIndex]
            guard !skinDef.joints.isEmpty else { continue }

            let rawInvBind: [simd_float4x4]
            if let ibmAcc = skinDef.inverseBindMatrices,
               let parsed = readMat4Array(accessorIndex: ibmAcc, context: context)
            {
                rawInvBind = parsed
            } else {
                rawInvBind = []
            }

            // Build bone list & joint index remap table in case any joint index was invalid
            var bones: [SCNNode] = []
            var invBindValues: [NSValue] = []
            var jointRemap: [Int: UInt16] = [:]
            bones.reserveCapacity(skinDef.joints.count)
            invBindValues.reserveCapacity(skinDef.joints.count)

            for (jSlot, nodeIdx) in skinDef.joints.enumerated() {
                guard let boneNode = scnNodesByIndex[nodeIdx] else { continue }
                let mappedIdx = UInt16(min(bones.count, Int(UInt16.max)))
                jointRemap[jSlot] = mappedIdx
                bones.append(boneNode)
                let mat = jSlot < rawInvBind.count ? rawInvBind[jSlot] : matrix_identity_float4x4
                invBindValues.append(NSValue(scnMatrix4: SCNMatrix4(mat)))
            }
            guard !bones.isEmpty else { continue }

            let maxBoneIdx = UInt16(bones.count - 1)
            var packedIndices = [UInt16]()
            packedIndices.reserveCapacity(binding.jointIndices.count * 4)
            for j in binding.jointIndices {
                packedIndices.append(min(maxBoneIdx, jointRemap[Int(j.x)] ?? 0))
                packedIndices.append(min(maxBoneIdx, jointRemap[Int(j.y)] ?? 0))
                packedIndices.append(min(maxBoneIdx, jointRemap[Int(j.z)] ?? 0))
                packedIndices.append(min(maxBoneIdx, jointRemap[Int(j.w)] ?? 0))
            }

            let indicesData = packedIndices.withUnsafeBytes { Data($0) }
            let indicesSource = SCNGeometrySource(
                data: indicesData,
                semantic: .boneIndices,
                vectorCount: binding.jointIndices.count,
                usesFloatComponents: false,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<UInt16>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<UInt16>.size * 4
            )

            let weightsData = binding.boneWeights.withUnsafeBytes { Data($0) }
            let weightsSource = SCNGeometrySource(
                data: weightsData,
                semantic: .boneWeights,
                vectorCount: binding.boneWeights.count,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD4<Float>>.stride
            )

            let skinner = SCNSkinner(
                baseGeometry: binding.geometry,
                bones: bones,
                boneInverseBindTransforms: invBindValues,
                boneWeights: weightsSource,
                boneIndices: indicesSource
            )
            if let skelIdx = skinDef.skeleton, let skelNode = scnNodesByIndex[skelIdx] {
                skinner.skeleton = skelNode
            } else {
                skinner.skeleton = bones[0]
            }
            binding.node.skinner = skinner
            attachedSkins += 1
        }
        return attachedSkins
    }

    private static func computeSmoothNormals(positions: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        var accum = [SIMD3<Float>](repeating: .zero, count: positions.count)
        let triCount = indices.count / 3
        for t in 0..<triCount {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            let e1 = positions[i1] - positions[i0]
            let e2 = positions[i2] - positions[i0]
            let fn = simd_cross(e1, e2)
            accum[i0] += fn
            accum[i1] += fn
            accum[i2] += fn
        }
        return accum.map { v in
            let len = simd_length(v)
            return len > 1e-6 ? (v / len) : SIMD3<Float>(0, 1, 0)
        }
    }

    private static func computeSmoothNormalsForStrip(positions: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        var accum = [SIMD3<Float>](repeating: .zero, count: positions.count)
        guard indices.count >= 3 else {
            return Array(repeating: SIMD3<Float>(0, 1, 0), count: positions.count)
        }
        for t in 0..<(indices.count - 2) {
            let i0 = Int(indices[t])
            let i1 = Int(indices[t + (t % 2 == 0 ? 1 : 2)])
            let i2 = Int(indices[t + (t % 2 == 0 ? 2 : 1)])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            let e1 = positions[i1] - positions[i0]
            let e2 = positions[i2] - positions[i0]
            let fn = simd_cross(e1, e2)
            accum[i0] += fn
            accum[i1] += fn
            accum[i2] += fn
        }
        return accum.map { v in
            let len = simd_length(v)
            return len > 1e-6 ? (v / len) : SIMD3<Float>(0, 1, 0)
        }
    }

    // MARK: - PBR Material Resolution

    /// Converts a glTF 2.0 linear color channel `[0, 1]` to sRGB for `NSColor(srgbRed:...)`.
    private static func linearToSRGB(_ linear: Float) -> CGFloat {
        let clamped = max(0.0, min(1.0, linear))
        if clamped <= 0.0031308 {
            return CGFloat(clamped * 12.92)
        }
        return CGFloat(1.055 * pow(Double(clamped), 1.0 / 2.4) - 0.055)
    }

    private static func resolveMaterial(index: Int?, context: DecodeContext) -> SCNMaterial {
        if let index, let cached = context.materialCache[index] {
            return cached
        }
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.isDoubleSided = false

        guard let index, let mats = context.root.materials, index >= 0, index < mats.count else {
            mat.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1.0)
            mat.roughness.contents = NSNumber(value: 0.55)
            mat.metalness.contents = NSNumber(value: 0.05)
            return mat
        }

        let def = mats[index]
        mat.name = def.name
        mat.isDoubleSided = def.doubleSided ?? false
        let alphaMode = (def.alphaMode ?? "OPAQUE").uppercased()

        if let pbr = def.pbrMetallicRoughness {
            let factor = pbr.baseColorFactor ?? [1, 1, 1, 1]
            let linR = factor.count > 0 ? factor[0] : 1.0
            let linG = factor.count > 1 ? factor[1] : 1.0
            let linB = factor.count > 2 ? factor[2] : 1.0
            let a = CGFloat(max(0.0, min(1.0, factor.count > 3 ? factor[3] : 1.0)))

            let srgbR = linearToSRGB(linR)
            let srgbG = linearToSRGB(linG)
            let srgbB = linearToSRGB(linB)

            if let texInfo = pbr.baseColorTexture,
               let cg = resolveTextureImage(textureIndex: texInfo.index, context: context)
            {
                mat.diffuse.contents = cg
                applySampler(textureIndex: texInfo.index, to: mat.diffuse, context: context)
                if linR < 0.999 || linG < 0.999 || linB < 0.999 {
                    mat.multiply.contents = NSColor(srgbRed: srgbR, green: srgbG, blue: srgbB, alpha: 1.0)
                }
            } else {
                let effectiveAlpha: CGFloat = (alphaMode == "OPAQUE") ? 1.0 : a
                mat.diffuse.contents = NSColor(srgbRed: srgbR, green: srgbG, blue: srgbB, alpha: effectiveAlpha)
            }

            if alphaMode != "OPAQUE" && a < 0.999 {
                mat.transparency = a
            }

            let metallicFactor = pbr.metallicFactor ?? 1.0
            let roughnessFactor = pbr.roughnessFactor ?? 1.0

            if let mrInfo = pbr.metallicRoughnessTexture,
               let mrCG = resolveTextureImage(textureIndex: mrInfo.index, context: context)
            {
                // glTF 2.0 spec: metallic in Blue channel, roughness in Green channel
                mat.metalness.contents = mrCG
                mat.metalness.textureComponents = .blue
                mat.metalness.intensity = CGFloat(metallicFactor)
                applySampler(textureIndex: mrInfo.index, to: mat.metalness, context: context)

                mat.roughness.contents = mrCG
                mat.roughness.textureComponents = .green
                mat.roughness.intensity = CGFloat(roughnessFactor)
                applySampler(textureIndex: mrInfo.index, to: mat.roughness, context: context)
            } else {
                mat.metalness.contents = NSNumber(value: metallicFactor)
                mat.roughness.contents = NSNumber(value: roughnessFactor)
            }
        } else {
            mat.diffuse.contents = NSColor(calibratedWhite: 0.80, alpha: 1.0)
            mat.roughness.contents = NSNumber(value: 0.55)
            mat.metalness.contents = NSNumber(value: 0.0)
        }

        if let normInfo = def.normalTexture,
           let normCG = resolveTextureImage(textureIndex: normInfo.index, context: context)
        {
            mat.normal.contents = normCG
            mat.normal.intensity = CGFloat(normInfo.scale ?? 1.0)
            applySampler(textureIndex: normInfo.index, to: mat.normal, context: context)
        }

        if let aoInfo = def.occlusionTexture,
           let aoCG = resolveTextureImage(textureIndex: aoInfo.index, context: context)
        {
            mat.ambientOcclusion.contents = aoCG
            mat.ambientOcclusion.textureComponents = .red
            mat.ambientOcclusion.intensity = CGFloat(aoInfo.strength ?? 1.0)
            applySampler(textureIndex: aoInfo.index, to: mat.ambientOcclusion, context: context)
        }

        if let emInfo = def.emissiveTexture,
           let emCG = resolveTextureImage(textureIndex: emInfo.index, context: context)
        {
            mat.emission.contents = emCG
            applySampler(textureIndex: emInfo.index, to: mat.emission, context: context)
        } else if let ef = def.emissiveFactor, ef.count >= 3, (ef[0] > 0 || ef[1] > 0 || ef[2] > 0) {
            mat.emission.contents = NSColor(
                srgbRed: linearToSRGB(ef[0]),
                green: linearToSRGB(ef[1]),
                blue: linearToSRGB(ef[2]),
                alpha: 1.0
            )
        }

        switch alphaMode {
        case "BLEND":
            mat.transparencyMode = .aOne
            mat.writesToDepthBuffer = false
        case "MASK":
            mat.transparencyMode = .aOne
            mat.writesToDepthBuffer = true
            let cutoff = max(0.0, min(1.0, def.alphaCutoff ?? 0.5))
            let cutoffLiteral = String(format: "%.6f", cutoff)
            mat.shaderModifiers = [
                .fragment: """
                if (_output.color.a < \(cutoffLiteral)) {
                    discard_fragment();
                }
                _output.color.a = 1.0;
                """
            ]
        default:
            mat.writesToDepthBuffer = true
        }

        context.materialCache[index] = mat
        return mat
    }

    private static func resolveTextureImage(textureIndex: Int, context: DecodeContext) -> CGImage? {
        guard let textures = context.root.textures, textureIndex >= 0, textureIndex < textures.count else {
            return nil
        }
        guard let sourceIdx = textures[textureIndex].source else { return nil }
        return loadCGImage(imageIndex: sourceIdx, context: context)
    }

    private static func applySampler(textureIndex: Int, to prop: SCNMaterialProperty, context: DecodeContext) {
        guard let textures = context.root.textures, textureIndex >= 0, textureIndex < textures.count,
              let samplerIdx = textures[textureIndex].sampler,
              let samplers = context.root.samplers, samplerIdx >= 0, samplerIdx < samplers.count
        else {
            prop.wrapS = .repeat
            prop.wrapT = .repeat
            return
        }
        let s = samplers[samplerIdx]
        prop.wrapS = wrapMode(s.wrapS)
        prop.wrapT = wrapMode(s.wrapT)
    }

    private static func wrapMode(_ gltfMode: Int?) -> SCNWrapMode {
        switch gltfMode {
        case 33071: return .clamp // CLAMP_TO_EDGE
        case 33648: return .mirror // MIRRORED_REPEAT
        default: return .repeat // REPEAT (10497)
        }
    }

    // MARK: - Keyframe Animations (TRS Channels -> SCNAnimationPlayer)

    private static func attachAnimations(
        _ animations: [GltfAnimation],
        context: DecodeContext,
        scnNodesByIndex: [Int: SCNNode]
    ) -> Int {
        var attachedCount = 0
        for (animIdx, anim) in animations.enumerated() {
            // Pass 1: Read valid channel timelines to establish animation-wide [minTime, maxTime].
            // Handles Blender/DCC exports whose clip starts at t > 0 without freezing the opening frames.
            struct ChannelInput {
                let nodeIdx: Int
                let channel: GltfAnimationChannel
                let sampler: GltfAnimationSampler
                let times: [Float]
            }

            var resolvedChannels: [ChannelInput] = []
            resolvedChannels.reserveCapacity(anim.channels.count)
            var animMinTime: Float = .greatestFiniteMagnitude
            var animMaxTime: Float = -.greatestFiniteMagnitude

            for ch in anim.channels {
                guard let nodeIdx = ch.target.node,
                      scnNodesByIndex[nodeIdx] != nil,
                      ch.sampler >= 0, ch.sampler < anim.samplers.count
                else { continue }

                let sampler = anim.samplers[ch.sampler]
                guard let times = readFloatArray(accessorIndex: sampler.input, context: context),
                      !times.isEmpty
                else { continue }

                let chMin = times.min() ?? times[0]
                let chMax = times.max() ?? times[times.count - 1]
                guard chMin.isFinite && chMax.isFinite else { continue }
                animMinTime = min(animMinTime, chMin)
                animMaxTime = max(animMaxTime, chMax)
                resolvedChannels.append(ChannelInput(nodeIdx: nodeIdx, channel: ch, sampler: sampler, times: times))
            }

            guard !resolvedChannels.isEmpty, animMaxTime > animMinTime else { continue }
            let timeOrigin: Double = Double(animMinTime)
            let clipDuration: Double = Double(animMaxTime - animMinTime)
            guard clipDuration > 0.001 else { continue }

            var groupAnimationsByNode: [Int: [CAKeyframeAnimation]] = [:]
            var morphAnimationsByTargetNode: [ObjectIdentifier: (node: SCNNode, animations: [CAKeyframeAnimation])] = [:]

            for item in resolvedChannels {
                let times = item.times
                let kfCount = times.count
                let keyTimes = times.map { t in
                    let normalized = (Double(t) - timeOrigin) / clipDuration
                    return NSNumber(value: max(0.0, min(1.0, normalized)))
                }

                let interp = (item.sampler.interpolation ?? "LINEAR").uppercased()
                let isStep = (interp == "STEP")
                let isCubic = (interp == "CUBICSPLINE")

                switch item.channel.target.path {
                case "translation":
                    guard let vecs = readVec3Array(accessorIndex: item.sampler.output, context: context) else {
                        continue
                    }
                    let values: [SIMD3<Float>]
                    if isCubic {
                        // glTF CUBICSPLINE packs [inTangent, value, outTangent] per keyframe
                        guard vecs.count >= kfCount * 3 else { continue }
                        values = (0..<kfCount).map { vecs[$0 * 3 + 1] }
                    } else {
                        guard vecs.count >= kfCount else { continue }
                        values = Array(vecs.prefix(kfCount))
                    }
                    let ka = CAKeyframeAnimation(keyPath: "position")
                    ka.keyTimes = keyTimes
                    ka.values = values.map { NSValue(scnVector3: SCNVector3($0.x, $0.y, $0.z)) }
                    ka.duration = clipDuration
                    ka.calculationMode = isStep ? .discrete : .linear
                    groupAnimationsByNode[item.nodeIdx, default: []].append(ka)

                case "rotation":
                    guard let quats = readVec4Array(accessorIndex: item.sampler.output, context: context, defaultW: 1.0) else {
                        continue
                    }
                    let extracted: [SIMD4<Float>]
                    if isCubic {
                        // glTF CUBICSPLINE packs [inTangent, value, outTangent] per keyframe
                        guard quats.count >= kfCount * 3 else { continue }
                        extracted = (0..<kfCount).map { quats[$0 * 3 + 1] }
                    } else {
                        guard quats.count >= kfCount else { continue }
                        extracted = Array(quats.prefix(kfCount))
                    }

                    // Normalize and enforce shortest-arc quaternion hemisphere continuity (dot(prev, curr) >= 0)
                    var continuous: [SIMD4<Float>] = []
                    continuous.reserveCapacity(extracted.count)
                    for rawQ in extracted {
                        let len = simd_length(rawQ)
                        var q = len > 1e-6 ? (rawQ / len) : SIMD4<Float>(0, 0, 0, 1)
                        if let prev = continuous.last, simd_dot(prev, q) < 0 {
                            q = -q
                        }
                        continuous.append(q)
                    }

                    let ka = CAKeyframeAnimation(keyPath: "orientation")
                    ka.keyTimes = keyTimes
                    ka.values = continuous.map { NSValue(scnVector4: SCNVector4($0.x, $0.y, $0.z, $0.w)) }
                    ka.duration = clipDuration
                    ka.calculationMode = isStep ? .discrete : .linear
                    groupAnimationsByNode[item.nodeIdx, default: []].append(ka)

                case "scale":
                    guard let vecs = readVec3Array(accessorIndex: item.sampler.output, context: context) else {
                        continue
                    }
                    let values: [SIMD3<Float>]
                    if isCubic {
                        // glTF CUBICSPLINE packs [inTangent, value, outTangent] per keyframe
                        guard vecs.count >= kfCount * 3 else { continue }
                        values = (0..<kfCount).map { vecs[$0 * 3 + 1] }
                    } else {
                        guard vecs.count >= kfCount else { continue }
                        values = Array(vecs.prefix(kfCount))
                    }
                    let ka = CAKeyframeAnimation(keyPath: "scale")
                    ka.keyTimes = keyTimes
                    ka.values = values.map { NSValue(scnVector3: SCNVector3($0.x, $0.y, $0.z)) }
                    ka.duration = clipDuration
                    ka.calculationMode = isStep ? .discrete : .linear
                    groupAnimationsByNode[item.nodeIdx, default: []].append(ka)

                case "weights":
                    guard let hostNode = scnNodesByIndex[item.nodeIdx],
                          let rawFloats = readFloatArray(accessorIndex: item.sampler.output, context: context),
                          !rawFloats.isEmpty
                    else { continue }

                    let morphNodes: [SCNNode]
                    if hostNode.morpher != nil {
                        morphNodes = [hostNode]
                    } else {
                        morphNodes = hostNode.childNodes.filter { $0.morpher != nil }
                    }
                    guard !morphNodes.isEmpty else { continue }

                    let stridePerKey = isCubic ? (kfCount * 3) : kfCount
                    guard stridePerKey > 0, rawFloats.count >= stridePerKey else { continue }
                    let targetCount = rawFloats.count / stridePerKey
                    guard targetCount > 0 else { continue }

                    for morphNode in morphNodes {
                        let available = morphNode.morpher?.targets.count ?? 0
                        let activeTargets = min(available, targetCount)
                        guard activeTargets > 0 else { continue }

                        var morphKAs: [CAKeyframeAnimation] = []
                        morphKAs.reserveCapacity(activeTargets)
                        for t in 0..<activeTargets {
                            var vals: [NSNumber] = []
                            vals.reserveCapacity(kfCount)
                            for k in 0..<kfCount {
                                let idx = isCubic
                                    ? ((k * 3 + 1) * targetCount + t)
                                    : (k * targetCount + t)
                                let v = idx < rawFloats.count && rawFloats[idx].isFinite ? rawFloats[idx] : 0.0
                                vals.append(NSNumber(value: v))
                            }
                            let ka = CAKeyframeAnimation(keyPath: "morpher.weights[\(t)]")
                            ka.keyTimes = keyTimes
                            ka.values = vals
                            ka.duration = clipDuration
                            ka.calculationMode = isStep ? .discrete : .linear
                            morphKAs.append(ka)
                        }
                        if morphNode === hostNode {
                            groupAnimationsByNode[item.nodeIdx, default: []].append(contentsOf: morphKAs)
                        } else {
                            let oid = ObjectIdentifier(morphNode)
                            var entry = morphAnimationsByTargetNode[oid] ?? (morphNode, [])
                            entry.animations.append(contentsOf: morphKAs)
                            morphAnimationsByTargetNode[oid] = entry
                        }
                    }

                default:
                    continue
                }
            }

            guard !groupAnimationsByNode.isEmpty || !morphAnimationsByTargetNode.isEmpty else { continue }
            let baseKey = anim.name?.isEmpty == false ? anim.name! : "gltf_anim_\(animIdx)"
            for (nodeIdx, kas) in groupAnimationsByNode {
                guard let node = scnNodesByIndex[nodeIdx] else { continue }
                let group = CAAnimationGroup()
                group.animations = kas
                group.duration = clipDuration
                group.repeatCount = .greatestFiniteMagnitude
                group.isRemovedOnCompletion = false
                let scnAnim = SCNAnimation(caAnimation: group)
                scnAnim.repeatCount = .greatestFiniteMagnitude
                let player = SCNAnimationPlayer(animation: scnAnim)
                node.addAnimationPlayer(player, forKey: baseKey)
            }
            for (_, entry) in morphAnimationsByTargetNode {
                let group = CAAnimationGroup()
                group.animations = entry.animations
                group.duration = clipDuration
                group.repeatCount = .greatestFiniteMagnitude
                group.isRemovedOnCompletion = false
                let scnAnim = SCNAnimation(caAnimation: group)
                scnAnim.repeatCount = .greatestFiniteMagnitude
                let player = SCNAnimationPlayer(animation: scnAnim)
                entry.node.addAnimationPlayer(player, forKey: baseKey)
            }
            attachedCount += 1
        }
        return attachedCount
    }

    // MARK: - Little-Endian Binary Helpers

    private static func readLEUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readLEUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readLEFloat32(_ data: Data, at offset: Int) -> Float {
        Float(bitPattern: readLEUInt32(data, at: offset))
    }
}
