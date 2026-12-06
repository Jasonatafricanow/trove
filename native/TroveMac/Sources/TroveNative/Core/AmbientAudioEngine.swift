import Accelerate
import AppKit
import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted when `AmbientAudioEngine` starts audible playback so active video players and wall hover audio stop cleanly.
    static let troveStopConflictingVideoAudio = Notification.Name("trove.stopConflictingVideoAudio")
}

/// Single stem track belonging to a multi-track audio asset (`CompoundKind.audioStems`).
struct AudioStemTrack: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let path: String
    var isMuted: Bool
    var isSolo: Bool
    var gain: Float
    var isAvailable: Bool

    init(
        id: String,
        label: String,
        path: String,
        isMuted: Bool = false,
        isSolo: Bool = false,
        gain: Float = 1.0,
        isAvailable: Bool = true
    ) {
        self.id = id
        self.label = label
        self.path = path
        self.isMuted = isMuted
        self.isSolo = isSolo
        self.gain = max(0.0, min(1.5, gain))
        self.isAvailable = isAvailable
    }

    /// Shared stem resolver for `AudioStudioStageView`, `LightboxOverlayView`, `AudioWaveformStripHostView`,
    /// and `InspectorView` so multi-track Stem resolution never diverges across surfaces.
    static func resolve(
        from context: AssetStageContext,
        primaryPath: String
    ) -> [AudioStemTrack] {
        guard context.compoundKind == .audioStems
            || context.members.contains(where: { $0.role.lowercased().contains("stem") })
        else { return [] }
        let assetKey = context.itemId.isEmpty ? primaryPath : context.itemId
        var out: [AudioStemTrack] = []
        var seenPaths: Set<String> = []

        for m in context.members {
            guard let resolved = m.resolvedPath, !resolved.isEmpty, seenPaths.insert(resolved).inserted else {
                continue
            }
            let niceLabel = m.subLabel.isEmpty ? m.displayFileName : m.subLabel
            let available = !ICloudPlatformService.isDataless(path: resolved)
                && FileManager.default.fileExists(atPath: resolved)
            out.append(AudioStemTrack(
                id: m.id.isEmpty ? resolved : m.id,
                label: niceLabel,
                path: resolved,
                isAvailable: available
            ))
        }
        if !out.isEmpty, !primaryPath.isEmpty, seenPaths.insert(primaryPath).inserted {
            let primaryAvailable = !ICloudPlatformService.isDataless(path: primaryPath)
                && FileManager.default.fileExists(atPath: primaryPath)
            out.insert(
                AudioStemTrack(
                    id: "primary_\(assetKey)",
                    label: URL(fileURLWithPath: primaryPath).deletingPathExtension().lastPathComponent,
                    path: primaryPath,
                    isAvailable: primaryAvailable
                ),
                at: 0
            )
        }
        return out.count >= 2 ? out : []
    }
}

enum AmbientAudioError: LocalizedError, Sendable {
    case noActiveAudio
    case fileMissing(String)
    case datalessCloudFile(String)
    case unsupportedFormat(String)
    case invalidRegion(Double, Double)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noActiveAudio:
            return TroveL10n.t("audio.error.no_active", fallback: "当前没有正在试听的音频资产")
        case .fileMissing(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return String(
                format: TroveL10n.t("audio.error.file_missing", fallback: "音频文件不存在：%@"),
                name
            )
        case .datalessCloudFile(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return String(
                format: TroveL10n.t("audio.error.cloud_only", fallback: "音频文件仅存于云端，请先下载原文件：%@"),
                name
            )
        case .unsupportedFormat(let path):
            let ext = URL(fileURLWithPath: path).pathExtension.uppercased()
            let label = ext.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : ext
            return String(
                format: TroveL10n.t("audio.error.unsupported_format", fallback: "暂不支持此音频格式或文件已损坏：%@"),
                label
            )
        case .invalidRegion(let start, let end):
            return String(
                format: TroveL10n.t("audio.error.invalid_region", fallback: "无效的切片区间：%.2fs .. %.2fs"),
                start,
                end
            )
        case .exportFailed(let reason):
            return String(
                format: TroveL10n.t("audio.error.export_failed", fallback: "无损 WAV 切片导出失败：%@"),
                reason
            )
        }
    }
}

/// Thread-safe lock-protected peak meter box written by real-time audio taps and read at 20Hz on MainActor.
private final class StemMeterStore: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [String: Float] = [:]

    func update(stemId: String, rms: Float) {
        let normalized = max(0.0, min(1.0, rms))
        lock.lock()
        let prev = levels[stemId] ?? 0
        // Fast attack, smooth decay for crisp visual metering.
        levels[stemId] = normalized > prev ? normalized : (prev * 0.72 + normalized * 0.28)
        lock.unlock()
    }

    func snapshot() -> [String: Float] {
        lock.lock()
        let copy = levels
        lock.unlock()
        return copy
    }

    func clear() {
        lock.lock()
        levels.removeAll()
        lock.unlock()
    }
}

/// Cross-folder persistent audio audition engine supporting:
/// - Single-track playback via `AVPlayer` with seamless loop, half/full `I..O` region loop,
///   async off-main metadata probing, and observed `.failed` diagnostics
/// - Built-in General MIDI playback via `AVMIDIPlayer` + macOS `gs_instruments.dls`
/// - Synchronized multi-track Stem playback via `AVAudioEngine` + dedicated `AVAudioMixerNode`
///   submixer (`node_i -> stemSubMixer -> timePitch -> mainMixerNode`) with real-time RMS metering,
///   sample-locked `toggleStemMute(id:)` / `toggleStemSolo(id:)` / `setStemGain(id:gain:)`,
///   and `AVAudioEngineConfigurationChange` audio-device hot-swap recovery
/// - Lossless `I..O` PCM WAV slicing (preserving 24/32-bit depth & resampling mixed-SR stems)
///   strictly inside `FileManager.default.temporaryDirectory` (100% zero In-Place library pollution).
@MainActor
final class AmbientAudioEngine: ObservableObject {
    static let shared = AmbientAudioEngine()

    @Published private(set) var currentAssetId: String? = nil
    @Published private(set) var currentTitle: String = ""
    @Published private(set) var currentPath: String? = nil
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var loopEnabled: Bool = false
    @Published private(set) var stems: [AudioStemTrack] = []
    @Published private(set) var stemLevels: [String: Float] = [:]
    @Published var inPoint: Double? = nil
    @Published var outPoint: Double? = nil
    @Published var volume: Float = 1.0 {
        didSet {
            let clamped = max(0.0, min(1.0, volume))
            if clamped != volume {
                volume = clamped
                return
            }
            if clamped > 0.001 && isMuted {
                isMuted = false
            }
            applyMasterVolume()
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            applyMasterVolume()
        }
    }
    @Published private(set) var lastError: String? = nil

    private var duckingMultiplier: Float = 1.0
    private var backendGeneration: UInt64 = 0
    private var pendingAsyncLoadGeneration: UInt64 = 0

    // Single-track AVPlayer state
    private var avPlayer: AVPlayer?
    private var playerTimeObserver: Any?
    private var playerEndObserver: NSObjectProtocol?
    private var playerFailObserver: NSObjectProtocol?
    private var playerItemStatusObs: NSKeyValueObservation?
    private var playerTimeControlObs: NSKeyValueObservation?
    private var durationProbeTask: Task<Void, Never>?
    private var isSeekingRegionLoop: Bool = false

    // Single-track AVMIDIPlayer state (.mid / .midi)
    private var midiPlayer: AVMIDIPlayer?
    private var midiTimer: Timer?
    private var isMIDIActive: Bool = false
    private var midiPlaySessionToken: UInt64 = 0
    private var midiSilencedByMute: Bool = false
    private var midiVirtualAnchorTime: Double = 0
    private var midiVirtualWallStart: CFTimeInterval = 0
    private static let midiVolumeLimitationNote = "MIDI 试听（AVMIDIPlayer）暂不支持连续音量调节，仅支持静音或原音量播放"

    // Multi-track Stem AVAudioEngine state
    private struct StemPlaybackSlot {
        let stemId: String
        let file: AVAudioFile
        let node: AVAudioPlayerNode
        let sampleRate: Double
        let totalFrames: AVAudioFramePosition
    }

    private var stemEngine: AVAudioEngine?
    private var stemSubMixer: AVAudioMixerNode?
    private var stemTimePitch: AVAudioUnitTimePitch?
    private var stemConfigObserver: NSObjectProtocol?
    private var stemSlots: [StemPlaybackSlot] = []
    private var stemLoadTask: Task<Void, Never>?
    private var stemTimer: Timer?
    private var stemAnchorSec: Double = 0
    private var stemAnchorWallTime: CFTimeInterval = 0
    private var isMultiTrackActive: Bool = false
    private let stemMeterStore = StemMeterStore()

    private nonisolated static let sliceTempSubdirName = "trove-audio-slices"
    private nonisolated static let sliceChunkFrames: AVAudioFrameCount = 32_768
    private nonisolated static let sliceTempMaxAgeSeconds: TimeInterval = 24 * 60 * 60
    private nonisolated static let builtInSoundBankPath = "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls"
    private nonisolated static let midiExts: Set<String> = ["mid", "midi"]
    private nonisolated static let unsupportedNativeExts: Set<String> = ["wma"]

    private init() {}

    // MARK: - Playback Controls

    /// Prepares an audio asset in the engine without starting audio output (eliminates audible pops
    /// when adjusting `I`/`O`/speed/loop on a paused track in `AudioStudioStageView`).
    func prepare(
        assetId: String,
        title: String,
        path: String,
        stems: [AudioStemTrack] = [],
        durationHint: Double = 0
    ) {
        play(
            assetId: assetId,
            title: title,
            path: path,
            stems: stems,
            startAt: nil,
            autoPlay: false,
            durationHint: durationHint
        )
    }

    /// Starts auditioning `assetId` across folder/domain/moodboard switches without interruption.
    /// When `stems.count >= 2`, engages synchronized multi-track `AVAudioEngine`; otherwise uses `AVPlayer` / `AVMIDIPlayer`.
    /// Preserves full backward compatibility while supporting seamless `startAt` handoff and `autoPlay: false`.
    func play(
        assetId: String,
        title: String,
        path: String,
        stems: [AudioStemTrack] = [],
        startAt: Double? = nil,
        autoPlay: Bool = true,
        durationHint: Double = 0
    ) {
        lastError = nil

        if autoPlay {
            stopConflictingAudioSources()
        }

        let normalizedStems = stems.filter { !$0.path.isEmpty }
        let isSameAsset = (currentAssetId == assetId)
            && (currentPath == path)
            && (self.stems.map(\.path) == normalizedStems.map(\.path))

        if isSameAsset && (avPlayer != nil || isMultiTrackActive || isMIDIActive) {
            if let explicitStart = startAt {
                seek(to: explicitStart)
            } else if autoPlay {
                let restartAt = effectiveRegionStart() ?? 0
                seek(to: restartAt)
            }
            if autoPlay && !isPlaying {
                togglePlayPause()
            }
            return
        }

        teardownBackends()
        backendGeneration &+= 1

        currentAssetId = assetId
        currentTitle = title.isEmpty ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent : title
        currentPath = path
        let initialSeek = max(0, startAt ?? 0)
        currentTime = initialSeek
        duration = max(0, durationHint)
        inPoint = nil
        outPoint = nil
        isPlaying = false

        // Annotate per-stem availability so unavailable/cloud stems never show as falsely active.
        let annotatedStems: [AudioStemTrack] = normalizedStems.map { stem in
            var copy = stem
            copy.isAvailable = !ICloudPlatformService.isDataless(path: stem.path)
                && FileManager.default.fileExists(atPath: stem.path)
            return copy
        }
        self.stems = annotatedStems

        // Download-storm guard: never open dataless iCloud placeholders.
        if ICloudPlatformService.isDataless(path: path) {
            lastError = AmbientAudioError.datalessCloudFile(path).localizedDescription
            return
        }

        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if Self.unsupportedNativeExts.contains(ext) {
            lastError = AmbientAudioError.unsupportedFormat(path).localizedDescription
            return
        }

        let effectiveAutoPlay = autoPlay && !PrivacyVaultController.shared.isPrivacyShieldActive

        if annotatedStems.count >= 2 {
            let readableStems = annotatedStems.filter(\.isAvailable)
            if readableStems.count >= 2 {
                startMultiTrackEngineAsync(
                    stems: readableStems,
                    startAt: initialSeek,
                    autoPlay: effectiveAutoPlay
                )
                return
            }
        }

        guard FileManager.default.fileExists(atPath: path) else {
            lastError = AmbientAudioError.fileMissing(path).localizedDescription
            return
        }

        if Self.midiExts.contains(ext) {
            startMIDIPlayer(path: path, startAt: initialSeek, autoPlay: effectiveAutoPlay)
            return
        }

        startSingleTrackPlayer(path: path, startAt: initialSeek, autoPlay: effectiveAutoPlay)
    }

    func togglePlayPause() {
        guard currentAssetId != nil else { return }
        if isPlaying {
            pause()
            return
        }

        stopConflictingAudioSources()

        if isMultiTrackActive {
            resumeMultiTrack(from: currentTime)
        } else if isMIDIActive, let midi = midiPlayer {
            if duration > 0 && currentTime >= max(0, duration - 0.03) {
                let target = effectiveRegionStart() ?? 0
                seek(to: target)
            }
            resumeMIDIPlayer(midi: midi)
        } else if let player = avPlayer {
            if player.currentItem?.status == .failed {
                if let path = currentPath {
                    lastError = AmbientAudioError.unsupportedFormat(path).localizedDescription
                }
                isPlaying = false
                return
            }
            if duration > 0 && currentTime >= max(0, duration - 0.03) {
                let target = effectiveRegionStart() ?? 0
                seek(to: target)
            }
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        } else if let path = currentPath, let aid = currentAssetId {
            play(assetId: aid, title: currentTitle, path: path, stems: stems, startAt: currentTime, autoPlay: true)
        }
    }

    func pause() {
        guard isPlaying else { return }
        if isMultiTrackActive {
            stemAnchorSec = currentTime
            for slot in stemSlots {
                slot.node.pause()
            }
            stemTimer?.invalidate()
            stemTimer = nil
            isPlaying = false
            stemLevels = [:]
        } else if isMIDIActive, let midi = midiPlayer {
            midiPlaySessionToken &+= 1
            if !midiSilencedByMute {
                currentTime = max(0, midi.currentPosition)
            }
            midi.stop()
            midiSilencedByMute = false
            midiTimer?.invalidate()
            midiTimer = nil
            isPlaying = false
        } else if let player = avPlayer {
            player.pause()
            isPlaying = false
        }
    }

    /// Unconditionally silences any active playback AND cancels pending async Stems/MIDI loads
    /// (used by Boss Key Privacy Shield and Private Vault auto-lock so in-flight loads never start audio).
    func silenceAndCancelPending() {
        pendingAsyncLoadGeneration &+= 1
        durationProbeTask?.cancel()
        durationProbeTask = nil
        stemLoadTask?.cancel()
        stemLoadTask = nil
        isSeekingRegionLoop = false

        if isMultiTrackActive {
            stemAnchorSec = currentTime
            for slot in stemSlots {
                slot.node.pause()
            }
            stemTimer?.invalidate()
            stemTimer = nil
            stemLevels = [:]
        }
        if isMIDIActive, let midi = midiPlayer {
            midiPlaySessionToken &+= 1
            if !midiSilencedByMute {
                currentTime = max(0, midi.currentPosition)
            }
            midi.stop()
            midiSilencedByMute = false
            midiTimer?.invalidate()
            midiTimer = nil
        }
        if let player = avPlayer {
            player.pause()
        }
        isPlaying = false
    }

    func stop() {
        teardownBackends()
        currentAssetId = nil
        currentTitle = ""
        currentPath = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        stems = []
        stemLevels = [:]
        inPoint = nil
        outPoint = nil
        lastError = nil
        duckingMultiplier = 1.0
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        currentTime = clamped

        if isMultiTrackActive {
            stemAnchorSec = clamped
            stemAnchorWallTime = CACurrentMediaTime()
            if isPlaying {
                scheduleAndStartAllStems(from: clamped)
            }
        } else if isMIDIActive, let midi = midiPlayer {
            midi.currentPosition = clamped
            midiVirtualAnchorTime = clamped
            midiVirtualWallStart = CACurrentMediaTime()
        } else if let player = avPlayer {
            let cm = CMTime(seconds: clamped, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func setRate(_ rate: Float) {
        let clamped = max(0.25, min(4.0, rate))
        playbackRate = clamped

        if isMultiTrackActive {
            if isPlaying {
                stemAnchorSec = currentTime
                stemAnchorWallTime = CACurrentMediaTime()
            }
            stemTimePitch?.rate = clamped
        } else if isMIDIActive, let midi = midiPlayer {
            if midiSilencedByMute && isPlaying {
                midiVirtualAnchorTime = currentTime
                midiVirtualWallStart = CACurrentMediaTime()
            }
            midi.rate = clamped
        } else if let player = avPlayer, isPlaying {
            player.rate = clamped
        }
    }

    func toggleLoop() {
        loopEnabled.toggle()
    }

    func toggleMute() {
        isMuted.toggle()
    }

    /// Temporary gain ducking multiplier used by `AudioHoverPreviewController` when the user holds `⌥`
    /// to hover-audition a wall tile while the persistent Dock is playing.
    func setDuckingMultiplier(_ multiplier: Float) {
        duckingMultiplier = max(0.0, min(1.0, multiplier))
        applyMasterVolume()
    }

    func clearError() {
        lastError = nil
    }

    func toggleStemMute(id: String) {
        guard let idx = stems.firstIndex(where: { $0.id == id }), stems[idx].isAvailable else { return }
        stems[idx].isMuted.toggle()
        if stems[idx].isMuted {
            stems[idx].isSolo = false
        }
        applyStemMixVolumes()
    }

    func toggleStemSolo(id: String) {
        guard let idx = stems.firstIndex(where: { $0.id == id }), stems[idx].isAvailable else { return }
        stems[idx].isSolo.toggle()
        if stems[idx].isSolo {
            stems[idx].isMuted = false
        }
        applyStemMixVolumes()
    }

    func setStemGain(id: String, gain: Float) {
        guard let idx = stems.firstIndex(where: { $0.id == id }), stems[idx].isAvailable else { return }
        stems[idx].gain = max(0.0, min(1.5, gain))
        applyStemMixVolumes()
    }

    func clearRegion() {
        inPoint = nil
        outPoint = nil
    }

    // MARK: - Lossless I..O WAV Slice Export & Drag Promise (Temp-Dir Only, Zero In-Place Pollution)

    /// Exports the `[inSec, outSec]` region of the currently loaded track (or live audible stem mix)
    /// as a lossless PCM `.wav` file strictly inside `FileManager.default.temporaryDirectory`.
    func exportSelectedRegionWAV(inSec: Double, outSec: Double) async throws -> URL {
        guard let path = currentPath, !path.isEmpty else {
            throw AmbientAudioError.noActiveAudio
        }
        let stemSnapshot = stems
        let baseName = currentTitle.isEmpty
            ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            : currentTitle
        return try await Self.exportRegionWAV(
            sourcePath: path,
            stems: stemSnapshot,
            inSec: inSec,
            outSec: outSec,
            baseName: baseName
        )
    }

    /// Creates an AppKit `NSFilePromiseProvider` for direct drag-out of the lossless `[inSec, outSec]` WAV slice
    /// into DAWs (Logic, Ableton, Premiere, DaVinci) or Finder with zero writes to the source library directory.
    func makeDragFilePromiseProvider(inSec: Double, outSec: Double) -> NSFilePromiseProvider? {
        guard let path = currentPath, !path.isEmpty else { return nil }
        let baseName = currentTitle.isEmpty
            ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            : currentTitle
        return makeDragFilePromiseProvider(
            sourcePath: path,
            baseName: baseName,
            inSec: inSec,
            outSec: outSec,
            stems: stems
        )
    }

    /// Creates an `NSFilePromiseProvider` for any explicit audio path & `[inSec, outSec]` region
    /// (supports dragging slices directly from virtualized strip rows without changing active playback).
    func makeDragFilePromiseProvider(
        sourcePath: String,
        baseName: String,
        inSec: Double,
        outSec: Double,
        stems: [AudioStemTrack] = []
    ) -> NSFilePromiseProvider? {
        guard !sourcePath.isEmpty,
              inSec.isFinite,
              outSec.isFinite,
              outSec > inSec + 0.005,
              !ICloudPlatformService.isDataless(path: sourcePath),
              FileManager.default.fileExists(atPath: sourcePath)
        else { return nil }

        let ext = URL(fileURLWithPath: sourcePath).pathExtension.lowercased()
        if Self.midiExts.contains(ext) || Self.unsupportedNativeExts.contains(ext) {
            lastError = Self.midiExts.contains(ext)
                ? AmbientAudioError.exportFailed("MIDI 文件（.\(ext.uppercased())）暂不支持无损 WAV 切片导出，请先在 DAW 中渲染为音频文件").localizedDescription
                : AmbientAudioError.unsupportedFormat(sourcePath).localizedDescription
            return nil
        }

        if stems.count >= 2 {
            let localStems = stems.filter {
                $0.isAvailable
                    && !ICloudPlatformService.isDataless(path: $0.path)
                    && FileManager.default.fileExists(atPath: $0.path)
            }
            if !localStems.isEmpty && Self.resolvedAudibleStems(localStems).isEmpty {
                lastError = AmbientAudioError.exportFailed("所有 Stem 音轨均已静音，请至少取消静音一条音轨后再导出切片").localizedDescription
                return nil
            }
        }

        let sanitized = Self.sanitizedSliceFilename(baseName: baseName, inSec: inSec, outSec: outSec)
        let delegate = AudioSliceFilePromiseDelegate(
            sourcePath: sourcePath,
            stems: stems,
            baseName: baseName,
            inSec: inSec,
            outSec: outSec,
            suggestedFileName: sanitized
        )
        return AudioSlicePromiseProvider(ownedDelegate: delegate)
    }

    /// Pure offline lossless PCM WAV region exporter writing strictly into `FileManager.default.temporaryDirectory`.
    nonisolated static func exportRegionWAV(
        sourcePath: String,
        stems: [AudioStemTrack] = [],
        inSec: Double,
        outSec: Double,
        baseName: String = ""
    ) async throws -> URL {
        guard inSec.isFinite, outSec.isFinite, outSec > inSec + 0.001 else {
            throw AmbientAudioError.invalidRegion(inSec, outSec)
        }
        guard !sourcePath.isEmpty else {
            throw AmbientAudioError.noActiveAudio
        }
        guard !ICloudPlatformService.isDataless(path: sourcePath) else {
            throw AmbientAudioError.datalessCloudFile(sourcePath)
        }
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            throw AmbientAudioError.fileMissing(sourcePath)
        }

        let ext = URL(fileURLWithPath: sourcePath).pathExtension.lowercased()
        if Self.midiExts.contains(ext) {
            throw AmbientAudioError.exportFailed("MIDI 文件（.\(ext.uppercased())）暂不支持直接无损 WAV 切片导出，请先在 DAW 中渲染为音频文件")
        }
        if Self.unsupportedNativeExts.contains(ext) {
            throw AmbientAudioError.unsupportedFormat(sourcePath)
        }

        if stems.count >= 2 {
            let localAvailableStems = stems.filter {
                $0.isAvailable
                    && !ICloudPlatformService.isDataless(path: $0.path)
                    && FileManager.default.fileExists(atPath: $0.path)
            }
            if !localAvailableStems.isEmpty && resolvedAudibleStems(localAvailableStems).isEmpty {
                throw AmbientAudioError.exportFailed("当前所有 Stem 音轨均已静音，请至少取消静音一条音轨后再导出 WAV 切片")
            }
        }

        let resolvedBase = baseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
            : baseName

        return try await Task.detached(priority: .userInitiated) {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent(sliceTempSubdirName, isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            pruneExpiredSliceTempFiles(in: tempRoot)

            let uniqueTag = String(UUID().uuidString.prefix(8)).lowercased()
            let fileName = sanitizedSliceFilename(
                baseName: resolvedBase,
                inSec: inSec,
                outSec: outSec,
                uniqueSuffix: uniqueTag
            )
            let outURL = tempRoot.appendingPathComponent(fileName)

            do {
                if stems.count >= 2 {
                    let localAvailableStems = stems.filter {
                        $0.isAvailable
                            && !ICloudPlatformService.isDataless(path: $0.path)
                            && FileManager.default.fileExists(atPath: $0.path)
                    }
                    if !localAvailableStems.isEmpty {
                        let audibleStems = resolvedAudibleStems(localAvailableStems)
                        guard !audibleStems.isEmpty else {
                            throw AmbientAudioError.exportFailed("当前所有 Stem 音轨均已静音，请至少取消静音一条音轨后再导出 WAV 切片")
                        }
                        try writeMixedStemSliceWAV(
                            stems: audibleStems,
                            inSec: inSec,
                            outSec: outSec,
                            to: outURL
                        )
                    } else {
                        try writeSingleTrackSliceWAV(
                            sourcePath: sourcePath,
                            inSec: inSec,
                            outSec: outSec,
                            to: outURL
                        )
                    }
                } else {
                    try writeSingleTrackSliceWAV(
                        sourcePath: sourcePath,
                        inSec: inSec,
                        outSec: outSec,
                        to: outURL
                    )
                }
                return outURL
            } catch {
                try? FileManager.default.removeItem(at: outURL)
                throw error
            }
        }.value
    }

    // MARK: - Single-Track AVPlayer Backend (Async Off-Main Probe + Status Observation)

    private func startSingleTrackPlayer(path: String, startAt: Double, autoPlay: Bool) {
        let url = URL(fileURLWithPath: path)
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = effectiveOutputVolume()
        player.actionAtItemEnd = .pause
        avPlayer = player
        isMultiTrackActive = false
        isMIDIActive = false

        let capturedGen = backendGeneration

        // Async off-main duration probing (never blocks @MainActor with sync AVAudioFile open).
        durationProbeTask = Task { @MainActor [weak self] in
            var resolvedSec: Double = 0
            if let cmDur = try? await asset.load(.duration) {
                let sec = CMTimeGetSeconds(cmDur)
                if sec.isFinite && sec > 0 {
                    resolvedSec = sec
                }
            }
            if resolvedSec <= 0 {
                // Off-main CoreAudio fallback probe for OGG/Opus/CAF when AVURLAsset reports indefinite.
                resolvedSec = await Task.detached(priority: .utility) { () -> Double in
                    guard let probed = try? AVAudioFile(forReading: url),
                          probed.processingFormat.sampleRate > 0
                    else { return 0 }
                    let sec = Double(probed.length) / probed.processingFormat.sampleRate
                    return (sec.isFinite && sec > 0) ? sec : 0
                }.value
            }
            guard !Task.isCancelled,
                  let self,
                  self.backendGeneration == capturedGen,
                  self.avPlayer === player
            else { return }
            if resolvedSec > 0 {
                self.duration = resolvedSec
            }
        }

        // Observe AVPlayerItem.status so unsupported/corrupt tracks never stick at isPlaying=true in silence.
        playerItemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.avPlayer === player
                else { return }
                if observedItem.status == .failed {
                    self.isPlaying = false
                    let reason = observedItem.error?.localizedDescription
                    if let reason, !reason.isEmpty {
                        self.lastError = "\(AmbientAudioError.unsupportedFormat(path).localizedDescription) (\(reason))"
                    } else {
                        self.lastError = AmbientAudioError.unsupportedFormat(path).localizedDescription
                    }
                }
            }
        }

        playerTimeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.avPlayer === player
                else { return }
                if observedPlayer.timeControlStatus == .paused,
                   observedPlayer.currentItem?.status == .failed
                {
                    self.isPlaying = false
                }
            }
        }

        playerFailObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let errText = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.avPlayer === player
                else { return }
                self.isPlaying = false
                if let errText, !errText.isEmpty {
                    self.lastError = "\(AmbientAudioError.unsupportedFormat(path).localizedDescription) (\(errText))"
                } else {
                    self.lastError = AmbientAudioError.unsupportedFormat(path).localizedDescription
                }
            }
        }

        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        playerTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.avPlayer === player
                else { return }
                if !self.isSeekingRegionLoop {
                    self.currentTime = max(0, sec)
                }
                if self.isPlaying,
                   !self.isSeekingRegionLoop,
                   let regionEnd = self.effectiveRegionEnd(),
                   sec >= regionEnd - 0.02
                {
                    if self.loopEnabled {
                        let start = self.effectiveRegionStart() ?? 0
                        self.isSeekingRegionLoop = true
                        let cm = CMTime(seconds: start, preferredTimescale: 600)
                        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.backendGeneration == capturedGen,
                                      self.avPlayer === player
                                else { return }
                                self.isSeekingRegionLoop = false
                                self.currentTime = start
                                if finished && self.isPlaying {
                                    player.playImmediately(atRate: self.playbackRate)
                                }
                            }
                        }
                    } else {
                        self.pause()
                    }
                }
            }
        }

        playerEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.avPlayer === player
                else { return }
                if self.loopEnabled {
                    let start = self.effectiveRegionStart() ?? 0
                    self.isSeekingRegionLoop = true
                    let cm = CMTime(seconds: start, preferredTimescale: 600)
                    player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.backendGeneration == capturedGen,
                                  self.avPlayer === player
                            else { return }
                            self.isSeekingRegionLoop = false
                            self.currentTime = start
                            if finished && self.isPlaying && !PrivacyVaultController.shared.isPrivacyShieldActive {
                                player.playImmediately(atRate: self.playbackRate)
                                self.isPlaying = true
                            } else {
                                player.pause()
                                self.isPlaying = false
                            }
                        }
                    }
                } else {
                    self.isPlaying = false
                    if self.duration > 0 {
                        self.currentTime = self.duration
                    }
                }
            }
        }

        if startAt > 0.01 {
            let cm = CMTime(seconds: startAt, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        if autoPlay {
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        } else {
            isPlaying = false
        }
    }

    // MARK: - Single-Track AVMIDIPlayer Backend (.mid / .midi)

    private func startMIDIPlayer(path: String, startAt: Double, autoPlay: Bool) {
        let url = URL(fileURLWithPath: path)
        let bankURL: URL? = FileManager.default.fileExists(atPath: Self.builtInSoundBankPath)
            ? URL(fileURLWithPath: Self.builtInSoundBankPath)
            : nil
        let capturedGen = backendGeneration
        let capturedAsyncGen = pendingAsyncLoadGeneration

        struct PreparedMIDIBox: @unchecked Sendable {
            let player: AVMIDIPlayer?
        }

        durationProbeTask = Task { @MainActor [weak self] in
            let box: PreparedMIDIBox = await Task.detached(priority: .userInitiated) {
                guard let midi = try? AVMIDIPlayer(contentsOf: url, soundBankURL: bankURL) else {
                    return PreparedMIDIBox(player: nil)
                }
                midi.prepareToPlay()
                return PreparedMIDIBox(player: midi)
            }.value
            let preparedMIDI = box.player

            guard !Task.isCancelled,
                  let self,
                  self.backendGeneration == capturedGen,
                  self.pendingAsyncLoadGeneration == capturedAsyncGen
            else { return }
            guard let midi = preparedMIDI, midi.duration > 0 else {
                self.lastError = AmbientAudioError.unsupportedFormat(path).localizedDescription
                self.isPlaying = false
                return
            }

            self.midiPlayer = midi
            self.isMIDIActive = true
            self.duration = midi.duration
            midi.rate = self.playbackRate
            let clampedStart = max(0, min(midi.duration, startAt))
            midi.currentPosition = clampedStart
            self.currentTime = clampedStart

            if autoPlay && !PrivacyVaultController.shared.isPrivacyShieldActive {
                self.resumeMIDIPlayer(midi: midi)
            }
        }
    }

    private var shouldSilenceMIDIOutput: Bool {
        isMuted || volume <= 0.001 || duckingMultiplier < 0.99
    }

    private func resumeMIDIPlayer(midi: AVMIDIPlayer) {
        let capturedGen = backendGeneration
        midi.rate = playbackRate

        if shouldSilenceMIDIOutput {
            midiPlaySessionToken &+= 1
            midi.stop()
            midiSilencedByMute = true
            midiVirtualAnchorTime = currentTime
            midiVirtualWallStart = CACurrentMediaTime()
            isPlaying = true
            startMIDIClockTimer()
            return
        }

        midiSilencedByMute = false
        if volume < 0.99 && volume > 0.001 && lastError == nil {
            lastError = Self.midiVolumeLimitationNote
        }

        midiPlaySessionToken &+= 1
        let playToken = midiPlaySessionToken
        midi.play { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.midiPlaySessionToken == playToken,
                      self.midiPlayer === midi,
                      self.isPlaying,
                      !self.midiSilencedByMute
                else { return }
                if self.loopEnabled {
                    let start = self.effectiveRegionStart() ?? 0
                    midi.currentPosition = start
                    self.currentTime = start
                    self.resumeMIDIPlayer(midi: midi)
                } else {
                    self.isPlaying = false
                    self.midiTimer?.invalidate()
                    self.midiTimer = nil
                    self.currentTime = self.duration
                }
            }
        }
        isPlaying = true
        startMIDIClockTimer()
    }

    private func startMIDIClockTimer() {
        midiTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickMIDIClock()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        midiTimer = timer
    }

    private func tickMIDIClock() {
        guard isMIDIActive, isPlaying, let midi = midiPlayer else { return }
        if midiSilencedByMute {
            let elapsed = max(0, CACurrentMediaTime() - midiVirtualWallStart) * Double(playbackRate)
            let pos = max(0, midiVirtualAnchorTime + elapsed)
            let endBound = effectiveRegionEnd() ?? duration
            if endBound > 0 && pos >= endBound - 0.02 {
                if loopEnabled {
                    let start = effectiveRegionStart() ?? 0
                    midiVirtualAnchorTime = start
                    midiVirtualWallStart = CACurrentMediaTime()
                    midi.currentPosition = start
                    currentTime = start
                } else {
                    currentTime = endBound
                    pause()
                }
                return
            }
            currentTime = duration > 0 ? min(duration, pos) : pos
            return
        }

        let pos = max(0, midi.currentPosition)
        currentTime = duration > 0 ? min(duration, pos) : pos
        if let endBound = effectiveRegionEnd(), pos >= endBound - 0.02 {
            if loopEnabled {
                let start = effectiveRegionStart() ?? 0
                midi.currentPosition = start
                currentTime = start
            } else {
                pause()
            }
        }
    }

    // MARK: - Synchronized Multi-Track Stem AVAudioEngine Backend (P0-1 Fixed via stemSubMixer!)

    private func startMultiTrackEngineAsync(
        stems readableStems: [AudioStemTrack],
        startAt: Double,
        autoPlay: Bool
    ) {
        struct OpenedStemsBox: @unchecked Sendable {
            let files: [(stemId: String, file: AVAudioFile)]
        }

        let capturedGen = backendGeneration
        let capturedAsyncGen = pendingAsyncLoadGeneration
        stemLoadTask?.cancel()
        stemLoadTask = Task { @MainActor [weak self] in
            let box: OpenedStemsBox = await Task.detached(priority: .userInitiated) {
                var list: [(String, AVAudioFile)] = []
                list.reserveCapacity(readableStems.count)
                for stem in readableStems {
                    if Task.isCancelled { break }
                    let url = URL(fileURLWithPath: stem.path)
                    guard let file = try? AVAudioFile(forReading: url),
                          file.processingFormat.sampleRate > 0,
                          file.length > 0
                    else { continue }
                    list.append((stem.id, file))
                }
                return OpenedStemsBox(files: list)
            }.value
            let opened = box.files

            guard !Task.isCancelled,
                  let self,
                  self.backendGeneration == capturedGen,
                  self.pendingAsyncLoadGeneration == capturedAsyncGen
            else { return }
            self.stemLoadTask = nil
            self.assembleAndStartMultiTrackEngine(
                openedFiles: opened,
                startAt: startAt,
                autoPlay: autoPlay && !PrivacyVaultController.shared.isPrivacyShieldActive
            )
        }
    }

    private func assembleAndStartMultiTrackEngine(
        openedFiles: [(stemId: String, file: AVAudioFile)],
        startAt: Double,
        autoPlay: Bool
    ) {
        let openedIds = Set(openedFiles.map(\.stemId))
        for i in stems.indices where !openedIds.contains(stems[i].id) {
            stems[i].isAvailable = false
        }

        guard !openedFiles.isEmpty else {
            if let fallbackPath = currentPath, FileManager.default.fileExists(atPath: fallbackPath) {
                startSingleTrackPlayer(path: fallbackPath, startAt: startAt, autoPlay: autoPlay)
            } else if let fallbackPath = currentPath {
                lastError = AmbientAudioError.unsupportedFormat(fallbackPath).localizedDescription
            }
            return
        }

        let engine = AVAudioEngine()
        // Dedicated multi-input AVAudioMixerNode submixer prevents single-bus AVAudioUnitTimePitch
        // from disconnecting stems 0..N-2 and transparently resamples mixed sample-rate stems.
        let subMixer = AVAudioMixerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = playbackRate

        engine.attach(subMixer)
        engine.attach(timePitch)
        engine.connect(subMixer, to: timePitch, format: nil)
        engine.connect(timePitch, to: engine.mainMixerNode, format: nil)

        stemMeterStore.clear()
        var slots: [StemPlaybackSlot] = []
        var maxDuration: Double = 0

        for (stemId, file) in openedFiles {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: subMixer, format: file.processingFormat)

            let meterBox = stemMeterStore
            node.installTap(onBus: 0, bufferSize: 1024, format: file.processingFormat) { buffer, _ in
                let frames = Int(buffer.frameLength)
                guard frames > 0, let chData = buffer.floatChannelData else { return }
                let chCount = Int(buffer.format.channelCount)
                var sumSq: Float = 0
                for ch in 0..<chCount {
                    var chSq: Float = 0
                    vDSP_svesq(chData[ch], 1, &chSq, vDSP_Length(frames))
                    if chSq.isFinite { sumSq += chSq }
                }
                let meanSq = sumSq / Float(max(1, frames * chCount))
                let rms = sqrt(max(0, meanSq))
                // Perceptual curve so -36dBFS..0dBFS maps cleanly onto 0..1 UI meter bar.
                let visual = min(1.0, pow(rms * 2.4, 0.55))
                meterBox.update(stemId: stemId, rms: visual)
            }

            let dur = Double(file.length) / file.processingFormat.sampleRate
            if dur > maxDuration { maxDuration = dur }
            slots.append(StemPlaybackSlot(
                stemId: stemId,
                file: file,
                node: node,
                sampleRate: file.processingFormat.sampleRate,
                totalFrames: file.length
            ))
        }

        stemEngine = engine
        stemSubMixer = subMixer
        stemTimePitch = timePitch
        stemSlots = slots
        isMultiTrackActive = true
        duration = maxDuration
        stemAnchorSec = max(0, min(maxDuration, startAt))
        currentTime = stemAnchorSec

        // Observe audio output device hot-swap (AirPods, USB DAC, HDMI) so stems never stall silently.
        let capturedGen = backendGeneration
        stemConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.backendGeneration == capturedGen,
                      self.stemEngine === engine
                else { return }
                self.handleStemEngineConfigurationChanged()
            }
        }

        applyMasterVolume()
        applyStemMixVolumes()

        guard autoPlay else {
            isPlaying = false
            return
        }

        do {
            engine.prepare()
            try engine.start()
            scheduleAndStartAllStems(from: stemAnchorSec)
            isPlaying = true
            startStemClockTimer()
        } catch {
            // Gracefully preserve metadata & offline export capability in headless environments without audio output.
            lastError = error.localizedDescription
            isPlaying = false
        }
    }

    private func handleStemEngineConfigurationChanged() {
        guard isMultiTrackActive, let engine = stemEngine else { return }
        let wasPlaying = isPlaying
        let resumeAt = currentTime
        stemTimer?.invalidate()
        stemTimer = nil
        for slot in stemSlots {
            slot.node.stop()
        }
        guard wasPlaying else { return }

        do {
            engine.prepare()
            try engine.start()
            applyMasterVolume()
            applyStemMixVolumes()
            scheduleAndStartAllStems(from: resumeAt)
            isPlaying = true
            startStemClockTimer()
        } catch {
            isPlaying = false
            stemLevels = [:]
            lastError = error.localizedDescription
        }
    }

    private func resumeMultiTrack(from seconds: Double) {
        guard let engine = stemEngine else { return }
        if !engine.isRunning {
            do {
                engine.prepare()
                try engine.start()
            } catch {
                lastError = error.localizedDescription
                isPlaying = false
                return
            }
        }
        let target = (duration > 0 && seconds >= max(0, duration - 0.03))
            ? (effectiveRegionStart() ?? 0)
            : seconds
        scheduleAndStartAllStems(from: target)
        isPlaying = true
        startStemClockTimer()
    }

    private func scheduleAndStartAllStems(from startSec: Double) {
        guard !stemSlots.isEmpty else { return }
        let clampedStart = max(0, duration > 0 ? min(duration, startSec) : startSec)
        for slot in stemSlots {
            slot.node.stop()
        }

        var scheduledCount = 0
        for slot in stemSlots {
            let startFrame = AVAudioFramePosition((clampedStart * slot.sampleRate).rounded())
            guard startFrame < slot.totalFrames else { continue }
            let remaining = slot.totalFrames - startFrame
            let frameCount = AVAudioFrameCount(min(AVAudioFramePosition(UInt32.max), remaining))
            guard frameCount > 0 else { continue }
            slot.node.scheduleSegment(
                slot.file,
                startingFrame: startFrame,
                frameCount: frameCount,
                at: nil,
                completionHandler: nil
            )
            scheduledCount += 1
        }
        guard scheduledCount > 0 else { return }

        // Synchronize all player nodes onto a single future host-time clock so stems stay sample-locked.
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let leadNs: UInt64 = 25_000_000 // 25ms lead
        let leadTicks = (leadNs * UInt64(tb.denom)) / max(1, UInt64(tb.numer))
        let syncTime = AVAudioTime(hostTime: mach_absolute_time() + leadTicks)

        for slot in stemSlots {
            slot.node.play(at: syncTime)
        }
        stemAnchorSec = clampedStart
        stemAnchorWallTime = CACurrentMediaTime() + 0.025
        currentTime = clampedStart
    }

    private func startStemClockTimer() {
        stemTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickMultiTrackClock()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stemTimer = timer
    }

    private func tickMultiTrackClock() {
        guard isMultiTrackActive, isPlaying else { return }
        let elapsed = max(0, CACurrentMediaTime() - stemAnchorWallTime) * Double(playbackRate)
        let pos = stemAnchorSec + elapsed
        let endBound = effectiveRegionEnd() ?? duration

        // Publish real-time per-stem RMS meters (zeroed for muted/non-soloed stems).
        let rawSnap = stemMeterStore.snapshot()
        var scaled: [String: Float] = [:]
        scaled.reserveCapacity(stemSlots.count)
        let anySolo = stems.contains(where: { $0.isAvailable && $0.isSolo })
        let stemById = Dictionary(uniqueKeysWithValues: stems.map { ($0.id, $0) })
        for slot in stemSlots {
            if let track = stemById[slot.stemId] {
                let audible = track.isAvailable && (anySolo ? (track.isSolo && !track.isMuted) : !track.isMuted)
                scaled[slot.stemId] = audible ? min(1.0, (rawSnap[slot.stemId] ?? 0) * track.gain) : 0
            }
        }
        stemLevels = scaled

        if endBound > 0 && pos >= endBound {
            if loopEnabled {
                let restart = effectiveRegionStart() ?? 0
                scheduleAndStartAllStems(from: restart)
            } else {
                currentTime = endBound
                pause()
            }
            return
        }
        currentTime = duration > 0 ? min(duration, pos) : pos
    }

    private func stopConflictingAudioSources() {
        AudioHoverPreviewController.shared.stopImmediately()
        NotificationCenter.default.post(name: .troveStopWallHoverMedia, object: nil)
        NotificationCenter.default.post(name: .trovePauseActiveVideo, object: nil)
        NotificationCenter.default.post(name: .troveStopConflictingVideoAudio, object: nil)
    }

    private func effectiveOutputVolume() -> Float {
        (isMuted ? 0.0 : volume) * duckingMultiplier
    }

    private func applyMasterVolume() {
        let eff = effectiveOutputVolume()
        avPlayer?.volume = eff
        stemEngine?.mainMixerNode.outputVolume = eff

        if isMIDIActive, let midi = midiPlayer {
            if shouldSilenceMIDIOutput {
                if lastError == Self.midiVolumeLimitationNote {
                    lastError = nil
                }
                if isPlaying && !midiSilencedByMute {
                    midiPlaySessionToken &+= 1
                    currentTime = max(0, midi.currentPosition)
                    midi.stop()
                    midiSilencedByMute = true
                    midiVirtualAnchorTime = currentTime
                    midiVirtualWallStart = CACurrentMediaTime()
                    startMIDIClockTimer()
                } else if !isPlaying {
                    midiSilencedByMute = true
                }
            } else {
                if volume < 0.99 && volume > 0.001 {
                    if lastError == nil {
                        lastError = Self.midiVolumeLimitationNote
                    }
                } else if lastError == Self.midiVolumeLimitationNote {
                    lastError = nil
                }
                if isPlaying && midiSilencedByMute {
                    midiSilencedByMute = false
                    midi.currentPosition = currentTime
                    resumeMIDIPlayer(midi: midi)
                } else {
                    midiSilencedByMute = false
                }
            }
        }
    }

    private func applyStemMixVolumes() {
        guard !stemSlots.isEmpty else { return }
        let anySolo = stems.contains(where: { $0.isAvailable && $0.isSolo })
        var stemById: [String: AudioStemTrack] = [:]
        stemById.reserveCapacity(stems.count)
        for s in stems {
            stemById[s.id] = s
        }
        for slot in stemSlots {
            guard let track = stemById[slot.stemId] else {
                slot.node.volume = 1.0
                continue
            }
            let audible = track.isAvailable && (anySolo ? (track.isSolo && !track.isMuted) : !track.isMuted)
            slot.node.volume = audible ? track.gain : 0.0
        }
    }

    /// Supports both full `I..O` and half-bounded `I`-only (`[I, duration]`) or `O`-only (`[0, O]`) slices.
    func effectiveRegionStart() -> Double? {
        guard inPoint != nil || outPoint != nil else { return nil }
        let start = max(0, inPoint ?? 0)
        let end = outPoint ?? duration
        guard end > start + 0.01 else { return nil }
        return start
    }

    /// Supports both full `I..O` and half-bounded `I`-only (`[I, duration]`) or `O`-only (`[0, O]`) slices.
    func effectiveRegionEnd() -> Double? {
        guard inPoint != nil || outPoint != nil else { return nil }
        let start = max(0, inPoint ?? 0)
        let rawEnd: Double
        if let o = outPoint {
            rawEnd = duration > 0 ? min(duration, o) : o
        } else {
            guard duration > 0 else { return nil }
            rawEnd = duration
        }
        guard rawEnd > start + 0.01 else { return nil }
        return rawEnd
    }

    private func teardownBackends() {
        pendingAsyncLoadGeneration &+= 1
        durationProbeTask?.cancel()
        durationProbeTask = nil
        stemLoadTask?.cancel()
        stemLoadTask = nil
        isSeekingRegionLoop = false

        playerItemStatusObs?.invalidate()
        playerItemStatusObs = nil
        playerTimeControlObs?.invalidate()
        playerTimeControlObs = nil

        if let obs = playerTimeObserver, let player = avPlayer {
            player.removeTimeObserver(obs)
        }
        playerTimeObserver = nil

        if let endObs = playerEndObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        playerEndObserver = nil

        if let failObs = playerFailObserver {
            NotificationCenter.default.removeObserver(failObs)
        }
        playerFailObserver = nil

        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil

        midiPlaySessionToken &+= 1
        midiTimer?.invalidate()
        midiTimer = nil
        midiPlayer?.stop()
        midiPlayer = nil
        isMIDIActive = false
        midiSilencedByMute = false
        midiVirtualAnchorTime = 0
        midiVirtualWallStart = 0

        stemTimer?.invalidate()
        stemTimer = nil
        if let cfgObs = stemConfigObserver {
            NotificationCenter.default.removeObserver(cfgObs)
            stemConfigObserver = nil
        }
        for slot in stemSlots {
            slot.node.removeTap(onBus: 0)
            slot.node.stop()
        }
        stemEngine?.stop()
        stemSlots.removeAll()
        stemMeterStore.clear()
        stemLevels = [:]
        stemSubMixer = nil
        stemTimePitch = nil
        stemEngine = nil
        isMultiTrackActive = false
    }

    // MARK: - Offline Lossless PCM WAV Slicing Helpers

    nonisolated private static func resolvedAudibleStems(_ stems: [AudioStemTrack]) -> [AudioStemTrack] {
        guard !stems.isEmpty else { return [] }
        let anySolo = stems.contains(where: { $0.isAvailable && $0.isSolo })
        return stems.filter { $0.isAvailable && (anySolo ? ($0.isSolo && !$0.isMuted) : !$0.isMuted) }
    }

    nonisolated private static func resolvePreservedBitDepth(for file: AVAudioFile) -> (bitDepth: Int, isFloat: Bool) {
        let settings = file.fileFormat.settings
        let isFloat = (settings[AVLinearPCMIsFloatKey] as? Bool) ?? false
        if let bits = settings[AVLinearPCMBitDepthKey] as? Int, bits > 0 {
            if isFloat || bits >= 32 {
                return (32, true)
            }
            if bits >= 24 {
                return (24, false)
            }
            return (16, false)
        }
        // Compressed lossless (FLAC/ALAC) or lossy sources: check commonFormat/ASBD bit depth.
        let asbdBits = Int(file.fileFormat.streamDescription.pointee.mBitsPerChannel)
        if asbdBits >= 32 { return (32, true) }
        if asbdBits >= 24 { return (24, false) }
        return (16, false)
    }

    nonisolated private static func makeWAVSettings(
        sampleRate: Double,
        channels: Int,
        bitDepth: Int = 16,
        isFloat: Bool = false
    ) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: max(1, min(8, channels)),
            AVLinearPCMBitDepthKey: isFloat ? 32 : (bitDepth >= 24 ? 24 : 16),
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    nonisolated private static func writeSingleTrackSliceWAV(
        sourcePath: String,
        inSec: Double,
        outSec: Double,
        to destinationURL: URL
    ) throws {
        let srcFile = try AVAudioFile(forReading: URL(fileURLWithPath: sourcePath))
        let format = srcFile.processingFormat
        let sr = format.sampleRate
        let totalFrames = srcFile.length
        guard sr > 0, totalFrames > 0 else {
            throw AmbientAudioError.exportFailed("音频流无有效采样帧")
        }

        let startFrame = max(0, min(totalFrames - 1, AVAudioFramePosition(floor(max(0, inSec) * sr))))
        let endFrame = max(startFrame + 1, min(totalFrames, AVAudioFramePosition(ceil(max(inSec, outSec) * sr))))
        var remaining = endFrame - startFrame
        guard remaining > 0 else {
            throw AmbientAudioError.invalidRegion(inSec, outSec)
        }

        let (bitDepth, isFloat) = resolvePreservedBitDepth(for: srcFile)
        let srcChannels = Int(format.channelCount)
        let outChannels = srcChannels > 8 ? 2 : max(1, srcChannels)
        let outSettings = makeWAVSettings(
            sampleRate: sr,
            channels: outChannels,
            bitDepth: bitDepth,
            isFloat: isFloat
        )
        let outFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: outSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: sliceChunkFrames) else {
            throw AmbientAudioError.exportFailed("无法分配 PCM 缓冲区")
        }

        // Guard >8-channel ambisonic/surround stems: downmix cleanly to stereo so outFile.write never throws.
        let downmixFormat: AVAudioFormat? = (srcChannels > 8)
            ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false)
            : nil
        let downmixBuffer: AVAudioPCMBuffer? = downmixFormat.flatMap {
            AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: sliceChunkFrames)
        }

        srcFile.framePosition = startFrame
        while remaining > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(sliceChunkFrames), remaining))
            srcBuffer.frameLength = 0
            try srcFile.read(into: srcBuffer, frameCount: toRead)
            guard srcBuffer.frameLength > 0 else { break }

            if let dmBuf = downmixBuffer, let srcCh = srcBuffer.floatChannelData, let dstCh = dmBuf.floatChannelData {
                let n = Int(srcBuffer.frameLength)
                dmBuf.frameLength = srcBuffer.frameLength
                vDSP_vclr(dstCh[0], 1, vDSP_Length(n))
                vDSP_vclr(dstCh[1], 1, vDSP_Length(n))
                var scale = Float(1.0 / max(1.0, Double(srcChannels) * 0.5))
                for c in 0..<srcChannels {
                    let target = (c % 2 == 0) ? 0 : 1
                    vDSP_vsma(srcCh[c], 1, &scale, dstCh[target], 1, dstCh[target], 1, vDSP_Length(n))
                }
                var lo: Float = -1.0
                var hi: Float = 1.0
                vDSP_vclip(dstCh[0], 1, &lo, &hi, dstCh[0], 1, vDSP_Length(n))
                vDSP_vclip(dstCh[1], 1, &lo, &hi, dstCh[1], 1, vDSP_Length(n))
                try outFile.write(from: dmBuf)
            } else {
                try outFile.write(from: srcBuffer)
            }
            remaining -= AVAudioFramePosition(srcBuffer.frameLength)
        }
    }

    nonisolated private static func writeMixedStemSliceWAV(
        stems audibleStems: [AudioStemTrack],
        inSec: Double,
        outSec: Double,
        to destinationURL: URL
    ) throws {
        if audibleStems.count == 1 && abs(audibleStems[0].gain - 1.0) < 0.001 {
            try writeSingleTrackSliceWAV(sourcePath: audibleStems[0].path, inSec: inSec, outSec: outSec, to: destinationURL)
            return
        }

        let files = try audibleStems.map { try AVAudioFile(forReading: URL(fileURLWithPath: $0.path)) }
        guard !files.isEmpty else {
            throw AmbientAudioError.exportFailed("无法读取 Stem 音轨")
        }

        // Use the highest stem sample rate and highest bit depth so resampling never loses quality.
        let sr = files.map { $0.processingFormat.sampleRate }.max() ?? 48_000
        guard sr > 0 else {
            throw AmbientAudioError.exportFailed("无法读取 Stem 采样率")
        }
        let outChannels = max(1, min(2, files.map { Int($0.processingFormat.channelCount) }.max() ?? 2))
        let maxDurationSec = files.map { Double($0.length) / max(1.0, $0.processingFormat.sampleRate) }.max() ?? 0
        guard maxDurationSec > 0 else {
            throw AmbientAudioError.exportFailed("Stem 音轨为空")
        }

        var bestBitDepth = 16
        var anyFloat = false
        for f in files {
            let (b, isF) = resolvePreservedBitDepth(for: f)
            if b > bestBitDepth { bestBitDepth = b }
            if isF { anyFloat = true }
        }

        let clampedIn = max(0, min(maxDurationSec, inSec))
        let clampedOut = max(clampedIn + 0.001, min(maxDurationSec, outSec))
        var remaining = AVAudioFramePosition(ceil((clampedOut - clampedIn) * sr))
        guard remaining > 0 else {
            throw AmbientAudioError.invalidRegion(inSec, outSec)
        }

        guard let mixFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr,
            channels: AVAudioChannelCount(outChannels),
            interleaved: false
        ),
            let mixBuffer = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: sliceChunkFrames)
        else {
            throw AmbientAudioError.exportFailed("无法创建混音缓冲格式")
        }

        let outSettings = makeWAVSettings(
            sampleRate: sr,
            channels: outChannels,
            bitDepth: bestBitDepth,
            isFloat: anyFloat
        )
        let outFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: outSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        final class StemMixReader {
            let file: AVAudioFile
            let gain: Float
            let converter: AVAudioConverter?
            let srcBuffer: AVAudioPCMBuffer
            let convTempBuffer: AVAudioPCMBuffer
            let assembledBuffer: AVAudioPCMBuffer
            let residualBuffer: AVAudioPCMBuffer
            var residualOffset: Int = 0
            var residualCount: Int = 0
            var reachedFileEOF: Bool = false
            var converterFinished: Bool = false

            init(
                file: AVAudioFile,
                gain: Float,
                converter: AVAudioConverter?,
                srcBuffer: AVAudioPCMBuffer,
                convTempBuffer: AVAudioPCMBuffer,
                assembledBuffer: AVAudioPCMBuffer,
                residualBuffer: AVAudioPCMBuffer
            ) {
                self.file = file
                self.gain = gain
                self.converter = converter
                self.srcBuffer = srcBuffer
                self.convTempBuffer = convTempBuffer
                self.assembledBuffer = assembledBuffer
                self.residualBuffer = residualBuffer
            }

            var hasMoreData: Bool {
                if converter != nil {
                    return residualOffset < residualCount || !converterFinished
                }
                return file.framePosition < file.length
            }

            /// Pulls exactly `targetFrames` resampled/channel-converted frames (unless true EOF is reached),
            /// buffering any surplus frames across chunk boundaries so mixed-SR stems never develop silent gaps.
            func readConvertedFrames(targetFrames: Int, outChannels: Int) -> Int {
                guard let converter,
                      targetFrames > 0,
                      let dstCh = assembledBuffer.floatChannelData,
                      let resCh = residualBuffer.floatChannelData,
                      let tmpCh = convTempBuffer.floatChannelData
                else { return 0 }

                let cap = min(targetFrames, Int(assembledBuffer.frameCapacity))
                var filled = 0

                // 1. Drain leftover frames saved from the previous converter invocation first.
                let availResidual = residualCount - residualOffset
                if availResidual > 0 {
                    let take = min(cap, availResidual)
                    for c in 0..<outChannels {
                        dstCh[c].update(from: resCh[c].advanced(by: residualOffset), count: take)
                    }
                    residualOffset += take
                    filled += take
                    if residualOffset >= residualCount {
                        residualOffset = 0
                        residualCount = 0
                    }
                }

                // 2. Keep pulling from AVAudioConverter until the full chunk is filled or stream truly ends.
                while filled < cap && !converterFinished {
                    convTempBuffer.frameLength = 0
                    var convError: NSError? = nil
                    let status = converter.convert(to: convTempBuffer, error: &convError) { inPacketCount, outStatus in
                        if self.reachedFileEOF {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        let remainInFile = max(0, self.file.length - self.file.framePosition)
                        guard remainInFile > 0 else {
                            self.reachedFileEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        let toRead = AVAudioFrameCount(
                            min(
                                AVAudioFramePosition(min(inPacketCount, self.srcBuffer.frameCapacity)),
                                remainInFile
                            )
                        )
                        self.srcBuffer.frameLength = 0
                        do {
                            try self.file.read(into: self.srcBuffer, frameCount: toRead)
                            if self.srcBuffer.frameLength > 0 {
                                outStatus.pointee = .haveData
                                return self.srcBuffer
                            }
                            self.reachedFileEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        } catch {
                            self.reachedFileEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                    }

                    let produced = Int(convTempBuffer.frameLength)
                    if produced > 0 {
                        let need = cap - filled
                        let take = min(need, produced)
                        for c in 0..<outChannels {
                            dstCh[c].advanced(by: filled).update(from: tmpCh[c], count: take)
                        }
                        filled += take

                        let surplus = produced - take
                        if surplus > 0 {
                            let storeCount = min(surplus, Int(residualBuffer.frameCapacity))
                            for c in 0..<outChannels {
                                resCh[c].update(from: tmpCh[c].advanced(by: take), count: storeCount)
                            }
                            residualOffset = 0
                            residualCount = storeCount
                        }
                    }

                    if status == .endOfStream || status == .error || (produced == 0 && reachedFileEOF) {
                        converterFinished = true
                        break
                    }
                    if produced == 0 {
                        break
                    }
                }

                assembledBuffer.frameLength = AVAudioFrameCount(filled)
                return filled
            }
        }

        var readers: [StemMixReader] = []
        readers.reserveCapacity(files.count)
        for (idx, f) in files.enumerated() {
            let stemSR = f.processingFormat.sampleRate
            let stemStartFrame = max(0, min(f.length, AVAudioFramePosition(floor(clampedIn * stemSR))))
            f.framePosition = stemStartFrame

            let needsConvert = abs(stemSR - sr) > 0.5 || Int(f.processingFormat.channelCount) != outChannels
            let converter: AVAudioConverter? = needsConvert
                ? AVAudioConverter(from: f.processingFormat, to: mixFormat)
                : nil
            let srcCap = AVAudioFrameCount(max(4096, Int(ceil(Double(sliceChunkFrames) * (stemSR / sr))) + 512))
            guard let srcBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: srcCap),
                  let convTempBuf = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: sliceChunkFrames),
                  let assembledBuf = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: sliceChunkFrames),
                  let residualBuf = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: sliceChunkFrames)
            else {
                throw AmbientAudioError.exportFailed("无法分配 Stem 缓冲区")
            }
            readers.append(StemMixReader(
                file: f,
                gain: audibleStems[idx].gain,
                converter: converter,
                srcBuffer: srcBuf,
                convTempBuffer: convTempBuf,
                assembledBuffer: assembledBuf,
                residualBuffer: residualBuf
            ))
        }

        var loClip: Float = -1.0
        var hiClip: Float = 1.0

        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(AVAudioFramePosition(sliceChunkFrames), remaining))
            mixBuffer.frameLength = chunk
            guard let mixCh = mixBuffer.floatChannelData else { break }
            let chunkLen = Int(chunk)
            for c in 0..<outChannels {
                vDSP_vclr(mixCh[c], 1, vDSP_Length(chunkLen))
            }

            for reader in readers {
                guard reader.hasMoreData else { continue }

                let sourceToAdd: AVAudioPCMBuffer
                let got: Int
                if reader.converter != nil {
                    got = reader.readConvertedFrames(targetFrames: chunkLen, outChannels: outChannels)
                    if got <= 0 { continue }
                    sourceToAdd = reader.assembledBuffer
                } else {
                    let avail = max(0, reader.file.length - reader.file.framePosition)
                    guard avail > 0 else { continue }
                    let readCount = AVAudioFrameCount(min(AVAudioFramePosition(chunk), avail))
                    reader.srcBuffer.frameLength = 0
                    try reader.file.read(into: reader.srcBuffer, frameCount: readCount)
                    got = min(chunkLen, Int(reader.srcBuffer.frameLength))
                    if got <= 0 { continue }
                    sourceToAdd = reader.srcBuffer
                }

                guard let srcCh = sourceToAdd.floatChannelData else { continue }
                let srcChCount = Int(sourceToAdd.format.channelCount)
                var gain = reader.gain
                for c in 0..<outChannels {
                    let srcIdx = min(c, srcChCount - 1)
                    if abs(gain - 1.0) < 0.001 {
                        vDSP_vadd(mixCh[c], 1, srcCh[srcIdx], 1, mixCh[c], 1, vDSP_Length(got))
                    } else {
                        vDSP_vsma(srcCh[srcIdx], 1, &gain, mixCh[c], 1, mixCh[c], 1, vDSP_Length(got))
                    }
                }
            }

            for c in 0..<outChannels {
                vDSP_vclip(mixCh[c], 1, &loClip, &hiClip, mixCh[c], 1, vDSP_Length(chunkLen))
            }
            try outFile.write(from: mixBuffer)
            remaining -= AVAudioFramePosition(chunk)
        }
    }

    nonisolated private static func pruneExpiredSliceTempFiles(in tempRoot: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: tempRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-sliceTempMaxAgeSeconds)
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let mod = vals.contentModificationDate,
                  mod < cutoff
            else { continue }
            try? fm.removeItem(at: url)
        }
    }

    nonisolated static func sanitizedSliceFilename(
        baseName: String,
        inSec: Double,
        outSec: Double,
        uniqueSuffix: String? = nil
    ) -> String {
        let cleanedBase = baseName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        let stem = cleanedBase.isEmpty ? "audio_slice" : String(cleanedBase.prefix(48))
        let inMs = max(0, Int((inSec * 1000.0).rounded()))
        let outMs = max(inMs + 1, Int((outSec * 1000.0).rounded()))
        if let suffix = uniqueSuffix, !suffix.isEmpty {
            return "\(stem)_\(inMs)ms-\(outMs)ms_\(suffix).wav"
        }
        return "\(stem)_\(inMs)ms-\(outMs)ms.wav"
    }
}

// MARK: - AppKit NSFilePromiseProvider Retaining Its Own Delegate (Zero Premature Dealloc)

private final class AudioSliceFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let sourcePath: String
    let stems: [AudioStemTrack]
    let baseName: String
    let inSec: Double
    let outSec: Double
    let suggestedFileName: String

    private static let exportQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.native.audio.slice.promise"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 2
        return q
    }()

    init(
        sourcePath: String,
        stems: [AudioStemTrack],
        baseName: String,
        inSec: Double,
        outSec: Double,
        suggestedFileName: String
    ) {
        self.sourcePath = sourcePath
        self.stems = stems
        self.baseName = baseName
        self.inSec = inSec
        self.outSec = outSec
        self.suggestedFileName = suggestedFileName
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        suggestedFileName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.exportQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let srcPath = sourcePath
        let stemSnap = stems
        let nameSnap = baseName
        let startSec = inSec
        let endSec = outSec

        Task.detached(priority: .userInitiated) {
            do {
                let stagedTempURL = try await AmbientAudioEngine.exportRegionWAV(
                    sourcePath: srcPath,
                    stems: stemSnap,
                    inSec: startSec,
                    outSec: endSec,
                    baseName: nameSnap
                )
                let fm = FileManager.default
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
                do {
                    try fm.moveItem(at: stagedTempURL, to: url)
                } catch {
                    // Cross-volume drop fallback: copy then clean temp file.
                    try fm.copyItem(at: stagedTempURL, to: url)
                    try? fm.removeItem(at: stagedTempURL)
                }
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

private final class AudioSlicePromiseProvider: NSFilePromiseProvider {
    private let ownedDelegate: AudioSliceFilePromiseDelegate

    init(ownedDelegate: AudioSliceFilePromiseDelegate) {
        self.ownedDelegate = ownedDelegate
        super.init(fileType: UTType.wav.identifier, delegate: ownedDelegate)
    }
}
