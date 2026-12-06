import Foundation
import SwiftUI

// MARK: - Video Timecode Display Mode

enum VideoTimecodeDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case smpte = "smpte"
    case frames = "frames"
    case milliseconds = "ms"

    var id: String { rawValue }

    var next: VideoTimecodeDisplayMode {
        switch self {
        case .smpte: return .frames
        case .frames: return .milliseconds
        case .milliseconds: return .smpte
        }
    }

    var shortLabel: String {
        switch self {
        case .smpte: return "TC"
        case .frames: return "FRM"
        case .milliseconds: return "MS"
        }
    }

    func format(seconds: Double, duration: Double, fps: Double) -> String {
        let safeSec = (seconds.isFinite && seconds >= 0) ? seconds : 0.0
        let safeDur = (duration.isFinite && duration > 0) ? duration : 0.0
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        switch self {
        case .smpte:
            let cur = VideoOutboundExporter.formatSMPTE(seconds: safeSec, fps: safeFPS)
            let tot = VideoOutboundExporter.formatSMPTE(seconds: safeDur, fps: safeFPS)
            return "\(cur) / \(tot)"
        case .frames:
            let curF = max(0, Int((safeSec * safeFPS).rounded()))
            let totF = max(0, Int((safeDur * safeFPS).rounded()))
            return "#\(curF) / \(totF)f"
        case .milliseconds:
            let curMs = max(0, Int((safeSec * 1000.0).rounded()))
            let totMs = max(0, Int((safeDur * 1000.0).rounded()))
            return "\(curMs) / \(totMs) ms"
        }
    }

    func formatSingle(seconds: Double, fps: Double) -> String {
        let safeSec = (seconds.isFinite && seconds >= 0) ? seconds : 0.0
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        switch self {
        case .smpte:
            return VideoOutboundExporter.formatSMPTE(seconds: safeSec, fps: safeFPS)
        case .frames:
            return "#\(max(0, Int((safeSec * safeFPS).rounded())))f"
        case .milliseconds:
            return "\(max(0, Int((safeSec * 1000.0).rounded()))) ms"
        }
    }
}

// MARK: - Unified Interactive Audio-Waveform Video Scrubber Timeline

/// Unified Pro Video Scrubber replacing the split Metal/AVPlayer controls:
/// - Lazy off-main 180-peak audio waveform via `VideoWaveformExtractor` (graceful clean bar for silent videos)
/// - Orange `I..O` A-B range bracket + `Δ ms (Nf)` exact span badge
/// - Colored shot marker diamonds + range spans (click to seek)
/// - Clickable Timecode mode pill (`SMPTE HH:MM:SS:FF` / `Frames #N/Total` / `ms`)
/// - Dismissible long-form auto-resume pill (`已续播至 MM:SS · 从头开始`)
struct VideoStageTimelineView: View {
    let itemId: String
    let primaryURL: URL
    @ObservedObject var controller: LightboxVideoController
    @Binding var timecodeMode: VideoTimecodeDisplayMode
    var onSelectBookmark: ((LightboxVideoBookmark) -> Void)? = nil

    @ViewState private var waveformPeaks: [Float] = []
    @ViewState private var hasAudioTrack: Bool = true
    @ViewState private var isLoadingWaveform: Bool = false
    @ViewState private var hoverFraction: Double? = nil
    @ViewState private var isScrubbing: Bool = false
    @ViewState private var waveformTask: Task<Void, Never>? = nil

    private var safeDuration: Double {
        max(0.05, controller.durationSeconds.isFinite ? controller.durationSeconds : 0.05)
    }

    private var playheadFraction: Double {
        guard controller.durationSeconds > 0.01 else { return 0 }
        return max(0.0, min(1.0, controller.currentTimeSeconds / controller.durationSeconds))
    }

    var body: some View {
        VStack(spacing: 4) {
            // Optional long-form resume banner (>= 120s)
            if let resumedSec = controller.resumedFromSeconds {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(
                        TroveL10n.f(
                            "video.resume.banner",
                            fallback: "已自动续播至 %@",
                            TroveFormat.duration(resumedSec)
                        )
                    )
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)

                    Button {
                        controller.restartFromBeginning()
                    } label: {
                        Text(TroveL10n.t("video.resume.restart", fallback: "从头开始 (0:00)"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button {
                        controller.dismissResumeBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭续播提示")
                    .help("关闭续播提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }

            // Main Waveform / Scrubber Track + Clickable Timecode Readout
            HStack(spacing: 10) {
                scrubberCanvas
                    .frame(height: 36)

                VStack(alignment: .trailing, spacing: 2) {
                    Button {
                        timecodeMode = timecodeMode.next
                    } label: {
                        HStack(spacing: 4) {
                            Text(timecodeMode.shortLabel)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                            Text(
                                timecodeMode.format(
                                    seconds: controller.currentTimeSeconds,
                                    duration: controller.durationSeconds,
                                    fps: Double(controller.nominalFrameRate)
                                )
                            )
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.timeline.timecode_cycle_help", fallback: "点击切换时间码格式（SMPTE / 帧号 / 毫秒）"))

                    // Exact I..O delta readout: `Δ 1,240 ms (30f)` when both In & Out are set
                    if let inSec = controller.loopInSeconds,
                       let outSec = controller.loopOutSeconds,
                       outSec > inSec + 0.01
                    {
                        let spanSec = outSec - inSec
                        let spanMs = Int((spanSec * 1000.0).rounded())
                        let spanFrames = max(1, Int((spanSec * Double(max(1.0, controller.nominalFrameRate))).rounded()))
                        Text("Δ \(spanMs) ms (\(spanFrames)f)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else if let hoverFrac = hoverFraction, controller.durationSeconds > 0.05 {
                        let hoverSec = hoverFrac * controller.durationSeconds
                        Text(timecodeMode.formatSingle(seconds: hoverSec, fps: Double(controller.nominalFrameRate)))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.65)
            )
        }
        .onAppear {
            loadWaveform()
        }
        .onChange(of: primaryURL) { _, _ in
            loadWaveform()
        }
        .onDisappear {
            waveformTask?.cancel()
            waveformTask = nil
        }
    }

    private var scrubberCanvas: some View {
        GeometryReader { geo in
            let w = max(1.0, geo.size.width)
            let h = max(1.0, geo.size.height)
            let dur = safeDuration

            ZStack(alignment: .leading) {
                // 1. Waveform bars (or sleek clean scrubber track if video is silent)
                Canvas { ctx, size in
                    let cw = size.width
                    let ch = size.height
                    let midY = ch * 0.52
                    let progressX = cw * playheadFraction

                    if !waveformPeaks.isEmpty && hasAudioTrack {
                        let count = waveformPeaks.count
                        let stepW = cw / CGFloat(max(1, count))
                        let barW = max(1.2, stepW * 0.66)
                        let maxBarH = ch * 0.66
                        for i in 0..<count {
                            let amp = CGFloat(max(0.06, min(1.0, waveformPeaks[i])))
                            let bh = max(2.5, maxBarH * amp)
                            let bx = CGFloat(i) * stepW + (stepW - barW) * 0.5
                            let rect = CGRect(x: bx, y: midY - bh * 0.5, width: barW, height: bh)
                            let played = (bx + barW * 0.5) <= progressX
                            let color: Color = played ? Color.accentColor.opacity(0.92) : Color.primary.opacity(0.24)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 0.8), with: .color(color))
                        }
                    } else {
                        // Clean track rail when silent or waveform still extracting
                        let trackH: CGFloat = 4.0
                        let trackRect = CGRect(x: 0, y: midY - trackH * 0.5, width: cw, height: trackH)
                        ctx.fill(Path(roundedRect: trackRect, cornerRadius: 2.0), with: .color(Color.primary.opacity(0.18)))
                        let fillRect = CGRect(x: 0, y: midY - trackH * 0.5, width: max(0, progressX), height: trackH)
                        ctx.fill(Path(roundedRect: fillRect, cornerRadius: 2.0), with: .color(Color.accentColor.opacity(0.92)))
                    }

                    // 2. Range marker horizontal highlight ribbons
                    for bm in controller.bookmarks where bm.isRange {
                        let x0 = cw * max(0.0, min(1.0, bm.timestampSeconds / dur))
                        let x1 = cw * max(0.0, min(1.0, (bm.endTimestampSeconds ?? bm.timestampSeconds) / dur))
                        let spanRect = CGRect(x: x0, y: 2, width: max(3, x1 - x0), height: 3.5)
                        ctx.fill(
                            Path(roundedRect: spanRect, cornerRadius: 1.5),
                            with: .color(bm.studioColor.swiftUIColor.opacity(0.75))
                        )
                    }

                    // 3. Orange I..O A-B Loop bracket band
                    if let a = controller.loopInSeconds {
                        let ax = cw * max(0.0, min(1.0, a / dur))
                        if let b = controller.loopOutSeconds, b > a + 0.02 {
                            let bx = cw * max(0.0, min(1.0, b / dur))
                            let band = CGRect(x: ax, y: 2, width: max(2, bx - ax), height: ch - 4)
                            ctx.fill(
                                Path(roundedRect: band, cornerRadius: 4),
                                with: .color(Color.orange.opacity(controller.isABLoopEnabled ? 0.22 : 0.11))
                            )
                            ctx.stroke(
                                Path(roundedRect: band, cornerRadius: 4),
                                with: .color(Color.orange.opacity(controller.isABLoopEnabled ? 0.85 : 0.45)),
                                lineWidth: 1.25
                            )
                        } else {
                            let inLine = CGRect(x: ax - 1, y: 2, width: 2, height: ch - 4)
                            ctx.fill(Path(inLine), with: .color(Color.orange.opacity(0.9)))
                        }
                    }

                    // 4. Hover scrub ghost hairline
                    if let hf = hoverFraction {
                        let hx = cw * max(0.0, min(1.0, hf))
                        ctx.fill(
                            Path(CGRect(x: hx - 0.5, y: 2, width: 1.0, height: ch - 4)),
                            with: .color(Color.primary.opacity(0.45))
                        )
                    }

                    // 5. Crisp 2pt playhead needle + top cap
                    let px = max(1, min(cw - 1, progressX))
                    ctx.fill(
                        Path(roundedRect: CGRect(x: px - 1.0, y: 2, width: 2.0, height: ch - 4), cornerRadius: 1.0),
                        with: .color(Color.white)
                    )
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: px - 3.5, y: 0, width: 7.0, height: 7.0)),
                        with: .color(Color.white)
                    )
                }
                .allowsHitTesting(false)

                // 6. Clickable Shot Marker Diamonds along top edge
                ForEach(controller.bookmarks) { bm in
                    let mx = w * max(0.0, min(1.0, bm.timestampSeconds / dur))
                    Button {
                        controller.seek(toSeconds: bm.timestampSeconds)
                        onSelectBookmark?(bm)
                    } label: {
                        Rectangle()
                            .fill(bm.studioColor.swiftUIColor)
                            .frame(width: 7, height: 7)
                            .overlay(Rectangle().strokeBorder(Color.white.opacity(0.85), lineWidth: 0.75))
                            .rotationEffect(.degrees(45))
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: max(7, min(w - 7, mx)), y: 8)
                    .help(
                        bm.note.isEmpty
                            ? "\(VideoOutboundExporter.formatSMPTE(seconds: bm.timestampSeconds, fps: Double(controller.nominalFrameRate))) · \(bm.label)"
                            : "\(VideoOutboundExporter.formatSMPTE(seconds: bm.timestampSeconds, fps: Double(controller.nominalFrameRate))) · \(bm.label)\n\(bm.note)"
                    )
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverFraction = max(0.0, min(1.0, Double(loc.x / w)))
                case .ended:
                    if !isScrubbing {
                        hoverFraction = nil
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        isScrubbing = true
                        let frac = max(0.0, min(1.0, Double(val.location.x / w)))
                        hoverFraction = frac
                        if controller.durationSeconds > 0.01 {
                            controller.seek(toSeconds: frac * controller.durationSeconds)
                        }
                    }
                    .onEnded { val in
                        isScrubbing = false
                        let frac = max(0.0, min(1.0, Double(val.location.x / w)))
                        if controller.durationSeconds > 0.01 {
                            controller.seek(toSeconds: frac * controller.durationSeconds)
                        }
                    }
            )
            .frame(width: w, height: h)
        }
    }

    private func loadWaveform() {
        waveformTask?.cancel()
        let key = itemId.isEmpty ? primaryURL.path : itemId
        if let warm = VideoWaveformExtractor.shared.cachedPeaks(for: key), !warm.isEmpty {
            waveformPeaks = warm
            hasAudioTrack = true
            isLoadingWaveform = false
            return
        }
        waveformPeaks = []
        isLoadingWaveform = true
        let targetURL = primaryURL
        waveformTask = Task {
            let res = await VideoWaveformExtractor.shared.extractPeaks(
                itemId: key,
                url: targetURL,
                barCount: VideoWaveformExtractor.defaultBarCount
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.waveformPeaks = res.peaks
                self.hasAudioTrack = res.hasAudioTrack
                self.isLoadingWaveform = false
            }
        }
    }
}
