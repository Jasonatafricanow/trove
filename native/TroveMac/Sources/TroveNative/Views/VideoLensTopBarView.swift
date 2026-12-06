import SwiftUI

// MARK: - Video Workspace Lens State & Filter Models

enum VideoWallDisplayMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case grid = "grid"
    case filmstrip = "filmstrip"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .grid: return TroveL10n.t("video.lens.mode.grid", fallback: "网格")
        case .filmstrip: return TroveL10n.t("video.lens.mode.filmstrip", fallback: "胶片条带")
        }
    }

    var sfSymbol: String {
        switch self {
        case .grid: return "square.grid.2x2"
        case .filmstrip: return "film"
        }
    }
}

enum VideoAspectRatioFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case landscape16x9 = "16:9"
    case vertical9x16 = "9:16"
    case cinemaWide = "2.39:1"
    case square1x1 = "1:1"
    case classic4x3 = "4:3"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.ratio.all", fallback: "全部")
        case .landscape16x9: return "16:9"
        case .vertical9x16: return "9:16"
        case .cinemaWide: return "2.39:1"
        case .square1x1: return "1:1"
        case .classic4x3: return "4:3"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .landscape16x9: return "ratio:16:9"
        case .vertical9x16: return "ratio:9:16"
        case .cinemaWide: return "ratio:2.39:1"
        case .square1x1: return "ratio:1:1"
        case .classic4x3: return "ratio:4:3"
        }
    }
}

enum VideoDurationFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case micro = "lt5s"
    case short = "5_15s"
    case medium = "15_60s"
    case long = "1_5m"
    case extended = "gt5m"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.duration.all", fallback: "时长")
        case .micro: return "<5s"
        case .short: return "5–15s"
        case .medium: return "15–60s"
        case .long: return "1–5m"
        case .extended: return ">5m"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .micro: return "duration<5s"
        case .short: return "duration:5s..15s"
        case .medium: return "duration:15s..60s"
        case .long: return "duration:60s..300s"
        case .extended: return "duration>=300s"
        }
    }
}

enum VideoFPSFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case cinema24 = "24"
    case pal25 = "25"
    case ntsc30 = "30"
    case smooth50_60 = "50_60"
    case highFrame120Plus = "120+"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.fps.all", fallback: "帧率")
        case .cinema24: return "24 fps"
        case .pal25: return "25 fps"
        case .ntsc30: return "30 fps"
        case .smooth50_60: return "50–60 fps"
        case .highFrame120Plus: return "120+ fps"
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.fps.all", fallback: "帧率")
        case .cinema24: return "24p"
        case .pal25: return "25p"
        case .ntsc30: return "30p"
        case .smooth50_60: return "50–60p"
        case .highFrame120Plus: return "120+"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .cinema24: return "fps:23.5..24.5"
        case .pal25: return "fps:24.5..25.5"
        case .ntsc30: return "fps:29.5..30.5"
        case .smooth50_60: return "fps:49.5..60.5"
        case .highFrame120Plus: return "fps>=119"
        }
    }
}

enum VideoResolutionFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case uhd8k = "8k"
    case uhd4k = "4k"
    case qhd2k = "2k"
    case fhd1080p = "1080p"
    case hd720OrLess = "le720p"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.res.all", fallback: "分辨率")
        case .uhd8k: return "8K"
        case .uhd4k: return "4K"
        case .qhd2k: return "2K"
        case .fhd1080p: return "1080p"
        case .hd720OrLess: return "≤720p"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .uhd8k: return "res:8k"
        case .uhd4k: return "res:4k"
        case .qhd2k: return "res:2k"
        case .fhd1080p: return "res:1080p"
        case .hd720OrLess: return "h<=720"
        }
    }
}

enum VideoCodecFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case prores = "prores"
    case hevc = "hevc"
    case h264 = "h264"
    case av1 = "av1"
    case vp9 = "vp9"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.codec.all", fallback: "全部编码")
        case .prores: return "ProRes"
        case .hevc: return "HEVC / H.265"
        case .h264: return "H.264 / AVC"
        case .av1: return "AV1"
        case .vp9: return "VP9 / WebM"
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return ""
        case .prores: return "ProRes"
        case .hevc: return "HEVC"
        case .h264: return "H.264"
        case .av1: return "AV1"
        case .vp9: return "VP9"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .prores: return "codec:prores"
        case .hevc: return "codec:hevc"
        case .h264: return "codec:h264"
        case .av1: return "codec:av1"
        case .vp9: return "codec:vp9"
        }
    }
}

enum VideoAudioPresenceFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case withAudio = "with_audio"
    case silent = "silent"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.audio.all", fallback: "全部音轨")
        case .withAudio: return TroveL10n.t("video.lens.tech.has_audio", fallback: "有声")
        case .silent: return TroveL10n.t("video.lens.tech.silent", fallback: "静音")
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .withAudio: return "hasaudio:true"
        case .silent: return "silent:true"
        }
    }
}

enum VideoWatchStatusFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case unwatched = "unwatched"
    case watched = "watched"
    case frequent = "frequent"
    case stale30d = "stale30d"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.watch.all", fallback: "全部观看状态")
        case .unwatched: return TroveL10n.t("video.lens.watch.unwatched", fallback: "未观看")
        case .watched: return TroveL10n.t("video.lens.watch.watched", fallback: "已观看")
        case .frequent: return TroveL10n.t("video.lens.watch.frequent", fallback: "常看 (≥3 次)")
        case .stale30d: return TroveL10n.t("video.lens.watch.stale30d", fallback: "30 天未看")
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return ""
        case .unwatched: return TroveL10n.t("video.lens.watch.unwatched", fallback: "未观看")
        case .watched: return TroveL10n.t("video.lens.watch.watched", fallback: "已观看")
        case .frequent: return TroveL10n.t("video.lens.watch.frequent_short", fallback: "常看")
        case .stale30d: return TroveL10n.t("video.lens.watch.stale30d", fallback: "30 天未看")
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .unwatched: return "unwatched:true"
        case .watched: return "watched:true"
        case .frequent: return "playcount>=3"
        case .stale30d: return "lastviewed>=30"
        }
    }
}

/// Observable Video Workspace Lens state shared by `VideoLensTopBarView`, `AppState`, and `MetalWallHostView`.
/// Strictly uses `ObservableObject` + `@Published` (zero `@Observable` macro per AGENTS.md).
@MainActor
final class VideoLensState: ObservableObject {
    @Published var displayMode: VideoWallDisplayMode = .grid {
        didSet {
            guard displayMode != oldValue else { return }
            if shouldPersistPreferences {
                UserDefaults.standard.set(displayMode.rawValue, forKey: Self.displayModeKey)
            }
            onDisplayModeChanged?()
        }
    }
    @Published var hoverAudioEnabled: Bool = false {
        didSet {
            guard hoverAudioEnabled != oldValue else { return }
            if shouldPersistPreferences {
                UserDefaults.standard.set(hoverAudioEnabled, forKey: Self.hoverAudioKey)
            }
            onHoverAudioChanged?()
        }
    }

    @Published var aspectRatio: VideoAspectRatioFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != aspectRatio) } }
    @Published var duration: VideoDurationFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != duration) } }
    @Published var fps: VideoFPSFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != fps) } }
    @Published var resolution: VideoResolutionFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != resolution) } }
    @Published var codec: VideoCodecFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != codec) } }
    @Published var audioPresence: VideoAudioPresenceFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != audioPresence) } }
    @Published var watchStatus: VideoWatchStatusFilter = .all { didSet { notifyFilterChangedIfNeeded(oldValue != watchStatus) } }

    @Published var requireHDR: Bool = false { didSet { notifyFilterChangedIfNeeded(oldValue != requireHDR) } }
    @Published var requireLog: Bool = false { didSet { notifyFilterChangedIfNeeded(oldValue != requireLog) } }
    @Published var requireAlpha: Bool = false { didSet { notifyFilterChangedIfNeeded(oldValue != requireAlpha) } }
    @Published var requireBookmarks: Bool = false { didSet { notifyFilterChangedIfNeeded(oldValue != requireBookmarks) } }
    @Published var requireTranscript: Bool = false { didSet { notifyFilterChangedIfNeeded(oldValue != requireTranscript) } }

    var shouldPersistPreferences: Bool = true
    var onFiltersChanged: (() -> Void)?
    var onDisplayModeChanged: (() -> Void)?
    var onHoverAudioChanged: (() -> Void)?

    private var suppressFilterNotification: Bool = false
    private static let displayModeKey = "trove.v09.videoLens.displayMode"
    private static let hoverAudioKey = "trove.v09.videoLens.hoverAudioEnabled"

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.displayModeKey),
           let saved = VideoWallDisplayMode(rawValue: raw) {
            self.displayMode = saved
        }
        if UserDefaults.standard.object(forKey: Self.hoverAudioKey) != nil {
            self.hoverAudioEnabled = UserDefaults.standard.bool(forKey: Self.hoverAudioKey)
        }
    }

    var activeTechFilterCount: Int {
        var c = 0
        if requireHDR { c += 1 }
        if requireLog { c += 1 }
        if requireAlpha { c += 1 }
        if audioPresence != .all { c += 1 }
        if watchStatus != .all { c += 1 }
        if requireBookmarks { c += 1 }
        if requireTranscript { c += 1 }
        if codec != .all { c += 1 }
        return c
    }

    var isAnyFilterActive: Bool {
        aspectRatio != .all
            || duration != .all
            || fps != .all
            || resolution != .all
            || activeTechFilterCount > 0
    }

    /// Emits canonical Rust query DSL tokens consumed by `trove-core/src/query.rs`.
    func buildQueryFilterTokens() -> [String] {
        var tokens: [String] = []
        if let t = aspectRatio.queryToken { tokens.append(t) }
        if let t = duration.queryToken { tokens.append(t) }
        if let t = fps.queryToken { tokens.append(t) }
        if let t = resolution.queryToken { tokens.append(t) }
        if let t = codec.queryToken { tokens.append(t) }
        if let t = audioPresence.queryToken { tokens.append(t) }
        if let t = watchStatus.queryToken { tokens.append(t) }
        if requireHDR { tokens.append("has:hdr") }
        if requireLog { tokens.append("has:log") }
        if requireAlpha { tokens.append("has:alpha") }
        if requireBookmarks { tokens.append("has:bookmarks") }
        if requireTranscript { tokens.append("has:transcript") }
        return tokens
    }

    func buildQueryFilterString() -> String {
        buildQueryFilterTokens().joined(separator: " ")
    }

    func resetFilters() {
        guard isAnyFilterActive else { return }
        suppressFilterNotification = true
        aspectRatio = .all
        duration = .all
        fps = .all
        resolution = .all
        codec = .all
        audioPresence = .all
        watchStatus = .all
        requireHDR = false
        requireLog = false
        requireAlpha = false
        requireBookmarks = false
        requireTranscript = false
        suppressFilterNotification = false
        onFiltersChanged?()
    }

    private func notifyFilterChangedIfNeeded(_ changed: Bool) {
        guard changed, !suppressFilterNotification else { return }
        onFiltersChanged?()
    }
}

// MARK: - Video Lens Layer-2 Liquid Glass Top Bar

/// Contextual Layer-2 floating Liquid Glass control bar for the Video Workspace Lens.
/// Fits strictly inside Trove's 2-layer floating chrome budget matching `FontLensTopBarView` & `LUTLensTopBarView`.
struct VideoLensTopBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoLens: VideoLensState
    @ObservedObject var lensState: WorkspaceLensState
    var maxWidth: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var compactLayout: Bool { maxWidth < 960 }
    private var ultraCompactLayout: Bool { maxWidth < 720 }

    private var inactiveChipFill: Color {
        reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.controlSurfaceFill
    }

    private var activeChipFill: Color {
        reduceTransparency ? Color.accentColor.opacity(0.24) : TroveGlassTokens.rowSelectedFill
    }

    private var chipBorderColor: Color {
        reduceTransparency ? Color(nsColor: .separatorColor) : Color.clear
    }

    var body: some View {
        HStack(spacing: compactLayout ? 5 : 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: compactLayout ? 5 : 7) {
                    // Left: Aspect ratio quick pills (or compact menu on narrow viewports)
                    if ultraCompactLayout {
                        aspectRatioMenu
                    } else {
                        aspectRatioPills
                    }

                    capsuleDivider

                    // Middle: Technical faceted dropdown menus (Duration · FPS · Resolution · Tech)
                    durationMenu
                    fpsMenu
                    resolutionMenu
                    techMultiMenu

                    if videoLens.isAnyFilterActive {
                        resetFiltersButton
                    }

                    capsuleDivider

                    // Right: Collector Shuffle & Highlight Reel + Display Mode + Hover-Audio
                    shuffleVideoButton
                    highlightReelButton

                    capsuleDivider

                    displayModeSegmentedControl

                    hoverAudioToggleButton
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            capsuleDivider

            returnToMixedWallButton
                .fixedSize()
        }
        .padding(.horizontal, compactLayout ? 8 : 11)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: min(maxWidth, 1180))
        .background {
            if reduceTransparency {
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1.0)
                    )
            }
        }
        .troveGlassCapsule(interactive: !reduceTransparency)
        .onAppear {
            videoLens.shouldPersistPreferences = appState.shouldPersistUserPreferences
        }
    }

    private var capsuleDivider: some View {
        Divider()
            .frame(height: 16)
    }

    // MARK: - Aspect Ratio Pills

    private var aspectRatioPills: some View {
        HStack(spacing: 2) {
            ForEach(VideoAspectRatioFilter.allCases) { ratio in
                let isActive = videoLens.aspectRatio == ratio
                Button {
                    videoLens.aspectRatio = ratio
                } label: {
                    Text(ratio.label)
                        .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                        .monospacedDigit()
                        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.84))
                        .padding(.horizontal, compactLayout ? 6 : 7)
                        .frame(height: 22)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isActive ? activeChipFill : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var aspectRatioMenu: some View {
        Menu {
            ForEach(VideoAspectRatioFilter.allCases) { ratio in
                Button {
                    videoLens.aspectRatio = ratio
                } label: {
                    if videoLens.aspectRatio == ratio {
                        Label(ratio.label, systemImage: "checkmark")
                    } else {
                        Text(ratio.label)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "aspectratio",
                title: videoLens.aspectRatio == .all
                    ? TroveL10n.t("video.lens.ratio.menu", fallback: "画幅")
                    : videoLens.aspectRatio.label,
                isActive: videoLens.aspectRatio != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Duration, FPS, Resolution Menus

    private var durationMenu: some View {
        Menu {
            ForEach(VideoDurationFilter.allCases) { item in
                Button {
                    videoLens.duration = item
                } label: {
                    if videoLens.duration == item {
                        Label(
                            item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label,
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "clock",
                title: videoLens.duration.label,
                isActive: videoLens.duration != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var fpsMenu: some View {
        Menu {
            ForEach(VideoFPSFilter.allCases) { item in
                Button {
                    videoLens.fps = item
                } label: {
                    let txt = item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label
                    if videoLens.fps == item {
                        Label(txt, systemImage: "checkmark")
                    } else {
                        Text(txt)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "speedometer",
                title: videoLens.fps.compactLabel,
                isActive: videoLens.fps != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var resolutionMenu: some View {
        Menu {
            ForEach(VideoResolutionFilter.allCases) { item in
                Button {
                    videoLens.resolution = item
                } label: {
                    let txt = item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label
                    if videoLens.resolution == item {
                        Label(txt, systemImage: "checkmark")
                    } else {
                        Text(txt)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "4k.tv",
                title: videoLens.resolution.label,
                isActive: videoLens.resolution != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Technical Spec Multi-Toggle Menu

    private var techMultiMenu: some View {
        let count = videoLens.activeTechFilterCount
        let title: String = {
            if count == 0 {
                return TroveL10n.t("video.lens.tech.title", fallback: "规格")
            }
            if count == 1 {
                if videoLens.requireHDR { return "HDR" }
                if videoLens.requireLog { return "Log" }
                if videoLens.requireAlpha { return "Alpha" }
                if videoLens.audioPresence != .all { return videoLens.audioPresence.label }
                if videoLens.watchStatus != .all { return videoLens.watchStatus.compactLabel }
                if videoLens.requireBookmarks { return TroveL10n.t("video.lens.tech.has_markers", fallback: "含标记") }
                if videoLens.requireTranscript { return TroveL10n.t("video.lens.tech.has_subtitles", fallback: "含字幕") }
                if videoLens.codec != .all { return videoLens.codec.compactLabel }
            }
            return TroveL10n.f("video.lens.tech.count", fallback: "规格 +%d", count)
        }()

        return Menu {
            Section(TroveL10n.t("video.lens.tech.section.watch", fallback: "观看足迹")) {
                ForEach(VideoWatchStatusFilter.allCases) { item in
                    techToggleItem(
                        title: item.label,
                        isOn: videoLens.watchStatus == item
                    ) {
                        videoLens.watchStatus = (videoLens.watchStatus == item && item != .all) ? .all : item
                    }
                }
            }

            Section(TroveL10n.t("video.lens.tech.section.color_alpha", fallback: "色彩与通道")) {
                techToggleItem(
                    title: "HDR",
                    isOn: videoLens.requireHDR
                ) { videoLens.requireHDR.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.log", fallback: "Log 灰度素材"),
                    isOn: videoLens.requireLog
                ) { videoLens.requireLog.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.alpha", fallback: "Alpha 透明通道"),
                    isOn: videoLens.requireAlpha
                ) { videoLens.requireAlpha.toggle() }
            }

            Section(TroveL10n.t("video.lens.tech.section.audio", fallback: "音轨状态")) {
                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_audio", fallback: "有声"),
                    isOn: videoLens.audioPresence == .withAudio
                ) {
                    videoLens.audioPresence = (videoLens.audioPresence == .withAudio) ? .all : .withAudio
                }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.silent", fallback: "静音"),
                    isOn: videoLens.audioPresence == .silent
                ) {
                    videoLens.audioPresence = (videoLens.audioPresence == .silent) ? .all : .silent
                }
            }

            Section(TroveL10n.t("video.lens.tech.section.annotations", fallback: "标记与字幕")) {
                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_markers", fallback: "含标记"),
                    isOn: videoLens.requireBookmarks
                ) { videoLens.requireBookmarks.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_subtitles", fallback: "含字幕"),
                    isOn: videoLens.requireTranscript
                ) { videoLens.requireTranscript.toggle() }
            }

            Section(TroveL10n.t("video.lens.tech.section.codec", fallback: "视频编码")) {
                ForEach(VideoCodecFilter.allCases) { item in
                    techToggleItem(
                        title: item.label,
                        isOn: videoLens.codec == item
                    ) { videoLens.codec = item }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "slider.horizontal.3",
                title: title,
                isActive: count > 0
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private func techToggleItem(title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if isOn {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func filterMenuLabel(icon: String, title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .monospacedDigit()
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .opacity(0.65)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? activeChipFill : inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var resetFiltersButton: some View {
        Button {
            videoLens.resetFilters()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                if !compactLayout {
                    Text(TroveL10n.t("video.lens.reset_filters", fallback: "重置"))
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("video.lens.reset_filters.help", fallback: "清除全部视频筛选条件"))
    }

    // MARK: - Collector Discovery Controls (Shuffle & Highlight Reel)

    private var shuffleVideoButton: some View {
        let isActive = appState.videoShuffleSeed != nil
        return HStack(spacing: 3) {
            Button {
                appState.toggleOrRerollVideoShuffle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !compactLayout {
                        Text(TroveL10n.t("video.lens.shuffle", fallback: "随机漫游"))
                            .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.84))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            if isActive {
                Button {
                    appState.clearVideoShuffle()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.lens.shuffle.clear_help", fallback: "退出随机漫游并恢复排序"))
                .accessibilityLabel(TroveL10n.t("video.lens.shuffle.clear", fallback: "退出随机漫游"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? activeChipFill : inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .contextMenu {
            Button {
                appState.toggleOrRerollVideoShuffle()
            } label: {
                Label(TroveL10n.t("video.lens.shuffle.reroll", fallback: "重新随机洗牌"), systemImage: "shuffle")
            }
            if isActive {
                Button {
                    appState.clearVideoShuffle()
                } label: {
                    Label(TroveL10n.t("video.lens.shuffle.clear", fallback: "退出随机漫游"), systemImage: "arrow.uturn.backward")
                }
            }
        }
        .help(
            isActive
                ? TroveL10n.t("video.lens.shuffle.active_help", fallback: "随机漫游已开启（再次点击换一批顺序，点 × 或右键退出）")
                : TroveL10n.t("video.lens.shuffle.help", fallback: "以随机顺序漫游当前筛选范围内的视频")
        )
        .accessibilityLabel(TroveL10n.t("video.lens.shuffle", fallback: "随机漫游"))
    }

    private var highlightReelButton: some View {
        Button {
            appState.startHighlightReelForCurrentScope()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "play.square.stack")
                    .font(.system(size: 10.5, weight: .semibold))
                if !compactLayout {
                    Text(TroveL10n.t("video.lens.highlight_reel", fallback: "高光连播"))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(Color.primary.opacity(0.86))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                Capsule(style: .continuous)
                    .fill(inactiveChipFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(chipBorderColor, lineWidth: 0.6)
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("video.lens.highlight_reel.help", fallback: "连续播放当前范围内已标记的视频高光片段"))
        .accessibilityLabel(TroveL10n.t("video.lens.highlight_reel", fallback: "高光连播"))
    }

    // MARK: - Display Mode (Grid vs Filmstrip) & Hover Audio

    private var displayModeSegmentedControl: some View {
        HStack(spacing: 2) {
            ForEach(VideoWallDisplayMode.allCases) { mode in
                let isActive = videoLens.displayMode == mode
                Button {
                    videoLens.displayMode = mode
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode.sfSymbol)
                            .font(.system(size: 10.5, weight: .semibold))
                        if !compactLayout || isActive {
                            Text(mode.label)
                                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.82))
                    .padding(.horizontal, compactLayout ? 6 : 8)
                    .frame(height: 22)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isActive ? activeChipFill : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .help(mode == .filmstrip
                      ? TroveL10n.t("video.lens.mode.filmstrip.help", fallback: "切换为 5 帧横向胶片接触表视图")
                      : TroveL10n.t("video.lens.mode.grid.help", fallback: "切换为自适应视频网格视图"))
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var hoverAudioToggleButton: some View {
        Button {
            videoLens.hoverAudioEnabled.toggle()
        } label: {
            Image(systemName: videoLens.hoverAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(videoLens.hoverAudioEnabled ? Color.accentColor : Color.secondary)
                .frame(width: 26, height: 24)
                .background(
                    Capsule(style: .continuous)
                        .fill(videoLens.hoverAudioEnabled ? activeChipFill : inactiveChipFill)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(chipBorderColor, lineWidth: 0.6)
                        .allowsHitTesting(false)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(videoLens.hoverAudioEnabled ? "关闭悬停原声试听" : "开启悬停原声试听")
        .help(
            videoLens.hoverAudioEnabled
                ? TroveL10n.t("video.lens.hover_audio.on_help", fallback: "已开启悬停原声试听（点击关闭；关闭时仍可按住 ⌥ 临时试听）")
                : TroveL10n.t("video.lens.hover_audio.off_help", fallback: "悬停预览静音（点击开启原声，或悬停时按住 ⌥ 临时试听）")
        )
    }

    private var returnToMixedWallButton: some View {
        Button {
            appState.setWorkspaceLens(.mixedWall)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 11, weight: .medium))
                if !compactLayout {
                    Text(TroveL10n.t("lens.back_to_mixed", fallback: "混排"))
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("lens.back_to_mixed.help", fallback: "切换回通用混排墙"))
    }
}
