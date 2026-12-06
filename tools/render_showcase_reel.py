#!/usr/bin/env python3
"""Trove Screen-Studio × Apple Keynote 60fps Showcase Video Compositor.

Takes the 8 real 60fps Retina clips recorded by `TroveVerify --record-showcase`
and composites a high-energy, beat-synced 1920x1080 @ 60fps launch sizzle reel:
  - Dynamic Screen-Studio continuous camera zooms & smooth focal pans
  - Floating macOS Liquid Glass window over animated dark studio backdrops
  - Native SF Pro / PingFang SC kinetic title cards & frosted glass HUD badges
    (rendered via macOS CoreGraphics/CoreText using system `swift`)
  - Snappy xfade transitions & beat-synced 124 BPM rapid-fire climax montage
  - Original synthesized 124 BPM modern electronic-tech soundtrack + whoosh/sub SFX

Strictly Python >= 3.10 standard library + system `swift` + `ffmpeg`.

Usage:
    python3 -X utf8 tools/render_showcase_reel.py [--clips work/demos/_reel_clips] [--out work/demos/Trove_Showcase_Reel_60fps.mp4]
"""

from __future__ import annotations

import argparse
import json
import math
import random
import struct
import subprocess
import tempfile
import time
import wave
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent

W = 1920
H = 1080
FPS = 60
BPM = 124.0
BEAT_SEC = 60.0 / BPM  # 0.48387s


# =============================================================================
# 1. Native Apple SF Pro / PingFang SC Graphic Overlay Renderer (via swift CG)
# =============================================================================

SWIFT_OVERLAY_RENDERER = r'''
import AppKit
import CoreGraphics
import CoreText
import Foundation

struct OverlaySpec: Decodable {
    let output: String
    let kind: String      // "intro", "outro", "hud", "flash_tag"
    let eyebrow: String?
    let title: String
    let subtitle: String?
    let accentHex: String?
    let pills: [String]?
}

func colorFromHex(_ hex: String, alpha: CGFloat = 1.0) -> NSColor {
    let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
    var val: UInt64 = 0
    Scanner(string: clean).scanHexInt64(&val)
    let r = CGFloat((val >> 16) & 0xFF) / 255.0
    let g = CGFloat((val >> 8) & 0xFF) / 255.0
    let b = CGFloat(val & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func makeContext(w: Int, h: Int) -> (NSBitmapImageRep, CGContext) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.setAllowsFontSmoothing(true)
    cg.setShouldSmoothFonts(true)
    return (rep, cg)
}

func drawCenteredText(_ text: String, font: NSFont, color: NSColor, centerY: CGFloat, maxWidth: CGFloat = 1720, tracking: CGFloat = 0.0) {
    let para = NSMutableParagraphStyle()
    para.alignment = .center
    para.lineSpacing = 6
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: para,
        .kern: tracking
    ]
    let attr = NSAttributedString(string: text, attributes: attrs)
    let sz = attr.boundingRect(with: NSSize(width: maxWidth, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
    let rect = NSRect(x: (1920.0 - maxWidth) * 0.5, y: centerY - sz.height * 0.5, width: maxWidth, height: sz.height + 8)
    attr.draw(in: rect)
}

func renderOverlay(_ spec: OverlaySpec) {
    let w = 1920, h = 1080
    let (rep, cg) = makeContext(w: w, h: h)
    let accent = colorFromHex(spec.accentHex ?? "#38BDF8")

    if spec.kind == "intro" || spec.kind == "outro" {
        // Deep studio radial gradient backdrop
        let cs = CGColorSpaceCreateDeviceRGB()
        let bgColors = [
            NSColor(srgbRed: 0.055, green: 0.075, blue: 0.145, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.022, green: 0.028, blue: 0.055, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
            cg.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: 960, y: 620), startRadius: 40,
                endCenter: CGPoint(x: 960, y: 540), endRadius: 1120,
                options: [.drawsAfterEndLocation]
            )
        }
        // Subtle glowing accent orb behind title
        let glowColors = [
            accent.withAlphaComponent(0.28).cgColor,
            accent.withAlphaComponent(0.0).cgColor
        ] as CFArray
        if let g2 = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
            cg.drawRadialGradient(
                g2,
                startCenter: CGPoint(x: 960, y: 590), startRadius: 10,
                endCenter: CGPoint(x: 960, y: 590), endRadius: 460,
                options: []
            )
        }

        // Eyebrow pill
        if let eb = spec.eyebrow, !eb.isEmpty {
            let ebFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .semibold)
            let ebAttr = NSAttributedString(string: eb, attributes: [
                .font: ebFont,
                .foregroundColor: accent.blended(withFraction: 0.35, of: .white) ?? accent,
                .kern: 2.4
            ])
            let ebSz = ebAttr.size()
            let pillW = ebSz.width + 52
            let pillH: CGFloat = 44
            let pillRect = CGRect(x: 960 - pillW * 0.5, y: 672, width: pillW, height: pillH)
            let path = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(NSColor(white: 1.0, alpha: 0.07).cgColor)
            cg.fillPath()
            cg.addPath(path)
            cg.setStrokeColor(accent.withAlphaComponent(0.55).cgColor)
            cg.setLineWidth(1.5)
            cg.strokePath()
            cg.restoreGState()
            ebAttr.draw(at: NSPoint(x: pillRect.minX + 26, y: pillRect.minY + (pillH - ebSz.height) * 0.5 + 1))
        }

        // Hero headline
        let titleFont = NSFont.systemFont(ofSize: spec.kind == "intro" ? 96 : 108, weight: .bold)
        drawCenteredText(spec.title, font: titleFont, color: NSColor(white: 0.98, alpha: 1.0), centerY: 560, tracking: -1.5)

        if let sub = spec.subtitle, !sub.isEmpty {
            let subFont = NSFont.systemFont(ofSize: 32, weight: .medium)
            drawCenteredText(sub, font: subFont, color: NSColor(white: 0.72, alpha: 1.0), centerY: 448, tracking: 0.4)
        }

        // Spec glass pills row
        if let pills = spec.pills, !pills.isEmpty {
            let pFont = NSFont.systemFont(ofSize: 20, weight: .semibold)
            let gap: CGFloat = 18
            let padX: CGFloat = 24
            let pH: CGFloat = 46
            var widths: [CGFloat] = []
            for p in pills {
                let s = NSAttributedString(string: p, attributes: [.font: pFont]).size()
                widths.append(s.width + padX * 2)
            }
            let totalW = widths.reduce(0, +) + gap * CGFloat(max(0, pills.count - 1))
            var curX = 960 - totalW * 0.5
            let curY: CGFloat = 318
            for (idx, p) in pills.enumerated() {
                let pw = widths[idx]
                let pr = CGRect(x: curX, y: curY, width: pw, height: pH)
                let pp = CGPath(roundedRect: pr, cornerWidth: pH * 0.5, cornerHeight: pH * 0.5, transform: nil)
                cg.saveGState()
                cg.addPath(pp)
                cg.setFillColor(NSColor(white: 1.0, alpha: 0.08).cgColor)
                cg.fillPath()
                cg.addPath(pp)
                cg.setStrokeColor(NSColor(white: 1.0, alpha: 0.18).cgColor)
                cg.setLineWidth(1.2)
                cg.strokePath()
                cg.restoreGState()
                let pa = NSAttributedString(string: p, attributes: [.font: pFont, .foregroundColor: NSColor(white: 0.92, alpha: 1.0)])
                let ps = pa.size()
                pa.draw(at: NSPoint(x: pr.minX + padX, y: pr.minY + (pH - ps.height) * 0.5 + 1))
                curX += pw + gap
            }
        }
    } else if spec.kind == "hud" {
        // Transparent overlay with sleek floating Liquid Glass bottom-left callout card
        let titleFont = NSFont.systemFont(ofSize: 30, weight: .bold)
        let subFont = NSFont.systemFont(ofSize: 18, weight: .medium)
        let ebFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)

        let tAttr = NSAttributedString(string: spec.title, attributes: [.font: titleFont, .foregroundColor: NSColor.white])
        let sAttr = NSAttributedString(string: spec.subtitle ?? "", attributes: [.font: subFont, .foregroundColor: NSColor(white: 0.80, alpha: 1.0)])
        let eAttr = NSAttributedString(string: (spec.eyebrow ?? "TROVE").uppercased(), attributes: [.font: ebFont, .foregroundColor: accent, .kern: 1.6])

        let contentW = max(tAttr.size().width, sAttr.size().width, eAttr.size().width)
        let cardW = min(1160.0, max(440.0, contentW + 96.0))
        let cardH: CGFloat = 114.0
        let cardRect = CGRect(x: 64, y: 46, width: cardW, height: cardH)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 24, cornerHeight: 24, transform: nil)

        // Soft drop shadow
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 32, color: NSColor(white: 0, alpha: 0.65).cgColor)
        cg.addPath(cardPath)
        cg.setFillColor(NSColor(srgbRed: 0.055, green: 0.068, blue: 0.105, alpha: 0.86).cgColor)
        cg.fillPath()
        cg.restoreGState()

        // Specular hairline border
        cg.saveGState()
        cg.addPath(cardPath)
        cg.setStrokeColor(NSColor(white: 1.0, alpha: 0.22).cgColor)
        cg.setLineWidth(1.5)
        cg.strokePath()

        // Glowing accent vertical pill on left
        let barRect = CGRect(x: cardRect.minX + 20, y: cardRect.minY + 20, width: 6, height: cardH - 40)
        let barPath = CGPath(roundedRect: barRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        cg.addPath(barPath)
        cg.setFillColor(accent.cgColor)
        cg.fillPath()
        cg.restoreGState()

        let textX = cardRect.minX + 42
        eAttr.draw(at: NSPoint(x: textX, y: cardRect.maxY - 30))
        tAttr.draw(at: NSPoint(x: textX, y: cardRect.maxY - 72))
        sAttr.draw(at: NSPoint(x: textX, y: cardRect.minY + 18))
    } else if spec.kind == "flash_tag" {
        // Big centered floating glass badge for rapid-fire beat-synced montage hits
        let tFont = NSFont.systemFont(ofSize: 44, weight: .bold)
        let tAttr = NSAttributedString(string: spec.title, attributes: [.font: tFont, .foregroundColor: NSColor.white, .kern: 0.6])
        let sz = tAttr.size()
        let pw = sz.width + 80
        let ph: CGFloat = 86
        let pr = CGRect(x: 960 - pw * 0.5, y: 74, width: pw, height: ph)
        let pp = CGPath(roundedRect: pr, cornerWidth: ph * 0.5, cornerHeight: ph * 0.5, transform: nil)

        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -8), blur: 28, color: NSColor(white: 0, alpha: 0.72).cgColor)
        cg.addPath(pp)
        cg.setFillColor(NSColor(srgbRed: 0.05, green: 0.06, blue: 0.10, alpha: 0.88).cgColor)
        cg.fillPath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(pp)
        cg.setStrokeColor(accent.withAlphaComponent(0.75).cgColor)
        cg.setLineWidth(2.2)
        cg.strokePath()
        cg.restoreGState()

        tAttr.draw(at: NSPoint(x: pr.minX + 40, y: pr.minY + (ph - sz.height) * 0.5 + 2))
    }

    let png = rep.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: spec.output))
}

let jsonPath = CommandLine.arguments[1]
let data = try! Data(contentsOf: URL(fileURLWithPath: jsonPath))
let specs = try! JSONDecoder().decode([OverlaySpec].self, from: data)
for s in specs {
    renderOverlay(s)
}
'''


def render_overlays_via_swift(specs: list[dict[str, Any]], work_dir: Path) -> None:
    """Batch-render all Apple SF Pro / PingFang SC PNG overlays in one fast swift execution."""
    swift_src = work_dir / "render_overlays.swift"
    spec_json = work_dir / "overlays.json"
    swift_src.write_text(SWIFT_OVERLAY_RENDERER, encoding="utf-8")
    spec_json.write_text(json.dumps(specs, ensure_ascii=False, indent=2), encoding="utf-8")
    subprocess.run(["swift", str(swift_src), str(spec_json)], check=True)


# =============================================================================
# 2. Original 124 BPM Modern Electronic-Tech Soundtrack + Beat-Synced SFX
# =============================================================================

def synthesize_sizzle_soundtrack(
    dst_wav: Path,
    *,
    duration_sec: float,
    transition_times: list[float],
    climax_start: float,
    outro_start: float,
    sample_rate: int = 48000,
) -> Path:
    """Synthesize a crisp, punchy 124 BPM Apple-Keynote/Linear-style electronic tech track
    with sidechained synth chords, rolling bass, 16th-note arpeggio, tight drums, and transition whooshes."""
    n = int(round(duration_sec * sample_rate))
    buf_l = [0.0] * n
    buf_r = [0.0] * n
    rng = random.Random(2026)

    # Chord progression in A minor (Am9 -> Fmaj9 -> Cmaj9 -> G6), 4 beats per chord
    chords = [
        (220.00, 261.63, 329.63, 392.00, 493.88),  # Am9
        (174.61, 220.00, 261.63, 329.63, 392.00),  # Fmaj9
        (130.81, 196.00, 246.94, 293.66, 329.63),  # Cmaj9
        (196.00, 246.94, 293.66, 329.63, 440.00),  # G6
    ]
    bass_roots = (55.0, 43.65, 65.41, 49.00)  # A1, F1, C2, G1
    arp_notes = (220.0, 261.63, 329.63, 440.0, 523.25, 493.88, 392.0, 329.63)

    step16 = BEAT_SEC * 0.25
    bar_sec = BEAT_SEC * 4.0

    # Precompute white noise for hats/whooshes (fast)
    pink_state = 0.0

    for i in range(n):
        t = i / sample_rate
        # Master envelope (clean intro ramp + smooth outro tail)
        master = 1.0
        if t < 0.35:
            master = t / 0.35
        elif t > duration_sec - 2.2:
            master = max(0.0, (duration_sec - t) / 2.2) ** 1.4

        in_intro = t < 2.2
        in_climax = climax_start <= t < outro_start
        in_outro = t >= outro_start

        beat_pos = t % BEAT_SEC
        bar_idx = int(t / bar_sec)
        chord_idx = bar_idx % len(chords)
        step_idx = int(t / step16)
        step_pos = t % step16

        # Sidechain pump envelope synced to kick
        sidechain = 1.0 if (in_intro or in_outro) else (0.32 + 0.68 * min(1.0, (beat_pos / 0.14) ** 0.7))

        # 1) Lush stereo synth pad chord
        pad_l = pad_r = 0.0
        ch = chords[chord_idx]
        pad_gain = 0.13 if not in_climax else 0.16
        if in_outro:
            pad_gain *= max(0.25, 1.0 - (t - outro_start) / 3.8)
        for ci, freq in enumerate(ch):
            ph = 2.0 * math.pi * freq * t
            det = 2.0 * math.pi * (freq * 1.0025) * t + ci * 0.7
            w = 0.22 / (1.0 + 0.18 * ci)
            pad_l += (math.sin(ph) + 0.22 * math.sin(2.0 * ph)) * w
            pad_r += (math.sin(det) + 0.22 * math.sin(2.0 * det)) * w
        pad_l *= pad_gain * sidechain
        pad_r *= pad_gain * sidechain

        # 2) Rolling sub + mid bass (active after intro until outro)
        bass = 0.0
        if not in_intro and not in_outro:
            bf = bass_roots[chord_idx]
            if (step_idx % 4) in (0, 2, 3):
                benv = math.exp(-step_pos * 8.5)
                bass = (0.68 * math.sin(2.0 * math.pi * bf * t) + 0.28 * math.sin(4.0 * math.pi * bf * t)) * benv * (0.30 if in_climax else 0.24)

        # 3) Plucky 16th-note crystalline arpeggio
        arp_l = arp_r = 0.0
        if not in_outro and (not in_intro or t > 1.0):
            af = arp_notes[(step_idx + chord_idx * 2) % len(arp_notes)] * (2.0 if in_climax and (step_idx % 8 == 7) else 1.0)
            aenv = math.exp(-step_pos * (14.0 if not in_climax else 11.0))
            aval = (math.sin(2.0 * math.pi * af * t) + 0.30 * math.sin(4.0 * math.pi * af * t)) * aenv * (0.14 if in_climax else 0.10)
            pan = 0.5 + 0.42 * math.sin(step_idx * 0.85)
            arp_l = aval * (1.0 - pan * 0.45)
            arp_r = aval * (0.55 + pan * 0.45)

        # 4) Tight electronic drums (Kick on 4-on-the-floor, Clap on 2&4, crisp 16th hi-hats)
        kick = clap = hat = 0.0
        white = rng.random() * 2.0 - 1.0
        pink_state = 0.92 * pink_state + 0.08 * white
        if not in_intro and not in_outro:
            # Punchy 4-on-the-floor kick
            kf = 148.0 * math.exp(-beat_pos * 34.0) + 45.0
            kick = math.sin(2.0 * math.pi * kf * beat_pos) * math.exp(-beat_pos * 13.5) * (0.48 if in_climax else 0.38)
            # Crisp snare/clap on beats 2 & 4
            beat_in_bar = int(t / BEAT_SEC) % 4
            if beat_in_bar in (1, 3):
                clap = (white * 0.55 + math.sin(2.0 * math.pi * 210.0 * beat_pos) * 0.25) * math.exp(-beat_pos * 24.0) * (0.20 if in_climax else 0.15)
            # Crisp hi-hat
            accent_hat = 1.0 if (step_idx % 4 == 2) else 0.45
            hat = (white - pink_state) * math.exp(-step_pos * 62.0) * 0.11 * accent_hat

        # 5) Transition whoosh & sub-impact SFX aligned to every chapter cut!
        sfx_l = sfx_r = 0.0
        for tt in transition_times:
            dt = t - tt
            if -0.24 <= dt <= 0.22:
                # Filtered swoosh centered on cut
                w_env = math.exp(-((dt / 0.11) ** 2))
                sweep_f = 320.0 + 1800.0 * ((dt + 0.24) / 0.46)
                sw = (pink_state * 0.45 + math.sin(2.0 * math.pi * sweep_f * t) * 0.12) * w_env * 0.24
                sfx_l += sw * 0.92
                sfx_r += sw * 1.08
            if 0.0 <= dt <= 0.35:
                # Subtle tactile sub pop right on the beat cut
                pop = math.sin(2.0 * math.pi * (95.0 * math.exp(-dt * 12.0) + 42.0) * dt) * math.exp(-dt * 10.0) * 0.20
                sfx_l += pop
                sfx_r += pop

        l = (pad_l + bass + arp_l + kick + clap * 0.92 + hat * 0.85 + sfx_l) * master
        r = (pad_r + bass + arp_r + kick + clap * 1.08 + hat * 1.15 + sfx_r) * master
        # Soft-clip limiter for loud, clean commercial loudness without harsh clipping
        buf_l[i] = math.tanh(l * 1.18)
        buf_r[i] = math.tanh(r * 1.18)

    raw = bytearray(n * 4)
    for i in range(n):
        struct.pack_into("<hh", raw, i * 4, int(buf_l[i] * 30500), int(buf_r[i] * 30500))

    dst_wav.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(dst_wav), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(bytes(raw))
    return dst_wav


# =============================================================================
# 3. Screen-Studio Dynamic Camera + Studio Frame Clip Processor (60fps ffmpeg)
# =============================================================================

def _probe_duration(path: Path) -> float:
    r = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", str(path)],
        capture_output=True, text=True, check=True,
    )
    return float(r.stdout.strip())


def render_title_card_clip(png_path: Path, dst_mp4: Path, duration: float, zoom_in: bool = True) -> Path:
    """Animate a crisp 1920x1080 SF Pro title card with subtle kinetic scale drift at 60fps."""
    frames = max(30, int(round(duration * FPS)))
    if zoom_in:
        z_expr = f"1.0+0.055*(on/{frames})"
    else:
        z_expr = f"1.055-0.055*(on/{frames})"
    vf = (
        f"scale=2112:1188,"
        f"zoompan=z='{z_expr}':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d={frames}:s={W}x{H}:fps={FPS},"
        f"format=yuv420p"
    )
    subprocess.run([
        "ffmpeg", "-y", "-v", "error",
        "-loop", "1", "-i", str(png_path),
        "-vf", vf, "-t", f"{duration:.3f}", "-r", str(FPS),
        "-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p",
        str(dst_mp4),
    ], check=True)
    return dst_mp4


def render_camera_segment(
    src_mov: Path,
    hud_png: Path,
    dst_mp4: Path,
    *,
    start_sec: float,
    duration: float,
    speed: float = 1.0,
    zoom_start: float = 1.0,
    zoom_peak: float = 1.48,
    zoom_end: float = 1.06,
    focus_x: float = 0.50,
    focus_y: float = 0.50,
    bg_hex: str = "0x090D18",
    show_hud_after: float = 0.18,
    hud_fade_out: float = 0.35,
) -> Path:
    """Take a real 60fps Retina app clip and apply true Screen-Studio camera choreography:
    - Smooth ease-in-out zoom curve: zoom_start -> zoom_peak -> zoom_end focusing on (focus_x, focus_y)
    - Crisp 1920x1080 @ 60fps scaling with lanczos
    - Animated Liquid Glass HUD callout overlay with smooth alpha fade-in / fade-out
    """
    src_dur = _probe_duration(src_mov)
    # Clamp start_sec so we never run past end of source clip
    needed_src = duration * speed
    eff_start = max(0.0, min(start_sec, max(0.0, src_dur - needed_src - 0.1)))

    # Smooth Screen-Studio bell/ease camera zoom expression via `zoompan` with `d=1`
    # (1 output frame per 60fps input frame, using `in` = input frame index!).
    # Phase 1 (0..0.40): smooth ease-in-out zoom_start -> zoom_peak
    # Phase 2 (0.40..0.72): subtle organic breathing drift around zoom_peak
    # Phase 3 (0.72..1.0): smooth pull-back zoom_peak -> zoom_end
    D = max(0.5, duration)
    N = max(12.0, D * FPS)
    u = f"min(1,max(0,in/{N:.2f}))"
    p1 = f"min(1,max(0,{u}/0.40))"
    e1 = f"({p1}*{p1}*(3-2*{p1}))"
    p3 = f"min(1,max(0,({u}-0.72)/0.28))"
    e3 = f"({p3}*{p3}*(3-2*{p3}))"
    z_expr = (
        f"if(lt({u},0.40),"
        f"{zoom_start:.4f}+({zoom_peak - zoom_start:.4f})*{e1},"
        f"if(lt({u},0.72),"
        f"{zoom_peak:.4f}+0.03*sin(({u}-0.40)*11.0),"
        f"{zoom_peak:.4f}+({zoom_end - zoom_peak:.4f})*{e3}))"
    )
    # Pan target smoothly drifts from center (0.5, 0.5) toward (focus_x, focus_y) as zoom increases
    pan_w = f"min(1,max(0,(zoom-1.0)/0.35))"
    x_expr = f"max(0,min(iw-iw/zoom,(0.5+({focus_x - 0.5:.4f})*{pan_w})*iw-(iw/zoom/2)))"
    y_expr = f"max(0,min(ih-ih/zoom,(0.5+({focus_y - 0.5:.4f})*{pan_w})*ih-(ih/zoom/2)))"

    # Smooth HUD overlay alpha fade in + fade out
    fade_out_start = max(show_hud_after + 0.3, D - hud_fade_out)
    pts_filter = f"setpts=(PTS-STARTPTS)/{speed:.4f}," if abs(speed - 1.0) > 0.01 else "setpts=PTS-STARTPTS,"

    fc = (
        f"[0:v]{pts_filter}fps={FPS},"
        # Place crisp Retina window cleanly inside 2400x1350 studio backdrop (soft bezel margin!)
        f"scale=2240:1260:force_original_aspect_ratio=decrease:flags=lanczos,"
        f"pad=2400:1350:(ow-iw)/2:(oh-ih)/2:color={bg_hex},"
        f"eq=contrast=1.03:saturation=1.07,"
        f"zoompan=z='{z_expr}':x='{x_expr}':y='{y_expr}':d=1:s={W}x{H}:fps={FPS}[cam];"
        f"[1:v]format=rgba,fade=t=in:st={show_hud_after:.3f}:d=0.28:alpha=1,"
        f"fade=t=out:st={fade_out_start:.3f}:d={hud_fade_out:.3f}:alpha=1[hud];"
        f"[cam][hud]overlay=0:0:shortest=1,format=yuv420p[out]"
    )

    subprocess.run([
        "ffmpeg", "-y", "-v", "error",
        "-ss", f"{eff_start:.3f}", "-t", f"{needed_src + 0.35:.3f}", "-i", str(src_mov),
        "-loop", "1", "-t", f"{D + 0.1:.3f}", "-i", str(hud_png),
        "-filter_complex", fc,
        "-map", "[out]", "-t", f"{D:.3f}", "-r", str(FPS),
        "-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p",
        str(dst_mp4),
    ], check=True)
    return dst_mp4


def render_rapid_montage_hit(
    src_mov: Path,
    tag_png: Path,
    dst_mp4: Path,
    *,
    start_sec: float,
    duration: float = BEAT_SEC,
    zoom_from: float = 1.12,
    zoom_to: float = 1.42,
    focus_x: float = 0.5,
    focus_y: float = 0.5,
) -> Path:
    """Render a punchy 1-beat (~0.48s) dynamic zoom hit for the climax montage."""
    src_dur = _probe_duration(src_mov)
    eff_start = max(0.0, min(start_sec, max(0.0, src_dur - duration - 0.1)))
    N = max(6.0, duration * FPS)
    u = f"min(1,max(0,in/{N:.2f}))"
    ease = f"(1-pow(1-{u},3))"
    z = f"({zoom_from:.4f}+({zoom_to - zoom_from:.4f})*{ease})"
    x_expr = f"max(0,min(iw-iw/zoom,{focus_x:.3f}*iw-(iw/zoom/2)))"
    y_expr = f"max(0,min(ih-ih/zoom,{focus_y:.3f}*ih-(ih/zoom/2)))"

    fc = (
        f"[0:v]setpts=PTS-STARTPTS,fps={FPS},"
        f"scale=2280:1282:force_original_aspect_ratio=decrease:flags=lanczos,"
        f"pad=2400:1350:(ow-iw)/2:(oh-ih)/2:color=0x070A12,"
        f"eq=contrast=1.05:saturation=1.10,"
        f"zoompan=z='{z}':x='{x_expr}':y='{y_expr}':d=1:s={W}x{H}:fps={FPS}[cam];"
        f"[1:v]format=rgba[tag];"
        f"[cam][tag]overlay=0:0:shortest=1,format=yuv420p[out]"
    )
    subprocess.run([
        "ffmpeg", "-y", "-v", "error",
        "-ss", f"{eff_start:.3f}", "-t", f"{duration + 0.25:.3f}", "-i", str(src_mov),
        "-loop", "1", "-t", f"{duration + 0.1:.3f}", "-i", str(tag_png),
        "-filter_complex", fc,
        "-map", "[out]", "-t", f"{duration:.3f}", "-r", str(FPS),
        "-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p",
        str(dst_mp4),
    ], check=True)
    return dst_mp4


# =============================================================================
# 4. Master Timeline Assembly (xfade Transitions + Beat-Synced Soundtrack)
# =============================================================================

def concat_with_xfade(
    segments: list[tuple[Path, float, str]],
    dst_video_only: Path,
) -> tuple[float, list[float]]:
    """Chain all segments with snappy xfade transitions (0.28s for chapters, 0.0s hard-cut for montage).
    Returns (total_duration_sec, list_of_cut_timestamps_sec)."""
    if len(segments) == 1:
        subprocess.run(["cp", str(segments[0][0]), str(dst_video_only)], check=True)
        return (_probe_duration(segments[0][0]), [])

    inputs: list[str] = []
    durs: list[float] = []
    for p, _, _ in segments:
        inputs.extend(["-i", str(p)])
        durs.append(_probe_duration(p))

    fc_parts: list[str] = []
    for i in range(len(segments)):
        fc_parts.append(f"[{i}:v]fps={FPS},settb=AVTB,setpts=PTS-STARTPTS[s{i}]")

    cur_label = "s0"
    cur_total = durs[0]
    cut_times: list[float] = []

    for i in range(1, len(segments)):
        _, xdur, xtype = segments[i]
        out_label = f"v{i}"
        if xdur > 0.01 and xtype != "cut":
            offset = max(0.05, cur_total - xdur)
            cut_times.append(offset + xdur * 0.5)
            fc_parts.append(
                f"[{cur_label}][s{i}]xfade=transition={xtype}:duration={xdur:.3f}:offset={offset:.3f},settb=AVTB[{out_label}]"
            )
            cur_total = offset + durs[i]
        else:
            cut_times.append(cur_total)
            fc_parts.append(f"[{cur_label}][s{i}]concat=n=2:v=1:a=0,settb=AVTB[{out_label}]")
            cur_total += durs[i]
        cur_label = out_label

    fc_parts.append(f"[{cur_label}]format=yuv420p[vfinal]")
    subprocess.run([
        "ffmpeg", "-y", "-v", "error",
        *inputs,
        "-filter_complex", ";".join(fc_parts),
        "-map", "[vfinal]", "-r", str(FPS),
        "-c:v", "libx264", "-preset", "medium", "-crf", "16", "-pix_fmt", "yuv420p",
        str(dst_video_only),
    ], check=True)
    return (cur_total, cut_times)


def main() -> int:
    ap = argparse.ArgumentParser(description="Compose Trove 60fps Screen-Studio Showcase Video.")
    ap.add_argument("--clips", default=str(REPO_ROOT / "work" / "demos" / "_reel_clips"), help="Recorded 60fps raw clips dir")
    ap.add_argument("--out", default=str(REPO_ROOT / "work" / "demos" / "Trove_Showcase_Reel_60fps.mp4"), help="Final MP4 output path")
    args = ap.parse_args()

    clips_dir = Path(args.clips).resolve()
    out_mp4 = Path(args.out).resolve()
    out_mp4.parent.mkdir(parents=True, exist_ok=True)

    c1 = clips_dir / "01_brand_metal_wall_zoom.mov"
    c2 = clips_dir / "02_font_tryout_wall.mov"
    c3 = clips_dir / "03_atoms_book_moodboard_bosskey.mov"
    c4 = clips_dir / "04_cinema_video_filmstrip.mov"
    c5 = clips_dir / "05_lut_wall_and_audio_strip.mov"
    c6 = clips_dir / "06_3d_pbr_hdri_aigc.mov"
    c7 = clips_dir / "07_metal_glsl_shaders_live.mov"
    c8 = clips_dir / "08_inplace_photo_raw_exif.mov"

    for c in (c1, c2, c3, c4, c5, c6, c7, c8):
        if not c.exists():
            raise FileNotFoundError(f"Missing recorded clip: {c}")

    t0 = time.time()
    with tempfile.TemporaryDirectory() as td:
        work = Path(td)
        ov_dir = work / "overlays"
        seg_dir = work / "segments"
        ov_dir.mkdir()
        seg_dir.mkdir()

        print("=== [1/4] Rendering Native SF Pro / PingFang SC Glass Overlays ===")
        overlay_specs = [
            {
                "output": str(ov_dir / "intro.png"),
                "kind": "intro",
                "eyebrow": "TROVE 0.8.5  ·  NATIVE macOS APPLE SILICON",
                "title": "全资产。一镜到底。",
                "subtitle": "120Hz Metal 引擎 × 8 大资产域 × 15 路多模态舞台",
                "accentHex": "#38BDF8",
                "pills": ["Swift + Metal + Rust", "零 Python 依赖", "三模存储反锁死", "原生 MCP 2.0"],
            },
            {
                "output": str(ov_dir / "outro.png"),
                "kind": "outro",
                "eyebrow": "BUILT FOR EXTREME CRAFT & SPEED",
                "title": "Trove",
                "subtitle": "你的本地视觉、影视、声音、3D 与 AI 资产中枢",
                "accentHex": "#F97316",
                "pills": ["500k 零卡顿", "Display P3 + HDR", "In-Place 零污染", "隐私隔离 NO_MCP"],
            },
            {
                "output": str(ov_dir / "hud_01.png"),
                "kind": "hud",
                "eyebrow": "01 · 120HZ METAL ENGINE",
                "title": "丝滑缩放 · 布局瞬切 · ⌘K 闪跳",
                "subtitle": "瀑布流 / 网格 / 等高实时切换 · O(Δ) 零卡顿 120Hz 渲染",
                "accentHex": "#E8522E",
            },
            {
                "output": str(ov_dir / "hud_02.png"),
                "kind": "hud",
                "eyebrow": "02 · TYPOGRAPHY LENS",
                "title": "字体试字墙 · 实时输入预览",
                "subtitle": "OpenType 家族自动聚合 · 中英文 Slogan 全局实时渲染与字号缩放",
                "accentHex": "#A78BFA",
            },
            {
                "output": str(ov_dir / "hud_03.png"),
                "kind": "hud",
                "eyebrow": "03 · DESIGN ATOMS & PRIVACY",
                "title": "OKLCH 色板 · 120Hz 缓动 · 情绪板 · 老板键",
                "subtitle": "WCAG 对比矩阵 · 弹簧曲线试玩 · 情绪板排墙 · ⌘⇧H 一键全局隐私遮罩",
                "accentHex": "#F59E0B",
            },
            {
                "output": str(ov_dir / "hud_04.png"),
                "kind": "hud",
                "eyebrow": "04 · INDEPENDENT VIDEO MODE",
                "title": "视频审片墙 × 5 帧胶片条带",
                "subtitle": "mode=7 胶片条带快览 · 60fps 升格筛选 · Kodi .nfo 侧车与时间轴标记",
                "accentHex": "#38BDF8",
            },
            {
                "output": str(ov_dir / "hud_05.png"),
                "kind": "hud",
                "eyebrow": "05 · 3D LUT WALL & AUDIO STUDIO",
                "title": "3D LUT 实时 GPU 滤镜墙 × 4 轨 Stems",
                "subtitle": "17³ .cube 全墙实时调色 · 分屏卷帘对比 · 声波条带悬停试听与分轨检视",
                "accentHex": "#34D399",
            },
            {
                "output": str(ov_dir / "hud_06.png"),
                "kind": "hud",
                "eyebrow": "06 · SPATIAL 3D · PBR · AIGC",
                "title": "3D 雕塑 · 5 贴图 PBR 材质球 · HDRI · Prompt",
                "subtitle": "GLB 交互检视 · PBR 通道拆解 · 360° IBL 光照 · 参数化 Prompt 与 ComfyUI",
                "accentHex": "#22D3EE",
            },
            {
                "output": str(ov_dir / "hud_07.png"),
                "kind": "hud",
                "eyebrow": "07 · LIVE METAL / GLSL SANDBOX",
                "title": "60fps Metal & GLSL 着色器安全沙箱",
                "subtitle": "128×128 GPU 金丝雀熔断 · 循环守卫注入 · 液态玻璃 / 极光 / 赛博网格实时跑",
                "accentHex": "#F472B6",
            },
            {
                "output": str(ov_dir / "hud_08.png"),
                "kind": "hud",
                "eyebrow": "08 · ZERO-POLLUTION IN-PLACE",
                "title": "原位文件夹零污染 · RAW+JPG 自动配对",
                "subtitle": "0 字节私有文件写入 · Leica / Hasselblad EXIF 筛选 · 物理目录与虚拟合集共存",
                "accentHex": "#FB923C",
            },
            # Rapid-fire climax flash badges
            {"output": str(ov_dir / "tag_1.png"), "kind": "flash_tag", "title": "120Hz 瀑布流缩放", "accentHex": "#E8522E"},
            {"output": str(ov_dir / "tag_2.png"), "kind": "flash_tag", "title": "字体试字墙", "accentHex": "#A78BFA"},
            {"output": str(ov_dir / "tag_3.png"), "kind": "flash_tag", "title": "120Hz 弹簧曲线", "accentHex": "#F59E0B"},
            {"output": str(ov_dir / "tag_4.png"), "kind": "flash_tag", "title": "5 帧胶片条带", "accentHex": "#38BDF8"},
            {"output": str(ov_dir / "tag_5.png"), "kind": "flash_tag", "title": "3D LUT 实时 GPU", "accentHex": "#FB923C"},
            {"output": str(ov_dir / "tag_6.png"), "kind": "flash_tag", "title": "4 轨 Audio Stems", "accentHex": "#34D399"},
            {"output": str(ov_dir / "tag_7.png"), "kind": "flash_tag", "title": "3D 雕塑 × PBR 球", "accentHex": "#22D3EE"},
            {"output": str(ov_dir / "tag_8.png"), "kind": "flash_tag", "title": "60fps Metal Shader", "accentHex": "#F472B6"},
            {"output": str(ov_dir / "tag_9.png"), "kind": "flash_tag", "title": "⌘⇧H 老板键隐私盾", "accentHex": "#F43F5E"},
            {"output": str(ov_dir / "tag_10.png"), "kind": "flash_tag", "title": "In-Place 原位零污染", "accentHex": "#60A5FA"},
        ]
        render_overlays_via_swift(overlay_specs, work)

        print("=== [2/4] Rendering Dynamic Screen-Studio Camera Segments (60fps) ===")
        segments: list[tuple[Path, float, str]] = []

        # 0. Intro Hero Title Card (2.4s)
        s_intro = render_title_card_clip(ov_dir / "intro.png", seg_dir / "00_intro.mp4", duration=2.40, zoom_in=True)
        segments.append((s_intro, 0.0, "cut"))

        # 1. Brand Metal Wall Zoom + Scroll + Layout Morph (5.8s, 1.4x snappy speed)
        s01 = render_camera_segment(
            c1, ov_dir / "hud_01.png", seg_dir / "01_brand.mp4",
            start_sec=0.2, duration=5.8, speed=1.42,
            zoom_start=1.02, zoom_peak=1.48, zoom_end=1.08, focus_x=0.56, focus_y=0.46,
        )
        segments.append((s01, 0.28, "zoomin"))

        # 2. Font Tryout Wall Live Slogan Typing (4.4s, zoomed straight into top slogan & font rows!)
        s02 = render_camera_segment(
            c2, ov_dir / "hud_02.png", seg_dir / "02_font.mp4",
            start_sec=0.3, duration=4.4, speed=1.22,
            zoom_start=1.05, zoom_peak=1.58, zoom_end=1.12, focus_x=0.56, focus_y=0.30,
        )
        segments.append((s02, 0.26, "slideleft"))

        # 3. Design Atoms (Palette + Spring Easing) + Moodboard + Boss Key (6.4s)
        s03 = render_camera_segment(
            c3, ov_dir / "hud_03.png", seg_dir / "03_atoms.mp4",
            start_sec=0.4, duration=6.4, speed=1.45,
            zoom_start=1.04, zoom_peak=1.46, zoom_end=1.02, focus_x=0.52, focus_y=0.46,
        )
        segments.append((s03, 0.26, "smoothleft"))

        # 4. Cinema Video Wall -> 5-Frame Filmstrip (mode=7) -> Motion Stage (5.6s)
        s04 = render_camera_segment(
            c4, ov_dir / "hud_04.png", seg_dir / "04_video.mp4",
            start_sec=0.6, duration=5.6, speed=1.28,
            zoom_start=1.02, zoom_peak=1.54, zoom_end=1.08, focus_x=0.54, focus_y=0.44,
        )
        segments.append((s04, 0.28, "zoomin"))

        # 5. 3D LUT GPU Wall + Split-Wipe + Audio Waveform Strip + 4-Track Stems (6.2s)
        s05 = render_camera_segment(
            c5, ov_dir / "hud_05.png", seg_dir / "05_lut_audio.mp4",
            start_sec=0.3, duration=6.2, speed=1.35,
            zoom_start=1.04, zoom_peak=1.52, zoom_end=1.08, focus_x=0.54, focus_y=0.48,
        )
        segments.append((s05, 0.26, "slideleft"))

        # 6. 3D GLB + 5-Map PBR Sphere + 360° HDRI + Prompt/ComfyUI (6.4s)
        s06 = render_camera_segment(
            c6, ov_dir / "hud_06.png", seg_dir / "06_3d_pbr.mp4",
            start_sec=0.3, duration=6.4, speed=1.46,
            zoom_start=1.05, zoom_peak=1.55, zoom_end=1.10, focus_x=0.52, focus_y=0.48,
        )
        segments.append((s06, 0.28, "zoomin"))

        # 7. 60fps Live Metal & GLSL Shaders (5.8s — deep immersive zoom into live GPU shaders!)
        s07 = render_camera_segment(
            c7, ov_dir / "hud_07.png", seg_dir / "07_shaders.mp4",
            start_sec=0.3, duration=5.8, speed=1.42,
            zoom_start=1.10, zoom_peak=1.68, zoom_end=1.15, focus_x=0.50, focus_y=0.48,
        )
        segments.append((s07, 0.26, "smoothleft"))

        # 8. In-Place Zero-Pollution Photography & Leica EXIF (4.6s)
        s08 = render_camera_segment(
            c8, ov_dir / "hud_08.png", seg_dir / "08_inplace.mp4",
            start_sec=0.3, duration=4.6, speed=1.35,
            zoom_start=1.04, zoom_peak=1.48, zoom_end=1.06, focus_x=0.58, focus_y=0.46,
        )
        segments.append((s08, 0.26, "slideleft"))

        # 9. Rapid-Fire Beat-Synced Climax Montage (10 hits x 0.484s = 4.84s of pure adrenaline!)
        montage_specs = [
            (c1, ov_dir / "tag_1.png", 1.2, 1.18, 1.56, 0.55, 0.45),
            (c2, ov_dir / "tag_2.png", 2.8, 1.22, 1.62, 0.56, 0.34),
            (c3, ov_dir / "tag_3.png", 3.0, 1.18, 1.54, 0.50, 0.48),
            (c4, ov_dir / "tag_4.png", 2.8, 1.16, 1.52, 0.54, 0.44),
            (c5, ov_dir / "tag_5.png", 0.8, 1.18, 1.56, 0.54, 0.44),
            (c5, ov_dir / "tag_6.png", 7.2, 1.16, 1.52, 0.52, 0.50),
            (c6, ov_dir / "tag_7.png", 3.0, 1.22, 1.62, 0.50, 0.48),
            (c7, ov_dir / "tag_8.png", 4.8, 1.26, 1.68, 0.50, 0.48),
            (c3, ov_dir / "tag_9.png", 8.5, 1.12, 1.44, 0.50, 0.50),
            (c8, ov_dir / "tag_10.png", 3.2, 1.16, 1.52, 0.55, 0.46),
        ]
        for idx, (src, tag_p, st, zf, zt, fx, fy) in enumerate(montage_specs, start=1):
            mp = render_rapid_montage_hit(
                src, tag_p, seg_dir / f"09_hit_{idx:02d}.mp4",
                start_sec=st, duration=BEAT_SEC, zoom_from=zf, zoom_to=zt, focus_x=fx, focus_y=fy,
            )
            segments.append((mp, 0.0, "cut"))

        # 10. Outro Keynote Card (3.4s)
        s_outro = render_title_card_clip(ov_dir / "outro.png", seg_dir / "10_outro.mp4", duration=3.40, zoom_in=False)
        segments.append((s_outro, 0.35, "fadeblack"))

        print("=== [3/4] Assembling 60fps Master Timeline with xfade Transitions ===")
        video_only = work / "master_video_only.mp4"
        total_dur, cut_times = concat_with_xfade(segments, video_only)
        climax_start = cut_times[8] if len(cut_times) > 8 else total_dur - 8.5
        outro_start = cut_times[-1] if cut_times else total_dur - 3.4
        print(f"  -> Master duration: {total_dur:.2f}s (climax @ {climax_start:.2f}s, outro @ {outro_start:.2f}s)")

        print("=== [4/4] Synthesizing 124 BPM Electronic-Tech Soundtrack + SFX & Muxing ===")
        bgm_wav = synthesize_sizzle_soundtrack(
            work / "soundtrack_124bpm.wav",
            duration_sec=total_dur + 0.1,
            transition_times=cut_times,
            climax_start=climax_start,
            outro_start=outro_start,
        )
        subprocess.run([
            "ffmpeg", "-y", "-v", "error",
            "-i", str(video_only),
            "-i", str(bgm_wav),
            "-map", "0:v:0", "-map", "1:a:0",
            "-c:v", "copy",
            "-c:a", "aac", "-b:a", "256k", "-ar", "48000",
            "-shortest", "-movflags", "+faststart",
            str(out_mp4),
        ], check=True)

    size_mb = out_mp4.stat().st_size / (1024 * 1024)
    print(f"\nDONE! Rendered {out_mp4} ({size_mb:.1f} MiB, {total_dur:.1f}s, 1920x1080 @ 60fps) in {time.time() - t0:.1f}s!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
