import Accelerate
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Foundation

// MARK: - 1. Video Watch Footprint Tracker

/// Tracks real wall-clock video playback and commits compact watch statistics to SQLite
/// via `workflow_mutate("watch_stats.record")` off the main thread.
///
/// Counting policy:
/// - Accumulates real monotonic wall-clock seconds while `isPlaying == true`, ignoring
///   scrubbing jumps and idle stalls so seeking never inflates play counts.
/// - Counts one play (`incrementPlay: true`) once cumulative watched time in the session reaches
///   `min(5.0, max(1.5, duration * 0.25))` seconds.
/// - Flushes additional watched seconds (`incrementPlay: false`) on pause, periodic checkpoints,
///   asset switch, or session end.
@MainActor
final class VideoWatchTracker: ObservableObject {
    static let shared = VideoWatchTracker()

    struct WatchStat: Codable, Equatable, Sendable {
        let playCount: Int
        let lastViewedAtMs: Int64
        let watchSeconds: Int

        enum CodingKeys: String, CodingKey {
            case playCount = "pc"
            case lastViewedAtMs = "lv"
            case watchSeconds = "ws"
        }
    }

    @Published private(set) var statsByItemId: [String: WatchStat] = [:]

    private static let periodicCheckpointSeconds: Double = 15.0
    private static let maxValidTickWallDelta: Double = 2.5

    private let ioQueue = DispatchQueue(label: "com.trove.native.watchstats.io", qos: .utility)

    private var activeItemId: String? = nil
    private var activeDuration: Double = 0
    private var accumulatedWatchedSeconds: Double = 0
    private var unflushedWatchedSeconds: Double = 0
    private var countedPlay: Bool = false
    private var lastTickUptime: TimeInterval? = nil
    private var lastPlayheadSeconds: Double? = nil

    private init() {}

    /// Returns the cached watch stat for `itemId` if known.
    func stat(for itemId: String) -> WatchStat? {
        statsByItemId[itemId]
    }

    /// Loads all persisted watch stats from Rust SQLite (`workflow_get("watch_stats")`) off-main.
    func reloadStats(lib: TroveLibraryHandle?) {
        guard let lib else {
            statsByItemId = [:]
            return
        }
        ioQueue.async { [weak self] in
            let loaded = Self.parseWatchStats(from: lib.workflowGet(section: "watch_stats"))
            Task { @MainActor [weak self] in
                self?.statsByItemId = loaded
            }
        }
    }

    /// Notes a periodic playback tick from the Lightbox / Video Stage player.
    func notePlaybackTick(
        itemId: String,
        currentTime: Double,
        duration: Double,
        isPlaying: Bool,
        lib: TroveLibraryHandle?,
        isReadOnly: Bool
    ) {
        let cleanId = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }

        if let currentActive = activeItemId, currentActive != cleanId {
            flushAndEndSession(lib: lib, isReadOnly: isReadOnly)
        }

        if activeItemId == nil {
            activeItemId = cleanId
            activeDuration = (duration.isFinite && duration > 0) ? duration : 0
            accumulatedWatchedSeconds = 0
            unflushedWatchedSeconds = 0
            countedPlay = false
            lastTickUptime = nil
            lastPlayheadSeconds = nil
        } else if duration.isFinite && duration > 0 {
            activeDuration = duration
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let threshold = Self.playThresholdSeconds(forDuration: activeDuration)

        if isPlaying {
            if let prevUptime = lastTickUptime {
                let wallDelta = nowUptime - prevUptime
                if wallDelta > 0 && wallDelta <= Self.maxValidTickWallDelta {
                    var isScrubJump = false
                    if let prevTime = lastPlayheadSeconds, currentTime.isFinite, prevTime.isFinite {
                        let playheadDelta = abs(currentTime - prevTime)
                        if playheadDelta > max(4.0, wallDelta * 4.5) {
                            isScrubJump = true
                        }
                    }
                    if !isScrubJump {
                        accumulatedWatchedSeconds += wallDelta
                        unflushedWatchedSeconds += wallDelta
                    }
                }
            }
            lastTickUptime = nowUptime
            lastPlayheadSeconds = currentTime.isFinite ? currentTime : lastPlayheadSeconds

            if !countedPlay && accumulatedWatchedSeconds >= threshold {
                countedPlay = true
                let delta = unflushedWatchedSeconds
                unflushedWatchedSeconds = 0
                dispatchRecord(
                    itemId: cleanId,
                    deltaSeconds: delta,
                    incrementPlay: true,
                    lib: lib,
                    isReadOnly: isReadOnly
                )
            } else if countedPlay && unflushedWatchedSeconds >= Self.periodicCheckpointSeconds {
                let delta = unflushedWatchedSeconds
                unflushedWatchedSeconds = 0
                dispatchRecord(
                    itemId: cleanId,
                    deltaSeconds: delta,
                    incrementPlay: false,
                    lib: lib,
                    isReadOnly: isReadOnly
                )
            }
        } else {
            // Paused: flush remaining watched seconds for an already-counted play, then pause wall clock.
            if countedPlay && unflushedWatchedSeconds >= 1.0 {
                let delta = unflushedWatchedSeconds
                unflushedWatchedSeconds = 0
                dispatchRecord(
                    itemId: cleanId,
                    deltaSeconds: delta,
                    incrementPlay: false,
                    lib: lib,
                    isReadOnly: isReadOnly
                )
            }
            lastTickUptime = nil
            lastPlayheadSeconds = nil
        }
    }

    /// Flushes any accumulated watch seconds and resets the active tracking session.
    func flushAndEndSession(lib: TroveLibraryHandle?, isReadOnly: Bool) {
        guard let itemId = activeItemId else { return }
        let threshold = Self.playThresholdSeconds(forDuration: activeDuration)

        if countedPlay {
            if unflushedWatchedSeconds >= 0.5 {
                dispatchRecord(
                    itemId: itemId,
                    deltaSeconds: unflushedWatchedSeconds,
                    incrementPlay: false,
                    lib: lib,
                    isReadOnly: isReadOnly
                )
            }
        } else if accumulatedWatchedSeconds >= threshold {
            dispatchRecord(
                itemId: itemId,
                deltaSeconds: max(unflushedWatchedSeconds, accumulatedWatchedSeconds),
                incrementPlay: true,
                lib: lib,
                isReadOnly: isReadOnly
            )
        }

        activeItemId = nil
        activeDuration = 0
        accumulatedWatchedSeconds = 0
        unflushedWatchedSeconds = 0
        countedPlay = false
        lastTickUptime = nil
        lastPlayheadSeconds = nil
    }

    /// Resets persisted watch stats for `itemId` via `workflow_mutate("watch_stats.reset")`.
    func resetStats(itemId: String, lib: TroveLibraryHandle?, isReadOnly: Bool) {
        let cleanId = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, !isReadOnly, let lib else { return }
        if activeItemId == cleanId {
            activeItemId = nil
            activeDuration = 0
            accumulatedWatchedSeconds = 0
            unflushedWatchedSeconds = 0
            countedPlay = false
            lastTickUptime = nil
            lastPlayheadSeconds = nil
        }
        statsByItemId.removeValue(forKey: cleanId)
        ioQueue.async {
            _ = lib.workflowMutate(op: "watch_stats.reset", payload: ["itemId": cleanId])
        }
    }

    private func dispatchRecord(
        itemId: String,
        deltaSeconds: Double,
        incrementPlay: Bool,
        lib: TroveLibraryHandle?,
        isReadOnly: Bool
    ) {
        guard !isReadOnly, let lib else { return }
        let safeDelta = max(0.0, deltaSeconds.isFinite ? deltaSeconds : 0.0)
        guard incrementPlay || safeDelta >= 0.5 else { return }
        let viewedAtMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())

        let prev = statsByItemId[itemId]
        let nextStat = WatchStat(
            playCount: (prev?.playCount ?? 0) + (incrementPlay ? 1 : 0),
            lastViewedAtMs: max(prev?.lastViewedAtMs ?? 0, viewedAtMs),
            watchSeconds: (prev?.watchSeconds ?? 0) + Int(safeDelta.rounded())
        )
        statsByItemId[itemId] = nextStat

        let payload: [String: Any] = [
            "itemId": itemId,
            "deltaSeconds": safeDelta,
            "viewedAtMs": viewedAtMs,
            "incrementPlay": incrementPlay,
        ]
        ioQueue.async {
            _ = lib.workflowMutate(op: "watch_stats.record", payload: payload)
        }
    }

    private nonisolated static func playThresholdSeconds(forDuration duration: Double) -> Double {
        guard duration.isFinite && duration > 0 else { return 5.0 }
        return min(5.0, max(1.5, duration * 0.25))
    }

    private nonisolated static func parseWatchStats(from top: [String: Any]?) -> [String: WatchStat] {
        guard let top, (top["status"] as? String) != "error" else { return [:] }
        let payload = (top["data"] as? [String: Any]) ?? top
        guard let rawStats = payload["stats"] as? [String: Any] else { return [:] }
        var out: [String: WatchStat] = [:]
        out.reserveCapacity(rawStats.count)
        for (aid, val) in rawStats {
            guard let row = val as? [String: Any] else { continue }
            let pc = (row["pc"] as? NSNumber)?.intValue ?? 0
            let lv = (row["lv"] as? NSNumber)?.int64Value ?? 0
            let ws = (row["ws"] as? NSNumber)?.intValue ?? 0
            if pc > 0 || ws > 0 || lv > 0 {
                out[aid] = WatchStat(playCount: pc, lastViewedAtMs: lv, watchSeconds: ws)
            }
        }
        return out
    }
}

// MARK: - 2. Video Contact Peek Storyboard Cache (<= 24 MiB Bounded LRU)

/// Single decoded thumbnail frame inside a video contact-sheet storyboard.
struct ContactPeekFrame: Identifiable, Sendable {
    let id: Int
    let timeSeconds: Double
    let image: CGImage
}

/// Lightweight technical summary decoded alongside a contact-sheet storyboard.
struct ContactPeekMetadata: Equatable, Sendable {
    let durationSeconds: Double
    let width: Int
    let height: Int
    let fps: Double
    let codec: String?
    let isHDR: Bool

    static let empty = ContactPeekMetadata(
        durationSeconds: 0,
        width: 0,
        height: 0,
        fps: 0,
        codec: nil,
        isHDR: false
    )
}

/// Result returned by `VideoContactPeekCache.generateStoryboard`.
struct ContactPeekResult: Sendable {
    let frames: [ContactPeekFrame]
    let metadata: ContactPeekMetadata
    let isDataless: Bool
    let isMissing: Bool
}

private final class ImageGeneratorCancelBox: @unchecked Sendable {
    let generator: AVAssetImageGenerator
    init(_ generator: AVAssetImageGenerator) {
        self.generator = generator
    }
    func cancel() {
        generator.cancelAllCGImageGeneration()
    }
}

/// Thread-safe actor generating & caching 12-frame (`< 3m`) or 16-frame (`>= 3m`)
/// video storyboards distributed evenly across `5% ... 95%` (skipping black frame 0).
///
/// Guarantees:
/// - Strict memory budget `<= 24 MiB` LRU eviction measured from decoded `CGImage` byte footprints.
/// - Strict Gate 4 iCloud safety (`ICloudPlatformService.isDataless(path:)` short-circuits before opening `AVURLAsset`).
/// - Cooperative cancellation via `withTaskCancellationHandler` calling `cancelAllCGImageGeneration()`.
actor VideoContactPeekCache {
    static let shared = VideoContactPeekCache()

    static let maxMemoryBytes: Int = 24 * 1024 * 1024
    static let maxEdgePixels: CGFloat = 320.0

    private struct CacheEntry {
        let key: String
        let result: ContactPeekResult
        let byteCost: Int
        var lastAccessTick: UInt64
    }

    private var cache: [String: CacheEntry] = [:]
    private var totalMemoryBytes: Int = 0
    private var accessTick: UInt64 = 0

    static func targetFrameCount(forDuration durationSeconds: Double) -> Int {
        durationSeconds >= 180.0 ? 16 : 12
    }

    static func sampleTimestamps(durationSeconds: Double, count: Int) -> [Double] {
        guard durationSeconds.isFinite, durationSeconds > 0, count > 0 else { return [] }
        if count == 1 {
            return [durationSeconds * 0.5]
        }
        let startFrac = 0.05
        let endFrac = 0.95
        let span = endFrac - startFrac
        return (0..<count).map { idx in
            let t = Double(idx) / Double(count - 1)
            return durationSeconds * (startFrac + span * t)
        }
    }

    /// Returns a cached storyboard immediately if present for `(path, size, mtime)`.
    func cachedResult(for path: String) -> ContactPeekResult? {
        guard let key = Self.makeCacheKey(forPath: path), var entry = cache[key] else {
            return nil
        }
        accessTick &+= 1
        entry.lastAccessTick = accessTick
        cache[key] = entry
        return entry.result
    }

    /// Clears all in-memory storyboard frames.
    func clearCache() {
        cache.removeAll()
        totalMemoryBytes = 0
    }

    /// Generates (or returns cached) 12 or 16 timestamped storyboard frames for `path`.
    /// Calls `onProgress` incrementally on each decoded frame so UI tiles populate without waiting for the last frame.
    func generateStoryboard(
        path: String,
        onProgress: (@Sendable ([ContactPeekFrame], ContactPeekMetadata) -> Void)? = nil
    ) async -> ContactPeekResult {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ContactPeekResult(frames: [], metadata: .empty, isDataless: false, isMissing: true)
        }

        // Gate 4: NEVER touch AVURLAsset on an iCloud dataless stub
        if ICloudPlatformService.isDataless(path: trimmed) {
            return ContactPeekResult(frames: [], metadata: .empty, isDataless: true, isMissing: false)
        }

        guard FileManager.default.fileExists(atPath: trimmed) else {
            return ContactPeekResult(frames: [], metadata: .empty, isDataless: false, isMissing: true)
        }

        let cacheKey = Self.makeCacheKey(forPath: trimmed)
        if let cacheKey, var hit = cache[cacheKey] {
            accessTick &+= 1
            hit.lastAccessTick = accessTick
            cache[cacheKey] = hit
            onProgress?(hit.result.frames, hit.result.metadata)
            return hit.result
        }

        let generated = await Self.decodeStoryboardOffActor(path: trimmed, onProgress: onProgress)
        if !Task.isCancelled, let cacheKey, !generated.frames.isEmpty {
            storeInCache(key: cacheKey, result: generated)
        }
        return generated
    }

    private func storeInCache(key: String, result: ContactPeekResult) {
        let byteCost = result.frames.reduce(0) { acc, frame in
            acc + max(1, frame.image.bytesPerRow * frame.image.height)
        }
        if let existing = cache.removeValue(forKey: key) {
            totalMemoryBytes = max(0, totalMemoryBytes - existing.byteCost)
        }
        // Refuse to exceed total cap if a single entry is somehow larger than the cap
        guard byteCost <= Self.maxMemoryBytes else { return }

        accessTick &+= 1
        cache[key] = CacheEntry(
            key: key,
            result: result,
            byteCost: byteCost,
            lastAccessTick: accessTick
        )
        totalMemoryBytes += byteCost

        while totalMemoryBytes > Self.maxMemoryBytes && !cache.isEmpty {
            guard let oldestKey = cache.values.min(by: { $0.lastAccessTick < $1.lastAccessTick })?.key else {
                break
            }
            if let removed = cache.removeValue(forKey: oldestKey) {
                totalMemoryBytes = max(0, totalMemoryBytes - removed.byteCost)
            }
        }
    }

    private static func makeCacheKey(forPath path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return "\(path)|\(st.st_size)|\(mtimeNs)"
    }

    private static func decodeStoryboardOffActor(
        path: String,
        onProgress: (@Sendable ([ContactPeekFrame], ContactPeekMetadata) -> Void)?
    ) async -> ContactPeekResult {
        let url = URL(fileURLWithPath: path)
        let asset = AVURLAsset(url: url)

        let meta = await VideoTrackProbe.inspect(asset: asset)
        guard !Task.isCancelled else {
            return ContactPeekResult(frames: [], metadata: meta.contactMetadata, isDataless: false, isMissing: false)
        }

        let durSec = meta.durationSeconds
        guard durSec.isFinite && durSec > 0.05 else {
            return ContactPeekResult(frames: [], metadata: meta.contactMetadata, isDataless: false, isMissing: false)
        }

        let count = targetFrameCount(forDuration: durSec)
        let sampleSecs = sampleTimestamps(durationSeconds: durSec, count: count)
        let cmTimes = sampleSecs.map { CMTime(seconds: $0, preferredTimescale: 600) }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdgePixels, height: maxEdgePixels)
        let tolSec = min(0.45, max(0.05, durSec / Double(max(1, count * 3))))
        let tol = CMTime(seconds: tolSec, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        let cancelBox = ImageGeneratorCancelBox(generator)
        var collected: [ContactPeekFrame] = []
        collected.reserveCapacity(count)

        let contactMeta = meta.contactMetadata
        onProgress?([], contactMeta)

        await withTaskCancellationHandler {
            var idx = 0
            for await item in cancelBox.generator.images(for: cmTimes) {
                if Task.isCancelled { break }
                let slotIdx = idx
                idx += 1
                switch item {
                case .success(requestedTime: let reqTime, image: let cgImg, actualTime: let actualTime):
                    let actualSec = CMTimeGetSeconds(actualTime)
                    let reqSec = CMTimeGetSeconds(reqTime)
                    let chosenSec: Double
                    if actualSec.isFinite && actualSec >= 0 {
                        chosenSec = actualSec
                    } else if reqSec.isFinite && reqSec >= 0 {
                        chosenSec = reqSec
                    } else if slotIdx < sampleSecs.count {
                        chosenSec = sampleSecs[slotIdx]
                    } else {
                        chosenSec = 0
                    }
                    collected.append(ContactPeekFrame(id: slotIdx, timeSeconds: chosenSec, image: cgImg))
                    let snapshot = collected.sorted { $0.id < $1.id }
                    onProgress?(snapshot, contactMeta)
                case .failure:
                    continue
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }

        collected.sort { $0.id < $1.id }
        return ContactPeekResult(
            frames: collected,
            metadata: contactMeta,
            isDataless: false,
            isMissing: false
        )
    }
}

// MARK: - 3. Highlight Reel Queue & Playback State

/// A single playable highlight clip expanded from a timestamped video bookmark or In/Out range marker.
struct HighlightReelEntry: Identifiable, Equatable, Sendable {
    let id: String
    let itemIdx: Int
    let itemId: String
    let title: String
    let startSeconds: Double
    let endSeconds: Double
    let label: String
    let color: String

    var clipDurationSeconds: Double {
        max(0.5, endSeconds - startSeconds)
    }
}

/// Manages an active Highlight Reel playlist built from timestamped video markers across assets.
@MainActor
final class HighlightReelState: ObservableObject {
    @Published var isActive: Bool = false
    @Published private(set) var queue: [HighlightReelEntry] = []
    @Published var currentIndex: Int = 0
    @Published var isLooping: Bool = true

    var currentEntry: HighlightReelEntry? {
        guard isActive, currentIndex >= 0, currentIndex < queue.count else { return nil }
        return queue[currentIndex]
    }

    var count: Int { queue.count }

    func start(entries: [HighlightReelEntry], startAt index: Int = 0) {
        guard !entries.isEmpty else {
            stop()
            return
        }
        queue = entries
        currentIndex = max(0, min(entries.count - 1, index))
        isActive = true
    }

    func stop() {
        isActive = false
        queue = []
        currentIndex = 0
    }

    @discardableResult
    func advanceNext() -> HighlightReelEntry? {
        guard isActive, !queue.isEmpty else { return nil }
        let nextIdx = currentIndex + 1
        if nextIdx < queue.count {
            currentIndex = nextIdx
            return queue[currentIndex]
        }
        if isLooping {
            currentIndex = 0
            return queue[0]
        }
        isActive = false
        return nil
    }

    @discardableResult
    func stepPrevious() -> HighlightReelEntry? {
        guard isActive, !queue.isEmpty else { return nil }
        if currentIndex > 0 {
            currentIndex -= 1
            return queue[currentIndex]
        }
        if isLooping {
            currentIndex = queue.count - 1
            return queue[currentIndex]
        }
        return queue[0]
    }

    @discardableResult
    func jump(to index: Int) -> HighlightReelEntry? {
        guard isActive, index >= 0, index < queue.count else { return nil }
        currentIndex = index
        return queue[index]
    }

    /// Expands timestamped shot markers & range bookmarks for `items` into an ordered playable queue.
    ///
    /// Reads SQLite `workflow_get("video_bookmarks")` first, and falls back cleanly to out-of-library
    /// `STATE_DIR` JSON stores (`TrovePaths` & `ExtendedMetadataStore` legacy `.library` store).
    /// Range markers play `ts ... endTs`; point markers play `ts ... min(duration, ts + 8.0)`.
    static func buildQueue(
        from items: [(itemIdx: Int, itemId: String, title: String, duration: Double)],
        lib: TroveLibraryHandle?,
        libraryKey: String?
    ) -> [HighlightReelEntry] {
        guard !items.isEmpty else { return [] }

        let sqliteMap = loadAllSQLiteBookmarks(lib: lib)
        let cleanKey = libraryKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let legacyStoreMap = cleanKey.isEmpty ? [:] : loadLegacyExtendedBookmarks(libraryKey: cleanKey)

        var entries: [HighlightReelEntry] = []
        entries.reserveCapacity(items.count * 2)

        for item in items {
            let aid = item.itemId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !aid.isEmpty else { continue }

            var rawBookmarks: [LightboxVideoBookmark] = sqliteMap[aid] ?? []
            if rawBookmarks.isEmpty, let legacy = legacyStoreMap[aid], !legacy.isEmpty {
                rawBookmarks = legacy
            }
            if rawBookmarks.isEmpty, !cleanKey.isEmpty {
                rawBookmarks = TrovePaths.loadVideoBookmarks(forLibraryKey: cleanKey, itemId: aid)
            }
            guard !rawBookmarks.isEmpty else { continue }

            let sorted = rawBookmarks.sorted { $0.timestampSeconds < $1.timestampSeconds }
            let dur = (item.duration.isFinite && item.duration > 0) ? item.duration : 0.0

            for bm in sorted {
                let rawStart = max(0.0, bm.timestampSeconds.isFinite ? bm.timestampSeconds : 0.0)
                let startSec: Double
                let endSec: Double
                if let explicitEnd = bm.endTimestampSeconds, explicitEnd.isFinite, explicitEnd > rawStart + 0.02 {
                    startSec = dur > 0 ? min(rawStart, max(0.0, dur - 0.5)) : rawStart
                    endSec = dur > 0 ? min(dur, max(startSec + 0.5, explicitEnd)) : explicitEnd
                } else {
                    if dur > 0 {
                        let clampedStart = min(rawStart, max(0.0, dur - 1.0))
                        startSec = clampedStart
                        endSec = min(dur, clampedStart + 8.0)
                    } else {
                        startSec = rawStart
                        endSec = rawStart + 8.0
                    }
                }
                guard endSec > startSec + 0.1 else { continue }

                entries.append(HighlightReelEntry(
                    id: "\(aid):\(bm.id)",
                    itemIdx: item.itemIdx,
                    itemId: aid,
                    title: item.title,
                    startSeconds: startSec,
                    endSeconds: endSec,
                    label: bm.label,
                    color: bm.color
                ))
            }
        }

        return entries
    }

    private static func loadAllSQLiteBookmarks(lib: TroveLibraryHandle?) -> [String: [LightboxVideoBookmark]] {
        guard let lib,
              let top = lib.workflowGet(section: "video_bookmarks"),
              (top["status"] as? String) != "error"
        else { return [:] }
        let payload = (top["data"] as? [String: Any]) ?? top
        guard let rawMap = (payload["videoBookmarks"] as? [String: Any])
            ?? (payload["video_bookmarks"] as? [String: Any])
            ?? (payload["bookmarks"] as? [String: Any])
        else { return [:] }

        var out: [String: [LightboxVideoBookmark]] = [:]
        out.reserveCapacity(rawMap.count)
        for (aid, val) in rawMap {
            guard let arr = val as? [[String: Any]] else { continue }
            var list: [LightboxVideoBookmark] = []
            list.reserveCapacity(arr.count)
            for row in arr {
                let ts = (row["timestampSeconds"] as? NSNumber)?.doubleValue
                    ?? (row["ts"] as? NSNumber)?.doubleValue
                    ?? (row["timestamp"] as? NSNumber)?.doubleValue
                guard let ts, ts.isFinite else { continue }
                let endTs = (row["endTimestampSeconds"] as? NSNumber)?.doubleValue
                    ?? (row["endTs"] as? NSNumber)?.doubleValue
                    ?? (row["end_ts"] as? NSNumber)?.doubleValue
                let id = (row["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
                let label = (row["label"] as? String) ?? ""
                let note = (row["note"] as? String) ?? ""
                let color = (row["color"] as? String) ?? "blue"
                list.append(LightboxVideoBookmark(
                    id: id,
                    timestampSeconds: ts,
                    endTimestampSeconds: endTs,
                    label: label,
                    note: note,
                    color: color
                ))
            }
            if !list.isEmpty {
                list.sort { $0.timestampSeconds < $1.timestampSeconds }
                out[aid] = list
            }
        }
        return out
    }

    private static func loadLegacyExtendedBookmarks(libraryKey: String) -> [String: [LightboxVideoBookmark]] {
        let dir = TrovePaths.stateRoot().appendingPathComponent("video_bookmarks", isDirectory: true)
        let url = dir.appendingPathComponent("\(libraryKey).json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [LightboxVideoBookmark]].self, from: data)
        else { return [:] }
        return decoded
    }
}

// MARK: - 4. Video Quality Deduplication Scanner (4-Timestamp 256-bit dHash)

/// Snapshot of a video library item passed off-main into `VideoVisualDedupScanner`.
struct VideoDedupCandidate: Sendable {
    let itemIdx: UInt32
    let id: String
    let name: String
    let ext: String
    let path: String
    let width: Int
    let height: Int
    let size: Int64
    let duration: Double
    let star: Int
    let tags: [String]
    let folders: [String]
    let btime: Int64
    let mtime: Int64
}

/// Decoded video technical quality attributes used to rank the best master copy during version-upgrade dedup.
struct VideoQualityMetrics: Codable, Equatable, Hashable, Sendable {
    let width: Int
    let height: Int
    let durationSeconds: Double
    let fps: Double
    let codec: String
    let bitRateBps: Double
    let bitDepth: Int
    let isHDR: Bool
    let size: Int64

    var pixelArea: Int64 {
        Int64(max(0, width)) * Int64(max(0, height))
    }

    /// Higher tier wins: HDR 10-bit (3) > HDR (2) > SDR 10-bit+ (1) > SDR 8-bit (0).
    var dynamicRangeRank: Int {
        (isHDR ? 2 : 0) + (bitDepth >= 10 ? 1 : 0)
    }

    var resolutionTierLabel: String {
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        if longEdge >= 7600 || shortEdge >= 4300 { return "8K" }
        if longEdge >= 3800 || shortEdge >= 2100 { return "4K" }
        if longEdge >= 2500 || shortEdge >= 1400 { return "2K" }
        if longEdge >= 1900 || shortEdge >= 1060 { return "1080p" }
        if longEdge >= 1260 || shortEdge >= 700 { return "720p" }
        if shortEdge >= 460 { return "480p" }
        if width > 0 && height > 0 { return "\(width)×\(height)" }
        return ""
    }

    var formattedBitRate: String? {
        guard bitRateBps.isFinite && bitRateBps > 0 else { return nil }
        if bitRateBps >= 1_000_000.0 {
            return String(format: "%.1f Mbps", bitRateBps / 1_000_000.0)
        }
        return String(format: "%.0f kbps", bitRateBps / 1_000.0)
    }

    var formattedFPS: String? {
        guard fps.isFinite && fps > 0 else { return nil }
        let rounded = fps.rounded()
        if abs(fps - rounded) < 0.05 {
            return "\(Int(rounded)) fps"
        }
        return String(format: "%.2f fps", fps)
    }

    var hdrBitDepthBadge: String? {
        if isHDR && bitDepth >= 10 {
            return "\(bitDepth)-bit HDR"
        }
        if isHDR {
            return "HDR"
        }
        if bitDepth >= 10 {
            return "\(bitDepth)-bit"
        }
        return nil
    }
}

/// Progress update emitted during an off-main video visual deduplication scan.
struct VideoDedupScanProgress: Sendable {
    let completed: Int
    let total: Int
    let cachedHits: Int
    let skippedDataless: Int
    let stageDescription: String
}

/// Complete output of `VideoVisualDedupScanner.scan(...)`, ready for `DuplicatesSheet`.
struct VideoDedupScanOutput: Sendable {
    let scanResult: DuplicateScanResult
    let qualityByItemId: [String: VideoQualityMetrics]
    let skippedDatalessCount: Int
}

/// Off-main video visual deduplication engine using 4-timestamp (`15%/35%/55%/75%`) 8×8 perceptual dHash
/// (`4 × UInt64 = 256 bits`), persisted out-of-library at `STATE_DIR/thumbcache/video-vhash-v1.json`.
enum VideoVisualDedupScanner {
    static let sampleFractions: [Double] = [0.15, 0.35, 0.55, 0.75]
    static let defaultMaxFrameHamming: Int = 10
    static let minMatchingFrames: Int = 3
    private static let maxConcurrentWorkers: Int = 4
    private static let maxDiskCacheEntries: Int = 40_000

    private struct DiskHashEntry: Codable, Sendable {
        let hashes: [UInt64]
        let metrics: VideoQualityMetrics
        let updatedAt: TimeInterval
    }

    private struct DiskCacheFile: Codable, Sendable {
        let version: Int
        let entries: [String: DiskHashEntry]
    }

    private struct HashedVideo: Sendable {
        let candidate: VideoDedupCandidate
        let hashes: [UInt64]
        let metrics: VideoQualityMetrics
        let fromCache: Bool
    }

    /// Out-of-library cache path: `<STATE_DIR>/thumbcache/video-vhash-v1.json`.
    static func cacheFileURL() -> URL {
        let dir = TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("thumbcache", isDirectory: true)
        )
        return dir.appendingPathComponent("video-vhash-v1.json")
    }

    /// Fast Rust-backed candidate extraction (`domain:motion_video`), filtered to video extensions
    /// and excluding any locked Private Vault folders.
    static func buildCandidates(
        from lib: TroveLibraryHandle,
        minSize: Int = 0,
        excludedFolderIds: Set<String> = []
    ) -> [VideoDedupCandidate] {
        var indices: [UInt32] = []
        if let q = lib.runQueryV2(q: "domain:motion_video", sort: "size_desc", includeDeleted: false) {
            let total = q.total
            indices.reserveCapacity(total)
            for pos in 0..<total {
                if let idx = q.itemIdx(at: pos) {
                    indices.append(idx)
                }
            }
        } else {
            let total = lib.itemCount
            indices.reserveCapacity(total)
            for i in 0..<total {
                indices.append(UInt32(i))
            }
        }

        var out: [VideoDedupCandidate] = []
        out.reserveCapacity(min(indices.count, 4096))

        for idx in indices {
            guard let brief = lib.itemBrief(itemIdx: idx) else { continue }
            if brief.isDeleted == true || brief.missing == true { continue }
            let normExt = AssetTaxonomy.normalizeExt(brief.ext)
            guard AssetTaxonomy.videoExts.contains(normExt) else { continue }

            if !excludedFolderIds.isEmpty,
               brief.folders.contains(where: { excludedFolderIds.contains($0) })
            {
                continue
            }

            let sz = brief.size ?? 0
            if minSize > 0 && sz < Int64(minSize) { continue }

            guard let path = lib.originalPath(itemIdx: idx), !path.isEmpty else { continue }

            out.append(VideoDedupCandidate(
                itemIdx: idx,
                id: brief.id,
                name: brief.name,
                ext: brief.ext,
                path: path,
                width: Int((brief.width ?? 0).rounded()),
                height: Int((brief.height ?? 0).rounded()),
                size: sz,
                duration: brief.duration ?? 0,
                star: brief.star ?? 0,
                tags: brief.tags,
                folders: brief.folders,
                btime: brief.btime ?? 0,
                mtime: brief.mtime ?? 0
            ))
        }
        return out
    }

    /// Scans `candidates` off-main, computes 4-timestamp 256-bit perceptual dHashes (with persistent cache),
    /// clusters visually duplicate videos of compatible duration, and ranks each group with the
    /// highest-quality master copy first (`resolution pixels -> HDR/bit-depth -> bitrate -> file size`).
    static func scan(
        candidates: [VideoDedupCandidate],
        maxFrameHamming: Int = defaultMaxFrameHamming,
        minSize: Int = 0,
        onProgress: (@Sendable (VideoDedupScanProgress) -> Void)? = nil
    ) async -> VideoDedupScanOutput {
        let clampedHamming = max(0, min(24, maxFrameHamming))
        let fm = FileManager.default

        var eligible: [(candidate: VideoDedupCandidate, cacheKey: String, fileSize: Int64)] = []
        eligible.reserveCapacity(candidates.count)
        var skippedDataless = 0

        for cand in candidates {
            if Task.isCancelled {
                return emptyOutput(threshold: clampedHamming, skippedDataless: skippedDataless)
            }
            guard !cand.path.isEmpty else { continue }
            let normExt = AssetTaxonomy.normalizeExt(cand.ext)
            guard AssetTaxonomy.videoExts.contains(normExt) else { continue }

            // Gate 4: NEVER decode or open iCloud SF_DATALESS placeholders
            if ICloudPlatformService.isDataless(path: cand.path) {
                skippedDataless += 1
                continue
            }
            guard fm.fileExists(atPath: cand.path) else { continue }

            var st = stat()
            guard lstat(cand.path, &st) == 0 else { continue }
            let diskSize = Int64(st.st_size)
            let effSize = diskSize > 0 ? diskSize : cand.size
            if minSize > 0 && effSize < Int64(minSize) { continue }
            let mtimeSec = Int64(st.st_mtimespec.tv_sec)
            let key = "\(cand.path)|\(effSize)|\(mtimeSec)"
            eligible.append((cand, key, effSize))
        }

        let total = eligible.count
        if total < 2 {
            return VideoDedupScanOutput(
                scanResult: DuplicateScanResult(
                    mode: "video_quality",
                    threshold: clampedHamming,
                    groups: [],
                    duplicateItemCount: 0,
                    totalGroupedItems: 0,
                    wastedBytes: 0,
                    scannedCount: total,
                    hashedCount: 0,
                    cachedCount: 0,
                    capped: false
                ),
                qualityByItemId: [:],
                skippedDatalessCount: skippedDataless
            )
        }

        var diskCache = loadDiskCache()
        var hashedVideos: [HashedVideo] = []
        hashedVideos.reserveCapacity(total)
        var toCompute: [(candidate: VideoDedupCandidate, cacheKey: String, fileSize: Int64)] = []
        var cachedCount = 0

        for item in eligible {
            if let hit = diskCache[item.cacheKey], hit.hashes.count == sampleFractions.count {
                cachedCount += 1
                hashedVideos.append(HashedVideo(
                    candidate: item.candidate,
                    hashes: hit.hashes,
                    metrics: hit.metrics,
                    fromCache: true
                ))
            } else {
                toCompute.append(item)
            }
        }

        onProgress?(VideoDedupScanProgress(
            completed: cachedCount,
            total: total,
            cachedHits: cachedCount,
            skippedDataless: skippedDataless,
            stageDescription: TroveL10n.t("dup.video.stage.hashing", fallback: "正在提取视频画质参数与 4 帧视觉指纹…")
        ))

        var newlyComputedCount = 0
        var cacheDirty = false

        if !toCompute.isEmpty && !Task.isCancelled {
            var nextIdx = 0
            var completedCount = cachedCount

            await withTaskGroup(of: (String, HashedVideo?).self) { group in
                let initialWorkers = min(maxConcurrentWorkers, toCompute.count)
                for _ in 0..<initialWorkers {
                    let work = toCompute[nextIdx]
                    nextIdx += 1
                    group.addTask(priority: .utility) {
                        let computed = await Self.computeHashAndMetrics(
                            candidate: work.candidate,
                            fileSize: work.fileSize
                        )
                        return (work.cacheKey, computed)
                    }
                }

                while let (cacheKey, computed) = await group.next() {
                    completedCount += 1
                    if let computed {
                        hashedVideos.append(computed)
                        diskCache[cacheKey] = DiskHashEntry(
                            hashes: computed.hashes,
                            metrics: computed.metrics,
                            updatedAt: Date().timeIntervalSince1970
                        )
                        newlyComputedCount += 1
                        cacheDirty = true
                    }

                    onProgress?(VideoDedupScanProgress(
                        completed: completedCount,
                        total: total,
                        cachedHits: cachedCount,
                        skippedDataless: skippedDataless,
                        stageDescription: TroveL10n.t("dup.video.stage.hashing", fallback: "正在提取视频画质参数与 4 帧视觉指纹…")
                    ))

                    if !Task.isCancelled && nextIdx < toCompute.count {
                        let work = toCompute[nextIdx]
                        nextIdx += 1
                        group.addTask(priority: .utility) {
                            let computed = await Self.computeHashAndMetrics(
                                candidate: work.candidate,
                                fileSize: work.fileSize
                            )
                            return (work.cacheKey, computed)
                        }
                    } else if Task.isCancelled {
                        group.cancelAll()
                    }
                }
            }
        }

        if cacheDirty {
            saveDiskCache(diskCache)
        }

        if Task.isCancelled {
            return emptyOutput(threshold: clampedHamming, skippedDataless: skippedDataless)
        }

        onProgress?(VideoDedupScanProgress(
            completed: total,
            total: total,
            cachedHits: cachedCount,
            skippedDataless: skippedDataless,
            stageDescription: TroveL10n.t("dup.video.stage.clustering", fallback: "正在按时长与视觉指纹聚类并评估最高画质…")
        ))

        let clustered = clusterAndRank(
            videos: hashedVideos,
            maxFrameHamming: clampedHamming,
            scannedCount: total,
            hashedCount: newlyComputedCount,
            cachedCount: cachedCount
        )

        var qualityMap: [String: VideoQualityMetrics] = [:]
        qualityMap.reserveCapacity(clustered.totalGroupedItems)
        let metricsById = Dictionary(uniqueKeysWithValues: hashedVideos.map { ($0.candidate.id, $0.metrics) })
        for grp in clustered.groups {
            for item in grp.items {
                if let m = metricsById[item.id] {
                    qualityMap[item.id] = m
                }
            }
        }

        return VideoDedupScanOutput(
            scanResult: clustered,
            qualityByItemId: qualityMap,
            skippedDatalessCount: skippedDataless
        )
    }

    /// Computes a 64-bit horizontal gradient perceptual dHash by downsampling `image` into a 9×8 grayscale buffer.
    static func computeDHash64(from image: CGImage) -> UInt64 {
        let w = 9
        let h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let graySpace = CGColorSpaceCreateDeviceGray()

        let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: graySpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }

        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<h {
            let rowStart = y * w
            for x in 0..<8 {
                if pixels[rowStart + x] > pixels[rowStart + x + 1] {
                    hash |= bit
                }
                bit <<= 1
            }
        }
        return hash
    }

    /// Returns `true` if `a` outranks `b` as the highest-quality master copy:
    /// resolution pixels -> HDR/bit-depth -> bitrate -> file size -> fps.
    static func isHigherQuality(_ a: VideoQualityMetrics, than b: VideoQualityMetrics) -> Bool {
        if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
        if a.dynamicRangeRank != b.dynamicRangeRank { return a.dynamicRangeRank > b.dynamicRangeRank }
        let brA = a.bitRateBps.isFinite ? a.bitRateBps : 0
        let brB = b.bitRateBps.isFinite ? b.bitRateBps : 0
        if brA > 0 && brB > 0 {
            let diffRatio = abs(brA - brB) / max(brA, brB)
            if diffRatio > 0.01 {
                return brA > brB
            }
        } else if (brA > 0) != (brB > 0) {
            return brA > brB
        }
        if a.size != b.size { return a.size > b.size }
        if abs(a.fps - b.fps) > 0.5 { return a.fps > b.fps }
        return false
    }

    // MARK: - Internal Hashing & Clustering

    private static func computeHashAndMetrics(
        candidate: VideoDedupCandidate,
        fileSize: Int64
    ) async -> HashedVideo? {
        guard !Task.isCancelled else { return nil }
        let url = URL(fileURLWithPath: candidate.path)
        let asset = AVURLAsset(url: url)

        let probe = await VideoTrackProbe.inspect(asset: asset)
        guard !Task.isCancelled else { return nil }

        let durSec = probe.durationSeconds > 0.1 ? probe.durationSeconds : candidate.duration
        guard durSec.isFinite && durSec > 0.2 else { return nil }

        let effWidth = probe.width > 0 ? probe.width : candidate.width
        let effHeight = probe.height > 0 ? probe.height : candidate.height
        let effBitRate: Double = {
            if probe.bitRateBps > 0 { return probe.bitRateBps }
            if fileSize > 0 && durSec > 0 {
                return (Double(fileSize) * 8.0) / durSec
            }
            return 0
        }()

        let metrics = VideoQualityMetrics(
            width: effWidth,
            height: effHeight,
            durationSeconds: durSec,
            fps: probe.fps,
            codec: probe.codec ?? candidate.ext.uppercased(),
            bitRateBps: effBitRate,
            bitDepth: probe.bitDepth,
            isHDR: probe.isHDR,
            size: fileSize > 0 ? fileSize : candidate.size
        )

        let cmTimes = sampleFractions.map { frac in
            CMTime(seconds: durSec * frac, preferredTimescale: 600)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        let tol = CMTime(seconds: min(0.5, max(0.08, durSec * 0.02)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        let cancelBox = ImageGeneratorCancelBox(generator)
        var hashes: [UInt64] = []
        hashes.reserveCapacity(sampleFractions.count)

        await withTaskCancellationHandler {
            for await result in cancelBox.generator.images(for: cmTimes) {
                if Task.isCancelled { break }
                if case .success(requestedTime: _, image: let cgImg, actualTime: _) = result {
                    hashes.append(computeDHash64(from: cgImg))
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }

        guard !Task.isCancelled, hashes.count == sampleFractions.count else { return nil }
        return HashedVideo(candidate: candidate, hashes: hashes, metrics: metrics, fromCache: false)
    }

    private static func matchDistance(
        _ a: [UInt64],
        _ b: [UInt64],
        maxFrameHamming: Int
    ) -> Int? {
        guard a.count == sampleFractions.count, b.count == sampleFractions.count else { return nil }
        var matchedFrames = 0
        var matchedSum = 0
        for i in 0..<sampleFractions.count {
            let d = (a[i] ^ b[i]).nonzeroBitCount
            if d <= maxFrameHamming {
                matchedFrames += 1
                matchedSum += d
            }
        }
        guard matchedFrames >= minMatchingFrames else { return nil }
        let avg = Int((Double(matchedSum) / Double(matchedFrames)).rounded())
        guard avg <= maxFrameHamming else { return nil }
        return avg
    }

    private static func clusterAndRank(
        videos: [HashedVideo],
        maxFrameHamming: Int,
        scannedCount: Int,
        hashedCount: Int,
        cachedCount: Int
    ) -> DuplicateScanResult {
        guard videos.count >= 2 else {
            return DuplicateScanResult(
                mode: "video_quality",
                threshold: maxFrameHamming,
                groups: [],
                duplicateItemCount: 0,
                totalGroupedItems: 0,
                wastedBytes: 0,
                scannedCount: scannedCount,
                hashedCount: hashedCount,
                cachedCount: cachedCount,
                capped: false
            )
        }

        let sorted = videos.sorted { $0.metrics.durationSeconds < $1.metrics.durationSeconds }
        let n = sorted.count
        var parent = Array(0..<n)

        func find(_ x: Int) -> Int {
            var cur = x
            while parent[cur] != cur {
                parent[cur] = parent[parent[cur]]
                cur = parent[cur]
            }
            return cur
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        var edgeDistances: [UInt64: Int] = [:]

        for i in 0..<n {
            let durI = sorted[i].metrics.durationSeconds
            let hashesI = sorted[i].hashes
            var j = i + 1
            while j < n {
                let durJ = sorted[j].metrics.durationSeconds
                let maxDur = max(durI, durJ)
                let durTol = max(2.0, maxDur * 0.05)
                if durJ - durI > durTol {
                    break
                }
                if let dist = matchDistance(hashesI, sorted[j].hashes, maxFrameHamming: maxFrameHamming) {
                    unite(i, j)
                    let edgeKey = (UInt64(i) << 32) | UInt64(j)
                    edgeDistances[edgeKey] = dist
                }
                j += 1
            }
        }

        var buckets: [Int: [Int]] = [:]
        for idx in 0..<n {
            buckets[find(idx), default: []].append(idx)
        }

        var groups: [DuplicateGroupInfo] = []
        var totalGrouped = 0
        var totalDup = 0
        var totalWasted: UInt64 = 0

        for (_, memberIndices) in buckets where memberIndices.count >= 2 {
            // Rank highest-quality master copy first: resolution pixels -> HDR/bit-depth -> bitrate -> file size
            let ranked = memberIndices.sorted { ia, ib in
                let va = sorted[ia]
                let vb = sorted[ib]
                if isHigherQuality(va.metrics, than: vb.metrics) { return true }
                if isHigherQuality(vb.metrics, than: va.metrics) { return false }
                if va.candidate.star != vb.candidate.star { return va.candidate.star > vb.candidate.star }
                if va.candidate.btime != vb.candidate.btime { return va.candidate.btime < vb.candidate.btime }
                return va.candidate.id < vb.candidate.id
            }

            // Compute average pairwise edge distance inside this cluster
            var distSum = 0
            var distCount = 0
            for aPos in 0..<ranked.count {
                for bPos in (aPos + 1)..<ranked.count {
                    let lo = min(ranked[aPos], ranked[bPos])
                    let hi = max(ranked[aPos], ranked[bPos])
                    let key = (UInt64(lo) << 32) | UInt64(hi)
                    if let d = edgeDistances[key] {
                        distSum += d
                        distCount += 1
                    }
                }
            }
            let avgDist = distCount > 0 ? Int((Double(distSum) / Double(distCount)).rounded()) : 0

            let entries: [DuplicateItemEntry] = ranked.map { idx in
                let v = sorted[idx]
                let c = v.candidate
                return DuplicateItemEntry(
                    id: c.id,
                    name: c.name,
                    ext: c.ext,
                    path: c.path,
                    width: v.metrics.width,
                    height: v.metrics.height,
                    size: v.metrics.size,
                    star: c.star,
                    tags: c.tags,
                    folders: c.folders,
                    btime: c.btime,
                    isDeleted: false
                )
            }

            let keepId = entries[0].id
            let totalSz = entries.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let wasted = entries.dropFirst().reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let sigKey = entries.map(\.id).sorted().joined(separator: "|")

            groups.append(DuplicateGroupInfo(
                id: "vidq_\(keepId.prefix(16))_\(entries.count)",
                key: sigKey,
                mode: "video_quality",
                distance: avgDist,
                size: totalSz,
                wastedBytes: wasted,
                recommendedKeepId: keepId,
                items: entries
            ))
            totalGrouped += entries.count
            totalDup += max(0, entries.count - 1)
            totalWasted += wasted
        }

        groups.sort { a, b in
            if a.wastedBytes != b.wastedBytes { return a.wastedBytes > b.wastedBytes }
            if a.items.count != b.items.count { return a.items.count > b.items.count }
            return a.id < b.id
        }

        return DuplicateScanResult(
            mode: "video_quality",
            threshold: maxFrameHamming,
            groups: groups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: scannedCount,
            hashedCount: hashedCount,
            cachedCount: cachedCount,
            capped: false
        )
    }

    private static func emptyOutput(threshold: Int, skippedDataless: Int) -> VideoDedupScanOutput {
        VideoDedupScanOutput(
            scanResult: DuplicateScanResult(
                mode: "video_quality",
                threshold: threshold,
                groups: [],
                duplicateItemCount: 0,
                totalGroupedItems: 0,
                wastedBytes: 0,
                scannedCount: 0,
                hashedCount: 0,
                cachedCount: 0,
                capped: false
            ),
            qualityByItemId: [:],
            skippedDatalessCount: skippedDataless
        )
    }

    private static func loadDiskCache() -> [String: DiskHashEntry] {
        let url = cacheFileURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DiskCacheFile.self, from: data),
              decoded.version == 1
        else { return [:] }
        return decoded.entries
    }

    private static func saveDiskCache(_ entries: [String: DiskHashEntry]) {
        var trimmed = entries
        if trimmed.count > maxDiskCacheEntries {
            let kept = trimmed
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(maxDiskCacheEntries)
            trimmed = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let payload = DiskCacheFile(version: 1, entries: trimmed)
        let url = cacheFileURL()
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: url, options: .atomic)
        } catch {
            fputs("[VideoVisualDedupScanner] failed writing vhash cache to \(url.path): \(error.localizedDescription)\n", stderr)
        }
    }
}

// MARK: - Shared AVFoundation Track Inspector

private struct VideoTrackProbeResult: Sendable {
    let durationSeconds: Double
    let width: Int
    let height: Int
    let fps: Double
    let codec: String?
    let bitRateBps: Double
    let bitDepth: Int
    let isHDR: Bool

    var contactMetadata: ContactPeekMetadata {
        ContactPeekMetadata(
            durationSeconds: durationSeconds,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            isHDR: isHDR
        )
    }
}

private enum VideoTrackProbe {
    static func inspect(asset: AVURLAsset) async -> VideoTrackProbeResult {
        var durSec: Double = 0
        if let dur = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(dur)
            if s.isFinite && s > 0 { durSec = s }
        }

        var width = 0
        var height = 0
        var fps: Double = 0
        var codec: String? = nil
        var bitRateBps: Double = 0
        var bitDepth = 8
        var isHDR = false

        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let ns = try? await track.load(.naturalSize), ns.width > 0, ns.height > 0 {
                let xf = (try? await track.load(.preferredTransform)) ?? .identity
                let transformed = CGRect(origin: .zero, size: ns).applying(xf)
                width = Int(abs(transformed.width).rounded())
                height = Int(abs(transformed.height).rounded())
            }
            if let rate = try? await track.load(.nominalFrameRate), rate.isFinite && rate > 0 {
                fps = Double(rate)
            }
            if let br = try? await track.load(.estimatedDataRate), br.isFinite && br > 0 {
                bitRateBps = Double(br)
            }
            if let fmts = try? await track.load(.formatDescriptions) {
                for desc in fmts {
                    let subType = CMFormatDescriptionGetMediaSubType(desc)
                    if codec == nil {
                        codec = friendlyCodecName(fourCC: subType)
                    }
                    if subType == kCMVideoCodecType_AppleProRes422HQ
                        || subType == kCMVideoCodecType_AppleProRes422
                        || subType == kCMVideoCodecType_AppleProRes422LT
                        || subType == kCMVideoCodecType_AppleProRes4444
                        || subType == kCMVideoCodecType_AppleProRes4444XQ
                        || subType == kCMVideoCodecType_AppleProResRAW
                        || subType == kCMVideoCodecType_AppleProResRAWHQ
                    {
                        bitDepth = max(bitDepth, 10)
                    }
                    if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                        if let tf = exts[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
                            if tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                                || tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                            {
                                isHDR = true
                                bitDepth = max(bitDepth, 10)
                            }
                        }
                        if let bpc = (exts[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue,
                           bpc > bitDepth
                        {
                            bitDepth = bpc
                        }
                        if let depth = (exts[kCMFormatDescriptionExtension_Depth as String] as? NSNumber)?.intValue {
                            // Some formats report 30/36/48 total bits per pixel for 10/12/16-bit RGB/YCbCr
                            if depth >= 30 && depth <= 48 {
                                bitDepth = max(bitDepth, depth / 3)
                            }
                        }
                    }
                }
            }
        }

        return VideoTrackProbeResult(
            durationSeconds: durSec,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            bitRateBps: bitRateBps,
            bitDepth: bitDepth,
            isHDR: isHDR
        )
    }

    private static func friendlyCodecName(fourCC: FourCharCode) -> String {
        switch fourCC {
        case kCMVideoCodecType_H264:
            return "H.264"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha:
            return "HEVC"
        case 0x6176_3031: // 'av01' (kCMVideoCodecType_AV1 is macOS 14.0+)
            return "AV1"
        case kCMVideoCodecType_VP9:
            return "VP9"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
             kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422Proxy:
            return "ProRes 422"
        case kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ:
            return "ProRes 4444"
        case kCMVideoCodecType_AppleProResRAW, kCMVideoCodecType_AppleProResRAWHQ:
            return "ProRes RAW"
        case kCMVideoCodecType_MPEG4Video:
            return "MPEG-4"
        default:
            let bytes: [UInt8] = [
                UInt8((fourCC >> 24) & 0xFF),
                UInt8((fourCC >> 16) & 0xFF),
                UInt8((fourCC >> 8) & 0xFF),
                UInt8(fourCC & 0xFF),
            ]
            let raw = String(bytes: bytes, encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? "Video" : raw.uppercased()
        }
    }
}
