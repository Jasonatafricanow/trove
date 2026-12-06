import Combine
import Foundation

/// Detached on-device speech transcription & acoustic tagging coordinator.
///
/// Decouples Apple `Speech` (`requiresOnDeviceRecognition = true`) and `SoundAnalysis` jobs from
/// `VideoTranscriptDrawerView` and `AudioStudioStageView` lifecycles so closing Lightbox, switching
/// assets, or hiding the window never cancels an in-flight transcription.
@MainActor
final class MediaTranscriptionManager: ObservableObject {
    static let shared = MediaTranscriptionManager()

    struct CompletedOutcome: Equatable, Sendable {
        let assetKey: String
        let audioPath: String
        let segments: [TranscriptSegment]
        let soundTags: [String]
        let status: AudioTranscriptionStatus
        let localeIdentifier: String
        let updatedAt: TimeInterval
    }

    @Published private(set) var activeAssetKeys: Set<String> = []
    @Published private(set) var lastOutcomesByKey: [String: CompletedOutcome] = [:]
    @Published private(set) var isBatchTranscribing: Bool = false
    @Published private(set) var batchProcessedCount: Int = 0
    @Published private(set) var batchTotalCount: Int = 0
    @Published private(set) var batchPendingCount: Int = 0
    @Published private(set) var batchCurrentTitle: String = ""

    private var tasksByKey: [String: Task<Void, Never>] = [:]
    private var batchTask: Task<Void, Never>?
    private var batchGeneration: UInt64 = 0
    private var outcomeOrder: [String] = []
    private static let maxCachedOutcomes = 64

    var hasActiveTranscriptions: Bool {
        !activeAssetKeys.isEmpty || isBatchTranscribing
    }

    func isTranscribing(assetKey: String) -> Bool {
        activeAssetKeys.contains(assetKey)
    }

    func latestOutcome(for assetKey: String) -> CompletedOutcome? {
        lastOutcomesByKey[assetKey]
    }

    /// Starts (or joins) an on-device transcription job for `assetKey`.
    /// Runs independently of any SwiftUI view lifecycle and registers with `TroveBackgroundScheduler`.
    func startTranscription(
        assetKey: String,
        audioPath: String,
        displayTitle: String,
        aiPrivacy: Int,
        folderAllowed: Bool,
        locale: Locale,
        includeSoundTags: Bool,
        libraryKey: String? = nil,
        appState: AppState? = nil,
        onCompleted: (@MainActor (CompletedOutcome) -> Void)? = nil
    ) {
        let key = assetKey.isEmpty ? audioPath : assetKey
        guard !key.isEmpty, !audioPath.isEmpty else { return }
        guard !activeAssetKeys.contains(key) else { return }

        let targetAppState = appState ?? WorkspaceWindowManager.shared.activeAppState
        let resolvedLibraryKey: String? = {
            if let explicit = libraryKey?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            let libPath = targetAppState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !libPath.isEmpty else { return nil }
            return TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))
        }()

        let taskId = "ai.audio.transcribe.\(key)"
        let cleanTitle = displayTitle.isEmpty
            ? URL(fileURLWithPath: audioPath).lastPathComponent
            : displayTitle

        activeAssetKeys.insert(key)
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .audioTranscribe,
            title: TroveL10n.t("task.audio_transcribe", fallback: "端侧语音转写"),
            detail: cleanTitle,
            total: 0,
            canCancel: true
        ) { [weak self] in
            self?.cancelTranscription(assetKey: key)
        }

        tasksByKey[key] = Task { @MainActor [weak self, weak targetAppState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                self?.activeAssetKeys.remove(key)
                self?.tasksByKey.removeValue(forKey: key)
            }

            let status: AudioTranscriptionStatus
            let tags: [String]

            if includeSoundTags {
                async let statusFuture = AudioIntelligence.transcribeOnDeviceDetailed(
                    audioPath: audioPath,
                    aiPrivacy: aiPrivacy,
                    folderAllowed: folderAllowed,
                    locale: locale
                )
                async let tagsFuture = AudioIntelligence.classifyAudioIfAllowed(
                    audioPath: audioPath,
                    aiPrivacy: aiPrivacy,
                    folderAllowed: folderAllowed
                )
                (status, tags) = await (statusFuture, tagsFuture)
            } else {
                status = await AudioIntelligence.transcribeOnDeviceDetailed(
                    audioPath: audioPath,
                    aiPrivacy: aiPrivacy,
                    folderAllowed: folderAllowed,
                    locale: locale
                )
                tags = []
            }

            guard !Task.isCancelled else { return }

            let segs = status.segments
            if !segs.isEmpty || !tags.isEmpty {
                await Task.detached(priority: .utility) {
                    AudioIntelligence.saveCachedAnalysis(
                        assetId: key,
                        filePath: audioPath,
                        segments: segs,
                        soundTags: tags,
                        localeIdentifier: locale.identifier,
                        libraryKey: resolvedLibraryKey
                    )
                }.value
            }

            guard !Task.isCancelled, let self else { return }

            // Index time-coded transcript segments directly into SQLite `asset_text_content` + FTS5
            // (`replaceAssetTextChunks`), plus acoustic soundTags into `asset_ai_enrichment` & Shadow Tags.
            let activeApp = targetAppState ?? WorkspaceWindowManager.shared.activeAppState
            if !assetKey.isEmpty, activeApp.itemIndex(forItemId: assetKey) != nil {
                if let lib = activeApp.libHandle, activeApp.libraryKind != .eagleLegacy, lib.isWritable {
                    let existingVLM = LocalVLMHub.shared.record(for: assetKey)
                    await Task.detached(priority: .utility) {
                        Self.persistTranscriptToSQLite(
                            assetId: assetKey,
                            segments: segs,
                            soundTags: tags,
                            localeIdentifier: locale.identifier,
                            existingVLM: existingVLM,
                            lib: lib,
                            isSQLiteLibrary: true
                        )
                    }.value
                }
                if !segs.isEmpty {
                    let mergedText = Self.mergeTranscriptIntoOCR(
                        existingOCR: activeApp.extendedMeta.ocrCache[assetKey],
                        segments: segs
                    )
                    if !mergedText.isEmpty {
                        await activeApp.extendedMeta.mergeOCRBatchAsync(
                            results: [assetKey: mergedText],
                            emptyStamps: [:],
                            lib: activeApp.libHandle
                        )
                    }
                }
                if !tags.isEmpty {
                    _ = activeApp.extendedMeta.addShadowTags(tags, for: assetKey)
                }
            }

            let outcome = CompletedOutcome(
                assetKey: key,
                audioPath: audioPath,
                segments: segs,
                soundTags: tags,
                status: status,
                localeIdentifier: locale.identifier,
                updatedAt: Date().timeIntervalSince1970
            )
            self.recordOutcome(outcome)
            onCompleted?(outcome)

            if !segs.isEmpty {
                activeApp.showToast(
                    TroveL10n.f(
                        "task.audio_transcribe.done",
                        fallback: "端侧语音转写完成：%@（%d 段）",
                        cleanTitle,
                        segs.count
                    ),
                    severity: .success
                )
            } else if !tags.isEmpty {
                activeApp.showToast(
                    TroveL10n.f(
                        "task.audio_transcribe.tags_done",
                        fallback: "声学特征识别完成：%@（%d 个标签）",
                        cleanTitle,
                        tags.count
                    ),
                    severity: .info
                )
            } else if let msg = status.userMessage, !msg.isEmpty {
                activeApp.showToast(msg, severity: .warning)
            }
        }
    }

    private static let transcriptSectionMarker = "\n[语音转写]\n"

    private static func mergeTranscriptIntoOCR(existingOCR: String?, segments: [TranscriptSegment]) -> String {
        let body = segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !body.isEmpty else { return existingOCR ?? "" }
        let base = (existingOCR ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return "[语音转写]\n\(body)"
        }
        if base.hasPrefix("[语音转写]\n") {
            return "[语音转写]\n\(body)"
        }
        if let range = base.range(of: transcriptSectionMarker) {
            let prefix = String(base[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? "[语音转写]\n\(body)" : "\(prefix)\(transcriptSectionMarker)\(body)"
        }
        return "\(base)\(transcriptSectionMarker)\(body)"
    }

    /// Persists time-coded `TranscriptSegment` chunks into SQLite `asset_text_content` (+ FTS5)
    /// via `TroveLibraryHandle.replaceAssetTextChunks`, and merges acoustic `soundTags` into
    /// `asset_ai_enrichment` without overwriting existing VLM captions.
    nonisolated static func persistTranscriptToSQLite(
        assetId: String,
        segments: [TranscriptSegment],
        soundTags: [String],
        localeIdentifier: String,
        existingVLM: VLMEnrichmentRecord?,
        lib: TroveLibraryHandle,
        isSQLiteLibrary: Bool
    ) {
        guard isSQLiteLibrary, lib.isWritable, !assetId.isEmpty else { return }
        if !segments.isEmpty {
            let chunks: [AssetTextChunkInput] = segments.enumerated().compactMap { idx, seg in
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return AssetTextChunkInput(
                    chunkIndex: Int64(idx),
                    tsStartSec: seg.startSec.isFinite ? seg.startSec : nil,
                    tsEndSec: seg.endSec.isFinite ? seg.endSec : nil,
                    text: trimmed
                )
            }
            if !chunks.isEmpty {
                _ = lib.replaceAssetTextChunks(
                    assetId: assetId,
                    sourceKind: .transcript,
                    lang: localeIdentifier.isEmpty ? nil : localeIdentifier,
                    chunks: chunks
                )
            }
        }
        if !soundTags.isEmpty {
            var seen = Set<String>()
            var mergedTags: [String] = []
            for t in ((existingVLM.map(LocalVLMHub.searchableShadowTags(for:)) ?? []) + soundTags) {
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, clean.count <= 32 else { continue }
                if seen.insert(clean.lowercased()).inserted {
                    mergedTags.append(clean)
                }
            }
            let input = AssetAIEnrichmentUpsertInput(
                assetId: assetId,
                caption: existingVLM?.caption,
                style: existingVLM?.style,
                lighting: existingVLM?.lighting,
                mood: existingVLM?.mood,
                shadowTags: mergedTags,
                modelId: existingVLM?.modelName ?? "apple.sound_analysis.v1"
            )
            _ = lib.batchUpsertAIEnrichment([input])
        }
    }

    /// Queues a batch of audio/video items for sequential thermal-aware on-device transcription
    /// and persists every result with time-codes into `asset_text_content` + FTS5.
    func enqueueBatchTranscription(
        itemIndices: [UInt32],
        locale: Locale = .current,
        includeSoundTags: Bool = true,
        skipAlreadyCached: Bool = true,
        appState: AppState
    ) {
        guard !isBatchTranscribing, let lib = appState.libHandle, !itemIndices.isEmpty else { return }
        let libPath = appState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLibraryKey = libPath.isEmpty ? nil : TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))
        let isSQLiteLib = (appState.libraryKind != .eagleLegacy)
        let transcribableExts = AudioIntelligence.transcribableMediaExts

        struct BatchEntry: Sendable {
            let itemId: String
            let itemIdx: UInt32
            let path: String
            let title: String
            let aiPrivacy: Int
            let folderAllowed: Bool
        }

        var entries: [BatchEntry] = []
        var skippedPrivacy = 0
        var seenIds = Set<String>()
        for idx in itemIndices {
            guard !appState.isItemHiddenInLockedVault(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true,
                  !brief.id.isEmpty,
                  seenIds.insert(brief.id).inserted
            else { continue }
            let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
            guard transcribableExts.contains(extLower) else { continue }
            guard appState.isAIIndexingAllowed(itemIdx: idx) else {
                skippedPrivacy += 1
                continue
            }
            guard let origPath = lib.originalPath(itemIdx: idx),
                  !origPath.isEmpty,
                  !ICloudPlatformService.isDataless(path: origPath)
            else { continue }
            entries.append(BatchEntry(
                itemId: brief.id,
                itemIdx: idx,
                path: origPath,
                title: brief.name.isEmpty ? URL(fileURLWithPath: origPath).lastPathComponent : brief.name,
                aiPrivacy: 0,
                folderAllowed: true
            ))
        }

        guard !entries.isEmpty else {
            appState.showToast(
                skippedPrivacy > 0
                    ? TroveL10n.t("audio.ai.batch.none_privacy", fallback: "所选音视频受隐私规则保护或无本地文件，未启动批量转写")
                    : TroveL10n.t("audio.ai.batch.none_eligible", fallback: "所选素材中没有可转写的本地音视频文件"),
                severity: .info
            )
            return
        }

        batchGeneration &+= 1
        let gen = batchGeneration
        isBatchTranscribing = true
        batchProcessedCount = 0
        batchTotalCount = entries.count
        batchPendingCount = entries.count
        batchCurrentTitle = entries.first?.title ?? ""

        let taskId = "ai.audio.transcribe.batch"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .audioTranscribe,
            title: TroveL10n.t("task.audio_transcribe.batch", fallback: "批量端侧语音转写"),
            detail: "0 / \(entries.count)",
            total: entries.count,
            canCancel: true
        ) { [weak self] in
            self?.cancelBatchTranscription()
        }

        batchTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if let self, self.batchGeneration == gen {
                    self.isBatchTranscribing = false
                    self.batchPendingCount = 0
                    self.batchCurrentTitle = ""
                    self.batchTask = nil
                }
            }

            var succeeded = 0
            var reusedCached = 0
            var firstFatalMessage: String? = nil

            for (offset, entry) in entries.enumerated() {
                guard !Task.isCancelled, let self, self.batchGeneration == gen else { break }
                guard let appState, appState.libHandle === lib else { break }
                self.batchCurrentTitle = entry.title
                self.batchPendingCount = max(0, entries.count - offset)
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: "\(offset + 1) / \(entries.count) · \(entry.title)",
                    processed: offset,
                    total: entries.count
                )

                if skipAlreadyCached,
                   let cached = await Task.detached(priority: .utility, operation: {
                       AudioIntelligence.loadCachedAnalysis(
                           assetId: entry.itemId,
                           filePath: entry.path,
                           libraryKey: resolvedLibraryKey
                       )
                   }).value,
                   (!cached.segments.isEmpty || !cached.soundTags.isEmpty)
                {
                    if isSQLiteLib && lib.isWritable {
                        let existingVLM = LocalVLMHub.shared.record(for: entry.itemId)
                        await Task.detached(priority: .utility) {
                            Self.persistTranscriptToSQLite(
                                assetId: entry.itemId,
                                segments: cached.segments,
                                soundTags: cached.soundTags,
                                localeIdentifier: cached.localeIdentifier,
                                existingVLM: existingVLM,
                                lib: lib,
                                isSQLiteLibrary: true
                            )
                        }.value
                    }
                    reusedCached += 1
                    self.batchProcessedCount = offset + 1
                    continue
                }

                let status: AudioTranscriptionStatus
                let tags: [String]
                if includeSoundTags {
                    async let sFut = AudioIntelligence.transcribeOnDeviceDetailed(
                        audioPath: entry.path,
                        aiPrivacy: entry.aiPrivacy,
                        folderAllowed: entry.folderAllowed,
                        locale: locale
                    )
                    async let tFut = AudioIntelligence.classifyAudioIfAllowed(
                        audioPath: entry.path,
                        aiPrivacy: entry.aiPrivacy,
                        folderAllowed: entry.folderAllowed
                    )
                    (status, tags) = await (sFut, tFut)
                } else {
                    status = await AudioIntelligence.transcribeOnDeviceDetailed(
                        audioPath: entry.path,
                        aiPrivacy: entry.aiPrivacy,
                        folderAllowed: entry.folderAllowed,
                        locale: locale
                    )
                    tags = []
                }

                guard !Task.isCancelled, self.batchGeneration == gen, appState.libHandle === lib else { break }

                if case .permissionDenied = status {
                    firstFatalMessage = status.userMessage
                    break
                }
                if case .offlineModelUnavailable = status {
                    firstFatalMessage = status.userMessage
                    break
                }

                let segs = status.segments
                if !segs.isEmpty || !tags.isEmpty {
                    await Task.detached(priority: .utility) {
                        AudioIntelligence.saveCachedAnalysis(
                            assetId: entry.itemId,
                            filePath: entry.path,
                            segments: segs,
                            soundTags: tags,
                            localeIdentifier: locale.identifier,
                            libraryKey: resolvedLibraryKey
                        )
                    }.value

                    if isSQLiteLib && lib.isWritable {
                        let existingVLM = LocalVLMHub.shared.record(for: entry.itemId)
                        await Task.detached(priority: .utility) {
                            Self.persistTranscriptToSQLite(
                                assetId: entry.itemId,
                                segments: segs,
                                soundTags: tags,
                                localeIdentifier: locale.identifier,
                                existingVLM: existingVLM,
                                lib: lib,
                                isSQLiteLibrary: true
                            )
                        }.value
                    }

                    if !segs.isEmpty {
                        let mergedText = Self.mergeTranscriptIntoOCR(
                            existingOCR: appState.extendedMeta.ocrCache[entry.itemId],
                            segments: segs
                        )
                        if !mergedText.isEmpty {
                            await appState.extendedMeta.mergeOCRBatchAsync(
                                results: [entry.itemId: mergedText],
                                emptyStamps: [:],
                                lib: lib
                            )
                        }
                    }
                    if !tags.isEmpty {
                        _ = appState.extendedMeta.addShadowTags(tags, for: entry.itemId)
                    }
                    succeeded += 1
                }

                self.recordOutcome(CompletedOutcome(
                    assetKey: entry.itemId,
                    audioPath: entry.path,
                    segments: segs,
                    soundTags: tags,
                    status: status,
                    localeIdentifier: locale.identifier,
                    updatedAt: Date().timeIntervalSince1970
                ))
                self.batchProcessedCount = offset + 1
            }

            guard let self, self.batchGeneration == gen, let appState, appState.libHandle === lib else { return }
            if let fatal = firstFatalMessage {
                appState.showToast(fatal, severity: .warning)
            } else if Task.isCancelled {
                appState.showToast(
                    TroveL10n.f("audio.ai.batch.paused", fallback: "已暂停批量转写（已完成 %lld 项）", succeeded + reusedCached),
                    severity: .info
                )
            } else {
                appState.showToast(
                    TroveL10n.f(
                        "audio.ai.batch.done",
                        fallback: "批量语音转写完成：新增 %lld 项，复用缓存 %lld 项（时间码已写入全文索引）",
                        succeeded,
                        reusedCached
                    ),
                    severity: .success
                )
            }
        }
    }

    func cancelBatchTranscription() {
        batchGeneration &+= 1
        batchTask?.cancel()
        batchTask = nil
        isBatchTranscribing = false
        batchPendingCount = 0
        batchCurrentTitle = ""
        TroveBackgroundScheduler.shared.finishTask(id: "ai.audio.transcribe.batch")
    }

    func cancelTranscription(assetKey: String) {
        guard !assetKey.isEmpty else { return }
        tasksByKey.removeValue(forKey: assetKey)?.cancel()
        activeAssetKeys.remove(assetKey)
        TroveBackgroundScheduler.shared.finishTask(id: "ai.audio.transcribe.\(assetKey)")
    }

    func cancelAll() {
        cancelBatchTranscription()
        let keys = Array(tasksByKey.keys)
        for key in keys {
            cancelTranscription(assetKey: key)
        }
    }

    private func recordOutcome(_ outcome: CompletedOutcome) {
        lastOutcomesByKey[outcome.assetKey] = outcome
        outcomeOrder.removeAll { $0 == outcome.assetKey }
        outcomeOrder.append(outcome.assetKey)
        if outcomeOrder.count > Self.maxCachedOutcomes {
            let overflow = outcomeOrder.count - Self.maxCachedOutcomes
            for oldKey in outcomeOrder.prefix(overflow) {
                lastOutcomesByKey.removeValue(forKey: oldKey)
            }
            outcomeOrder.removeFirst(overflow)
        }
    }
}
