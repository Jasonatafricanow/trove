import AppKit
import Foundation
import SwiftUI

// MARK: - MCP Client Configuration Builder, Entrypoint Tester & Safe JSON Merger (.bak Backup)

struct MCPConfigWriteResult: Equatable, Sendable {
    let configURL: URL
    let backupURL: URL?
    let preservedOtherServers: [String]
    let createdNewFile: Bool
}

enum MCPConfigWriteError: LocalizedError, Equatable, Sendable {
    case invalidExistingJSON(String)
    case invalidServersObject(String)
    case backupFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidExistingJSON(let detail):
            return TroveL10n.f(
                "mcp.err.invalid_json",
                fallback: "现有配置文件不是合法 JSON 对象，已中止写入以防损坏其他配置（%@）",
                detail
            )
        case .invalidServersObject(let detail):
            return TroveL10n.f(
                "mcp.err.invalid_servers",
                fallback: "现有配置文件中的 mcpServers 字段格式异常，已中止写入（%@）",
                detail
            )
        case .backupFailed(let detail):
            return TroveL10n.f(
                "mcp.err.backup_failed",
                fallback: "创建备份文件失败，已中止写入（%@）",
                detail
            )
        case .writeFailed(let detail):
            return TroveL10n.f(
                "mcp.err.write_failed",
                fallback: "写入 MCP 配置文件失败（%@）",
                detail
            )
        }
    }
}

private final class MCPProcessDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.withLock { data = value }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}

private final class MCPProcessFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set(_ value: Bool) {
        lock.withLock { flag = value }
    }

    func get() -> Bool {
        lock.withLock { flag }
    }
}

private final class MCPProcessRefBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) {
        self.process = process
    }
}

// MARK: - MCP 2.5 Toolset & Controlled `--allow-root` Allowlist Types

enum MCPToolset: String, CaseIterable, Identifiable, Codable, Sendable {
    case core = "core"
    case curate = "curate"
    case full = "full"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .core: return TroveL10n.t("mcp.toolset.core_short", fallback: "核心 (core)")
        case .curate: return TroveL10n.t("mcp.toolset.curate_short", fallback: "整理 (curate)")
        case .full: return TroveL10n.t("mcp.toolset.full_short", fallback: "全量 (full)")
        }
    }

    var detailDescription: String {
        switch self {
        case .core:
            return TroveL10n.t("mcp.toolset.core_desc", fallback: "精简核心检索与详情工具（--toolset core），显著降低 Agent 上下文 Token 占用。")
        case .curate:
            return TroveL10n.t("mcp.toolset.curate_desc", fallback: "开放检索、标签、文件夹、叠放与审片工具（--toolset curate），适合日常整理。")
        case .full:
            return TroveL10n.t("mcp.toolset.full_desc", fallback: "默认全量 MCP 2.5 工具集（含 4×4 拼板、多库切换、情绪板与受控导出/采集）。")
        }
    }
}

enum MCPAllowRootValidationError: LocalizedError, Equatable, Sendable {
    case emptyPath
    case notDirectory
    case forbiddenSystemDirectory
    case insideActiveLibrary
    case duplicatePath

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return TroveL10n.t("mcp.roots.err.empty", fallback: "请选取有效的本地文件夹")
        case .notDirectory:
            return TroveL10n.t("mcp.roots.err.not_dir", fallback: "所选路径不存在或不是普通文件夹")
        case .forbiddenSystemDirectory:
            return TroveL10n.t("mcp.roots.err.system_dir", fallback: "禁止将系统目录、根目录或用户主目录整体加入 --allow-root 白名单")
        case .insideActiveLibrary:
            return TroveL10n.t("mcp.roots.err.inside_lib", fallback: "禁止将当前资源库包体或其内部目录加入 --allow-root 白名单")
        case .duplicatePath:
            return TroveL10n.t("mcp.roots.err.duplicate", fallback: "该目录已在 --allow-root 白名单中")
        }
    }
}

enum MCPConfigManager {
    static let writePolicyDefaultsKey = "trove.mcp.writePolicy"
    static let toolsetDefaultsKey = "trove.mcp.toolset"
    static let allowRootsDefaultsKey = "trove.mcp.allowRoots"

    static let preferredInstalledExecutablePaths: [String] = [
        "/Applications/Trove.app/Contents/MacOS/TroveNative",
        "/Applications/TroveNative.app/Contents/MacOS/TroveNative",
    ]

    static var tccTroubleshootingNote: String {
        TroveL10n.t(
            "mcp.note.tcc",
            fallback: "macOS 权限提示（TCC）：若资源库位于「桌面」「文稿」「下载」或外置硬盘且返回 EPERM / 权限被拒，macOS 会将磁盘授权归属至父级 AI 客户端（Claude Desktop / Cursor / Raycast / 终端），请在「系统设置 → 隐私与安全性 → 文件与文件夹 / 完全磁盘访问权限」为对应客户端授权后重试。"
        )
    }

    static var offlineNoLibraryWarning: String {
        TroveL10n.t(
            "mcp.note.no_lib",
            fallback: "当前未打开资源库：生成的配置不含 --lib <路径>，MCP 将依赖运行中 Trove 主程序写入的 ingest-runtime.json 自动发现库路径；如需关闭主程序后真正离线运行，请先打开目标资源库再写入，或手动补充 --lib 参数。"
        )
    }

    static func loadWritePolicy() -> MCPWritePolicy {
        let raw = UserDefaults.standard.string(forKey: writePolicyDefaultsKey) ?? ""
        return MCPWritePolicy(rawValue: raw) ?? .readOnly
    }

    static func saveWritePolicy(_ policy: MCPWritePolicy) {
        UserDefaults.standard.set(policy.rawValue, forKey: writePolicyDefaultsKey)
    }

    static func loadToolset() -> MCPToolset {
        let raw = UserDefaults.standard.string(forKey: toolsetDefaultsKey) ?? ""
        return MCPToolset(rawValue: raw) ?? .full
    }

    static func saveToolset(_ toolset: MCPToolset) {
        UserDefaults.standard.set(toolset.rawValue, forKey: toolsetDefaultsKey)
    }

    static func loadAllowRoots() -> [String] {
        let raw = UserDefaults.standard.stringArray(forKey: allowRootsDefaultsKey) ?? []
        var out: [String] = []
        var seen = Set<String>()
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            if seen.insert(std).inserted {
                out.append(std)
            }
        }
        return out
    }

    static func saveAllowRoots(_ roots: [String]) {
        UserDefaults.standard.set(roots, forKey: allowRootsDefaultsKey)
    }

    static func validateAllowRootPath(
        _ rawPath: String,
        currentLibraryPath: String?,
        existingRoots: [String]
    ) -> Result<String, MCPAllowRootValidationError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyPath) }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue,
              !ImportPipelineController.isPackageDirectory(url)
        else {
            return .failure(.notDirectory)
        }

        let canon = ImportPipelineController.canonicalNormalizedPath(url)
        let homeCanon = ImportPipelineController.canonicalNormalizedPath(FileManager.default.homeDirectoryForCurrentUser)
        let forbiddenExact: Set<String> = [
            "/", "/System", "/Library", "/Applications", "/Users", "/Volumes",
            "/usr", "/bin", "/sbin", "/etc", "/private", "/private/etc", "/private/var", "/var",
            homeCanon,
        ]
        if forbiddenExact.contains(canon)
            || canon.hasPrefix("/System/")
            || canon.hasPrefix("/Library/")
            || canon.hasPrefix("/usr/")
            || canon.hasPrefix("/bin/")
            || canon.hasPrefix("/sbin/")
            || canon.hasPrefix("/private/etc/")
        {
            return .failure(.forbiddenSystemDirectory)
        }

        let extLower = url.pathExtension.lowercased()
        if extLower == "trovelib" || extLower == "library" {
            return .failure(.insideActiveLibrary)
        }
        if let libPath = currentLibraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !libPath.isEmpty {
            let libCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: libPath))
            if canon == libCanon || canon.hasPrefix(libCanon + "/") {
                return .failure(.insideActiveLibrary)
            }
        }

        if existingRoots.contains(where: {
            ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0)) == canon
        }) {
            return .failure(.duplicatePath)
        }

        return .success(url.path)
    }

    private static func rawRunningExecutablePath() -> String {
        if let url = Bundle.main.executableURL?.standardizedFileURL, !url.path.isEmpty {
            return url.path
        }
        if let path = Bundle.main.executablePath, !path.isEmpty {
            return path
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            return URL(fileURLWithPath: arg0).standardizedFileURL.path
        }
        return "/Applications/TroveNative.app/Contents/MacOS/TroveNative"
    }

    /// Inspects whether the currently running Trove app bundle lives on a fragile/ephemeral path
    /// (mounted DMG `/Volumes/...`, `~/Downloads/`, or macOS Gatekeeper `AppTranslocation`).
    /// When fragile, prefers a stable `/Applications/Trove*.app` executable if installed so
    /// external AI clients never persist an ephemeral path that breaks on unmount or reboot.
    static func inspectExecutablePath(
        bundlePath: String? = nil,
        runningExecutablePath: String? = nil,
        homeDirectory: String? = nil,
        isExecutableCheck: ((String) -> Bool)? = nil
    ) -> MCPExecutablePathResolution {
        let rawBundle = bundlePath ?? Bundle.main.bundleURL.standardizedFileURL.path
        let stdBundle = rawBundle.isEmpty ? "" : URL(fileURLWithPath: rawBundle).standardizedFileURL.path
        let rawExec = runningExecutablePath ?? rawRunningExecutablePath()
        let home = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let downloadsDir = URL(fileURLWithPath: home).appendingPathComponent("Downloads").standardizedFileURL.path
        let checkExec = isExecutableCheck ?? { FileManager.default.isExecutableFile(atPath: $0) }

        let warningKind: MCPExecutablePathWarningKind? = {
            if stdBundle.contains("/AppTranslocation/") || rawExec.contains("/AppTranslocation/") {
                return .appTranslocation
            }
            if stdBundle.hasPrefix("/Volumes/") || rawExec.hasPrefix("/Volumes/") {
                return .mountedVolume
            }
            if stdBundle == downloadsDir
                || stdBundle.hasPrefix(downloadsDir + "/")
                || rawExec.hasPrefix(downloadsDir + "/")
            {
                return .downloadsFolder
            }
            return nil
        }()

        if warningKind != nil {
            for candidate in preferredInstalledExecutablePaths where checkExec(candidate) {
                return MCPExecutablePathResolution(
                    effectivePath: candidate,
                    runningBundlePath: stdBundle,
                    warningKind: warningKind,
                    substitutedInstalledApp: true
                )
            }
        }

        return MCPExecutablePathResolution(
            effectivePath: rawExec,
            runningBundlePath: stdBundle,
            warningKind: warningKind,
            substitutedInstalledApp: false
        )
    }

    static func resolvedExecutablePath() -> String {
        inspectExecutablePath().effectivePath
    }

    static func shellQuote(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "$", with: "\\$")
        escaped = escaped.replacingOccurrences(of: "`", with: "\\`")
        return "\"\(escaped)\""
    }

    static func entrypointCommandString(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> String {
        var parts: [String] = [shellQuote(executablePath)]
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        for arg in args {
            if arg.hasPrefix("--") {
                parts.append(arg)
            } else {
                parts.append(shellQuote(arg))
            }
        }
        return parts.joined(separator: " ")
    }

    static func mcpArguments(
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> [String] {
        var args: [String] = ["--mcp"]
        if let lib = libraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !lib.isEmpty {
            args.append(contentsOf: ["--lib", lib])
        }
        if policy.allowsWrite {
            args.append("--allow-write")
        }
        if toolset != .full {
            args.append(contentsOf: ["--toolset", toolset.rawValue])
        }
        var seenRoots = Set<String>()
        for rawRoot in allowRoots {
            let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            if seenRoots.insert(std).inserted {
                args.append(contentsOf: ["--allow-root", std])
            }
        }
        return args
    }

    static func serverEntryObject(
        for client: MCPClientKind = .claudeDesktop,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "command": executablePath,
            "args": mcpArguments(
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots
            ),
        ]
        if client.includesStdioTypeField {
            entry["type"] = "stdio"
        }
        return entry
    }

    private static func tomlQuoted(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "\n", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\r", with: "\\r")
        escaped = escaped.replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    static func tomlServerSection(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> String {
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
            .map { tomlQuoted($0) }
            .joined(separator: ", ")
        return """
        [mcp_servers.trove]
        command = \(tomlQuoted(executablePath))
        args = [\(args)]
        """
    }

    static func snippetJSONString(
        for client: MCPClientKind = .claudeDesktop,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> String {
        if client.configFormat == .toml {
            return tomlServerSection(
                executablePath: executablePath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots
            )
        }
        let root: [String: Any] = [
            client.jsonServersRootKey: [
                "trove": serverEntryObject(
                    for: client,
                    executablePath: executablePath,
                    libraryPath: libraryPath,
                    policy: policy,
                    toolset: toolset,
                    allowRoots: allowRoots
                ),
            ],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
              let str = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return str
    }

    private static func parseTOMLHeaderName(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else { return nil }
        guard !trimmed.hasPrefix("[[") else { return nil }
        // Strip trailing inline comment outside quotes if any
        var inQuote = false
        var escaped = false
        var closeBracketIdx: String.Index? = nil
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inQuote {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuote.toggle()
            } else if ch == "]" && !inQuote {
                closeBracketIdx = idx
                break
            }
        }
        guard let endIdx = closeBracketIdx else { return nil }
        let after = trimmed[trimmed.index(after: endIdx)...].trimmingCharacters(in: .whitespaces)
        guard after.isEmpty || after.hasPrefix("#") else { return nil }
        let startIdx = trimmed.index(after: trimmed.startIndex)
        return String(trimmed[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
    }

    private static func isTroveTOMLSectionHeader(_ headerName: String) -> Bool {
        headerName == "mcp_servers.trove" || headerName == "mcp_servers.\"trove\""
    }

    private static func otherTOMLMCPServerNames(in lines: [String]) -> [String] {
        var names = Set<String>()
        for line in lines {
            guard let header = parseTOMLHeaderName(from: line) else { continue }
            guard header.hasPrefix("mcp_servers.") else { continue }
            let rest = String(header.dropFirst("mcp_servers.".count))
            let firstSeg = rest.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rest
            let cleaned = firstSeg.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if !cleaned.isEmpty && cleaned != "trove" {
                names.insert(cleaned)
            }
        }
        return names.sorted()
    }

    private static func findTroveTOMLSectionRange(in lines: [String]) -> Range<Int>? {
        var startLine: Int? = nil
        for i in lines.indices {
            guard let header = parseTOMLHeaderName(from: lines[i]) else { continue }
            if isTroveTOMLSectionHeader(header) {
                startLine = i
                break
            }
        }
        guard let start = startLine else { return nil }
        var end = lines.count
        if start + 1 < lines.count {
            for i in (start + 1)..<lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") {
                    end = i
                    break
                }
            }
        }
        // Keep a trailing blank separator line outside the replaced range if followed by another section
        while end > start + 1 && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        return start..<end
    }

    static func hasTroveServerEntry(
        client: MCPClientKind,
        targetURLOverride: URL? = nil
    ) -> Bool {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        guard FileManager.default.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL)
        else {
            return false
        }
        if client.configFormat == .toml {
            guard let text = String(data: data, encoding: .utf8) else { return false }
            let lines = text.components(separatedBy: .newlines)
            return findTroveTOMLSectionRange(in: lines) != nil
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let servers = root[client.jsonServersRootKey] as? [String: Any]
        else {
            return false
        }
        return servers["trove"] != nil
    }

    /// Safely merges the Trove server entry into an MCP client config file (JSON or Codex TOML).
    /// - Preserves every existing top-level key and every other MCP server entry untouched.
    /// - Creates a non-overwriting backup (`<config>.bak` on first write, timestamped `.bak` thereafter) BEFORE writing.
    /// - Refuses to overwrite invalid or non-object JSON files.
    static func writeClientConfig(
        client: MCPClientKind,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        targetURLOverride: URL? = nil
    ) -> Result<MCPConfigWriteResult, MCPConfigWriteError> {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        let fm = FileManager.default
        let fileExists = fm.fileExists(atPath: targetURL.path)

        if client.configFormat == .toml {
            return writeTOMLClientConfig(
                targetURL: targetURL,
                fileExists: fileExists,
                executablePath: executablePath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots
            )
        }

        let serversKey = client.jsonServersRootKey
        var rootDict: [String: Any] = [:]
        var serversDict: [String: Any] = [:]
        var backupURL: URL? = nil

        if fileExists {
            let existingData: Data
            do {
                existingData = try Data(contentsOf: targetURL)
            } catch {
                return .failure(.invalidExistingJSON(error.localizedDescription))
            }

            let trimmed = String(data: existingData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                let parsed: Any
                do {
                    parsed = try JSONSerialization.jsonObject(with: existingData)
                } catch {
                    return .failure(.invalidExistingJSON(error.localizedDescription))
                }
                guard let dict = parsed as? [String: Any] else {
                    return .failure(.invalidExistingJSON(TroveL10n.t("mcp.err.top_not_obj", fallback: "顶层 JSON 不是对象 ({...})")))
                }
                rootDict = dict
                if let rawServers = dict[serversKey] {
                    guard let existingServers = rawServers as? [String: Any] else {
                        return .failure(.invalidServersObject("\(serversKey) 不是 JSON 对象"))
                    }
                    serversDict = existingServers
                }
            }

            // Never overwrite an existing `.bak` original backup; use timestamped backup if `.bak` already exists.
            let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
            do {
                try existingData.write(to: bak, options: .atomic)
                backupURL = bak
            } catch {
                return .failure(.backupFailed(error.localizedDescription))
            }
        } else {
            do {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
        }

        let preservedOthers = serversDict.keys
            .filter { $0 != "trove" }
            .sorted()

        serversDict["trove"] = serverEntryObject(
            for: client,
            executablePath: executablePath,
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        rootDict[serversKey] = serversDict

        let outputData: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: rootDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A) // trailing newline
            outputData = encoded
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        do {
            try outputData.write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigWriteResult(
            configURL: targetURL,
            backupURL: backupURL,
            preservedOtherServers: preservedOthers,
            createdNewFile: !fileExists
        ))
    }

    private static func writeTOMLClientConfig(
        targetURL: URL,
        fileExists: Bool,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> Result<MCPConfigWriteResult, MCPConfigWriteError> {
        let fm = FileManager.default
        let sectionBlock = tomlServerSection(
            executablePath: executablePath,
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        let sectionLines = sectionBlock.components(separatedBy: .newlines)

        var existingText = ""
        var backupURL: URL? = nil

        if fileExists {
            let existingData: Data
            do {
                existingData = try Data(contentsOf: targetURL)
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
            guard let decoded = String(data: existingData, encoding: .utf8) else {
                return .failure(.writeFailed("无法以 UTF-8 解码现有 TOML 配置文件"))
            }
            existingText = decoded

            let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
            do {
                try existingData.write(to: bak, options: .atomic)
                backupURL = bak
            } catch {
                return .failure(.backupFailed(error.localizedDescription))
            }
        } else {
            do {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
        }

        let normalized = existingText.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }

        let preservedOthers = otherTOMLMCPServerNames(in: lines)
        if let range = findTroveTOMLSectionRange(in: lines) {
            lines.replaceSubrange(range, with: sectionLines)
        } else {
            if !lines.isEmpty {
                while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    lines.removeLast()
                }
                if !lines.isEmpty {
                    lines.append("")
                }
            }
            lines.append(contentsOf: sectionLines)
        }

        let finalText = lines.joined(separator: "\n") + "\n"
        do {
            try Data(finalText.utf8).write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigWriteResult(
            configURL: targetURL,
            backupURL: backupURL,
            preservedOtherServers: preservedOthers,
            createdNewFile: !fileExists
        ))
    }

    /// Safely removes ONLY the Trove server entry from an MCP client config file,
    /// keeping every other top-level key and server untouched and creating a non-overwriting backup first.
    static func removeClientConfig(
        client: MCPClientKind,
        targetURLOverride: URL? = nil
    ) -> Result<MCPConfigRemoveResult, MCPConfigWriteError> {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }

        if client.configFormat == .toml {
            return removeTOMLClientConfig(targetURL: targetURL)
        }

        let serversKey = client.jsonServersRootKey
        let existingData: Data
        do {
            existingData = try Data(contentsOf: targetURL)
        } catch {
            return .failure(.invalidExistingJSON(error.localizedDescription))
        }

        let trimmed = String(data: existingData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: existingData)
        } catch {
            return .failure(.invalidExistingJSON(error.localizedDescription))
        }
        guard var rootDict = parsed as? [String: Any] else {
            return .failure(.invalidExistingJSON(TroveL10n.t("mcp.err.top_not_obj", fallback: "顶层 JSON 不是对象 ({...})")))
        }

        guard let rawServers = rootDict[serversKey] else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }
        guard var serversDict = rawServers as? [String: Any] else {
            return .failure(.invalidServersObject("\(serversKey) 不是 JSON 对象"))
        }

        guard serversDict["trove"] != nil else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: serversDict.keys.sorted()
            ))
        }

        let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
        do {
            try existingData.write(to: bak, options: .atomic)
        } catch {
            return .failure(.backupFailed(error.localizedDescription))
        }

        serversDict.removeValue(forKey: "trove")
        rootDict[serversKey] = serversDict
        let preservedOthers = serversDict.keys.sorted()

        let outputData: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: rootDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A)
            outputData = encoded
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        do {
            try outputData.write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigRemoveResult(
            configURL: targetURL,
            backupURL: bak,
            removed: true,
            preservedOtherServers: preservedOthers
        ))
    }

    private static func removeTOMLClientConfig(
        targetURL: URL
    ) -> Result<MCPConfigRemoveResult, MCPConfigWriteError> {
        let existingData: Data
        do {
            existingData = try Data(contentsOf: targetURL)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
        guard let existingText = String(data: existingData, encoding: .utf8) else {
            return .failure(.writeFailed("无法以 UTF-8 解码现有 TOML 配置文件"))
        }
        let normalized = existingText.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        let preservedOthers = otherTOMLMCPServerNames(in: lines)
        guard let range = findTroveTOMLSectionRange(in: lines) else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: preservedOthers
            ))
        }

        let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
        do {
            try existingData.write(to: bak, options: .atomic)
        } catch {
            return .failure(.backupFailed(error.localizedDescription))
        }

        lines.removeSubrange(range)
        // Clean up duplicate blank lines around the splice point
        let spliceIdx = min(range.lowerBound, lines.count)
        if spliceIdx > 0 && spliceIdx < lines.count
            && lines[spliceIdx - 1].trimmingCharacters(in: .whitespaces).isEmpty
            && lines[spliceIdx].trimmingCharacters(in: .whitespaces).isEmpty
        {
            lines.remove(at: spliceIdx)
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }

        let finalText = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        do {
            try Data(finalText.utf8).write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigRemoveResult(
            configURL: targetURL,
            backupURL: bak,
            removed: true,
            preservedOtherServers: preservedOthers
        ))
    }

    /// Executes a non-blocking JSON-RPC 2.0 `initialize` + `tools/list` probe against the resolved
    /// `--mcp` executable to confirm the entrypoint launches cleanly and returns tools.
    nonisolated static func testEntrypoint(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) async -> MCPEntrypointTestResult {
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        let hasLibraryPath = !(libraryPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = runEntrypointProbeSync(
                    executablePath: executablePath,
                    arguments: args,
                    hasLibraryPath: hasLibraryPath
                )
                continuation.resume(returning: result)
            }
        }
    }

    nonisolated private static func runEntrypointProbeSync(
        executablePath: String,
        arguments: [String],
        hasLibraryPath: Bool
    ) -> MCPEntrypointTestResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: 0,
                message: TroveL10n.f("mcp.probe.no_exec", fallback: "入口可执行文件不存在或无执行权限：%@", executablePath),
                isPermissionDeniedHint: false
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.environment = ProcessInfo.processInfo.environment

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            let desc = error.localizedDescription
            let isPerm = desc.lowercased().contains("permission") || desc.contains("EPERM")
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded()),
                message: TroveL10n.f("mcp.probe.launch_err", fallback: "无法启动 MCP 入口进程：%@", desc),
                isPermissionDeniedHint: isPerm
            )
        }

        let outBox = MCPProcessDataBox()
        let errBox = MCPProcessDataBox()
        let timedOutBox = MCPProcessFlagBox()
        let procBox = MCPProcessRefBox(proc)

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set((try? outPipe.fileHandleForReading.readToEnd()) ?? Data())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set((try? errPipe.fileHandleForReading.readToEnd()) ?? Data())
            group.leave()
        }

        let timeoutWork = DispatchWorkItem {
            if procBox.process.isRunning {
                timedOutBox.set(true)
                procBox.process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0, execute: timeoutWork)

        let probeRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [:],
                    "clientInfo": ["name": "TroveSettingsSelfTest", "version": "1.0"],
                ],
            ],
            [
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
                "params": [:],
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list",
                "params": [:],
            ],
        ]

        var payload = Data()
        for req in probeRequests {
            if let d = try? JSONSerialization.data(withJSONObject: req) {
                payload.append(d)
                payload.append(0x0A)
            }
        }
        try? inPipe.fileHandleForWriting.write(contentsOf: payload)
        try? inPipe.fileHandleForWriting.close()

        proc.waitUntilExit()
        timeoutWork.cancel()
        group.wait()

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
        let stdoutText = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderrText = String(data: errBox.get(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permHint = stderrText.contains("Operation not permitted")
            || stderrText.contains("EPERM")
            || stderrText.lowercased().contains("permission denied")

        if timedOutBox.get() {
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: elapsedMs,
                message: TroveL10n.t("mcp.probe.timeout", fallback: "MCP 入口自检超时（>5s），请确认应用路径与权限正常后重试"),
                isPermissionDeniedHint: permHint
            )
        }

        var responsesById: [Int: [String: Any]] = [:]
        for line in stdoutText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let d = trimmed.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let idNum = obj["id"] as? NSNumber
            else { continue }
            responsesById[idNum.intValue] = obj
        }

        let initResult = responsesById[1]?["result"] as? [String: Any]
        let serverInfo = initResult?["serverInfo"] as? [String: Any]
        let serverName = serverInfo?["name"] as? String
        let serverVersion = serverInfo?["version"] as? String
        let toolsResult = responsesById[2]?["result"] as? [String: Any]
        let toolsArray = (toolsResult?["tools"] as? [[String: Any]]) ?? []

        if proc.terminationStatus == 0 && serverName != nil && !toolsArray.isEmpty {
            let verSuffix = (serverVersion?.isEmpty == false) ? " \(serverVersion!)" : ""
            let serverLabel = "\(serverName ?? "trove")\(verSuffix)"
            let msg = hasLibraryPath
                ? TroveL10n.f(
                    "mcp.probe.ok",
                    fallback: "入口测试通过 · %@ · 返回 %d 个工具（%d ms）",
                    serverLabel,
                    toolsArray.count,
                    elapsedMs
                )
                : TroveL10n.f(
                    "mcp.probe.ok_nolib",
                    fallback: "入口测试通过 · %@ · 返回 %d 个工具（%d ms） · 当前未附带 --lib，离线运行需先打开资源库",
                    serverLabel,
                    toolsArray.count,
                    elapsedMs
                )
            return MCPEntrypointTestResult(
                ok: true,
                serverName: serverName,
                serverVersion: serverVersion,
                toolCount: toolsArray.count,
                elapsedMs: elapsedMs,
                message: msg,
                isPermissionDeniedHint: false
            )
        }

        let errSummary = stderrText.isEmpty
            ? TroveL10n.f("mcp.probe.exit_code", fallback: "退出码 %d", Int(proc.terminationStatus))
            : String(stderrText.prefix(160))
        return MCPEntrypointTestResult(
            ok: false,
            serverName: serverName,
            serverVersion: serverVersion,
            toolCount: toolsArray.count,
            elapsedMs: elapsedMs,
            message: TroveL10n.f("mcp.probe.handshake_err", fallback: "MCP 入口握手未通过（%@）", errSummary),
            isPermissionDeniedHint: permHint
        )
    }
}

// MARK: - Shared MCP Settings Controller (Deduplicates Settings Pane & AI Studio Card)

@MainActor
final class MCPSettingsController: ObservableObject {
    static let shared = MCPSettingsController()

    @Published var selectedClient: MCPClientKind = .claudeDesktop
    @Published var writePolicy: MCPWritePolicy
    @Published var toolset: MCPToolset
    @Published var allowRoots: [String]
    @Published var copiedCommandFeedback: Bool = false
    @Published var copiedJSONFeedback: Bool = false
    @Published var lastActionMessage: String? = nil
    @Published var lastActionIsError: Bool = false
    @Published var lastActionFileURL: URL? = nil
    @Published var isTestingEntrypoint: Bool = false
    @Published var lastTestResult: MCPEntrypointTestResult? = nil
    @Published var configRevision: Int = 0

    // Cached off-main probe results (never run synchronous FileManager/Data/JSONSerialization in SwiftUI body)
    @Published private(set) var targetConfigExistsCache: Bool = false
    @Published private(set) var hasTroveEntryCache: Bool = false
    @Published private(set) var revealableConfigURLCache: URL? = nil
    @Published private(set) var configuredClientsCache: [MCPClientKind] = []

    private var cachedExecResolution: MCPExecutablePathResolution? = nil
    private var probeTask: Task<Void, Never>? = nil

    private init() {
        self.writePolicy = MCPConfigManager.loadWritePolicy()
        self.toolset = MCPConfigManager.loadToolset()
        self.allowRoots = MCPConfigManager.loadAllowRoots()
        refreshClientConfigProbe()
    }

    func setWritePolicy(_ policy: MCPWritePolicy, shouldPersist: Bool) {
        guard writePolicy != policy else { return }
        writePolicy = policy
        if shouldPersist {
            MCPConfigManager.saveWritePolicy(policy)
        }
    }

    func setToolset(_ nextToolset: MCPToolset, shouldPersist: Bool) {
        guard toolset != nextToolset else { return }
        toolset = nextToolset
        if shouldPersist {
            MCPConfigManager.saveToolset(nextToolset)
        }
    }

    @discardableResult
    func addAllowRoot(
        _ rawPath: String,
        currentLibraryPath: String?,
        shouldPersist: Bool,
        appState: AppState? = nil
    ) -> Result<String, MCPAllowRootValidationError> {
        let validation = MCPConfigManager.validateAllowRootPath(
            rawPath,
            currentLibraryPath: currentLibraryPath,
            existingRoots: allowRoots
        )
        switch validation {
        case .success(let normalized):
            allowRoots.append(normalized)
            if shouldPersist {
                MCPConfigManager.saveAllowRoots(allowRoots)
            }
            appState?.showToast(
                TroveL10n.f("mcp.roots.toast.added", fallback: "已添加 --allow-root 白名单目录：%@", URL(fileURLWithPath: normalized).lastPathComponent),
                severity: .success
            )
            return .success(normalized)
        case .failure(let err):
            appState?.showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
    }

    func removeAllowRoot(_ path: String, shouldPersist: Bool) {
        allowRoots.removeAll { $0 == path }
        if shouldPersist {
            MCPConfigManager.saveAllowRoots(allowRoots)
        }
    }

    func promptAddAllowRootPanel(appState: AppState) {
        let panel = NSOpenPanel()
        panel.title = TroveL10n.t("mcp.roots.panel.title", fallback: "选取受控交付与回流目录（--allow-root）")
        panel.message = TroveL10n.t("mcp.roots.panel.msg", fallback: "仅授权特定工作目录供 MCP export_to_root / import_from_root 使用，严禁选取系统目录或当前资源库内部。")
        panel.prompt = TroveL10n.t("mcp.roots.panel.prompt", fallback: "加入白名单")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = addAllowRoot(
            url.path,
            currentLibraryPath: appState.libraryPath.isEmpty ? nil : appState.libraryPath,
            shouldPersist: appState.shouldPersistUserPreferences,
            appState: appState
        )
    }

    func selectClient(_ client: MCPClientKind) {
        guard selectedClient != client else { return }
        selectedClient = client
        lastActionMessage = nil
        lastActionFileURL = nil
        refreshClientConfigProbe()
    }

    func executableResolution() -> MCPExecutablePathResolution {
        if let cached = cachedExecResolution {
            return cached
        }
        let resolved = MCPConfigManager.inspectExecutablePath()
        cachedExecResolution = resolved
        return resolved
    }

    func entrypointCommand(libraryPath: String?) -> String {
        MCPConfigManager.entrypointCommandString(
            executablePath: executableResolution().effectivePath,
            libraryPath: libraryPath,
            policy: writePolicy,
            toolset: toolset,
            allowRoots: allowRoots
        )
    }

    func previewJSON(libraryPath: String?) -> String {
        MCPConfigManager.snippetJSONString(
            for: selectedClient,
            executablePath: executableResolution().effectivePath,
            libraryPath: libraryPath,
            policy: writePolicy,
            toolset: toolset,
            allowRoots: allowRoots
        )
    }

    /// Asynchronously probes the selected client's config file existence and `mcpServers.trove` entry off-main.
    func refreshClientConfigProbe() {
        probeTask?.cancel()
        let client = selectedClient
        let writtenURL = lastActionFileURL
        let expectedRev = configRevision

        probeTask = Task.detached(priority: .utility) { [weak self] in
            let defaultURL = client.defaultConfigURL
            let exists = FileManager.default.fileExists(atPath: defaultURL.path)
            let hasEntry = exists ? MCPConfigManager.hasTroveServerEntry(client: client) : false
            let revealable: URL? = {
                if let writtenURL, FileManager.default.fileExists(atPath: writtenURL.path) {
                    return writtenURL
                }
                return exists ? defaultURL : nil
            }()
            let configuredAll = MCPClientKind.allCases.filter {
                MCPConfigManager.hasTroveServerEntry(client: $0)
            }
            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.selectedClient == client,
                      self.configRevision == expectedRev
                else { return }
                if self.targetConfigExistsCache != exists {
                    self.targetConfigExistsCache = exists
                }
                if self.hasTroveEntryCache != hasEntry {
                    self.hasTroveEntryCache = hasEntry
                }
                if self.revealableConfigURLCache != revealable {
                    self.revealableConfigURLCache = revealable
                }
                if self.configuredClientsCache != configuredAll {
                    self.configuredClientsCache = configuredAll
                }
            }
        }
    }

    func targetConfigExists(for client: MCPClientKind) -> Bool {
        if client == selectedClient {
            return targetConfigExistsCache
        }
        return false
    }

    func hasTroveEntry(for client: MCPClientKind) -> Bool {
        if client == selectedClient {
            return hasTroveEntryCache
        }
        return false
    }

    func revealableConfigURL(for client: MCPClientKind) -> URL? {
        if client == selectedClient {
            return revealableConfigURLCache
        }
        return nil
    }

    func copyEntrypointCommand(appState: AppState) {
        let libPath = appState.libraryPath.isEmpty ? nil : appState.libraryPath
        let cmd = entrypointCommand(libraryPath: libPath)
        TrovePasteboard.copy(cmd)
        copiedCommandFeedback = true
        appState.showToast(TroveL10n.t("mcp.toast.copied_cmd", fallback: "已复制 MCP 原地入口命令"))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedCommandFeedback = false
        }
    }

    func copyPreviewJSON(appState: AppState, libraryPath: String?) {
        TrovePasteboard.copy(previewJSON(libraryPath: libraryPath))
        copiedJSONFeedback = true
        if selectedClient.configFormat == .toml {
            appState.showToast("已复制 \(selectedClient.displayName) MCP TOML 配置")
        } else {
            appState.showToast(TroveL10n.f(
                "mcp.toast.copied_json",
                fallback: "已复制 %@ MCP JSON 配置",
                selectedClient.displayName
            ))
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedJSONFeedback = false
        }
    }

    func writeSelectedClientConfig(appState: AppState, libraryPath: String?) {
        let client = selectedClient
        let policy = writePolicy
        let currentToolset = toolset
        let currentRoots = allowRoots
        let effectiveExecPath = executableResolution().effectivePath
        Task.detached(priority: .userInitiated) {
            let result = MCPConfigManager.writeClientConfig(
                client: client,
                executablePath: effectiveExecPath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: currentToolset,
                allowRoots: currentRoots
            )
            await MainActor.run {
                self.configRevision &+= 1
                switch result {
                case .success(let info):
                    self.lastActionIsError = false
                    self.lastActionFileURL = info.configURL
                    var parts: [String] = []
                    parts.append(TroveL10n.f(
                        "mcp.toast.written",
                        fallback: "已安全写入 %@ 配置（%@）",
                        client.displayName,
                        policy.shortLabel
                    ))
                    if !info.preservedOtherServers.isEmpty {
                        parts.append(TroveL10n.f(
                            "mcp.toast.preserved_full",
                            fallback: "完整保留其余 %d 个 MCP Server",
                            info.preservedOtherServers.count
                        ))
                    }
                    if let bak = info.backupURL {
                        parts.append(TroveL10n.f("mcp.toast.backed_up", fallback: "已备份至 %@", bak.lastPathComponent))
                    }
                    let summary = parts.joined(separator: " · ")
                    self.lastActionMessage = summary
                    appState.showToast(summary)
                case .failure(let err):
                    self.lastActionIsError = true
                    self.lastActionFileURL = nil
                    self.lastActionMessage = err.localizedDescription
                    appState.showToast(err.localizedDescription)
                }
                self.refreshClientConfigProbe()
            }
        }
    }

    func syncAllConfiguredClients(appState: AppState, libraryPath: String?) {
        let targets = configuredClientsCache
        guard !targets.isEmpty else { return }
        let policy = writePolicy
        let currentToolset = toolset
        let currentRoots = allowRoots
        let effectiveExecPath = executableResolution().effectivePath
        Task.detached(priority: .userInitiated) {
            var updated: [String] = []
            var failed: [String] = []
            for client in targets {
                let res = MCPConfigManager.writeClientConfig(
                    client: client,
                    executablePath: effectiveExecPath,
                    libraryPath: libraryPath,
                    policy: policy,
                    toolset: currentToolset,
                    allowRoots: currentRoots
                )
                switch res {
                case .success:
                    updated.append(client.displayName)
                case .failure:
                    failed.append(client.displayName)
                }
            }
            let finalUpdated = updated
            let finalFailed = failed
            await MainActor.run {
                self.configRevision &+= 1
                if finalFailed.isEmpty {
                    let msg = TroveL10n.f(
                        "mcp.toast.synced_all_ok",
                        fallback: "已同步更新 %d 个已配置的 AI 客户端（%@）",
                        finalUpdated.count,
                        finalUpdated.joined(separator: "、")
                    )
                    self.lastActionIsError = false
                    self.lastActionMessage = msg
                    appState.showToast(msg, severity: .success)
                } else {
                    let msg = TroveL10n.f(
                        "mcp.toast.synced_all_partial",
                        fallback: "已更新 %d 个客户端，%d 个失败（%@）",
                        finalUpdated.count,
                        finalFailed.count,
                        finalFailed.joined(separator: "、")
                    )
                    self.lastActionIsError = true
                    self.lastActionMessage = msg
                    appState.showToast(msg, severity: .warning)
                }
                self.refreshClientConfigProbe()
            }
        }
    }

    func removeSelectedClientConfig(appState: AppState) {
        let client = selectedClient
        Task.detached(priority: .userInitiated) {
            let result = MCPConfigManager.removeClientConfig(client: client)
            let existsAfter: Bool
            if case .success(let info) = result {
                existsAfter = FileManager.default.fileExists(atPath: info.configURL.path)
            } else {
                existsAfter = false
            }
            await MainActor.run {
                self.configRevision &+= 1
                switch result {
                case .success(let info):
                    self.lastActionIsError = false
                    self.lastActionFileURL = existsAfter ? info.configURL : nil
                    let summary: String
                    if info.removed {
                        var parts = [TroveL10n.f(
                            "mcp.toast.removed",
                            fallback: "已从 %@ 移除 Trove MCP 配置",
                            client.displayName
                        )]
                        if !info.preservedOtherServers.isEmpty {
                            parts.append(TroveL10n.f(
                                "mcp.toast.preserved",
                                fallback: "保留其余 %d 个 MCP Server",
                                info.preservedOtherServers.count
                            ))
                        }
                        if let bak = info.backupURL {
                            parts.append(TroveL10n.f("mcp.toast.backed_up", fallback: "已备份至 %@", bak.lastPathComponent))
                        }
                        summary = parts.joined(separator: " · ")
                    } else {
                        summary = TroveL10n.f(
                            "mcp.toast.not_found",
                            fallback: "%@ 配置中当前未包含 trove 条目",
                            client.displayName
                        )
                    }
                    self.lastActionMessage = summary
                    appState.showToast(summary)
                case .failure(let err):
                    self.lastActionIsError = true
                    self.lastActionMessage = err.localizedDescription
                    appState.showToast(err.localizedDescription)
                }
                self.refreshClientConfigProbe()
            }
        }
    }

    func testEntrypoint(appState: AppState, libraryPath: String?) {
        guard !isTestingEntrypoint else { return }
        isTestingEntrypoint = true
        lastTestResult = nil
        let execPath = executableResolution().effectivePath
        let policy = writePolicy
        let currentToolset = toolset
        let currentRoots = allowRoots
        Task { @MainActor in
            let result = await MCPConfigManager.testEntrypoint(
                executablePath: execPath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: currentToolset,
                allowRoots: currentRoots
            )
            self.isTestingEntrypoint = false
            self.lastTestResult = result
            appState.showToast(result.message, severity: result.ok ? .info : .warning)
        }
    }
}

// MARK: - Shared MCP UI Primitives

private struct MCPPrivacyStatPill: View, Equatable {
    let icon: String
    let title: String
    let folders: Int
    let assets: Int
    let tint: Color
    var useGlassWell: Bool = true

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(TroveL10n.f("mcp.priv.stat_fmt", fallback: "%d 文件夹 · %@ 资产", folders, TroveFormat.count(assets)))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, useGlassWell ? 10 : 8)
        .padding(.vertical, useGlassWell ? 8 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if useGlassWell {
                Color.clear.troveRecessedWell(cornerRadius: 8)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            }
        }
    }
}

private struct MCPStatusNoticeBox: View, Equatable {
    let icon: String
    let tint: Color
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.085), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Dedicated Settings Pane: MCP 2.0 & AI Agent Integration (`SettingsTab.mcp`)

struct MCPSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var controller: MCPSettingsController

    @ViewState private var privacyStats: PrivacyFirewallStats = .empty
    @ViewState private var isLoadingPrivacy: Bool = false

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self._controller = ObservedObject(wrappedValue: MCPSettingsController.shared)
    }

    private var execResolution: MCPExecutablePathResolution {
        controller.executableResolution()
    }

    private var executablePath: String {
        execResolution.effectivePath
    }

    private var effectiveLibraryPath: String? {
        appState.libraryPath.isEmpty ? nil : appState.libraryPath
    }

    private var previewJSON: String {
        controller.previewJSON(libraryPath: effectiveLibraryPath)
    }

    private var targetConfigExists: Bool {
        controller.targetConfigExists(for: controller.selectedClient)
    }

    private var hasTroveEntry: Bool {
        controller.hasTroveEntry(for: controller.selectedClient)
    }

    private var revealableConfigURL: URL? {
        controller.revealableConfigURL(for: controller.selectedClient)
    }

    private var privacyRefreshKey: String {
        "\(appState.libraryPath)|\(appState.aliveCount)|\(appState.folderPrivacy.count)|\(appState.folderPrivacy.values.filter(\.isRestricted).count)"
    }

    private var overviewFooter: String {
        if effectiveLibraryPath != nil {
            return TroveL10n.t(
                "mcp.overview.footer_lib",
                fallback: "已自动带入当前资源库 --lib 路径，OCR / 人物 / 色彩 / 审片与叠放工具可脱离主程序离线运行；开启「采集与监控」本地回环服务后，MCP semantic_search 可自动启用本机 SigLIP 2 语义桥接。"
            )
        }
        return TroveL10n.t(
            "mcp.overview.footer_nolib",
            fallback: "未打开资源库时不会写入 --lib 路径，MCP 需依赖运行中主程序的 ingest-runtime.json 自动发现当前库；如需关闭主程序后真正离线使用，请先打开资源库再写入配置。"
        )
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .mcp, headerTrailing: {
            if ingest.serverState.isRunning {
                AIStatusBadge(TroveL10n.t("mcp.badge.bridge_on", fallback: "内置就绪 · 语义桥接在线"), style: .active)
            } else if effectiveLibraryPath != nil {
                AIStatusBadge(TroveL10n.t("mcp.badge.offline", fallback: "内置就绪（离线工具）"), style: .accent)
            } else {
                AIStatusBadge(TroveL10n.t("mcp.badge.need_lib", fallback: "需先打开库或指定 --lib"), style: .warning)
            }
        }) {
            serviceOverviewSection
            permissionsAndPrivacySection
            clientIntegrationSection
        }
        .onAppear {
            controller.refreshClientConfigProbe()
        }
        .task(id: privacyRefreshKey) {
            await reloadPrivacyStats()
        }
    }

    // MARK: - Section 1: Built-in MCP 2.0 Service & Entrypoint

    private var serviceOverviewSection: some View {
        TroveSettingsSection(
            TroveL10n.t("mcp.sec.service_v25", fallback: "内置 MCP 2.5 服务"),
            footer: overviewFooter
        ) {
            TroveSettingsRow(TroveL10n.t("mcp.proto.label", fallback: "协议与工具集")) {
                Text(TroveL10n.t("mcp.proto.value_v25", fallback: "MCP 2.5 · stdio JSON-RPC · 23 只读 / core·curate·full 分级工具集"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            TroveSettingsRowDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("mcp.cmd.title", fallback: "原生原地入口命令"))
                        .font(.system(size: 13))
                    Spacer()
                    TroveGlassPillButton(
                        title: controller.isTestingEntrypoint
                            ? TroveL10n.t("mcp.cmd.testing", fallback: "测试中…")
                            : TroveL10n.t("mcp.cmd.test", fallback: "测试 MCP 入口"),
                        systemImage: "checkmark.shield",
                        style: .subtle,
                        isDisabled: controller.isTestingEntrypoint,
                        compact: true
                    ) {
                        controller.testEntrypoint(appState: appState, libraryPath: effectiveLibraryPath)
                    }
                    TroveGlassPillButton(
                        title: controller.copiedCommandFeedback
                            ? TroveL10n.t("mcp.cmd.copied", fallback: "已复制命令")
                            : TroveL10n.t("mcp.cmd.copy", fallback: "复制命令"),
                        systemImage: controller.copiedCommandFeedback ? "checkmark" : "doc.on.doc",
                        style: .subtle,
                        compact: true
                    ) {
                        controller.copyEntrypointCommand(appState: appState)
                    }
                }

                Text(controller.entrypointCommand(libraryPath: effectiveLibraryPath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: 8)

                if let pathWarn = execResolution.warningMessage {
                    TroveSettingsInlineNotice(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        message: pathWarn
                    )
                }

                if let testRes = controller.lastTestResult {
                    TroveSettingsInlineNotice(
                        icon: testRes.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: testRes.ok ? .green : .orange,
                        message: testRes.message
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("mcp.bridge.label", fallback: "语义检索桥接")) {
                if ingest.serverState.isRunning {
                    Text("127.0.0.1:\(ingest.activePort) · SigLIP 2 ANE")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("mcp.bridge.off", fallback: "未开启本地采集服务"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TroveGlassPillButton(
                            title: TroveL10n.t("mcp.bridge.enable", fallback: "前往开启"),
                            style: .subtle,
                            compact: true
                        ) {
                            appState.selectedSettingsTab = .ingest
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 2: Permissions & Privacy Firewall

    private var permissionsAndPrivacySection: some View {
        TroveSettingsSection(
            TroveL10n.t("mcp.sec.privacy", fallback: "权限策略与隐私防火墙"),
            footer: TroveL10n.t(
                "mcp.priv.footer",
                fallback: "所有标记为「对 MCP Agent 隐藏」的文件夹及其子目录资产均执行 Rust 引擎级 0 字节零泄漏隔离；在侧边栏右键任意文件夹 →「隐私边界」即可调整。"
            )
        ) {
            TroveSettingsRow(
                TroveL10n.t("mcp.policy.label", fallback: "读写权限模式"),
                subtitle: controller.writePolicy.detailDescription
            ) {
                TroveGlassSegmentedControl(
                    options: MCPWritePolicy.allCases,
                    selection: Binding(
                        get: { controller.writePolicy },
                        set: { next in
                            controller.setWritePolicy(
                                next,
                                shouldPersist: appState.shouldPersistUserPreferences
                            )
                        }
                    ),
                    title: { $0.shortLabel },
                    compact: true,
                    animationsEnabled: appState.displayOptions.enableAnimations
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("mcp.toolset.label", fallback: "工具集分级 (--toolset)"),
                subtitle: controller.toolset.detailDescription
            ) {
                TroveGlassSegmentedControl(
                    options: MCPToolset.allCases,
                    selection: Binding(
                        get: { controller.toolset },
                        set: { next in
                            controller.setToolset(
                                next,
                                shouldPersist: appState.shouldPersistUserPreferences
                            )
                        }
                    ),
                    title: { $0.shortLabel },
                    compact: true,
                    animationsEnabled: appState.displayOptions.enableAnimations
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("mcp.roots.title", fallback: "受控交付与回流目录 (--allow-root)"),
                subtitle: TroveL10n.t(
                    "mcp.roots.subtitle",
                    fallback: "配合 MCP roots/list 限制 export_to_root / import_from_root 仅在白名单目录内读写（需开启「允许写入」）"
                )
            ) {
                TroveGlassPillButton(
                    title: TroveL10n.t("mcp.roots.add_btn", fallback: "添加目录…"),
                    systemImage: "folder.badge.plus",
                    style: .subtle,
                    compact: true
                ) {
                    controller.promptAddAllowRootPanel(appState: appState)
                }
            }

            if !controller.allowRoots.isEmpty {
                VStack(spacing: 6) {
                    ForEach(controller.allowRoots, id: \.self) { rootPath in
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Text(TroveSettingsHelpers.abbreviatedPath(rootPath))
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(rootPath)
                            Spacer(minLength: 6)
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rootPath)])
                            } label: {
                                Image(systemName: "arrow.up.forward.square")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
                            .accessibilityLabel(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))

                            Button(role: .destructive) {
                                controller.removeAllowRoot(
                                    rootPath,
                                    shouldPersist: appState.shouldPersistUserPreferences
                                )
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("mcp.roots.remove_help", fallback: "从 --allow-root 白名单移除"))
                            .accessibilityLabel(TroveL10n.t("mcp.roots.remove_help", fallback: "从 --allow-root 白名单移除"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .troveRecessedWell(cornerRadius: 8)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("mcp.priv.title", fallback: "当前库隐私防火墙"),
                subtitle: appState.libHandle == nil
                    ? TroveL10n.t(
                        "mcp.priv.no_lib_desc",
                        fallback: "打开资源库后将自动统计已对 AI / MCP 隐身的文件夹与资产数，并自动带入下方 --lib 路径。"
                    )
                    : nil
            ) {
                if appState.libHandle == nil {
                    AIStatusBadge(TroveL10n.t("mcp.badge.no_lib", fallback: "未打开资源库"), style: .neutral)
                } else if isLoadingPrivacy {
                    ProgressView()
                        .controlSize(.small)
                } else if privacyStats.hasAnyRestriction {
                    AIStatusBadge(TroveL10n.t("mcp.priv.shielded", fallback: "已拦截保护"), style: .warning)
                } else {
                    AIStatusBadge(TroveL10n.t("mcp.priv.visible", fallback: "全库可见"), style: .active)
                }
            }

            if appState.libHandle != nil {
                HStack(spacing: 10) {
                    MCPPrivacyStatPill(
                        icon: "eye.slash",
                        title: TroveL10n.t("mcp.priv.mcp_hidden", fallback: "对 MCP 隐身"),
                        folders: privacyStats.mcpHiddenFolderCount,
                        assets: privacyStats.mcpHiddenAssetCount,
                        tint: privacyStats.mcpHiddenAssetCount > 0 || privacyStats.mcpHiddenFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: true
                    )
                    MCPPrivacyStatPill(
                        icon: "nosign",
                        title: TroveL10n.t("mcp.priv.ai_blocked", fallback: "禁止 AI 索引"),
                        folders: privacyStats.aiBlockedFolderCount,
                        assets: privacyStats.aiBlockedAssetCount,
                        tint: privacyStats.aiBlockedAssetCount > 0 || privacyStats.aiBlockedFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: true
                    )
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

    // MARK: - Section 3: One-Click Client Setup

    private var clientIntegrationSection: some View {
        TroveSettingsSection(
            TroveL10n.t("mcp.sec.clients", fallback: "一键配置 AI 客户端"),
            footer: TroveL10n.t(
                "mcp.clients.footer",
                fallback: "写入或移除前自动生成备份（首次保留原始 .bak 永不覆盖，后续按时间戳增量备份），完整保留其他 mcpServers，若目标 JSON 损坏则中止写入。"
            )
        ) {
            TroveSettingsRow(TroveL10n.t("mcp.clients.target", fallback: "目标 AI 客户端")) {
                TroveSettingsMenuPicker(
                    options: MCPClientKind.allCases,
                    selection: Binding(
                        get: { controller.selectedClient },
                        set: { controller.selectClient($0) }
                    ),
                    title: { $0.displayName },
                    symbol: { $0.sfSymbol }
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("mcp.clients.config_file", fallback: "配置文件")) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(controller.selectedClient.displayConfigPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(
                        targetConfigExists
                            ? (hasTroveEntry
                                ? TroveL10n.t("mcp.cfg.exists_trove", fallback: "已配置 trove · 更新前保留原始 .bak 备份")
                                : TroveL10n.t("mcp.cfg.exists_merge", fallback: "已有配置 · 安全合并并保留原始 .bak 备份"))
                            : TroveL10n.t("mcp.cfg.create_new", fallback: "首次写入 · 自动创建配置文件")
                    )
                    .font(.caption2)
                    .foregroundStyle(targetConfigExists ? .green : .secondary)
                }
            }

            TroveSettingsRowDivider()

            VStack(alignment: .leading, spacing: 8) {
                if effectiveLibraryPath == nil {
                    TroveSettingsInlineNotice(
                        icon: "info.circle.fill",
                        tint: .orange,
                        message: MCPConfigManager.offlineNoLibraryWarning
                    )
                }

                ScrollView([.horizontal, .vertical]) {
                    Text(previewJSON)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 120)
                .troveRecessedWell(cornerRadius: 8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

                Text(controller.selectedClient.usageNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TroveSettingsInlineNotice(
                    icon: "lock.shield",
                    tint: .secondary,
                    message: MCPConfigManager.tccTroubleshootingNote
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            TroveSettingsRowDivider()

            VStack(alignment: .leading, spacing: 8) {
                FlowLayout(spacing: 8, lineSpacing: 8) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("mcp.btn.write", fallback: "一键写入配置文件"),
                        systemImage: "square.and.arrow.down.on.square",
                        style: .accent,
                        compact: true
                    ) {
                        controller.writeSelectedClientConfig(appState: appState, libraryPath: effectiveLibraryPath)
                    }

                    if controller.configuredClientsCache.count > 1 {
                        TroveGlassPillButton(
                            title: TroveL10n.f(
                                "mcp.btn.sync_all_configured",
                                fallback: "同步全部已配置客户端 (%d)",
                                controller.configuredClientsCache.count
                            ),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            compact: true
                        ) {
                            controller.syncAllConfiguredClients(appState: appState, libraryPath: effectiveLibraryPath)
                        }
                    }

                    TroveGlassPillButton(
                        title: controller.selectedClient.configFormat == .toml
                            ? (controller.copiedJSONFeedback ? "已复制 TOML" : "复制 TOML 配置")
                            : (controller.copiedJSONFeedback
                                ? TroveL10n.t("mcp.btn.copied_json", fallback: "已复制 JSON")
                                : TroveL10n.t("mcp.btn.copy_json", fallback: "复制 JSON 配置")),
                        systemImage: controller.copiedJSONFeedback ? "checkmark" : "doc.on.doc",
                        style: .subtle,
                        compact: true
                    ) {
                        controller.copyPreviewJSON(appState: appState, libraryPath: effectiveLibraryPath)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("mcp.btn.remove", fallback: "移除 Trove MCP 配置"),
                        systemImage: "trash",
                        style: .destructive,
                        isDisabled: !hasTroveEntry,
                        compact: true
                    ) {
                        controller.removeSelectedClientConfig(appState: appState)
                    }

                    if let fileURL = revealableConfigURL {
                        TroveGlassPillButton(
                            title: TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"),
                            style: .subtle,
                            compact: true
                        ) {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        }
                    }
                }

                if let msg = controller.lastActionMessage, !msg.isEmpty {
                    TroveSettingsInlineNotice(
                        icon: controller.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        tint: controller.lastActionIsError ? .orange : .green,
                        message: msg
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func reloadPrivacyStats() async {
        guard appState.libHandle != nil else {
            privacyStats = .empty
            return
        }
        isLoadingPrivacy = true
        let stats = await appState.computePrivacyFirewallStats()
        privacyStats = stats
        isLoadingPrivacy = false
    }
}

// MARK: - Embedded MCP 2.0 Settings Card (Used inside AIStudioSheet)

struct MCPSettingsSection: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var controller: MCPSettingsController

    @ViewState private var privacyStats: PrivacyFirewallStats = .empty
    @ViewState private var isLoadingPrivacy: Bool = false

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self._controller = ObservedObject(wrappedValue: MCPSettingsController.shared)
    }

    private var execResolution: MCPExecutablePathResolution {
        controller.executableResolution()
    }

    private var executablePath: String {
        execResolution.effectivePath
    }

    private var effectiveLibraryPath: String? {
        appState.libraryPath.isEmpty ? nil : appState.libraryPath
    }

    private var previewJSON: String {
        controller.previewJSON(libraryPath: effectiveLibraryPath)
    }

    private var targetConfigExists: Bool {
        controller.targetConfigExists(for: controller.selectedClient)
    }

    private var hasTroveEntry: Bool {
        controller.hasTroveEntry(for: controller.selectedClient)
    }

    private var revealableConfigURL: URL? {
        controller.revealableConfigURL(for: controller.selectedClient)
    }

    private var privacyRefreshKey: String {
        "\(appState.libraryPath)|\(appState.aliveCount)|\(appState.folderPrivacy.count)|\(appState.folderPrivacy.values.filter(\.isRestricted).count)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(
                TroveL10n.t("mcp.card.title_v25", fallback: "内置 MCP 2.5 服务（AI Agent 接入）"),
                subtitle: TroveL10n.t("mcp.card.sub_v25", fallback: "原地 --mcp · 23 只读 / core·curate·full 分级工具集")
            ) {
                headerStatusBadge
            }

            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    entrypointRow
                    AISurfaceDivider()
                    writePolicyRow
                    AISurfaceDivider()
                    privacyFirewallRow
                    AISurfaceDivider()
                    clientSetupRow
                }
            }
        }
        .onAppear {
            controller.refreshClientConfigProbe()
        }
        .task(id: privacyRefreshKey) {
            await reloadPrivacyStats()
        }
    }

    @ViewBuilder
    private var headerStatusBadge: some View {
        if ingest.serverState.isRunning {
            AIStatusBadge(TroveL10n.t("mcp.badge.bridge_on", fallback: "内置就绪 · 语义桥接在线"), style: .active)
        } else if effectiveLibraryPath != nil {
            AIStatusBadge(TroveL10n.t("mcp.badge.offline", fallback: "内置就绪（离线工具）"), style: .accent)
        } else {
            AIStatusBadge(TroveL10n.t("mcp.badge.need_lib", fallback: "需先打开库或指定 --lib"), style: .warning)
        }
    }

    private var entrypointRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("mcp.cmd.title", fallback: "原生原地入口命令"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Button {
                    controller.testEntrypoint(appState: appState, libraryPath: effectiveLibraryPath)
                } label: {
                    Label(
                        controller.isTestingEntrypoint
                            ? TroveL10n.t("mcp.cmd.testing", fallback: "测试中…")
                            : TroveL10n.t("mcp.cmd.test", fallback: "测试 MCP 入口"),
                        systemImage: "checkmark.shield"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(controller.isTestingEntrypoint)

                Button {
                    controller.copyEntrypointCommand(appState: appState)
                } label: {
                    Label(
                        controller.copiedCommandFeedback
                            ? TroveL10n.t("mcp.cmd.copied", fallback: "已复制命令")
                            : TroveL10n.t("mcp.cmd.copy", fallback: "复制命令"),
                        systemImage: controller.copiedCommandFeedback ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Text(controller.entrypointCommand(libraryPath: effectiveLibraryPath))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            if let pathWarn = execResolution.warningMessage {
                MCPStatusNoticeBox(icon: "exclamationmark.triangle.fill", tint: .orange, message: pathWarn).equatable()
            }

            if let testRes = controller.lastTestResult {
                MCPStatusNoticeBox(
                    icon: testRes.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: testRes.ok ? .green : .orange,
                    message: testRes.message
                ).equatable()
            }

            HStack(spacing: 6) {
                Image(systemName: ingest.serverState.isRunning ? "sparkle.magnifyingglass" : "info.circle")
                    .font(.caption2)
                    .foregroundStyle(ingest.serverState.isRunning ? Color.green : Color.secondary)
                Text(
                    ingest.serverState.isRunning
                        ? TroveL10n.f(
                            "mcp.card.bridge_on",
                            fallback: "语义桥接已激活：MCP semantic_search 优先直连 VecIndex 并支持本机 SigLIP 2 ANE 桥接（127.0.0.1:%d）",
                            Int(ingest.activePort)
                        )
                        : (effectiveLibraryPath != nil
                            ? TroveL10n.t(
                                "mcp.card.bridge_lib",
                                fallback: "已绑定当前库 --lib，OCR / 人物 / 色彩 / 审片与叠放工具可离线运行；开启采集服务后可额外启用语义搜图桥接"
                            )
                            : TroveL10n.t(
                                "mcp.card.bridge_nolib",
                                fallback: "未打开资源库时不会自动带入 --lib，MCP 需依赖运行中主程序的 ingest-runtime.json；离线使用请先打开库或手动指定 --lib"
                            ))
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var writePolicyRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Text(TroveL10n.t("mcp.card.policy", fallback: "MCP 读写权限模式"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Picker(
                    "",
                    selection: Binding(
                        get: { controller.writePolicy },
                        set: { controller.setWritePolicy($0, shouldPersist: appState.shouldPersistUserPreferences) }
                    )
                ) {
                    ForEach(MCPWritePolicy.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 190)
            }

            Text(controller.writePolicy.detailDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Text(TroveL10n.t("mcp.toolset.label", fallback: "工具集分级 (--toolset)"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Picker(
                    "",
                    selection: Binding(
                        get: { controller.toolset },
                        set: { controller.setToolset($0, shouldPersist: appState.shouldPersistUserPreferences) }
                    )
                ) {
                    ForEach(MCPToolset.allCases) { tier in
                        Text(tier.shortLabel).tag(tier)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 240)
            }
            .padding(.top, 4)

            Text(controller.toolset.detailDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(
                    TroveL10n.f(
                        "mcp.roots.card_summary",
                        fallback: "受控 --allow-root 白名单目录：%d 个",
                        controller.allowRoots.count
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                Spacer()
                Button {
                    controller.promptAddAllowRootPanel(appState: appState)
                } label: {
                    Label(TroveL10n.t("mcp.roots.add_btn", fallback: "添加目录…"), systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var privacyFirewallRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(privacyStats.hasAnyRestriction ? Color.orange : Color.green)
                Text(TroveL10n.t("mcp.priv.title", fallback: "当前库隐私防火墙"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 6)
                if appState.libHandle == nil {
                    AIStatusBadge(TroveL10n.t("mcp.badge.no_lib", fallback: "未打开资源库"), style: .neutral)
                } else if isLoadingPrivacy {
                    ProgressView().controlSize(.mini)
                } else if privacyStats.hasAnyRestriction {
                    AIStatusBadge(TroveL10n.t("mcp.priv.shielded", fallback: "已拦截保护"), style: .warning)
                } else {
                    AIStatusBadge(TroveL10n.t("mcp.priv.visible", fallback: "全库可见"), style: .active)
                }
            }

            if appState.libHandle != nil {
                HStack(spacing: 10) {
                    MCPPrivacyStatPill(
                        icon: "eye.slash",
                        title: TroveL10n.t("mcp.priv.mcp_hidden", fallback: "对 MCP 隐身"),
                        folders: privacyStats.mcpHiddenFolderCount,
                        assets: privacyStats.mcpHiddenAssetCount,
                        tint: privacyStats.mcpHiddenAssetCount > 0 || privacyStats.mcpHiddenFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: false
                    ).equatable()
                    MCPPrivacyStatPill(
                        icon: "nosign",
                        title: TroveL10n.t("mcp.priv.ai_blocked", fallback: "禁止 AI 索引"),
                        folders: privacyStats.aiBlockedFolderCount,
                        assets: privacyStats.aiBlockedAssetCount,
                        tint: privacyStats.aiBlockedAssetCount > 0 || privacyStats.aiBlockedFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: false
                    ).equatable()
                }

                Text(TroveL10n.t(
                    "mcp.priv.footer",
                    fallback: "所有标记为「对 MCP Agent 隐藏」的文件夹及其子目录资产均执行 Rust 引擎级 0 字节零泄漏隔离；在侧边栏右键任意文件夹 →「隐私边界」即可调整。"
                ))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(TroveL10n.t(
                    "mcp.priv.no_lib_desc",
                    fallback: "打开资源库后将自动统计已对 AI / MCP 隐身的文件夹与资产数，并自动带入下方 --lib 路径。"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var clientSetupRow: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(TroveL10n.t("mcp.sec.clients", fallback: "一键配置 AI 客户端"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Picker(
                    "",
                    selection: Binding(
                        get: { controller.selectedClient },
                        set: { controller.selectClient($0) }
                    )
                ) {
                    ForEach(MCPClientKind.allCases) { client in
                        Label(client.displayName, systemImage: client.sfSymbol).tag(client)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 190)
            }

            HStack(spacing: 6) {
                Image(systemName: controller.selectedClient.sfSymbol)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text(controller.selectedClient.displayConfigPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(
                    targetConfigExists
                        ? (hasTroveEntry
                            ? TroveL10n.t("mcp.cfg.short_trove", fallback: "已配置 trove · 保留原始 .bak")
                            : TroveL10n.t("mcp.cfg.short_merge", fallback: "已有配置 · 安全合并并备份"))
                        : TroveL10n.t("mcp.cfg.short_new", fallback: "首次写入 · 自动创建")
                )
                .font(.caption2)
                .foregroundStyle(targetConfigExists ? .green : .secondary)
            }

            if effectiveLibraryPath == nil {
                MCPStatusNoticeBox(
                    icon: "info.circle.fill",
                    tint: .orange,
                    message: MCPConfigManager.offlineNoLibraryWarning
                ).equatable()
            }

            ScrollView([.horizontal, .vertical]) {
                Text(previewJSON)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 116)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )

            Text(controller.selectedClient.usageNote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            MCPStatusNoticeBox(
                icon: "lock.shield",
                tint: .secondary,
                message: MCPConfigManager.tccTroubleshootingNote
            ).equatable()

            FlowLayout(spacing: 8, lineSpacing: 8) {
                Button {
                    controller.writeSelectedClientConfig(appState: appState, libraryPath: effectiveLibraryPath)
                } label: {
                    Label(TroveL10n.t("mcp.btn.write", fallback: "一键写入配置文件"), systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    controller.copyPreviewJSON(appState: appState, libraryPath: effectiveLibraryPath)
                } label: {
                    Label(
                        controller.selectedClient.configFormat == .toml
                            ? (controller.copiedJSONFeedback ? "已复制 TOML" : "复制 TOML 配置")
                            : (controller.copiedJSONFeedback
                                ? TroveL10n.t("mcp.btn.copied_json", fallback: "已复制 JSON")
                                : TroveL10n.t("mcp.btn.copy_json", fallback: "复制 JSON 配置")),
                        systemImage: controller.copiedJSONFeedback ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    controller.removeSelectedClientConfig(appState: appState)
                } label: {
                    Label(TroveL10n.t("mcp.btn.remove", fallback: "移除 Trove MCP 配置"), systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasTroveEntry)

                if let fileURL = revealableConfigURL {
                    Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }

            if let msg = controller.lastActionMessage, !msg.isEmpty {
                MCPStatusNoticeBox(
                    icon: controller.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    tint: controller.lastActionIsError ? .orange : .green,
                    message: msg
                ).equatable()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func reloadPrivacyStats() async {
        guard appState.libHandle != nil else {
            privacyStats = .empty
            return
        }
        isLoadingPrivacy = true
        let stats = await appState.computePrivacyFirewallStats()
        privacyStats = stats
        isLoadingPrivacy = false
    }
}
