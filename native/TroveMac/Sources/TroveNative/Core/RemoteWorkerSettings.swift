import Foundation
import Security

/// Persisted client settings for offloading VLM tagging, Embedding, and Rerank
/// to an external LAN GPU Worker (or Cloud API fallback), keeping macOS clients
/// thin and memory-flat on 8 GB / older Apple Silicon & Intel Macs.
///
/// Sensitive credentials (`lanWorkerToken` and `cloudAPIToken`) are stored exclusively
/// in macOS Keychain and stripped from `remote-worker-config.json`.
enum RemoteWorkerMode: String, Codable, CaseIterable, Sendable {
    case lanWorker = "lan_worker"
    case cloudApi = "cloud_api"
    case disabled = "disabled"
}

struct RemoteWorkerSettings: Codable, Equatable, Sendable {
    var mode: RemoteWorkerMode = .disabled
    var lanWorkerURL: String = "http://127.0.0.1:8790"
    var lanWorkerToken: String = ""
    var cloudAPIURL: String = ""
    var cloudAPIToken: String = ""
    var cloudFallbackEnabled: Bool = true
    var timeoutMs: Int = 30_000

    private static let keychainService = "com.trove.native.remote.worker"
    private static let lanWorkerTokenAccount = "lan_worker_token"
    private static let cloudAPITokenAccount = "cloud_api_token"

    enum CodingKeys: String, CodingKey {
        case mode
        case lanWorkerURL
        case lanWorkerToken
        case cloudAPIURL
        case cloudAPIToken
        case cloudFallbackEnabled
        case timeoutMs
    }

    init(
        mode: RemoteWorkerMode = .disabled,
        lanWorkerURL: String = "http://127.0.0.1:8790",
        lanWorkerToken: String = "",
        cloudAPIURL: String = "",
        cloudAPIToken: String = "",
        cloudFallbackEnabled: Bool = true,
        timeoutMs: Int = 30_000
    ) {
        self.mode = mode
        self.lanWorkerURL = lanWorkerURL
        self.lanWorkerToken = lanWorkerToken
        self.cloudAPIURL = cloudAPIURL
        self.cloudAPIToken = cloudAPIToken
        self.cloudFallbackEnabled = cloudFallbackEnabled
        self.timeoutMs = timeoutMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(RemoteWorkerMode.self, forKey: .mode) ?? .disabled
        lanWorkerURL = try container.decodeIfPresent(String.self, forKey: .lanWorkerURL) ?? "http://127.0.0.1:8790"
        lanWorkerToken = try container.decodeIfPresent(String.self, forKey: .lanWorkerToken) ?? ""
        cloudAPIURL = try container.decodeIfPresent(String.self, forKey: .cloudAPIURL) ?? ""
        cloudAPIToken = try container.decodeIfPresent(String.self, forKey: .cloudAPIToken) ?? ""
        cloudFallbackEnabled = try container.decodeIfPresent(Bool.self, forKey: .cloudFallbackEnabled) ?? true
        timeoutMs = try container.decodeIfPresent(Int.self, forKey: .timeoutMs) ?? 30_000
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(lanWorkerURL, forKey: .lanWorkerURL)
        // Strip secrets from JSON persistence; tokens are stored exclusively in macOS Keychain.
        try container.encode(cloudAPIURL, forKey: .cloudAPIURL)
        try container.encode(cloudFallbackEnabled, forKey: .cloudFallbackEnabled)
        try container.encode(timeoutMs, forKey: .timeoutMs)
    }

    static let `default` = RemoteWorkerSettings()

    static func configFileURL() -> URL {
        TrovePaths.appSupportDir().appendingPathComponent("remote-worker-config.json")
    }

    // MARK: - Keychain Token Persistence

    private static func loadKeychainToken(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private static func saveKeychainToken(_ token: String, account: String) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return true
        }
        guard let data = trimmed.data(using: .utf8) else { return false }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func clearTokensFromKeychain() {
        for account in [lanWorkerTokenAccount, cloudAPITokenAccount] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    // MARK: - Load & Save with Transparent Legacy Plaintext Migration

    static func load() -> RemoteWorkerSettings {
        let url = configFileURL()
        var settings: RemoteWorkerSettings
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(RemoteWorkerSettings.self, from: data)
        {
            settings = decoded
        } else {
            settings = .default
        }

        let legacyLanToken = settings.lanWorkerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyCloudToken = settings.cloudAPIToken.trimmingCharacters(in: .whitespacesAndNewlines)
        var shouldScrubLegacyJSON = false

        if let kcLan = loadKeychainToken(account: lanWorkerTokenAccount), !kcLan.isEmpty {
            settings.lanWorkerToken = kcLan
            if !legacyLanToken.isEmpty {
                shouldScrubLegacyJSON = true
            }
        } else if !legacyLanToken.isEmpty {
            if saveKeychainToken(legacyLanToken, account: lanWorkerTokenAccount) {
                settings.lanWorkerToken = legacyLanToken
                shouldScrubLegacyJSON = true
            }
        } else {
            settings.lanWorkerToken = ""
        }

        if let kcCloud = loadKeychainToken(account: cloudAPITokenAccount), !kcCloud.isEmpty {
            settings.cloudAPIToken = kcCloud
            if !legacyCloudToken.isEmpty {
                shouldScrubLegacyJSON = true
            }
        } else if !legacyCloudToken.isEmpty {
            if saveKeychainToken(legacyCloudToken, account: cloudAPITokenAccount) {
                settings.cloudAPIToken = legacyCloudToken
                shouldScrubLegacyJSON = true
            }
        } else {
            settings.cloudAPIToken = ""
        }

        if shouldScrubLegacyJSON {
            _ = settings.writeSanitizedConfigFile()
        }
        return settings
    }

    @discardableResult
    private func writeSanitizedConfigFile() -> Bool {
        var sanitized = self
        sanitized.lanWorkerToken = ""
        sanitized.cloudAPIToken = ""
        let url = Self.configFileURL()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(sanitized) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func save() -> Bool {
        let lanSaved = Self.saveKeychainToken(lanWorkerToken, account: Self.lanWorkerTokenAccount)
        let cloudSaved = Self.saveKeychainToken(cloudAPIToken, account: Self.cloudAPITokenAccount)
        let configSaved = writeSanitizedConfigFile()
        return lanSaved && cloudSaved && configSaved
    }
}
