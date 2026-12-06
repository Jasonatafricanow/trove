import AppKit
import Combine
import Foundation

/// Categories of background compute and long-running I/O tasks managed by `TroveBackgroundScheduler`.
enum BackgroundTaskKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case semanticIndex
    case faceScan
    case ocr
    case featurePrint
    case smartCulling
    case vlmEnrichment
    case modelDownload
    case l0Bake
    case inPlaceReconcile
    case silentIncremental
    case libraryCreate
    case libraryOpen
    case libraryMount
    case libraryMigrate
    case importAssets
    case applePhotosSync
    case applePhotosImport
    case exportAssets
    case duplicateScan
    case duplicateMerge
    case cloudHydrate
    case cloudMigrate
    case cloudConflict
    case audioTranscribe
    case maintenance
    case batchOperation
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .semanticIndex: return "语义索引"
        case .faceScan: return "人物识别"
        case .ocr: return "文字识别 (OCR)"
        case .featurePrint: return "视觉特征"
        case .smartCulling: return "AI 辅助审片"
        case .vlmEnrichment: return "Local VLM 理解"
        case .modelDownload: return "模型下载"
        case .l0Bake: return "L0 缩略图烘焙"
        case .inPlaceReconcile: return "原位目录对账"
        case .silentIncremental: return "后台静默增量索引"
        case .libraryCreate: return "新建资源库"
        case .libraryOpen: return "索引资源库"
        case .libraryMount: return "挂载并扫描文件夹"
        case .libraryMigrate: return "迁移资源库"
        case .importAssets: return "导入素材"
        case .applePhotosSync: return "同步 Apple 照片"
        case .applePhotosImport: return "导入 Apple 照片"
        case .exportAssets: return "导出素材"
        case .duplicateScan: return "查重扫描"
        case .duplicateMerge: return "合并重复素材"
        case .cloudHydrate: return "iCloud 下载"
        case .cloudMigrate: return "iCloud 迁移"
        case .cloudConflict: return "解决同步冲突"
        case .audioTranscribe: return "端侧语音转写"
        case .maintenance: return "资源库维护"
        case .batchOperation: return "批量处理"
        case .custom: return "后台任务"
        }
    }

    var sfSymbol: String {
        switch self {
        case .semanticIndex: return "sparkle.magnifyingglass"
        case .faceScan: return "person.2"
        case .ocr: return "text.viewfinder"
        case .featurePrint: return "eye"
        case .smartCulling: return "wand.and.stars"
        case .vlmEnrichment: return "brain.head.profile"
        case .modelDownload: return "arrow.down.circle"
        case .l0Bake: return "square.grid.3x3"
        case .inPlaceReconcile: return "folder.badge.gearshape"
        case .silentIncremental: return "bolt.horizontal.circle"
        case .libraryCreate: return "folder.badge.plus"
        case .libraryOpen: return "shippingbox"
        case .libraryMount: return "externaldrive.badge.plus"
        case .libraryMigrate: return "arrow.triangle.2.circlepath"
        case .importAssets: return "square.and.arrow.down"
        case .applePhotosSync: return "photo.on.rectangle.angled"
        case .applePhotosImport: return "square.and.arrow.down.on.square"
        case .exportAssets: return "square.and.arrow.up"
        case .duplicateScan: return "doc.on.doc"
        case .duplicateMerge: return "rectangle.compress.vertical"
        case .cloudHydrate: return "icloud.and.arrow.down"
        case .cloudMigrate: return "icloud.and.arrow.up"
        case .cloudConflict: return "exclamationmark.triangle"
        case .audioTranscribe: return "waveform.badge.mic"
        case .maintenance: return "wrench.and.screwdriver"
        case .batchOperation: return "bolt.badge.clock"
        case .custom: return "gearshape.2"
        }
    }

    /// True for heavy AI/compute tasks subject to thermal & 120Hz scroll pacing.
    /// User-initiated I/O jobs (library create/mount/migrate/import/export/cloud) run unthrottled.
    var isComputeThrottledKind: Bool {
        switch self {
        case .semanticIndex, .faceScan, .ocr, .featurePrint,
             .smartCulling, .vlmEnrichment, .l0Bake, .silentIncremental, .audioTranscribe:
            return true
        default:
            return false
        }
    }

    /// True for AI / intelligence compute & model download tasks.
    var isAITask: Bool {
        switch self {
        case .semanticIndex, .faceScan, .ocr, .featurePrint,
             .smartCulling, .vlmEnrichment, .modelDownload, .silentIncremental, .audioTranscribe:
            return true
        default:
            return false
        }
    }
}

enum BackgroundTaskState: String, Equatable, Codable, Sendable {
    case queued
    case running
    case pausedUser
    case pausedThermal
    case pausedInteraction
    case pausedLowPower
    case completed
    case cancelled
    case failed

    var statusLabel: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "运行中"
        case .pausedUser: return "已暂停"
        case .pausedThermal: return "高温暂停"
        case .pausedInteraction: return "交互降速"
        case .pausedLowPower: return "低电量降速"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        case .failed: return "失败"
        }
    }
}

enum ThermalThrottleLevel: String, Equatable, Sendable {
    case normal
    case elevated
    case paused

    var label: String {
        switch self {
        case .normal: return "全速运行"
        case .elevated: return "节能限速"
        case .paused: return "高温自动暂停"
        }
    }

    var sfSymbol: String {
        switch self {
        case .normal: return "bolt.fill"
        case .elevated: return "leaf.fill"
        case .paused: return "thermometer.high"
        }
    }
}

/// Unified activity task snapshot exposed to Sidebar Activity Queue, AI Studio, and Intelligence Popover.
struct ActivityTask: Identifiable, Equatable, Sendable {
    let id: String
    let kind: BackgroundTaskKind
    var title: String
    var detail: String
    var progress: Double?
    var processed: Int
    var total: Int
    var state: BackgroundTaskState
    let startedAt: TimeInterval
    var canCancel: Bool
    var canPause: Bool = false
    var canOpenUI: Bool = false
}

/// Centralized compute & thermal throttle scheduler for all background AI, indexing, and asset tasks.
///
/// Subscribes to `ProcessInfo.thermalState`, `isLowPowerModeEnabled`, and Metal wall interaction
/// signals (`setUserInteracting(_:)`). Automatically pauses background workers at `.serious`/`.critical`
/// thermal states and reduces concurrency during active 120Hz scrolling or Low Power Mode.
@MainActor
final class TroveBackgroundScheduler: ObservableObject {
    static let shared = TroveBackgroundScheduler()

    @Published private(set) var activeTasks: [ActivityTask] = []
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var isUserInteracting: Bool = false
    @Published private(set) var throttleLevel: ThermalThrottleLevel = .normal

    @Published var autoPauseOnThermalPressure: Bool {
        didSet {
            UserDefaults.standard.set(autoPauseOnThermalPressure, forKey: Self.keyAutoPauseThermal)
            syncSharedPolicyState()
        }
    }

    @Published var throttleDuringLowPower: Bool {
        didSet {
            UserDefaults.standard.set(throttleDuringLowPower, forKey: Self.keyThrottleLowPower)
            syncSharedPolicyState()
        }
    }

    @Published var throttleDuringInteraction: Bool {
        didSet {
            UserDefaults.standard.set(throttleDuringInteraction, forKey: Self.keyThrottleInteraction)
            syncSharedPolicyState()
        }
    }

    /// Automatic incremental indexing after import / Watch Folder / browser collection.
    /// Unified single source of truth shared with every session's `BackgroundAIQueue` (Anti-Goal #4:
    /// never triggers model download modals).
    @Published var autoEnqueueAfterIngest: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueAfterIngest, forKey: Self.keyAutoEnqueueIngest) }
    }
    @Published var autoEnqueueSemantic: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueSemantic, forKey: Self.keyAutoEnqueueSemantic) }
    }
    @Published var autoEnqueueOCR: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueOCR, forKey: Self.keyAutoEnqueueOCR) }
    }
    @Published var autoEnqueueFace: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueFace, forKey: Self.keyAutoEnqueueFace) }
    }
    @Published var autoEnqueueSmartCulling: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueSmartCulling, forKey: Self.keyAutoEnqueueCulling) }
    }
    @Published var autoEnqueueVideoKeyframes: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueVideoKeyframes, forKey: Self.keyAutoEnqueueVideoKeyframes) }
    }
    @Published var autoEnqueueLocalVLM: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueLocalVLM, forKey: Self.keyAutoEnqueueLocalVLM) }
    }

    /// Session queue resolver hook wired by Wave M2 (`AppState` / `WorkspaceWindowManager`) so
    /// `enqueuePostIngestWork(appState:itemIds:reason:)` dispatches O(k) work to `appState.backgroundAIQueue`.
    var resolveSessionQueue: ((AppState) -> BackgroundAIQueue?)?

    private static let keyAutoPauseThermal = "trove.ai.scheduler.autoPauseThermal"
    private static let keyThrottleLowPower = "trove.ai.scheduler.throttleLowPower"
    private static let keyThrottleInteraction = "trove.ai.scheduler.throttleInteraction"
    private static let keyAutoEnqueueIngest = "trove.ai.scheduler.autoEnqueueIngest"
    private static let keyAutoEnqueueSemantic = "trove.ai.scheduler.autoEnqueueSemantic"
    private static let keyAutoEnqueueOCR = "trove.ai.scheduler.autoEnqueueOCR"
    private static let keyAutoEnqueueFace = "trove.ai.scheduler.autoEnqueueFace"
    private static let keyAutoEnqueueCulling = "trove.ai.scheduler.autoEnqueueCulling"
    private static let keyAutoEnqueueVideoKeyframes = "trove.ai.scheduler.autoEnqueueVideoKeyframes"
    private static let keyAutoEnqueueLocalVLM = "trove.ai.scheduler.autoEnqueueLocalVLM"

    // Legacy `BackgroundAIQueue` keys migrated automatically on first launch.
    private static let legacyBgQueueEnabledKey = "trove.ai.bgQueue.enabled"
    private static let legacyBgQueueAutoOCRKey = "trove.ai.bgQueue.autoOCR"
    private static let legacyBgQueueAutoSemanticKey = "trove.ai.bgQueue.autoSemantic"
    private static let legacyBgQueueAutoFaceKey = "trove.ai.bgQueue.autoFace"

    private final class WeakFallbackQueueEntry {
        weak var appState: AppState?
        let queue: BackgroundAIQueue

        init(appState: AppState, queue: BackgroundAIQueue) {
            self.appState = appState
            self.queue = queue
        }
    }

    private final class AtomicPolicyBox: @unchecked Sendable {
        let lock = NSLock()
        var thermalRaw: Int = ProcessInfo.processInfo.thermalState.rawValue
        var lowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
        var interacting: Bool = false
        var autoPauseThermal: Bool = true
        var throttleLowPower: Bool = true
        var throttleInteraction: Bool = true
    }

    /// Returns true when background AI jobs should skip `SF_DATALESS` / `.icloud` cloud-only stubs
    /// to avoid triggering an iCloud Drive download storm. Safe to call from any thread.
    nonisolated static var shouldSkipCloudOnlyAssets: Bool {
        ICloudSyncPolicy.load().skipCloudOnlyInBackgroundAI
    }

    private nonisolated let policyBox = AtomicPolicyBox()
    private var cancelHandlers: [String: @MainActor () -> Void] = [:]
    private var pauseHandlers: [String: @MainActor () -> Void] = [:]
    private var resumeHandlers: [String: @MainActor () -> Void] = [:]
    private var openUIHandlers: [String: @MainActor () -> Void] = [:]
    private var fallbackSessionQueues: [ObjectIdentifier: WeakFallbackQueueEntry] = [:]
    private var interactionCooldownTask: Task<Void, Never>?
    private var postIngestDebounceTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var externalActivityLeases: Set<String> = []
    private nonisolated let activityTokenLock = NSLock()
    private nonisolated(unsafe) var processActivityToken: NSObjectProtocol? = nil

    var hasActiveTasks: Bool {
        !activeTasks.isEmpty
    }

    var hasActiveAITasks: Bool {
        activeTasks.contains { $0.kind.isAITask }
    }

    /// True while a macOS `ProcessInfo.beginActivity` assertion is held to prevent App Nap
    /// and idle system sleep while long-running tasks run out of sight.
    var isPreventingAppNap: Bool {
        activityTokenLock.withLock { processActivityToken != nil }
    }

    func acquireBackgroundActivityLease(id: String) {
        guard !id.isEmpty else { return }
        if externalActivityLeases.insert(id).inserted {
            syncProcessActivityAssertion()
        }
    }

    func releaseBackgroundActivityLease(id: String) {
        if externalActivityLeases.remove(id) != nil {
            syncProcessActivityAssertion()
        }
    }

    private func syncProcessActivityAssertion() {
        let shouldHold = !activeTasks.isEmpty || !externalActivityLeases.isEmpty
        activityTokenLock.withLock {
            if shouldHold && processActivityToken == nil {
                processActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .suddenTerminationDisabled, .automaticTerminationDisabled],
                    reason: "Trove executing background indexing, import, migration, or export tasks"
                )
            } else if !shouldHold, let token = processActivityToken {
                ProcessInfo.processInfo.endActivity(token)
                processActivityToken = nil
            }
        }
    }

    init() {
        let ud = UserDefaults.standard
        func loadMigratedBool(newKey: String, legacyKey: String? = nil, defaultValue: Bool) -> Bool {
            if ud.object(forKey: newKey) != nil {
                return ud.bool(forKey: newKey)
            }
            if let legacyKey, ud.object(forKey: legacyKey) != nil {
                let migrated = ud.bool(forKey: legacyKey)
                ud.set(migrated, forKey: newKey)
                return migrated
            }
            return defaultValue
        }

        let defaultPauseThermal = ud.object(forKey: Self.keyAutoPauseThermal) as? Bool ?? true
        let defaultThrottleLP = ud.object(forKey: Self.keyThrottleLowPower) as? Bool ?? true
        let defaultThrottleInteract = ud.object(forKey: Self.keyThrottleInteraction) as? Bool ?? true

        self.autoPauseOnThermalPressure = defaultPauseThermal
        self.throttleDuringLowPower = defaultThrottleLP
        self.throttleDuringInteraction = defaultThrottleInteract
        self.autoEnqueueAfterIngest = loadMigratedBool(
            newKey: Self.keyAutoEnqueueIngest,
            legacyKey: Self.legacyBgQueueEnabledKey,
            defaultValue: true
        )
        self.autoEnqueueSemantic = loadMigratedBool(
            newKey: Self.keyAutoEnqueueSemantic,
            legacyKey: Self.legacyBgQueueAutoSemanticKey,
            defaultValue: true
        )
        self.autoEnqueueOCR = loadMigratedBool(
            newKey: Self.keyAutoEnqueueOCR,
            legacyKey: Self.legacyBgQueueAutoOCRKey,
            defaultValue: true
        )
        self.autoEnqueueFace = loadMigratedBool(
            newKey: Self.keyAutoEnqueueFace,
            legacyKey: Self.legacyBgQueueAutoFaceKey,
            defaultValue: false
        )
        self.autoEnqueueSmartCulling = ud.object(forKey: Self.keyAutoEnqueueCulling) as? Bool ?? false
        self.autoEnqueueVideoKeyframes = ud.object(forKey: Self.keyAutoEnqueueVideoKeyframes) as? Bool ?? false
        self.autoEnqueueLocalVLM = ud.object(forKey: Self.keyAutoEnqueueLocalVLM) as? Bool ?? false

        syncSharedPolicyState()
        installSystemObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        activityTokenLock.withLock {
            if let token = processActivityToken {
                ProcessInfo.processInfo.endActivity(token)
                processActivityToken = nil
            }
        }
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let thermalObs = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemPowerAndThermalState()
            }
        }
        let powerObs = nc.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemPowerAndThermalState()
            }
        }
        // When app goes out of sight (switches away or hides), immediately clear scroll/interaction
        // throttle so background AI/indexing tasks accelerate to full throughput.
        let resignObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearInteractionThrottleImmediately()
            }
        }
        let hideObs = nc.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearInteractionThrottleImmediately()
            }
        }
        observers.append(contentsOf: [thermalObs, powerObs, resignObs, hideObs])
    }

    private func clearInteractionThrottleImmediately() {
        interactionCooldownTask?.cancel()
        interactionCooldownTask = nil
        if isUserInteracting {
            isUserInteracting = false
            syncSharedPolicyState()
        }
    }

    func refreshSystemPowerAndThermalState() {
        thermalState = ProcessInfo.processInfo.thermalState
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        syncSharedPolicyState()
    }

    /// Called by MetalWallHostView / AppKit scroll & zoom handlers when the user is actively interacting.
    func setUserInteracting(_ interacting: Bool) {
        interactionCooldownTask?.cancel()
        interactionCooldownTask = nil
        if interacting {
            if !isUserInteracting {
                isUserInteracting = true
                syncSharedPolicyState()
            }
        } else {
            // Short hysteresis avoids thrashing background workers between momentum scroll events.
            interactionCooldownTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 420_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.isUserInteracting {
                    self.isUserInteracting = false
                    self.syncSharedPolicyState()
                }
            }
        }
    }

    /// Thread-safe convenience hook for Wave 2 Metal/AppKit scroll listeners.
    nonisolated static func notifyUserInteracting(_ interacting: Bool) {
        Task { @MainActor in
            TroveBackgroundScheduler.shared.setUserInteracting(interacting)
        }
    }

    var thermalStateDisplayLabel: String {
        switch thermalState {
        case .nominal: return "正常 (Nominal)"
        case .fair: return "温热 (Fair)"
        case .serious: return "高热 (Serious)"
        case .critical: return "过热 (Critical)"
        @unknown default: return "未知"
        }
    }

    private func syncSharedPolicyState() {
        let th = thermalState
        let lp = isLowPowerMode
        let inter = isUserInteracting
        let pauseTh = autoPauseOnThermalPressure
        let thLP = throttleDuringLowPower
        let thInter = throttleDuringInteraction

        policyBox.lock.withLock {
            policyBox.thermalRaw = th.rawValue
            policyBox.lowPower = lp
            policyBox.interacting = inter
            policyBox.autoPauseThermal = pauseTh
            policyBox.throttleLowPower = thLP
            policyBox.throttleInteraction = thInter
        }

        let nextLevel: ThermalThrottleLevel
        if pauseTh && (th == .serious || th == .critical) {
            nextLevel = .paused
        } else if th == .fair || (thLP && lp) || (thInter && inter) {
            nextLevel = .elevated
        } else {
            nextLevel = .normal
        }
        if throttleLevel != nextLevel {
            throttleLevel = nextLevel
            updateRunningTasksStateForThrottle(nextLevel)
        }
    }

    private func updateRunningTasksStateForThrottle(_ level: ThermalThrottleLevel) {
        guard !activeTasks.isEmpty else { return }
        for i in activeTasks.indices {
            guard activeTasks[i].kind.isComputeThrottledKind else { continue }
            guard activeTasks[i].state != .pausedUser else { continue }
            switch level {
            case .paused:
                if activeTasks[i].state == .running || activeTasks[i].state == .pausedInteraction || activeTasks[i].state == .pausedLowPower {
                    activeTasks[i].state = .pausedThermal
                }
            case .elevated:
                if activeTasks[i].state == .running || activeTasks[i].state == .pausedThermal {
                    activeTasks[i].state = isUserInteracting ? .pausedInteraction : (isLowPowerMode ? .pausedLowPower : .running)
                }
            case .normal:
                if activeTasks[i].state == .pausedThermal || activeTasks[i].state == .pausedInteraction || activeTasks[i].state == .pausedLowPower {
                    activeTasks[i].state = .running
                }
            }
        }
    }

    // MARK: - Lock-Free Worker Queries (Callable Off-MainActor)

    nonisolated func currentThrottleLevel() -> ThermalThrottleLevel {
        policyBox.lock.withLock {
            let th = ProcessInfo.ThermalState(rawValue: policyBox.thermalRaw) ?? .nominal
            if policyBox.autoPauseThermal && (th == .serious || th == .critical) {
                return .paused
            }
            if th == .fair
                || (policyBox.throttleLowPower && policyBox.lowPower)
                || (policyBox.throttleInteraction && policyBox.interacting)
            {
                return .elevated
            }
            return .normal
        }
    }

    nonisolated func isPausedForThermal() -> Bool {
        currentThrottleLevel() == .paused
    }

    /// Returns the architecture-aware base concurrency before dynamic thermal/interaction throttling.
    /// - On Apple Silicon (`arm64`): preserves caller's `base` unchanged.
    /// - On Intel (`x86_64`): caps compute-heavy CoreML/Vision concurrency conservatively
    ///   (`<= 2`, and `<= max(1, cores / 2)`) so Intel MacBooks don't immediately hit `.serious` thermal throttling.
    nonisolated static func architectureCappedBaseConcurrency(
        base: Int,
        kind: BackgroundTaskKind,
        activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        let clampedBase = max(1, base)
        guard kind.isComputeThrottledKind else {
            return clampedBase
        }
        #if arch(x86_64)
        let cores = max(1, activeProcessorCount)
        let halfCoreCap = max(1, cores / 2)
        let intelKindCap: Int
        switch kind {
        case .semanticIndex, .faceScan, .ocr, .featurePrint, .smartCulling, .audioTranscribe, .vlmEnrichment, .silentIncremental:
            // CoreML / Vision / Speech compute on Intel (no ANE): cap to 1 on <= 4-thread Macs, 2 otherwise.
            intelKindCap = cores <= 4 ? 1 : 2
        case .l0Bake:
            // Pure CPU tile rasterization / BC7 encoding scales safely up to half logical cores (max 4).
            intelKindCap = min(4, halfCoreCap)
        default:
            intelKindCap = halfCoreCap
        }
        return min(clampedBase, halfCoreCap, intelKindCap)
        #else
        return clampedBase
        #endif
    }

    /// Returns the dynamic concurrency cap given the current thermal, power, and interaction states.
    /// Returns `0` when workers should pause cooperatively due to `.serious`/`.critical` thermal pressure.
    nonisolated func recommendedConcurrency(base: Int, kind: BackgroundTaskKind) -> Int {
        let clampedBase = Self.architectureCappedBaseConcurrency(base: base, kind: kind)
        if !kind.isComputeThrottledKind {
            return clampedBase
        }
        return policyBox.lock.withLock {
            let th = ProcessInfo.ThermalState(rawValue: policyBox.thermalRaw) ?? .nominal
            if policyBox.autoPauseThermal && (th == .serious || th == .critical) {
                return 0
            }
            if policyBox.throttleInteraction && policyBox.interacting {
                return 1
            }
            if policyBox.throttleLowPower && policyBox.lowPower {
                return 1
            }
            if th == .fair {
                return max(1, clampedBase / 2)
            }
            return clampedBase
        }
    }

    /// Unified thermal- and interaction-aware concurrent batch runner shared across OCR, FeaturePrint,
    /// FaceRecognition, SmartCulling, and SemanticSearch pipelines.
    nonisolated func runAdaptiveBatch<Item: Sendable, Result: Sendable>(
        items: [Item],
        baseConcurrency: Int,
        kind: BackgroundTaskKind,
        work: @escaping @Sendable (Item) async -> Result,
        onResult: (Item, Result) async -> Void
    ) async {
        guard !items.isEmpty else { return }
        var cursor = 0
        var inFlight = 0

        await withTaskGroup(of: (Item, Result?).self) { group in
            func pumpQueue() async {
                while cursor < items.count && !Task.isCancelled {
                    let cap = self.recommendedConcurrency(base: baseConcurrency, kind: kind)
                    if cap == 0 {
                        if inFlight > 0 { return }
                        do {
                            try await self.waitForComputeSlot(kind: kind)
                        } catch {
                            return
                        }
                        continue
                    }
                    guard inFlight < cap else { return }
                    let item = items[cursor]
                    cursor += 1
                    inFlight += 1
                    group.addTask { [self] in
                        guard !Task.isCancelled else { return (item, nil) }
                        do {
                            try await self.waitForComputeSlot(kind: kind)
                        } catch {
                            return (item, nil)
                        }
                        guard !Task.isCancelled else { return (item, nil) }
                        return (item, await work(item))
                    }
                }
            }

            await pumpQueue()

            while let (item, maybeResult) = await group.next() {
                inFlight = max(0, inFlight - 1)
                if Task.isCancelled { break }
                if let result = maybeResult {
                    await onResult(item, result)
                }
                await pumpQueue()
            }
        }
    }

    /// Cooperative pacing gate for background loops: pauses while `.serious`/`.critical`,
    /// yields gently during 120Hz scrolling or Low Power Mode to preserve UI smoothness.
    nonisolated func waitForComputeSlot(kind: BackgroundTaskKind) async throws {
        try Task.checkCancellation()
        if !kind.isComputeThrottledKind { return }

        while true {
            try Task.checkCancellation()
            let (pausedThermal, interacting, lowPower, fair) = policyBox.lock.withLock { () -> (Bool, Bool, Bool, Bool) in
                let th = ProcessInfo.ThermalState(rawValue: policyBox.thermalRaw) ?? .nominal
                return (
                    policyBox.autoPauseThermal && (th == .serious || th == .critical),
                    policyBox.throttleInteraction && policyBox.interacting,
                    policyBox.throttleLowPower && policyBox.lowPower,
                    th == .fair
                )
            }
            if pausedThermal {
                try await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            if interacting {
                try await Task.sleep(nanoseconds: 140_000_000)
                continue
            }
            if lowPower {
                try await Task.sleep(nanoseconds: 65_000_000)
                return
            }
            if fair {
                try await Task.sleep(nanoseconds: 25_000_000)
                return
            }
            return
        }
    }

    // MARK: - Unified Activity Task Queue

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: nil,
            onCancel: onCancel,
            onPause: nil,
            onResume: nil
        )
    }

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onOpenUI: (@MainActor () -> Void)?,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: onOpenUI,
            onCancel: onCancel,
            onPause: nil,
            onResume: nil
        )
    }

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onOpenUI: (@MainActor () -> Void)? = nil,
        onPause: @escaping @MainActor () -> Void,
        onResume: @escaping @MainActor () -> Void,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: onOpenUI,
            onCancel: onCancel,
            onPause: onPause,
            onResume: onResume
        )
    }

    private func registerTaskImpl(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String,
        total: Int,
        canCancel: Bool,
        onOpenUI: (@MainActor () -> Void)?,
        onCancel: (@MainActor () -> Void)?,
        onPause: (@MainActor () -> Void)?,
        onResume: (@MainActor () -> Void)?
    ) {
        let initialState: BackgroundTaskState = {
            if !kind.isComputeThrottledKind { return .running }
            switch throttleLevel {
            case .paused: return .pausedThermal
            case .elevated: return isUserInteracting ? .pausedInteraction : (isLowPowerMode ? .pausedLowPower : .running)
            case .normal: return .running
            }
        }()

        let task = ActivityTask(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            progress: total > 0 ? 0.0 : nil,
            processed: 0,
            total: total,
            state: initialState,
            startedAt: Date().timeIntervalSince1970,
            canCancel: canCancel && onCancel != nil,
            canPause: onPause != nil && onResume != nil,
            canOpenUI: onOpenUI != nil
        )
        if let idx = activeTasks.firstIndex(where: { $0.id == id }) {
            activeTasks[idx] = task
        } else {
            activeTasks.append(task)
        }
        if let onOpenUI {
            openUIHandlers[id] = onOpenUI
        } else {
            openUIHandlers.removeValue(forKey: id)
        }
        if let onCancel {
            cancelHandlers[id] = onCancel
        } else {
            cancelHandlers.removeValue(forKey: id)
        }
        if let onPause {
            pauseHandlers[id] = onPause
        } else {
            pauseHandlers.removeValue(forKey: id)
        }
        if let onResume {
            resumeHandlers[id] = onResume
        } else {
            resumeHandlers.removeValue(forKey: id)
        }
        syncProcessActivityAssertion()
    }

    func updateTask(
        id: String,
        title: String? = nil,
        detail: String? = nil,
        processed: Int? = nil,
        total: Int? = nil,
        progress: Double? = nil,
        state: BackgroundTaskState? = nil
    ) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        if let title { activeTasks[idx].title = title }
        if let detail { activeTasks[idx].detail = detail }
        if let processed { activeTasks[idx].processed = processed }
        if let total { activeTasks[idx].total = total }
        if let progress {
            activeTasks[idx].progress = min(1.0, max(0.0, progress))
        } else if activeTasks[idx].total > 0 {
            activeTasks[idx].progress = min(1.0, max(0.0, Double(activeTasks[idx].processed) / Double(activeTasks[idx].total)))
        }
        if let state {
            activeTasks[idx].state = state
        }
    }

    func openTaskUI(id: String) {
        openUIHandlers[id]?()
    }

    func pauseTask(id: String) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        activeTasks[idx].state = .pausedUser
        pauseHandlers[id]?()
    }

    func resumeTask(id: String) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        let kind = activeTasks[idx].kind
        activeTasks[idx].state = {
            if !kind.isComputeThrottledKind { return .running }
            switch throttleLevel {
            case .paused: return .pausedThermal
            case .elevated: return isUserInteracting ? .pausedInteraction : (isLowPowerMode ? .pausedLowPower : .running)
            case .normal: return .running
            }
        }()
        resumeHandlers[id]?()
    }

    func togglePauseTask(id: String) {
        guard let task = activeTasks.first(where: { $0.id == id }) else { return }
        if task.state == .pausedUser {
            resumeTask(id: id)
        } else {
            pauseTask(id: id)
        }
    }

    func finishTask(id: String) {
        cancelHandlers.removeValue(forKey: id)
        pauseHandlers.removeValue(forKey: id)
        resumeHandlers.removeValue(forKey: id)
        openUIHandlers.removeValue(forKey: id)
        activeTasks.removeAll { $0.id == id }
        syncProcessActivityAssertion()
    }

    func cancelTask(id: String) {
        let handler = cancelHandlers.removeValue(forKey: id)
        pauseHandlers.removeValue(forKey: id)
        resumeHandlers.removeValue(forKey: id)
        openUIHandlers.removeValue(forKey: id)
        activeTasks.removeAll { $0.id == id }
        syncProcessActivityAssertion()
        handler?()
    }

    func cancelAllAITasks() {
        let aiIds = activeTasks.filter { $0.kind.isAITask && $0.canCancel }.map(\.id)
        for id in aiIds {
            cancelTask(id: id)
        }
    }

    func cancelAllTasks() {
        let handlers = Array(cancelHandlers.values)
        cancelHandlers.removeAll()
        pauseHandlers.removeAll()
        resumeHandlers.removeAll()
        openUIHandlers.removeAll()
        activeTasks.removeAll()
        syncProcessActivityAssertion()
        for h in handlers {
            h()
        }
    }

    // MARK: - Post-Ingest Incremental Auto-Enqueue Hook (Import / Watch / Collect)

    private func fallbackSessionQueue(for appState: AppState) -> BackgroundAIQueue {
        // Prune released AppState sessions before lookup.
        fallbackSessionQueues = fallbackSessionQueues.filter { $0.value.appState != nil }
        let key = ObjectIdentifier(appState)
        if let existing = fallbackSessionQueues[key] {
            return existing.queue
        }
        let created = BackgroundAIQueue(scheduler: self)
        fallbackSessionQueues[key] = WeakFallbackQueueEntry(appState: appState, queue: created)
        return created
    }

    func releaseFallbackQueue(for appState: AppState) {
        let key = ObjectIdentifier(appState)
        if let entry = fallbackSessionQueues.removeValue(forKey: key) {
            entry.queue.cancelAll()
        }
    }

    /// Preferred O(k) post-ingest incremental dispatch when the exact newly landed `itemIds` are known.
    /// Routes directly into the session's `BackgroundAIQueue` (avoiding full-library 500k scans),
    /// while preserving thermal governance, Safe Mode gating, and foreground batch mutex.
    func enqueuePostIngestWork(
        appState: AppState,
        itemIds: [String],
        queue: BackgroundAIQueue? = nil,
        reason: String = "ingest"
    ) {
        guard autoEnqueueAfterIngest else { return }
        guard !appState.isSafeModeActive else { return }
        guard let lib = appState.libHandle else { return }
        guard throttleLevel != .paused else { return }

        let cleanedIds = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if !cleanedIds.isEmpty {
            let targetQueue = queue ?? resolveSessionQueue?(appState) ?? fallbackSessionQueue(for: appState)
            targetQueue.enqueue(itemIds: cleanedIds, appState: appState)
            _ = reason
            return
        }

        // Legacy fallback when caller did not provide concrete `itemIds`:
        // Never launch full-library scans on large libraries (> 5,000 items) or during Live UI / E2E tests.
        guard appState.shouldPersistUserPreferences, lib.itemCount <= 5_000 else { return }

        postIngestDebounceTask?.cancel()
        postIngestDebounceTask = Task { @MainActor [weak self, weak appState] in
            // Debounce rapid watch/import batches (2.5s) so bulk imports coalesce cleanly.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, let appState,
                  let curLib = appState.libHandle, curLib === lib
            else { return }
            guard self.autoEnqueueAfterIngest,
                  !appState.isSafeModeActive,
                  self.throttleLevel != .paused
            else { return }

            // Strictly mutex against foreground batch jobs to prevent compute contention.
            let foregroundBusy = appState.semanticEngine.isBuilding
                || appState.faceEngine.isScanning
                || appState.vision.isIndexingOCR
                || SmartCullingEngine.shared.isAnalyzing
            guard !foregroundBusy else { return }

            if self.autoEnqueueSemantic, appState.aiModels.isSemanticReady {
                appState.semanticEngine.buildIndex(
                    appState: appState,
                    packId: appState.aiModels.activeSemanticPackId,
                    forceRebuild: false
                )
            }

            if self.autoEnqueueOCR {
                appState.vision.runOCR(appState: appState, allLibrary: true)
            }

            if self.autoEnqueueSmartCulling {
                SmartCullingEngine.shared.analyzeLibrary(appState: appState, allLibrary: true)
            }
            _ = reason
        }
    }

    /// Backward-compatible post-ingest hook preserved for callers without concrete `itemIds`.
    func enqueuePostIngestWork(appState: AppState, reason: String = "ingest") {
        enqueuePostIngestWork(appState: appState, itemIds: [], queue: nil, reason: reason)
    }
}
