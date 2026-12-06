import AppKit
import Foundation

// MARK: - Shared System Ingest Actions (macOS Services + `trove://` Automation)

/// Unified, privacy-safe and read-only-guarded ingestion pipeline shared by macOS System Services
/// (`NSApp.servicesProvider`) and extended `trove://` automation routes (`collect`, `clip`, `capture`).
@MainActor
enum TroveSystemIngestActions {
    enum CaptureMode: String, Sendable {
        case selection
        case window
        case screen
        case clipboard

        init(rawQueryValue: String?) {
            switch rawQueryValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "window", "win": self = .window
            case "screen", "full", "fullscreen": self = .screen
            case "clipboard", "paste": self = .clipboard
            default: self = .selection
            }
        }
    }

    struct ClassifiedTextClip: Equatable, Sendable {
        let kind: VirtualPayloadKind
        let name: String
        let bodyText: String
        let paletteHexes: [String]?
        let gradientCSS: String?
        let codeLang: String?
    }

    static let maxClippedTextBytes = 262_144

    /// Validates that a URL is a clean `http://` or `https://` address with a non-empty host.
    nonisolated static func validatedRemoteHTTPURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    /// Resolves a writable target folder ID (never targeting a locked Private Vault folder or a
    /// read-only physical In-Place folder).
    static func resolveSafeTargetFolderId(
        explicitFolderId: String?,
        in appState: AppState
    ) -> String? {
        let candidate: String? = {
            if let explicit = explicitFolderId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty
            {
                return explicit
            }
            if case .folder(let fid) = appState.scope {
                return fid
            }
            return nil
        }()
        guard let fid = candidate, !fid.isEmpty else { return nil }
        if appState.isFolderHiddenInLockedVault(fid) {
            return nil
        }
        if appState.libraryKind == .inPlaceFolder,
           appState.flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true
        {
            return nil
        }
        return fid
    }

    static func focusMainWindow(for session: AppState? = nil) {
        let mgr = WorkspaceWindowManager.shared
        let targetId = session?.windowSessionId ?? mgr.activeSessionId
        if let win = mgr.window(for: targetId) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        if let mainWin = mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
            mainWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        mgr.openWindowInvoker?(targetId)
        NSApp.troveActivate()
    }

    /// Collects a remote `http(s)` URL via Rust `trove_ingest_collect_json` (with In-Place directory
    /// confirmation, Privacy Shield guard, and dynamic read-only guard).
    @discardableResult
    static func collectRemoteURL(
        _ rawURL: String,
        in appState: AppState,
        targetFolderId: String? = nil,
        tags: [String]? = nil,
        showToast: Bool = true
    ) async -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard let lib = appState.libHandle else {
            if showToast {
                appState.showToast(
                    TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                    severity: .warning
                )
            }
            return false
        }
        guard appState.guardWritableForLibraryMutation() else { return false }
        guard let remoteURL = validatedRemoteHTTPURL(from: rawURL) else {
            if showToast {
                appState.showToast(
                    TroveL10n.t("sysops.collect.invalid_url", fallback: "仅支持采集有效的 http:// 或 https:// 链接"),
                    severity: .warning
                )
            }
            return false
        }

        if let explicit = targetFolderId, !explicit.isEmpty, appState.isFolderHiddenInLockedVault(explicit) {
            appState.showLockedVaultBlockedToast()
            return false
        }

        let resolvedFolderId = resolveSafeTargetFolderId(explicitFolderId: targetFolderId, in: appState)
        var inPlaceDest: String? = nil
        if appState.libraryKind == .inPlaceFolder {
            guard let chosenDir = await appState.resolveInPlaceIngestDirectory(
                targetFolderId: resolvedFolderId,
                reason: TroveL10n.t("sysops.collect.reason", fallback: "链接采集")
            ) else {
                if showToast {
                    appState.showToast(TroveL10n.t("sysops.collect.cancelled", fallback: "已取消链接采集"))
                }
                return false
            }
            inPlaceDest = chosenDir
        }

        if showToast {
            appState.showToast(TroveL10n.t("sysops.collect.in_progress", fallback: "正在从链接采集素材…"))
        }

        let res = await appState.ingestManager.collectRemoteURL(
            remoteURL.absoluteString,
            targetFolderId: resolvedFolderId,
            tags: tags,
            inPlaceDestDir: inPlaceDest
        )
        let ok = (res?["status"] as? String) == "success"
        let data = res?["data"] as? [String: Any]
        let imported = (data?["imported"] as? NSNumber)?.intValue ?? 0
        let importedIds = (data?["ids"] as? [String]) ?? []
        let skippedArr = (data?["skipped"] as? [Any]) ?? []

        if ok && imported > 0 && appState.libHandle === lib {
            await appState.applyPostImportRefresh(lib: lib, importedIds: importedIds)
            if !importedIds.isEmpty {
                appState.applyEnabledAutoRules(trigger: .ingest, itemIds: importedIds)
            }
        }

        if showToast {
            if ok && imported > 0 {
                appState.showToast(
                    TroveL10n.f("sysops.collect.done_fmt", fallback: "已从链接采集 %lld 项素材", imported),
                    severity: .success
                )
            } else if ok && !skippedArr.isEmpty {
                appState.showToast(
                    TroveL10n.t("sysops.collect.skipped", fallback: "链接素材已存在或已跳过"),
                    severity: .info
                )
            } else {
                let errMsg = (res?["message"] as? String)
                    ?? TroveL10n.t("sysops.collect.failed", fallback: "链接采集失败")
                appState.showToast(errMsg, severity: .warning)
            }
        }
        return ok && (imported > 0 || !skippedArr.isEmpty)
    }

    /// Saves clipped plain text / AI Prompt / code snippet / color palette as a virtual asset
    /// (zero disk pollution for In-Place libraries; gracefully informs on EagleLegacy).
    @discardableResult
    static func clipText(
        _ rawText: String,
        in appState: AppState,
        titleOverride: String? = nil,
        targetFolderId: String? = nil,
        tags: [String] = [],
        sourceURL: String? = nil,
        showToast: Bool = true
    ) async -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard let lib = appState.libHandle else {
            if showToast {
                appState.showToast(
                    TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                    severity: .warning
                )
            }
            return false
        }
        guard appState.guardWritableForLibraryMutation() else { return false }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if showToast {
                appState.showToast(
                    TroveL10n.t("sysops.clip.empty", fallback: "剪藏文本为空"),
                    severity: .warning
                )
            }
            return false
        }
        guard trimmed.utf8.count <= maxClippedTextBytes else {
            if showToast {
                appState.showToast(
                    TroveL10n.t("sysops.clip.too_large", fallback: "文本内容超过 256 KB 剪藏上限"),
                    severity: .warning
                )
            }
            return false
        }
        if appState.libraryKind == .eagleLegacy {
            if showToast {
                appState.showToast(
                    TroveL10n.t(
                        "clipboard.paste.text_requires_v3",
                        fallback: "轻量文本、Prompt 与色卡粘贴仅支持 Trove (.trovelib) 或原位文件夹库"
                    ),
                    severity: .info
                )
            }
            return false
        }
        if let explicit = targetFolderId, !explicit.isEmpty, appState.isFolderHiddenInLockedVault(explicit) {
            appState.showLockedVaultBlockedToast()
            return false
        }

        let classified = classifyClippedText(trimmed, titleOverride: titleOverride)
        let safeFolderId = resolveSafeTargetFolderId(explicitFolderId: targetFolderId, in: appState)
        let folders = safeFolderId.map { [$0] } ?? []
        let cleanTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let validatedURL = sourceURL.flatMap { validatedRemoteHTTPURL(from: $0)?.absoluteString }
        let jdir = appState.journalDir

        appState.libraryWatcher?.markSelfWrite()
        let res = await Task.detached(priority: .userInitiated) {
            var bodyJson: [String: Any]? = nil
            if let hexes = classified.paletteHexes {
                bodyJson = ["colors": hexes]
            } else if let css = classified.gradientCSS {
                bodyJson = ["css": css]
            } else if let lang = classified.codeLang {
                bodyJson = ["lang": lang]
            }
            return lib.createVirtualAsset(
                kind: classified.kind,
                name: classified.name,
                bodyText: classified.bodyText,
                bodyJson: bodyJson,
                tags: cleanTags,
                folders: folders,
                url: validatedURL,
                journalDir: jdir
            )
        }.value
        appState.libraryWatcher?.markSelfWrite()

        let ok = FFIJSON.isSuccess(res)
        let createdId = ((res?["data"] as? [String: Any])?["id"] as? String)
            ?? (res?["id"] as? String)
        if ok && appState.libHandle === lib {
            let importedIds = createdId.map { [$0] } ?? []
            await appState.applyPostImportRefresh(lib: lib, importedIds: importedIds)
            if showToast {
                appState.showToast(
                    TroveL10n.f(
                        "sysops.clip.saved_fmt",
                        fallback: "已剪藏%@「%@」",
                        classified.kind.displayName,
                        classified.name
                    ),
                    severity: .success,
                    undoable: true
                )
            }
            return true
        }

        if showToast {
            let errMsg = res.flatMap { FFIJSON.nonEmptyStr($0, "message") }
                ?? TroveLibraryHandle.lastError()?.displayText
                ?? TroveL10n.t("virtual.toast.create_failed", fallback: "创建轻量资产失败")
            appState.showToast(errMsg, severity: .warning)
        }
        return false
    }

    /// Imports local files or folders into the active library (respecting Privacy Shield, writable guard,
    /// and In-Place directory isolation).
    @discardableResult
    static func importFileURLs(
        _ urls: [URL],
        in appState: AppState,
        targetFolderId: String? = nil
    ) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        let fm = FileManager.default
        let existing = urls.filter { $0.isFileURL && fm.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return false }
        guard appState.libHandle != nil else {
            appState.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return false
        }
        guard appState.guardWritableForLibraryMutation() else { return false }
        if let explicit = targetFolderId, !explicit.isEmpty, appState.isFolderHiddenInLockedVault(explicit) {
            appState.showLockedVaultBlockedToast()
            return false
        }

        let resolvedFolderId = resolveSafeTargetFolderId(explicitFolderId: targetFolderId, in: appState)
        appState.importExternalURLs(existing, targetFolderId: resolvedFolderId, preserveFolderStructure: true)
        return true
    }

    /// Captures a screenshot via macOS built-in `/usr/sbin/screencapture` (zero third-party deps)
    /// and imports it directly into the active library.
    @discardableResult
    static func captureScreenshot(
        mode: CaptureMode,
        in appState: AppState,
        targetFolderId: String? = nil
    ) async -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard appState.libHandle != nil else {
            appState.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return false
        }
        guard appState.guardWritableForLibraryMutation() else { return false }

        if mode == .clipboard {
            let res = await ClipboardService.paste(
                into: appState,
                targetFolderId: resolveSafeTargetFolderId(explicitFolderId: targetFolderId, in: appState),
                allowSelfDuplicate: false,
                showToast: true
            )
            return res.importedCount > 0
        }

        let stagingDir = TrovePaths.clipboardStagingDir()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let stagedURL = stagingDir.appendingPathComponent("Trove-Capture-\(stamp)-\(UUID().uuidString.prefix(6)).png")

        let captureArgs: [String] = {
            switch mode {
            case .selection: return ["-i", "-t", "png", stagedURL.path]
            case .window: return ["-i", "-W", "-t", "png", stagedURL.path]
            case .screen: return ["-x", "-t", "png", stagedURL.path]
            case .clipboard: return []
            }
        }()

        let exitStatus: Int32 = await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = captureArgs
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus
            } catch {
                return -1
            }
        }.value

        defer {
            try? FileManager.default.removeItem(at: stagedURL)
        }

        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard exitStatus == 0,
              FileManager.default.fileExists(atPath: stagedURL.path),
              let data = try? Data(contentsOf: stagedURL),
              !data.isEmpty
        else {
            // User cancelled interactive screencapture with Esc: return quietly without error toast.
            return false
        }

        guard appState.libHandle != nil, appState.guardWritableForLibraryMutation() else { return false }
        let safeFolderId = resolveSafeTargetFolderId(explicitFolderId: targetFolderId, in: appState)

        if appState.libraryKind == .inPlaceFolder {
            let result = await appState.writePastedDataIntoInPlace(
                data: data,
                ext: "png",
                source: .bitmapImage,
                targetFolderId: safeFolderId,
                sourceURL: nil,
                showToast: true
            )
            return result.importedCount > 0
        }

        let summary = await appState.importController.importURLs(
            [stagedURL],
            appState: appState,
            targetFolderId: safeFolderId,
            preserveFolderStructure: false,
            skipDuplicates: false,
            showToastOnComplete: true
        )
        return summary.imported > 0
    }

    // MARK: - Pure Text Classification Helper

    nonisolated static func classifyClippedText(
        _ trimmed: String,
        titleOverride: String? = nil
    ) -> ClassifiedTextClip {
        let explicitTitle = titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        func pickName(_ autoName: String) -> String {
            if let explicitTitle, !explicitTitle.isEmpty {
                return String(explicitTitle.prefix(80))
            }
            return autoName
        }

        // 1) Pure HEX color / palette
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|/"))
        let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        if !tokens.isEmpty && tokens.count <= 32 {
            let normalized = tokens.compactMap { normalizeHexColorToken($0) }
            if normalized.count == tokens.count {
                let uniqueHexes = normalized.reduce(into: [String]()) { acc, h in
                    if !acc.contains(h) { acc.append(h) }
                }
                let autoName = uniqueHexes.count == 1
                    ? uniqueHexes[0]
                    : TroveL10n.f("clipboard.paste.palette_name_fmt", fallback: "色板 (%lld 色)", uniqueHexes.count)
                return ClassifiedTextClip(
                    kind: .palette,
                    name: pickName(autoName),
                    bodyText: uniqueHexes.joined(separator: " "),
                    paletteHexes: uniqueHexes,
                    gradientCSS: nil,
                    codeLang: nil
                )
            }
        }

        // 2) CSS Gradient
        let lower = trimmed.lowercased()
        if (lower.hasPrefix("linear-gradient(") || lower.hasPrefix("radial-gradient(") || lower.hasPrefix("conic-gradient("))
            && lower.contains(")")
            && trimmed.count <= 1024
        {
            return ClassifiedTextClip(
                kind: .gradient,
                name: pickName(TroveL10n.t("clipboard.paste.gradient_name", fallback: "CSS 渐变")),
                bodyText: trimmed,
                paletteHexes: nil,
                gradientCSS: trimmed,
                codeLang: nil
            )
        }

        // 3) AI Prompt Template
        let hasTemplateVars = trimmed.contains("{{") && trimmed.contains("}}")
        let promptMarkers = [
            "--ar ", "--v ", "--style ", "--stylize", "--chaos ", "--no ", "--sref ", "--cref ",
            "negative prompt:", "(masterpiece", "best quality,", "ultra-detailed,", "photorealistic,",
        ]
        if hasTemplateVars || promptMarkers.contains(where: { lower.contains($0) }) {
            let autoName = firstLineTitle(
                trimmed,
                fallback: TroveL10n.t("clipboard.paste.prompt_name", fallback: "AI 提示词")
            )
            return ClassifiedTextClip(
                kind: .promptTemplate,
                name: pickName(autoName),
                bodyText: trimmed,
                paletteHexes: nil,
                gradientCSS: nil,
                codeLang: nil
            )
        }

        // 4) Fenced Code Block
        if trimmed.hasPrefix("```") {
            let lines = trimmed.components(separatedBy: .newlines)
            let fenceLang = lines.first.map {
                String($0.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            var bodyLines = Array(lines.dropFirst())
            if let last = bodyLines.last?.trimmingCharacters(in: .whitespaces), last == "```" {
                bodyLines.removeLast()
            }
            let unwrapped = bodyLines.joined(separator: "\n")
            let autoName = firstLineTitle(
                unwrapped,
                fallback: TroveL10n.t("clipboard.paste.code_name", fallback: "代码片段")
            )
            return ClassifiedTextClip(
                kind: .codeSnippet,
                name: pickName(autoName),
                bodyText: unwrapped.isEmpty ? trimmed : unwrapped,
                paletteHexes: nil,
                gradientCSS: nil,
                codeLang: (fenceLang?.isEmpty == false) ? fenceLang : nil
            )
        }

        // 5) Plain text / Markdown note
        let autoName = firstLineTitle(
            trimmed,
            fallback: TroveL10n.t("sysops.clip.note_default", fallback: "文本剪藏")
        )
        return ClassifiedTextClip(
            kind: .markdownNote,
            name: pickName(autoName),
            bodyText: trimmed,
            paletteHexes: nil,
            gradientCSS: nil,
            codeLang: nil
        )
    }

    private nonisolated static func normalizeHexColorToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        guard hex.count == 3 || hex.count == 6 else { return nil }
        guard hex.unicodeScalars.allSatisfy({
            ($0.value >= 48 && $0.value <= 57)
                || ($0.value >= 65 && $0.value <= 70)
                || ($0.value >= 97 && $0.value <= 102)
        }) else { return nil }
        if hex.count == 3 {
            return "#\(hex.map { "\($0)\($0)" }.joined().uppercased())"
        }
        return "#\(hex.uppercased())"
    }

    private nonisolated static func firstLineTitle(_ text: String, fallback: String) -> String {
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("```") { continue }
            while line.hasPrefix("#") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if !line.isEmpty {
                return line.count > 48 ? String(line.prefix(48)) + "…" : line
            }
        }
        return fallback
    }
}

// MARK: - macOS System Services Provider (`NSApp.servicesProvider`)

/// Exposes native macOS Services ("Collect to Trove" / "采集到 Trove") via `NSApp.servicesProvider`
/// for Finder files, web URLs, and selected text/Prompts (pure CLT, zero `.appex`, paired with
/// `Info.plist` `NSServices` declarations).
@MainActor
final class SystemServicesProvider: NSObject {
    static let shared = SystemServicesProvider()

    private var isInstalled: Bool = false

    private override init() {
        super.init()
    }

    func install(refreshDynamicServices: Bool = true) {
        guard !isInstalled else { return }
        isInstalled = true
        NSApp.servicesProvider = self
        if refreshDynamicServices {
            NSUpdateDynamicServices()
        }
        TroveDiagnostics.shared.log("Registered macOS System Services provider (NSApp.servicesProvider)", level: .info, category: .app)
    }

    // MARK: - NSServices Entry Points

    /// Unified Service entrypoint ("Collect to Trove" / "采集到 Trove"): accepts local files,
    /// remote `http(s)` URLs, images/PDF/SVG, or plain text / AI Prompts.
    @objc(collectToTrove:userData:error:)
    func collectToTrove(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let active = validateServicePreconditions(error: error) else { return }

        // 1) Local file URLs
        let fileURLs = Self.extractFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            TroveSystemIngestActions.focusMainWindow(for: active)
            _ = TroveSystemIngestActions.importFileURLs(fileURLs, in: active)
            return
        }

        // 2) Remote HTTP(S) URL
        if let remoteURL = Self.extractRemoteHTTPURL(from: pasteboard) {
            TroveSystemIngestActions.focusMainWindow(for: active)
            Task { @MainActor in
                _ = await TroveSystemIngestActions.collectRemoteURL(remoteURL.absoluteString, in: active)
            }
            return
        }

        // 3) Direct image / SVG / PDF binary pasteboard payload
        if Self.hasBinaryMediaPayload(in: pasteboard) {
            TroveSystemIngestActions.focusMainWindow(for: active)
            Task { @MainActor in
                _ = await ClipboardService.paste(into: active, pasteboard: pasteboard, showToast: true)
            }
            return
        }

        // 4) Plain text / AI Prompt / Code / Color Swatch
        if let text = Self.extractPlainText(from: pasteboard) {
            TroveSystemIngestActions.focusMainWindow(for: active)
            Task { @MainActor in
                _ = await TroveSystemIngestActions.clipText(text, in: active)
            }
            return
        }

        error.pointee = TroveL10n.t(
            "sysops.service.unsupported_payload",
            fallback: "所选内容不包含可采集到 Trove 的文件、链接、图像或文本"
        ) as NSString
    }

    /// Dedicated macOS Service for Finder file/folder selection.
    @objc(collectFilesToTrove:userData:error:)
    func collectFilesToTrove(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let active = validateServicePreconditions(error: error) else { return }
        let fileURLs = Self.extractFileURLs(from: pasteboard)
        guard !fileURLs.isEmpty else {
            error.pointee = TroveL10n.t(
                "sysops.service.no_files",
                fallback: "未检测到有效的本地文件或文件夹"
            ) as NSString
            return
        }
        TroveSystemIngestActions.focusMainWindow(for: active)
        _ = TroveSystemIngestActions.importFileURLs(fileURLs, in: active)
    }

    /// Dedicated macOS Service for web / media URLs.
    @objc(collectURLToTrove:userData:error:)
    func collectURLToTrove(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let active = validateServicePreconditions(error: error) else { return }
        guard let remoteURL = Self.extractRemoteHTTPURL(from: pasteboard) else {
            error.pointee = TroveL10n.t(
                "sysops.collect.invalid_url",
                fallback: "仅支持采集有效的 http:// 或 https:// 链接"
            ) as NSString
            return
        }
        TroveSystemIngestActions.focusMainWindow(for: active)
        Task { @MainActor in
            _ = await TroveSystemIngestActions.collectRemoteURL(remoteURL.absoluteString, in: active)
        }
    }

    /// Dedicated macOS Service for selected text / AI Prompts / code snippets.
    @objc(clipTextToTrove:userData:error:)
    func clipTextToTrove(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let active = validateServicePreconditions(error: error) else { return }
        guard let text = Self.extractPlainText(from: pasteboard) else {
            error.pointee = TroveL10n.t(
                "sysops.clip.empty",
                fallback: "剪藏文本为空"
            ) as NSString
            return
        }
        TroveSystemIngestActions.focusMainWindow(for: active)
        Task { @MainActor in
            _ = await TroveSystemIngestActions.clipText(text, in: active)
        }
    }

    // MARK: - Guardrails & Pasteboard Extraction

    private func validateServicePreconditions(
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) -> AppState? {
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            error.pointee = TroveL10n.t(
                "sysops.service.privacy_shield_active",
                fallback: "Trove 隐私保护遮罩已开启，请先解除遮罩后再执行采集"
            ) as NSString
            return nil
        }
        let active = WorkspaceWindowManager.shared.activeAppState
        guard active.libHandle != nil else {
            TroveSystemIngestActions.focusMainWindow(for: active)
            let msg = TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库")
            active.showToast(msg, severity: .warning)
            error.pointee = msg as NSString
            return nil
        }
        guard active.isWritable else {
            let reason = active.readOnlyReasonMessage
            TroveSystemIngestActions.focusMainWindow(for: active)
            active.showToast(reason, severity: .warning)
            error.pointee = reason as NSString
            return nil
        }
        return active
    }

    static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        if let objs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for u in objs where u.isFileURL {
                let std = u.standardizedFileURL
                if seen.insert(std.path).inserted {
                    out.append(std)
                }
            }
        }
        if out.isEmpty, let items = pasteboard.pasteboardItems {
            for item in items {
                if let raw = item.string(forType: .fileURL),
                   let url = URL(string: raw)?.standardizedFileURL,
                   url.isFileURL,
                   seen.insert(url.path).inserted
                {
                    out.append(url)
                }
            }
        }
        return out
    }

    static func extractRemoteHTTPURL(from pasteboard: NSPasteboard) -> URL? {
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let raw = item.string(forType: .URL),
                   let url = TroveSystemIngestActions.validatedRemoteHTTPURL(from: raw)
                {
                    return url
                }
            }
        }
        if let raw = pasteboard.string(forType: .URL),
           let url = TroveSystemIngestActions.validatedRemoteHTTPURL(from: raw)
        {
            return url
        }
        if let str = pasteboard.string(forType: .string),
           let url = TroveSystemIngestActions.validatedRemoteHTTPURL(from: str)
        {
            return url
        }
        return nil
    }

    static func extractPlainText(from pasteboard: NSPasteboard) -> String? {
        guard let raw = pasteboard.string(forType: .string) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func hasBinaryMediaPayload(in pasteboard: NSPasteboard) -> Bool {
        let types = Set(pasteboard.types ?? [])
        let mediaTypes: [NSPasteboard.PasteboardType] = [
            .png, .tiff, .pdf,
            ClipboardService.svgType,
            ClipboardService.jpegType,
            ClipboardService.webpType,
            ClipboardService.heicType,
            ClipboardService.gifType,
        ]
        return mediaTypes.contains(where: { types.contains($0) })
    }
}
