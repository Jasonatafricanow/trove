import Combine
import Foundation

/// Lightweight session-scoped O(k) silent incremental AI executor governed by
/// `TroveBackgroundScheduler.shared` (zero dual-queue contention).
///
/// Anti-goal #4 & v0.8.0 invariants:
/// - NEVER pops up model download sheets, toasts, or error modals.
/// - Every item cooperatively acquires a compute slot via
///   `TroveBackgroundScheduler.shared.waitForComputeSlot(kind: .silentIncremental)`,
///   yielding to 120Hz scrolling, Low Power Mode, `.serious`/`.critical` thermal pressure,
///   Safe Mode (`appState.isSafeModeActive`), and active foreground batch jobs.
/// - Registers a single `ActivityTask(id: "ai.bg.silent.\(sessionId.uuidString)")` with
///   pause/resume/cancel support in `TroveBackgroundScheduler.shared`.
/// - Auto-OCR runs built-in Apple Vision / PDFKit / AVFoundation text extraction without external models.
/// - Auto-Semantic and Auto-Face run SILENTLY only when the corresponding CoreML pack is
///   already installed on disk (`AIModelManager.isPackReady`), skipping silently otherwise.
/// - Strictly respects `appState.isAIIndexingAllowed(itemIdx:)` (`ai_indexing_allowed = 0`
///   assets and folders are never indexed).
@MainActor
final class BackgroundAIQueue: ObservableObject {
    let sessionId: UUID
    private let scheduler: TroveBackgroundScheduler

    var schedulerTaskId: String {
        "ai.bg.silent.\(sessionId.uuidString)"
    }

    @Published var isEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueAfterIngest != isEnabled {
                scheduler.autoEnqueueAfterIngest = isEnabled
            }
            if !isEnabled {
                stopWorkerPreservingQueue()
                activeTaskLabel = ""
                scheduler.finishTask(id: schedulerTaskId)
            } else if !isPaused && !pendingOrder.isEmpty {
                startLoopIfNeeded()
            }
        }
    }

    @Published var isPaused: Bool = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused {
                stopWorkerPreservingQueue()
                if pendingOrder.isEmpty {
                    activeTaskLabel = ""
                    scheduler.finishTask(id: schedulerTaskId)
                } else {
                    activeTaskLabel = "已暂停（剩余 \(pendingOrder.count) 项）"
                    ensureSchedulerTaskRegistered(state: .pausedUser)
                }
            } else {
                if isEnabled && !pendingOrder.isEmpty {
                    startLoopIfNeeded()
                } else {
                    activeTaskLabel = ""
                    scheduler.finishTask(id: schedulerTaskId)
                }
            }
        }
    }

    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var activeTaskLabel: String = ""
    @Published private(set) var processedSessionCount: Int = 0
    @Published private(set) var skippedPrivacySessionCount: Int = 0
    @Published private(set) var isRunning: Bool = false

    @Published var autoOCREnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueOCR != autoOCREnabled {
                scheduler.autoEnqueueOCR = autoOCREnabled
            }
        }
    }

    @Published var autoSemanticEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueSemantic != autoSemanticEnabled {
                scheduler.autoEnqueueSemantic = autoSemanticEnabled
            }
        }
    }

    /// Defaults to `false` to avoid high background thermal/power draw unless explicitly opted in.
    @Published var autoFaceEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueFace != autoFaceEnabled {
                scheduler.autoEnqueueFace = autoFaceEnabled
            }
        }
    }

    /// Optional zero-download single-item Smart Culling incremental evaluation (defaults to `false`).
    @Published var autoSmartCullingEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueSmartCulling != autoSmartCullingEnabled {
                scheduler.autoEnqueueSmartCulling = autoSmartCullingEnabled
            }
        }
    }

    /// Optional idle shot-cut video keyframe encoding into Rust `VecIndex` + `video_keyframes.replace` (defaults to `false`).
    @Published var autoVideoKeyframesEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueVideoKeyframes != autoVideoKeyframesEnabled {
                scheduler.autoEnqueueVideoKeyframes = autoVideoKeyframesEnabled
            }
        }
    }

    /// Optional idle local loopback VLM enrichment into `asset_ai_enrichment` (defaults to `false`).
    @Published var autoLocalVLMEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueLocalVLM != autoLocalVLMEnabled {
                scheduler.autoEnqueueLocalVLM = autoLocalVLMEnabled
            }
        }
    }

    @Published private(set) var lastAIGCLinksReconciledCount: Int = 0

    /// Pacing interval between consecutive items to keep UI/Metal rendering responsive.
    var throttleNanoseconds: UInt64 = 50_000_000

    private var pendingOrder: [String] = []
    private var pendingSet: Set<String> = []
    private var forcedVideoKeyframeIds: Set<String> = []
    private var forcedVLMEnrichIds: Set<String> = []
    private var pendingAIGCReconcileIds: Set<String> = []
    private var batchProcessed: Int = 0
    private var batchTotal: Int = 0
    private weak var boundAppState: AppState?
    private var workerTask: Task<Void, Never>?
    private var queueGeneration: UInt64 = 0
    private var isSyncingFromScheduler: Bool = false
    private var cancellables: Set<AnyCancellable> = []

    private nonisolated static let aigcCandidateExts: Set<String> = [
        "png", "webp", "jpg", "jpeg", "avif",
        "safetensors", "ckpt", "pt", "pth", "gguf", "onnx",
        "prompt", "json", "workflow",
    ]

    var hasPendingWork: Bool {
        pendingCount > 0 || isRunning
    }

    var statusBadgeText: String {
        if !isEnabled {
            return "已关闭"
        }
        if boundAppState?.isSafeModeActive == true {
            return "安全模式已暂停"
        }
        if isPaused {
            return pendingCount > 0 ? "已暂停 · \(pendingCount)" : "已暂停"
        }
        if scheduler.throttleLevel == .paused && (isRunning || pendingCount > 0) {
            return "高温暂停"
        }
        if isRunning {
            return pendingCount > 0 ? "处理中 · 剩余 \(pendingCount)" : "处理中"
        }
        if pendingCount > 0 {
            return "排队 · \(pendingCount)"
        }
        return "待机中"
    }

    private var shouldWriteThroughToScheduler: Bool {
        #if TROVE_VERIFY
        if let appState = boundAppState {
            return appState.shouldPersistUserPreferences
        }
        return false
        #else
        return boundAppState?.shouldPersistUserPreferences ?? true
        #endif
    }

    init(sessionId: UUID = UUID(), scheduler: TroveBackgroundScheduler? = nil) {
        let resolvedScheduler = scheduler ?? TroveBackgroundScheduler.shared
        self.sessionId = sessionId
        self.scheduler = resolvedScheduler
        self.isEnabled = resolvedScheduler.autoEnqueueAfterIngest
        self.autoOCREnabled = resolvedScheduler.autoEnqueueOCR
        self.autoSemanticEnabled = resolvedScheduler.autoEnqueueSemantic
        self.autoFaceEnabled = resolvedScheduler.autoEnqueueFace
        self.autoSmartCullingEnabled = resolvedScheduler.autoEnqueueSmartCulling
        self.autoVideoKeyframesEnabled = resolvedScheduler.autoEnqueueVideoKeyframes
        self.autoLocalVLMEnabled = resolvedScheduler.autoEnqueueLocalVLM
        bindSchedulerPreferences()
    }

    deinit {
        let taskId = "ai.bg.silent.\(sessionId.uuidString)"
        let sched = scheduler
        Task { @MainActor in
            sched.finishTask(id: taskId)
        }
    }

    private func bindSchedulerToggle(
        _ publisher: Published<Bool>.Publisher,
        to keyPath: ReferenceWritableKeyPath<BackgroundAIQueue, Bool>
    ) {
        publisher
            .dropFirst()
            .sink { [weak self] next in
                guard let self, self.shouldWriteThroughToScheduler, self[keyPath: keyPath] != next else { return }
                self.isSyncingFromScheduler = true
                self[keyPath: keyPath] = next
                self.isSyncingFromScheduler = false
            }
            .store(in: &cancellables)
    }

    private func bindSchedulerPreferences() {
        bindSchedulerToggle(scheduler.$autoEnqueueAfterIngest, to: \.isEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueOCR, to: \.autoOCREnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueSemantic, to: \.autoSemanticEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueFace, to: \.autoFaceEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueSmartCulling, to: \.autoSmartCullingEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueVideoKeyframes, to: \.autoVideoKeyframesEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueLocalVLM, to: \.autoLocalVLMEnabled)
    }

    // MARK: - Public Queue Control

    /// Queues specific video assets for idle shot-cut keyframe extraction into Rust `VecIndex` + SQLite `video_keyframes`.
    func enqueueIdleVideoKeyframes(itemIds: [String], appState: AppState) {
        let cleaned = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        for id in cleaned { forcedVideoKeyframeIds.insert(id) }
        if !isEnabled { isEnabled = true }
        enqueue(itemIds: cleaned, appState: appState)
    }

    /// Queues specific visual assets for idle local loopback VLM enrichment into `asset_ai_enrichment`.
    func enqueueIdleVLMEnrichment(itemIds: [String], appState: AppState) {
        let cleaned = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        for id in cleaned { forcedVLMEnrichIds.insert(id) }
        if !isEnabled { isEnabled = true }
        enqueue(itemIds: cleaned, appState: appState)
    }

    func enqueue(itemIds: [String], appState: AppState) {
        boundAppState = appState
        guard !itemIds.isEmpty else { return }

        var added = 0
        for rawId in itemIds {
            let iid = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !iid.isEmpty else { continue }
            if pendingSet.insert(iid).inserted {
                pendingOrder.append(iid)
                added += 1
            }
        }
        if added > 0 {
            if !isRunning && !isPaused {
                batchProcessed = 0
                batchTotal = pendingOrder.count
            } else {
                batchTotal += added
            }
            pendingCount = pendingOrder.count
            if isRunning {
                scheduler.updateTask(
                    id: schedulerTaskId,
                    detail: activeTaskLabel.isEmpty ? "待处理 \(pendingCount) 项" : activeTaskLabel,
                    processed: batchProcessed,
                    total: max(batchTotal, batchProcessed + pendingCount)
                )
            }
        }
        if appState.isSafeModeActive {
            activeTaskLabel = "安全模式下已暂停"
            return
        }
        if isEnabled && !isPaused && !pendingOrder.isEmpty {
            startLoopIfNeeded()
        } else if isEnabled && isPaused && !pendingOrder.isEmpty {
            activeTaskLabel = "已暂停（剩余 \(pendingOrder.count) 项）"
            ensureSchedulerTaskRegistered(state: .pausedUser)
        }
    }

    func pause() {
        guard !isPaused else { return }
        isPaused = true
    }

    func resume() {
        if isPaused {
            isPaused = false
        } else if isEnabled && !pendingOrder.isEmpty {
            startLoopIfNeeded()
        }
    }

    func cancelAll() {
        queueGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        pendingOrder.removeAll()
        pendingSet.removeAll()
        forcedVideoKeyframeIds.removeAll()
        forcedVLMEnrichIds.removeAll()
        pendingAIGCReconcileIds.removeAll()
        pendingCount = 0
        batchProcessed = 0
        batchTotal = 0
        activeTaskLabel = ""
        isRunning = false
        scheduler.finishTask(id: schedulerTaskId)
    }

    func resetForLibraryChange() {
        cancelAll()
        processedSessionCount = 0
        skippedPrivacySessionCount = 0
        lastAIGCLinksReconciledCount = 0
    }

    /// Deterministically awaits queue drain (used by headless verification probes).
    @discardableResult
    func waitUntilIdle(timeoutSeconds: TimeInterval = 15.0) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + max(0.1, timeoutSeconds)
        while CFAbsoluteTimeGetCurrent() < deadline {
            let safePaused = boundAppState?.isSafeModeActive ?? false
            if !isRunning && (pendingOrder.isEmpty || isPaused || !isEnabled || safePaused) {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return !isRunning && pendingOrder.isEmpty
    }

    // MARK: - Scheduler Registration & Background Worker Loop

    private func ensureSchedulerTaskRegistered(state: BackgroundTaskState? = nil) {
        let total = max(batchTotal, batchProcessed + pendingCount)
        if !scheduler.activeTasks.contains(where: { $0.id == schedulerTaskId }) {
            scheduler.registerTask(
                id: schedulerTaskId,
                kind: .silentIncremental,
                title: "后台静默增量索引",
                detail: activeTaskLabel.isEmpty ? "待处理 \(pendingCount) 项" : activeTaskLabel,
                total: total,
                canCancel: true,
                onPause: { [weak self] in
                    self?.pause()
                },
                onResume: { [weak self] in
                    self?.resume()
                },
                onCancel: { [weak self] in
                    self?.cancelAll()
                }
            )
        }
        scheduler.updateTask(
            id: schedulerTaskId,
            detail: activeTaskLabel.isEmpty ? "待处理 \(pendingCount) 项" : activeTaskLabel,
            processed: batchProcessed,
            total: total,
            state: state
        )
    }

    private func stopWorkerPreservingQueue() {
        queueGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        isRunning = false
    }

    private func startLoopIfNeeded() {
        guard isEnabled, !isPaused, workerTask == nil, !pendingOrder.isEmpty else { return }
        if boundAppState?.isSafeModeActive == true {
            activeTaskLabel = "安全模式下已暂停"
            return
        }
        queueGeneration &+= 1
        let gen = queueGeneration
        isRunning = true
        if batchTotal < batchProcessed + pendingOrder.count {
            batchTotal = batchProcessed + pendingOrder.count
        }
        ensureSchedulerTaskRegistered()

        workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runWorkerLoop(generation: gen)
        }
    }

    private func requeueIfPaused(itemId: String) {
        if isPaused && pendingSet.insert(itemId).inserted {
            pendingOrder.insert(itemId, at: 0)
            pendingCount = pendingOrder.count
            activeTaskLabel = "已暂停（剩余 \(pendingCount) 项）"
            ensureSchedulerTaskRegistered(state: .pausedUser)
        }
    }

    private func runWorkerLoop(generation gen: UInt64) async {
        defer {
            if queueGeneration == gen {
                isRunning = false
                workerTask = nil
                boundAppState?.semanticEngine.flushSilentPersistenceIfNeeded()
                if isPaused && !pendingOrder.isEmpty {
                    activeTaskLabel = "已暂停（剩余 \(pendingOrder.count) 项）"
                    ensureSchedulerTaskRegistered(state: .pausedUser)
                } else {
                    if boundAppState?.isSafeModeActive != true {
                        activeTaskLabel = ""
                    }
                    if pendingOrder.isEmpty {
                        batchProcessed = 0
                        batchTotal = 0
                    }
                    scheduler.finishTask(id: schedulerTaskId)
                }
            }
        }

        while queueGeneration == gen && isEnabled && !isPaused && !Task.isCancelled && !pendingOrder.isEmpty {
            guard let appState = boundAppState, let lib = appState.libHandle else {
                pendingOrder.removeAll()
                pendingSet.removeAll()
                pendingCount = 0
                break
            }

            // Respect Safe Mode immediately.
            if appState.isSafeModeActive {
                activeTaskLabel = "安全模式下已暂停"
                break
            }

            // Cooperatively yield to foreground batch indexing jobs (zero dual-queue contention).
            if appState.semanticEngine.isBuilding
                || appState.faceEngine.isScanning
                || appState.vision.isIndexingOCR
            {
                activeTaskLabel = "等待前台批量索引完成…"
                ensureSchedulerTaskRegistered(state: .queued)
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            // Cooperatively acquire thermal/power/120Hz interaction slot from TroveBackgroundScheduler.
            if scheduler.throttleLevel == .paused {
                activeTaskLabel = "高温自动暂停，等待降温…"
                ensureSchedulerTaskRegistered(state: .pausedThermal)
            }
            do {
                try await scheduler.waitForComputeSlot(kind: .silentIncremental)
            } catch {
                break
            }

            guard queueGeneration == gen && isEnabled && !isPaused && !Task.isCancelled && !pendingOrder.isEmpty else {
                break
            }
            guard appState.libHandle === lib && !appState.isSafeModeActive else {
                break
            }

            let itemId = pendingOrder.removeFirst()
            pendingSet.remove(itemId)
            pendingCount = pendingOrder.count

            guard let idx = appState.itemIndex(forItemId: itemId),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true
            else {
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }

            // Strictly honor folder & item-level AI privacy boundaries.
            guard appState.isAIIndexingAllowed(itemIdx: idx) else {
                skippedPrivacySessionCount += 1
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }

            let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
            let rawOrigPath = lib.originalPath(itemIdx: idx)
            let rawThumbPath = lib.thumbPath(itemIdx: idx)
            let skipDataless = appState.cloudSyncPolicy.skipCloudOnlyInBackgroundAI
            let origPath: String? = (skipDataless && ICloudPlatformService.isDataless(path: rawOrigPath)) ? nil : rawOrigPath
            let thumbPath: String? = (skipDataless && ICloudPlatformService.isDataless(path: rawThumbPath)) ? nil : rawThumbPath
            if skipDataless && origPath == nil && thumbPath == nil {
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }
            let stamp = VisionIntelligence.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief)

            // 1. Auto-OCR (built-in Vision + PDFKit native text + Video keyframes; zero model download)
            if autoOCREnabled
                && !appState.vision.isIndexingOCR
                && VisionIntelligence.isOCRSupportedExtension(extLower)
                && appState.extendedMeta.ocrCache[itemId] == nil
                && appState.extendedMeta.ocrEmptyCache[itemId] != stamp
            {
                activeTaskLabel = "静默文字识别：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                let ocrWorker = Task.detached(priority: .background) { () -> (text: String?, scanned: Bool) in
                    if Task.isCancelled { return (nil, false) }
                    do {
                        let extracted = try VisionIntelligence.extractTextSync(
                            originalPath: origPath,
                            thumbPath: thumbPath,
                            ext: extLower
                        )
                        return (extracted, extracted != nil)
                    } catch {
                        return (nil, false)
                    }
                }
                let ocrOutcome = await withTaskCancellationHandler {
                    await ocrWorker.value
                } onCancel: {
                    ocrWorker.cancel()
                }

                if Task.isCancelled || queueGeneration != gen {
                    requeueIfPaused(itemId: itemId)
                    break
                }

                if appState.libHandle === lib && appState.isAIIndexingAllowed(itemIdx: idx) {
                    if let text = ocrOutcome.text, !text.isEmpty {
                        let entry = [itemId: text]
                        appState.extendedMeta.mergeOCRResults(entry)
                        _ = lib.setOCRMap(entry)
                    } else if ocrOutcome.scanned {
                        appState.extendedMeta.mergeOCREmptyStamps([itemId: stamp])
                    }
                }
            }

            if Task.isCancelled || queueGeneration != gen || !isEnabled || isPaused || appState.isSafeModeActive {
                requeueIfPaused(itemId: itemId)
                break
            }

            // 2. Auto-Semantic (SILENT ONLY when SigLIP 2 is ALREADY installed; never prompts download)
            let semPackId = appState.aiModels.activeSemanticPackId
            if autoSemanticEnabled
                && AIModelManager.isPackReady(semPackId)
                && !appState.semanticEngine.isBuilding
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = "静默语义索引：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                _ = await appState.semanticEngine.indexSingleItemSilently(
                    itemIdx: idx,
                    appState: appState,
                    packId: semPackId
                )
            }

            if Task.isCancelled || queueGeneration != gen || !isEnabled || isPaused || appState.isSafeModeActive {
                requeueIfPaused(itemId: itemId)
                break
            }

            // 3. Auto-Face (opt-in only, SILENT ONLY when face pack is ALREADY installed)
            let facePackId = appState.aiModels.activeFaceSpec.id
            if autoFaceEnabled
                && AIModelManager.isPackReady(facePackId)
                && !appState.faceEngine.isScanning
                && FaceRecognitionEngine.isFaceSupportedExtension(extLower)
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = "静默人物识别：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                _ = await appState.faceEngine.indexSingleItemSilently(
                    itemIdx: idx,
                    appState: appState
                )
            }

            if Task.isCancelled || queueGeneration != gen || !isEnabled || isPaused || appState.isSafeModeActive {
                requeueIfPaused(itemId: itemId)
                break
            }

            // 4. Optional Auto-SmartCulling (opt-in only, 0 MB weights, strictly gated on privacy)
            if autoSmartCullingEnabled
                && !SmartCullingEngine.shared.isAnalyzing
                && SmartCullingEngine.supportedImageExts.contains(extLower)
                && SmartCullingEngine.shared.metrics(for: itemId) == nil
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = "静默审片评估：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                _ = await SmartCullingEngine.shared.analyzeSingleItem(
                    itemIdx: idx,
                    appState: appState
                )
            }

            if Task.isCancelled || queueGeneration != gen || !isEnabled || isPaused || appState.isSafeModeActive {
                requeueIfPaused(itemId: itemId)
                break
            }

            // 5. Optional Idle Video Keyframe Shot-Cut Indexing into Rust mmap VecIndex + SQLite video_keyframes
            let wantVideoKF = autoVideoKeyframesEnabled || forcedVideoKeyframeIds.remove(itemId) != nil
            if wantVideoKF
                && AIModelManager.isPackReady(semPackId)
                && !appState.semanticEngine.isBuilding
                && !appState.semanticEngine.isIndexingVideoKeyframes
                && SemanticSearchEngine.supportedVideoExts.contains(extLower)
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = "闲时视频关键帧编码：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                _ = await appState.semanticEngine.indexSingleVideoKeyframesSilently(
                    itemIdx: idx,
                    appState: appState,
                    packId: semPackId
                )
            }

            if Task.isCancelled || queueGeneration != gen || !isEnabled || isPaused || appState.isSafeModeActive {
                requeueIfPaused(itemId: itemId)
                break
            }

            // 6. Optional Idle Local VLM Enrichment (127.0.0.1 loopback only, 0 popups, falls off in O(1) when offline)
            let wantVLM = autoLocalVLMEnabled || forcedVLMEnrichIds.remove(itemId) != nil
            if wantVLM
                && !LocalVLMHub.shared.isEnriching
                && SmartCullingEngine.supportedImageExts.contains(extLower)
                && LocalVLMHub.shared.record(for: itemId) == nil
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = "闲时本地 VLM 理解：\(brief.name)"
                ensureSchedulerTaskRegistered(state: .running)
                _ = await LocalVLMHub.shared.enrichSingleItemSilently(
                    itemIdx: idx,
                    appState: appState
                )
            }

            if Task.isCancelled || queueGeneration != gen {
                break
            }

            if appState.libraryKind != .eagleLegacy && lib.isWritable && Self.aigcCandidateExts.contains(extLower) {
                pendingAIGCReconcileIds.insert(itemId)
                if pendingAIGCReconcileIds.count >= 32 {
                    await flushPendingAIGCLinkReconcile(lib: lib, appState: appState, generation: gen)
                }
            }

            processedSessionCount += 1
            batchProcessed += 1
            ensureSchedulerTaskRegistered(state: .running)

            if !pendingOrder.isEmpty && throttleNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: throttleNanoseconds)
            }
        }

        if queueGeneration == gen,
           !Task.isCancelled,
           let appState = boundAppState,
           let lib = appState.libHandle,
           !pendingAIGCReconcileIds.isEmpty
        {
            await flushPendingAIGCLinkReconcile(lib: lib, appState: appState, generation: gen)
        }
    }

    private func flushPendingAIGCLinkReconcile(
        lib: TroveLibraryHandle,
        appState: AppState,
        generation gen: UInt64
    ) async {
        guard appState.libraryKind != .eagleLegacy,
              lib.isWritable,
              !pendingAIGCReconcileIds.isEmpty
        else {
            pendingAIGCReconcileIds.removeAll()
            return
        }
        let ids = Array(pendingAIGCReconcileIds)
        pendingAIGCReconcileIds.removeAll(keepingCapacity: true)
        let res = await Task.detached(priority: .background) {
            lib.reconcileAIGCLinks(assetIds: ids, dryRun: false)
        }.value
        guard queueGeneration == gen, appState.libHandle === lib, let res else { return }
        if res.created > 0 {
            lastAIGCLinksReconciledCount += res.created
        }
    }
}
