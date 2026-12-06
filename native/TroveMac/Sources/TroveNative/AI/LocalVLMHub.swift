import AppKit
import Combine
import CoreGraphics
import Foundation

enum LocalVLMBackend: String, CaseIterable, Identifiable, Codable, Sendable {
    case ollama
    case lmStudio
    case mlxVLM

    var id: String { rawValue }

    static let recommendedBackends: [LocalVLMBackend] = [
        .ollama,
        .lmStudio,
        .mlxVLM,
    ]

    var isRecommended: Bool { true }

    var label: String {
        switch self {
        case .ollama: return "Ollama（推荐 · 本机 127.0.0.1:11434）"
        case .lmStudio: return "LM Studio（OpenAI 兼容 · 127.0.0.1:1234）"
        case .mlxVLM: return "mlx-vlm（OpenAI 兼容 · 127.0.0.1:8080）"
        }
    }

    var shortLabel: String {
        switch self {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .mlxVLM: return "mlx-vlm"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .ollama: return "http://127.0.0.1:11434"
        case .lmStudio: return "http://127.0.0.1:1234"
        case .mlxVLM: return "http://127.0.0.1:8080"
        }
    }

    var defaultLoopbackPort: Int? {
        switch self {
        case .ollama: return 11434
        case .lmStudio: return 1234
        case .mlxVLM: return 8080
        }
    }

    var usesLoopbackHTTP: Bool { true }

    /// Returns `true` when `raw` matches any built-in loopback backend's default base URL
    /// (`127.0.0.1`, `localhost`, or `[::1]` on ports `11434`, `1234`, or `8080`).
    nonisolated static func isDefaultLoopbackURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "http",
              comps.user == nil,
              comps.password == nil,
              (comps.path.isEmpty || comps.path == "/"),
              comps.query == nil,
              let host = comps.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let port = comps.port
        else { return false }
        let defaultPorts = Set(allCases.compactMap(\.defaultLoopbackPort))
        return defaultPorts.contains(port)
    }
}

struct LocalVLMServerProbe: Identifiable, Equatable, Sendable {
    var id: String { "\(backend.rawValue)|\(baseURL)" }
    let backend: LocalVLMBackend
    let baseURL: String
    let isReachable: Bool
    let models: [String]
    let detail: String
}

/// Non-polluting structured VLM enrichment record stored separately from user manual tags/annotations.
struct VLMEnrichmentRecord: Codable, Hashable, Sendable {
    let itemId: String
    let caption: String
    let style: String
    let lighting: String
    let mood: String
    let shadowTags: [String]
    let backend: String
    let modelName: String
    let updatedAt: TimeInterval
}

private struct VLMEnrichmentCacheDoc: Codable, Sendable {
    var version: Int = 1
    var records: [String: VLMEnrichmentRecord]
    var updatedAt: TimeInterval
}

/// Zero-dependency Local VLM Hub focused on real local multimodal servers over strictly loopback HTTP
/// (`127.0.0.1` / `localhost` / `::1` ONLY): Ollama (primary) and OpenAI-compatible vision servers
/// (LM Studio / `mlx-vlm`). Never sends user imagery to external networks and never fabricates visual descriptions.
@MainActor
final class LocalVLMHub: ObservableObject {
    static let shared = LocalVLMHub()

    @Published var backend: LocalVLMBackend {
        didSet {
            UserDefaults.standard.set(backend.rawValue, forKey: Self.keyBackend)
            let trimmed = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || LocalVLMBackend.isDefaultLoopbackURL(trimmed) {
                if customEndpoint != backend.defaultBaseURL {
                    customEndpoint = backend.defaultBaseURL
                }
            }
            if backend != oldValue {
                if let discovered = discoveredServers.first(where: { $0.backend == backend && $0.isReachable }) {
                    availableModels = discovered.models
                    if selectedModelName.isEmpty || !discovered.models.contains(selectedModelName),
                       let preferred = Self.choosePreferredVisionModel(from: discovered.models)
                    {
                        selectedModelName = preferred
                    }
                } else {
                    availableModels = []
                }
            }
        }
    }

    @Published var customEndpoint: String {
        didSet { UserDefaults.standard.set(customEndpoint, forKey: Self.keyEndpoint) }
    }

    @Published var selectedModelName: String {
        didSet { UserDefaults.standard.set(selectedModelName, forKey: Self.keyModel) }
    }

    @Published var writeShadowTagsOnEnrich: Bool {
        didSet { UserDefaults.standard.set(writeShadowTagsOnEnrich, forKey: Self.keyWriteShadowTags) }
    }

    @Published private(set) var recordsByItemId: [String: VLMEnrichmentRecord] = [:]
    @Published private(set) var discoveredServers: [LocalVLMServerProbe] = []
    @Published private(set) var availableModels: [String] = []
    @Published private(set) var isProbing: Bool = false
    @Published private(set) var isEnriching: Bool = false
    @Published private(set) var enrichProgress: Double = 0.0
    @Published private(set) var enrichProcessed: Int = 0
    @Published private(set) var enrichTotal: Int = 0
    @Published private(set) var lastStatusMessage: String? = nil

    private static let keyBackend = "trove.ai.vlm.backend"
    private static let keyEndpoint = "trove.ai.vlm.endpoint"
    private static let keyModel = "trove.ai.vlm.model"
    private static let keyWriteShadowTags = "trove.ai.vlm.writeShadowTags"

    private var loadedLibraryPath: String = ""
    private var cacheFileURL: URL?
    private var enrichTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    var enrichedCount: Int { recordsByItemId.count }

    var effectiveEndpoint: String {
        let trimmed = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? backend.defaultBaseURL : trimmed
    }

    init() {
        let ud = UserDefaults.standard
        let savedRaw = ud.string(forKey: Self.keyBackend) ?? ""
        let savedBackend: LocalVLMBackend
        let migratedFromLegacy: Bool
        if let parsed = LocalVLMBackend(rawValue: savedRaw) {
            savedBackend = parsed
            migratedFromLegacy = false
        } else {
            // Migrate any legacy/deprecated preference (e.g. `fastVLMCoreML` / `appleFoundationModels`) to `.ollama`.
            savedBackend = .ollama
            migratedFromLegacy = !savedRaw.isEmpty
            if migratedFromLegacy {
                ud.set(savedBackend.rawValue, forKey: Self.keyBackend)
            }
        }
        self.backend = savedBackend

        let savedEndpoint = ud.string(forKey: Self.keyEndpoint)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if savedEndpoint.isEmpty || (migratedFromLegacy && !Self.isStrictlyLoopbackURL(savedEndpoint)) {
            self.customEndpoint = savedBackend.defaultBaseURL
            if migratedFromLegacy {
                ud.set(savedBackend.defaultBaseURL, forKey: Self.keyEndpoint)
            }
        } else {
            self.customEndpoint = savedEndpoint
        }
        self.selectedModelName = ud.string(forKey: Self.keyModel) ?? ""
        self.writeShadowTagsOnEnrich = ud.object(forKey: Self.keyWriteShadowTags) as? Bool ?? true
    }

    /// Applies a probed server selection, choosing the best available vision model instead of blindly picking index 0.
    func applyDiscoveredServer(_ probe: LocalVLMServerProbe) {
        backend = probe.backend
        customEndpoint = probe.baseURL
        availableModels = probe.models
        if let best = Self.choosePreferredVisionModel(from: probe.models) {
            selectedModelName = best
        }
    }

    // MARK: - Strict Loopback Security Guard (Zero Cloud Data Exfiltration)

    /// Enforces strictly local loopback HTTP addresses (`127.0.0.1`, `localhost`, `::1`).
    /// Unconditionally blocks all remote, LAN, or non-HTTP URLs so user imagery never leaves the Mac.
    nonisolated static func isStrictlyLoopbackURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host?.lowercased()
        else { return false }
        let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        guard allowedHosts.contains(host) else { return false }
        if let port = comps.port, !(1...65535).contains(port) {
            return false
        }
        return true
    }

    // MARK: - Per-Library Cache Lifecycle (STATE_DIR/vlm/<library_key>)

    nonisolated static func cacheDirectory(for libraryURL: URL) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        return TrovePaths.ensureDirectory(
            TrovePaths.stateRoot()
                .appendingPathComponent("vlm", isDirectory: true)
                .appendingPathComponent(key, isDirectory: true)
        )
    }

    func ensureLoaded(for libraryPath: String) {
        let clean = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean == loadedLibraryPath && (clean.isEmpty || cacheFileURL != nil) {
            return
        }
        loadForLibrary(clean.isEmpty ? nil : URL(fileURLWithPath: clean))
    }

    func loadForLibrary(_ libraryURL: URL?) {
        generation &+= 1
        enrichTask?.cancel()
        enrichTask = nil
        isEnriching = false
        enrichProgress = 0
        enrichProcessed = 0
        enrichTotal = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.vlm.enrich")

        guard let libraryURL else {
            loadedLibraryPath = ""
            cacheFileURL = nil
            recordsByItemId = [:]
            return
        }

        loadedLibraryPath = libraryURL.path
        let fileURL = Self.cacheDirectory(for: libraryURL).appendingPathComponent("enrichment_v1.json")
        cacheFileURL = fileURL
        let gen = generation

        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> VLMEnrichmentCacheDoc? in
                guard let data = try? Data(contentsOf: fileURL) else { return nil }
                return try? JSONDecoder().decode(VLMEnrichmentCacheDoc.self, from: data)
            }.value
            guard let self, self.generation == gen, self.cacheFileURL == fileURL else { return }
            self.recordsByItemId = loaded?.records ?? [:]
        }
    }

    func record(for itemId: String) -> VLMEnrichmentRecord? {
        recordsByItemId[itemId]
    }

    /// Searches cached VLM records (`caption`, `style`, `lighting`, `mood`, `shadowTags`) for `rawQuery`.
    /// Returns matched `itemId`s ordered by relevance so VLM enrichment directly improves library search.
    func matchingItemIds(forQuery rawQuery: String, allowedIds: Set<String>? = nil) -> [String] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !recordsByItemId.isEmpty else { return [] }

        let terms = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }

        var scored: [(id: String, score: Int, updatedAt: TimeInterval)] = []
        scored.reserveCapacity(min(recordsByItemId.count, 128))

        for (iid, rec) in recordsByItemId {
            if let allowedIds, !allowedIds.contains(iid) { continue }
            let capLow = rec.caption.lowercased()
            let styleLow = rec.style.lowercased()
            let lightLow = rec.lighting.lowercased()
            let moodLow = rec.mood.lowercased()
            let tagsLow = rec.shadowTags.map { $0.lowercased() }
            let combined = "\(capLow) \(styleLow) \(lightLow) \(moodLow) \(tagsLow.joined(separator: " "))"

            guard terms.allSatisfy({ combined.contains($0) }) else { continue }
            var pts = 0
            if capLow.contains(trimmed) { pts += 12 }
            for term in terms {
                if tagsLow.contains(where: { $0 == term }) {
                    pts += 10
                } else if tagsLow.contains(where: { $0.contains(term) }) {
                    pts += 6
                }
                if capLow.contains(term) { pts += 5 }
                if styleLow.contains(term) || lightLow.contains(term) || moodLow.contains(term) {
                    pts += 4
                }
            }
            scored.append((iid, pts, rec.updatedAt))
        }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.updatedAt > b.updatedAt
        }
        return scored.map(\.id)
    }

    /// Returns deduplicated shadow tags + structured attributes (`style`, `lighting`, `mood`)
    /// suitable for persisting into `ExtendedMetadataStore.addShadowTags`.
    nonisolated static func searchableShadowTags(for record: VLMEnrichmentRecord) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func appendIfValid(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 32 else { return }
            if seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
        }
        for t in record.shadowTags { appendIfValid(t) }
        appendIfValid(record.style)
        appendIfValid(record.lighting)
        appendIfValid(record.mood)
        return out
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = cacheFileURL?.deletingLastPathComponent() else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    func clearCache() {
        generation &+= 1
        enrichTask?.cancel()
        enrichTask = nil
        isEnriching = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.vlm.enrich")
        if let fileURL = cacheFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        recordsByItemId = [:]
    }

    func cancelEnrichment() {
        enrichTask?.cancel()
        enrichTask = nil
    }

    // MARK: - Local Server Discovery & Connection Test

    func probeLocalServers() async -> [LocalVLMServerProbe] {
        isProbing = true
        defer { isProbing = false }

        let targets: [(LocalVLMBackend, String)] = [
            (.ollama, LocalVLMBackend.ollama.defaultBaseURL),
            (.lmStudio, LocalVLMBackend.lmStudio.defaultBaseURL),
            (.mlxVLM, LocalVLMBackend.mlxVLM.defaultBaseURL),
        ]

        let results: [LocalVLMServerProbe] = await withTaskGroup(of: LocalVLMServerProbe.self) { group in
            for (bk, urlStr) in targets {
                group.addTask {
                    await Self.probeSingleLoopbackServer(backend: bk, baseURL: urlStr)
                }
            }
            var out: [LocalVLMServerProbe] = []
            for await p in group { out.append(p) }
            let order: [LocalVLMBackend: Int] = [.ollama: 0, .lmStudio: 1, .mlxVLM: 2]
            return out.sorted { (order[$0.backend] ?? 9) < (order[$1.backend] ?? 9) }
        }

        discoveredServers = results
        if let activeHit = results.first(where: { $0.backend == backend && $0.isReachable }) {
            availableModels = activeHit.models
            if selectedModelName.isEmpty || !activeHit.models.contains(selectedModelName),
               let preferred = Self.choosePreferredVisionModel(from: activeHit.models)
            {
                selectedModelName = preferred
            }
            lastStatusMessage = "已连接 \(activeHit.backend.shortLabel)：发现 \(activeHit.models.count) 个本地模型"
        } else if let anyHit = results.first(where: \.isReachable) {
            lastStatusMessage = "探测到本机 \(anyHit.backend.shortLabel) 在线（\(anyHit.models.count) 个模型），点击下方标签可一键切换"
        } else {
            lastStatusMessage = "未探测到运行中的本机 Ollama / LM Studio / mlx-vlm 服务（请先启动 Ollama 并拉取视觉模型，如 ollama pull qwen2.5vl）"
        }
        return results
    }

    func testCurrentConfiguration() async -> (ok: Bool, message: String) {
        let ep = effectiveEndpoint
        guard Self.isStrictlyLoopbackURL(ep) else {
            let msg = "安全拦截：仅允许本机 loopback 地址（http://127.0.0.1 / localhost），禁止外部网络地址"
            lastStatusMessage = msg
            return (false, msg)
        }
        isProbing = true
        let probe = await Self.probeSingleLoopbackServer(backend: backend, baseURL: ep)
        isProbing = false
        if probe.isReachable {
            availableModels = probe.models
            if selectedModelName.isEmpty || !probe.models.contains(selectedModelName),
               let best = Self.choosePreferredVisionModel(from: probe.models)
            {
                selectedModelName = best
            }
            let msg = probe.models.isEmpty
                ? "服务在线，但尚未拉取任何本地模型（可执行 ollama pull qwen2.5vl）"
                : "连接成功（\(probe.models.count) 个本地模型，当前：\(selectedModelName.isEmpty ? probe.models[0] : selectedModelName)）"
            lastStatusMessage = msg
            return (!probe.models.isEmpty, msg)
        } else {
            lastStatusMessage = probe.detail
            return (false, probe.detail)
        }
    }

    nonisolated private static func probeSingleLoopbackServer(backend: LocalVLMBackend, baseURL: String) async -> LocalVLMServerProbe {
        guard isStrictlyLoopbackURL(baseURL) else {
            return LocalVLMServerProbe(backend: backend, baseURL: baseURL, isReachable: false, models: [], detail: "非本机回环地址已拦截")
        }
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpointPath = (backend == .ollama) ? "/api/tags" : "/v1/models"
        guard let url = URL(string: cleanBase + endpointPath) else {
            return LocalVLMServerProbe(backend: backend, baseURL: cleanBase, isReachable: false, models: [], detail: "URL 格式无效")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.6
        cfg.timeoutIntervalForResource = 2.2
        cfg.connectionProxyDictionary = [:] // Never route loopback traffic through system proxy
        let redirectGuard = LoopbackOnlyRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: redirectGuard, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                return LocalVLMServerProbe(backend: backend, baseURL: cleanBase, isReachable: false, models: [], detail: "HTTP \(code)")
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            var names: [String] = []
            if let ollamaModels = obj?["models"] as? [[String: Any]] {
                names = ollamaModels.compactMap { $0["name"] as? String }
            } else if let openAIData = obj?["data"] as? [[String: Any]] {
                names = openAIData.compactMap { $0["id"] as? String }
            }
            return LocalVLMServerProbe(
                backend: backend,
                baseURL: cleanBase,
                isReachable: true,
                models: names,
                detail: "在线 · \(names.count) 个模型"
            )
        } catch {
            return LocalVLMServerProbe(
                backend: backend,
                baseURL: cleanBase,
                isReachable: false,
                models: [],
                detail: "未运行或无法连接 (\(cleanBase))"
            )
        }
    }

    /// Selects the most likely multimodal vision model from `models`, prioritizing known vision families
    /// and avoiding embedding-only models (such as `nomic-embed-text` / `bge-*`).
    nonisolated static func choosePreferredVisionModel(from models: [String]) -> String? {
        guard !models.isEmpty else { return nil }
        let embeddingExclusions = ["embed", "bge-", "mxbai", "nomic-embed", "minilm", "rerank"]
        let visionHints = [
            "qwen3-vl", "qwen3vl", "qwen2.5-vl", "qwen2.5vl", "qwen2-vl", "qwen2vl",
            "llama3.2-vision", "llama-3.2-vision", "gemma3", "gemma-3",
            "minicpm-v", "minicpm", "llava", "internvl", "moondream", "pixtral",
            "mistral-small3.1", "granite3.2-vision", "vision", "vl",
        ]

        let nonEmbedding = models.filter { m in
            let low = m.lowercased()
            return !embeddingExclusions.contains(where: { low.contains($0) })
        }

        for hint in visionHints {
            if let hit = nonEmbedding.first(where: { $0.lowercased().contains(hint) }) {
                return hit
            }
        }
        return nonEmbedding.first ?? models.first
    }

    // MARK: - Single & Batch Structured Multimodal Understanding

    func enrichItem(itemIdx: UInt32, appState: AppState) async throws -> VLMEnrichmentRecord {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              !brief.id.isEmpty
        else {
            throw NSError(domain: "LocalVLMHub", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到目标素材"])
        }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx) else {
            throw NSError(domain: "LocalVLMHub", code: 2, userInfo: [NSLocalizedDescriptionKey: "该素材受隐私边界保护（禁止 AI 分析）"])
        }
        guard let imgPath = AICoreMLSupport.preferredLocalAssetPath(
            primary: lib.thumbPath(itemIdx: itemIdx),
            fallback: lib.originalPath(itemIdx: itemIdx),
            skipDataless: true
        ) ?? (lib.thumbPath(itemIdx: itemIdx) ?? lib.originalPath(itemIdx: itemIdx)) else {
            throw NSError(domain: "LocalVLMHub", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取素材图像路径"])
        }
        if ICloudPlatformService.isDataless(path: imgPath) {
            let ok = await appState.hydrateItem(id: brief.id)
            guard ok else {
                throw NSError(domain: "LocalVLMHub", code: 4, userInfo: [NSLocalizedDescriptionKey: "该素材仅在 iCloud 云端，无法下载以供 AI 分析"])
            }
        }
        ensureLoaded(for: appState.libraryPath)
        let capturedGen = generation
        let capturedLibPath = appState.libraryPath

        let activeBackend = backend
        let ep = effectiveEndpoint
        let modelName = selectedModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (Self.choosePreferredVisionModel(from: availableModels) ?? "qwen2.5vl")
            : selectedModelName.trimmingCharacters(in: .whitespacesAndNewlines)

        let record = try await Self.callLoopbackOpenAIVision(
            itemId: brief.id,
            imagePath: imgPath,
            backend: activeBackend,
            baseURL: ep,
            modelName: modelName
        )

        guard generation == capturedGen,
              appState.libHandle === lib,
              appState.libraryPath == capturedLibPath
        else {
            throw CancellationError()
        }

        recordsByItemId[brief.id] = record
        persistRecordsAsync()
        if writeShadowTagsOnEnrich {
            let searchableTags = Self.searchableShadowTags(for: record)
            if !searchableTags.isEmpty {
                appState.extendedMeta.addShadowTags(searchableTags, for: brief.id)
            }
        }
        return record
    }

    func enrichItems(itemIndices: [UInt32], appState: AppState) {
        guard !isEnriching, !itemIndices.isEmpty, let lib = appState.libHandle else { return }
        ensureLoaded(for: appState.libraryPath)

        if !Self.isStrictlyLoopbackURL(effectiveEndpoint) {
            appState.showToast("安全拦截：Local VLM 仅允许连接本机 127.0.0.1 服务")
            return
        }

        generation &+= 1
        let gen = generation
        let activeBackend = backend
        let ep = effectiveEndpoint
        let modelName = selectedModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (Self.choosePreferredVisionModel(from: availableModels) ?? "qwen2.5vl")
            : selectedModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let restrictedFolders = appState.restrictedAIFolderIds()
        let writeShadows = writeShadowTagsOnEnrich

        isEnriching = true
        enrichProgress = 0
        enrichProcessed = 0
        enrichTotal = itemIndices.count

        let taskId = "ai.vlm.enrich"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .vlmEnrichment,
            title: "Local VLM 多模态理解",
            detail: "使用 \(activeBackend.shortLabel) (\(modelName)) 分析 \(itemIndices.count) 项…",
            total: itemIndices.count
        ) { [weak self] in
            self?.cancelEnrichment()
        }

        enrichTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            var succeeded = 0
            var skippedPrivacy = 0
            var firstErr: String? = nil

            for (offset, idx) in itemIndices.enumerated() {
                guard !Task.isCancelled, let self, self.generation == gen else { break }
                do {
                    try await scheduler.waitForComputeSlot(kind: .vlmEnrichment)
                } catch {
                    break
                }
                guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedFolders) else {
                    skippedPrivacy += 1
                    continue
                }
                guard let path = AICoreMLSupport.preferredLocalAssetPath(
                    primary: lib.thumbPath(itemIdx: idx),
                    fallback: lib.originalPath(itemIdx: idx)
                ) else { continue }

                do {
                    let rec = try await Self.callLoopbackOpenAIVision(
                        itemId: brief.id,
                        imagePath: path,
                        backend: activeBackend,
                        baseURL: ep,
                        modelName: modelName
                    )
                    guard !Task.isCancelled, self.generation == gen else { break }
                    self.recordsByItemId[brief.id] = rec
                    if writeShadows, let appState, appState.libHandle === lib {
                        let searchableTags = Self.searchableShadowTags(for: rec)
                        if !searchableTags.isEmpty {
                            appState.extendedMeta.addShadowTags(searchableTags, for: brief.id)
                        }
                    }
                    succeeded += 1
                } catch {
                    if firstErr == nil { firstErr = error.localizedDescription }
                }

                let done = offset + 1
                self.enrichProcessed = done
                self.enrichProgress = Double(done) / Double(itemIndices.count)
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: "\(done) / \(itemIndices.count) 项（成功 \(succeeded)）",
                    processed: done,
                    total: itemIndices.count,
                    progress: self.enrichProgress
                )
                if succeeded % 8 == 0 {
                    self.persistRecordsAsync()
                }
            }

            guard let self, self.generation == gen else { return }
            self.isEnriching = false
            self.enrichTask = nil
            self.persistRecordsAsync()

            if let appState, appState.libHandle === lib {
                let privNote = skippedPrivacy > 0 ? "（已跳过隐私 \(skippedPrivacy) 项）" : ""
                if succeeded == 0, let firstErr {
                    appState.showToast("Local VLM 分析未完成：\(firstErr)")
                } else {
                    appState.showToast("Local VLM 多模态理解完成：成功 \(succeeded) / \(itemIndices.count) 项\(privNote)")
                }
            }
        }
    }

    private static let persistQueue = DispatchQueue(label: "com.trove.localvlm.persist", qos: .utility)

    private func persistRecordsAsync() {
        guard let url = cacheFileURL else { return }
        let snap = recordsByItemId
        Self.persistQueue.async {
            let doc = VLMEnrichmentCacheDoc(version: 1, records: snap, updatedAt: Date().timeIntervalSince1970)
            try? AICoreMLSupport.writeAtomicJSON(doc, to: url)
        }
    }

    private final class LoopbackOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let target = request.url?.absoluteString,
                  LocalVLMHub.isStrictlyLoopbackURL(target)
            else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    // MARK: - Loopback OpenAI-Compatible Vision API (`/v1/chat/completions`)

    nonisolated private static func callLoopbackOpenAIVision(
        itemId: String,
        imagePath: String,
        backend: LocalVLMBackend,
        baseURL: String,
        modelName: String
    ) async throws -> VLMEnrichmentRecord {
        guard isStrictlyLoopbackURL(baseURL) else {
            throw NSError(
                domain: "LocalVLMHub",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "安全拦截：拒绝连接非本机地址（\(baseURL)）"]
            )
        }
        guard let jpegB64 = encodeImageJPEGDataURL(path: imagePath, maxSide: 768) else {
            throw NSError(domain: "LocalVLMHub", code: 11, userInfo: [NSLocalizedDescriptionKey: "无法编码本地图片"])
        }

        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(cleanBase)/v1/chat/completions") else {
            throw NSError(domain: "LocalVLMHub", code: 12, userInfo: [NSLocalizedDescriptionKey: "端点 URL 无效"])
        }

        let systemPrompt = """
        You are an offline local visual asset curator for a creative DAM library.
        Return ONLY a compact valid JSON object (no markdown fences) with exact keys:
        {"caption":"1-2 sentence concise Chinese visual description","style":"visual style","lighting":"lighting mood","mood":"atmosphere","shadow_tags":["tag1","tag2","tag3","tag4"]}
        """

        let body: [String: Any] = [
            "model": modelName,
            "temperature": 0.2,
            "max_tokens": 1024,
            "messages": [
                ["role": "system", "content": systemPrompt],
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "请用中文结构化描述这张视觉素材的画面内容、风格、光线、氛围与 4-8 个检索标签。"],
                        ["type": "image_url", "image_url": ["url": jpegB64]],
                    ],
                ],
            ],
        ]

        let payloadData = try JSONSerialization.data(withJSONObject: body)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payloadData

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 90
        cfg.connectionProxyDictionary = [:]
        let redirectGuard = LoopbackOnlyRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: redirectGuard, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let errText = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw NSError(
                domain: "LocalVLMHub",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "本机 VLM 服务返回 HTTP \(code)：\(errText)"]
            )
        }

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else {
            throw NSError(domain: "LocalVLMHub", code: 13, userInfo: [NSLocalizedDescriptionKey: "无法解析 VLM 响应内容"])
        }

        return parseStructuredResponse(
            content,
            itemId: itemId,
            backend: backend.rawValue,
            modelName: modelName
        )
    }

    // MARK: - Helpers

    nonisolated private static func encodeImageJPEGDataURL(path: String, maxSide: Int) -> String? {
        guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: maxSide) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.80]) else { return nil }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    nonisolated private static func stripReasoningBlocks(_ text: String) -> String {
        var result = text
        while let openRange = result.range(of: "<think>", options: .caseInsensitive),
              let closeRange = result.range(of: "</think>", options: .caseInsensitive, range: openRange.upperBound..<result.endIndex)
        {
            result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func parseStructuredResponse(
        _ rawText: String,
        itemId: String,
        backend: String,
        modelName: String
    ) -> VLMEnrichmentRecord {
        let trimmed = stripReasoningBlocks(rawText)
        // Extract first balanced JSON object block if the local model wrapped it in markdown fences.
        let jsonCandidate: String = {
            if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end {
                return String(trimmed[start...end])
            }
            return trimmed
        }()

        if let data = jsonCandidate.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            let caption = ((dict["caption"] as? String) ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
            let style = ((dict["style"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lighting = ((dict["lighting"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mood = ((dict["mood"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTags = (dict["shadow_tags"] as? [String])
                ?? (dict["shadowTags"] as? [String])
                ?? (dict["tags"] as? [String])
                ?? []
            var seen = Set<String>()
            let tags = rawTags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.count <= 32 && seen.insert($0.lowercased()).inserted }
            return VLMEnrichmentRecord(
                itemId: itemId,
                caption: caption,
                style: style,
                lighting: lighting,
                mood: mood,
                shadowTags: Array(tags.prefix(10)),
                backend: backend,
                modelName: modelName,
                updatedAt: Date().timeIntervalSince1970
            )
        }

        return VLMEnrichmentRecord(
            itemId: itemId,
            caption: String(trimmed.prefix(320)),
            style: "",
            lighting: "",
            mood: "",
            shadowTags: [],
            backend: backend,
            modelName: modelName,
            updatedAt: Date().timeIntervalSince1970
        )
    }
}
