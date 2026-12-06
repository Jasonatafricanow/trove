import AppKit
import Darwin
import Foundation
import Metal
import OSLog
import UniformTypeIdentifiers

/// Unified OSLog + rotating out-of-library file logger, Safe Mode detector,
/// and privacy-redacted diagnostic bundle exporter (`STATE_DIR/logs/`).
final class TroveDiagnostics: @unchecked Sendable {
    static let shared = TroveDiagnostics()

    enum Category: String {
        case app = "app"
        case library = "library"
        case ingest = "ingest"
        case ui = "ui"
        case export = "export"
        case security = "security"
    }

    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    /// True if launched while holding Option (`⌥`), or passed `--safe-mode` / `TROVE_SAFE_MODE=1`.
    static let launchedInSafeMode: Bool = {
        let args = CommandLine.arguments
        if args.contains("--safe-mode") { return true }
        if ProcessInfo.processInfo.environment["TROVE_SAFE_MODE"] == "1" { return true }
        #if TROVE_VERIFY
        // Ignore verify harnesses unless Safe Mode was explicitly requested
        if args.contains("--live-ui-test") || args.contains("--e2e-suite") || args.contains("--scale-500k-stress") {
            return false
        }
        #endif
        return NSEvent.modifierFlags.contains(.option)
    }()

    private let subsystem = "com.trove.native"
    private let ioQueue = DispatchQueue(label: "com.trove.diagnostics.log", qos: .utility)
    private let maxFileBytes: UInt64 = 2 * 1024 * 1024
    private let maxRotations = 3
    private let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private var loggers: [Category: Logger] = [:]
    private let loggerLock = NSLock()

    private init() {}

    static func logsDir() -> URL {
        TrovePaths.ensureDirectory(TrovePaths.stateRoot().appendingPathComponent("logs", isDirectory: true))
    }

    static func primaryLogURL() -> URL {
        logsDir().appendingPathComponent("trove.log")
    }

    private func osLogger(for category: Category) -> Logger {
        loggerLock.withLock {
            if let existing = loggers[category] { return existing }
            let created = Logger(subsystem: subsystem, category: category.rawValue)
            loggers[category] = created
            return created
        }
    }

    func log(
        _ message: String,
        level: Level = .info,
        category: Category = .app
    ) {
        let logger = osLogger(for: category)
        switch level {
        case .debug:
            logger.debug("\(message, privacy: .public)")
        case .info:
            logger.info("\(message, privacy: .public)")
        case .warning:
            logger.warning("\(message, privacy: .public)")
        case .error:
            logger.error("\(message, privacy: .public)")
        }

        let stamp = dateFormatter.string(from: Date())
        let line = "[\(stamp)] [\(level.rawValue)] [\(category.rawValue)] \(message)\n"
        ioQueue.async { [weak self] in
            self?.appendRotatingLine(line)
        }
    }

    private func appendRotatingLine(_ line: String) {
        let url = Self.primaryLogURL()
        let fm = FileManager.default
        rotateIfNeeded(at: url, fm: fm)
        guard let data = line.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
            return
        }
        do {
            let fh = try FileHandle(forWritingTo: url)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        } catch {
            // Best-effort diagnostics logging must never throw or disturb UX.
        }
    }

    private func rotateIfNeeded(at url: URL, fm: FileManager) {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber,
              sz.uint64Value >= maxFileBytes
        else { return }
        let dir = url.deletingLastPathComponent()
        for idx in stride(from: maxRotations, through: 1, by: -1) {
            let src = idx == 1 ? url : dir.appendingPathComponent("trove.\(idx - 1).log")
            let dst = dir.appendingPathComponent("trove.\(idx).log")
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: dst)
            }
        }
    }

    /// Privacy-safe redaction: scrubs home username, library root path, private folder names, and bearer tokens.
    static func redact(
        _ input: String,
        libraryPath: String? = nil,
        privateFolderNames: [String] = []
    ) -> String {
        var out = input
        if let lp = libraryPath, !lp.isEmpty {
            out = out.replacingOccurrences(of: lp, with: "<LIBRARY_ROOT>")
        }
        let home = NSHomeDirectory()
        if !home.isEmpty {
            out = out.replacingOccurrences(of: home, with: "~")
        }
        let user = NSUserName()
        if !user.isEmpty && user.count >= 2 {
            out = out.replacingOccurrences(of: "/Users/\(user)", with: "/Users/<USER>")
        }
        for name in privateFolderNames where name.count >= 2 {
            out = out.replacingOccurrences(of: name, with: "<PRIVATE_FOLDER>")
        }
        // Scrub potential X-Trove-Token hex strings
        if let regex = Self.tokenRedactionRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1=<REDACTED>")
        }
        return out
    }

    private static let tokenRedactionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(token|secret|authorization)[=:\\s]+[A-Za-z0-9_\\-]{12,}",
        options: [.caseInsensitive]
    )

    private static func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            return Double(info.phys_footprint) / (1024.0 * 1024.0)
        }
        return 0
    }

    @MainActor
    func buildRedactedReport(appState: AppState) -> String {
        let proc = ProcessInfo.processInfo
        let metalDev = MTLCreateSystemDefaultDevice()
        let privateNames: [String] = appState.flatFolders.compactMap { folder in
            guard let priv = appState.folderPrivacy[folder.id],
                  priv.isRestricted else { return nil }
            return folder.name
        }

        let thermalText: String = {
            switch proc.thermalState {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }()

        let screenEDR: String = {
            let maxEDR = NSScreen.screens.map { Double($0.maximumExtendedDynamicRangeColorComponentValue) }.max() ?? 1.0
            return String(format: "%.2fx (%d screens)", maxEDR, NSScreen.screens.count)
        }()

        var lines: [String] = []
        lines.append("=== Trove Native Redacted Diagnostics Report ===")
        lines.append("Generated: \(dateFormatter.string(from: Date()))")
        lines.append("App Version: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
        lines.append("Safe Mode Launch: \(Self.launchedInSafeMode)")
        lines.append("Active Safe Mode: \(appState.isSafeModeActive)")
        lines.append("Language: \(TroveL10n.activeLanguageCode) (pref=\(TroveL10n.preference.rawValue))")
        lines.append("")
        lines.append("--- System & Hardware ---")
        lines.append("macOS: \(proc.operatingSystemVersionString)")
        lines.append("CPU Cores: \(proc.processorCount) active / \(proc.activeProcessorCount)")
        lines.append("Physical RAM: \(String(format: "%.2f GiB", Double(proc.physicalMemory) / 1_073_741_824.0))")
        lines.append("App Phys Footprint: \(String(format: "%.1f MiB", Self.currentMemoryFootprintMB()))")
        lines.append("Thermal State: \(thermalText), Low Power Mode: \(proc.isLowPowerModeEnabled)")
        if let dev = metalDev {
            lines.append("Metal Device: \(dev.name)")
            lines.append("Metal Recommended Max Working Set: \(String(format: "%.2f GiB", Double(dev.recommendedMaxWorkingSetSize) / 1_073_741_824.0))")
            lines.append("Metal Unified Memory: \(dev.hasUnifiedMemory)")
        } else {
            lines.append("Metal Device: unavailable")
        }
        lines.append("Display Max EDR: \(screenEDR)")
        lines.append("")
        lines.append("--- Library Summary (Redacted) ---")
        lines.append("Loaded: \(appState.libHandle != nil)")
        lines.append("Kind: \(appState.libraryKind.rawValue)")
        lines.append("Writable: \(appState.isWritable)")
        lines.append("Read-Only Reason: \(appState.isWritable ? "none" : appState.readOnlyReasonMessage)")
        lines.append("Sync-Safe: \(appState.syncSafeMode), Cloud Path: \(appState.isCloudSyncedPath)")
        lines.append("Sync Conflict: \(appState.hasSyncConflict) (files=\(appState.syncConflictFiles.count))")
        lines.append("In-Place Offline: \(appState.isInPlaceOfflineReadOnly), XMP Mode: \(appState.xmpMode.rawValue)")
        lines.append("Items: total=\(appState.totalItems), alive=\(appState.aliveCount), matched=\(appState.matchedTotal), missing=\(appState.missingCount), deleted=\(appState.deletedCount)")
        lines.append("Folders: \(appState.flatFolders.count) (writable=\(appState.writableFolders.count), private=\(privateNames.count))")
        lines.append("Tags: \(appState.tags.count), SmartFolders: \(appState.smartFolders.count)")
        lines.append("Layout: mode=\(appState.layoutMode.rawValue), cols=\(appState.layoutCols), cardWidth=\(Int(appState.cardWidth))")
        lines.append("Ingest Server: \(appState.ingestManager.serverState)")
        let mergedTasks = appState.mergedActivityTasks()
        lines.append("Active Background Tasks: \(mergedTasks.count) (AppNapPrevented=\(TroveBackgroundScheduler.shared.isPreventingAppNap))")
        for task in mergedTasks {
            lines.append("  - [\(task.kind.rawValue)] \(task.title): \(Int(task.fraction * 100))% (\(task.detail))")
        }
        lines.append("")
        lines.append("--- Recent Rotating Log Tail (Redacted) ---")
        let rawTail = readRecentLogs(maxBytes: 48 * 1024)
        let redactedTail = Self.redact(
            rawTail,
            libraryPath: appState.libraryPath,
            privateFolderNames: privateNames
        )
        lines.append(redactedTail.isEmpty ? "(no log entries yet)" : redactedTail)

        return Self.redact(
            lines.joined(separator: "\n"),
            libraryPath: appState.libraryPath,
            privateFolderNames: privateNames
        )
    }

    private func readRecentLogs(maxBytes: Int) -> String {
        let url = Self.primaryLogURL()
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        let slice: Data = data.count > maxBytes ? data.suffix(maxBytes) : data
        return String(data: slice, encoding: .utf8) ?? ""
    }

    @MainActor
    func presentExportDiagnosticsPanel(appState: AppState) {
        log("User initiated redacted diagnostics export", level: .info, category: .app)
        let report = buildRedactedReport(appState: appState)

        let panel = NSSavePanel()
        panel.title = TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…")
        panel.message = "已自动脱敏用户目录、资源库路径、隐私文件夹名与访问令牌。"
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Trove-Diagnostics-\(fmt.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let dst = panel.url else { return }
        do {
            try report.write(to: dst, atomically: true, encoding: .utf8)
            appState.showToast("已导出脱敏诊断包：\(dst.lastPathComponent)", viewActionTitle: "定位文件") {
                NSWorkspace.shared.activateFileViewerSelecting([dst])
            }
        } catch {
            appState.showToast("导出诊断包失败：\(error.localizedDescription)")
        }
    }
}
