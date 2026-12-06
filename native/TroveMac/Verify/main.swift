import AppKit
import CTroveFFI
import Foundation

func verifyCurrentProcessRssMb() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    if kr == KERN_SUCCESS {
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
    return 0.0
}

func verifyPercentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return (sorted[idx] * 1000.0).rounded() / 1000.0
}

let args = CommandLine.arguments

if args.dropFirst().contains("--mcp") {
    let code: Int32 = CommandLine.unsafeArgv.withMemoryRebound(
        to: UnsafePointer<CChar>?.self,
        capacity: Int(CommandLine.argc)
    ) { argvPtr in
        trove_mcp_run_stdio(CommandLine.argc, argvPtr)
    }
    exit(code)
}

if args.contains("--help") || args.contains("-h") {
    let usage = """
    TroveVerify — Verification & Stress Probe Harness for TroveMac Native

    Usage:
      TroveVerify --mcp [--lib PATH] [--allow-write] [--state-dir PATH] [--gui-url URL]
      TroveVerify --e2e-suite [--suite all|core|fast|assets|storage|import|clipboard|ingest|watch|p01|actions|media|v08|p1|icloud|v09_base|p1_visual_font|p2_motion_audio|p3_spatial_tools|p4_text_web_archive|v095] [--out PATH]
      TroveVerify --scale-500k-stress [--items N] [--out PATH]
      TroveVerify --live-ui-test --day0 [OUT_DIR]
      TroveVerify --live-ui-test <LIB_PATH> [OUT_DIR]

    Suite groups:
      all     All 17 suites
      core    storage,actions,v09_base,icloud (daily core regression)
      fast    v09_base,p1_visual_font,p2_motion_audio,p4_text_web_archive,actions (fast smoke)
      assets  v09_base,p1_visual_font,p2_motion_audio,p3_spatial_tools,p4_text_web_archive
    """
    print(usage)
    exit(0)
}

if args.contains("--scale-500k-stress") {
    var itemCount = 500_000
    if let nIdx = args.firstIndex(of: "--items"), nIdx + 1 < args.count, let v = Int(args[nIdx + 1]), v > 0 {
        itemCount = v
    }
    var outPath: String? = nil
    if let oIdx = args.firstIndex(of: "--out"), oIdx + 1 < args.count {
        outPath = args[oIdx + 1]
    }
    exit(runScale500kStressProbe(itemCount: itemCount, outPath: outPath))
}

if args.contains("--e2e-suite") {
    var suiteSpec = "all"
    if let sIdx = args.firstIndex(of: "--suite"), sIdx + 1 < args.count {
        suiteSpec = args[sIdx + 1]
    }
    var outPath: String? = nil
    if let oIdx = args.firstIndex(of: "--out"), oIdx + 1 < args.count {
        outPath = args[oIdx + 1]
    }

    let validOrder = [
        "storage", "import", "clipboard", "ingest", "watch", "p01", "actions", "media",
        "v08", "p1", "icloud", "v09_base", "p1_visual_font", "p2_motion_audio",
        "p3_spatial_tools", "p4_text_web_archive", "v095",
    ]
    let groupAliases: [String: [String]] = [
        "all": validOrder,
        "core": ["storage", "actions", "v09_base", "icloud"],
        "fast": ["v09_base", "p1_visual_font", "p2_motion_audio", "p4_text_web_archive", "actions"],
        "assets": ["v09_base", "p1_visual_font", "p2_motion_audio", "p3_spatial_tools", "p4_text_web_archive"],
    ]
    let validSet = Set(validOrder)
    let rawParts = suiteSpec
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }

    var selectedSuites: [String] = []
    if rawParts.isEmpty {
        selectedSuites = validOrder
    } else {
        for part in rawParts {
            if let expanded = groupAliases[part] {
                for s in expanded where !selectedSuites.contains(s) {
                    selectedSuites.append(s)
                }
                continue
            }
            guard validSet.contains(part) else {
                fputs("[TroveVerify --e2e-suite] unknown suite '\(part)'; expected all|core|fast|assets|\(validOrder.joined(separator: "|"))\n", stderr)
                exit(2)
            }
            if !selectedSuites.contains(part) {
                selectedSuites.append(part)
            }
        }
    }

    let e2eRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_e2e_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    let isolatedStateDir = e2eRoot.appendingPathComponent("state", isDirectory: true)
    try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
    setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)

    MainActor.assumeIsolated {
        E2EProbeUtil.ensureHeadlessAppKit()
    }

    Task { @MainActor in
        let tAll = CFAbsoluteTimeGetCurrent()
        var allCases: [E2ECaseResult] = []
        for suite in selectedSuites {
            switch suite {
            case "storage":
                allCases.append(contentsOf: await runStorageLifecycleProbeSuite(tempRoot: e2eRoot))
            case "import":
                allCases.append(contentsOf: await runImportProbeSuite(tempRoot: e2eRoot))
            case "clipboard":
                allCases.append(contentsOf: await runClipboardProbeSuite(tempRoot: e2eRoot))
            case "ingest":
                allCases.append(contentsOf: await runIngestProbeSuite(tempRoot: e2eRoot))
            case "watch":
                allCases.append(contentsOf: await runWatchProbeSuite(tempRoot: e2eRoot))
            case "p01":
                allCases.append(contentsOf: await runP01RegressionSuite(tempRoot: e2eRoot))
            case "actions":
                allCases.append(contentsOf: await runBatchActionsProbeSuite(tempRoot: e2eRoot))
            case "media":
                allCases.append(contentsOf: await LightboxMediaProbe.run(tempRoot: e2eRoot))
            case "v08":
                allCases.append(contentsOf: await runV08RegressionSuite(tempRoot: e2eRoot))
            case "p1":
                allCases.append(contentsOf: await runP1CapabilitiesProbeSuite(tempRoot: e2eRoot))
            case "icloud":
                allCases.append(contentsOf: await runICloudSyncProbeSuite(tempRoot: e2eRoot))
            case "v09_base":
                allCases.append(contentsOf: await runV09TaxonomyBaseProbeSuite(tempRoot: e2eRoot))
            case "p1_visual_font":
                allCases.append(contentsOf: await runV09VisualFontProbeSuite(tempRoot: e2eRoot))
            case "p2_motion_audio":
                allCases.append(contentsOf: await runV09MotionAudioProbeSuite(tempRoot: e2eRoot))
            case "p3_spatial_tools":
                allCases.append(contentsOf: await runV09SpatialToolsProbeSuite(tempRoot: e2eRoot))
            case "p4_text_web_archive":
                allCases.append(contentsOf: await runV09TextWebArchiveProbeSuite(tempRoot: e2eRoot))
            case "v095":
                allCases.append(contentsOf: await runV095RegressionSuite(tempRoot: e2eRoot))
            default:
                break
            }
        }
        let totalMs = (CFAbsoluteTimeGetCurrent() - tAll) * 1000.0
        let passedCount = allCases.filter(\.passed).count
        let failedCount = allCases.count - passedCount
        let allPassed = !allCases.isEmpty && failedCount == 0

        let report: [String: Any] = [
            "passed": allPassed,
            "suites": selectedSuites,
            "total": allCases.count,
            "passed_count": passedCount,
            "failed_count": failedCount,
            "total_duration_ms": (totalMs * 1000.0).rounded() / 1000.0,
            "cases": allCases.map { $0.toDict() },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            if let outPath, !outPath.isEmpty {
                let outURL = URL(fileURLWithPath: outPath)
                try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: outURL, options: .atomic)
            }
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        }
        if !allPassed {
            for c in allCases where !c.passed {
                fputs("[FAIL] \(c.suite)/\(c.name): \(c.detail)\n", stderr)
            }
        }
        try? FileManager.default.removeItem(at: e2eRoot)
        exit(allPassed ? 0 : 1)
    }
    let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .common)
    RunLoop.main.run()
    exit(1)
}

if let idx = args.firstIndex(of: "--record-showcase") {
    let demosDir: String = (idx + 1 < args.count) ? args[idx + 1] : "work/demos"
    let outDir: String = (idx + 2 < args.count) ? args[idx + 2] : "work/demos/_reel_clips"
    let firstLib = URL(fileURLWithPath: demosDir).appendingPathComponent("01_BrandDesignSystem.trovelib").path
    MainActor.assumeIsolated {
        TroveAppDelegate.initialArgLib = firstLib
        TroveAppDelegate.liveUITestOutDir = outDir
        TroveAppDelegate.liveUITestRunner = { dir, st in
            Task { @MainActor in
                await runShowcaseReelRecorder(demosDir: demosDir, outDir: dir, appState: st)
            }
        }
    }
    TroveNativeApp.main()
    exit(0)
}

if let idx = args.firstIndex(of: "--live-ui-test") {
    let envOutDir = ProcessInfo.processInfo.environment["TROVE_LIVE_UI_OUT_DIR"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)

    if let day0Idx = args.firstIndex(of: "--day0") {
        let outDir: String = {
            if day0Idx + 1 < args.count && !args[day0Idx + 1].hasPrefix("-") {
                return args[day0Idx + 1]
            }
            if let envOutDir, !envOutDir.isEmpty {
                return envOutDir
            }
            return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trove_day0_ui").path
        }()
        let isolatedStateDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trove_day0_state_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
        setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)
        unsetenv("EAGLE_REAL_LIB")

        MainActor.assumeIsolated {
            TroveAppDelegate.initialArgLib = nil
            TroveAppDelegate.liveUITestOutDir = outDir
            TroveAppDelegate.liveUITestRunner = { dir, st in
                Task { @MainActor in
                    await runDay0LiveUITest(outDir: dir, appState: st, isolatedStateDir: isolatedStateDir)
                }
            }
        }
        TroveNativeApp.main()
        exit(0)
    }

    let libPath: String = (idx + 1 < args.count) ? args[idx + 1] : "-"
    let outDir: String = (idx + 2 < args.count && !args[idx + 2].hasPrefix("-"))
        ? args[idx + 2]
        : ((envOutDir != nil && !envOutDir!.isEmpty)
            ? envOutDir!
            : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trove_live_ui_test").path)
    MainActor.assumeIsolated {
        TroveAppDelegate.initialArgLib = libPath
        TroveAppDelegate.liveUITestOutDir = outDir
        TroveAppDelegate.liveUITestRunner = { dir, st in
            Task { @MainActor in
                await runLiveUITest(outDir: dir, appState: st)
            }
        }
    }
    TroveNativeApp.main()
    exit(0)
}

let argLib = args.dropFirst().first { !$0.hasPrefix("-") && AppState.detectLibraryKind($0) != nil }
MainActor.assumeIsolated {
    TroveAppDelegate.initialArgLib = argLib
}
TroveNativeApp.main()
