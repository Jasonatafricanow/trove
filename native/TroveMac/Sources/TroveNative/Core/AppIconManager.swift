import AppKit
import CoreGraphics
import Foundation

/// Selectable Trove macOS application icon styles exposed in General Settings.
/// Default is `.emerald` (G1 冰种祖母绿), matching the bundled `AppIcon.icns` & `Assets.car`.
enum AppIconStyle: String, CaseIterable, Identifiable, Sendable {
    case emerald
    case tourmaline
    case jade
    case seaGlass
    case deepEmerald
    case prismIndigo
    case obsidian

    var id: String { rawValue }

    var label: String {
        switch self {
        case .emerald:
            return TroveL10n.t("settings.app_icon.style.emerald", fallback: "冰种祖母绿")
        case .tourmaline:
            return TroveL10n.t("settings.app_icon.style.tourmaline", fallback: "碧玺翠青")
        case .jade:
            return TroveL10n.t("settings.app_icon.style.jade", fallback: "帝王翡翠")
        case .seaGlass:
            return TroveL10n.t("settings.app_icon.style.sea_glass", fallback: "冰透琉璃")
        case .deepEmerald:
            return TroveL10n.t("settings.app_icon.style.deep_emerald", fallback: "穆佐深翠")
        case .prismIndigo:
            return TroveL10n.t("settings.app_icon.style.prism_indigo", fallback: "棱镜靛蓝")
        case .obsidian:
            return TroveL10n.t("settings.app_icon.style.obsidian", fallback: "曜石深翠")
        }
    }

    var shortLabel: String {
        switch self {
        case .emerald:
            return TroveL10n.t("settings.app_icon.short.emerald", fallback: "祖母绿")
        case .tourmaline:
            return TroveL10n.t("settings.app_icon.short.tourmaline", fallback: "碧玺翠青")
        case .jade:
            return TroveL10n.t("settings.app_icon.short.jade", fallback: "帝王翡翠")
        case .seaGlass:
            return TroveL10n.t("settings.app_icon.short.sea_glass", fallback: "冰透琉璃")
        case .deepEmerald:
            return TroveL10n.t("settings.app_icon.short.deep_emerald", fallback: "穆佐深翠")
        case .prismIndigo:
            return TroveL10n.t("settings.app_icon.short.prism_indigo", fallback: "棱镜靛蓝")
        case .obsidian:
            return TroveL10n.t("settings.app_icon.short.obsidian", fallback: "曜石深翠")
        }
    }

    var detailDescription: String {
        switch self {
        case .emerald:
            return TroveL10n.t("settings.app_icon.desc.emerald", fallback: "默认主色 · 纯净祖母绿，左上薄荷透光与孔雀翠底")
        case .tourmaline:
            return TroveL10n.t("settings.app_icon.desc.tourmaline", fallback: "冷艳棱镜 · 翡翠到碧玺青的冷冽折光")
        case .jade:
            return TroveL10n.t("settings.app_icon.desc.jade", fallback: "正阳翡翠 · 润泽春绿高光与松石翠底")
        case .seaGlass:
            return TroveL10n.t("settings.app_icon.desc.sea_glass", fallback: "高透水晶 · 冰青亮翠叠加双层焦散晶边")
        case .deepEmerald:
            return TroveL10n.t("settings.app_icon.desc.deep_emerald", fallback: "深切宝石 · 高对比度深翠与内敛翠绿火彩")
        case .prismIndigo:
            return TroveL10n.t("settings.app_icon.desc.prism_indigo", fallback: "经典配色 · 靛紫到皇家蓝与深青过渡")
        case .obsidian:
            return TroveL10n.t("settings.app_icon.desc.obsidian", fallback: "深色曜石 · 暗翠黑曜底搭配棱镜翠白主标")
        }
    }
}

/// Pure-CoreGraphics renderer reproducing the exact `assets/brand/trove-appicon-*.svg`
/// macOS HIG squircle geometry and optical gemstone layers with zero bundle bloat.
@MainActor
enum TroveAppIconRenderer {
    private struct Palette {
        let stops: [(CGFloat, UInt32)]
        let bgStart: CGPoint
        let bgEnd: CGPoint
        let topSpecHex: UInt32
        let topSpecAlpha: CGFloat
        let topSpecCenter: CGPoint
        let topSpecRadius: CGFloat
        let causticHex: UInt32
        let causticAlpha: CGFloat
        let causticCenter: CGPoint
        let causticRadius: CGFloat
        let facetAlpha: CGFloat
        let botDepthHex: UInt32
        let botDepthAlpha: CGFloat
        let rimTopHex: UInt32
        let rimTopAlpha: CGFloat
        let rimMidAlpha: CGFloat
        let rimBotHex: UInt32
        let rimBotAlpha: CGFloat
        let rimWidth: CGFloat
        let shadowHex: UInt32
        let shadowAlpha: CGFloat
        let glyphGradient: [(CGFloat, UInt32)]?
    }

    private struct CacheKey: Hashable {
        let style: AppIconStyle
        let pixelSize: Int
    }

    private static var cache: [CacheKey: NSImage] = [:]
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func previewImage(for style: AppIconStyle, pixelSize: Int = 128) -> NSImage {
        let key = CacheKey(style: style, pixelSize: pixelSize)
        if let hit = cache[key] {
            return hit
        }
        let rendered = renderImage(style: style, pixelSize: pixelSize)
        cache[key] = rendered
        return rendered
    }

    static func apply(style: AppIconStyle) {
        guard let app = NSApp else { return }
        if style == .emerald && Bundle.main.path(forResource: "AppIcon", ofType: "icns") != nil {
            // Restores the native bundle icon (`AppIcon.icns` / `Assets.car`), which already uses
            // Crystal Emerald as its primary appearance and automatically follows macOS Dark/Tinted Dock modes.
            app.applicationIconImage = nil
        } else {
            app.applicationIconImage = previewImage(for: style, pixelSize: 512)
        }
        app.dockTile.display()
    }

    private static func palette(for style: AppIconStyle) -> Palette {
        switch style {
        case .tourmaline:
            return Palette(
                stops: [(0.0, 0x22D392), (0.44, 0x059877), (1.0, 0x086E7D)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xF0FDFA, topSpecAlpha: 0.34,
                topSpecCenter: CGPoint(x: 0.26, y: 0.14), topSpecRadius: 0.58,
                causticHex: 0x5EEAD4, causticAlpha: 0.38,
                causticCenter: CGPoint(x: 0.76, y: 0.84), causticRadius: 0.54,
                facetAlpha: 0.14,
                botDepthHex: 0x03252C, botDepthAlpha: 0.22,
                rimTopHex: 0xF0FDFA, rimTopAlpha: 0.56, rimMidAlpha: 0.16,
                rimBotHex: 0x5EEAD4, rimBotAlpha: 0.36, rimWidth: 4.5,
                shadowHex: 0x03252C, shadowAlpha: 0.18,
                glyphGradient: nil
            )
        case .emerald:
            return Palette(
                stops: [(0.0, 0x34D89A), (0.44, 0x059669), (1.0, 0x046A5B)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xECFDF5, topSpecAlpha: 0.34,
                topSpecCenter: CGPoint(x: 0.26, y: 0.14), topSpecRadius: 0.58,
                causticHex: 0x6EE7B7, causticAlpha: 0.36,
                causticCenter: CGPoint(x: 0.74, y: 0.84), causticRadius: 0.54,
                facetAlpha: 0.14,
                botDepthHex: 0x022C22, botDepthAlpha: 0.22,
                rimTopHex: 0xECFDF5, rimTopAlpha: 0.56, rimMidAlpha: 0.16,
                rimBotHex: 0x6EE7B7, rimBotAlpha: 0.34, rimWidth: 4.5,
                shadowHex: 0x022C22, shadowAlpha: 0.18,
                glyphGradient: nil
            )
        case .jade:
            return Palette(
                stops: [(0.0, 0x45DC7E), (0.44, 0x099E60), (1.0, 0x04664B)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xF0FDF4, topSpecAlpha: 0.34,
                topSpecCenter: CGPoint(x: 0.26, y: 0.14), topSpecRadius: 0.58,
                causticHex: 0x86EFAC, causticAlpha: 0.32,
                causticCenter: CGPoint(x: 0.74, y: 0.84), causticRadius: 0.52,
                facetAlpha: 0.13,
                botDepthHex: 0x022619, botDepthAlpha: 0.22,
                rimTopHex: 0xF0FDF4, rimTopAlpha: 0.54, rimMidAlpha: 0.16,
                rimBotHex: 0x86EFAC, rimBotAlpha: 0.30, rimWidth: 4.5,
                shadowHex: 0x022619, shadowAlpha: 0.18,
                glyphGradient: nil
            )
        case .seaGlass:
            return Palette(
                stops: [(0.0, 0x47E5B8), (0.42, 0x0DB27A), (1.0, 0x057A66)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xFFFFFF, topSpecAlpha: 0.42,
                topSpecCenter: CGPoint(x: 0.25, y: 0.13), topSpecRadius: 0.60,
                causticHex: 0x99F6E4, causticAlpha: 0.44,
                causticCenter: CGPoint(x: 0.74, y: 0.86), causticRadius: 0.56,
                facetAlpha: 0.18,
                botDepthHex: 0x03312A, botDepthAlpha: 0.18,
                rimTopHex: 0xFFFFFF, rimTopAlpha: 0.66, rimMidAlpha: 0.20,
                rimBotHex: 0x99F6E4, rimBotAlpha: 0.42, rimWidth: 4.5,
                shadowHex: 0x03312A, shadowAlpha: 0.21,
                glyphGradient: nil
            )
        case .deepEmerald:
            return Palette(
                stops: [(0.0, 0x16BA82), (0.45, 0x047B58), (1.0, 0x044C3D)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xD1FAE5, topSpecAlpha: 0.30,
                topSpecCenter: CGPoint(x: 0.26, y: 0.14), topSpecRadius: 0.56,
                causticHex: 0x34D399, causticAlpha: 0.38,
                causticCenter: CGPoint(x: 0.76, y: 0.85), causticRadius: 0.52,
                facetAlpha: 0.12,
                botDepthHex: 0x011E17, botDepthAlpha: 0.28,
                rimTopHex: 0xD1FAE5, rimTopAlpha: 0.50, rimMidAlpha: 0.14,
                rimBotHex: 0x34D399, rimBotAlpha: 0.32, rimWidth: 4.5,
                shadowHex: 0x011E17, shadowAlpha: 0.22,
                glyphGradient: nil
            )
        case .prismIndigo:
            return Palette(
                stops: [(0.0, 0x5842F5), (0.42, 0x2563EB), (1.0, 0x0D9488)],
                bgStart: CGPoint(x: 157.68, y: 141.2),
                bgEnd: CGPoint(x: 874.56, y: 891.04),
                topSpecHex: 0xFFFFFF, topSpecAlpha: 0.24,
                topSpecCenter: CGPoint(x: 0.28, y: 0.14), topSpecRadius: 0.62,
                causticHex: 0x5EEAD4, causticAlpha: 0.0,
                causticCenter: CGPoint(x: 0.75, y: 0.85), causticRadius: 0.50,
                facetAlpha: 0.0,
                botDepthHex: 0x131144, botDepthAlpha: 0.20,
                rimTopHex: 0xFFFFFF, rimTopAlpha: 0.36, rimMidAlpha: 0.15,
                rimBotHex: 0xFFFFFF, rimBotAlpha: 0.08, rimWidth: 4.0,
                shadowHex: 0x090B14, shadowAlpha: 0.14,
                glyphGradient: nil
            )
        case .obsidian:
            return Palette(
                stops: [(0.0, 0x102620), (0.54, 0x081411), (1.0, 0x040A08)],
                bgStart: CGPoint(x: 174.16, y: 124.72),
                bgEnd: CGPoint(x: 849.84, y: 907.52),
                topSpecHex: 0x10B981, topSpecAlpha: 0.20,
                topSpecCenter: CGPoint(x: 0.50, y: 0.44), topSpecRadius: 0.54,
                causticHex: 0x10B981, causticAlpha: 0.0,
                causticCenter: CGPoint(x: 0.75, y: 0.85), causticRadius: 0.50,
                facetAlpha: 0.0,
                botDepthHex: 0x020306, botDepthAlpha: 0.30,
                rimTopHex: 0xFFFFFF, rimTopAlpha: 0.24, rimMidAlpha: 0.09,
                rimBotHex: 0xA7F3D0, rimBotAlpha: 0.14, rimWidth: 4.0,
                shadowHex: 0x000000, shadowAlpha: 0.0,
                glyphGradient: [(0.0, 0xA7F3D0), (0.49, 0xF8FAFC), (1.0, 0x2DD4BF)]
            )
        }
    }

    private static func cgColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return CGColor(colorSpace: colorSpace, components: [r, g, b, alpha])
            ?? NSColor(srgbRed: r, green: g, blue: b, alpha: alpha).cgColor
    }

    private static func makeGradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient? {
        let colors = stops.map { $0.1 } as CFArray
        let locations = stops.map { $0.0 }
        return CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations)
    }

    private static func makeSquirclePath(inset: CGFloat = 0) -> CGPath {
        // Exact macOS HIG continuous squircle matching `assets/brand/trove-appicon-f1-default-hig.svg`.
        let p = CGMutablePath()
        if inset == 0 {
            p.move(to: CGPoint(x: 383.41, y: 100))
            p.addLine(to: CGPoint(x: 640.59, y: 100))
            p.addCurve(to: CGPoint(x: 806.92, y: 113.89), control1: CGPoint(x: 722.19, y: 100), control2: CGPoint(x: 763, y: 100))
            p.addCurve(to: CGPoint(x: 910.11, y: 217.08), control1: CGPoint(x: 854.88, y: 131.34), control2: CGPoint(x: 892.66, y: 169.12))
            p.addCurve(to: CGPoint(x: 924, y: 383.41), control1: CGPoint(x: 924, y: 261), control2: CGPoint(x: 924, y: 301.81))
            p.addLine(to: CGPoint(x: 924, y: 640.59))
            p.addCurve(to: CGPoint(x: 910.11, y: 806.92), control1: CGPoint(x: 924, y: 722.19), control2: CGPoint(x: 924, y: 763))
            p.addCurve(to: CGPoint(x: 806.92, y: 910.11), control1: CGPoint(x: 892.66, y: 854.88), control2: CGPoint(x: 854.88, y: 892.66))
            p.addCurve(to: CGPoint(x: 640.59, y: 924), control1: CGPoint(x: 763, y: 924), control2: CGPoint(x: 722.19, y: 924))
            p.addLine(to: CGPoint(x: 383.41, y: 924))
            p.addCurve(to: CGPoint(x: 217.08, y: 910.11), control1: CGPoint(x: 301.81, y: 924), control2: CGPoint(x: 261, y: 924))
            p.addCurve(to: CGPoint(x: 113.89, y: 806.92), control1: CGPoint(x: 169.12, y: 892.66), control2: CGPoint(x: 131.34, y: 854.88))
            p.addCurve(to: CGPoint(x: 100, y: 640.59), control1: CGPoint(x: 100, y: 763), control2: CGPoint(x: 100, y: 722.19))
            p.addLine(to: CGPoint(x: 100, y: 383.41))
            p.addCurve(to: CGPoint(x: 113.89, y: 217.08), control1: CGPoint(x: 100, y: 301.81), control2: CGPoint(x: 100, y: 261))
            p.addCurve(to: CGPoint(x: 217.08, y: 113.89), control1: CGPoint(x: 131.34, y: 169.12), control2: CGPoint(x: 169.12, y: 131.34))
            p.addCurve(to: CGPoint(x: 383.41, y: 100), control1: CGPoint(x: 261, y: 100), control2: CGPoint(x: 301.81, y: 100))
            p.closeSubpath()
        } else {
            p.move(to: CGPoint(x: 384.04, y: 102))
            p.addLine(to: CGPoint(x: 639.96, y: 102))
            p.addCurve(to: CGPoint(x: 805.49, y: 115.82), control1: CGPoint(x: 721.17, y: 102), control2: CGPoint(x: 761.78, y: 102))
            p.addCurve(to: CGPoint(x: 908.18, y: 218.51), control1: CGPoint(x: 853.21, y: 133.19), control2: CGPoint(x: 890.81, y: 170.79))
            p.addCurve(to: CGPoint(x: 922, y: 384.04), control1: CGPoint(x: 922, y: 262.22), control2: CGPoint(x: 922, y: 302.83))
            p.addLine(to: CGPoint(x: 922, y: 639.96))
            p.addCurve(to: CGPoint(x: 908.18, y: 805.49), control1: CGPoint(x: 922, y: 721.17), control2: CGPoint(x: 922, y: 761.78))
            p.addCurve(to: CGPoint(x: 805.49, y: 908.18), control1: CGPoint(x: 890.81, y: 853.21), control2: CGPoint(x: 853.21, y: 890.81))
            p.addCurve(to: CGPoint(x: 639.96, y: 922), control1: CGPoint(x: 761.78, y: 922), control2: CGPoint(x: 721.17, y: 922))
            p.addLine(to: CGPoint(x: 384.04, y: 922))
            p.addCurve(to: CGPoint(x: 218.51, y: 908.18), control1: CGPoint(x: 302.83, y: 922), control2: CGPoint(x: 262.22, y: 922))
            p.addCurve(to: CGPoint(x: 115.82, y: 805.49), control1: CGPoint(x: 170.79, y: 890.81), control2: CGPoint(x: 133.19, y: 853.21))
            p.addCurve(to: CGPoint(x: 102, y: 639.96), control1: CGPoint(x: 102, y: 761.78), control2: CGPoint(x: 102, y: 721.17))
            p.addLine(to: CGPoint(x: 102, y: 384.04))
            p.addCurve(to: CGPoint(x: 115.82, y: 218.51), control1: CGPoint(x: 102, y: 302.83), control2: CGPoint(x: 102, y: 262.22))
            p.addCurve(to: CGPoint(x: 218.51, y: 115.82), control1: CGPoint(x: 133.19, y: 170.79), control2: CGPoint(x: 170.79, y: 133.19))
            p.addCurve(to: CGPoint(x: 384.04, y: 102), control1: CGPoint(x: 262.22, y: 102), control2: CGPoint(x: 302.83, y: 102))
            p.closeSubpath()
        }
        return p
    }

    private static func makePhaseLensPath(yOffset: CGFloat = 0) -> CGPath {
        let p = CGMutablePath()
        let leftRect = CGRect(x: 254.5, y: 254.5 + yOffset, width: 222.84, height: 361.49)
        let rightRect = CGRect(x: 546.66, y: 408.01 + yOffset, width: 222.84, height: 361.49)
        let lensRect = CGRect(x: 512.0 - 188.17, y: 512.0 - 188.17 + yOffset, width: 376.34, height: 376.34)
        p.addRoundedRect(in: leftRect, cornerWidth: 54.47, cornerHeight: 54.47)
        p.addRoundedRect(in: rightRect, cornerWidth: 54.47, cornerHeight: 54.47)
        p.addEllipse(in: lensRect)
        return p
    }

    private static func renderImage(style: AppIconStyle, pixelSize: Int) -> NSImage {
        let side = max(32, pixelSize)
        guard let ctx = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(size: NSSize(width: side, height: side))
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Map CoreGraphics context into top-left-origin 0...1024 SVG coordinate space.
        ctx.translateBy(x: 0, y: CGFloat(side))
        ctx.scaleBy(x: CGFloat(side) / 1024.0, y: -CGFloat(side) / 1024.0)

        let pal = palette(for: style)
        let squircle = makeSquirclePath(inset: 0)
        let rimPath = makeSquirclePath(inset: 2)
        let tileOrigin: CGFloat = 100.0
        let tileSpan: CGFloat = 824.0

        // 1. Clipped squircle optical stack
        ctx.saveGState()
        ctx.addPath(squircle)
        ctx.clip()

        if let bgGrad = makeGradient(pal.stops.map { ($0.0, cgColor($0.1)) }) {
            ctx.drawLinearGradient(
                bgGrad,
                start: pal.bgStart,
                end: pal.bgEnd,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        if pal.causticAlpha > 0.001,
           let caustGrad = makeGradient([
               (0.0, cgColor(pal.causticHex, alpha: pal.causticAlpha)),
               (0.55, cgColor(pal.causticHex, alpha: pal.causticAlpha * 0.36)),
               (1.0, cgColor(pal.causticHex, alpha: 0.0))
           ])
        {
            let center = CGPoint(
                x: tileOrigin + pal.causticCenter.x * tileSpan,
                y: tileOrigin + pal.causticCenter.y * tileSpan
            )
            ctx.drawRadialGradient(
                caustGrad,
                startCenter: center, startRadius: 0,
                endCenter: center, endRadius: pal.causticRadius * tileSpan,
                options: [.drawsAfterEndLocation]
            )
        }

        if pal.facetAlpha > 0.001,
           let facetGrad = makeGradient([
               (0.0, cgColor(0xFFFFFF, alpha: pal.facetAlpha)),
               (0.48, cgColor(0xFFFFFF, alpha: 0.0))
           ])
        {
            ctx.drawLinearGradient(
                facetGrad,
                start: CGPoint(x: 140, y: 110),
                end: CGPoint(x: 620, y: 620),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        if pal.topSpecAlpha > 0.001,
           let topGrad = makeGradient([
               (0.0, cgColor(pal.topSpecHex, alpha: pal.topSpecAlpha)),
               (1.0, cgColor(pal.topSpecHex, alpha: 0.0))
           ])
        {
            let center = CGPoint(
                x: tileOrigin + pal.topSpecCenter.x * tileSpan,
                y: tileOrigin + pal.topSpecCenter.y * tileSpan
            )
            ctx.drawRadialGradient(
                topGrad,
                startCenter: center, startRadius: 0,
                endCenter: center, endRadius: pal.topSpecRadius * tileSpan,
                options: [.drawsAfterEndLocation]
            )
        }

        if pal.botDepthAlpha > 0.001,
           let botGrad = makeGradient([
               (0.0, cgColor(pal.botDepthHex, alpha: 0.0)),
               (1.0, cgColor(pal.botDepthHex, alpha: pal.botDepthAlpha))
           ])
        {
            ctx.drawLinearGradient(
                botGrad,
                start: CGPoint(x: 512, y: 577.92),
                end: CGPoint(x: 512, y: 924),
                options: [.drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // 2. Refractive crystal glass rim stroke
        if let rimGrad = makeGradient([
            (0.0, cgColor(pal.rimTopHex, alpha: pal.rimTopAlpha)),
            (0.5, cgColor(0xFFFFFF, alpha: pal.rimMidAlpha)),
            (1.0, cgColor(pal.rimBotHex, alpha: pal.rimBotAlpha))
        ]) {
            ctx.saveGState()
            ctx.addPath(rimPath)
            ctx.setLineWidth(pal.rimWidth)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(
                rimGrad,
                start: CGPoint(x: 512, y: 100),
                end: CGPoint(x: 512, y: 924),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
        }

        // 3. Soft jewel-tinted symbol shadow
        if pal.shadowAlpha > 0.001 {
            ctx.saveGState()
            ctx.addPath(makePhaseLensPath(yOffset: 9.89))
            ctx.setFillColor(cgColor(pal.shadowHex, alpha: pal.shadowAlpha))
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }

        // 4. Phase Lens symbol (pure white or obsidian prismatic gradient)
        let symbolPath = makePhaseLensPath(yOffset: 0)
        if let glyphStops = pal.glyphGradient,
           let glyphGrad = makeGradient(glyphStops.map { ($0.0, cgColor($0.1)) })
        {
            ctx.saveGState()
            ctx.addPath(symbolPath)
            ctx.clip(using: .evenOdd)
            ctx.drawLinearGradient(
                glyphGrad,
                start: CGPoint(x: 254.5, y: 254.5),
                end: CGPoint(x: 769.5, y: 769.5),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.addPath(symbolPath)
            ctx.setFillColor(cgColor(0xFFFFFF, alpha: 1.0))
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }

        guard let cgImg = ctx.makeImage() else {
            return NSImage(size: NSSize(width: side, height: side))
        }
        let img = NSImage(cgImage: cgImg, size: NSSize(width: side, height: side))
        img.isTemplate = false
        return img
    }
}
