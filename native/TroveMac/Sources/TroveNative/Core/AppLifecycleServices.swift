import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import ServiceManagement

// MARK: - 1. Launch at Login (`SMAppService.mainApp`)

/// Manages macOS Launch at Login via Apple's native `SMAppService.mainApp` (macOS 15+, zero third-party deps).
/// Safely tolerates unbundled CLI/verify execution and ad-hoc signing errors without crashing.
@MainActor
final class TroveLaunchAtLoginManager: ObservableObject {
    static let shared = TroveLaunchAtLoginManager()

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var lastErrorMessage: String? = nil

    var isBundleSupported: Bool {
        #if TROVE_VERIFY
        return false
        #else
        return Bundle.main.bundleURL.pathExtension.lowercased() == "app"
        #endif
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    var statusDescription: String {
        guard isBundleSupported else {
            return TroveL10n.t(
                "login.status.unbundled",
                fallback: "仅在作为 macOS 应用程序包（.app）运行时支持系统登录项管理"
            )
        }
        switch status {
        case .enabled:
            return TroveL10n.t(
                "login.status.enabled",
                fallback: "已开启，登录 macOS 时将自动启动 Trove"
            )
        case .requiresApproval:
            return TroveL10n.t(
                "login.status.requires_approval",
                fallback: "需要在「系统设置 → 通用 → 登录项与扩展」中允许 Trove"
            )
        case .notRegistered:
            return TroveL10n.t(
                "login.status.disabled",
                fallback: "登录 macOS 时不自动启动"
            )
        case .notFound:
            return TroveL10n.t(
                "login.status.not_found",
                fallback: "未找到应用登录项，建议将 Trove 移入「应用程序」文件夹后重试"
            )
        @unknown default:
            return TroveL10n.t(
                "login.status.disabled",
                fallback: "登录 macOS 时不自动启动"
            )
        }
    }

    private init() {
        refreshStatus()
    }

    func refreshStatus() {
        guard isBundleSupported else {
            status = .notFound
            return
        }
        let current = SMAppService.mainApp.status
        status = current
        if current == .enabled || current == .notRegistered {
            lastErrorMessage = nil
        }
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard isBundleSupported else {
            status = .notFound
            lastErrorMessage = TroveL10n.t(
                "login.error.unbundled",
                fallback: "当前为非应用包运行环境，无法修改系统登录项"
            )
            return false
        }

        lastErrorMessage = nil
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                let current = SMAppService.mainApp.status
                if current == .enabled || current == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            let updated = SMAppService.mainApp.status
            status = updated
            if enabled {
                return updated == .enabled || updated == .requiresApproval
            }
            return updated != .enabled
        } catch {
            status = SMAppService.mainApp.status
            let detail = error.localizedDescription
            lastErrorMessage = enabled
                ? TroveL10n.f(
                    "login.error.enable_failed",
                    fallback: "开启登录启动失败：%@（请将 Trove 移入「应用程序」目录，或在系统登录项中手动允许）",
                    detail
                )
                : TroveL10n.f(
                    "login.error.disable_failed",
                    fallback: "关闭登录启动失败：%@",
                    detail
                )
            TroveDiagnostics.shared.log(
                "SMAppService.mainApp setEnabled(\(enabled)) failed: \(detail)",
                level: .warning,
                category: .app
            )
            return false
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

// MARK: - 2. Zero-Dependency `appcast.json` Software Update Checker

struct TroveAppcastRelease: Equatable, Sendable {
    let version: String
    let url: URL?
    let releaseNotesUrl: URL?
    let pubDate: String?
    let sha256: String?
    let minimumSystemVersion: String?
    let arch: String?
    let signature: String?
    let signatureAlgorithm: String?
}

enum TroveUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(TroveAppcastRelease)
    case downloading(release: TroveAppcastRelease, progress: Double, receivedBytes: Int64, expectedBytes: Int64)
    case verifying(release: TroveAppcastRelease, stage: String)
    case readyToInstall(release: TroveAppcastRelease, stagedAppURL: URL, stagingDir: URL)
    case installing(release: TroveAppcastRelease)
    case failed(String)
}

/// Streaming `URLSessionDownloadDelegate` for zero-Sparkle in-app updates with throttled progress reporting.
private final class TroveUpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var lastProgressEmit: CFAbsoluteTime = 0
    private let destinationTempDir: URL
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void

    init(
        destinationTempDir: URL,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) {
        self.destinationTempDir = destinationTempDir
        self.onProgress = onProgress
        super.init()
    }

    func setContinuation(_ cont: CheckedContinuation<URL, Error>) {
        lock.withLock { continuation = cont }
    }

    private func finish(with result: Result<URL, Error>) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let shouldEmit: Bool = lock.withLock {
            if now - lastProgressEmit >= 0.08 || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite) {
                lastProgressEmit = now
                return true
            }
            return false
        }
        guard shouldEmit else { return }
        let frac: Double = totalBytesExpectedToWrite > 0
            ? min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            : 0.0
        onProgress(frac, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(NSError(
                domain: "TroveUpdateChecker",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )))
            return
        }
        let suggested = downloadTask.response?.suggestedFilename
            ?? downloadTask.originalRequest?.url?.lastPathComponent
            ?? "Trove-Update.dmg"
        let safeName = URL(fileURLWithPath: suggested).lastPathComponent
        let targetURL = destinationTempDir.appendingPathComponent(safeName.isEmpty ? "Trove-Update.dmg" : safeName)
        do {
            try FileManager.default.createDirectory(at: destinationTempDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: targetURL.path) {
                try FileManager.default.removeItem(at: targetURL)
            }
            try FileManager.default.moveItem(at: location, to: targetURL)
            finish(with: .success(targetURL))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }
}

/// Pure `URLSession` + `Security` + `CryptoKit` + Foundation software update engine consuming Trove's
/// Appcast v2 `appcast.json` generated by `tools/release_mac_dmg.sh` (zero third-party Sparkle dependency).
/// Supports periodic silent background checks, streaming download with progress, strict SHA-256 verification,
/// DMG/ZIP mount & unpack, `codesign --verify --deep --strict` + Team ID check, and safe atomic swap + relaunch.
@MainActor
final class TroveUpdateChecker: ObservableObject {
    static let shared = TroveUpdateChecker()

    static let checkIntervalHourOptions: [Int] = [6, 24, 168]

    private static let lastCheckedDefaultsKey = "trove.v08.lastUpdateCheckAt"
    private static let autoCheckDefaultsKey = "trove.v095.updateAutoCheckEnabled"
    private static let checkIntervalDefaultsKey = "trove.v095.updateCheckIntervalHours"
    private static let skippedVersionDefaultsKey = "trove.v095.updateSkippedVersion"

    @Published private(set) var state: TroveUpdateState = .idle
    @Published private(set) var lastCheckedAt: Date? = nil
    @Published var autoCheckEnabled: Bool {
        didSet {
            guard autoCheckEnabled != oldValue else { return }
            UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckDefaultsKey)
            if autoCheckEnabled {
                startBackgroundScheduleIfEnabled()
            } else {
                stopBackgroundSchedule()
            }
        }
    }
    @Published var checkIntervalHours: Int {
        didSet {
            let clamped = Self.checkIntervalHourOptions.contains(checkIntervalHours) ? checkIntervalHours : 24
            if clamped != checkIntervalHours {
                checkIntervalHours = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.checkIntervalDefaultsKey)
            if autoCheckEnabled && backgroundScheduleTask != nil {
                stopBackgroundSchedule()
                startBackgroundScheduleIfEnabled()
            }
        }
    }
    @Published var skippedVersion: String? {
        didSet {
            if let v = skippedVersion, !v.isEmpty {
                UserDefaults.standard.set(v, forKey: Self.skippedVersionDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.skippedVersionDefaultsKey)
            }
        }
    }

    private var backgroundScheduleTask: Task<Void, Never>? = nil
    private var activeDownloadTask: Task<Void, Never>? = nil
    private var activeDownloadSession: URLSession? = nil
    private var activeDownloadURLTask: URLSessionDownloadTask? = nil

    private struct AppcastDocument: Decodable {
        struct Latest: Decodable {
            let version: String
            let url: String?
            let releaseNotesUrl: String?
            let pubDate: String?
            let sha256: String?
            let minimumSystemVersion: String?
            let arch: String?
            let signature: String?
            let signatureAlgorithm: String?
            let dryRun: Bool?
        }
        let schemaVersion: Int?
        let latest: Latest
    }

    private init() {
        let ud = UserDefaults.standard
        let ts = ud.double(forKey: Self.lastCheckedDefaultsKey)
        if ts > 0 {
            lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
        if ud.object(forKey: Self.autoCheckDefaultsKey) != nil {
            self.autoCheckEnabled = ud.bool(forKey: Self.autoCheckDefaultsKey)
        } else {
            self.autoCheckEnabled = true
        }
        let savedHours = ud.integer(forKey: Self.checkIntervalDefaultsKey)
        self.checkIntervalHours = Self.checkIntervalHourOptions.contains(savedHours) ? savedHours : 24
        self.skippedVersion = ud.string(forKey: Self.skippedVersionDefaultsKey)
    }

    static func checkIntervalLabel(for hours: Int) -> String {
        switch hours {
        case 6: return TroveL10n.t("update.interval.6h", fallback: "每 6 小时")
        case 168: return TroveL10n.t("update.interval.weekly", fallback: "每周")
        default: return TroveL10n.t("update.interval.daily", fallback: "每天")
        }
    }

    /// Returns a validated HTTPS (or local loopback test) appcast feed URL ONLY when explicitly
    /// configured via `TROVE_APPCAST_URL`, `Info.plist` (`TroveAppcastURL`), or UserDefaults.
    /// Never points to a non-existent placeholder repository URL.
    nonisolated static var configuredAppcastURL: URL? {
        let infoPlistURL = Bundle.main.object(forInfoDictionaryKey: "TroveAppcastURL") as? String
        let candidates: [String?] = [
            ProcessInfo.processInfo.environment["TROVE_APPCAST_URL"],
            infoPlistURL,
            UserDefaults.standard.string(forKey: "trove.appcastURL"),
            UserDefaults.standard.string(forKey: "TROVE_APPCAST_URL"),
        ]
        for raw in candidates {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  Self.isAllowedAppcastURL(url)
            else { continue }
            return url
        }
        return nil
    }

    nonisolated static var configuredPublicKeyPEM: String? {
        let infoPlistKey = Bundle.main.object(forInfoDictionaryKey: "TroveUpdatePublicKey") as? String
        let candidates: [String?] = [
            ProcessInfo.processInfo.environment["TROVE_UPDATE_PUBKEY"],
            infoPlistKey,
            UserDefaults.standard.string(forKey: "trove.updatePublicKey"),
        ]
        for raw in candidates {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                continue
            }
            // Allow either inline PEM or a local path to a PEM file.
            if trimmed.contains("BEGIN PUBLIC KEY") || trimmed.contains("BEGIN RSA PUBLIC KEY") {
                return trimmed
            }
            if FileManager.default.fileExists(atPath: trimmed),
               let text = try? String(contentsOfFile: trimmed, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    nonisolated static var isUpdateFeedConfigured: Bool {
        configuredAppcastURL != nil
    }

    var currentVersion: String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "0.8.5"
    }

    var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    var availableRelease: TroveAppcastRelease? {
        switch state {
        case .updateAvailable(let rel),
             .downloading(let rel, _, _, _),
             .verifying(let rel, _),
             .readyToInstall(let rel, _, _),
             .installing(let rel):
            return rel
        default:
            return nil
        }
    }

    var canInstallInApp: Bool {
        guard let rel = availableRelease,
              let url = rel.url,
              Self.isAllowedExternalBrowserURL(url),
              let sha = rel.sha256,
              Self.isValidSHA256Hex(sha)
        else { return false }
        return true
    }

    var effectiveAppcastURL: URL? {
        Self.configuredAppcastURL
    }

    var statusSummaryText: String {
        switch state {
        case .idle:
            if let lastCheckedAt {
                return TroveL10n.f(
                    "update.status.last_checked",
                    fallback: "当前版本 v%@ · 上次检查：%@",
                    currentVersion,
                    Self.formatTimestamp(lastCheckedAt)
                )
            }
            return TroveL10n.f(
                "update.status.current_version",
                fallback: "当前版本 v%@",
                currentVersion
            )
        case .checking:
            return TroveL10n.t("update.status.checking", fallback: "正在检查更新…")
        case .upToDate(let ver):
            if let lastCheckedAt {
                return TroveL10n.f(
                    "update.status.up_to_date_time",
                    fallback: "已是最新版本（v%@ · 检查于 %@）",
                    ver,
                    Self.formatTimestamp(lastCheckedAt)
                )
            }
            return TroveL10n.f("update.status.up_to_date", fallback: "已是最新版本（v%@）", ver)
        case .updateAvailable(let rel):
            return TroveL10n.f(
                "update.status.available",
                fallback: "发现新版本 v%@（当前 v%@）",
                rel.version,
                currentVersion
            )
        case .downloading(let rel, let progress, let received, let expected):
            let pct = Int((progress * 100.0).rounded())
            if expected > 0 {
                return TroveL10n.f(
                    "update.status.downloading_bytes",
                    fallback: "正在下载 v%@… %d%%（%@ / %@）",
                    rel.version,
                    pct,
                    TroveFormat.formatStorageBytes(received),
                    TroveFormat.formatStorageBytes(expected)
                )
            }
            return TroveL10n.f("update.status.downloading_pct", fallback: "正在下载 v%@… %d%%", rel.version, pct)
        case .verifying(let rel, let stage):
            return TroveL10n.f("update.status.verifying_fmt", fallback: "正在校验 v%@（%@）…", rel.version, stage)
        case .readyToInstall(let rel, _, _):
            return TroveL10n.f("update.status.ready_install", fallback: "v%@ 已通过 SHA-256 与代码签名校验，可立即安装重启", rel.version)
        case .installing(let rel):
            return TroveL10n.f("update.status.installing", fallback: "正在安全替换并重启至 v%@…", rel.version)
        case .failed(let msg):
            return TroveL10n.f("update.status.failed", fallback: "检查失败：%@", msg)
        }
    }

    // MARK: - Periodic Silent Background Check Schedule

    func startBackgroundScheduleIfEnabled() {
        #if TROVE_VERIFY
        return
        #else
        guard autoCheckEnabled, Self.isUpdateFeedConfigured else { return }
        stopBackgroundSchedule()

        backgroundScheduleTask = Task { @MainActor [weak self] in
            // Gentle launch delay so startup never competes with library open or GPU warmup.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            while !Task.isCancelled {
                guard let self, self.autoCheckEnabled, Self.isUpdateFeedConfigured else { return }
                let intervalSec = TimeInterval(max(1, self.checkIntervalHours) * 3600)
                let shouldCheckNow: Bool = {
                    guard let last = self.lastCheckedAt else { return true }
                    return Date().timeIntervalSince(last) >= intervalSec
                }()
                if shouldCheckNow && !self.isBusy && !PrivacyVaultController.shared.isPrivacyShieldActive {
                    await self.checkForUpdates(presentAlertIfInteractive: false, isSilentBackground: true)
                }
                let nextSleepSec: TimeInterval = {
                    guard let last = self.lastCheckedAt else { return intervalSec }
                    let remaining = intervalSec - Date().timeIntervalSince(last)
                    return max(300.0, min(intervalSec, remaining))
                }()
                try? await Task.sleep(nanoseconds: UInt64(nextSleepSec * 1_000_000_000))
            }
        }
        #endif
    }

    func stopBackgroundSchedule() {
        backgroundScheduleTask?.cancel()
        backgroundScheduleTask = nil
    }

    func triggerInteractiveCheck() {
        Task { @MainActor in
            await self.checkForUpdates(presentAlertIfInteractive: true, isSilentBackground: false)
        }
    }

    func checkForUpdates(presentAlertIfInteractive: Bool = false, isSilentBackground: Bool = false) async {
        guard !isBusy else { return }
        guard let appcastURL = effectiveAppcastURL else {
            let msg = TroveL10n.t("update.error.invalid_url", fallback: "无效的更新清单地址")
            state = .failed(msg)
            if presentAlertIfInteractive {
                presentInteractiveResultAlert()
            }
            return
        }

        state = .checking
        let curVer = currentVersion
        let fetchResult: Result<TroveAppcastRelease, Error> = await Self.fetchAppcast(
            from: appcastURL,
            userAgentVersion: curVer
        )

        let checkedDate = Date()
        lastCheckedAt = checkedDate
        UserDefaults.standard.set(checkedDate.timeIntervalSince1970, forKey: Self.lastCheckedDefaultsKey)

        switch fetchResult {
        case .success(let release):
            if Self.compareVersions(release.version, curVer) == .orderedDescending {
                if isSilentBackground && skippedVersion == release.version {
                    state = .idle
                } else {
                    state = .updateAvailable(release)
                }
            } else {
                state = .upToDate(currentVersion: curVer)
            }
        case .failure(let error):
            let msg = error.localizedDescription
            state = isSilentBackground ? .idle : .failed(msg)
            TroveDiagnostics.shared.log(
                "Appcast update check failed (\(appcastURL.absoluteString)): \(msg)",
                level: .warning,
                category: .app
            )
        }

        if presentAlertIfInteractive {
            presentInteractiveResultAlert()
        }
    }

    // MARK: - Zero-Sparkle Pure-System Download, SHA-256, Codesign & Atomic Swap

    func downloadAndVerifyUpdate(_ release: TroveAppcastRelease? = nil) {
        guard let rel = release ?? availableRelease else { return }
        guard !isBusy else { return }
        guard let downloadURL = rel.url, Self.isAllowedExternalBrowserURL(downloadURL) else {
            state = .failed(TroveL10n.t("update.error.invalid_url", fallback: "无效的更新清单地址"))
            return
        }
        guard let expectedSHA = rel.sha256, Self.isValidSHA256Hex(expectedSHA) else {
            state = .failed(TroveL10n.t("update.error.missing_sha256_for_install", fallback: "更新清单缺少有效 SHA-256 摘要，已拒绝应用内自动安装"))
            return
        }

        cleanupStagedUpdateIfNeeded()
        let stagingDir = Self.updatesStagingRoot().appendingPathComponent("update-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let currentAppURL = Bundle.main.bundleURL.standardizedFileURL
        let currentBundleId = Bundle.main.bundleIdentifier
        let isRunningFromAppBundle = currentAppURL.pathExtension.lowercased() == "app"

        state = .downloading(release: rel, progress: 0.0, receivedBytes: 0, expectedBytes: 0)

        activeDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // 1) Pure URLSession streaming download to disk with throttled progress updates.
                let downloadedArtifactURL = try await self.performStreamingDownload(
                    from: downloadURL,
                    into: stagingDir,
                    release: rel
                )
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: stagingDir)
                    self.state = .updateAvailable(rel)
                    return
                }

                // 2) Strict streaming SHA-256 verification (CryptoKit).
                self.state = .verifying(
                    release: rel,
                    stage: TroveL10n.t("update.stage.sha256", fallback: "核验 SHA-256")
                )
                let computedSHA = try await Task.detached(priority: .userInitiated) {
                    try Self.computeFileSHA256Hex(at: downloadedArtifactURL)
                }.value
                guard computedSHA.lowercased() == expectedSHA.lowercased() else {
                    try? FileManager.default.removeItem(at: stagingDir)
                    throw NSError(
                        domain: "TroveUpdateChecker",
                        code: -21,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.t(
                                "update.error.sha256_mismatch",
                                fallback: "下载文件 SHA-256 校验不匹配，已中止安装并清理临时文件"
                            )
                        ]
                    )
                }

                // 3) Mount DMG or unpack ZIP into isolated staging folder.
                self.state = .verifying(
                    release: rel,
                    stage: TroveL10n.t("update.stage.unpack", fallback: "挂载解包")
                )
                let stagedAppURL = try await Task.detached(priority: .userInitiated) {
                    try Self.extractAppBundle(
                        fromArtifact: downloadedArtifactURL,
                        into: stagingDir,
                        expectedBundleId: isRunningFromAppBundle ? currentBundleId : nil
                    )
                }.value

                // 4) Strict secondary code-signature verification (`codesign --verify --deep --strict` + Team ID).
                self.state = .verifying(
                    release: rel,
                    stage: TroveL10n.t("update.stage.codesign", fallback: "验证代码签名")
                )
                let expectedTeamId: String? = isRunningFromAppBundle
                    ? await Task.detached(priority: .userInitiated) { Self.extractTeamIdentifier(at: currentAppURL) }.value
                    : nil
                try await Task.detached(priority: .userInitiated) {
                    switch Self.verifyAppBundleCodeSignature(at: stagedAppURL, expectedTeamIdentifier: expectedTeamId) {
                    case .success:
                        return
                    case .failure(let err):
                        throw err
                    }
                }.value

                // Verify extracted bundle version matches or exceeds advertised version.
                if let bundle = Bundle(url: stagedAppURL),
                   let extractedVer = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                   !extractedVer.isEmpty,
                   Self.compareVersions(extractedVer, rel.version) == .orderedAscending
                {
                    throw NSError(
                        domain: "TroveUpdateChecker",
                        code: -24,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.f(
                                "update.error.version_downgrade",
                                fallback: "更新包内部版本号（v%@）低于清单声明版本（v%@），已中止安装",
                                extractedVer,
                                rel.version
                            )
                        ]
                    )
                }

                TroveDiagnostics.shared.log(
                    "Verified update v\(rel.version) (SHA-256 OK, codesign --verify --deep --strict OK) at \(stagedAppURL.lastPathComponent)",
                    level: .info,
                    category: .app
                )
                self.state = .readyToInstall(release: rel, stagedAppURL: stagedAppURL, stagingDir: stagingDir)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: stagingDir)
                self.state = .updateAvailable(rel)
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    self.state = .updateAvailable(rel)
                } else {
                    self.state = .failed(error.localizedDescription)
                    TroveDiagnostics.shared.log(
                        "In-app update failed: \(error.localizedDescription)",
                        level: .warning,
                        category: .app
                    )
                }
            }
            self.activeDownloadTask = nil
            self.activeDownloadURLTask = nil
            self.activeDownloadSession?.finishTasksAndInvalidate()
            self.activeDownloadSession = nil
        }
    }

    func cancelDownload() {
        activeDownloadURLTask?.cancel()
        activeDownloadTask?.cancel()
        activeDownloadURLTask = nil
        activeDownloadTask = nil
        activeDownloadSession?.invalidateAndCancel()
        activeDownloadSession = nil
        if case .downloading(let rel, _, _, _) = state {
            state = .updateAvailable(rel)
        }
    }

    /// Safely swaps the running `.app` bundle with the verified staged `.app` via a detached atomic
    /// replacement helper (zero shell interpolation, automatic rollback on error) and relaunches Trove.
    func installStagedUpdateAndRelaunch() {
        guard case .readyToInstall(let rel, let stagedAppURL, let stagingDir) = state else { return }

        let targetAppURL = Bundle.main.bundleURL.standardizedFileURL
        guard targetAppURL.pathExtension.lowercased() == "app" else {
            state = .failed(TroveL10n.t("update.error.not_app_bundle", fallback: "当前为非 .app 应用包环境，无法原地替换，请在 Finder 中手动安装"))
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
            return
        }

        let targetPath = targetAppURL.path
        if targetPath.contains("/AppTranslocation/") || targetPath.hasPrefix("/Volumes/") {
            state = .failed(TroveL10n.t("update.error.fragile_location", fallback: "请先将 Trove 移入「应用程序」目录后再使用应用内自动替换"))
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
            return
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            state = .failed(TroveL10n.t("update.error.no_write_permission", fallback: "当前账号对应用所在目录无写入权限，已在 Finder 中显示已校验的新版应用"))
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
            return
        }

        state = .installing(release: rel)
        let pid = ProcessInfo.processInfo.processIdentifier
        let backupURL = parentDir.appendingPathComponent(".\(targetAppURL.lastPathComponent).trove-backup-\(pid)")

        do {
            try Self.launchAtomicReplaceHelper(
                targetAppURL: targetAppURL,
                stagedAppURL: stagedAppURL,
                backupURL: backupURL,
                stagingDir: stagingDir,
                parentPID: pid
            )
            TroveDiagnostics.shared.log(
                "Launched atomic self-update replacer for v\(rel.version); terminating current process cleanly.",
                level: .info,
                category: .app
            )
            NSApp.terminate(nil)
        } catch {
            state = .failed(TroveL10n.f("update.error.install_launch_failed", fallback: "启动安全替换进程失败：%@", error.localizedDescription))
        }
    }

    func revealStagedUpdateInFinder() {
        if case .readyToInstall(_, let stagedAppURL, _) = state {
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
        }
    }

    private func cleanupStagedUpdateIfNeeded() {
        if case .readyToInstall(_, _, let stagingDir) = state {
            try? FileManager.default.removeItem(at: stagingDir)
        }
    }

    private func performStreamingDownload(
        from url: URL,
        into stagingDir: URL,
        release: TroveAppcastRelease
    ) async throws -> URL {
        let delegate = TroveUpdateDownloadDelegate(destinationTempDir: stagingDir) { [weak self] frac, received, expected in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .downloading = self.state {
                    self.state = .downloading(
                        release: release,
                        progress: frac,
                        receivedBytes: received,
                        expectedBytes: expected
                    )
                }
            }
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20.0
        cfg.timeoutIntervalForResource = 600.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        self.activeDownloadSession = session

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Trove/\(currentVersion) (macOS)", forHTTPHeaderField: "User-Agent")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.setContinuation(cont)
                let task = session.downloadTask(with: req)
                Task { @MainActor [weak self] in
                    self?.activeDownloadURLTask = task
                }
                task.resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Streams a file in 1 MiB chunks through `CryptoKit.SHA256` and returns its lowercase 64-char hex digest.
    nonisolated static func computeFileSHA256Hex(at url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let data = try fh.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Runs `/usr/bin/codesign --verify --deep --strict` and optional TeamIdentifier match on a staged `.app`.
    nonisolated static func verifyAppBundleCodeSignature(
        at appURL: URL,
        expectedTeamIdentifier: String? = nil
    ) -> Result<String?, Error> {
        let verifyProc = Process()
        verifyProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifyProc.arguments = ["--verify", "--deep", "--strict", "--verbose=2", appURL.path]
        let errPipe = Pipe()
        verifyProc.standardOutput = Pipe()
        verifyProc.standardError = errPipe
        do {
            try verifyProc.run()
            verifyProc.waitUntilExit()
        } catch {
            return .failure(error)
        }
        let stderrData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
        let stderrText = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard verifyProc.terminationStatus == 0 else {
            let reason = stderrText.isEmpty ? "exit \(verifyProc.terminationStatus)" : String(stderrText.prefix(200))
            return .failure(NSError(
                domain: "TroveUpdateChecker",
                code: -22,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f(
                        "update.error.codesign_failed",
                        fallback: "新版应用代码签名校验未通过（%@）",
                        reason
                    )
                ]
            ))
        }

        let stagedTeam = extractTeamIdentifier(at: appURL)
        if let expectedTeam = expectedTeamIdentifier, !expectedTeam.isEmpty {
            guard stagedTeam == expectedTeam else {
                return .failure(NSError(
                    domain: "TroveUpdateChecker",
                    code: -23,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t(
                            "update.error.team_mismatch",
                            fallback: "新版应用签名开发者 Team ID 与当前安装包不一致，已拒绝替换"
                        )
                    ]
                ))
            }
        }
        return .success(stagedTeam)
    }

    nonisolated static func extractTeamIdentifier(at appURL: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dvv", appURL.path]
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value.lowercased() != "not set" {
                    return value
                }
            }
        }
        return nil
    }

    private nonisolated static func extractAppBundle(
        fromArtifact artifactURL: URL,
        into stagingDir: URL,
        expectedBundleId: String?
    ) throws -> URL {
        let ext = artifactURL.pathExtension.lowercased()
        let unpackedRoot = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackedRoot, withIntermediateDirectories: true)

        let isZipMagic: Bool = {
            guard let fh = try? FileHandle(forReadingFrom: artifactURL),
                  let magic = try? fh.read(upToCount: 4)
            else { return false }
            try? fh.close()
            return magic.count >= 2 && magic[0] == 0x50 && magic[1] == 0x4B
        }()

        if ext == "zip" || isZipMagic {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            proc.arguments = ["-xk", "--sequesterRsrc", artifactURL.path, unpackedRoot.path]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let errText = String(data: (try? errPipe.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
                throw NSError(
                    domain: "TroveUpdateChecker",
                    code: -25,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f("update.error.unpack_failed", fallback: "解包 ZIP 更新包失败（%@）", errText.prefix(120).description)
                    ]
                )
            }
            return try locateVerifiedApp(under: unpackedRoot, expectedBundleId: expectedBundleId)
        }

        if ext == "dmg" {
            let mountBase = stagingDir.appendingPathComponent("mnt", isDirectory: true)
            try FileManager.default.createDirectory(at: mountBase, withIntermediateDirectories: true)

            let attach = Process()
            attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            attach.arguments = [
                "attach", artifactURL.path,
                "-nobrowse", "-readonly", "-plist",
                "-mountrandom", mountBase.path,
            ]
            let outPipe = Pipe()
            let errPipe = Pipe()
            attach.standardOutput = outPipe
            attach.standardError = errPipe
            try attach.run()
            attach.waitUntilExit()
            guard attach.terminationStatus == 0 else {
                let errText = String(data: (try? errPipe.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
                throw NSError(
                    domain: "TroveUpdateChecker",
                    code: -26,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f("update.error.dmg_mount_failed", fallback: "挂载 DMG 磁盘映像失败（%@）", errText.prefix(120).description)
                    ]
                )
            }

            let plistData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            guard let doc = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                  let entities = doc["system-entities"] as? [[String: Any]],
                  let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first(where: { !$0.isEmpty })
            else {
                throw NSError(
                    domain: "TroveUpdateChecker",
                    code: -27,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t("update.error.dmg_no_mount", fallback: "无法定位已挂载 DMG 的卷路径")
                    ]
                )
            }

            defer {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint, "-force"]
                detach.standardOutput = Pipe()
                detach.standardError = Pipe()
                try? detach.run()
                detach.waitUntilExit()
            }

            let mountedApp = try locateVerifiedApp(under: URL(fileURLWithPath: mountPoint, isDirectory: true), expectedBundleId: expectedBundleId)
            let copiedApp = unpackedRoot.appendingPathComponent(mountedApp.lastPathComponent, isDirectory: true)
            let copyProc = Process()
            copyProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            copyProc.arguments = [mountedApp.path, copiedApp.path]
            try copyProc.run()
            copyProc.waitUntilExit()
            guard copyProc.terminationStatus == 0 else {
                throw NSError(
                    domain: "TroveUpdateChecker",
                    code: -28,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t("update.error.dmg_copy_failed", fallback: "从 DMG 复制新版本应用失败")
                    ]
                )
            }
            return copiedApp
        }

        throw NSError(
            domain: "TroveUpdateChecker",
            code: -29,
            userInfo: [
                NSLocalizedDescriptionKey: TroveL10n.f("update.error.unsupported_format", fallback: "不支持的更新包格式：.%@", ext)
            ]
        )
    }

    private nonisolated static func locateVerifiedApp(under rootDir: URL, expectedBundleId: String?) throws -> URL {
        let fm = FileManager.default
        let rootCanon = rootDir.resolvingSymlinksInPath().standardizedFileURL.path
        let entries = try fm.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var candidates: [URL] = []
        for entry in entries {
            let rv = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if rv?.isSymbolicLink == true { continue }
            if entry.pathExtension.lowercased() == "app" && rv?.isDirectory == true {
                let canon = entry.resolvingSymlinksInPath().standardizedFileURL.path
                if canon.hasPrefix(rootCanon + "/") {
                    candidates.append(entry)
                }
            }
        }
        guard !candidates.isEmpty else {
            throw NSError(
                domain: "TroveUpdateChecker",
                code: -30,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("update.error.app_not_found", fallback: "更新包中未找到有效的 .app 应用程序包")
                ]
            )
        }
        if let expectedBundleId, !expectedBundleId.isEmpty {
            if let exact = candidates.first(where: { Bundle(url: $0)?.bundleIdentifier == expectedBundleId }) {
                return exact
            }
            throw NSError(
                domain: "TroveUpdateChecker",
                code: -31,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("update.error.bundle_id_mismatch", fallback: "更新包 Bundle Identifier 与当前应用不匹配，已拒绝安装")
                ]
            )
        }
        return candidates[0]
    }

    private nonisolated static func launchAtomicReplaceHelper(
        targetAppURL: URL,
        stagedAppURL: URL,
        backupURL: URL,
        stagingDir: URL,
        parentPID: Int32
    ) throws {
        // Pure POSIX sh script using explicit positional argv parameters (zero string interpolation).
        let script = """
        set -eu
        TARGET="$1"
        STAGED="$2"
        BACKUP="$3"
        STAGING_DIR="$4"
        PID="$5"
        PARENT_DIR="$(dirname "$TARGET")"
        NEW_SIBLING="$PARENT_DIR/.$(basename "$TARGET").trove-new-$PID"

        i=0
        while kill -0 "$PID" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -ge 150 ]; then
            exit 1
          fi
          sleep 0.1
        done

        rm -rf "$NEW_SIBLING" "$BACKUP"
        /usr/bin/ditto "$STAGED" "$NEW_SIBLING"
        if ! mv "$TARGET" "$BACKUP"; then
          rm -rf "$NEW_SIBLING"
          exit 1
        fi
        if ! mv "$NEW_SIBLING" "$TARGET"; then
          mv "$BACKUP" "$TARGET" || true
          rm -rf "$NEW_SIBLING"
          exit 1
        fi
        rm -rf "$BACKUP" "$STAGING_DIR" || true
        /usr/bin/open "$TARGET"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c", script, "trove-self-update",
            targetAppURL.path,
            stagedAppURL.path,
            backupURL.path,
            stagingDir.path,
            String(parentPID),
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private nonisolated static func updatesStagingRoot() -> URL {
        TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("tmp/updates", isDirectory: true)
        )
    }

    func openDownloadPage() {
        if let rel = availableRelease,
           let url = rel.url,
           Self.isAllowedExternalBrowserURL(url)
        {
            NSWorkspace.shared.open(url)
            return
        }
        openReleaseNotes()
    }

    func openReleaseNotes() {
        if let rel = availableRelease,
           let url = rel.releaseNotesUrl,
           Self.isAllowedExternalBrowserURL(url)
        {
            NSWorkspace.shared.open(url)
            return
        }
        if let feedURL = effectiveAppcastURL {
            let fallbackURL: URL
            let pathLower = feedURL.path.lowercased()
            if let range = pathLower.range(of: "/releases/") {
                let prefixPath = String(feedURL.path[..<range.lowerBound]) + "/releases"
                var comps = URLComponents(url: feedURL, resolvingAgainstBaseURL: false)
                comps?.path = prefixPath
                comps?.query = nil
                comps?.fragment = nil
                fallbackURL = comps?.url ?? feedURL.deletingLastPathComponent()
            } else {
                fallbackURL = feedURL.deletingLastPathComponent()
            }
            if Self.isAllowedExternalBrowserURL(fallbackURL) {
                NSWorkspace.shared.open(fallbackURL)
                return
            }
        }
        triggerInteractiveCheck()
    }

    private func presentInteractiveResultAlert() {
        NSApp.troveActivate()
        let alert = NSAlert()
        switch state {
        case .updateAvailable(let rel):
            alert.alertStyle = .informational
            alert.messageText = TroveL10n.f(
                "update.alert.available_title",
                fallback: "发现 Trove 新版本 v%@",
                rel.version
            )
            var detailLines: [String] = [
                TroveL10n.f(
                    "update.alert.available_body",
                    fallback: "当前已安装 v%@，建议下载最新版本以获取功能更新与稳定性修复。",
                    currentVersion
                )
            ]
            if let pubDate = rel.pubDate, !pubDate.isEmpty {
                detailLines.append(
                    TroveL10n.f("update.alert.pub_date", fallback: "发布时间：%@", pubDate)
                )
            }
            if let minOS = rel.minimumSystemVersion, !minOS.isEmpty {
                detailLines.append(
                    TroveL10n.f("update.alert.min_os", fallback: "系统要求：macOS %@ 或更高版本", minOS)
                )
            }
            if let sha = rel.sha256, !sha.isEmpty {
                let shortSha = String(sha.prefix(16))
                detailLines.append("SHA-256: \(shortSha)…")
            }
            alert.informativeText = detailLines.joined(separator: "\n")
            if canInstallInApp {
                alert.addButton(withTitle: TroveL10n.t("update.action.download_and_verify", fallback: "应用内下载并校验"))
            } else {
                alert.addButton(withTitle: TroveL10n.t("update.action.download", fallback: "打开下载页"))
            }
            alert.addButton(withTitle: TroveL10n.t("update.action.release_notes", fallback: "查看更新日志"))
            alert.addButton(withTitle: TroveL10n.t("update.action.later", fallback: "稍后"))
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                if canInstallInApp {
                    downloadAndVerifyUpdate(rel)
                    WorkspaceWindowManager.shared.activeAppState.openSettings(tab: .general)
                } else {
                    openDownloadPage()
                }
            } else if resp == .alertSecondButtonReturn {
                openReleaseNotes()
            }

        case .upToDate(let ver):
            alert.alertStyle = .informational
            alert.messageText = TroveL10n.t("update.alert.up_to_date_title", fallback: "当前已是最新版本")
            alert.informativeText = TroveL10n.f(
                "update.alert.up_to_date_body",
                fallback: "Trove v%@ 已是当前可用的最新版本。",
                ver
            )
            alert.addButton(withTitle: TroveL10n.t("update.action.ok", fallback: "好"))
            _ = alert.runModal()

        case .failed(let msg):
            alert.alertStyle = .warning
            alert.messageText = TroveL10n.t("update.alert.failed_title", fallback: "检查更新失败")
            alert.informativeText = TroveL10n.f(
                "update.alert.failed_body",
                fallback: "无法从更新服务器获取版本清单：%@",
                msg
            )
            alert.addButton(withTitle: TroveL10n.t("update.action.ok", fallback: "好"))
            _ = alert.runModal()

        case .idle, .checking, .downloading, .verifying, .readyToInstall, .installing:
            break
        }
    }

    private nonisolated static func fetchAppcast(
        from url: URL,
        userAgentVersion: String
    ) async -> Result<TroveAppcastRelease, Error> {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 15.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Trove/\(userAgentVersion) (macOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let err = NSError(
                    domain: "TroveUpdateChecker",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                )
                return .failure(err)
            }
            let doc = try JSONDecoder().decode(AppcastDocument.self, from: data)
            if doc.latest.dryRun == true {
                let err = NSError(
                    domain: "TroveUpdateChecker",
                    code: -3,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.dry_run", fallback: "忽略 dryRun 演练清单，未作为正式更新发布")
                    ]
                )
                return .failure(err)
            }
            let ver = doc.latest.version.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ver.isEmpty else {
                let err = NSError(
                    domain: "TroveUpdateChecker",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "appcast.json missing latest.version"]
                )
                return .failure(err)
            }

            let trimmedArch = doc.latest.arch?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let arch = trimmedArch, !arch.isEmpty, !Self.isCompatibleArch(arch) {
                let err = NSError(
                    domain: "TroveUpdateChecker",
                    code: -4,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f("lifecycle.s2.update.err.incompatible_arch", fallback: "更新包架构不兼容（目标架构：%@）", arch)
                    ]
                )
                return .failure(err)
            }

            let trimmedMinOS = doc.latest.minimumSystemVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let minOS = trimmedMinOS, !minOS.isEmpty {
                let os = ProcessInfo.processInfo.operatingSystemVersion
                let curOS = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
                if Self.compareVersions(curOS, minOS) == .orderedAscending {
                    let err = NSError(
                        domain: "TroveUpdateChecker",
                        code: -5,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.f("lifecycle.s2.update.err.min_os", fallback: "该更新要求 macOS %@ 或更高版本（当前 %@）", minOS, curOS)
                        ]
                    )
                    return .failure(err)
                }
            }

            let trimmedSHA = doc.latest.sha256?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let sha = trimmedSHA, !sha.isEmpty, !Self.isValidSHA256Hex(sha) {
                let err = NSError(
                    domain: "TroveUpdateChecker",
                    code: -6,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.invalid_sha256", fallback: "更新清单包含无效的 SHA-256 摘要格式")
                    ]
                )
                return .failure(err)
            }

            let trimmedDownloadURL = doc.latest.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedSig = doc.latest.signature?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedSigAlg = doc.latest.signatureAlgorithm?.trimmingCharacters(in: .whitespacesAndNewlines)

            // Cryptographic v2 canonical payload signature verification (fail-closed whenever a pinned
            // public key is configured OR whenever signature/signatureAlgorithm fields are present in appcast.json).
            if let verifyErr = Self.verifyAppcastSignature(
                schemaVersion: doc.schemaVersion,
                version: ver,
                downloadURL: trimmedDownloadURL,
                sha256: trimmedSHA,
                minimumSystemVersion: trimmedMinOS,
                signatureBase64: trimmedSig,
                signatureAlgorithm: trimmedSigAlg,
                publicKeyPEM: Self.configuredPublicKeyPEM
            ) {
                return .failure(verifyErr)
            }

            let downloadURL = trimmedDownloadURL
                .flatMap { URL(string: $0) }
                .flatMap { isAllowedExternalBrowserURL($0) ? $0 : nil }
            let notesURL = doc.latest.releaseNotesUrl
                .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .flatMap { isAllowedExternalBrowserURL($0) ? $0 : nil }
            return .success(TroveAppcastRelease(
                version: ver,
                url: downloadURL,
                releaseNotesUrl: notesURL,
                pubDate: doc.latest.pubDate,
                sha256: (trimmedSHA?.isEmpty == false) ? trimmedSHA?.lowercased() : nil,
                minimumSystemVersion: (trimmedMinOS?.isEmpty == false) ? trimmedMinOS : nil,
                arch: (trimmedArch?.isEmpty == false) ? trimmedArch : nil,
                signature: (trimmedSig?.isEmpty == false) ? trimmedSig : nil,
                signatureAlgorithm: (trimmedSigAlg?.isEmpty == false) ? trimmedSigAlg : nil
            ))
        } catch {
            return .failure(error)
        }
    }

    /// Builds the exact UTF-8 byte sequence signed by `tools/release_mac_dmg.sh` (appcast v2):
    /// `trove-appcast-v2\n<version>\n<download_url>\n<sha256_lowercase>\n<min_macos>` (LF, NO trailing newline).
    nonisolated static func canonicalAppcastV2Payload(
        version: String,
        downloadURL: String,
        sha256: String,
        minimumSystemVersion: String
    ) -> Data {
        let payload = "trove-appcast-v2\n\(version)\n\(downloadURL)\n\(sha256.lowercased())\n\(minimumSystemVersion)"
        return Data(payload.utf8)
    }

    /// Verifies `signature` over the canonical v2 appcast payload using Security.framework `SecKeyVerifySignature`.
    /// Matches `tools/release_mac_dmg.sh`:
    /// `printf 'trove-appcast-v2\n%s\n%s\n%s\n%s' "$VERSION" "$DOWNLOAD_URL" "$ARTIFACT_SHA256" "$MIN_OS" | openssl dgst -sha256 -sign ... | openssl base64 -A`.
    /// Fail-closed against v1 downgrade (`schemaVersion < 2` or legacy `sha256-pem-base64`) and URL/version/minOS/SHA-256 tampering.
    nonisolated static func verifyAppcastSignature(
        schemaVersion: Int?,
        version: String,
        downloadURL: String?,
        sha256: String?,
        minimumSystemVersion: String?,
        signatureBase64: String?,
        signatureAlgorithm: String?,
        publicKeyPEM: String?
    ) -> NSError? {
        let supportedV2Algorithms: Set<String> = ["v2-sha256-pem-base64", "v2-rsa-sha256", "v2-ecdsa-sha256"]
        let legacyV1Algorithms: Set<String> = ["sha256-pem-base64", "rsa-sha256", "ecdsa-sha256"]

        let algLower = signatureAlgorithm?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !algLower.isEmpty {
            if legacyV1Algorithms.contains(algLower) {
                return NSError(
                    domain: "TroveUpdateChecker",
                    code: -15,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.t(
                            "lifecycle.s2.update.err.legacy_v1_sig",
                            fallback: "更新清单使用已弃用的 v1 签名格式（未覆盖版本与下载地址），已拒绝降级校验"
                        )
                    ]
                )
            }
            if !supportedV2Algorithms.contains(algLower) {
                return NSError(
                    domain: "TroveUpdateChecker",
                    code: -7,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f("lifecycle.s2.update.err.unsupported_sig_alg", fallback: "不支持的更新清单签名算法：%@", signatureAlgorithm ?? "")
                    ]
                )
            }
        }

        let hasSig = (signatureBase64?.isEmpty == false)
        let hasPubKey = (publicKeyPEM?.isEmpty == false)
        let hasSigAlg = !algLower.isEmpty
        guard hasPubKey || hasSig || hasSigAlg else {
            return nil
        }

        if let sv = schemaVersion, sv < 2 {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -15,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "lifecycle.s2.update.err.legacy_v1_sig",
                        fallback: "更新清单使用已弃用的 v1 签名格式（未覆盖版本与下载地址），已拒绝降级校验"
                    )
                ]
            )
        }

        if (hasPubKey || hasSigAlg) && !hasSig {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -8,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.missing_sig", fallback: "更新清单缺少必需的数字签名，已拒绝安装校验")
                ]
            )
        }

        if hasSig && !hasSigAlg {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -15,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "lifecycle.s2.update.err.legacy_v1_sig",
                        fallback: "更新清单使用已弃用的 v1 签名格式（未覆盖版本与下载地址），已拒绝降级校验"
                    )
                ]
            )
        }

        guard let sigB64 = signatureBase64,
              let sigData = Data(base64Encoded: sigB64, options: .ignoreUnknownCharacters),
              !sigData.isEmpty
        else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -9,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.invalid_sig_base64", fallback: "更新清单签名 Base64 格式无效")
                ]
            )
        }

        let cleanVer = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanVer.isEmpty, !containsLineBreak(cleanVer) else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -16,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "lifecycle.s2.update.err.signed_missing_fields",
                        fallback: "已签名更新清单缺少必需的载荷字段（版本号、下载地址、SHA-256 或最低系统版本）"
                    )
                ]
            )
        }

        guard let dlStr = downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dlStr.isEmpty,
              !containsLineBreak(dlStr),
              let parsedDL = URL(string: dlStr),
              isAllowedExternalBrowserURL(parsedDL)
        else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -16,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "lifecycle.s2.update.err.signed_invalid_download_url",
                        fallback: "已签名更新清单缺少有效的 HTTPS 下载地址，已拒绝校验"
                    )
                ]
            )
        }

        guard let sha = sha256?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sha.isEmpty,
              isValidSHA256Hex(sha)
        else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -10,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.signed_missing_sha256", fallback: "更新清单已签名但缺少有效的 SHA-256 摘要")
                ]
            )
        }

        guard let minOS = minimumSystemVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !minOS.isEmpty,
              !containsLineBreak(minOS)
        else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -17,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "lifecycle.s2.update.err.signed_missing_fields",
                        fallback: "已签名更新清单缺少必需的载荷字段（版本号、下载地址、SHA-256 或最低系统版本）"
                    )
                ]
            )
        }

        guard let pem = publicKeyPEM, !pem.isEmpty else {
            // Signature syntax & v2 canonical fields validated; no pinned public key embedded in this build.
            return nil
        }

        guard let pemData = pem.data(using: .utf8) else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -11,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.invalid_pubkey_encoding", fallback: "内置更新公钥编码无效")
                ]
            )
        }

        var inputFormat = SecExternalFormat.formatPEMSequence
        var itemType = SecExternalItemType.itemTypePublicKey
        var outItems: CFArray?
        let status = SecItemImport(
            pemData as CFData,
            nil,
            &inputFormat,
            &itemType,
            [],
            nil,
            nil,
            &outItems
        )
        guard status == errSecSuccess,
              let items = outItems as? [Any],
              let first = items.first,
              CFGetTypeID(first as CFTypeRef) == SecKeyGetTypeID()
        else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -12,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f("lifecycle.s2.update.err.parse_pubkey_failed", fallback: "无法解析内置更新公钥（SecItemImport: %lld）", Int(status))
                ]
            )
        }
        let secKey = unsafeDowncast(first as AnyObject, to: SecKey.self)

        let attrs = SecKeyCopyAttributes(secKey) as? [CFString: Any]
        let keyType = attrs?[kSecAttrKeyType] as? String
        let secAlgorithm: SecKeyAlgorithm
        if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) || algLower == "v2-ecdsa-sha256" {
            secAlgorithm = .ecdsaSignatureMessageX962SHA256
        } else {
            secAlgorithm = .rsaSignatureMessagePKCS1v15SHA256
        }

        guard SecKeyIsAlgorithmSupported(secKey, .verify, secAlgorithm) else {
            return NSError(
                domain: "TroveUpdateChecker",
                code: -13,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t("lifecycle.s2.update.err.unsupported_pubkey_alg", fallback: "更新公钥不支持 SHA-256 验签算法")
                ]
            )
        }

        let messageData = canonicalAppcastV2Payload(
            version: cleanVer,
            downloadURL: dlStr,
            sha256: sha,
            minimumSystemVersion: minOS
        )
        var verifyError: Unmanaged<CFError>?
        let verified = SecKeyVerifySignature(
            secKey,
            secAlgorithm,
            messageData as CFData,
            sigData as CFData,
            &verifyError
        )
        guard verified else {
            let reason = verifyError?.takeRetainedValue().localizedDescription
                ?? TroveL10n.t("lifecycle.s2.update.err.sig_mismatch", fallback: "签名不匹配")
            return NSError(
                domain: "TroveUpdateChecker",
                code: -14,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f("lifecycle.s2.update.err.sig_verify_failed", fallback: "更新清单数字签名校验失败（%@）", reason)
                ]
            )
        }
        return nil
    }

    private nonisolated static func containsLineBreak(_ s: String) -> Bool {
        s.contains("\n") || s.contains("\r")
    }

    private nonisolated static func isCompatibleArch(_ arch: String) -> Bool {
        if arch == "universal" || arch == "universal2" { return true }
        #if arch(arm64)
        return arch == "arm64" || arch == "aarch64"
        #elseif arch(x86_64)
        return arch == "x86_64"
        #else
        return true
        #endif
    }

    private nonisolated static func isValidSHA256Hex(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        return hex.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 70) || (byte >= 97 && byte <= 102)
        }
    }

    private nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1" || lower == "localhost" || lower == "::1"
    }

    private nonisolated static func isAllowedAppcastURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        if host.lowercased() == "github.com", url.path.lowercased().hasPrefix("/trove-app/trove/") {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" { return isLoopbackHost(host) }
        return false
    }

    private nonisolated static func isAllowedExternalBrowserURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        if scheme == "https" { return true }
        if scheme == "http" { return isLoopbackHost(host) }
        return false
    }

    /// Semantic version comparator supporting optional leading `v`, arbitrary dot-separated numeric
    /// segments, and pre-release suffixes (`0.9.0` > `0.9.0-rc.1` > `0.8.5`).
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func parse(_ raw: String) -> (nums: [Int], prerelease: String?) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") {
                s.removeFirst()
            }
            if let plus = s.firstIndex(of: "+") {
                s = String(s[..<plus])
            }
            let corePart: String
            let prePart: String?
            if let dash = s.firstIndex(of: "-") {
                corePart = String(s[..<dash])
                let tail = String(s[s.index(after: dash)...])
                prePart = tail.isEmpty ? nil : tail
            } else {
                corePart = s
                prePart = nil
            }
            let nums = corePart.split(separator: ".").map { Int($0) ?? 0 }
            return (nums, prePart)
        }

        let a = parse(lhs)
        let b = parse(rhs)
        let count = max(a.nums.count, b.nums.count)
        for i in 0..<count {
            let av = i < a.nums.count ? a.nums[i] : 0
            let bv = i < b.nums.count ? b.nums[i] : 0
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        switch (a.prerelease, b.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case (.some(let ap), .some(let bp)):
            return ap.compare(bp, options: [.numeric, .caseInsensitive])
        }
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: TroveL10n.activeLanguageCode)
        df.dateStyle = .short
        df.timeStyle = .short
        return df.string(from: date)
    }
}

// MARK: - 3. `trove://` Deep-Link Router

/// Routes incoming `trove://` URLs:
/// - `trove://item/<id>` (or `trove://item?id=<id>`): reveals, selects, and opens Lightbox
/// - `trove://search?q=<query>[&scope=<scope>][&mode=semantic|text]`: runs search in active library
/// - `trove://collect?url=<http(s)Url>[&tags=a,b][&folder=<folderId>]`: collects remote URL into active library
/// - `trove://clip?text=<text>[&title=<title>][&tags=a,b][&folder=<folderId>][&url=<sourceUrl>]`: saves text/Prompt clip
/// - `trove://capture[?mode=selection|window|screen|clipboard][&folder=<folderId>]`: captures screenshot or clipboard
/// - `trove://scope/<all|inbox|unfiled|untagged|missing|cloudonly|trash|pick|reject|stacks|people|moodboards>`
///   (plus `trove://scope/folder/<id>`, `trove://scope/tag/<name>`, `trove://scope/smart/<id>`, `trove://scope/person/<id>`)
/// - `trove://open?path=<encodedPath>`: validates & opens a `.trovelib`, Eagle `.library`, or registered In-Place directory
/// - `trove://settings[/<general|browsing|intelligence|ingest|mcp|sync>]`: opens Settings window
@MainActor
enum TroveURLSchemeRouter {
    static func isTroveURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "trove"
    }

    static func handle(_ url: URL) {
        guard isTroveURL(url) else { return }
        TroveDiagnostics.shared.log("Handling deep link: \(url.scheme ?? "")://\(url.host ?? "")", level: .info, category: .app)

        Task { @MainActor in
            await route(url)
        }
    }

    private static func route(_ url: URL) async {
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == name.lowercased() })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Boss-Key Privacy Shield blocks every content-revealing or library-mutating automation route.
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            focusMainWindow()
            return
        }

        switch host {
        case "open":
            guard let rawPath = queryValue("path"), !rawPath.isEmpty else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_path", fallback: "链接缺少资源库路径参数"),
                    severity: .warning
                )
                return
            }
            handleOpenLibrary(rawPath: rawPath)

        case "item":
            let rawId = parts.first ?? queryValue("id") ?? ""
            let itemId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !itemId.isEmpty else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_item", fallback: "链接缺少素材 ID"),
                    severity: .warning
                )
                return
            }
            await handleOpenItem(itemId: itemId)

        case "search":
            let rawQuery = queryValue("q") ?? queryValue("query") ?? parts.first ?? ""
            let scopeName = queryValue("scope")
            let mode = queryValue("mode")
            await handleSearch(query: rawQuery, scopeName: scopeName, mode: mode)

        case "collect":
            guard let rawURL = queryValue("url"), !rawURL.isEmpty else {
                focusMainWindow()
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_collect_url", fallback: "采集链接缺少 url 参数"),
                    severity: .warning
                )
                return
            }
            let tagsRaw = queryValue("tags")
            let parsedTags = tagsRaw.map { TroveFormat.parseTags($0) }
            let folderId = queryValue("folder") ?? queryValue("folderId")
            await handleCollectURL(rawURL: rawURL, tags: parsedTags, folderId: folderId)

        case "clip":
            guard let rawText = queryValue("text") ?? queryValue("content") ?? queryValue("prompt"),
                  !rawText.isEmpty
            else {
                focusMainWindow()
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_clip_text", fallback: "剪藏链接缺少 text 参数"),
                    severity: .warning
                )
                return
            }
            let title = queryValue("title") ?? queryValue("name")
            let tagsRaw = queryValue("tags")
            let parsedTags = tagsRaw.map { TroveFormat.parseTags($0) } ?? []
            let folderId = queryValue("folder") ?? queryValue("folderId")
            let sourceURL = queryValue("url") ?? queryValue("source")
            await handleClipText(
                rawText: rawText,
                title: title,
                tags: parsedTags,
                folderId: folderId,
                sourceURL: sourceURL
            )

        case "capture":
            let mode = TroveSystemIngestActions.CaptureMode(rawQueryValue: queryValue("mode") ?? parts.first)
            let folderId = queryValue("folder") ?? queryValue("folderId")
            await handleCapture(mode: mode, folderId: folderId)

        case "scope":
            let scopeName = (parts.first ?? queryValue("name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let scopeArg = parts.count > 1 ? parts[1] : (queryValue("id") ?? queryValue("value"))
            guard !scopeName.isEmpty else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_scope", fallback: "链接缺少视图范围参数"),
                    severity: .warning
                )
                return
            }
            await handleSwitchScope(name: scopeName, argument: scopeArg)

        case "settings":
            let tabName = (parts.first ?? queryValue("tab") ?? "").lowercased()
            let tab = parseSettingsTab(tabName) ?? .general
            WorkspaceWindowManager.shared.activeAppState.openSettings(tab: tab)

        default:
            WorkspaceWindowManager.shared.activeAppState.showToast(
                TroveL10n.f("deeplink.error.unsupported_route", fallback: "不支持的 Trove 链接路径：%@", host.isEmpty ? url.absoluteString : host),
                severity: .warning
            )
        }
    }

    private static func handleSearch(query: String, scopeName: String?, mode: String?) async {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return
        }
        focusMainWindow(for: active)

        guard active.libHandle != nil else {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return
        }

        if active.lightboxItemIdx != nil {
            active.closeLightbox()
        }
        active.compareItemIndices = nil
        active.surveyItemIndices = nil

        if let scopeName, !scopeName.isEmpty, let targetScope = parseScope(name: scopeName) {
            if case .folder(let fid) = targetScope, active.isFolderHiddenInLockedVault(fid) {
                active.showLockedVaultBlockedToast()
                return
            }
            active.setScope(targetScope)
        } else if active.scope.isNonWallScope {
            active.setScope(.all)
        }

        if let modeLower = mode?.lowercased() {
            if modeLower == "semantic" && active.searchMode != .semantic {
                active.toggleSearchMode()
            } else if (modeLower == "text" || modeLower == "keyword") && active.searchMode == .semantic {
                active.toggleSearchMode()
            }
        }

        active.searchText = query
        active.runQueryAndLayout()
        NotificationCenter.default.post(name: .troveFocusSearchField, object: NSApp.keyWindow)
    }

    private static func handleCollectURL(rawURL: String, tags: [String]?, folderId: String?) async {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return
        }
        focusMainWindow(for: active)
        _ = await TroveSystemIngestActions.collectRemoteURL(
            rawURL,
            in: active,
            targetFolderId: folderId,
            tags: tags,
            showToast: true
        )
    }

    private static func handleClipText(
        rawText: String,
        title: String?,
        tags: [String],
        folderId: String?,
        sourceURL: String?
    ) async {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return
        }
        focusMainWindow(for: active)
        _ = await TroveSystemIngestActions.clipText(
            rawText,
            in: active,
            titleOverride: title,
            targetFolderId: folderId,
            tags: tags,
            sourceURL: sourceURL,
            showToast: true
        )
    }

    private static func handleCapture(mode: TroveSystemIngestActions.CaptureMode, folderId: String?) async {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return
        }
        if mode == .clipboard {
            focusMainWindow(for: active)
        }
        let captured = await TroveSystemIngestActions.captureScreenshot(
            mode: mode,
            in: active,
            targetFolderId: folderId
        )
        if captured {
            focusMainWindow(for: active)
        }
    }

    private static func waitForActiveLibraryIfLoading(_ appState: AppState) async {
        // On cold launch via `trove://`, `openLibrary` may still be completing asynchronously.
        var attempts = 0
        while appState.isLoadingLibrary && attempts < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            attempts += 1
        }
    }

    private static func focusMainWindow(for session: AppState? = nil) {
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

    private static func handleOpenLibrary(rawPath: String) {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let stdURL = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolvedPath = stdURL.path
        guard AppState.detectLibraryKind(resolvedPath) != nil else {
            focusMainWindow()
            WorkspaceWindowManager.shared.activeAppState.showToast(
                TroveL10n.f("deeplink.error.invalid_library", fallback: "路径不是有效的 Trove 资源库：%@", stdURL.lastPathComponent),
                severity: .warning
            )
            return
        }

        let targetCanon = ImportPipelineController.canonicalNormalizedPath(stdURL)
        let mgr = WorkspaceWindowManager.shared
        if let existing = mgr.sessions.values.first(where: { session in
            !session.libraryPath.isEmpty
                && ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: session.libraryPath)) == targetCanon
        }) {
            focusMainWindow(for: existing)
            return
        }

        let active = mgr.activeAppState
        if active.libHandle != nil && !active.libraryPath.isEmpty {
            _ = mgr.openNewWindow(libraryPath: resolvedPath)
            NSApp.troveActivate()
        } else {
            focusMainWindow(for: active)
            active.openLibrary(path: resolvedPath)
        }
    }

    private static func handleOpenItem(itemId: String) async {
        let mgr = WorkspaceWindowManager.shared
        let active = mgr.activeAppState
        await waitForActiveLibraryIfLoading(active)

        if active.libHandle != nil, let idx = active.itemIndex(forItemId: itemId) {
            focusMainWindow(for: active)
            if active.isItemHiddenInLockedVault(itemIdx: idx) {
                active.showLockedVaultBlockedToast()
                return
            }
            active.compareItemIndices = nil
            active.surveyItemIndices = nil
            active.revealAndSelectItem(itemId: itemId)
            active.openLightbox(itemIdx: idx)
            return
        }

        for session in mgr.sessions.values where session !== active && session.libHandle != nil {
            if let idx = session.itemIndex(forItemId: itemId) {
                focusMainWindow(for: session)
                if session.isItemHiddenInLockedVault(itemIdx: idx) {
                    session.showLockedVaultBlockedToast()
                    return
                }
                session.compareItemIndices = nil
                session.surveyItemIndices = nil
                session.revealAndSelectItem(itemId: itemId)
                session.openLightbox(itemIdx: idx)
                return
            }
        }

        focusMainWindow(for: active)
        if active.libHandle == nil {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
        } else {
            active.showToast(
                TroveL10n.f("deeplink.error.item_not_found", fallback: "未在当前资源库中找到素材 %@", itemId),
                severity: .warning
            )
        }
    }

    private static func handleSwitchScope(name: String, argument: String?) async {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        focusMainWindow(for: active)

        guard active.libHandle != nil else {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return
        }

        guard let target = parseScope(name: name, argument: argument) else {
            active.showToast(
                TroveL10n.f("deeplink.error.unknown_scope", fallback: "不支持的视图范围：%@", name),
                severity: .warning
            )
            return
        }

        if case .folder(let fid) = target, active.isFolderHiddenInLockedVault(fid) {
            active.showLockedVaultBlockedToast()
            return
        }

        if active.lightboxItemIdx != nil {
            active.closeLightbox()
        }
        active.compareItemIndices = nil
        active.surveyItemIndices = nil
        active.setScope(target)
    }

    nonisolated static func parseScope(name: String, argument: String? = nil) -> SidebarScope? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let arg = argument?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "all": return .all
        case "inbox": return .inbox
        case "unfiled": return .unfiled
        case "untagged": return .untagged
        case "missing": return .missing
        case "cloudonly", "cloud-only", "cloud_only": return .cloudOnly
        case "trash", "hidden": return .trash
        case "pick", "picked", "triagepick", "triage-pick", "triage_pick": return .triagePick
        case "reject", "rejected", "triagereject", "triage-reject", "triage_reject": return .triageReject
        case "stacks", "stack": return .stacks
        case "people", "faces": return .people
        case "moodboards", "moodboard": return .moodboards
        case "folder":
            guard let arg, !arg.isEmpty else { return nil }
            return .folder(arg)
        case "tag":
            guard let arg, !arg.isEmpty else { return nil }
            return .tag(arg)
        case "smart", "smartfolder", "smart-folder", "smart_folder":
            guard let arg, !arg.isEmpty else { return nil }
            return .smartFolder(arg)
        case "person":
            guard let arg, !arg.isEmpty else { return nil }
            return .person(arg)
        default:
            return nil
        }
    }

    private nonisolated static func parseSettingsTab(_ raw: String) -> SettingsTab? {
        switch raw {
        case "general": return .general
        case "browsing", "canvas": return .browsing
        case "intelligence", "ai": return .intelligence
        case "ingest", "capture", "watch": return .ingest
        case "mcp", "agents": return .mcp
        case "sync", "icloud": return .sync
        default: return nil
        }
    }
}

// MARK: - 4. `.trovepack` / `.eaglepack` Finder Open Handler

@MainActor
enum TroveAssetPackHandler {
    static func isAssetPackURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "trovepack" || ext == "eaglepack"
    }

    static func handleOpenedPackURLs(_ urls: [URL]) {
        let packURLs = urls.filter { isAssetPackURL($0) }
        guard let first = packURLs.first else { return }

        NSApp.troveActivate()
        let active = WorkspaceWindowManager.shared.activeAppState
        let isTrovePack = first.pathExtension.lowercased() == "trovepack"
        let displayTitle = packURLs.count == 1
            ? first.lastPathComponent
            : TroveL10n.f("pack.open.multi_title", fallback: "%@ 等 %d 个素材包", first.lastPathComponent, packURLs.count)

        let canMergeIntoCurrent = (active.libHandle != nil && active.libraryKind == .troveManaged && active.isWritable)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isTrovePack
            ? TroveL10n.f("pack.open.trovepack_title", fallback: "打开 Trove 素材包「%@」", displayTitle)
            : TroveL10n.f("pack.open.eaglepack_title", fallback: "打开 Eagle 素材包「%@」", displayTitle)

        if canMergeIntoCurrent {
            alert.informativeText = TroveL10n.f(
                "lifecycle.s2.pack.merge_or_new_info",
                fallback: "可将素材包内的条目、标签与文件夹直接解包合并到当前资源库「%@」，或解包为独立的 .trovelib 资源库。",
                active.libraryName
            )
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_merge", fallback: "解包并合并到当前资源库"))
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_standalone", fallback: "解包为独立资源库…"))
            alert.addButton(withTitle: TroveL10n.t("pack.open.import_current", fallback: "导入当前资源库"))
            alert.addButton(withTitle: TroveL10n.t("action.cancel", fallback: "取消"))

            let resp = alert.runModal()
            switch resp {
            case .alertFirstButtonReturn:
                unpackPacksIntoCurrentLibrary(packURLs, appState: active)
            case .alertSecondButtonReturn:
                unpackPacksIntoNewLibrary(packURLs, appState: active)
            case .alertThirdButtonReturn:
                active.importExternalURLs(packURLs, targetFolderId: nil, preserveFolderStructure: true)
            default:
                break
            }
        } else {
            let reasonLine: String
            if active.libHandle == nil {
                reasonLine = TroveL10n.t("lifecycle.s2.pack.info.no_library", fallback: "可将此素材包直接解包为独立的 .trovelib 资源库并在 Trove 中打开。")
            } else if active.libraryKind != .troveManaged {
                reasonLine = TroveL10n.f(
                    "lifecycle.s2.pack.info.non_managed",
                    fallback: "当前打开的是「%@」，可将素材包解包为独立的 .trovelib 资源库，或作为归档文件导入。",
                    active.libraryKind.displayName
                )
            } else {
                reasonLine = TroveL10n.f(
                    "lifecycle.s2.pack.info.read_only",
                    fallback: "当前资源库暂不可写入（%@）。可将此素材包解包为独立的 .trovelib 资源库。",
                    active.readOnlyReasonMessage
                )
            }
            alert.informativeText = reasonLine
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_standalone", fallback: "解包为独立资源库…"))
            if active.libHandle != nil && active.isWritable {
                alert.addButton(withTitle: TroveL10n.t("pack.open.import_current", fallback: "导入当前资源库"))
            }
            alert.addButton(withTitle: TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
            alert.addButton(withTitle: TroveL10n.t("action.cancel", fallback: "取消"))

            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                unpackPacksIntoNewLibrary(packURLs, appState: active)
            } else if active.libHandle != nil && active.isWritable && resp == .alertSecondButtonReturn {
                active.importExternalURLs(packURLs, targetFolderId: nil, preserveFolderStructure: true)
            } else if (active.libHandle != nil && active.isWritable && resp == .alertThirdButtonReturn)
                || (!(active.libHandle != nil && active.isWritable) && resp == .alertSecondButtonReturn)
            {
                NSWorkspace.shared.activateFileViewerSelecting(packURLs)
            }
        }
    }

    private static func unpackPacksIntoCurrentLibrary(_ packURLs: [URL], appState: AppState) {
        guard let lib = appState.libHandle, appState.libraryKind == .troveManaged else {
            appState.showToast(
                TroveL10n.t("lifecycle.s2.pack.toast.non_native_library", fallback: "当前资源库不是原生 .trovelib，请解包为独立资源库"),
                severity: .warning
            )
            return
        }
        guard appState.guardWritableForLibraryMutation() else { return }

        appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.merging", fallback: "正在解包合并 %lld 个素材包…", packURLs.count))
        let wq = appState.writeQueue
        let paths = packURLs.map(\.path)
        Task { @MainActor [weak appState] in
            var totalImported = 0
            var totalSkipped = 0
            var totalFolders = 0
            var errors: [String] = []

            for p in paths {
                let res: [String: Any]? = await withCheckedContinuation { cont in
                    wq.async {
                        cont.resume(returning: lib.importAssetPack(path: p, merge: true, dstPath: nil, dryRun: false))
                    }
                }
                if (res?["status"] as? String) == "success",
                   let d = res?["data"] as? [String: Any]
                {
                    totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                    totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                    totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                } else {
                    let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed_short", fallback: "解包失败")
                    errors.append("\(URL(fileURLWithPath: p).lastPathComponent): \(err)")
                }
            }

            guard let appState, appState.libHandle === lib else { return }
            if totalImported > 0 || totalFolders > 0 {
                appState.reloadLibrary()
            }
            if errors.isEmpty {
                appState.showToast(
                    TroveL10n.f(
                        "lifecycle.s2.pack.toast.merged_done",
                        fallback: "已解包合并：新增 %lld 项素材、%lld 个文件夹（跳过重复 %lld 项）",
                        totalImported,
                        totalFolders,
                        totalSkipped
                    ),
                    severity: .success
                )
            } else {
                appState.showToast(
                    TroveL10n.f(
                        "lifecycle.s2.pack.toast.merge_partial_fail",
                        fallback: "素材包解包部分失败（成功 %lld 项）：%@",
                        totalImported,
                        errors.first ?? ""
                    ),
                    severity: .warning
                )
            }
        }
    }

    private static func unpackPacksIntoNewLibrary(_ packURLs: [URL], appState: AppState) {
        guard let first = packURLs.first else { return }
        let baseName = first.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.title = TroveL10n.t("lifecycle.s2.pack.panel.title", fallback: "选择新 .trovelib 资源库保存位置")
        panel.prompt = TroveL10n.t("lifecycle.s2.pack.panel.prompt", fallback: "解包并打开")
        panel.nameFieldStringValue = "\(baseName).trovelib"
        panel.directoryURL = first.deletingLastPathComponent()
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let rawURL = panel.url else { return }
        let dstURL: URL = rawURL.pathExtension.lowercased() == "trovelib"
            ? rawURL
            : rawURL.appendingPathExtension("trovelib")
        let dstPath = dstURL.standardizedFileURL.path
        let libName = dstURL.deletingPathExtension().lastPathComponent
        let paths = packURLs.map(\.path)
        let activeLib = appState.libHandle

        appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.unpacking_new", fallback: "正在解包为独立资源库「%@」…", libName))
        Task { @MainActor [weak appState] in
            let outcome: (imported: Int, skipped: Int, folders: Int, error: String?) = await Task.detached(priority: .userInitiated) {
                var totalImported = 0
                var totalSkipped = 0
                var totalFolders = 0

                if let activeLib {
                    for (idx, p) in paths.enumerated() {
                        let res = activeLib.importAssetPack(path: p, merge: idx > 0, dstPath: dstPath, dryRun: false)
                        if (res?["status"] as? String) == "success",
                           let d = res?["data"] as? [String: Any]
                        {
                            totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                            totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                            totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                        } else {
                            let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed", fallback: "解包素材包失败")
                            return (totalImported, totalSkipped, totalFolders, err)
                        }
                    }
                    return (totalImported, totalSkipped, totalFolders, nil)
                }

                // No active library open yet: bootstrap destination .trovelib, open temporary handle, and unpack into it.
                if !FileManager.default.fileExists(atPath: dstPath) {
                    let created = TroveLibraryHandle.createManagedLibrary(path: dstPath, name: libName)
                    if (created?["status"] as? String) != "success" {
                        let err = (created?["error"] as? String) ?? (created?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.create_dest_failed", fallback: "无法创建目标资源库")
                        return (0, 0, 0, err)
                    }
                }
                guard let tempLib = TroveLibraryHandle(path: dstPath, cacheDir: nil) else {
                    return (0, 0, 0, TroveL10n.t("lifecycle.s2.pack.err.open_dest_failed", fallback: "无法打开新建目标资源库"))
                }
                for p in paths {
                    let res = tempLib.importAssetPack(path: p, merge: true, dstPath: nil, dryRun: false)
                    if (res?["status"] as? String) == "success",
                       let d = res?["data"] as? [String: Any]
                    {
                        totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                        totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                        totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                    } else {
                        let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed", fallback: "解包素材包失败")
                        return (totalImported, totalSkipped, totalFolders, err)
                    }
                }
                return (totalImported, totalSkipped, totalFolders, nil)
            }.value

            guard let appState else { return }
            if let err = outcome.error {
                appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.unpack_failed", fallback: "解包素材包失败：%@", err), severity: .warning)
                return
            }
            appState.openLibrary(path: dstPath)
            appState.showToast(
                TroveL10n.f(
                    "lifecycle.s2.pack.toast.unpacked_new_done",
                    fallback: "已解包 %lld 项素材、%lld 个文件夹至「%@」",
                    outcome.imported,
                    outcome.folders,
                    libName
                ),
                severity: .success
            )
        }
    }
}

// MARK: - 5. Single-Bundle `trove` CLI Installer (`/usr/local/bin/trove` or `~/.local/bin/trove`)

enum TroveCLIInstallLocation: String, CaseIterable, Identifiable, Sendable {
    case userLocalBin = "user_local"
    case usrLocalBin = "usr_local"

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .userLocalBin: return "~/.local/bin/trove"
        case .usrLocalBin: return "/usr/local/bin/trove"
        }
    }

    var shortLabel: String {
        switch self {
        case .userLocalBin: return "~/.local/bin"
        case .usrLocalBin: return "/usr/local/bin"
        }
    }

    var targetURL: URL {
        switch self {
        case .userLocalBin:
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/bin/trove")
                .standardizedFileURL
        case .usrLocalBin:
            return URL(fileURLWithPath: "/usr/local/bin/trove").standardizedFileURL
        }
    }

    var parentDirectoryURL: URL {
        targetURL.deletingLastPathComponent()
    }
}

enum TroveCLIInstallStatus: Equatable, Sendable {
    case installed(linkPath: String, targetPath: String)
    case installedOtherTrove(linkPath: String, targetPath: String)
    case conflictNonTrove(linkPath: String)
    case notInstalled

    var isInstalledForTrove: Bool {
        switch self {
        case .installed, .installedOtherTrove: return true
        case .conflictNonTrove, .notInstalled: return false
        }
    }
}

/// Manages one-click symlink installation / uninstallation of the bundled sibling `trove` CLI binary
/// (`Bundle.main.executableURL` parent directory `/trove`) into `/usr/local/bin/trove` or `~/.local/bin/trove`.
/// Never overwrites or removes unrelated non-Trove binaries.
@MainActor
final class TroveCLIInstaller: ObservableObject {
    static let shared = TroveCLIInstaller()

    private static let locationDefaultsKey = "trove.v095.cliInstallLocation"

    @Published var selectedLocation: TroveCLIInstallLocation {
        didSet {
            guard selectedLocation != oldValue else { return }
            UserDefaults.standard.set(selectedLocation.rawValue, forKey: Self.locationDefaultsKey)
            refreshStatus()
        }
    }

    @Published private(set) var status: TroveCLIInstallStatus = .notInstalled
    @Published private(set) var isBundledCLIAvailable: Bool = false
    @Published private(set) var bundledCLIPath: String = ""
    @Published private(set) var lastMessage: String? = nil
    @Published private(set) var lastMessageIsError: Bool = false
    @Published private(set) var copiedCommandFeedback: Bool = false

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.locationDefaultsKey) ?? ""
        self.selectedLocation = TroveCLIInstallLocation(rawValue: raw) ?? .userLocalBin
        refreshStatus()
    }

    nonisolated static func resolvedBundledCLIURL(executableURL: URL? = Bundle.main.executableURL) -> URL {
        if let execDir = executableURL?.standardizedFileURL.deletingLastPathComponent() {
            return execDir.appendingPathComponent("trove").standardizedFileURL
        }
        return URL(fileURLWithPath: "/Applications/TroveNative.app/Contents/MacOS/trove")
    }

    nonisolated static func inspectStatus(
        at location: TroveCLIInstallLocation,
        expectedBundledCLIURL: URL
    ) -> TroveCLIInstallStatus {
        let fm = FileManager.default
        let targetPath = location.targetURL.path
        let expectedPath = expectedBundledCLIURL.standardizedFileURL.path

        // Check lstat (handles broken symlinks too, whereas fileExists returns false for dangling links).
        var st = stat()
        guard lstat(targetPath, &st) == 0 else {
            return .notInstalled
        }

        let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
        if isSymlink, let rawDest = try? fm.destinationOfSymbolicLink(atPath: targetPath) {
            let resolvedDest: String = {
                if rawDest.hasPrefix("/") {
                    return URL(fileURLWithPath: rawDest).standardizedFileURL.path
                }
                return URL(fileURLWithPath: rawDest, relativeTo: location.parentDirectoryURL).standardizedFileURL.path
            }()
            if resolvedDest == expectedPath {
                return .installed(linkPath: targetPath, targetPath: resolvedDest)
            }
            if isTroveManagedCLITarget(resolvedDest) {
                return .installedOtherTrove(linkPath: targetPath, targetPath: resolvedDest)
            }
            return .conflictNonTrove(linkPath: targetPath)
        }
        return .conflictNonTrove(linkPath: targetPath)
    }

    private nonisolated static func isTroveManagedCLITarget(_ resolvedPath: String) -> Bool {
        let lower = resolvedPath.lowercased()
        return (lower.contains("trove.app/contents/macos/trove") || lower.contains("trovenative.app/contents/macos/trove"))
            && URL(fileURLWithPath: resolvedPath).lastPathComponent == "trove"
    }

    func refreshStatus() {
        let bundled = Self.resolvedBundledCLIURL()
        bundledCLIPath = bundled.path
        isBundledCLIAvailable = FileManager.default.isExecutableFile(atPath: bundled.path)
        status = Self.inspectStatus(at: selectedLocation, expectedBundledCLIURL: bundled)
    }

    var isSelectedLocationInPATH: Bool {
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let targetDir = selectedLocation.parentDirectoryURL.standardizedFileURL.path
        return pathEnv.split(separator: ":").contains { entry in
            URL(fileURLWithPath: (String(entry) as NSString).expandingTildeInPath).standardizedFileURL.path == targetDir
        }
    }

    func installShellCommand(for location: TroveCLIInstallLocation? = nil) -> String {
        let loc = location ?? selectedLocation
        let src = shellQuote(bundledCLIPath.isEmpty ? Self.resolvedBundledCLIURL().path : bundledCLIPath)
        let dst = shellQuote(loc.targetURL.path)
        let dir = shellQuote(loc.parentDirectoryURL.path)
        if loc == .usrLocalBin && !FileManager.default.isWritableFile(atPath: loc.parentDirectoryURL.path) {
            return "sudo mkdir -p \(dir) && sudo ln -sf \(src) \(dst)"
        }
        return "mkdir -p \(dir) && ln -sf \(src) \(dst)"
    }

    func copyInstallCommand(appState: AppState? = nil) {
        let cmd = installShellCommand()
        TrovePasteboard.copy(cmd)
        copiedCommandFeedback = true
        lastMessageIsError = false
        lastMessage = TroveL10n.t("cli.toast.copied_cmd", fallback: "已复制 trove CLI 安装命令")
        appState?.showToast(lastMessage ?? "")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedCommandFeedback = false
        }
    }

    @discardableResult
    func install(appState: AppState? = nil) -> Bool {
        refreshStatus()
        guard isBundledCLIAvailable else {
            let msg = TroveL10n.t(
                "cli.err.not_bundled",
                fallback: "当前应用包未内置同级 trove CLI 可执行文件，可使用下方命令或安装正式发行包"
            )
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }

        if case .conflictNonTrove(let conflictPath) = status {
            let msg = TroveL10n.f(
                "cli.err.conflict",
                fallback: "目标位置已存在非 Trove 文件（%@），已拒绝覆盖",
                conflictPath
            )
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }

        let fm = FileManager.default
        let dirURL = selectedLocation.parentDirectoryURL
        let linkURL = selectedLocation.targetURL

        if selectedLocation == .usrLocalBin {
            var isDir: ObjCBool = false
            let dirExists = fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue
            let writable = dirExists ? fm.isWritableFile(atPath: dirURL.path) : fm.isWritableFile(atPath: "/usr/local")
            if !writable {
                let msg = TroveL10n.t(
                    "cli.err.need_sudo",
                    fallback: "写入 /usr/local/bin 需要管理员权限：请复制下方安装命令在终端执行，或切换至免权限的 ~/.local/bin"
                )
                lastMessageIsError = true
                lastMessage = msg
                appState?.showToast(msg, severity: .warning)
                return false
            }
        }

        do {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            var st = stat()
            if lstat(linkURL.path, &st) == 0 {
                try fm.removeItem(at: linkURL)
            }
            try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: bundledCLIPath)
            refreshStatus()
            let msg = TroveL10n.f(
                "cli.toast.installed",
                fallback: "已安装 trove 命令行工具至 %@",
                selectedLocation.displayLabel
            )
            lastMessageIsError = false
            lastMessage = msg
            appState?.showToast(msg, severity: .success)
            TroveDiagnostics.shared.log("Installed trove CLI symlink at \(linkURL.path)", level: .info, category: .app)
            return true
        } catch {
            let msg = TroveL10n.f("cli.err.install_failed", fallback: "安装 trove CLI 失败：%@", error.localizedDescription)
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }
    }

    @discardableResult
    func uninstall(appState: AppState? = nil) -> Bool {
        refreshStatus()
        guard status.isInstalledForTrove else {
            let msg = TroveL10n.t("cli.err.not_installed", fallback: "当前位置未检测到 Trove 安装的 CLI 符号链接")
            lastMessageIsError = false
            lastMessage = msg
            return false
        }
        let linkURL = selectedLocation.targetURL
        do {
            try FileManager.default.removeItem(at: linkURL)
            refreshStatus()
            let msg = TroveL10n.f(
                "cli.toast.uninstalled",
                fallback: "已卸载 %@",
                selectedLocation.displayLabel
            )
            lastMessageIsError = false
            lastMessage = msg
            appState?.showToast(msg, severity: .info)
            TroveDiagnostics.shared.log("Uninstalled trove CLI symlink at \(linkURL.path)", level: .info, category: .app)
            return true
        } catch {
            let msg = TroveL10n.f("cli.err.uninstall_failed", fallback: "卸载 trove CLI 失败：%@", error.localizedDescription)
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }
    }

    private func shellQuote(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "$", with: "\\$")
        escaped = escaped.replacingOccurrences(of: "`", with: "\\`")
        return "\"\(escaped)\""
    }
}
