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

    private var tasksByKey: [String: Task<Void, Never>] = [:]
    private var outcomeOrder: [String] = []
    private static let maxCachedOutcomes = 64

    var hasActiveTranscriptions: Bool {
        !activeAssetKeys.isEmpty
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

            // Index transcribed speech into Rust FTS5 / OCR overlay & acoustic soundTags into Shadow Tags so speech is searchable.
            let activeApp = targetAppState ?? WorkspaceWindowManager.shared.activeAppState
            if !assetKey.isEmpty, activeApp.itemIndex(forItemId: assetKey) != nil {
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

    func cancelTranscription(assetKey: String) {
        guard !assetKey.isEmpty else { return }
        tasksByKey.removeValue(forKey: assetKey)?.cancel()
        activeAssetKeys.remove(assetKey)
        TroveBackgroundScheduler.shared.finishTask(id: "ai.audio.transcribe.\(assetKey)")
    }

    func cancelAll() {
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
