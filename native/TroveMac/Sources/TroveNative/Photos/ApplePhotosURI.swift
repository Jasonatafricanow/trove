import CryptoKit
import Foundation

/// Pure value helpers for Trove's virtual Apple Photos asset & album URIs.
///
/// Virtual URIs have the form:
///   `apple-photos://asset/<PHAsset.localIdentifier>`
/// and never point to raw files inside `~/Pictures/Photos Library.photoslibrary`.
enum ApplePhotosURI {
    static let sourceProviderKey = "apple_photos"
    static let assetSchemePrefix = "apple-photos://asset/"
    static let albumSchemePrefix = "apple-photos://album/"
    static let smartSchemePrefix = "apple-photos://smart/"

    @inline(__always)
    static func isApplePhotosPath(_ raw: String?) -> Bool {
        localIdentifier(from: raw) != nil
    }

    @inline(__always)
    static func localIdentifier(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix(assetSchemePrefix) {
            let id = String(raw.dropFirst(assetSchemePrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }
        // Defensively handle paths wrapped via `URL(fileURLWithPath:)` where `//` collapsed to `/`.
        if let range = raw.range(of: "apple-photos://asset/") {
            let id = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }
        if let range = raw.range(of: "apple-photos:/asset/") {
            let id = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }
        return nil
    }

    @inline(__always)
    static func localIdentifier(fromURL url: URL) -> String? {
        localIdentifier(from: url.absoluteString) ?? localIdentifier(from: url.path)
    }

    @inline(__always)
    static func uri(forLocalIdentifier localId: String) -> String {
        assetSchemePrefix + localId
    }

    /// Deterministic stable Trove catalog asset ID (`ap_<16 lowercase hex chars>`) derived from `PHAsset.localIdentifier`.
    static func deterministicAssetId(forLocalIdentifier localId: String) -> String {
        let digest = SHA256.hash(data: Data(localId.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "ap_\(hex)"
    }

    /// Deterministic stable Trove folder ID (`apf_<16 lowercase hex chars>`) derived from an album/smart-album key.
    static func deterministicAlbumFolderId(forKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "apf_\(hex)"
    }

    /// Split an Apple Photos original filename into `(stem, normalizedLowercaseExt)`.
    static func splitFilename(_ filename: String?, fallbackIsVideo: Bool) -> (stem: String, ext: String) {
        let trimmed = (filename ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let url = URL(fileURLWithPath: trimmed)
            let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty && !ext.isEmpty {
                return (stem, ext)
            }
            if !stem.isEmpty {
                return (stem, fallbackIsVideo ? "mov" : "heic")
            }
        }
        return (fallbackIsVideo ? "Video" : "Photo", fallbackIsVideo ? "mov" : "heic")
    }
}

/// Which representation of an edited Apple Photos asset to display or export.
enum ApplePhotosVersionMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case edited = "edited"
    case original = "original"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .edited:
            return TroveL10n.t("apple_photos.version.edited", fallback: "已编辑")
        case .original:
            return TroveL10n.t("apple_photos.version.original", fallback: "原片")
        }
    }

    var description: String {
        switch self {
        case .edited:
            return TroveL10n.t("apple_photos.version.edited_desc", fallback: "显示在 Apple「照片」中裁剪、调色或修图后的当前版本")
        case .original:
            return TroveL10n.t("apple_photos.version.original_desc", fallback: "查看或导出未经过「照片」非破坏性编辑的原始拍摄文件")
        }
    }
}

/// Authorization status wrapper (decoupled from `Photos.PHAuthorizationStatus` for Verify/UI ergonomics).
enum ApplePhotosAuthState: String, Equatable, Hashable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    var canReadLibrary: Bool {
        self == .authorized || self == .limited
    }

    var statusLabel: String {
        switch self {
        case .notDetermined:
            return TroveL10n.t("apple_photos.auth.not_determined", fallback: "尚未授权访问「照片」")
        case .authorized:
            return TroveL10n.t("apple_photos.auth.authorized", fallback: "已获得系统「照片」只读访问权限")
        case .limited:
            return TroveL10n.t("apple_photos.auth.limited", fallback: "已获得部分「照片」访问权限")
        case .denied:
            return TroveL10n.t("apple_photos.auth.denied", fallback: "「照片」访问权限已被拒绝")
        case .restricted:
            return TroveL10n.t("apple_photos.auth.restricted", fallback: "系统策略限制访问「照片」")
        }
    }
}

/// Per-asset Apple Photos metadata decoded from `itemDetailDict["applePhotos"]`.
struct ApplePhotosItemMeta: Equatable, Hashable, Sendable {
    let localId: String
    let originalFilename: String?
    let uti: String?
    let mediaType: String
    let subtypes: [String]
    let isFavorite: Bool
    let isCloudOnly: Bool
    let hasAdjustments: Bool
    let isLivePhoto: Bool
    let isRaw: Bool

    static func parse(from detail: [String: Any]?) -> ApplePhotosItemMeta? {
        guard let ap = detail?["applePhotos"] as? [String: Any],
              let localId = ap["localId"] as? String,
              !localId.isEmpty
        else { return nil }
        return ApplePhotosItemMeta(
            localId: localId,
            originalFilename: ap["originalFilename"] as? String,
            uti: ap["uti"] as? String,
            mediaType: (ap["mediaType"] as? String) ?? "image",
            subtypes: (ap["subtypes"] as? [String]) ?? [],
            isFavorite: (ap["isFavorite"] as? Bool) ?? false,
            isCloudOnly: (ap["isCloudOnly"] as? Bool) ?? false,
            hasAdjustments: (ap["hasAdjustments"] as? Bool) ?? false,
            isLivePhoto: (ap["isLivePhoto"] as? Bool) ?? false,
            isRaw: (ap["isRaw"] as? Bool) ?? false
        )
    }
}

/// Lightweight album summary for Wizard preflight and Phase 2 Selective Album Import.
struct ApplePhotosAlbumSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let localIdentifier: String
    let title: String
    let assetCount: Int
    let isSmartAlbum: Bool
    let sfSymbol: String
}

/// Summary statistics from scanning or syncing the macOS Photos library.
struct ApplePhotosLibrarySnapshotSummary: Equatable, Sendable {
    let totalAssets: Int
    let photoCount: Int
    let videoCount: Int
    let livePhotoCount: Int
    let localCount: Int
    let cloudOnlyCount: Int
    let adjustedCount: Int
    let albumCount: Int
    let localBytes: Int64
    let cloudOnlyBytes: Int64
}
