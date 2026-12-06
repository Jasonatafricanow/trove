import AppKit
import CoreText
import Foundation
import ImageIO
import ModelIO
import PDFKit
import SceneKit
import SceneKit.ModelIO
import SwiftUI

// MARK: - 1. Streaming Animated Image Player (GIF / APNG / WebP / AVIF / HEICS)

@MainActor
final class LightboxAnimatedController: ObservableObject {
    @Published var currentFrameImage: NSImage? = nil
    @Published var currentFrameDuration: TimeInterval = 0.10
    @Published var totalFrameCount: Int = 0
    @Published var pixelSize: CGSize = CGSize(width: 512, height: 512)
    @Published var isSubsampled: Bool = false
    @Published var currentFrameIndex: Int = 0
    @Published var isPlaying: Bool = true
    @Published var playbackSpeed: Double = 1.0
    @Published var isLoading: Bool = false
    @Published var loadError: String? = nil

    private var currentPath: String? = nil
    private var decoder: StreamingAnimatedImageDecoder? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var playbackTask: Task<Void, Never>? = nil

    /// Current decoded frame wrapped for backward compatibility.
    var currentFrame: AnimatedImageFrame? {
        guard let img = currentFrameImage else { return nil }
        return AnimatedImageFrame(image: img, duration: currentFrameDuration)
    }

    func load(path: String) {
        if currentPath == path, decoder != nil {
            if isPlaying && playbackTask == nil {
                startPlaybackLoop()
            }
            return
        }
        teardown()
        currentPath = path
        if ICloudPlatformService.isDataless(path: path) {
            isLoading = false
            loadError = "原文件尚未下载到本地（iCloud 云端占位）"
            return
        }
        isLoading = true
        loadError = nil

        // Open streaming 4-frame ring-buffer decoder (< 15 ms first frame, strictly < 12 MiB RAM).
        loadTask = Task.detached(priority: .userInitiated) {
            let dec = StreamingAnimatedImageDecoder(
                path: path,
                maxPixelSize: 2048,
                maxRingMemoryBytes: 12 * 1024 * 1024,
                ringCapacity: 4
            )
            let firstImg = dec?.nsImage(at: 0)
            let firstDur = dec?.frameDuration(at: 0) ?? 0.10
            guard !Task.isCancelled else {
                dec?.invalidate()
                return
            }
            await MainActor.run { [weak self] in
                guard let self, self.currentPath == path else {
                    dec?.invalidate()
                    return
                }
                self.isLoading = false
                if let dec, let firstImg, dec.frameCount > 0 {
                    self.decoder = dec
                    self.totalFrameCount = dec.frameCount
                    self.pixelSize = dec.pixelSize
                    self.isSubsampled = dec.isSubsampled
                    self.currentFrameIndex = 0
                    self.currentFrameImage = firstImg
                    self.currentFrameDuration = firstDur
                    self.isPlaying = true
                    self.startPlaybackLoop()
                } else {
                    dec?.invalidate()
                    self.loadError = "无法解码该动图序列"
                }
            }
        }
    }

    func togglePlayPause() {
        guard totalFrameCount > 1 else { return }
        isPlaying.toggle()
        if isPlaying {
            startPlaybackLoop()
        } else {
            playbackTask?.cancel()
            playbackTask = nil
        }
    }

    func stepFrame(_ delta: Int) {
        guard let dec = decoder, dec.frameCount > 0 else { return }
        isPlaying = false
        playbackTask?.cancel()
        playbackTask = nil
        let count = dec.frameCount
        let target = ((currentFrameIndex + delta) % count + count) % count
        presentFrame(at: target, using: dec)
    }

    func seek(toFrame index: Int) {
        guard let dec = decoder, dec.frameCount > 0 else { return }
        let clamped = max(0, min(dec.frameCount - 1, index))
        presentFrame(at: clamped, using: dec)
        if isPlaying {
            startPlaybackLoop()
        }
    }

    func copyCurrentFrameToPasteboard() -> Bool {
        guard let img = currentFrameImage else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([img])
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        playbackTask?.cancel()
        playbackTask = nil
        decoder?.invalidate()
        decoder = nil
        currentPath = nil
        currentFrameImage = nil
        currentFrameDuration = 0.10
        totalFrameCount = 0
        pixelSize = CGSize(width: 512, height: 512)
        isSubsampled = false
        currentFrameIndex = 0
        isPlaying = false
        playbackSpeed = 1.0
        isLoading = false
        loadError = nil
    }

    private func presentFrame(at idx: Int, using dec: StreamingAnimatedImageDecoder) {
        currentFrameIndex = idx
        currentFrameDuration = dec.frameDuration(at: idx)
        if let img = dec.nsImage(at: idx) {
            currentFrameImage = img
        }
    }

    private func startPlaybackLoop() {
        playbackTask?.cancel()
        guard isPlaying, let dec = decoder, dec.frameCount > 1 else { return }
        playbackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying, let activeDec = self.decoder, activeDec.frameCount > 1 else {
                    break
                }
                let speed = max(0.1, self.playbackSpeed)
                let delay = max(0.012, min(10.0, activeDec.frameDuration(at: self.currentFrameIndex) / speed))
                let ns = UInt64((delay * 1_000_000_000.0).rounded())
                try? await Task.sleep(nanoseconds: ns)
                if Task.isCancelled { break }
                guard self.isPlaying, let liveDec = self.decoder, liveDec.frameCount > 1 else {
                    break
                }
                let nextIdx = (self.currentFrameIndex + 1) % liveDec.frameCount
                // Fetch from ring buffer off-main if a miss occurred (hit path is O(1) dictionary read).
                let nextImg: NSImage? = await Task.detached(priority: .userInitiated) {
                    liveDec.nsImage(at: nextIdx)
                }.value
                if Task.isCancelled { break }
                guard self.isPlaying, self.decoder === liveDec else { break }
                self.currentFrameIndex = nextIdx
                self.currentFrameDuration = liveDec.frameDuration(at: nextIdx)
                if let nextImg {
                    self.currentFrameImage = nextImg
                }
            }
        }
    }
}

struct LightboxAnimatedImageView: View {
    let path: String
    @ObservedObject var controller: LightboxAnimatedController
    @Binding var zoomScale: CGFloat
    @Binding var baseZoomScale: CGFloat
    @Binding var panOffset: CGSize
    @Binding var dragStartOffset: CGSize
    @Binding var isOneToOneMode: Bool
    let rotationDegrees: Double
    let showCheckerboard: Bool
    let backingScaleFactor: CGFloat
    let onViewportMetricsChanged: (CGSize, CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var copiedFrameFeedback: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let pixelSize = controller.pixelSize
                let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
                    imagePixelSize: pixelSize,
                    viewportSize: geo.size,
                    backingScaleFactor: backingScaleFactor,
                    rotationDegrees: rotationDegrees
                )
                let minZoom = min(0.25, max(0.1, metrics.oneToOneZoomScale * 0.5))
                let maxZoom = max(10.0, metrics.oneToOneZoomScale * 4.0)

                ZStack {
                    if let frameImg = controller.currentFrameImage {
                        let drawW = max(1, metrics.unrotatedFittedPointSize.width * zoomScale)
                        let drawH = max(1, metrics.unrotatedFittedPointSize.height * zoomScale)
                        let visW = max(1, metrics.fittedPointSize.width * zoomScale)
                        let visH = max(1, metrics.fittedPointSize.height * zoomScale)

                        Image(nsImage: frameImg)
                            .resizable()
                            .interpolation(isOneToOneMode ? .none : .high)
                            .frame(width: drawW, height: drawH)
                            .background {
                                if showCheckerboard {
                                    LightboxCheckerboardPattern()
                                }
                            }
                            .rotationEffect(.degrees(rotationDegrees))
                            .offset(panOffset)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .contentShape(Rectangle())
                            .gesture(
                                MagnifyGesture()
                                    .onChanged { val in
                                        isOneToOneMode = false
                                        zoomScale = min(maxZoom, max(minZoom, baseZoomScale * val.magnification))
                                    }
                                    .onEnded { _ in
                                        baseZoomScale = zoomScale
                                        if abs(zoomScale - 1.0) <= 0.03 {
                                            withAnimation(reduceMotion ? nil : .spring(duration: 0.22)) {
                                                zoomScale = 1.0
                                                baseZoomScale = 1.0
                                                panOffset = .zero
                                                dragStartOffset = .zero
                                            }
                                        }
                                    }
                            )
                            .simultaneousGesture(
                                DragGesture()
                                    .onChanged { val in
                                        let canPan = visW > geo.size.width + 2 || visH > geo.size.height + 2 || zoomScale > 1.01
                                        guard canPan else { return }
                                        let rawW = dragStartOffset.width + val.translation.width
                                        let rawH = dragStartOffset.height + val.translation.height
                                        let maxX = max(24.0, (visW - geo.size.width) * 0.5 + 48.0)
                                        let maxY = max(24.0, (visH - geo.size.height) * 0.5 + 48.0)
                                        panOffset = CGSize(
                                            width: min(maxX, max(-maxX, rawW)),
                                            height: min(maxY, max(-maxY, rawH))
                                        )
                                    }
                                    .onEnded { _ in
                                        dragStartOffset = panOffset
                                    }
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(reduceMotion ? nil : .spring(duration: 0.24)) {
                                    if isOneToOneMode || zoomScale > 1.05 {
                                        isOneToOneMode = false
                                        zoomScale = 1.0
                                        baseZoomScale = 1.0
                                        panOffset = .zero
                                        dragStartOffset = .zero
                                    } else {
                                        isOneToOneMode = true
                                        zoomScale = metrics.oneToOneZoomScale
                                        baseZoomScale = metrics.oneToOneZoomScale
                                        panOffset = .zero
                                        dragStartOffset = .zero
                                    }
                                }
                            }
                    } else if controller.isLoading {
                        ProgressView()
                            .controlSize(.large)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "play.square.stack")
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                            Text(controller.loadError ?? "无法预览动图")
                                .font(.callout)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear {
                    onViewportMetricsChanged(geo.size, pixelSize)
                }
                .onChange(of: geo.size) { _, newSize in
                    onViewportMetricsChanged(newSize, pixelSize)
                }
                .onChange(of: controller.pixelSize) { _, newPx in
                    onViewportMetricsChanged(geo.size, newPx)
                }
            }

            if controller.totalFrameCount > 0 {
                animatedControlBar
            }
        }
        .onAppear {
            controller.load(path: path)
        }
        .onChange(of: path) { _, nextPath in
            controller.load(path: nextPath)
        }
        .onDisappear {
            controller.teardown()
        }
    }

    @ViewBuilder
    private var animatedControlBar: some View {
        ViewThatFits(in: .horizontal) {
            animatedControlRow
            ScrollView(.horizontal, showsIndicators: false) {
                animatedControlRow
            }
        }
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var animatedControlRow: some View {
        let count = controller.totalFrameCount
        let delayMs = Int((controller.currentFrameDuration * 1000.0).rounded())

        return HStack(spacing: 8) {
            TroveGlassIconButton(
                systemImage: controller.isPlaying ? "pause.fill" : "play.fill",
                size: 28,
                iconSize: 12.5,
                iconWeight: .semibold,
                isCircular: true,
                darkStage: true
            ) {
                controller.togglePlayPause()
            }
            .help(controller.isPlaying ? "暂停动图 (Space)" : "播放动图 (Space)")
            .accessibilityLabel(controller.isPlaying ? "暂停动图" : "播放动图")

            TroveGlassIconButton(
                systemImage: "backward.frame.fill",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.stepFrame(-1)
            }
            .help("上一帧 (,)")
            .accessibilityLabel("上一帧")

            TroveGlassIconButton(
                systemImage: "forward.frame.fill",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.stepFrame(1)
            }
            .help("下一帧 (.)")
            .accessibilityLabel("下一帧")

            if count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(controller.currentFrameIndex) },
                        set: { controller.seek(toFrame: Int($0.rounded())) }
                    ),
                    in: 0...Double(count - 1),
                    step: 1
                )
                .controlSize(.small)
                .frame(width: 180)
                .troveNoFocusRing()
            }

            Text("\(controller.currentFrameIndex + 1) / \(count)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 52, alignment: .trailing)

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            Text("\(delayMs) ms")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            // Playback speed picker (0.25× / 0.5× / 1× / 2×)
            Menu {
                ForEach([0.25, 0.5, 1.0, 2.0], id: \.self) { spd in
                    Button {
                        controller.playbackSpeed = spd
                    } label: {
                        HStack {
                            Text(Self.speedLabel(spd))
                            if abs(controller.playbackSpeed - spd) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(Self.speedLabel(controller.playbackSpeed))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(TroveL10n.t("animated.speed_help", fallback: "切换动图播放倍速"))

            // Copy current frame to pasteboard
            Button {
                if controller.copyCurrentFrameToPasteboard() {
                    copiedFrameFeedback = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copiedFrameFeedback = false
                    }
                }
            } label: {
                Label(
                    copiedFrameFeedback
                        ? TroveL10n.t("common.copied", fallback: "已复制")
                        : TroveL10n.t("animated.copy_frame", fallback: "复制当前帧"),
                    systemImage: copiedFrameFeedback ? "checkmark" : "doc.on.doc"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(copiedFrameFeedback ? .green : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(controller.currentFrameImage == nil)
            .help(TroveL10n.t("animated.copy_frame_help", fallback: "将当前帧图像复制到剪贴板"))

            if controller.isSubsampled {
                Text("内存保护缩放")
                    .font(.caption2)
                    .foregroundStyle(.orange.opacity(0.9))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
    }

    private static func speedLabel(_ speed: Double) -> String {
        if abs(speed - 0.25) < 0.01 { return "0.25×" }
        if abs(speed - 0.5) < 0.01 { return "0.5×" }
        if abs(speed - 2.0) < 0.01 { return "2×" }
        return "1×"
    }
}

// MARK: - 3. PDF Multi-Page Browser (PDFKit + ⌘F Search + Outline Sidebar + 2-Up Spread)

enum LightboxPDFDisplayMode: String, CaseIterable, Sendable {
    case singleContinuous
    case singlePage
    case twoUpContinuous

    var label: String {
        switch self {
        case .singleContinuous: return "单页连续"
        case .singlePage: return "单页翻页"
        case .twoUpContinuous: return "双页跨页 (2-Up)"
        }
    }

    var sfSymbol: String {
        switch self {
        case .singleContinuous: return "rectangle.grid.1x2"
        case .singlePage: return "doc"
        case .twoUpContinuous: return "book.pages"
        }
    }
}

enum LightboxPDFSidebarMode: String, Equatable, Sendable {
    case none
    case thumbnails
    case outline
}

struct PDFOutlineNodeItem: Identifiable, @unchecked Sendable {
    let id: Int
    let label: String
    let depth: Int
    let pageNumber: Int?
    let destination: PDFDestination?
    let action: PDFAction?
}

@MainActor
final class LightboxPDFController: ObservableObject {
    @Published var currentPageNumber: Int = 1
    @Published var pageCount: Int = 0
    @Published var isContinuous: Bool = true
    @Published var displayMode: LightboxPDFDisplayMode = .singleContinuous
    @Published var sidebarMode: LightboxPDFSidebarMode = .none
    @Published var showThumbnails: Bool = false
    @Published var outlineItems: [PDFOutlineNodeItem] = []
    @Published var scalePercent: Int = 100
    @Published var hasTextSelection: Bool = false
    @Published var isLoading: Bool = false
    @Published var loadFailed: Bool = false

    // ⌘F In-Page Search State
    @Published var showSearchBar: Bool = false
    @Published var searchQuery: String = ""
    @Published var searchMatchCount: Int = 0
    @Published var currentMatchIndex: Int = 0

    weak var pdfView: PDFView?
    weak var thumbnailView: PDFThumbnailView?

    private var currentURL: URL? = nil
    private var failedURL: URL? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var observers: [NSObjectProtocol] = []
    private var searchMatches: [PDFSelection] = []

    func shouldLoad(url: URL) -> Bool {
        if currentURL == url && (pdfView?.document != nil || isLoading || failedURL == url) {
            return false
        }
        return true
    }

    func attach(pdfView: PDFView, thumbnailView: PDFThumbnailView) {
        self.pdfView = pdfView
        self.thumbnailView = thumbnailView
        thumbnailView.pdfView = pdfView
        removeObservers()

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .PDFViewPageChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        observers.append(nc.addObserver(forName: .PDFViewScaleChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        observers.append(nc.addObserver(forName: .PDFViewSelectionChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        syncFromPDFView()
    }

    func load(url: URL) {
        guard shouldLoad(url: url) else { return }
        loadTask?.cancel()
        currentURL = url
        failedURL = nil
        if ICloudPlatformService.isDataless(path: url.path) {
            pdfView?.document = nil
            isLoading = false
            loadFailed = true
            failedURL = url
            pageCount = 0
            currentPageNumber = 1
            hasTextSelection = false
            outlineItems = []
            clearSearch()
            return
        }
        isLoading = true
        loadFailed = false
        pageCount = 0
        currentPageNumber = 1
        hasTextSelection = false
        outlineItems = []
        clearSearch()

        loadTask = Task.detached(priority: .userInitiated) {
            guard !ICloudPlatformService.isDataless(path: url.path) else {
                await MainActor.run { [weak self] in
                    guard let self, self.currentURL == url else { return }
                    self.isLoading = false
                    self.pdfView?.document = nil
                    self.failedURL = url
                    self.loadFailed = true
                }
                return
            }
            let doc = PDFDocument(url: url)
            let flatOutline = doc.map { Self.flattenOutline(doc: $0) } ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentURL == url else { return }
                self.isLoading = false
                if let doc {
                    self.failedURL = nil
                    self.pdfView?.document = doc
                    self.applyDisplayModeToView()
                    self.pdfView?.autoScales = true
                    self.pageCount = doc.pageCount
                    self.currentPageNumber = doc.pageCount > 0 ? 1 : 0
                    self.outlineItems = flatOutline
                    self.syncFromPDFView()
                } else {
                    self.pdfView?.document = nil
                    self.failedURL = url
                    self.loadFailed = true
                }
            }
        }
    }

    nonisolated private static func flattenOutline(doc: PDFDocument) -> [PDFOutlineNodeItem] {
        guard let root = doc.outlineRoot, root.numberOfChildren > 0 else { return [] }
        var out: [PDFOutlineNodeItem] = []
        var nextId = 0

        func walk(_ node: PDFOutline, depth: Int) {
            guard out.count < 500 else { return }
            let count = node.numberOfChildren
            for i in 0..<count {
                guard let child = node.child(at: i) else { continue }
                let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let pageIdx: Int? = {
                        if let page = child.destination?.page {
                            let idx = doc.index(for: page)
                            return idx >= 0 && idx < doc.pageCount ? (idx + 1) : nil
                        }
                        if let goAction = child.action as? PDFActionGoTo, let page = goAction.destination.page {
                            let idx = doc.index(for: page)
                            return idx >= 0 && idx < doc.pageCount ? (idx + 1) : nil
                        }
                        return nil
                    }()
                    out.append(PDFOutlineNodeItem(
                        id: nextId,
                        label: label,
                        depth: min(depth, 5),
                        pageNumber: pageIdx,
                        destination: child.destination,
                        action: child.action
                    ))
                    nextId += 1
                }
                if child.numberOfChildren > 0 && depth < 5 {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(root, depth: 0)
        return out
    }

    func syncFromPDFView() {
        guard let pv = pdfView else { return }
        if let doc = pv.document {
            pageCount = doc.pageCount
            if let page = pv.currentPage {
                currentPageNumber = doc.index(for: page) + 1
            } else {
                currentPageNumber = doc.pageCount > 0 ? 1 : 0
            }
        }
        scalePercent = max(10, Int((pv.scaleFactor * 100.0).rounded()))
        let selStr = pv.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasTextSelection = !selStr.isEmpty
    }

    func goToPage(_ oneBased: Int) {
        guard let pv = pdfView, let doc = pv.document, doc.pageCount > 0 else { return }
        let idx = max(0, min(doc.pageCount - 1, oneBased - 1))
        if let page = doc.page(at: idx) {
            pv.go(to: page)
            syncFromPDFView()
        }
    }

    func goToOutlineItem(_ item: PDFOutlineNodeItem) {
        guard let pv = pdfView else { return }
        if let dest = item.destination {
            pv.go(to: dest)
            syncFromPDFView()
        } else if let action = item.action {
            pv.perform(action)
            syncFromPDFView()
        } else if let pn = item.pageNumber {
            goToPage(pn)
        }
    }

    func previousPage() {
        guard let pv = pdfView, pv.canGoToPreviousPage else { return }
        pv.goToPreviousPage(nil)
        syncFromPDFView()
    }

    func nextPage() {
        guard let pv = pdfView, pv.canGoToNextPage else { return }
        pv.goToNextPage(nil)
        syncFromPDFView()
    }

    func zoomIn() {
        guard let pv = pdfView else { return }
        pv.autoScales = false
        pv.zoomIn(nil)
        syncFromPDFView()
    }

    func zoomOut() {
        guard let pv = pdfView else { return }
        pv.autoScales = false
        pv.zoomOut(nil)
        syncFromPDFView()
    }

    func zoomToFit() {
        guard let pv = pdfView else { return }
        pv.autoScales = true
        syncFromPDFView()
    }

    func setDisplayMode(_ mode: LightboxPDFDisplayMode) {
        displayMode = mode
        isContinuous = (mode != .singlePage)
        applyDisplayModeToView()
    }

    func cycleDisplayMode() {
        let all = LightboxPDFDisplayMode.allCases
        let idx = all.firstIndex(of: displayMode) ?? 0
        setDisplayMode(all[(idx + 1) % all.count])
    }

    func toggleDisplayMode() {
        cycleDisplayMode()
    }

    private func applyDisplayModeToView() {
        guard let pv = pdfView else { return }
        switch displayMode {
        case .singleContinuous:
            pv.displayMode = .singlePageContinuous
            pv.displaysAsBook = false
        case .singlePage:
            pv.displayMode = .singlePage
            pv.displaysAsBook = false
        case .twoUpContinuous:
            pv.displayMode = .twoUpContinuous
            pv.displaysAsBook = true
        }
    }

    func toggleThumbnails() {
        if sidebarMode == .thumbnails {
            sidebarMode = .none
        } else {
            sidebarMode = .thumbnails
        }
        showThumbnails = (sidebarMode == .thumbnails)
    }

    func toggleOutlineSidebar() {
        if sidebarMode == .outline {
            sidebarMode = .none
        } else {
            sidebarMode = .outline
        }
        showThumbnails = (sidebarMode == .thumbnails)
    }

    // MARK: - ⌘F In-Page Text Search

    func toggleSearchBar() {
        showSearchBar.toggle()
        if !showSearchBar {
            clearSearch()
        }
    }

    func performSearch(_ rawQuery: String) {
        searchQuery = rawQuery
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let pv = pdfView, let doc = pv.document else {
            searchMatches = []
            searchMatchCount = 0
            currentMatchIndex = 0
            pdfView?.highlightedSelections = nil
            return
        }
        let matches = doc.findString(q, withOptions: [.caseInsensitive])
        searchMatches = matches
        searchMatchCount = matches.count
        currentMatchIndex = 0
        pv.highlightedSelections = matches.isEmpty ? nil : matches
        if let first = matches.first {
            pv.setCurrentSelection(first, animate: true)
            pv.go(to: first)
            syncFromPDFView()
        }
    }

    func nextSearchMatch() {
        guard !searchMatches.isEmpty, let pv = pdfView else { return }
        currentMatchIndex = (currentMatchIndex + 1) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pv.setCurrentSelection(sel, animate: true)
        pv.go(to: sel)
        syncFromPDFView()
    }

    func previousSearchMatch() {
        guard !searchMatches.isEmpty, let pv = pdfView else { return }
        currentMatchIndex = ((currentMatchIndex - 1) % searchMatches.count + searchMatches.count) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pv.setCurrentSelection(sel, animate: true)
        pv.go(to: sel)
        syncFromPDFView()
    }

    func clearSearch() {
        searchQuery = ""
        searchMatches = []
        searchMatchCount = 0
        currentMatchIndex = 0
        pdfView?.highlightedSelections = nil
    }

    func copySelectedText() {
        pdfView?.copy(nil)
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        removeObservers()
        clearSearch()
        pdfView?.document = nil
        currentURL = nil
        failedURL = nil
        isLoading = false
        loadFailed = false
    }

    private func removeObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
    }
}

private final class LightboxPDFHostContainerView: NSView {
    let thumbnailView = PDFThumbnailView()
    let pdfView = PDFView()
    private var thumbWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 0.11, alpha: 1.0).cgColor

        thumbnailView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailView.thumbnailSize = NSSize(width: 92, height: 120)
        thumbnailView.backgroundColor = NSColor(white: 0.08, alpha: 0.96)
        thumbnailView.focusRingType = .none
        thumbnailView.isHidden = true

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        pdfView.autoScales = true
        pdfView.displaysPageBreaks = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.backgroundColor = NSColor(white: 0.12, alpha: 1.0)
        pdfView.focusRingType = .none
        self.focusRingType = .none
        TroveWindowFocusHygiene.sanitizeFocusRings(in: pdfView)
        TroveWindowFocusHygiene.sanitizeFocusRings(in: thumbnailView)

        addSubview(thumbnailView)
        addSubview(pdfView)

        let tw = thumbnailView.widthAnchor.constraint(equalToConstant: 0)
        thumbWidthConstraint = tw

        NSLayoutConstraint.activate([
            thumbnailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnailView.topAnchor.constraint(equalTo: topAnchor),
            thumbnailView.bottomAnchor.constraint(equalTo: bottomAnchor),
            tw,

            pdfView.leadingAnchor.constraint(equalTo: thumbnailView.trailingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: topAnchor),
            pdfView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setShowThumbnails(_ show: Bool) {
        thumbnailView.isHidden = !show
        thumbWidthConstraint?.constant = show ? 132 : 0
        needsLayout = true
    }

    func applyAppearance(isDark: Bool) {
        layer?.backgroundColor = NSColor(white: isDark ? 0.11 : 0.90, alpha: 1.0).cgColor
        thumbnailView.backgroundColor = NSColor(white: isDark ? 0.08 : 0.93, alpha: 0.96)
        pdfView.backgroundColor = NSColor(white: isDark ? 0.12 : 0.89, alpha: 1.0)
    }
}

private struct LightboxPDFHostView: NSViewRepresentable {
    let url: URL
    let isDarkStage: Bool
    @ObservedObject var controller: LightboxPDFController

    func makeNSView(context: Context) -> LightboxPDFHostContainerView {
        let container = LightboxPDFHostContainerView(frame: .zero)
        container.applyAppearance(isDark: isDarkStage)
        controller.attach(pdfView: container.pdfView, thumbnailView: container.thumbnailView)
        controller.load(url: url)
        return container
    }

    func updateNSView(_ nsView: LightboxPDFHostContainerView, context: Context) {
        nsView.applyAppearance(isDark: isDarkStage)
        nsView.setShowThumbnails(controller.sidebarMode == .thumbnails)
        if controller.shouldLoad(url: url) {
            controller.load(url: url)
        }
    }

    static func dismantleNSView(_ nsView: LightboxPDFHostContainerView, coordinator: ()) {
        nsView.pdfView.document = nil
    }
}

struct LightboxPDFViewer: View {
    let url: URL
    @StateObject private var controller = LightboxPDFController()
    @ViewState private var showJumpPopover: Bool = false
    @ViewState private var jumpDraft: String = ""

    var body: some View {
        LightboxPDFViewerBody(
            url: url,
            controller: controller,
            showJumpPopover: $showJumpPopover,
            jumpDraft: $jumpDraft
        )
    }
}

private struct LightboxPDFViewerBody: View {
    let url: URL
    @ObservedObject var controller: LightboxPDFController
    @Binding var showJumpPopover: Bool
    @Binding var jumpDraft: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        VStack(spacing: 10) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 0) {
                    if controller.sidebarMode == .outline {
                        pdfOutlineSidebar
                    }
                    LightboxPDFHostView(url: url, isDarkStage: isDark, controller: controller)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
                )

                // Floating ⌘F In-Page Search Bar
                if controller.showSearchBar {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField(
                            "页内搜索…",
                            text: Binding(
                                get: { controller.searchQuery },
                                set: { controller.performSearch($0) }
                            )
                        )
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .frame(width: 170)
                        .troveNoFocusRing()
                        .onSubmit {
                            controller.nextSearchMatch()
                        }
                        .onKeyPress(.escape) {
                            if controller.showSearchBar {
                                controller.showSearchBar = false
                                controller.clearSearch()
                                return .handled
                            }
                            return .ignored
                        }

                        if !controller.searchQuery.isEmpty {
                            Text(controller.searchMatchCount > 0
                                 ? "\(controller.currentMatchIndex + 1)/\(controller.searchMatchCount)"
                                 : "0/0")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 34)
                        }

                        TroveGlassIconButton(
                            systemImage: "chevron.up",
                            size: 22,
                            iconSize: 10.5,
                            isCircular: true,
                            isDisabled: controller.searchMatchCount == 0,
                            darkStage: true
                        ) {
                            controller.previousSearchMatch()
                        }

                        TroveGlassIconButton(
                            systemImage: "chevron.down",
                            size: 22,
                            iconSize: 10.5,
                            isCircular: true,
                            isDisabled: controller.searchMatchCount == 0,
                            darkStage: true
                        ) {
                            controller.nextSearchMatch()
                        }

                        TroveGlassIconButton(
                            systemImage: "xmark",
                            size: 20,
                            iconSize: 10,
                            isCircular: true,
                            darkStage: true
                        ) {
                            controller.toggleSearchBar()
                        }
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .troveDarkStageGlassPill(interactive: false)
                    .padding(12)
                }

                if controller.isLoading {
                    ProgressView("正在加载 PDF…")
                        .controlSize(.regular)
                        .foregroundStyle(.primary)
                        .padding(16)
                        .troveDarkStageGlassCard(cornerRadius: 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if controller.loadFailed {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text("无法解析该 PDF 文件")
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            // Floating Liquid Glass PDF Toolbar
            ViewThatFits(in: .horizontal) {
                pdfToolbarRow
                ScrollView(.horizontal, showsIndicators: false) {
                    pdfToolbarRow
                }
            }
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            if controller.showSearchBar {
                controller.showSearchBar = false
                controller.clearSearch()
                if let box = note.object as? LightboxEscapeConsumeBox {
                    box.consumed = true
                }
            }
        }
        .onDisappear {
            controller.teardown()
        }
    }

    private var pdfToolbarRow: some View {
        HStack(spacing: 6) {
            TroveGlassIconButton(
                systemImage: "sidebar.left",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.sidebarMode == .thumbnails,
                darkStage: true
            ) {
                controller.toggleThumbnails()
            }
            .help("显示/隐藏左侧缩略图页栏")
            .accessibilityLabel("缩略图页栏")

            TroveGlassIconButton(
                systemImage: "list.bullet.indent",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.sidebarMode == .outline,
                isDisabled: controller.outlineItems.isEmpty,
                darkStage: true
            ) {
                controller.toggleOutlineSidebar()
            }
            .help(controller.outlineItems.isEmpty ? "该 PDF 无目录大纲" : "显示/隐藏目录大纲侧栏")
            .accessibilityLabel("目录大纲")

            TroveGlassIconButton(
                systemImage: controller.displayMode.sfSymbol,
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.displayMode == .twoUpContinuous,
                darkStage: true
            ) {
                controller.cycleDisplayMode()
            }
            .help("页面布局：\(controller.displayMode.label)（点按切换单页/连续/双页 2-Up）")
            .accessibilityLabel("切换 PDF 页面布局")

            TroveGlassIconButton(
                systemImage: "magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.showSearchBar,
                darkStage: true
            ) {
                controller.toggleSearchBar()
            }
            .keyboardShortcut("f", modifiers: .command)
            .help("页内搜索 (⌘F)")
            .accessibilityLabel("页内搜索")

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            TroveGlassIconButton(
                systemImage: "chevron.up",
                size: 26,
                iconSize: 11.5,
                isCircular: true,
                isDisabled: controller.currentPageNumber <= 1,
                darkStage: true
            ) {
                controller.previousPage()
            }
            .help("上一页")
            .accessibilityLabel("上一页")

            Button {
                jumpDraft = "\(controller.currentPageNumber)"
                showJumpPopover.toggle()
            } label: {
                Text("\(controller.currentPageNumber) / \(max(1, controller.pageCount))")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .disabled(controller.pageCount <= 0)
            .help("点按跳转到指定页码")
            .popover(isPresented: $showJumpPopover, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Text("跳转至第")
                        .font(.caption)
                    TroveGlassTextField(
                        placeholder: "页码",
                        text: $jumpDraft,
                        font: .caption.monospacedDigit(),
                        autoFocusOnAppear: true,
                        paddingH: 7,
                        paddingV: 4,
                        onSubmit: { commitPageJump() }
                    )
                    .frame(width: 66)
                    Text("/ \(controller.pageCount) 页")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    TroveGlassPillButton(title: "跳转", style: .accent, compact: true) {
                        commitPageJump()
                    }
                }
                .padding(12)
                .troveGlassPanel(edge: .floating)
            }

            TroveGlassIconButton(
                systemImage: "chevron.down",
                size: 26,
                iconSize: 11.5,
                isCircular: true,
                isDisabled: controller.currentPageNumber >= controller.pageCount,
                darkStage: true
            ) {
                controller.nextPage()
            }
            .help("下一页")
            .accessibilityLabel("下一页")

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            TroveGlassIconButton(
                systemImage: "minus.magnifyingglass",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.zoomOut()
            }
            .help("缩小 PDF")
            .accessibilityLabel("缩小 PDF")

            Button {
                controller.zoomToFit()
            } label: {
                Text("\(controller.scalePercent)%")
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44)
                    .frame(height: 24)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .help("适应窗口宽度")

            TroveGlassIconButton(
                systemImage: "plus.magnifyingglass",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.zoomIn()
            }
            .help("放大 PDF")
            .accessibilityLabel("放大 PDF")

            if controller.hasTextSelection {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                TroveGlassPillButton(
                    title: "复制选中文字",
                    systemImage: "doc.on.doc",
                    style: .accent,
                    compact: true
                ) {
                    controller.copySelectedText()
                }
                .fixedSize(horizontal: true, vertical: false)
                .help("复制 PDF 选中文本 (⌘C)")
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
    }

    private var pdfOutlineSidebar: some View {
        let isDark = (colorScheme == .dark)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("目录大纲", systemImage: "list.bullet.indent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(controller.outlineItems.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(TroveGlassTokens.stageDivider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(controller.outlineItems) { item in
                        Button {
                            controller.goToOutlineItem(item)
                        } label: {
                            HStack(spacing: 6) {
                                Text(item.label)
                                    .font(.caption)
                                    .foregroundStyle(
                                        item.pageNumber == controller.currentPageNumber
                                            ? Color.accentColor
                                            : Color.primary
                                    )
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                if let pn = item.pageNumber {
                                    Text("\(pn)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.leading, CGFloat(8 + item.depth * 12))
                            .padding(.trailing, 10)
                            .padding(.vertical, 5)
                            .background(
                                item.pageNumber == controller.currentPageNumber
                                    ? Color.accentColor.opacity(0.16)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
            }
        }
        .frame(width: 224)
        .background(.ultraThinMaterial)
        .background(isDark ? Color(white: 0.08, opacity: 0.72) : Color.white.opacity(0.45))
        .overlay(alignment: .trailing) {
            Rectangle().fill(TroveGlassTokens.darkStageBorder).frame(width: 0.6)
        }
    }

    private func commitPageJump() {
        if let n = Int(jumpDraft.trimmingCharacters(in: .whitespacesAndNewlines)) {
            controller.goToPage(n)
        }
        showJumpPopover = false
    }
}

// MARK: - 4. In-Process Font Specimen, Variable Axes (`fvar`), OpenType Features & WOFF1 (CoreText)

struct FontVariationAxisInfo: Identifiable, Hashable, Sendable {
    let id: Int
    let tag: String
    let name: String
    let minValue: Double
    let defaultValue: Double
    let maxValue: Double
}

struct FontOpenTypeFeaturePreset: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let typeIdentifier: Int
    let selectorIdentifier: Int

    static let presets: [FontOpenTypeFeaturePreset] = [
        FontOpenTypeFeaturePreset(
            id: "liga", label: "标准连字",
            typeIdentifier: Int(kLigaturesType),
            selectorIdentifier: Int(kCommonLigaturesOnSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "dlig", label: "装饰连字",
            typeIdentifier: Int(kLigaturesType),
            selectorIdentifier: Int(kRareLigaturesOnSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "tnum", label: "等宽数字",
            typeIdentifier: Int(kNumberSpacingType),
            selectorIdentifier: Int(kMonospacedNumbersSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "onum", label: "旧式数字",
            typeIdentifier: Int(kNumberCaseType),
            selectorIdentifier: Int(kLowerCaseNumbersSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "smcp", label: "小型大写",
            typeIdentifier: Int(kLowerCaseType),
            selectorIdentifier: Int(kLowerCaseSmallCapsSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "zero", label: "斜杠零",
            typeIdentifier: Int(kTypographicExtrasType),
            selectorIdentifier: Int(kSlashedZeroOnSelector)
        ),
    ]
}

struct FontFaceDescriptorInfo: Identifiable, @unchecked Sendable {
    let id: Int
    let descriptor: CTFontDescriptor
    let familyName: String
    let displayName: String
    let styleName: String
    let postScriptName: String
    let glyphCount: Int
    let unitsPerEm: UInt32
    let ascent: CGFloat
    let descent: CGFloat
    let variationAxes: [FontVariationAxisInfo]
    let openTypeFeatureCount: Int
}

struct FontCollectionInfo: @unchecked Sendable {
    let url: URL
    let faces: [FontFaceDescriptorInfo]
}

enum LightboxFontInspector {
    /// Inspects font metadata and creates in-process `CTFontDescriptor` handles strictly via
    /// `CTFontManagerCreateFontDescriptorsFromURL` or in-memory WOFF1 zlib decompression +
    /// `CTFontManagerCreateFontDescriptorsFromData` — NEVER calls persistent or system registration!
    static func inspect(url: URL, maxFaces: Int = 32) -> FontCollectionInfo? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        let descriptors: [CTFontDescriptor]?

        if ext == "woff" {
            if let raw = try? Data(contentsOf: url),
               let sfnt = MediaImageDecoder.decompressWOFF1IfNeeded(raw),
               let cfArr = CTFontManagerCreateFontDescriptorsFromData(sfnt as CFData) as? [CTFontDescriptor],
               !cfArr.isEmpty
            {
                descriptors = cfArr
            } else {
                descriptors = nil
            }
        } else {
            descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        }

        guard let descriptors, !descriptors.isEmpty else {
            return nil
        }

        var faces: [FontFaceDescriptorInfo] = []
        let limit = min(descriptors.count, max(1, maxFaces))
        faces.reserveCapacity(limit)

        for idx in 0..<limit {
            let desc = descriptors[idx]
            let ctFont = CTFontCreateWithFontDescriptor(desc, 24.0, nil)
            let family = CTFontCopyFamilyName(ctFont) as String
            let display = CTFontCopyDisplayName(ctFont) as String
            let psName = CTFontCopyPostScriptName(ctFont) as String
            let style = (CTFontCopyAttribute(ctFont, kCTFontStyleNameAttribute) as? String)
                ?? (CTFontCopyName(ctFont, kCTFontSubFamilyNameKey) as String?)
                ?? "Regular"
            let glyphs = CTFontGetGlyphCount(ctFont)
            let upm = CTFontGetUnitsPerEm(ctFont)
            let ascent = CTFontGetAscent(ctFont)
            let descent = CTFontGetDescent(ctFont)
            let axes = extractVariationAxes(from: ctFont)
            let otFeaturesCount = (CTFontCopyFeatures(ctFont) as? [[String: Any]])?.count ?? 0

            faces.append(FontFaceDescriptorInfo(
                id: idx,
                descriptor: desc,
                familyName: family.isEmpty ? url.deletingPathExtension().lastPathComponent : family,
                displayName: display.isEmpty ? family : display,
                styleName: style,
                postScriptName: psName,
                glyphCount: glyphs,
                unitsPerEm: upm,
                ascent: ascent,
                descent: descent,
                variationAxes: axes,
                openTypeFeatureCount: otFeaturesCount
            ))
        }

        return FontCollectionInfo(url: url, faces: faces)
    }

    private static func extractVariationAxes(from ctFont: CTFont) -> [FontVariationAxisInfo] {
        guard let rawAxes = CTFontCopyVariationAxes(ctFont) as? [[CFString: Any]], !rawAxes.isEmpty else {
            return []
        }
        var out: [FontVariationAxisInfo] = []
        for dict in rawAxes {
            guard let idNum = dict[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let minNum = dict[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                  let maxNum = dict[kCTFontVariationAxisMaximumValueKey] as? NSNumber,
                  let defNum = dict[kCTFontVariationAxisDefaultValueKey] as? NSNumber
            else { continue }
            let axisId = idNum.intValue
            let tag = fourCCString(UInt32(bitPattern: Int32(truncatingIfNeeded: axisId)))
            let name = (dict[kCTFontVariationAxisNameKey] as? String) ?? tag
            let minV = minNum.doubleValue
            let maxV = maxNum.doubleValue
            guard maxV > minV else { continue }
            out.append(FontVariationAxisInfo(
                id: axisId,
                tag: tag,
                name: name,
                minValue: minV,
                defaultValue: defNum.doubleValue,
                maxValue: maxV
            ))
        }
        return out
    }

    private static func fourCCString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "axis"
    }

    static func makeNSFont(from descriptor: CTFontDescriptor, size: CGFloat) -> NSFont {
        CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    static func makeNSFont(
        from descriptor: CTFontDescriptor,
        size: CGFloat,
        variations: [Int: Double],
        enabledFeatures: Set<String>
    ) -> NSFont {
        var attrs: [CFString: Any] = [:]
        if !variations.isEmpty {
            var varDict: [NSNumber: NSNumber] = [:]
            for (axisId, val) in variations {
                varDict[NSNumber(value: axisId)] = NSNumber(value: val)
            }
            attrs[kCTFontVariationAttribute] = varDict
        }
        if !enabledFeatures.isEmpty {
            var featSettings: [[CFString: Any]] = []
            for preset in FontOpenTypeFeaturePreset.presets where enabledFeatures.contains(preset.id) {
                featSettings.append([
                    kCTFontFeatureTypeIdentifierKey: NSNumber(value: preset.typeIdentifier),
                    kCTFontFeatureSelectorIdentifierKey: NSNumber(value: preset.selectorIdentifier),
                ])
            }
            if !featSettings.isEmpty {
                attrs[kCTFontFeatureSettingsAttribute] = featSettings
            }
        }
        let effectiveDesc = attrs.isEmpty
            ? descriptor
            : CTFontDescriptorCreateCopyWithAttributes(descriptor, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(effectiveDesc, size, nil) as NSFont
    }
}

// MARK: - 5. 3D Model Interactive Viewer (SceneKit + ModelIO + GlbModelLoader + HDR Studio IBL + Skeletal Animation)

struct Loaded3DSceneResult: @unchecked Sendable {
    let scene: SCNScene
    let modelContainer: SCNNode
    let initialCameraPosition: SCNVector3
    let meshNodeCount: Int
    let vertexEstimate: Int
    let boundingRadius: CGFloat
    let animationPlayers: [SCNAnimationPlayer]
    let maxAnimationDuration: Double

    var hasAnimations: Bool { !animationPlayers.isEmpty && maxAnimationDuration > 0.01 }
}

enum Lightbox3DSceneLoader {
    /// Cached procedural 16-bit HDR Studio Softbox Equirectangular IBL Environment Map for physically-based materials.
    private static let studioIBLEnvironmentImage: CGImage? = generateProceduralHDRStudioIBL(width: 256, height: 128)

    /// Safely loads supported 3D assets off the main thread via `GlbModelLoader` (`.glb`/`.gltf`),
    /// ModelIO (`MDLAsset` → `SCNScene`), or native SceneKit, with automatic centering,
    /// procedural HDR Studio PBR IBL environment lighting, three-point soft studio rig,
    /// and skeletal/keyframe animation discovery.
    static func loadScene(from url: URL) -> Loaded3DSceneResult? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard LightboxMediaKind.isInteractiveModel3DExt(ext) else { return nil }

        var rawScene: SCNScene? = nil

        if LightboxMediaKind.isGlbModel3DExt(ext) {
            rawScene = GlbModelLoader.load(from: url)?.scene
        } else {
            if ext == "scn" || ext == "dae" {
                rawScene = try? SCNScene(url: url, options: [
                    .checkConsistency: false,
                    .flattenScene: false,
                ])
            }

            if rawScene == nil {
                if MDLAsset.canImportFileExtension(ext) || ext == "obj" || ext == "stl" || ext == "usdz" || ext == "usdc" || ext == "usda" || ext == "ply" || ext == "abc" {
                    let asset = MDLAsset(url: url)
                    asset.loadTextures()
                    if asset.count > 0 {
                        rawScene = SCNScene(mdlAsset: asset)
                    }
                }
            }

            if rawScene == nil {
                rawScene = try? SCNScene(url: url, options: [.checkConsistency: false])
            }
        }

        guard let importedScene = rawScene else { return nil }

        var meshCount = 0
        var vertexCount = 0
        var collectedPlayers: [SCNAnimationPlayer] = []
        var maxAnimDur: Double = 0

        importedScene.rootNode.enumerateChildNodes { node, _ in
            if let geom = node.geometry {
                meshCount += 1
                if let vSrc = geom.sources(for: .vertex).first {
                    vertexCount += vSrc.vectorCount
                }
                applyStudioFallbackMaterialIfNeeded(to: geom, ext: ext)
            }
            for key in node.animationKeys {
                if let player = node.animationPlayer(forKey: key) {
                    collectedPlayers.append(player)
                    let dur = player.animation.duration
                    if dur.isFinite && dur > maxAnimDur {
                        maxAnimDur = dur
                    }
                }
            }
        }
        guard meshCount > 0 else { return nil }

        let scene = SCNScene()
        scene.background.contents = NSColor(red: 0.085, green: 0.09, blue: 0.105, alpha: 1.0)

        // Procedural HDR Studio PBR IBL environment reflections for metallic/glossy surfaces
        if let ibl = studioIBLEnvironmentImage {
            scene.lightingEnvironment.contents = ibl
            scene.lightingEnvironment.intensity = 1.15
        }

        let pivotContainer = SCNNode()
        pivotContainer.name = "trove_model_container"
        let innerHolder = SCNNode()
        for child in importedScene.rootNode.childNodes {
            child.removeFromParentNode()
            innerHolder.addChildNode(child)
        }

        let (minV, maxV) = innerHolder.boundingBox
        let cx = (minV.x + maxV.x) * 0.5
        let cy = (minV.y + maxV.y) * 0.5
        let cz = (minV.z + maxV.z) * 0.5
        let dx = maxV.x - minV.x
        let dy = maxV.y - minV.y
        let dz = maxV.z - minV.z
        let radius = max(0.05, sqrt(dx * dx + dy * dy + dz * dz) * 0.5)

        innerHolder.position = SCNVector3(-cx, -cy, -cz)
        pivotContainer.addChildNode(innerHolder)
        scene.rootNode.addChildNode(pivotContainer)

        // Three-point studio soft lighting + subtle ambient fill complementing HDR IBL
        let keyLightNode = SCNNode()
        keyLightNode.light = SCNLight()
        keyLightNode.light?.type = .directional
        keyLightNode.light?.intensity = 900
        keyLightNode.light?.color = NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.94, alpha: 1.0)
        keyLightNode.position = SCNVector3(radius * 2.2, radius * 2.4, radius * 2.6)
        keyLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(keyLightNode)

        let fillLightNode = SCNNode()
        fillLightNode.light = SCNLight()
        fillLightNode.light?.type = .directional
        fillLightNode.light?.intensity = 420
        fillLightNode.light?.color = NSColor(calibratedRed: 0.84, green: 0.91, blue: 1.0, alpha: 1.0)
        fillLightNode.position = SCNVector3(-radius * 2.4, radius * 0.9, radius * 1.8)
        fillLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(fillLightNode)

        let rimLightNode = SCNNode()
        rimLightNode.light = SCNLight()
        rimLightNode.light?.type = .directional
        rimLightNode.light?.intensity = 560
        rimLightNode.light?.color = NSColor(calibratedRed: 0.92, green: 0.95, blue: 1.0, alpha: 1.0)
        rimLightNode.position = SCNVector3(0, radius * 1.8, -radius * 2.6)
        rimLightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(rimLightNode)

        let ambientNode = SCNNode()
        ambientNode.light = SCNLight()
        ambientNode.light?.type = .ambient
        ambientNode.light?.intensity = 180
        ambientNode.light?.color = NSColor(white: 0.78, alpha: 1.0)
        scene.rootNode.addChildNode(ambientNode)

        // Framed Studio Camera
        let cameraNode = SCNNode()
        cameraNode.name = "trove_studio_camera"
        let cam = SCNCamera()
        cam.fieldOfView = 42
        cam.zNear = max(0.001, Double(radius) * 0.01)
        cam.zFar = max(1000.0, Double(radius) * 50.0)
        cam.automaticallyAdjustsZRange = true
        cam.wantsHDR = true
        cam.exposureOffset = 0.0
        cameraNode.camera = cam
        let camPos = SCNVector3(0, radius * 0.35, radius * 2.75)
        cameraNode.position = camPos
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)

        return Loaded3DSceneResult(
            scene: scene,
            modelContainer: pivotContainer,
            initialCameraPosition: camPos,
            meshNodeCount: meshCount,
            vertexEstimate: vertexCount,
            boundingRadius: radius,
            animationPlayers: collectedPlayers,
            maxAnimationDuration: maxAnimDur
        )
    }

    /// Generates an equirectangular 16-bit half-float Extended Linear Display P3 HDR Studio Softbox IBL map.
    private static func generateProceduralHDRStudioIBL(width: Int, height: Int) -> CGImage? {
        let count = width * height * 4
        var halfPixels = [UInt16](repeating: 0, count: count)

        @inline(__always)
        func toHalf(_ f: Float) -> UInt16 {
            Float16(max(0.0, min(65000.0, f))).bitPattern
        }

        let oneHalf = toHalf(1.0)

        for y in 0..<height {
            // Equirectangular latitude: v = 0 (zenith, +Y), v = 1 (nadir, -Y)
            let v = (Float(y) + 0.5) / Float(height)
            let elev = (0.5 - v) * Float.pi // +pi/2 .. -pi/2

            for x in 0..<width {
                let u = (Float(x) + 0.5) / Float(width)
                let azim = (u - 0.5) * 2.0 * Float.pi // -pi .. +pi

                // Base studio dome gradient (cool charcoal floor -> soft neutral horizon -> bright ceiling)
                let skyT = max(0.0, min(1.0, elev / (Float.pi * 0.5) * 0.5 + 0.5))
                var r: Float = 0.08 + 0.24 * pow(skyT, 1.5)
                var g: Float = 0.085 + 0.25 * pow(skyT, 1.5)
                var b: Float = 0.10 + 0.28 * pow(skyT, 1.5)

                // Overhead rectangular HDR softbox (zenith key light, luminance ~3.2)
                if elev > 0.72 {
                    let soft = min(1.0, (elev - 0.72) / 0.22)
                    let box = soft * soft * 2.8
                    r += box * 1.02
                    g += box * 0.99
                    b += box * 0.94
                }

                // Warm right-side studio strip softbox
                let dWarmAz = abs(azim - 0.85)
                let dWarmEl = abs(elev - 0.22)
                if dWarmAz < 0.42 && dWarmEl < 0.35 {
                    let fx = 1.0 - (dWarmAz / 0.42)
                    let fy = 1.0 - (dWarmEl / 0.35)
                    let strip = fx * fx * fy * fy * 2.6
                    r += strip * 1.08
                    g += strip * 0.96
                    b += strip * 0.82
                }

                // Cool left-side fill reflector
                let dCoolAz = abs(azim + 1.15)
                let dCoolEl = abs(elev - 0.15)
                if dCoolAz < 0.50 && dCoolEl < 0.38 {
                    let fx = 1.0 - (dCoolAz / 0.50)
                    let fy = 1.0 - (dCoolEl / 0.38)
                    let fill = fx * fx * fy * fy * 1.8
                    r += fill * 0.78
                    g += fill * 0.92
                    b += fill * 1.12
                }

                // Subtle back rim accent strip
                let dRimAz = min(abs(azim - Float.pi), abs(azim + Float.pi))
                let dRimEl = abs(elev - 0.35)
                if dRimAz < 0.55 && dRimEl < 0.24 {
                    let fx = 1.0 - (dRimAz / 0.55)
                    let fy = 1.0 - (dRimEl / 0.24)
                    let rim = fx * fy * 2.1
                    r += rim * 0.95
                    g += rim * 0.98
                    b += rim * 1.05
                }

                let idx = (y * width + x) * 4
                halfPixels[idx] = toHalf(r)
                halfPixels[idx + 1] = toHalf(g)
                halfPixels[idx + 2] = toHalf(b)
                halfPixels[idx + 3] = oneHalf
            }
        }

        let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let data = halfPixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func applyStudioFallbackMaterialIfNeeded(to geometry: SCNGeometry, ext: String) {
        if geometry.materials.isEmpty {
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1.0)
            mat.roughness.contents = 0.42
            mat.metalness.contents = 0.08
            geometry.materials = [mat]
            return
        }
        if ext == "stl" || ext == "ply" {
            for mat in geometry.materials where mat.diffuse.contents == nil {
                mat.lightingModel = .physicallyBased
                mat.diffuse.contents = NSColor(calibratedWhite: 0.78, alpha: 1.0)
                mat.roughness.contents = 0.42
            }
        }
    }
}

// MARK: - Shared Checkerboard Backdrop for Static & Animated Images

struct LightboxCheckerboardPattern: View {
    @Environment(\.colorScheme) private var colorScheme

    private static func makePattern(a: CGFloat, b: CGFloat) -> NSColor {
        let tile: CGFloat = 12
        let size = NSSize(width: tile * 2, height: tile * 2)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor(white: a, alpha: 1.0).setFill()
            NSRect(x: 0, y: 0, width: tile * 2, height: tile * 2).fill()
            NSColor(white: b, alpha: 1.0).setFill()
            NSRect(x: tile, y: 0, width: tile, height: tile).fill()
            NSRect(x: 0, y: tile, width: tile, height: tile).fill()
            return true
        }
        return NSColor(patternImage: img)
    }

    private static let darkPatternColor: NSColor = makePattern(a: 0.22, b: 0.30)
    private static let lightPatternColor: NSColor = makePattern(a: 0.86, b: 0.96)

    var body: some View {
        Color(nsColor: colorScheme == .dark ? Self.darkPatternColor : Self.lightPatternColor)
    }
}
