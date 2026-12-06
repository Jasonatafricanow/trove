import Combine
import CoreText
import Darwin
import Foundation

/// Distinguishes inactive, Trove session-activated, and externally system-installed fonts.
enum FontActivationState: Equatable, Sendable {
    case inactive
    case sessionActive
    case systemInstalled
}

/// Errors raised during session-scoped CoreText font activation.
enum FontActivationError: LocalizedError, Equatable, Sendable {
    case emptyAssetId
    case noValidFontFiles
    case cloudOnlyFontFiles(Int)
    case unsupportedFormat(String)
    case alreadyInstalledInSystem
    case registrationFailed(path: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .emptyAssetId:
            return TroveL10n.t("font.activation.err.empty_asset_id", fallback: "字体资产标识为空，无法激活")
        case .noValidFontFiles:
            return TroveL10n.t("font.activation.err.no_valid_files", fallback: "未找到可激活的本地字体文件")
        case .cloudOnlyFontFiles(let count):
            return count > 1
                ? "有 \(count) 个字体文件仅存于 iCloud 云端，请先下载原文件到本地后再激活"
                : "该字体文件仅存于 iCloud 云端，请先下载原文件到本地后再激活"
        case .unsupportedFormat(let ext):
            return TroveL10n.f(
                "font.activation.err.unsupported_format",
                fallback: "当前格式（.%@）不支持 macOS 系统会话激活（仅支持 TTF/OTF/TTC/OTC/DFONT）",
                ext
            )
        case .alreadyInstalledInSystem:
            return TroveL10n.t(
                "font.activation.err.already_system_installed",
                fallback: "该字体已在 macOS 系统中安装，可直接于外部应用使用"
            )
        case let .registrationFailed(path, detail):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return TroveL10n.f(
                "font.activation.err.registration_failed",
                fallback: "激活字体「%@」失败：%@",
                name,
                detail
            )
        }
    }
}

/// Persistent session ledger written to `<STATE_DIR>/activated_fonts.json` so fonts registered in
/// `CTFontManagerScope.session` before a force-quit or crash are cleanly unregistered on next launch.
struct FontActivationLedgerEntry: Codable, Equatable, Sendable {
    let assetId: String
    let paths: [String]
    let activatedAtMs: Int64
}

struct FontActivationLedger: Codable, Equatable, Sendable {
    var version: Int = 1
    var pid: Int32
    var updatedAtMs: Int64
    var entries: [FontActivationLedgerEntry]
    /// Process start timestamp in epoch seconds (`proc_bsdinfo.pbi_start_tvsec`) guarding against PID reuse.
    var pidStartTimeSec: UInt64? = nil

    init(
        version: Int = 1,
        pid: Int32,
        updatedAtMs: Int64,
        entries: [FontActivationLedgerEntry],
        pidStartTimeSec: UInt64? = nil
    ) {
        self.version = version
        self.pid = pid
        self.updatedAtMs = updatedAtMs
        self.entries = entries
        self.pidStartTimeSec = pidStartTimeSec
    }
}

/// Zero-copy temporary macOS font activation service backed by `CTFontManagerRegisterFontsForURL(_:scope:.session)`.
///
/// - Never copies or symlinks files into `~/Library/Fonts` or user In-Place directories.
/// - Makes activated fonts immediately visible to external design apps (Figma, Photoshop, Sketch, Affinity, etc.).
/// - Reference-counts shared URLs across assets and never unregisters fonts already owned by the OS / Font Book.
/// - Maintains `<STATE_DIR>/activated_fonts.json` (honoring `TROVE_STATE_DIR`) for crash-recovery cleanup.
@MainActor
final class FontActivationService: ObservableObject {
    static let shared = FontActivationService()

    /// Font extensions natively supported by `CTFontManagerRegisterFontsForURL(_:scope:.session)`.
    nonisolated static let activatableExtensions: Set<String> = [
        "ttf", "otf", "ttc", "otc", "dfont",
    ]

    @Published private(set) var activatedAssetIds: Set<String> = []
    @Published private(set) var systemInstalledAssetIds: Set<String> = []
    @Published private(set) var activatedFontCount: Int = 0

    private struct AssetRecord {
        let paths: [String]
        let activatedAtMs: Int64
    }

    private struct URLOwnership {
        var refCount: Int
        /// True only when Trove itself performed the CoreText `.session` registration;
        /// false if the URL was already registered externally (e.g. Font Book) so we never unregister user fonts.
        var ownedByTrove: Bool
    }

    private var recordsByAssetId: [String: AssetRecord] = [:]
    private var ownershipByPath: [String: URLOwnership] = [:]
    private let stateRootProvider: @Sendable () -> URL

    init(stateRootProvider: @escaping @Sendable () -> URL = { TrovePaths.stateRoot() }) {
        self.stateRootProvider = stateRootProvider
    }

    nonisolated static func isActivatableExtension(_ ext: String) -> Bool {
        let norm = ext.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return activatableExtensions.contains(norm)
    }

    nonisolated static func ledgerFileURL(stateRoot: URL = TrovePaths.stateRoot()) -> URL {
        TrovePaths.ensureDirectory(stateRoot).appendingPathComponent("activated_fonts.json")
    }

    func ledgerFileURL() -> URL {
        Self.ledgerFileURL(stateRoot: stateRootProvider())
    }

    func isActivated(assetId: String) -> Bool {
        activatedAssetIds.contains(assetId)
    }

    func isSystemInstalled(assetId: String) -> Bool {
        systemInstalledAssetIds.contains(assetId)
    }

    /// Resolves whether an asset is currently Trove session-active, already installed in macOS, or inactive.
    /// Does not mutate CoreText registration state.
    func activationState(assetId: String, fontURLs: [URL] = []) -> FontActivationState {
        let cleanId = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanId.isEmpty {
            if activatedAssetIds.contains(cleanId) {
                return .sessionActive
            }
            if systemInstalledAssetIds.contains(cleanId) {
                return .systemInstalled
            }
        }
        let activatable = fontURLs.filter { url in
            Self.isActivatableExtension(url.pathExtension)
                && !ICloudPlatformService.isDataless(path: url.standardizedFileURL.path)
        }
        if !activatable.isEmpty {
            let allExternallyRegistered = activatable.allSatisfy { url in
                let stdPath = url.standardizedFileURL.path
                if ownershipByPath[stdPath]?.ownedByTrove == true {
                    return false
                }
                let scope = CTFontManagerGetScopeForURL(url.standardizedFileURL as CFURL)
                return scope == .user || scope == .persistent
            }
            if allExternallyRegistered {
                return .systemInstalled
            }
        }
        return .inactive
    }

    func activatedURLs(forAssetId assetId: String) -> [URL] {
        guard let rec = recordsByAssetId[assetId] else { return [] }
        return rec.paths.map { URL(fileURLWithPath: $0) }
    }

    /// Temporarily activates one or more font files (single font or entire font family) in `.session` scope
    /// with zero disk copies. Returns the count of Trove-session-activated font files on success.
    /// Fails cleanly with `FontActivationError.alreadyInstalledInSystem` if every candidate font is already
    /// installed externally in macOS (so UI never displays a misleading deactivate toggle / "0 files").
    @discardableResult
    func activate(fontURLs: [URL], assetId: String) -> Result<Int, Error> {
        let cleanId = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else {
            return .failure(FontActivationError.emptyAssetId)
        }
        guard !fontURLs.isEmpty else {
            return .failure(FontActivationError.noValidFontFiles)
        }

        // If already active for this asset, return existing Trove-owned count idempotently.
        if let existing = recordsByAssetId[cleanId], !existing.paths.isEmpty {
            return .success(existing.paths.count)
        }

        let fm = FileManager.default
        var seenPaths = Set<String>()
        var candidateURLs: [URL] = []
        var firstUnsupportedExt: String? = nil
        var datalessCount = 0

        for rawURL in fontURLs {
            let stdURL = rawURL.standardizedFileURL
            let path = stdURL.path
            guard !path.isEmpty, seenPaths.insert(path).inserted else { continue }
            // Never trigger synchronous @MainActor iCloud downloads inside CTFontManagerRegisterFontsForURL.
            if ICloudPlatformService.isDataless(path: path) {
                datalessCount += 1
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let ext = stdURL.pathExtension.lowercased()
            if !Self.activatableExtensions.contains(ext) {
                if firstUnsupportedExt == nil && !ext.isEmpty {
                    firstUnsupportedExt = ext
                }
                continue
            }
            candidateURLs.append(stdURL)
        }

        if candidateURLs.isEmpty {
            if datalessCount > 0 {
                return .failure(FontActivationError.cloudOnlyFontFiles(datalessCount))
            }
            if let badExt = firstUnsupportedExt {
                return .failure(FontActivationError.unsupportedFormat(badExt))
            }
            return .failure(FontActivationError.noValidFontFiles)
        }

        var troveOwnedPaths: [String] = []
        var alreadySystemCount = 0
        var firstRegError: Error? = nil

        for url in candidateURLs {
            let path = url.path
            if ICloudPlatformService.isDataless(path: path) {
                datalessCount += 1
                continue
            }
            if var existingOwner = ownershipByPath[path] {
                if existingOwner.ownedByTrove {
                    existingOwner.refCount += 1
                    ownershipByPath[path] = existingOwner
                    troveOwnedPaths.append(path)
                } else {
                    alreadySystemCount += 1
                }
                continue
            }

            let existingScope = CTFontManagerGetScopeForURL(url as CFURL)
            if existingScope == .user || existingScope == .persistent {
                alreadySystemCount += 1
                continue
            }

            var cfErr: Unmanaged<CFError>?
            let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .session, &cfErr)
            if ok {
                ownershipByPath[path] = URLOwnership(refCount: 1, ownedByTrove: true)
                troveOwnedPaths.append(path)
            } else {
                let err = cfErr?.takeRetainedValue()
                let errCode = err.map { CFErrorGetCode($0) } ?? -1
                if errCode == CTFontManagerError.alreadyRegistered.rawValue
                    || errCode == CTFontManagerError.duplicatedName.rawValue
                {
                    // Already registered externally (same URL or duplicate PostScript name in Font Book/OS):
                    // do NOT take unregister ownership so we never unregister user/system fonts.
                    alreadySystemCount += 1
                } else {
                    let detail = err.map { CFErrorCopyDescription($0) as String } ?? "CoreText registration error (\(errCode))"
                    if firstRegError == nil {
                        firstRegError = FontActivationError.registrationFailed(path: path, detail: detail)
                    }
                }
            }
        }

        guard !troveOwnedPaths.isEmpty else {
            if alreadySystemCount > 0 {
                systemInstalledAssetIds.insert(cleanId)
                return .failure(FontActivationError.alreadyInstalledInSystem)
            }
            if datalessCount > 0 {
                return .failure(FontActivationError.cloudOnlyFontFiles(datalessCount))
            }
            return .failure(firstRegError ?? FontActivationError.noValidFontFiles)
        }

        systemInstalledAssetIds.remove(cleanId)
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        recordsByAssetId[cleanId] = AssetRecord(paths: troveOwnedPaths, activatedAtMs: nowMs)
        syncPublishedState()
        persistLedger()
        return .success(troveOwnedPaths.count)
    }

    /// Deactivates a previously activated font asset (or font family), unregistering every Trove-owned URL
    /// whose Trove reference count drops to zero. Returns the count of CoreText-unregistered URLs.
    @discardableResult
    func deactivate(assetId: String) -> Int {
        guard let record = recordsByAssetId.removeValue(forKey: assetId) else {
            return 0
        }

        var unregisteredCount = 0
        for path in record.paths {
            guard var owner = ownershipByPath[path] else { continue }
            owner.refCount -= 1
            if owner.refCount <= 0 {
                ownershipByPath.removeValue(forKey: path)
                if owner.ownedByTrove {
                    let url = URL(fileURLWithPath: path)
                    var cfErr: Unmanaged<CFError>?
                    if CTFontManagerUnregisterFontsForURL(url as CFURL, .session, &cfErr) {
                        unregisteredCount += 1
                    } else {
                        _ = cfErr?.takeRetainedValue()
                    }
                }
            } else {
                ownershipByPath[path] = owner
            }
        }

        syncPublishedState()
        persistLedger()
        return unregisteredCount
    }

    /// Deactivates all Trove-owned `.session` fonts immediately and deletes `<STATE_DIR>/activated_fonts.json`.
    /// Returns the number of font URLs unregistered from CoreText. Safe to call multiple times (idempotent).
    @discardableResult
    func deactivateAllSessionFonts() -> Int {
        var unregisteredCount = 0
        for (path, owner) in ownershipByPath where owner.ownedByTrove {
            let url = URL(fileURLWithPath: path)
            var cfErr: Unmanaged<CFError>?
            if CTFontManagerUnregisterFontsForURL(url as CFURL, .session, &cfErr) {
                unregisteredCount += 1
            } else {
                _ = cfErr?.takeRetainedValue()
            }
        }
        recordsByAssetId.removeAll()
        ownershipByPath.removeAll()
        systemInstalledAssetIds.removeAll()
        syncPublishedState()
        removeLedgerFile()
        return unregisteredCount
    }

    /// Unregisters every Trove-owned `.session` font immediately on app termination and deletes
    /// `<STATE_DIR>/activated_fonts.json`. Safe to call multiple times (idempotent).
    @discardableResult
    func unregisterAllOnTerminate() -> Int {
        deactivateAllSessionFonts()
    }

    /// Inspects `<STATE_DIR>/activated_fonts.json` on startup and unregisters any fonts left behind
    /// by a previous crashed or force-killed Trove session, then removes the stale ledger file.
    /// Uses `pid` + `pbi_start_tvsec` to avoid PID-reuse false positives across reboots or PID wraparound.
    /// Returns the number of stale font URLs attempted/unregistered.
    @discardableResult
    func reconcileStaleSessionOnLaunch(forceCleanup: Bool = false) -> Int {
        let file = ledgerFileURL()
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file)
        else { return 0 }

        guard let ledger = try? JSONDecoder().decode(FontActivationLedger.self, from: data) else {
            // Corrupt ledger: remove so it never blocks subsequent sessions.
            try? fm.removeItem(at: file)
            return 0
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        if !forceCleanup {
            if ledger.pid == currentPid {
                if let recordedStart = ledger.pidStartTimeSec,
                   let currentStart = Self.processStartTimeSec(pid: currentPid),
                   recordedStart != currentStart
                {
                    // Same PID was reused after reboot/wraparound; proceed to reconcile stale entries.
                } else {
                    return 0
                }
            } else if ledger.pid > 0
                && Self.isSameProcessAlive(pid: ledger.pid, expectedStartTimeSec: ledger.pidStartTimeSec)
            {
                return 0
            }
        }

        var seen = Set<String>()
        var cleaned = 0
        for entry in ledger.entries {
            for path in entry.paths where !path.isEmpty && seen.insert(path).inserted {
                // Skip anything actively owned by the current in-memory session.
                if ownershipByPath[path] != nil { continue }
                let url = URL(fileURLWithPath: path)
                var cfErr: Unmanaged<CFError>?
                _ = CTFontManagerUnregisterFontsForURL(url as CFURL, .session, &cfErr)
                _ = cfErr?.takeRetainedValue()
                cleaned += 1
            }
        }

        if recordsByAssetId.isEmpty {
            removeLedgerFile()
        } else {
            persistLedger()
        }
        return cleaned
    }

    // MARK: - Private Helpers

    private func syncPublishedState() {
        activatedAssetIds = Set(recordsByAssetId.keys)
        activatedFontCount = ownershipByPath.values.filter(\.ownedByTrove).count
    }

    private func persistLedger() {
        let entries: [FontActivationLedgerEntry] = recordsByAssetId
            .keys
            .sorted()
            .compactMap { assetId -> FontActivationLedgerEntry? in
                guard let rec = recordsByAssetId[assetId] else { return nil }
                // Only record Trove-owned URLs so crash recovery never unregisters system/Font Book fonts.
                let ownedPaths = rec.paths.filter { ownershipByPath[$0]?.ownedByTrove == true }
                guard !ownedPaths.isEmpty else { return nil }
                return FontActivationLedgerEntry(
                    assetId: assetId,
                    paths: ownedPaths,
                    activatedAtMs: rec.activatedAtMs
                )
            }

        if entries.isEmpty {
            removeLedgerFile()
            return
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        let ledger = FontActivationLedger(
            version: 1,
            pid: currentPid,
            updatedAtMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
            entries: entries,
            pidStartTimeSec: Self.processStartTimeSec(pid: currentPid)
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(ledger) else { return }
        let file = ledgerFileURL()
        try? data.write(to: file, options: .atomic)
    }

    private func removeLedgerFile() {
        let file = ledgerFileURL()
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private nonisolated static func processStartTimeSec(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard bytes == expectedSize else { return nil }
        return info.pbi_start_tvsec
    }

    private nonisolated static func isSameProcessAlive(pid: Int32, expectedStartTimeSec: UInt64?) -> Bool {
        guard isProcessAlive(pid) else { return false }
        guard let expectedStart = expectedStartTimeSec else {
            // Backward compatibility with v1 ledgers written without `pidStartTimeSec`.
            return true
        }
        guard let actualStart = processStartTimeSec(pid: pid) else {
            // If `proc_pidinfo` fails (e.g., EPERM on another UID's system daemon), this PID is not our previous Trove session.
            return false
        }
        return actualStart == expectedStart
    }

    private nonisolated static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}
