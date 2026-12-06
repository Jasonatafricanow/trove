#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Suite: p3_spatial_tools (Phase 3 D4 3D/PBR/HDRI + D5 LUT/Shader/Design Atoms + Multiview AI + Rust E2E)

@MainActor
func runV09SpatialToolsProbeSuite(tempRoot: URL, includeRustWave3: Bool = true) async -> [E2ECaseResult] {
    var results: [E2ECaseResult] = [
        await runP3Lut3DWallRendererAndSpatialEnvironment(tempRoot: tempRoot),
        await runP3MetalShaderSandboxGuardAndCanaryCircuitBreaker(tempRoot: tempRoot),
        await runP3DesignAtomColorMathAndSafetensorsHeader(tempRoot: tempRoot),
        await runP3MultiviewSnapshotsEmbeddingPoolAndScopedVecIndex(tempRoot: tempRoot),
    ]
    if includeRustWave3 {
        results.append(await runP3RustPbrSafetensorsLutAbrEndToEnd(tempRoot: tempRoot))
    }
    return results
}

// MARK: - Case 1: 3D LUT (.cube Validation + LutWallRenderer Metal 3D/2D Slice + releaseAll() -> 0 B) & SpatialStageEnvironment

@MainActor
private func runP3Lut3DWallRendererAndSpatialEnvironment(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p3_spatial_tools", name: "p3_lut3d_wall_renderer_and_spatial_environment") {
        let caseDir = try E2EProbeUtil.makeTempDir("p3_lut_spatial_env", under: tempRoot)
        let fm = FileManager.default

        // 1) Synthesize a valid 4x4x4 .cube file + malformed fixtures for LUT3DLoader validation
        let validCubeURL = caseDir.appendingPathComponent("TroveTealOrange.cube")
        try p3BuildSyntheticCubeText(title: "Trove Teal Orange", size: 4).write(to: validCubeURL, atomically: true, encoding: .utf8)

        var validParseOk = false
        if let loaded = try? LUT3DLoader.load(fromFileURL: validCubeURL) {
            validParseOk = (loaded.size == 4)
                && (loaded.entryCount == 64)
                && (loaded.title == "Trove Teal Orange")
                && (loaded.rgbaHalfPixels.count == 64 * 4)
                && (loaded.domainMin == SIMD3<Float>(0, 0, 0))
                && (loaded.domainMax == SIMD3<Float>(1, 1, 1))
        }

        // Reject size out of 2..=65, invalid domain (min >= max), truncated entries, and > 8 MiB file
        let badSizeSmallRejected: Bool = {
            do {
                _ = try LUT3DLoader.parse(cubeString: "LUT_3D_SIZE 1\n0 0 0\n")
                return false
            } catch LUT3DError.invalidSize(1) { return true } catch { return false }
        }()
        let badSizeLargeRejected: Bool = {
            do {
                _ = try LUT3DLoader.parse(cubeString: "LUT_3D_SIZE 66\n0 0 0\n")
                return false
            } catch LUT3DError.invalidSize(66) { return true } catch { return false }
        }()
        let badDomainRejected: Bool = {
            do {
                _ = try LUT3DLoader.parse(cubeString: """
                LUT_3D_SIZE 2
                DOMAIN_MIN 1.0 0.0 0.0
                DOMAIN_MAX 0.5 1.0 1.0
                0 0 0
                1 0 0
                0 1 0
                1 1 0
                0 0 1
                1 0 1
                0 1 1
                1 1 1
                """)
                return false
            } catch LUT3DError.invalidDomain { return true } catch { return false }
        }()
        let truncatedRejected: Bool = {
            do {
                _ = try LUT3DLoader.parse(cubeString: "LUT_3D_SIZE 4\n0 0 0\n1 1 1\n")
                return false
            } catch LUT3DError.truncatedData(let expected, let actual) {
                return expected == 64 && actual == 2
            } catch { return false }
        }()

        let oversizedURL = caseDir.appendingPathComponent("Oversized.cube")
        let oversizedRejected: Bool = {
            let oversized = Data(repeating: 0x23, count: Int(LUT3DLoader.maxFileBytes) + 64)
            guard (try? oversized.write(to: oversizedURL, options: .atomic)) != nil else { return false }
            defer { try? fm.removeItem(at: oversizedURL) }
            do {
                _ = try LUT3DLoader.load(fromFileURL: oversizedURL)
                return false
            } catch LUT3DError.fileTooLarge { return true } catch { return false }
        }()

        let builtInRec709 = LUT3DLoader.makeBuiltInRec709()
        let builtInIdentity = LUT3DLoader.makeIdentity(size: 4)
        let loaderValidationOk = validParseOk && badSizeSmallRejected && badSizeLargeRejected
            && badDomainRejected && truncatedRejected && oversizedRejected
            && builtInRec709.size == 17 && builtInIdentity.entryCount == 64

        // 2) LutWallRenderer offscreen Metal 3D + 2D-slice + studio ColorChecker textures & releaseAll() -> 0 B VRAM
        var lutRendererOk = false
        var peakGpuBytes = 0
        if let dev = MTLCreateSystemDefaultDevice() {
            let renderer = LutWallRenderer(device: dev)
            let initZeroOk = (renderer.cachedEntryCount == 0 && renderer.currentGpuBytes == 0)

            var loadedEntryOk = false
            if let entry = try? renderer.loadLUT(atPath: validCubeURL.path, include2DSlice: true) {
                loadedEntryOk = (entry.texture3D.textureType == .type3D)
                    && (entry.texture3D.width == 4 && entry.texture3D.height == 4 && entry.texture3D.depth == 4)
                    && (entry.texture3D.pixelFormat == .rgba16Float)
                    && (entry.texture2DSlice != nil)
                    && (entry.texture2DSlice?.textureType == .type2D)
                    && (entry.texture2DSlice?.width == 16 && entry.texture2DSlice?.height == 4)
                    && (renderer.cachedEntryCount == 1)
                    && (renderer.currentGpuBytes > 0)
            }

            let refTex = renderer.sharedReferenceTexture()
            peakGpuBytes = renderer.currentGpuBytes
            let refTexOk = (refTex != nil)
                && (refTex?.width == 640 && refTex?.height == 420)
                && (peakGpuBytes >= 640 * 420 * 4)
                && (peakGpuBytes <= LutWallRenderer.defaultMaxMemoryBytes)

            renderer.releaseAll()
            let releasedZeroOk = (renderer.cachedEntryCount == 0 && renderer.currentGpuBytes == 0)
            lutRendererOk = initZeroOk && loadedEntryOk && refTexOk && releasedZeroOk
        }

        // 3) SpatialStageEnvironment.shared shared HDRI IBL + PBRNamingStandard canonical export naming
        let envImgURL = caseDir.appendingPathComponent("studio_hdri_env.png")
        let envWritten = E2EProbeUtil.writeSyntheticImage(
            to: envImgURL, width: 256, height: 128, r: 220, g: 185, b: 140, type: .png
        )
        let env = SpatialStageEnvironment.shared
        env.clearActiveHDRI()
        defer { env.clearActiveHDRI() }

        env.setActiveHDRI(path: envImgURL.path, title: "Studio Sunset")
        let envSetOk = envWritten
            && env.isActiveHDRI(path: envImgURL.path)
            && env.activeHDRITitle == "Studio Sunset"
        let envCG1 = env.loadActiveEnvironmentCGImage(maxPixelSize: 256)
        let envCG2 = env.loadActiveEnvironmentCGImage(maxPixelSize: 256)
        let envLoadedOk = (envCG1 != nil) && (envCG1?.width ?? 0) > 0 && (envCG2 != nil)

        env.clearActiveHDRI()
        let envClearedOk = (env.activeHDRIPath == nil)
            && (env.activeHDRITitle == nil)
            && (env.loadActiveEnvironmentCGImage() == nil)

        let pbrNamingOk = (PBRNamingStandard.blender.filename(base: "brick", slot: "albedo", ext: "png") == "brick_Color.png")
            && (PBRNamingStandard.unreal.filename(base: "brick", slot: "normal", ext: "png") == "T_brick_N.png")
            && (PBRNamingStandard.unity.filename(base: "brick", slot: "roughness", ext: "png") == "brick_Roughness.png")
        let spatialEnvOk = envSetOk && envLoadedOk && envClearedOk && pbrNamingOk

        let passed = loaderValidationOk && lutRendererOk && spatialEnvOk
        let detail = passed
            ? "LUT3DLoader validated 4^3 .cube + 5 fail-closed guards; LutWallRenderer allocated type3D+2D-slice+640x420 chart (\(peakGpuBytes)B)->releaseAll(0B); SpatialStageEnvironment IBL & Blender/UE/Unity PBR naming OK"
            : "loader=\(loaderValidationOk)(valid=\(validParseOk),sm=\(badSizeSmallRejected),lg=\(badSizeLargeRejected),dom=\(badDomainRejected),trunc=\(truncatedRejected),over=\(oversizedRejected)) lutRen=\(lutRendererOk)(peak=\(peakGpuBytes)B) env=\(spatialEnvOk)(set=\(envSetOk),load=\(envLoadedOk),clr=\(envClearedOk),pbr=\(pbrNamingOk))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: ["lut_renderer_peak_gpu_bytes": peakGpuBytes]
        )
    }
}

// MARK: - Case 2: Metal Shader Sandbox Static Guard (<= 4096 Loops) + 128x128 Offscreen GPU Canary Circuit-Breaker

@MainActor
private func runP3MetalShaderSandboxGuardAndCanaryCircuitBreaker(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p3_spatial_tools", name: "p3_metal_shader_sandbox_guard_and_canary_circuit_breaker") {
        // 1) Static fail-closed denylist matrix
        let forbiddenSamples: [(label: String, src: String)] = [
            ("include", "#include <metal_stdlib>\nreturn float4(1.0);"),
            ("atomic", "atomic_uint x; return float4(1.0);"),
            ("device_ptr", "device float* buf; *buf = 1.0; return float4(1.0);"),
            ("raw_ptr_write", "float x = 1.0; float* p = &x; *p = 2.0; return float4(x);"),
            ("threadgroup_barrier", "threadgroup float s[8]; threadgroup_barrier(mem_flags::mem_threadgroup); return float4(1.0);"),
            ("compute_kernel", "kernel void rogue() {}"),
            ("tex_write", "u_tex0.write(float4(1.0), uint2(0)); return float4(1.0);"),
            ("explicit_binding", "constant float4& b [[buffer(1)]]; return b;"),
            ("arrow_deref", "return float4(ptr->x, 0.0, 0.0, 1.0);"),
            ("goto_jump", "loop: goto loop; return float4(1.0);"),
        ]

        var missedBlocks: [String] = []
        for item in forbiddenSamples {
            if case .success = ShaderSandboxGuard.preprocessAndValidate(item.src) {
                missedBlocks.append(item.label)
            }
        }

        let emptyRejected: Bool = {
            if case .failure(.emptySource) = ShaderSandboxGuard.preprocessAndValidate("   \n ") { return true }
            return false
        }()
        let unbalancedRejected: Bool = {
            if case .failure(.unbalancedBraces) = ShaderSandboxGuard.preprocessAndValidate("return float4(1.0); }") { return true }
            return false
        }()
        let denylistOk = missedBlocks.isEmpty && emptyRejected && unbalancedRejected

        // 2) Safe shader with `for` + `while` -> verify <= 4096 loop guard injection + read-only harness
        let safeSource = """
        float acc = 0.0;
        for (int i = 0; i < 16; i++) {
            acc += sin(uv.x * 6.28318 + float(i) * 0.15 + u_time);
        }
        int k = 0;
        while (k < 4) {
            acc *= 0.92;
            k++;
        }
        return float4(uv.x, uv.y, fract(abs(acc)), 1.0);
        """

        var guardedMSL: String? = nil
        if case .success(let msl) = ShaderSandboxGuard.preprocessAndValidate(safeSource) {
            guardedMSL = msl
        }
        let loopGuardsInjectedOk: Bool = {
            guard let msl = guardedMSL else { return false }
            return msl.contains("_trove_guard_1")
                && msl.contains("_trove_guard_2")
                && msl.contains("> \(ShaderSandboxGuard.maxLoopIterations)u")
                && msl.contains("trove_sandbox_vs")
                && msl.contains("trove_sandbox_fs")
        }()

        // 3) 128x128 offscreen GPU canary probe: safe passes, syntax error trips compilationFailed,
        //    and heavy shader trips canaryTimeout (> 120 ms) or canaryGPUError circuit-breaker
        var safeCanaryOk = false
        var safeCanaryMs = -1.0
        var compileFailTripsOk = false
        var timeoutTripsOk = false
        var timeoutDurationMs = -1.0

        if let dev = MTLCreateSystemDefaultDevice(), let msl = guardedMSL {
            switch ShaderSandboxGuard.runCanaryProbe(mslSource: msl, device: dev) {
            case .success(let res):
                safeCanaryMs = res.gpuDurationMs
                safeCanaryOk = (res.gpuDurationMs >= 0.0 && res.gpuDurationMs <= 120.0)
            case .failure:
                safeCanaryOk = false
            }

            let brokenMSL = """
            #include <metal_stdlib>
            using namespace metal;
            fragment float4 trove_sandbox_fs() { return undeclared_symbol_xyz; }
            """
            if case .failure(.compilationFailed) = ShaderSandboxGuard.runCanaryProbe(mslSource: brokenMSL, device: dev) {
                compileFailTripsOk = true
            }

            let heavyTiers: [(Int, Int)] = [(800, 800), (1600, 1600), (3000, 2500), (4000, 4000)]
            for (outerN, innerN) in heavyTiers {
                let heavySrc = """
                float acc = uv.x * 1.37 + uv.y * 0.73 + u_time * 0.01;
                for (int i = 0; i < \(outerN); i++) {
                    for (int j = 0; j < \(innerN); j++) {
                        acc = sin(acc + float(i) * 0.00031 + float(j) * 0.00017);
                    }
                }
                return float4(fract(abs(acc)), uv.x, uv.y, 1.0);
                """
                guard case .success(let heavyMSL) = ShaderSandboxGuard.preprocessAndValidate(heavySrc) else { continue }
                switch ShaderSandboxGuard.runCanaryProbe(mslSource: heavyMSL, device: dev) {
                case .failure(.canaryTimeout(let ms)):
                    timeoutTripsOk = (ms > 120.0)
                    timeoutDurationMs = ms
                case .failure(.canaryGPUError):
                    timeoutTripsOk = true
                case .success, .failure:
                    break
                }
                if timeoutTripsOk { break }
            }
        }

        let passed = denylistOk && loopGuardsInjectedOk && safeCanaryOk && compileFailTripsOk && timeoutTripsOk
        let detail = passed
            ? "ShaderSandboxGuard verified: 10/10 forbidden constructs + empty/braces blocked, <=4096 loop guards injected, 128x128 canary passed safe shader (\(String(format: "%.2f", safeCanaryMs))ms), tripped compilationFailed & heavy timeout (\(String(format: "%.1f", timeoutDurationMs))ms > 120ms)"
            : "deny=\(denylistOk)(missed=\(missedBlocks),empty=\(emptyRejected),braces=\(unbalancedRejected)) loopInj=\(loopGuardsInjectedOk) safeCanary=\(safeCanaryOk)(\(String(format: "%.2f", safeCanaryMs))ms) compFail=\(compileFailTripsOk) timeout=\(timeoutTripsOk)(\(String(format: "%.1f", timeoutDurationMs))ms)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "forbidden_blocked_count": forbiddenSamples.count - missedBlocks.count,
                "safe_canary_gpu_ms": (safeCanaryMs * 1000.0).rounded() / 1000.0,
                "timeout_canary_gpu_ms": (timeoutDurationMs * 1000.0).rounded() / 1000.0,
            ]
        )
    }
}

// MARK: - Case 3: DesignAtomColorMath (OKLCH / WCAG 2.1) & Zero-Weight Safetensors Header Parser

@MainActor
private func runP3DesignAtomColorMathAndSafetensorsHeader(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p3_spatial_tools", name: "p3_design_atom_color_math_and_safetensors_header") {
        let caseDir = try E2EProbeUtil.makeTempDir("p3_design_atoms", under: tempRoot)

        // 1) DesignAtomColorMath Hex parsing, OKLCH conversion (Bjorn Ottosson reference values), WCAG 2.1 contrast & formatters
        let white = DesignAtomColorMath.parseHex("#FFFFFF")
        let black = DesignAtomColorMath.parseHex("#000000")
        let pureRed = DesignAtomColorMath.parseHex("F00")
        let brandBlue = DesignAtomColorMath.parseHex("#1D4ED8")
        let midGray = DesignAtomColorMath.parseHex("#777777")
        let badHex = DesignAtomColorMath.parseHex("not-a-hex")

        var colorMathOk = false
        var bwRatio = 0.0
        var redLCH: (l: Double, c: Double, h: Double) = (0, 0, 0)
        if let white, let black, let pureRed, let brandBlue, let midGray, badHex == nil {
            let whiteLCH = DesignAtomColorMath.toOKLCH(white)
            let blackLCH = DesignAtomColorMath.toOKLCH(black)
            redLCH = DesignAtomColorMath.toOKLCH(pureRed)
            let blueLCH = DesignAtomColorMath.toOKLCH(brandBlue)

            let whiteOk = abs(whiteLCH.l - 1.0) < 0.002 && whiteLCH.c < 0.002
                && abs(DesignAtomColorMath.relativeLuminance(white) - 1.0) < 0.001
            let blackOk = abs(blackLCH.l) < 0.002 && blackLCH.c < 0.002
                && abs(DesignAtomColorMath.relativeLuminance(black)) < 0.001
            // sRGB #FF0000 reference OKLCH: L ~= 0.62795, C ~= 0.25768, H ~= 29.23 deg
            let redOk = abs(redLCH.l - 0.628) < 0.01 && abs(redLCH.c - 0.258) < 0.01 && abs(redLCH.h - 29.23) < 1.5
            let blueOk = (blueLCH.l > 0.35 && blueLCH.l < 0.60) && (blueLCH.c > 0.15) && (blueLCH.h > 245.0 && blueLCH.h < 275.0)

            bwRatio = DesignAtomColorMath.contrastRatio(black, white)
            let sameRatio = DesignAtomColorMath.contrastRatio(midGray, midGray)
            let blueOnWhite = DesignAtomColorMath.contrastRatio(brandBlue, white)

            let wcagOk = abs(bwRatio - 21.0) < 0.01
                && DesignAtomColorMath.wcagGrade(ratio: bwRatio) == "AAA"
                && abs(sameRatio - 1.0) < 0.001
                && DesignAtomColorMath.wcagGrade(ratio: sameRatio) == "Fail"
                && blueOnWhite >= 4.5
                && (DesignAtomColorMath.wcagGrade(ratio: blueOnWhite) == "AA" || DesignAtomColorMath.wcagGrade(ratio: blueOnWhite) == "AAA")
                && DesignAtomColorMath.wcagGrade(ratio: 3.5) == "AA+"

            let fmtOk = DesignAtomColorMath.formatOKLCH(brandBlue).hasPrefix("oklch(")
                && DesignAtomColorMath.formatSwiftUIColor(brandBlue).hasPrefix("Color(red:")
                && DesignAtomColorMath.formatCSSVariable(index: 0, hex: "#1d4ed8", tokenName: "brand") == "--brand: #1D4ED8;"

            colorMathOk = whiteOk && blackOk && redOk && blueOk && wcagOk && fmtOk
        }

        // 2) Safetensors zero-weight-load header inspector (8B LE headerLen + JSON <= 2 MiB guard)
        let stURL = caseDir.appendingPathComponent("flux_style_lora.safetensors")
        let stHeaderObj: [String: Any] = [
            "__metadata__": [
                "modelspec.architecture": "flux-lora",
                "modelspec.trigger_phrase": "trove_neon, volumetric_light",
                "ss_network_dim": "16",
            ],
            "double_blocks.0.lora_down.weight": ["dtype": "BF16", "shape": [16, 64], "data_offsets": [0, 8]],
            "double_blocks.0.lora_up.weight": ["dtype": "BF16", "shape": [64, 16], "data_offsets": [8, 16]],
        ]
        var safetensorsOk = false
        if let jsonData = try? JSONSerialization.data(withJSONObject: stHeaderObj, options: [.sortedKeys]) {
            var bytes = Data()
            bytes.appendLE(UInt64(jsonData.count))
            bytes.append(jsonData)
            bytes.append(Data(repeating: 0x00, count: 16))
            try? bytes.write(to: stURL, options: .atomic)

            if let summary = SafetensorsHeaderSummary.inspect(url: stURL, fallbackArch: nil) {
                let validSummaryOk = (summary.architecture == "flux-lora")
                    && (summary.tensorCount == 2)
                    && summary.precisionSummary.contains("BF16")
                    && summary.triggerWords.contains("trove_neon")
                    && summary.triggerWords.contains("volumetric_light")

                // Fail-closed: headerLen > 2 MiB must return nil without allocating huge buffer
                let evilStURL = caseDir.appendingPathComponent("oversized_header.safetensors")
                var evil = Data()
                evil.appendLE(UInt64(10 * 1024 * 1024))
                evil.append(Data("{}".utf8))
                try? evil.write(to: evilStURL, options: .atomic)
                let hugeRejectedOk = (SafetensorsHeaderSummary.inspect(url: evilStURL, fallbackArch: nil) == nil)
                safetensorsOk = validSummaryOk && hugeRejectedOk
            }
        }

        let passed = colorMathOk && safetensorsOk
        let detail = passed
            ? "DesignAtomColorMath OK (B/W WCAG=\(String(format: "%.2f", bwRatio)) AAA, #FF0000 OKLCH=(\(String(format: "%.3f", redLCH.l)),\(String(format: "%.3f", redLCH.c)),\(String(format: "%.1f", redLCH.h)))); Safetensors header-only parser & 2 MiB guard OK"
            : "colorMath=\(colorMathOk)(bw=\(String(format: "%.2f", bwRatio)),red=\(redLCH)) safetensors=\(safetensorsOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: ["wcag_bw_ratio": (bwRatio * 1000.0).rounded() / 1000.0]
        )
    }
}

// MARK: - Case 4: AICoreMLSupport 3D(4v)/PBR(2v)/HDRI(2v) Snapshots, poolMultiviewEmbedding & VecIndex Scope-Aware 0-Leak

@MainActor
private func runP3MultiviewSnapshotsEmbeddingPoolAndScopedVecIndex(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p3_spatial_tools", name: "p3_multiview_snapshots_embedding_pool_and_scoped_vec_index") {
        let caseDir = try E2EProbeUtil.makeTempDir("p3_multiview_ai_vec", under: tempRoot)
        let vecDir = try E2EProbeUtil.makeTempDir("visual_siglip2", under: caseDir)

        // 1) Synthesize minimal 3D .obj cube, PBR texture maps (albedo/normal/roughness), and 360 HDRI equirectangular map
        let cubeObjURL = caseDir.appendingPathComponent("studio_cube.obj")
        let pbrAlbedoURL = caseDir.appendingPathComponent("brick_albedo.png")
        let pbrNormalURL = caseDir.appendingPathComponent("brick_normal.png")
        let pbrRoughURL = caseDir.appendingPathComponent("brick_roughness.png")
        let hdriURL = caseDir.appendingPathComponent("sunset_360.png")

        let objText = """
        # Synthetic Trove unit cube
        v -0.5 -0.5  0.5
        v  0.5 -0.5  0.5
        v  0.5  0.5  0.5
        v -0.5  0.5  0.5
        v -0.5 -0.5 -0.5
        v  0.5 -0.5 -0.5
        v  0.5  0.5 -0.5
        v -0.5  0.5 -0.5
        f 1 2 3
        f 1 3 4
        f 5 7 6
        f 5 8 7
        f 4 3 7
        f 4 7 8
        f 1 6 2
        f 1 5 6
        f 2 6 7
        f 2 7 3
        f 5 1 4
        f 5 4 8
        """

        try E2EProbeUtil.expect(
            (try? objText.write(to: cubeObjURL, atomically: true, encoding: .utf8)) != nil
                && E2EProbeUtil.writeSyntheticImage(to: pbrAlbedoURL, width: 128, height: 128, r: 175, g: 82, b: 64, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: pbrNormalURL, width: 128, height: 128, r: 128, g: 128, b: 255, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: pbrRoughURL, width: 128, height: 128, r: 140, g: 140, b: 140, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: hdriURL, width: 256, height: 128, r: 235, g: 170, b: 115, type: .png),
            "failed creating 3D/PBR/HDRI synthetic fixtures"
        )

        let pbrMaps = AICoreMLSupport.PBRMaterialTexturePaths(
            albedo: pbrAlbedoURL.path, normal: pbrNormalURL.path, roughness: pbrRoughURL.path,
            metallic: nil, ao: nil, height: nil
        )

        // 2) Strict `aiIndexingAllowed = false` privacy guard across all 4 snapshot/pooling entry points
        let guard3DEmpty = AICoreMLSupport.render3DModelMultiviewSnapshots(url: cubeObjURL, size: 384, aiIndexingAllowed: false).isEmpty
        let guardPBREmpty = AICoreMLSupport.renderPBRMaterialSnapshots(maps: pbrMaps, size: 384, aiIndexingAllowed: false).isEmpty
        let guardHDRIEmpty = AICoreMLSupport.renderHDRI360Snapshots(url: hdriURL, size: 384, aiIndexingAllowed: false).isEmpty
        let guardDispatchEmpty = AICoreMLSupport.renderMultimodalSnapshots(url: cubeObjURL, traits: [.scene3D], size: 384, aiIndexingAllowed: false).isEmpty

        // 3) Render canonical multi-view offscreen snapshots (3D: 4x384, PBR: 2x384, HDRI: 2x384)
        let snaps3D = AICoreMLSupport.render3DModelMultiviewSnapshots(url: cubeObjURL, size: 384, aiIndexingAllowed: true)
        let snapsPBR = AICoreMLSupport.renderPBRMaterialSnapshots(maps: pbrMaps, size: 384, aiIndexingAllowed: true)
        let snapsHDRI = AICoreMLSupport.renderHDRI360Snapshots(url: hdriURL, size: 384, aiIndexingAllowed: true)
        let snapsDispatchedHDRI = AICoreMLSupport.renderMultimodalSnapshots(url: hdriURL, traits: [.hdri360], size: 128, aiIndexingAllowed: true)

        let views3DOk = (snaps3D.count == 4) && snaps3D.allSatisfy { $0.width == 384 && $0.height == 384 }
        let viewsPBROk = (snapsPBR.count == 2) && snapsPBR.allSatisfy { $0.width == 384 && $0.height == 384 }
        let viewsHDRIOk = (snapsHDRI.count == 2) && snapsHDRI.allSatisfy { $0.width == 384 && $0.height == 384 }
        let dispatchOk = (snapsDispatchedHDRI.count == 2)

        // Verify `poolMultiviewEmbedding` refuses to invoke encoder when `aiIndexingAllowed == false`
        var blockedEncoderCalls = 0
        let blockedPooled = try? AICoreMLSupport.poolMultiviewEmbedding(images: snaps3D, aiIndexingAllowed: false) { _ in
            blockedEncoderCalls += 1
            return [Float](repeating: 1.0, count: 768)
        }
        let privacyGuardOk = guard3DEmpty && guardPBREmpty && guardHDRIEmpty && guardDispatchEmpty
            && (blockedPooled == nil) && (blockedEncoderCalls == 0)

        // 4) Pool multi-view snapshots into ONE unit-length 768d vector per asset & upsert into Rust VecIndex
        func deterministic768Encoder(baseSeed: Int) -> (CGImage) -> [Float] {
            var viewIdx = 0
            return { img in
                let v = viewIdx
                viewIdx += 1
                var raw = [Float](repeating: 0.0, count: 768)
                for i in 0..<768 {
                    let phase = Float(baseSeed * 19 + i) * 0.13 + Float(v) * 0.02 + Float(img.width) * 0.0001
                    raw[i] = sin(phase)
                }
                return raw
            }
        }

        let pooled3D = (try? AICoreMLSupport.poolMultiviewEmbedding(images: snaps3D, aiIndexingAllowed: true, encode: deterministic768Encoder(baseSeed: 1))) ?? nil
        let pooledPBR = (try? AICoreMLSupport.poolMultiviewEmbedding(images: snapsPBR, aiIndexingAllowed: true, encode: deterministic768Encoder(baseSeed: 2))) ?? nil
        let pooledHDRI = (try? AICoreMLSupport.poolMultiviewEmbedding(images: snapsHDRI, aiIndexingAllowed: true, encode: deterministic768Encoder(baseSeed: 3))) ?? nil

        func l2Norm(_ v: [Float]) -> Float { sqrt(v.reduce(0.0) { $0 + $1 * $1 }) }
        let poolingOk: Bool = {
            guard let v3 = pooled3D, let vp = pooledPBR, let vh = pooledHDRI else { return false }
            return v3.count == 768 && vp.count == 768 && vh.count == 768
                && abs(l2Norm(v3) - 1.0) < 1e-3 && abs(l2Norm(vp) - 1.0) < 1e-3 && abs(l2Norm(vh) - 1.0) < 1e-3
        }()

        // 5) Write 1 vector per multi-view asset to TroveVecIndexHandle (dim=768) & assert Scope-Aware 0-leak
        var vecScopeZeroLeakOk = false
        var aliveSlots = -1
        if let v3 = pooled3D, let vp = pooledPBR,
           let vecIndex = TroveVecIndexHandle(indexDir: vecDir.path, dim: 768)
        {
            defer { vecIndex.close() }
            let rc = vecIndex.upsertBatch(itemUids: [1001, 1002, 2001], vectorsFlat: v3 + vp + v3)
            aliveSlots = vecIndex.stats()?.aliveCount ?? -1

            let hitsScopeA = vecIndex.searchScopedRRF(queryVec: v3, topK: 10, allowedUids: [1001, 1002])
            let hitsScopeB = vecIndex.searchScopedRRF(queryVec: v3, topK: 10, allowedUids: [2001])

            let scopeAIds = Set(hitsScopeA.map(\.itemUid))
            let scopeBIds = Set(hitsScopeB.map(\.itemUid))
            let noLeakFromB = !scopeAIds.contains(2001) && scopeAIds.isSubset(of: Set([1001, 1002]))
            let scopeAHits3DTop = (hitsScopeA.first?.itemUid == 1001) && ((hitsScopeA.first?.cosine ?? 0) > 0.95)
            let scopeBOnly2001 = (scopeBIds == Set([2001]))

            vecScopeZeroLeakOk = (rc >= 0) && (aliveSlots == 3) && noLeakFromB && scopeAHits3DTop && scopeBOnly2001
        }

        let passed = privacyGuardOk && views3DOk && viewsPBROk && viewsHDRIOk && dispatchOk && poolingOk && vecScopeZeroLeakOk
        let detail = passed
            ? "Multiview AI verified: aiIndexingAllowed=false 5/5 zero-processing guard, 3D(4x384)/PBR(2x384)/HDRI(2x384) snapshots OK, 768d unit mean-pooling (0 row inflation, alive=\(aliveSlots)) & VecIndex Scope-Aware 0-leak PASS"
            : "guard=\(privacyGuardOk)(3d=\(guard3DEmpty),pbr=\(guardPBREmpty),hdri=\(guardHDRIEmpty),disp=\(guardDispatchEmpty),calls=\(blockedEncoderCalls)) views=(3d:\(snaps3D.count),pbr:\(snapsPBR.count),hdri:\(snapsHDRI.count),disp:\(snapsDispatchedHDRI.count)) pool=\(poolingOk) vec=\(vecScopeZeroLeakOk)(alive=\(aliveSlots))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "snaps_3d_count": snaps3D.count,
                "snaps_pbr_count": snapsPBR.count,
                "snaps_hdri_count": snapsHDRI.count,
                "vec_alive_slots": aliveSlots,
            ]
        )
    }
}

// MARK: - Case 5: Wave 3 Rust E2E (P4 PBR Auto-Bundling + P6a glTF+bin + .safetensors / .cube / .abr Probes & DSL)

@MainActor
private func runP3RustPbrSafetensorsLutAbrEndToEnd(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p3_spatial_tools", name: "p3_rust_pbr_gltf_safetensors_lut_abr_e2e") {
        let caseDir = try E2EProbeUtil.makeTempDir("p3_rust_e2e", under: tempRoot)
        let rootDir = try E2EProbeUtil.makeTempDir("SpatialToolsInPlace", under: caseDir)
        let pbrDir = try E2EProbeUtil.makeTempDir("pbr_granite", under: rootDir)
        let gltfDir = try E2EProbeUtil.makeTempDir("model_gltf", under: rootDir)
        let aiDir = try E2EProbeUtil.makeTempDir("aigc_models", under: rootDir)
        let lutDir = try E2EProbeUtil.makeTempDir("luts", under: rootDir)
        let brushDir = try E2EProbeUtil.makeTempDir("brushes", under: rootDir)

        // 1) P4 PBR Material Set: granite_2k_{albedo,normal,roughness}.png
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pbrDir.appendingPathComponent("granite_2k_albedo.png"), width: 128, height: 128, r: 160, g: 145, b: 130, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: pbrDir.appendingPathComponent("granite_2k_normal.png"), width: 128, height: 128, r: 128, g: 128, b: 255, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: pbrDir.appendingPathComponent("granite_2k_roughness.png"), width: 128, height: 128, r: 120, g: 120, b: 120, type: .png),
            "failed creating synthetic PBR textures"
        )

        // 2) P6a glTF + .bin exact dependency bundle (1 triangle = 3 vec3 float32 = 36 bytes)
        let verts: [Float] = [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 1.0, 0.0]
        var binData = Data()
        for f in verts { binData.appendFloatLE(f) }
        let gltfJSON = """
        {
          "asset": { "version": "2.0" },
          "scenes": [{ "nodes": [0] }],
          "nodes": [{ "mesh": 0 }],
          "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
          "buffers": [{ "uri": "crate.bin", "byteLength": 36 }],
          "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }],
          "accessors": [{
            "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
            "min": [0.0, 0.0, 0.0], "max": [1.0, 1.0, 0.0]
          }]
        }
        """

        // 3) .safetensors header-only fingerprint (Flux LoRA)
        let stHeaderObj: [String: Any] = [
            "__metadata__": [
                "modelspec.architecture": "flux-lora",
                "ss_base_model_version": "flux",
                "modelspec.trigger_phrase": "cyber_glow",
            ],
            "double_blocks.0.lora_down.weight": ["dtype": "BF16", "shape": [16, 64], "data_offsets": [0, 8]],
            "double_blocks.0.lora_up.weight": ["dtype": "BF16", "shape": [64, 16], "data_offsets": [8, 16]],
        ]
        var stBytes = Data()
        if let jsonData = try? JSONSerialization.data(withJSONObject: stHeaderObj, options: [.sortedKeys]) {
            stBytes.appendLE(UInt64(jsonData.count))
            stBytes.append(jsonData)
            stBytes.append(Data(repeating: 0, count: 16))
        }

        // 4) .cube 3D LUT + .abr v6.1 sampled brush
        let abrURL = brushDir.appendingPathComponent("ink_strokes.abr")
        try binData.write(to: gltfDir.appendingPathComponent("crate.bin"), options: .atomic)
        try gltfJSON.write(to: gltfDir.appendingPathComponent("crate.gltf"), atomically: true, encoding: .utf8)
        try stBytes.write(to: aiDir.appendingPathComponent("cyber_flux_lora.safetensors"), options: .atomic)
        try p3BuildSyntheticCubeText(title: "Cinema Rec709", size: 4).write(to: lutDir.appendingPathComponent("cinema_rec709.cube"), atomically: true, encoding: .utf8)
        try p3BuildSyntheticABRv6().write(to: abrURL, options: .atomic)

        // Also verify Swift ABR v6 preview renderer on our synthetic ABR
        let abrPreviewCG = MediaImageDecoder.renderABRBrushPreviewCGImage(atPath: abrURL.path, pixelSize: 256)
        let swiftAbrPreviewOk = (abrPreviewCG != nil) && (abrPreviewCG?.width == 256)

        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: rootDir)

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: rootDir.path),
            "openInPlace failed on SpatialToolsInPlace"
        )
        _ = lib.reconcilePaths(fullScan: true)

        var pbrFound = false
        var gltfFound = false
        var gltfTris = 0
        var stFound = false
        var lutFound = false
        var abrFound = false

        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let b = lib.itemBrief(itemIdx: idx) else { continue }
            let det = lib.itemDetailDict(itemIdx: idx)
            let repr = TroveLibraryHandle.parseRepresentation(from: det)
            let ck = TroveLibraryHandle.parseCompoundKind(from: det)
            let members = TroveLibraryHandle.parseMembers(from: det)
            let dm = TroveLibraryHandle.parseDomainMeta(from: det)
            let traits = TroveLibraryHandle.parseTraits(from: det)
            let nameLow = b.name.lowercased()

            if nameLow.contains("granite") {
                pbrFound = (repr == .compound) && (ck == .pbrMaterialSet) && (members.count == 3)
                    && traits.contains(.pbrMaterial) && ((dm?.pbrSlotsMask ?? 0) != 0)
            } else if nameLow.contains("crate") && b.ext.lowercased() == "gltf" {
                gltfTris = dm?.meshTriangles ?? 0
                gltfFound = (repr == .compound) && (ck == .model3dBundle) && (members.count == 2) && (gltfTris >= 1)
            } else if nameLow.contains("cyber_flux_lora") {
                stFound = (dm?.aigcArch?.lowercased().contains("flux") == true) && traits.contains(.aigcModel)
            } else if nameLow.contains("cinema_rec709") {
                lutFound = traits.contains(.lut3D)
            } else if nameLow.contains("ink_strokes") {
                abrFound = traits.contains(.brushPack)
            }
        }

        let qTris = lib.runQueryV2(q: "tris>=1")?.total ?? -1
        let qPbr = lib.runQueryV2(q: "pbr:normal")?.total ?? -1
        let qArch = lib.runQueryV2(q: "arch:flux")?.total ?? -1
        let dslOk = (qTris >= 1) && (qPbr >= 1) && (qArch >= 1)

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: rootDir)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 8)

        let passed = pbrFound && gltfFound && stFound && lutFound && abrFound
            && swiftAbrPreviewOk && dslOk && zeroPollutionOk
        let detail = passed
            ? "Phase 3 Rust E2E PASS: P4 PBR(3 maps) + P6a glTF+bin(tris=\(gltfTris)) bundled, .safetensors Flux + .cube LUT + .abr v6 probed, DSL tris/pbr/arch OK, In-Place 0-byte pollution"
            : "pbr=\(pbrFound) gltf=\(gltfFound)(tris=\(gltfTris)) st=\(stFound) lut=\(lutFound) abr=\(abrFound)(swPrev=\(swiftAbrPreviewOk)) dsl=\(dslOk)(tris=\(qTris),pbr=\(qPbr),arch=\(qArch)) zeroPol=\(zeroPollutionOk)(cnt=\(lib.itemCount))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "total_items": lib.itemCount,
                "gltf_triangles": gltfTris,
                "dsl_tris_hits": qTris,
                "dsl_pbr_hits": qPbr,
                "dsl_arch_hits": qArch,
            ]
        )
    }
}

// MARK: - Synthetic Fixture Helpers

private func p3BuildSyntheticABRv6() -> Data {
    // Build 1 sampled 32x32 8-bit grayscale radial brush tip in ABR v6.1 format
    var brush = Data()
    let uuidStr = "12345678-1234-1234-1234-1234567890ab" // 36 ASCII bytes
    brush.append(UInt8(uuidStr.utf8.count))
    brush.append(contentsOf: uuidStr.utf8)
    brush.append(Data(count: 10)) // misc header -> total 47 bytes before bounds (subVer == 1)
    brush.appendBE(Int32(0))      // top
    brush.appendBE(Int32(0))      // left
    brush.appendBE(Int32(32))     // bottom
    brush.appendBE(Int32(32))     // right
    brush.appendBE(UInt16(8))     // depth = 8 bit
    brush.append(UInt8(0))        // compression = 0 (raw)
    for y in 0..<32 {
        for x in 0..<32 {
            let dx = Double(x) - 15.5
            let dy = Double(y) - 15.5
            let dist = sqrt(dx * dx + dy * dy) / 15.5
            let alpha = max(0.0, min(1.0, 1.0 - dist))
            brush.append(UInt8((alpha * 255.0).rounded()))
        }
    }

    var section = Data()
    section.appendBE(UInt32(brush.count))
    section.append(brush)
    let pad = (4 - (brush.count % 4)) % 4
    if pad > 0 { section.append(Data(count: pad)) }

    var out = Data()
    out.appendBE(UInt16(6)) // major version 6
    out.appendBE(UInt16(1)) // subversion 1
    out.append(contentsOf: "8BIMsamp".utf8)
    out.appendBE(UInt32(section.count))
    out.append(section)
    return out
}

private func p3BuildSyntheticCubeText(title: String, size: Int) -> String {
    var lines: [String] = [
        "# Synthetic Trove 3D LUT",
        "TITLE \"\(title)\"",
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0",
        "LUT_3D_SIZE \(size)",
    ]
    let denom = Double(max(1, size - 1))
    for b in 0..<size {
        for g in 0..<size {
            for r in 0..<size {
                let rv = min(1.0, Double(r) / denom * 1.04)
                let gv = Double(g) / denom
                let bv = min(1.0, Double(b) / denom * 0.96)
                lines.append(String(format: "%.6f %.6f %.6f", rv, gv, bv))
            }
        }
    }
    return lines.joined(separator: "\n") + "\n"
}
#endif
