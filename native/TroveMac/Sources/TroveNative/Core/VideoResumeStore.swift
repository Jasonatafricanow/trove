import Foundation

/// Out-of-library 2,000-entry LRU store persisting playback resume positions for long-form videos (`>= 120s`).
///
/// Data Safety guarantees:
/// - Writes strictly under `<STATE_DIR>/video-resume/positions.json` (dynamically honoring `TrovePaths.stateRoot()`
///   and `TROVE_STATE_DIR` overrides) — **0 bytes** ever written into `.trovelib`, `.library`, or `In-Place` directories.
/// - Thread-safe via `NSLock` with coalesced off-main atomic writes.
final class VideoResumeStore: @unchecked Sendable {
    static let shared = VideoResumeStore()

    /// Only videos at least 2 minutes long persist resume positions (short loops/B-roll always start at 0:00).
    static let minResumeDurationSeconds: Double = 120.0
    static let maxEntries: Int = 2_000
    private static let startDeadzoneSeconds: Double = 3.0
    private static let endDeadzoneSeconds: Double = 5.0
    private static let saveDebounceSeconds: TimeInterval = 1.2

    struct ResumeEntry: Codable, Equatable, Sendable {
        let itemId: String
        var seconds: Double
        var duration: Double
        var updatedAt: TimeInterval
    }

    private struct DiskPayload: Codable {
        let version: Int
        let entries: [ResumeEntry]
    }

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.trove.native.video.resume.io", qos: .utility)
    private var loadedRootPath: String? = nil
    private var entriesById: [String: ResumeEntry] = [:]
    private var pendingSaveWorkItem: DispatchWorkItem? = nil

    private init() {}

    /// Out-of-library JSON persistence path (`<STATE_DIR>/video-resume/positions.json`).
    func storageFileURL() -> URL {
        TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("video-resume", isDirectory: true)
        ).appendingPathComponent("positions.json")
    }

    /// Returns the saved playback timestamp (in seconds) for `itemId` if eligible for resume,
    /// or `nil` when the clip is short (`< 120s`), unvisited, or already watched to completion.
    func resumeSeconds(for itemId: String, duration: Double) -> Double? {
        let key = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }

        lock.lock()
        ensureLoadedLocked()
        let entry = entriesById[key]
        lock.unlock()

        guard let entry else { return nil }
        let effectiveDuration = duration > 0 ? duration : entry.duration
        guard effectiveDuration >= Self.minResumeDurationSeconds else { return nil }
        guard entry.seconds.isFinite,
              entry.seconds >= Self.startDeadzoneSeconds,
              entry.seconds <= max(Self.startDeadzoneSeconds, effectiveDuration - Self.endDeadzoneSeconds)
        else { return nil }
        return entry.seconds
    }

    /// Records the latest playback position for `itemId`.
    /// - Ignores short clips (`< 120s`).
    /// - Automatically clears the saved position when playback is within the first 3s or final 5s.
    func record(itemId: String, seconds: Double, duration: Double) {
        let key = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              seconds.isFinite,
              duration.isFinite,
              duration >= Self.minResumeDurationSeconds
        else { return }

        let now = Date().timeIntervalSince1970
        let shouldClear = seconds < Self.startDeadzoneSeconds || seconds >= (duration - Self.endDeadzoneSeconds)

        lock.lock()
        ensureLoadedLocked()
        var mutated = false
        if shouldClear {
            if entriesById.removeValue(forKey: key) != nil {
                mutated = true
            }
        } else {
            let clamped = max(Self.startDeadzoneSeconds, min(duration - Self.endDeadzoneSeconds, seconds))
            if let existing = entriesById[key], abs(existing.seconds - clamped) < 0.75 {
                // Avoid disk churn on tiny redundant writes while still refreshing recency on meaningful seek/pause.
                entriesById[key] = ResumeEntry(
                    itemId: key,
                    seconds: clamped,
                    duration: duration,
                    updatedAt: now
                )
            } else {
                entriesById[key] = ResumeEntry(
                    itemId: key,
                    seconds: clamped,
                    duration: duration,
                    updatedAt: now
                )
                enforceLRUCapLocked()
                mutated = true
            }
        }
        let targetURL = mutated ? storageFileURL() : nil
        lock.unlock()

        if let url = targetURL {
            scheduleDebouncedSave(to: url)
        }
    }

    /// Removes the saved resume position for a single item.
    func clear(itemId: String) {
        let key = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }

        lock.lock()
        ensureLoadedLocked()
        let removed = entriesById.removeValue(forKey: key) != nil
        let targetURL = removed ? storageFileURL() : nil
        lock.unlock()

        if let url = targetURL {
            scheduleDebouncedSave(to: url)
        }
    }

    /// Clears all persisted resume entries.
    func clearAll() {
        lock.lock()
        ensureLoadedLocked()
        entriesById.removeAll(keepingCapacity: false)
        let targetURL = storageFileURL()
        lock.unlock()

        scheduleDebouncedSave(to: targetURL)
    }

    /// Forces any pending debounced write to disk immediately (useful on app termination or unit tests).
    func flushSynchronously() {
        let (snapshot, url): ([ResumeEntry], URL) = lock.withLock {
            ensureLoadedLocked()
            pendingSaveWorkItem?.cancel()
            pendingSaveWorkItem = nil
            return (Array(entriesById.values), storageFileURL())
        }
        ioQueue.sync {
            Self.writeSnapshot(snapshot, to: url)
        }
    }

    /// Current entry count in memory (for diagnostics / verification probes).
    var entryCount: Int {
        lock.withLock {
            ensureLoadedLocked()
            return entriesById.count
        }
    }

    // MARK: - Internal Storage & LRU Maintenance

    private func ensureLoadedLocked() {
        let rootPath = TrovePaths.stateRoot().path
        if loadedRootPath == rootPath { return }
        loadedRootPath = rootPath
        entriesById.removeAll(keepingCapacity: true)

        let url = storageFileURL()
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data),
              payload.version == 1
        else { return }

        for entry in payload.entries where !entry.itemId.isEmpty && entry.seconds.isFinite && entry.duration.isFinite {
            entriesById[entry.itemId] = entry
        }
        enforceLRUCapLocked()
    }

    private func enforceLRUCapLocked() {
        guard entriesById.count > Self.maxEntries else { return }
        let sorted = entriesById.values.sorted { $0.updatedAt > $1.updatedAt }
        var kept: [String: ResumeEntry] = [:]
        kept.reserveCapacity(Self.maxEntries)
        for entry in sorted.prefix(Self.maxEntries) {
            kept[entry.itemId] = entry
        }
        entriesById = kept
    }

    private func scheduleDebouncedSave(to url: URL) {
        lock.lock()
        pendingSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot: [ResumeEntry] = self.lock.withLock {
                self.pendingSaveWorkItem = nil
                return Array(self.entriesById.values)
            }
            Self.writeSnapshot(snapshot, to: url)
        }
        pendingSaveWorkItem = work
        lock.unlock()

        ioQueue.asyncAfter(deadline: .now() + Self.saveDebounceSeconds, execute: work)
    }

    private static func writeSnapshot(_ entries: [ResumeEntry], to url: URL) {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let sorted = entries.sorted { $0.updatedAt > $1.updatedAt }
        let payload = DiskPayload(version: 1, entries: Array(sorted.prefix(maxEntries)))
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
