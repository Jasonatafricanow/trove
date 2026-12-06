import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import Metal

/// VideoSkimCache v3: Dynamic media wall engine powering:
/// 1. Zero-copy hardware-decoded hover live playback (`AVPlayerItemVideoOutput` + `CVMetalTextureCache`),
///    capped at 1 concurrent stream, auto-paused during scroll/zoom/Low Power Mode/thermal pressure,
///    with portrait/rotated `preferredTransform` orientation tracking, BT.709->Display P3 color awareness,
///    scrub-to-live seek continuity, and optional smooth-faded hover audio (`hoverAudioEnabled` or `⌥`).
/// 2. 24-frame progressive Display P3 storyboard scrubbing (`AVAssetImageGenerator.images(for:)` with proper cancellation).
/// 3. Wall hover animated-image streaming (`GIF / APNG / WebP / AVIF / HEICS`) backed by a 4-frame ring buffer (< 8 MiB),
///    reusable upload scratch buffer, and bounded negative cache for static single-frame assets.
final class VideoSkimCache: @unchecked Sendable {
    struct LiveHoverTextureSample {
        let texture: MTLTexture
        let isLive: Bool
        let isSRGBSource: Bool
        let rotationQuarterTurns: UInt8
        let liveCurrentSeconds: Double?
        let liveDurationSeconds: Double?
    }

    private struct VideoEntry {
        var frames: [MTLTexture?]
        var lastAccess: UInt64
    }

    private struct LiveTextureSlot {
        let cvTexture: CVMetalTexture
        let mtlTexture: MTLTexture
    }

    static let rasterColorSpaceName: CFString = CGColorSpace.displayP3
    static let p3TextureLabel: String = "VideoSkim_DisplayP3"

    private let device: MTLDevice
    private var displayP3Space: CGColorSpace { RenderColorSpace.displayP3 }
    private let lock = NSLock()

    // MARK: - 24-Frame Storyboard Scrub Cache
    private var entries: [String: VideoEntry] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var generation: UInt64 = 1
    private var tick: UInt64 = 0
    private let maxCachedVideos = 10
    private let maxActiveJobs = 2
    private let frameSlots = 24

    // MARK: - Policy & Interaction Controls
    private var livePlaybackEnabled: Bool = true
    private var isInteractionActive: Bool = false
    private var onFrameReady: (@Sendable () -> Void)?

    // MARK: - Optional Video Hover-Audio Policy (150ms Fade-In / 80ms Fade-Out)
    private var hoverAudioLensEnabled: Bool = false
    private var hoverAudioOptionHeld: Bool = false
    private var hoverAudioVolume: Float = 0.75
    private var hoverAudioCanPlay: Bool = true
    private var hoverAudioActiveAudible: Bool = false
    private var pausedAmbientAssetId: String? = nil
    private var liveAudioFadeTimer: DispatchSourceTimer?

    // MARK: - Zero-Copy Live Hover Video Playback (Max 1 Concurrent)
    private let liveQueue = DispatchQueue(label: "com.trove.native.video.livehover", qos: .userInitiated)
    private var cvTextureCache: CVMetalTextureCache?
    private var liveHoveredItemId: String?
    private var liveHoveredPath: String?
    private var livePlayer: AVPlayer?
    private var livePlayerItem: AVPlayerItem?
    private var liveVideoOutput: AVPlayerItemVideoOutput?
    private var liveEndObserver: NSObjectProtocol?
    private var liveDwellWorkItem: DispatchWorkItem?
    private var livePollTimer: DispatchSourceTimer?
    private var liveOrientationTask: Task<Void, Never>?
    private var liveTextureRing: [LiveTextureSlot] = []
    private var currentLiveTexture: MTLTexture?
    private var currentLiveIsSRGB: Bool = true
    private var preferredRotationQuarterTurns: UInt8 = 0
    private var liveDurationSeconds: Double = 0.0
    private var liveCurrentSeconds: Double = 0.0
    private var lastScrubProgress: Float = -1.0
    private var lastScrubMoveTime: CFTimeInterval = 0
    private var liveNeedsSeekAfterScrub: Bool = false
    private var liveIsSeekingAfterScrub: Bool = false
    private var liveAwaitingPostSeekFrame: Bool = false

    // MARK: - Wall Hover Streaming Animated Image (Max 1 Concurrent, < 8 MiB)
    private let animQueue = DispatchQueue(label: "com.trove.native.wall.animhover", qos: .userInitiated)
    private var animItemId: String?
    private var animDecoder: StreamingAnimatedImageDecoder?
    private var animFrameIndex: Int = 0
    private var animTimerWorkItem: DispatchWorkItem?
    private var animTextureBuffers: [MTLTexture] = []
    private var animBufferToggle: Int = 0
    private var currentAnimTexture: MTLTexture?
    private var animUploadScratch: [UInt8] = []
    private var nonAnimatedItemIds: Set<String> = []
    private let maxNonAnimatedCache = 2048

    init(device: MTLDevice) {
        self.device = device
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.cvTextureCache = cache
    }

    deinit {
        clear(resumePausedAmbientAudio: false)
    }

    var isLiveHoverAudioActive: Bool {
        lock.withLock { hoverAudioActiveAudible && livePlayer != nil }
    }

    var hasActiveHoverWork: Bool {
        lock.withLock {
            liveHoveredItemId != nil
                || livePlayer != nil
                || liveDwellWorkItem != nil
                || animItemId != nil
                || animDecoder != nil
        }
    }

    func setOnFrameReady(_ cb: (@Sendable () -> Void)?) {
        lock.lock()
        onFrameReady = cb
        lock.unlock()
    }

    func setLivePlaybackEnabled(_ enabled: Bool) {
        lock.lock()
        livePlaybackEnabled = enabled
        lock.unlock()
        if !enabled {
            stopLiveVideoHover()
            stopAnimatedImageHover()
        }
    }

    /// Updates optional Video Hover-Audio policy. Audio unmutes ONLY when
    /// `(lensAudioEnabled || optionKeyDown) && canPlay && !isInteractionActive` on a dwelling live video.
    func updateHoverAudioPolicy(
        lensAudioEnabled: Bool,
        optionKeyDown: Bool,
        volume: Float,
        canPlay: Bool,
        resumePausedAmbientAudio: Bool = true
    ) {
        let clampedVol = max(0.0, min(1.0, volume))
        let state: (player: AVPlayer?, shouldBeAudible: Bool, wasAudible: Bool, immediateSilence: Bool) = lock.withLock {
            hoverAudioLensEnabled = lensAudioEnabled
            hoverAudioOptionHeld = optionKeyDown
            hoverAudioVolume = clampedVol
            hoverAudioCanPlay = canPlay
            let wantAudio = (lensAudioEnabled || optionKeyDown)
                && canPlay
                && clampedVol > 0.005
                && shouldAllowLivePlaybackLocked()
                && livePlayer != nil
                && !liveAwaitingPostSeekFrame
            let prev = hoverAudioActiveAudible
            let immediate = !canPlay || isInteractionActive || livePlayer == nil
            return (livePlayer, wantAudio, prev, immediate)
        }

        if let player = state.player {
            if state.shouldBeAudible {
                if !state.wasAudible {
                    startHoverAudioFade(player: player, targetVolume: clampedVol, durationMs: 150, muteAtEnd: false)
                } else {
                    liveQueue.async { [weak self, weak player] in
                        guard let self, let player else { return }
                        let stillWanted: Bool = self.lock.withLock { self.shouldWantHoverAudioLocked() }
                        if stillWanted {
                            player.isMuted = false
                            player.volume = clampedVol
                        }
                    }
                }
            } else if state.wasAudible || !player.isMuted || player.volume > 0.001 {
                if state.immediateSilence {
                    silenceHoverAudioImmediately(
                        player: player,
                        resumePausedAmbientAudio: resumePausedAmbientAudio
                    )
                } else {
                    startHoverAudioFade(player: player, targetVolume: 0.0, durationMs: 80, muteAtEnd: true)
                }
            }
        } else {
            cancelHoverAudioFadeTimer(resumePausedAmbientAudio: resumePausedAmbientAudio)
        }
    }

    func setInteractionActive(_ active: Bool) {
        lock.lock()
        let changed = (isInteractionActive != active)
        isInteractionActive = active
        lock.unlock()
        guard changed else { return }
        if active {
            pauseLiveStreamsForInteraction()
        } else {
            resumeLiveStreamsAfterInteraction()
        }
    }

    private func shouldAllowLivePlaybackLocked() -> Bool {
        if !livePlaybackEnabled || isInteractionActive {
            return false
        }
        let pi = ProcessInfo.processInfo
        if pi.isLowPowerModeEnabled {
            return false
        }
        switch pi.thermalState {
        case .serious, .critical:
            return false
        default:
            return true
        }
    }

    private func shouldWantHoverAudioLocked() -> Bool {
        (hoverAudioLensEnabled || hoverAudioOptionHeld)
            && hoverAudioCanPlay
            && hoverAudioVolume > 0.005
            && shouldAllowLivePlaybackLocked()
            && livePlayer != nil
    }

    func clear(resumePausedAmbientAudio: Bool = true) {
        stopLiveVideoHover(resumePausedAmbientAudio: resumePausedAmbientAudio)
        stopAnimatedImageHover()

        lock.lock()
        generation &+= 1
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        entries.removeAll()
        nonAnimatedItemIds.removeAll()
        if !resumePausedAmbientAudio {
            pausedAmbientAssetId = nil
        }
        lock.unlock()
        for t in tasks {
            t.cancel()
        }
        if let cacheToFlush = cvTextureCache {
            liveQueue.async {
                CVMetalTextureCacheFlush(cacheToFlush, 0)
            }
        }
    }

    // MARK: - Zero-Copy Live Hover Video API

    /// Notifies cache that pointer entered/hovered a video card. Starts zero-copy playback
    /// after a 0.25s dwell when policy allows (single concurrent stream).
    /// Defers `originalPathProvider`, `isDataless`, and `fileExists` into the 0.25s dwell callback on `liveQueue`
    /// so sweeping across video cards executes zero synchronous MainThread FFI or stat syscalls.
    func noteVideoHover(itemId: String, originalPathProvider: @escaping () -> String?) {
        lock.lock()
        let same = (liveHoveredItemId == itemId)
        let allowed = shouldAllowLivePlaybackLocked()
        lock.unlock()
        if same { return }

        stopLiveVideoHover()
        guard allowed else { return }

        lock.lock()
        liveHoveredItemId = itemId
        liveHoveredPath = nil
        preferredRotationQuarterTurns = 0
        currentLiveIsSRGB = true
        liveDurationSeconds = 0.0
        liveCurrentSeconds = 0.0
        lastScrubProgress = -1.0
        lastScrubMoveTime = 0
        liveNeedsSeekAfterScrub = false
        liveIsSeekingAfterScrub = false
        liveAwaitingPostSeekFrame = false
        lock.unlock()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillEligible: Bool = self.lock.withLock {
                self.liveHoveredItemId == itemId && self.shouldAllowLivePlaybackLocked()
            }
            guard stillEligible else { return }

            guard let path = originalPathProvider(), !path.isEmpty else {
                self.lock.withLock {
                    if self.liveHoveredItemId == itemId {
                        self.liveHoveredItemId = nil
                    }
                }
                return
            }

            // Download-storm Gate 4: NEVER initiate AVURLAsset / live hover playback on SF_DATALESS files.
            let isApplePhotos = ApplePhotosURI.localIdentifier(from: path) != nil
            guard isApplePhotos || (!ICloudPlatformService.isDataless(path: path) && FileManager.default.fileExists(atPath: path)) else {
                self.lock.withLock {
                    if self.liveHoveredItemId == itemId {
                        self.liveHoveredItemId = nil
                    }
                }
                return
            }

            let confirmed: Bool = self.lock.withLock {
                guard self.liveHoveredItemId == itemId, self.shouldAllowLivePlaybackLocked() else {
                    return false
                }
                self.liveHoveredPath = path
                return true
            }
            guard confirmed else { return }
            self.startLiveVideoPlayerIfStillHovered(itemId: itemId, path: path)
        }
        lock.lock()
        liveDwellWorkItem = work
        lock.unlock()
        liveQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func stopLiveVideoHover(resumePausedAmbientAudio: Bool = true) {
        lock.lock()
        liveHoveredItemId = nil
        liveHoveredPath = nil
        let dwell = liveDwellWorkItem
        liveDwellWorkItem = nil
        let timer = livePollTimer
        livePollTimer = nil
        let fadeTimer = liveAudioFadeTimer
        liveAudioFadeTimer = nil
        let orientTask = liveOrientationTask
        liveOrientationTask = nil
        let player = livePlayer
        livePlayer = nil
        livePlayerItem = nil
        liveVideoOutput = nil
        let obs = liveEndObserver
        liveEndObserver = nil
        let hadLiveTextures = (currentLiveTexture != nil) || !liveTextureRing.isEmpty
        currentLiveTexture = nil
        currentLiveIsSRGB = true
        preferredRotationQuarterTurns = 0
        liveDurationSeconds = 0.0
        liveCurrentSeconds = 0.0
        hoverAudioActiveAudible = false
        liveNeedsSeekAfterScrub = false
        liveIsSeekingAfterScrub = false
        liveAwaitingPostSeekFrame = false
        liveTextureRing.removeAll()
        lock.unlock()

        dwell?.cancel()
        timer?.cancel()
        fadeTimer?.cancel()
        orientTask?.cancel()
        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        if player != nil || hadLiveTextures {
            let cacheToFlush = cvTextureCache
            liveQueue.async {
                if let player {
                    player.volume = 0.0
                    player.isMuted = true
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                }
                if let cache = cacheToFlush {
                    CVMetalTextureCacheFlush(cache, 0)
                }
            }
        }
        if resumePausedAmbientAudio {
            resumeAmbientAudioIfPausedByVideoHover()
        } else {
            lock.withLock { pausedAmbientAssetId = nil }
        }
    }

    private func pauseLiveStreamsForInteraction() {
        lock.lock()
        let player = livePlayer
        let fadeTimer = liveAudioFadeTimer
        liveAudioFadeTimer = nil
        hoverAudioActiveAudible = false
        let animWork = animTimerWorkItem
        animTimerWorkItem = nil
        lock.unlock()

        fadeTimer?.cancel()
        if let player {
            liveQueue.async { [weak self] in
                let shouldPause: Bool = self?.lock.withLock { self?.isInteractionActive == true || self?.livePlayer !== player } ?? true
                if shouldPause {
                    player.volume = 0.0
                    player.isMuted = true
                    player.pause()
                }
            }
        }
        animWork?.cancel()
        resumeAmbientAudioIfPausedByVideoHover()
    }

    private func resumeLiveStreamsAfterInteraction() {
        lock.lock()
        let allowed = shouldAllowLivePlaybackLocked()
        let player = livePlayer
        let wantAudio = shouldWantHoverAudioLocked()
        let targetVol = hoverAudioVolume
        let hasAnim = (animDecoder != nil && animItemId != nil)
        let animId = animItemId
        lock.unlock()
        guard allowed else { return }
        if let player {
            liveQueue.async { [weak self] in
                guard let self else { return }
                let stillActive: Bool = self.lock.withLock {
                    self.livePlayer === player && self.shouldAllowLivePlaybackLocked()
                }
                guard stillActive else { return }
                player.play()
            }
            if wantAudio {
                startHoverAudioFade(player: player, targetVolume: targetVol, durationMs: 150, muteAtEnd: false)
            }
        }
        if hasAnim, let animId {
            scheduleNextAnimFrame(expectedItemId: animId, immediate: false)
        }
    }

    @MainActor
    private func performYieldAmbientAudio() {
        guard isLiveHoverAudioActive else { return }
        AudioHoverPreviewController.shared.stopImmediately()
        let engine = AmbientAudioEngine.shared
        guard engine.isPlaying, let assetId = engine.currentAssetId else { return }
        engine.pause()
        lock.withLock {
            pausedAmbientAssetId = assetId
        }
    }

    private func yieldAmbientAudioForVideoHover() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.performYieldAmbientAudio()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.performYieldAmbientAudio()
                }
            }
        }
    }

    @MainActor
    private func performResumeAmbientAudio(savedId: String) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
        let hasBlockingModalStage = WorkspaceWindowManager.shared.sessions.values.contains {
            $0.lightboxItemIdx != nil || $0.compareItemIndices != nil
        }
        guard !hasBlockingModalStage else { return }
        guard !isLiveHoverAudioActive else {
            // Video hover audio resumed before this callback ran — keep saved marker.
            lock.withLock {
                if pausedAmbientAssetId == nil {
                    pausedAmbientAssetId = savedId
                }
            }
            return
        }
        let engine = AmbientAudioEngine.shared
        guard engine.currentAssetId == savedId,
              !engine.isPlaying,
              AudioHoverPreviewController.shared.visualState == nil
        else { return }
        engine.togglePlayPause()
    }

    private func resumeAmbientAudioIfPausedByVideoHover() {
        let savedId: String? = lock.withLock {
            let id = pausedAmbientAssetId
            pausedAmbientAssetId = nil
            return id
        }
        guard let savedId else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.performResumeAmbientAudio(savedId: savedId)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.performResumeAmbientAudio(savedId: savedId)
                }
            }
        }
    }

    private func cancelHoverAudioFadeTimer(resumePausedAmbientAudio: Bool = true) {
        let timer: DispatchSourceTimer? = lock.withLock {
            let t = liveAudioFadeTimer
            liveAudioFadeTimer = nil
            hoverAudioActiveAudible = false
            if !resumePausedAmbientAudio {
                pausedAmbientAssetId = nil
            }
            return t
        }
        timer?.cancel()
        if resumePausedAmbientAudio {
            resumeAmbientAudioIfPausedByVideoHover()
        }
    }

    private func silenceHoverAudioImmediately(player: AVPlayer, resumePausedAmbientAudio: Bool = true) {
        let timer: DispatchSourceTimer? = lock.withLock {
            let t = liveAudioFadeTimer
            liveAudioFadeTimer = nil
            hoverAudioActiveAudible = false
            if !resumePausedAmbientAudio {
                pausedAmbientAssetId = nil
            }
            return t
        }
        timer?.cancel()
        player.volume = 0.0
        player.isMuted = true
        if resumePausedAmbientAudio {
            resumeAmbientAudioIfPausedByVideoHover()
        }
    }

    private func startHoverAudioFade(player: AVPlayer, targetVolume: Float, durationMs: Int, muteAtEnd: Bool) {
        let steps = max(1, durationMs / 16)
        let startVol: Float = player.isMuted ? 0.0 : player.volume
        var currentStep = 0

        if !muteAtEnd {
            player.isMuted = false
            player.volume = startVol
        }

        let timer = DispatchSource.makeTimerSource(queue: liveQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self, weak player] in
            guard let self, let player else {
                timer.cancel()
                return
            }
            let stillActive: Bool = self.lock.withLock { self.livePlayer === player }
            guard stillActive else {
                player.volume = 0.0
                player.isMuted = true
                timer.cancel()
                return
            }

            currentStep += 1
            let frac = min(1.0, Float(currentStep) / Float(steps))
            let nextVol = startVol + (targetVolume - startVol) * frac
            player.volume = max(0.0, min(1.0, nextVol))

            if currentStep >= steps {
                if muteAtEnd {
                    player.volume = 0.0
                    player.isMuted = true
                } else {
                    player.volume = targetVolume
                }
                self.lock.withLock {
                    if self.liveAudioFadeTimer === timer {
                        self.liveAudioFadeTimer = nil
                    }
                    self.hoverAudioActiveAudible = (!muteAtEnd && targetVolume > 0.005)
                }
                timer.cancel()
                if muteAtEnd {
                    self.resumeAmbientAudioIfPausedByVideoHover()
                }
            }
        }

        let oldTimer: DispatchSourceTimer? = lock.withLock {
            let old = liveAudioFadeTimer
            liveAudioFadeTimer = timer
            if !muteAtEnd && targetVolume > 0.005 {
                hoverAudioActiveAudible = true
            } else {
                hoverAudioActiveAudible = false
            }
            return old
        }
        oldTimer?.cancel()
        if !muteAtEnd && targetVolume > 0.005 {
            // Conflict arbiter: yield audio hover & temporarily pause ambient dock (resumed on exit).
            yieldAmbientAudioForVideoHover()
        }
        timer.resume()
    }

    private static func quarterTurns(from transform: CGAffineTransform) -> UInt8 {
        let angle = atan2(transform.b, transform.a)
        let deg = Int((angle * 180.0 / .pi).rounded())
        let norm = ((deg % 360) + 360) % 360
        switch norm {
        case 45..<135: return 1   // 90° CW (standard iPhone portrait)
        case 135..<225: return 2  // 180°
        case 225..<315: return 3  // 270° CW (90° CCW)
        default: return 0
        }
    }

    private func startLiveVideoPlayerIfStillHovered(itemId: String, path: String) {
        guard !ICloudPlatformService.isDataless(path: path) else { return }
        lock.lock()
        guard liveHoveredItemId == itemId, shouldAllowLivePlaybackLocked() else {
            lock.unlock()
            return
        }
        let initialScrub = lastScrubProgress
        lock.unlock()

        let asset: AVAsset
        if let apLocalId = ApplePhotosURI.localIdentifier(from: path) {
            Task.detached(priority: .userInitiated) { [weak self] in
                let res = await ApplePhotosBridge.shared.requestAVAsset(
                    localIdentifier: apLocalId,
                    version: .edited,
                    allowNetwork: false
                )
                guard let self, let av = res.avAsset else { return }
                self.liveQueue.async { [weak self] in
                    self?.attachLiveVideoPlayer(itemId: itemId, asset: av, initialScrub: initialScrub)
                }
            }
            return
        } else {
            let url = URL(fileURLWithPath: path)
            asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        }
        attachLiveVideoPlayer(itemId: itemId, asset: asset, initialScrub: initialScrub)
    }

    private func attachLiveVideoPlayer(itemId: String, asset: AVAsset, initialScrub: Float) {
        lock.lock()
        guard liveHoveredItemId == itemId, shouldAllowLivePlaybackLocked() else {
            lock.unlock()
            return
        }
        lock.unlock()
        let item = AVPlayerItem(asset: asset)
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelAttrs)
        output.suppressesPlayerRendering = true
        item.add(output)

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0.0
        player.actionAtItemEnd = .none

        let observer = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: nil
        ) { [weak player] _ in
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player?.play()
        }

        let timer = DispatchSource.makeTimerSource(queue: liveQueue)
        timer.schedule(deadline: .now() + 0.033, repeating: .milliseconds(33), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.pollLiveVideoFrame(expectedItemId: itemId)
        }

        // Load preferredTransform & precise duration asynchronously so portrait iPhone clips render upright
        // and scrub-to-live seek targets the exact scrubbed timestamp without blocking liveQueue.
        let orientTask = Task.detached(priority: .userInitiated) { [weak self, weak player] in
            var qTurns: UInt8 = 0
            if let tracks = try? await asset.loadTracks(withMediaType: .video), let first = tracks.first {
                if let t = try? await first.load(.preferredTransform) {
                    qTurns = Self.quarterTurns(from: t)
                }
            }
            var durSec: Double = 0.0
            if let cmDur = try? await asset.load(.duration) {
                let s = CMTimeGetSeconds(cmDur)
                if s.isFinite && s > 0.05 { durSec = s }
            }
            guard let self, !Task.isCancelled else { return }
            let pendingSeek: Float? = self.lock.withLock {
                guard self.liveHoveredItemId == itemId else { return nil }
                self.preferredRotationQuarterTurns = qTurns
                self.liveDurationSeconds = durSec
                if self.lastScrubProgress > 0.03 && durSec > 0.25 {
                    self.liveNeedsSeekAfterScrub = false
                    self.liveIsSeekingAfterScrub = true
                    self.liveAwaitingPostSeekFrame = true
                    return self.lastScrubProgress
                }
                return nil
            }
            if let targetFrac = pendingSeek, let player, durSec > 0.25 {
                let targetTime = CMTime(seconds: durSec * Double(targetFrac), preferredTimescale: 600)
                let tol = CMTime(seconds: durSec < 15.0 ? 0.04 : 0.15, preferredTimescale: 600)
                player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                    self?.lock.withLock {
                        if self?.liveHoveredItemId == itemId {
                            self?.liveIsSeekingAfterScrub = false
                        }
                    }
                }
            }
        }

        let audioInfo: (wantAudio: Bool, vol: Float) = lock.withLock {
            guard liveHoveredItemId == itemId, shouldAllowLivePlaybackLocked() else {
                return (false, 0)
            }
            livePlayer = player
            livePlayerItem = item
            liveVideoOutput = output
            liveEndObserver = observer
            livePollTimer = timer
            liveOrientationTask = orientTask
            if initialScrub > 0.03 {
                liveAwaitingPostSeekFrame = true
            }
            return (shouldWantHoverAudioLocked(), hoverAudioVolume)
        }

        guard lock.withLock({ livePlayer === player }) else {
            orientTask.cancel()
            NotificationCenter.default.removeObserver(observer)
            timer.cancel()
            return
        }

        player.play()
        timer.resume()

        if audioInfo.wantAudio {
            startHoverAudioFade(player: player, targetVolume: audioInfo.vol, durationMs: 150, muteAtEnd: false)
        }
    }

    private static func isPixelBufferSRGBLike(_ pb: CVPixelBuffer) -> Bool {
        if let rawPrimaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil),
           CFGetTypeID(rawPrimaries) == CFStringGetTypeID()
        {
            if CFEqual(rawPrimaries, kCVImageBufferColorPrimaries_P3_D65)
                || CFEqual(rawPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020)
            {
                return false
            }
        }
        // Rec.709 / sRGB / SMPTE-C / unspecified CVPixelBuffers need Linear sRGB -> Linear Display P3 matrix.
        return true
    }

    private func pollLiveVideoFrame(expectedItemId: String) {
        lock.lock()
        guard liveHoveredItemId == expectedItemId,
              shouldAllowLivePlaybackLocked(),
              let output = liveVideoOutput,
              let player = livePlayer,
              let cache = cvTextureCache
        else {
            lock.unlock()
            return
        }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        let status = livePlayerItem?.status ?? .unknown
        let itemDur = livePlayerItem.map { CMTimeGetSeconds($0.duration) } ?? 0.0
        if itemDur.isFinite && itemDur > 0.05 && liveDurationSeconds <= 0.05 {
            liveDurationSeconds = itemDur
        }
        lock.unlock()

        if status == .failed {
            stopLiveVideoHover()
            return
        }
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime) else {
            if player.rate == 0 && status == .readyToPlay {
                player.play()
            }
            return
        }

        var displayTime = CMTime.zero
        guard let pb = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) else {
            return
        }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return }

        let isSRGB = Self.isPixelBufferSRGBLike(pb)
        let dispSec = CMTimeGetSeconds(displayTime)

        var cvTexOut: CVMetalTexture?
        let cvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pb,
            nil,
            .bgra8Unorm_srgb,
            w,
            h,
            0,
            &cvTexOut
        )
        guard cvStatus == kCVReturnSuccess,
              let cvTex = cvTexOut,
              let mtlTex = CVMetalTextureGetTexture(cvTex)
        else { return }

        let cb: (@Sendable () -> Void)? = lock.withLock {
            guard liveHoveredItemId == expectedItemId else { return nil }
            liveTextureRing.append(LiveTextureSlot(cvTexture: cvTex, mtlTexture: mtlTex))
            // Retain 3 frames in flight so GPU command buffers finish before IOSurface is recycled.
            if liveTextureRing.count > 3 {
                liveTextureRing.removeFirst(liveTextureRing.count - 3)
            }
            currentLiveTexture = mtlTex
            currentLiveIsSRGB = isSRGB
            if dispSec.isFinite && dispSec >= 0 {
                liveCurrentSeconds = dispSec
            }
            if !liveIsSeekingAfterScrub {
                liveAwaitingPostSeekFrame = false
            }
            return onFrameReady
        }
        if let cb {
            DispatchQueue.main.async { cb() }
        }
    }

    private func triggerPostScrubSeekIfNeeded(expectedItemId: String, player: AVPlayer, targetFraction: Float, durationSec: Double) {
        guard durationSec > 0.25 else {
            lock.withLock {
                if liveHoveredItemId == expectedItemId {
                    liveIsSeekingAfterScrub = false
                    liveAwaitingPostSeekFrame = false
                }
            }
            return
        }
        let clampedSec = max(0.0, min(durationSec - 0.05, durationSec * Double(targetFraction)))
        let targetTime = CMTime(seconds: clampedSec, preferredTimescale: 600)
        let tol = CMTime(seconds: durationSec < 15.0 ? 0.04 : 0.15, preferredTimescale: 600)
        liveQueue.async { [weak self, weak player] in
            guard let self, let player else { return }
            player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                guard let self else { return }
                let cb: (@Sendable () -> Void)? = self.lock.withLock {
                    guard self.liveHoveredItemId == expectedItemId else { return nil }
                    self.liveIsSeekingAfterScrub = false
                    self.liveCurrentSeconds = clampedSec
                    return self.onFrameReady
                }
                if let cb {
                    DispatchQueue.main.async { cb() }
                }
            }
        }
    }

    // MARK: - Storyboard + Live Hover Texture Lookup

    /// Backward-compatible single-texture lookup returning the live video frame or nearest storyboard slot.
    func texture(for itemId: String, progress: Float, originalPathProvider: @escaping () -> String?) -> MTLTexture? {
        textureSample(for: itemId, progress: progress, originalPathProvider: originalPathProvider)?.texture
    }

    /// Rich hover video lookup returning texture + live/color-space/orientation/timecode metadata.
    /// Prevents scrub snap-back by seeking `livePlayer` to the scrubbed progress when the cursor pauses.
    func textureSample(
        for itemId: String,
        progress: Float,
        originalPathProvider: @escaping () -> String?
    ) -> LiveHoverTextureSample? {
        let clamped = max(0.0, min(0.999, progress))
        let slot = min(frameSlots - 1, Int(clamped * Float(frameSlots)))
        let now = CACurrentMediaTime()

        var seekDispatch: (player: AVPlayer, frac: Float, dur: Double)? = nil

        lock.lock()
        tick &+= 1

        // Detect active horizontal scrubbing vs steady hover dwell.
        if liveHoveredItemId == itemId {
            if lastScrubProgress >= 0 && abs(clamped - lastScrubProgress) > 0.018 {
                lastScrubMoveTime = now
                liveNeedsSeekAfterScrub = true
                liveAwaitingPostSeekFrame = true
            }
            lastScrubProgress = clamped
            let isActivelyScrubbing = (now - lastScrubMoveTime) < 0.24

            if !isActivelyScrubbing && liveNeedsSeekAfterScrub && !liveIsSeekingAfterScrub,
               let player = livePlayer
            {
                liveNeedsSeekAfterScrub = false
                liveIsSeekingAfterScrub = true
                liveAwaitingPostSeekFrame = true
                seekDispatch = (player, clamped, liveDurationSeconds)
            }

            if !isActivelyScrubbing && !liveAwaitingPostSeekFrame && !liveIsSeekingAfterScrub,
               let liveTex = currentLiveTexture,
               shouldAllowLivePlaybackLocked()
            {
                let sample = LiveHoverTextureSample(
                    texture: liveTex,
                    isLive: true,
                    isSRGBSource: currentLiveIsSRGB,
                    rotationQuarterTurns: preferredRotationQuarterTurns,
                    liveCurrentSeconds: liveCurrentSeconds,
                    liveDurationSeconds: liveDurationSeconds > 0 ? liveDurationSeconds : nil
                )
                lock.unlock()
                return sample
            }
        }

        if var existing = entries[itemId] {
            existing.lastAccess = tick
            entries[itemId] = existing
            let tex = nearestFrameLocked(in: existing.frames, targetSlot: slot)
            lock.unlock()
            if let sd = seekDispatch {
                triggerPostScrubSeekIfNeeded(expectedItemId: itemId, player: sd.player, targetFraction: sd.frac, durationSec: sd.dur)
            }
            if let tex {
                return LiveHoverTextureSample(
                    texture: tex,
                    isLive: false,
                    isSRGBSource: false, // Storyboard frames are rasterized into Display P3
                    rotationQuarterTurns: 0,
                    liveCurrentSeconds: nil,
                    liveDurationSeconds: nil
                )
            }
            return nil
        }

        // Resolve file path on caller thread before launching async storyboard extraction.
        // Download-storm Gate 4: NEVER extract video storyboards for cloud-only SF_DATALESS files.
        guard let path = originalPathProvider(), !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            lock.unlock()
            if let sd = seekDispatch {
                triggerPostScrubSeekIfNeeded(expectedItemId: itemId, player: sd.player, targetFraction: sd.frac, durationSec: sd.dur)
            }
            return nil
        }

        if activeTasks.count >= maxActiveJobs, let oldestId = activeTasks.keys.first {
            let victimTask = activeTasks.removeValue(forKey: oldestId)
            victimTask?.cancel()
        }

        entries[itemId] = VideoEntry(
            frames: Array(repeating: nil, count: frameSlots),
            lastAccess: tick
        )
        evictIfNeededLocked()
        let gen = generation
        let task: Task<Void, Never> = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.generateStoryboard(itemId: itemId, path: path, gen: gen)
        }
        activeTasks[itemId] = task
        lock.unlock()

        if let sd = seekDispatch {
            triggerPostScrubSeekIfNeeded(expectedItemId: itemId, player: sd.player, targetFraction: sd.frac, durationSec: sd.dur)
        }
        return nil
    }

    private func nearestFrameLocked(in frames: [MTLTexture?], targetSlot: Int) -> MTLTexture? {
        if let exact = frames[targetSlot] {
            return exact
        }
        let n = frames.count
        for d in 1..<n {
            if targetSlot - d >= 0, let left = frames[targetSlot - d] {
                return left
            }
            if targetSlot + d < n, let right = frames[targetSlot + d] {
                return right
            }
        }
        return nil
    }

    // MARK: - Wall Hover Streaming Animated Image (GIF / APNG / WebP / AVIF / HEICS)

    func noteAnimatedImageHover(itemId: String, originalPathProvider: @escaping () -> String?) {
        lock.lock()
        let same = (animItemId == itemId)
        let knownStatic = nonAnimatedItemIds.contains(itemId)
        let allowed = shouldAllowLivePlaybackLocked()
        lock.unlock()
        if same || knownStatic { return }

        stopAnimatedImageHover()
        guard allowed else { return }

        lock.lock()
        animItemId = itemId
        animFrameIndex = 0
        lock.unlock()

        animQueue.async { [weak self] in
            guard let self else { return }
            let stillPending: Bool = self.lock.withLock {
                self.animItemId == itemId && self.shouldAllowLivePlaybackLocked()
            }
            guard stillPending else { return }

            // Download-storm Gate 4: NEVER open animated GIF/WebP/APNG hover decoder on SF_DATALESS files.
            guard let path = originalPathProvider(), !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else {
                self.lock.withLock {
                    if self.animItemId == itemId {
                        self.animItemId = nil
                    }
                }
                return
            }

            // Keep wall hover animated image strictly bounded (< 8 MiB, 4-frame ring buffer).
            guard let decoder = StreamingAnimatedImageDecoder(
                path: path,
                maxPixelSize: 640,
                maxRingMemoryBytes: 8 * 1024 * 1024,
                ringCapacity: 4
            ) else {
                // P0-2 fix: negatively cache static / undecodable images so they never re-probe on hover.
                self.lock.withLock {
                    if self.nonAnimatedItemIds.count >= self.maxNonAnimatedCache {
                        self.nonAnimatedItemIds.removeAll(keepingCapacity: true)
                    }
                    self.nonAnimatedItemIds.insert(itemId)
                    if self.animItemId == itemId {
                        self.animItemId = nil
                    }
                }
                return
            }

            let stillHovered: Bool = self.lock.withLock {
                guard self.animItemId == itemId, self.shouldAllowLivePlaybackLocked() else {
                    return false
                }
                self.animDecoder = decoder
                self.animFrameIndex = 0
                return true
            }
            guard stillHovered else {
                decoder.invalidate()
                return
            }
            self.advanceAndScheduleAnimFrame(expectedItemId: itemId)
        }
    }

    func stopAnimatedImageHover() {
        lock.lock()
        animItemId = nil
        let work = animTimerWorkItem
        animTimerWorkItem = nil
        let dec = animDecoder
        animDecoder = nil
        animFrameIndex = 0
        currentAnimTexture = nil
        animTextureBuffers.removeAll()
        lock.unlock()

        work?.cancel()
        dec?.invalidate()
    }

    /// Pure O(1) render-thread getter for the active hovered animated image texture.
    /// P0-2 fix: NEVER triggers side-effecting `noteAnimatedImageHover` inside the 120Hz render pass!
    func animatedImageTexture(for itemId: String, originalPathProvider: @escaping () -> String? = { nil }) -> MTLTexture? {
        _ = originalPathProvider
        return lock.withLock {
            guard animItemId == itemId else { return nil }
            return currentAnimTexture
        }
    }

    private func scheduleNextAnimFrame(expectedItemId: String, immediate: Bool) {
        let delay: TimeInterval = lock.withLock {
            guard animItemId == expectedItemId, let dec = animDecoder else { return -1 }
            return immediate ? 0.0 : dec.frameDuration(at: animFrameIndex)
        }
        guard delay >= 0 else { return }

        let work = DispatchWorkItem { [weak self] in
            self?.advanceAndScheduleAnimFrame(expectedItemId: expectedItemId)
        }
        lock.lock()
        guard animItemId == expectedItemId else {
            lock.unlock()
            return
        }
        animTimerWorkItem?.cancel()
        animTimerWorkItem = work
        lock.unlock()

        animQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func advanceAndScheduleAnimFrame(expectedItemId: String) {
        let state: (StreamingAnimatedImageDecoder, Int)? = lock.withLock {
            guard animItemId == expectedItemId,
                  shouldAllowLivePlaybackLocked(),
                  let dec = animDecoder
            else { return nil }
            let idx = animFrameIndex
            animFrameIndex = (animFrameIndex + 1) % max(1, dec.frameCount)
            return (dec, idx)
        }
        guard let (decoder, frameIdx) = state else { return }

        if let cg = decoder.cgImage(at: frameIdx),
           let tex = uploadAnimFrameToReusableBuffer(cg)
        {
            let cb: (@Sendable () -> Void)? = lock.withLock {
                guard animItemId == expectedItemId else { return nil }
                currentAnimTexture = tex
                return onFrameReady
            }
            if let cb {
                DispatchQueue.main.async { cb() }
            }
        }

        let delay = decoder.frameDuration(at: frameIdx)
        let work = DispatchWorkItem { [weak self] in
            self?.advanceAndScheduleAnimFrame(expectedItemId: expectedItemId)
        }
        lock.lock()
        guard animItemId == expectedItemId, shouldAllowLivePlaybackLocked() else {
            lock.unlock()
            return
        }
        animTimerWorkItem = work
        lock.unlock()
        animQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func uploadAnimFrameToReusableBuffer(_ cg: CGImage) -> MTLTexture? {
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        let bpr = w * 4
        let neededBytes = h * bpr
        // P2-6 fix: reuse a single scratch buffer on `animQueue` to eliminate 30-60 Hz heap allocations.
        if animUploadScratch.count != neededBytes {
            animUploadScratch = [UInt8](repeating: 0, count: neededBytes)
        } else {
            animUploadScratch.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    memset(base, 0, neededBytes)
                }
            }
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drew = animUploadScratch.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                    space: displayP3Space, bitmapInfo: bitmapInfo
                  )
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        // Double-buffer shared textures so CPU upload never collides with GPU sampling previous frame.
        let targetTex: MTLTexture? = lock.withLock {
            if animTextureBuffers.count != 2 || animTextureBuffers[0].width != w || animTextureBuffers[0].height != h {
                animTextureBuffers.removeAll()
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm_srgb,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let t0 = device.makeTexture(descriptor: desc),
                   let t1 = device.makeTexture(descriptor: desc)
                {
                    t0.label = Self.p3TextureLabel
                    t1.label = Self.p3TextureLabel
                    animTextureBuffers = [t0, t1]
                }
            }
            guard animTextureBuffers.count == 2 else { return nil }
            animBufferToggle = (animBufferToggle + 1) & 1
            return animTextureBuffers[animBufferToggle]
        }

        guard let tex = targetTex else { return nil }
        animUploadScratch.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bpr
                )
            }
        }
        return tex
    }

    // MARK: - 24-Frame Storyboard Extraction

    private func finishJob(itemId: String, gen: UInt64) {
        lock.withLock {
            if generation == gen {
                activeTasks.removeValue(forKey: itemId)
            }
        }
    }

    private func storeFrame(
        _ tex: MTLTexture,
        itemId: String,
        slot: Int,
        gen: UInt64
    ) -> (@Sendable () -> Void)? {
        lock.withLock {
            guard generation == gen, var e = entries[itemId] else { return nil }
            e.frames[slot] = tex
            entries[itemId] = e
            return onFrameReady
        }
    }

    private func generateStoryboard(itemId: String, path: String, gen: UInt64) async {
        defer { finishJob(itemId: itemId, gen: gen) }

        guard !Task.isCancelled else { return }
        let asset: AVAsset
        if let apLocalId = ApplePhotosURI.localIdentifier(from: path) {
            let res = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: apLocalId,
                version: .edited,
                allowNetwork: false
            )
            guard !Task.isCancelled, let av = res.avAsset else { return }
            asset = av
        } else {
            guard !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { return }
            let url = URL(fileURLWithPath: path)
            asset = AVURLAsset(url: url)
        }

        let durSec: Double
        do {
            let cmDur = try await asset.load(.duration)
            durSec = CMTimeGetSeconds(cmDur)
        } catch {
            return
        }
        guard !Task.isCancelled, durSec.isFinite && durSec > 0.25 else { return }

        let genImg = AVAssetImageGenerator(asset: asset)
        genImg.appliesPreferredTrackTransform = true
        genImg.maximumSize = CGSize(width: 480, height: 480)
        let tol = CMTime(seconds: max(0.08, durSec / Double(frameSlots * 2)), preferredTimescale: 600)
        genImg.requestedTimeToleranceBefore = tol
        genImg.requestedTimeToleranceAfter = tol

        // Progressive coarse-to-fine slot ordering: 4 key anchors -> 8 -> 24 full scrub frames.
        var orderedSlots: [Int] = []
        orderedSlots.reserveCapacity(frameSlots)
        var seen = Set<Int>()
        for step in [6, 3, 1] {
            var i = 0
            while i < frameSlots {
                if seen.insert(i).inserted {
                    orderedSlots.append(i)
                }
                i += step
            }
        }

        // Batch request via AVAssetImageGenerator.images(for:) in progressive groups so timeline
        // populates end-to-end immediately while aborting cleanly on cancellation.
        let batchSizes = [4, 4, frameSlots]
        var cursor = 0
        await withTaskCancellationHandler {
            for batchLen in batchSizes {
                if Task.isCancelled || cursor >= orderedSlots.count { break }
                let end = min(orderedSlots.count, cursor + batchLen)
                let batchSlots = Array(orderedSlots[cursor..<end])
                cursor = end

                let times = batchSlots.map { slot -> CMTime in
                    let frac = (Double(slot) + 0.5) / Double(frameSlots)
                    return CMTime(seconds: durSec * frac, preferredTimescale: 600)
                }

                var batchIdx = 0
                for await result in genImg.images(for: times) {
                    if Task.isCancelled { break }
                    guard case .success(requestedTime: let reqTime, image: let cg, actualTime: _) = result else {
                        continue
                    }
                    let reqSec = CMTimeGetSeconds(reqTime)
                    let slot: Int
                    if reqSec.isFinite && durSec > 0 {
                        slot = max(0, min(frameSlots - 1, Int((reqSec / durSec) * Double(frameSlots))))
                    } else {
                        slot = batchIdx < batchSlots.count ? batchSlots[batchIdx] : batchSlots.last ?? 0
                    }
                    batchIdx += 1
                    guard let tex = makeSharedTexture(from: cg) else { continue }
                    if let cb = storeFrame(tex, itemId: itemId, slot: slot, gen: gen) {
                        DispatchQueue.main.async { cb() }
                    }
                }
            }
        } onCancel: {
            genImg.cancelAllCGImageGeneration()
        }
    }

    private func makeSharedTexture(from cg: CGImage) -> MTLTexture? {
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        let bpr = w * 4
        var raw = Data(count: h * bpr)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drew = raw.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                    space: displayP3Space, bitmapInfo: bitmapInfo
                  )
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = Self.p3TextureLabel
        raw.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bpr
                )
            }
        }
        return tex
    }

    private func evictIfNeededLocked() {
        while entries.count > maxCachedVideos {
            if let victim = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
                entries.removeValue(forKey: victim)
                activeTasks.removeValue(forKey: victim)?.cancel()
            } else {
                break
            }
        }
    }
}
