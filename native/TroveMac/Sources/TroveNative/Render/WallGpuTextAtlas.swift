import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal

enum TextFontKind: UInt8, Hashable {
    case badgePill = 0
    case stackPill = 1
    case caption = 2
    case sectionTitle = 3
    case sectionCount = 4
    case sectionChevron = 5
    // v0.9.0 Heterogeneous Card Grammar typography slots
    case cardTitle = 6
    case cardBody = 7
    case cardMono = 8
    case cardMeta = 9
}

struct TextAtlasKey: Hashable {
    let text: String
    let fontKind: TextFontKind
    let maxWidthHalfPt: UInt16
    let scaleHalf: UInt8
    let maxLines: UInt8
    let centered: Bool
}

struct TextAtlasEntry {
    let textureEpoch: UInt64
    let uvRect: SIMD4<Float> // u0, v0, u1, v1
    let sizePt: CGSize
    let isColor: Bool

    init(textureEpoch: UInt64, uvRect: SIMD4<Float>, sizePt: CGSize, isColor: Bool = false) {
        self.textureEpoch = textureEpoch
        self.uvRect = uvRect
        self.sizePt = sizePt
        self.isColor = isColor
    }
}

/// Positioned glyph quad emitted by the glyph-level text layout engine.
struct TextGlyphQuad {
    let offsetPt: CGPoint
    let sizePt: CGSize
    let uvRect: SIMD4<Float>
    let isColor: Bool
}

struct ShapedTextQuads {
    let totalSizePt: CGSize
    let quads: [TextGlyphQuad]
    let grayEpoch: UInt64
    let colorEpoch: UInt64
}

/// Glyph-level dual-format GPU text atlas:
/// - Primary `2048×2048` `r8Unorm` grayscale glyph atlas (caches individual `(CTFont, CGGlyph, scale)` bitmaps
///   reused across thousands of filenames, eliminating periodic flush spikes during CJK scrolling).
/// - On-demand `1024×1024` `bgra8Unorm_srgb` color sub-atlas for color Emoji, colored tag dots, and multicolor SF Symbols.
/// - Bounded smooth LRU eviction for shaped layout metadata (never `removeAll()` wipeouts).
final class WallGpuTextAtlas {
    struct PendingUpload {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let bytes: Data
        let epoch: UInt64
        let isColor: Bool
    }

    private struct GlyphKey: Hashable {
        let fontHash: UInt64
        let glyph: CGGlyph
        let scaleHalf: UInt8
        let isColor: Bool
    }

    private struct GlyphEntry {
        let epoch: UInt64
        let uvRect: SIMD4<Float>
        let bearingPt: CGPoint // offset from pen (x, baseline) to top-left of bitmap (flipped Y down)
        let sizePt: CGSize
        let isColor: Bool
    }

    private struct ColorBadgeKey: Hashable {
        let key: String
        let scaleHalf: UInt8
    }

    private struct FontSlot {
        let font: CTFont
        let attrs: [NSAttributedString.Key: Any]
        let ellipsisLine: CTLine
    }

    let device: MTLDevice
    let atlasWidth = 2048
    let atlasHeight = 2048
    let colorAtlasWidth = 1024
    let colorAtlasHeight = 1024

    private(set) var texture: MTLTexture?
    private(set) var colorTexture: MTLTexture?
    private(set) var epoch: UInt64 = 1
    private(set) var colorEpoch: UInt64 = 1
    private(set) var didRotateDuringCollect: Bool = false

    // Glyph-level caches (O(1) intrusive LRU for shaped text — zero O(N log N) sort hitch on render thread)
    private var glyphCache: [GlyphKey: GlyphEntry] = [:]
    private let shapedCache = BoundedLRUCache<TextAtlasKey, ShapedTextQuads>(maxCount: 4096)

    // Legacy string-level entry cache (backward compatible + color badge/SF symbol entries)
    private var entries: [TextAtlasKey: TextAtlasEntry] = [:]
    private var colorEntries: [ColorBadgeKey: TextAtlasEntry] = [:]

    private var pendingUploads: [PendingUpload] = []
    private var retiredTextures: [(tex: MTLTexture, frameIdx: UInt64)] = []
    private var stagingBuffers: [MTLBuffer] = []
    private let maxFramesInFlight = 3

    // Shelf packers for grayscale R8 & on-demand RGBA8 color sub-atlas
    private var curX = 0
    private var curY = 0
    private var shelfH = 0
    private var colorCurX = 0
    private var colorCurY = 0
    private var colorShelfH = 0
    private let pad = 2

    private let fontSlots: [FontSlot]
    private let graySpace = CGColorSpaceCreateDeviceGray()
    private var colorSpaceP3: CGColorSpace { RenderColorSpace.displayP3 }

    init?(device: MTLDevice) {
        self.device = device
        let rawFonts: [NSFont] = [
            NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold),
            NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .bold),
            NSFont.systemFont(ofSize: 11.0, weight: .medium),
            NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium),
            NSFont.systemFont(ofSize: 11.0, weight: .semibold),
            NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            NSFont.systemFont(ofSize: 10.5, weight: .regular),
            NSFont.monospacedSystemFont(ofSize: 10.0, weight: .regular),
            NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
        ]
        let white = CGColor(gray: 1.0, alpha: 1.0)
        self.fontSlots = rawFonts.map { nsFont in
            let ct = nsFont as CTFont
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): ct,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
            ]
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
            return FontSlot(font: ct, attrs: attrs, ellipsisLine: ellipsis)
        }
        self.texture = makeGrayAtlasTexture()
        guard self.texture != nil else { return nil }
    }

    private func makeGrayAtlasTexture() -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: atlasWidth,
            height: atlasHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        let tex = device.makeTexture(descriptor: desc)
        tex?.label = "WallGpuTextAtlas_R8_2048"
        return tex
    }

    private func makeColorAtlasTexture() -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: colorAtlasWidth,
            height: colorAtlasHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        let tex = device.makeTexture(descriptor: desc)
        tex?.label = "WallGpuTextAtlas_RGBA8_Color_1024"
        return tex
    }

    private func ensureColorAtlasTexture() -> MTLTexture? {
        if let tex = colorTexture { return tex }
        let tex = makeColorAtlasTexture()
        colorTexture = tex
        return tex
    }

    func beginCollectPass() {
        didRotateDuringCollect = false
    }

    private func fontIdentityHash(_ font: CTFont) -> UInt64 {
        let name = CTFontCopyPostScriptName(font) as String
        let szBits = UInt64((CTFontGetSize(font) * 100.0).rounded())
        var h: UInt64 = 1469598103934665603 ^ szBits
        for b in name.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }

    private func isColorBitmapFont(_ font: CTFont) -> Bool {
        let traits = CTFontGetSymbolicTraits(font)
        if traits.contains(.traitColorGlyphs) { return true }
        let psName = CTFontCopyPostScriptName(font) as String
        return psName.contains("Emoji")
    }

    // MARK: - Glyph-Level Shaping & Packing (Primary High-Efficiency Path)

    /// Shapes `text` into positioned glyph quads backed by the persistent glyph-level R8 + RGBA8 color atlas.
    /// Individual glyphs are rasterized ONCE and shared across all filenames/captions/badges.
    func shapedQuads(
        text: String,
        fontKind: TextFontKind,
        maxWidthPt: CGFloat,
        scale: CGFloat,
        maxLines: Int = 1,
        centered: Bool = false,
        currentFrame: UInt64
    ) -> ShapedTextQuads? {
        guard !text.isEmpty, maxWidthPt >= 4.0 else { return nil }
        let clampedScale = max(1.0, min(4.0, scale))
        let scaleHalf = UInt8(min(255, max(2, Int((clampedScale * 2.0).rounded()))))
        let key = TextAtlasKey(
            text: text,
            fontKind: fontKind,
            maxWidthHalfPt: UInt16(min(65535, max(1, Int((maxWidthPt * 2.0).rounded())))),
            scaleHalf: scaleHalf,
            maxLines: UInt8(max(1, min(4, maxLines))),
            centered: centered
        )

        if let cached = shapedCache.get(key),
           cached.grayEpoch == epoch,
           cached.colorEpoch == colorEpoch
        {
            return cached
        }

        let slot = fontSlots[Int(fontKind.rawValue)]
        let lines = layoutLines(text: text, slot: slot, maxWidthPt: maxWidthPt, maxLines: maxLines)
        guard !lines.isEmpty else { return nil }

        let lineGapPt: CGFloat = 1.5
        let maxLineW = min(maxWidthPt, lines.map(\.width).max() ?? 1.0)
        var totalHPt: CGFloat = 0
        for (i, item) in lines.enumerated() {
            totalHPt += ceil(item.asc + item.desc + 1.0)
            if i + 1 < lines.count { totalHPt += lineGapPt }
        }
        let boxWPt = max(2.0, ceil(maxLineW))
        let boxHPt = max(2.0, ceil(totalHPt))

        var quads: [TextGlyphQuad] = []
        quads.reserveCapacity(min(96, text.count))

        var curTopPt: CGFloat = 0.0
        for item in lines {
            let lineOriginX: CGFloat = centered ? max(0.0, (boxWPt - item.width) * 0.5) : 0.0
            let baselineFromTop = curTopPt + item.asc

            let runs = CTLineGetGlyphRuns(item.line) as? [CTRun] ?? []
            for run in runs {
                let glyphCount = CTRunGetGlyphCount(run)
                guard glyphCount > 0 else { continue }
                let runAttrs = CTRunGetAttributes(run) as? [CFString: Any]
                let runFont: CTFont = (runAttrs?[kCTFontAttributeName] as! CTFont?) ?? slot.font
                let isColorFont = isColorBitmapFont(runFont)
                let fHash = fontIdentityHash(runFont)

                var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
                var positions = [CGPoint](repeating: .zero, count: glyphCount)
                CTRunGetGlyphs(run, CFRange(location: 0, length: glyphCount), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: glyphCount), &positions)

                for i in 0..<glyphCount {
                    let g = glyphs[i]
                    let pos = positions[i]
                    guard let entry = fetchOrRasterizeGlyph(
                        font: runFont,
                        fontHash: fHash,
                        glyph: g,
                        scale: clampedScale,
                        scaleHalf: scaleHalf,
                        isColor: isColorFont,
                        currentFrame: currentFrame
                    ) else { continue }

                    if entry.sizePt.width <= 0.1 || entry.sizePt.height <= 0.1 { continue }
                    let qx = lineOriginX + pos.x + entry.bearingPt.x
                    let qy = baselineFromTop + entry.bearingPt.y - pos.y
                    if qx >= boxWPt + 2.0 { continue }
                    quads.append(TextGlyphQuad(
                        offsetPt: CGPoint(x: qx, y: qy),
                        sizePt: entry.sizePt,
                        uvRect: entry.uvRect,
                        isColor: entry.isColor
                    ))
                }
            }
            curTopPt += ceil(item.asc + item.desc + 1.0) + lineGapPt
        }

        let shaped = ShapedTextQuads(
            totalSizePt: CGSize(width: boxWPt, height: boxHPt),
            quads: quads,
            grayEpoch: epoch,
            colorEpoch: colorEpoch
        )

        // O(1) bounded LRU insert & eviction on render thread
        _ = shapedCache.set(key, value: shaped, cost: 1)
        return shaped
    }

    private func fetchOrRasterizeGlyph(
        font: CTFont,
        fontHash: UInt64,
        glyph: CGGlyph,
        scale: CGFloat,
        scaleHalf: UInt8,
        isColor: Bool,
        currentFrame: UInt64
    ) -> GlyphEntry? {
        let gKey = GlyphKey(fontHash: fontHash, glyph: glyph, scaleHalf: scaleHalf, isColor: isColor)
        let activeEpoch = isColor ? colorEpoch : epoch
        if let hit = glyphCache[gKey], hit.epoch == activeEpoch {
            return hit
        }

        var gMut = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &gMut, &bbox, 1)
        if bbox.width <= 0.001 || bbox.height <= 0.001 {
            // Whitespace / invisible glyph — cache empty entry to avoid repeated CoreText probes
            let empty = GlyphEntry(epoch: activeEpoch, uvRect: .zero, bearingPt: .zero, sizePt: .zero, isColor: isColor)
            glyphCache[gKey] = empty
            return empty
        }

        let padPt: CGFloat = 1.0 / scale
        let drawOriginX = floor(bbox.minX * scale) / scale - padPt
        let drawOriginY = floor(bbox.minY * scale) / scale - padPt
        let drawMaxX = ceil(bbox.maxX * scale) / scale + padPt
        let drawMaxY = ceil(bbox.maxY * scale) / scale + padPt
        let boxWPt = max(1.0 / scale, drawMaxX - drawOriginX)
        let boxHPt = max(1.0 / scale, drawMaxY - drawOriginY)

        let pxW = max(2, min(256, Int(ceil(boxWPt * scale))))
        let pxH = max(2, min(256, Int(ceil(boxHPt * scale))))

        let bpr: Int
        var data: Data
        let ok: Bool

        if isColor {
            guard ensureColorAtlasTexture() != nil else { return nil }
            bpr = pxW * 4
            data = Data(count: pxH * bpr)
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ok = data.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base, width: pxW, height: pxH,
                          bitsPerComponent: 8, bytesPerRow: bpr,
                          space: colorSpaceP3, bitmapInfo: bitmapInfo
                      )
                else { return false }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.scaleBy(x: scale, y: scale)
                var pos = CGPoint(x: -drawOriginX, y: -drawOriginY)
                CTFontDrawGlyphs(font, &gMut, &pos, 1, ctx)
                return true
            }
        } else {
            bpr = pxW
            data = Data(count: pxH * bpr)
            ok = data.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base, width: pxW, height: pxH,
                          bitsPerComponent: 8, bytesPerRow: bpr,
                          space: graySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue
                      )
                else { return false }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.setAllowsFontSubpixelPositioning(true)
                ctx.setShouldSubpixelPositionFonts(true)
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.scaleBy(x: scale, y: scale)
                var pos = CGPoint(x: -drawOriginX, y: -drawOriginY)
                CTFontDrawGlyphs(font, &gMut, &pos, 1, ctx)
                return true
            }
        }
        guard ok else { return nil }

        guard let packed = packBitmap(width: pxW, height: pxH, bpr: bpr, bytes: data, isColor: isColor, currentFrame: currentFrame) else {
            return nil
        }

        // Convert CG bottom-up origin (`drawOriginY` relative to baseline) to flipped-Y screen top-down bearing
        let bearingX = drawOriginX
        let bearingY = -drawMaxY
        let entry = GlyphEntry(
            epoch: packed.epoch,
            uvRect: packed.uvRect,
            bearingPt: CGPoint(x: bearingX, y: bearingY),
            sizePt: CGSize(width: CGFloat(pxW) / scale, height: CGFloat(pxH) / scale),
            isColor: isColor
        )
        glyphCache[gKey] = entry
        return entry
    }

    // MARK: - Color Sub-Atlas Helpers (Colored Tag Dots & Multicolor SF Symbols)

    /// Rasterizes an SF Symbol (multicolor or tinted) into the on-demand RGBA8 color sub-atlas.
    func sfSymbolEntry(
        symbolName: String,
        pointSize: CGFloat,
        color: NSColor? = nil,
        scale: CGFloat,
        currentFrame: UInt64
    ) -> TextAtlasEntry? {
        let clampedScale = max(1.0, min(4.0, scale))
        let scaleHalf = UInt8(min(255, max(2, Int((clampedScale * 2.0).rounded()))))
        let colorKeyStr = color.map {
            let c = $0.usingColorSpace(.displayP3) ?? $0.usingColorSpace(.sRGB) ?? $0
            return String(format: "%02x%02x%02x%02x",
                          Int((c.redComponent * 255).rounded()),
                          Int((c.greenComponent * 255).rounded()),
                          Int((c.blueComponent * 255).rounded()),
                          Int((c.alphaComponent * 255).rounded()))
        } ?? "multi"
        let key = ColorBadgeKey(key: "sf|\(symbolName)|\(Int((pointSize * 2).rounded()))|\(colorKeyStr)", scaleHalf: scaleHalf)
        if let hit = colorEntries[key], hit.textureEpoch == colorEpoch {
            return hit
        }

        guard ensureColorAtlasTexture() != nil else { return nil }
        let baseCfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let cfg: NSImage.SymbolConfiguration
        if let color {
            cfg = baseCfg.applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
        } else {
            cfg = baseCfg.applying(NSImage.SymbolConfiguration.preferringMulticolor())
        }
        guard let symImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
            return nil
        }

        let sz = symImg.size
        guard sz.width > 0.5, sz.height > 0.5 else { return nil }
        let pxW = max(2, min(128, Int(ceil(sz.width * clampedScale)) + 2))
        let pxH = max(2, min(128, Int(ceil(sz.height * clampedScale)) + 2))
        let bpr = pxW * 4
        var data = Data(count: pxH * bpr)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ok: Bool = data.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base, width: pxW, height: pxH,
                      bitsPerComponent: 8, bytesPerRow: bpr,
                      space: colorSpaceP3, bitmapInfo: bitmapInfo
                  )
            else { return false }
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            ctx.scaleBy(x: clampedScale, y: clampedScale)
            symImg.draw(in: NSRect(x: 1.0 / clampedScale, y: 1.0 / clampedScale, width: sz.width, height: sz.height))
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard ok, let packed = packBitmap(width: pxW, height: pxH, bpr: bpr, bytes: data, isColor: true, currentFrame: currentFrame) else {
            return nil
        }
        let entry = TextAtlasEntry(
            textureEpoch: packed.epoch,
            uvRect: packed.uvRect,
            sizePt: CGSize(width: CGFloat(pxW) / clampedScale, height: CGFloat(pxH) / clampedScale),
            isColor: true
        )
        colorEntries[key] = entry
        return entry
    }

    // MARK: - Backward-Compatible String-Level API

    /// Looks up or rasterizes text into the R8Unorm atlas (backward-compatible entry point).
    func entry(
        text: String,
        fontKind: TextFontKind,
        maxWidthPt: CGFloat,
        scale: CGFloat,
        maxLines: Int = 1,
        centered: Bool = false,
        currentFrame: UInt64
    ) -> TextAtlasEntry? {
        guard !text.isEmpty, maxWidthPt >= 4.0 else { return nil }
        let clampedScale = max(1.0, min(4.0, scale))
        let key = TextAtlasKey(
            text: text,
            fontKind: fontKind,
            maxWidthHalfPt: UInt16(min(65535, max(1, Int((maxWidthPt * 2.0).rounded())))),
            scaleHalf: UInt8(min(255, max(2, Int((clampedScale * 2.0).rounded())))),
            maxLines: UInt8(max(1, min(4, maxLines))),
            centered: centered
        )
        if let hit = entries[key], hit.textureEpoch == (hit.isColor ? colorEpoch : epoch) {
            return hit
        }

        let slot = fontSlots[Int(fontKind.rawValue)]
        let needsColor = Self.containsColorEmoji(text)
        guard let rasterized = rasterizeString(
            text: text,
            slot: slot,
            maxWidthPt: maxWidthPt,
            scale: clampedScale,
            maxLines: maxLines,
            centered: centered,
            isColor: needsColor
        ) else {
            return nil
        }

        guard let packed = packBitmap(
            width: rasterized.pxW,
            height: rasterized.pxH,
            bpr: rasterized.bpr,
            bytes: rasterized.bytes,
            isColor: needsColor,
            currentFrame: currentFrame
        ) else {
            return nil
        }

        let entry = TextAtlasEntry(
            textureEpoch: packed.epoch,
            uvRect: packed.uvRect,
            sizePt: CGSize(
                width: CGFloat(rasterized.pxW) / clampedScale,
                height: CGFloat(rasterized.pxH) / clampedScale
            ),
            isColor: needsColor
        )
        entries[key] = entry
        return entry
    }

    private static func containsColorEmoji(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar.properties.isEmojiPresentation || scalar.value >= 0x1F000 {
                return true
            }
        }
        return false
    }

    // MARK: - Shelf Packing & GPU Upload

    private func packBitmap(
        width pw: Int,
        height ph: Int,
        bpr: Int,
        bytes: Data,
        isColor: Bool,
        currentFrame: UInt64
    ) -> (uvRect: SIMD4<Float>, epoch: UInt64)? {
        if isColor {
            guard ensureColorAtlasTexture() != nil,
                  pw > 0, ph > 0, pw + pad <= colorAtlasWidth, ph + pad <= colorAtlasHeight
            else { return nil }

            if colorCurX + pw + pad > colorAtlasWidth {
                colorCurX = 0
                colorCurY += colorShelfH + pad
                colorShelfH = 0
            }
            if colorCurY + ph + pad > colorAtlasHeight {
                if let old = colorTexture {
                    retiredTextures.append((old, currentFrame))
                }
                guard let fresh = makeColorAtlasTexture() else { return nil }
                colorTexture = fresh
                colorEpoch &+= 1
                didRotateDuringCollect = true
                colorEntries.removeAll(keepingCapacity: true)
                glyphCache = glyphCache.filter { !$0.key.isColor }
                entries = entries.filter { !$0.value.isColor }
                pendingUploads.removeAll { $0.isColor }
                colorCurX = 0
                colorCurY = 0
                colorShelfH = 0
            }

            let sx = colorCurX
            let sy = colorCurY
            colorCurX += pw + pad
            if ph > colorShelfH { colorShelfH = ph }

            pendingUploads.append(PendingUpload(
                x: sx, y: sy, width: pw, height: ph, bytesPerRow: bpr,
                bytes: bytes, epoch: colorEpoch, isColor: true
            ))
            let invW = 1.0 / Float(colorAtlasWidth)
            let invH = 1.0 / Float(colorAtlasHeight)
            return (SIMD4<Float>(Float(sx) * invW, Float(sy) * invH, Float(sx + pw) * invW, Float(sy + ph) * invH), colorEpoch)
        } else {
            guard pw > 0, ph > 0, pw + pad <= atlasWidth, ph + pad <= atlasHeight else { return nil }

            if curX + pw + pad > atlasWidth {
                curX = 0
                curY += shelfH + pad
                shelfH = 0
            }
            if curY + ph + pad > atlasHeight {
                if let old = texture {
                    retiredTextures.append((old, currentFrame))
                }
                guard let fresh = makeGrayAtlasTexture() else { return nil }
                texture = fresh
                epoch &+= 1
                didRotateDuringCollect = true
                entries = entries.filter { $0.value.isColor }
                glyphCache = glyphCache.filter { $0.key.isColor }
                shapedCache.removeAll(keepingCapacity: true)
                pendingUploads.removeAll { !$0.isColor }
                curX = 0
                curY = 0
                shelfH = 0
            }

            let sx = curX
            let sy = curY
            curX += pw + pad
            if ph > shelfH { shelfH = ph }

            pendingUploads.append(PendingUpload(
                x: sx, y: sy, width: pw, height: ph, bytesPerRow: bpr,
                bytes: bytes, epoch: epoch, isColor: false
            ))
            let invW = 1.0 / Float(atlasWidth)
            let invH = 1.0 / Float(atlasHeight)
            return (SIMD4<Float>(Float(sx) * invW, Float(sy) * invH, Float(sx + pw) * invW, Float(sy + ph) * invH), epoch)
        }
    }

    func encodePendingUploads(
        commandBuffer: MTLCommandBuffer,
        ringSlot: Int,
        completedFrame: UInt64
    ) {
        retiredTextures.removeAll { $0.frameIdx <= completedFrame }

        let activeGrayEpoch = epoch
        let activeColorEpoch = colorEpoch
        let jobs = pendingUploads.filter { j in
            j.isColor ? (j.epoch == activeColorEpoch) : (j.epoch == activeGrayEpoch)
        }
        pendingUploads.removeAll(keepingCapacity: true)
        guard !jobs.isEmpty else { return }

        var totalBytes = 0
        for j in jobs {
            totalBytes += (j.bytes.count + 15) & ~15
        }
        guard totalBytes > 0 else { return }

        while stagingBuffers.count < maxFramesInFlight {
            guard let buf = device.makeBuffer(length: max(65536, totalBytes), options: .storageModeShared) else { break }
            stagingBuffers.append(buf)
        }
        let idx = ((ringSlot % max(1, stagingBuffers.count)) + max(1, stagingBuffers.count)) % max(1, stagingBuffers.count)
        guard idx < stagingBuffers.count else { return }
        if stagingBuffers[idx].length < totalBytes {
            if let grown = device.makeBuffer(length: max(totalBytes, stagingBuffers[idx].length * 2), options: .storageModeShared) {
                stagingBuffers[idx] = grown
            } else {
                return
            }
        }
        let stgBuf = stagingBuffers[idx]
        let dstBase = stgBuf.contents()

        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.label = "WallGpuTextAtlasBlit"
        var offset = 0
        for j in jobs {
            guard let destTex = j.isColor ? colorTexture : texture else { continue }
            j.bytes.withUnsafeBytes { raw in
                if let src = raw.baseAddress, raw.count > 0 {
                    memcpy(dstBase.advanced(by: offset), src, raw.count)
                }
            }
            blit.copy(
                from: stgBuf,
                sourceOffset: offset,
                sourceBytesPerRow: j.bytesPerRow,
                sourceBytesPerImage: j.bytes.count,
                sourceSize: MTLSize(width: j.width, height: j.height, depth: 1),
                to: destTex,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: j.x, y: j.y, z: 0)
            )
            offset += (j.bytes.count + 15) & ~15
        }
        blit.endEncoding()
    }

    // MARK: - CoreText Line Breaking & String Rasterizer

    private func layoutLines(
        text: String,
        slot: FontSlot,
        maxWidthPt: CGFloat,
        maxLines: Int
    ) -> [(line: CTLine, width: CGFloat, asc: CGFloat, desc: CGFloat)] {
        let attrs = slot.attrs
        let ellipsisLine = slot.ellipsisLine
        let paragraphs = text.components(separatedBy: "\n")
        var lines: [(line: CTLine, width: CGFloat, asc: CGFloat, desc: CGFloat)] = []

        outer: for para in paragraphs {
            let attrStr = NSAttributedString(string: para, attributes: attrs)
            if maxLines <= 1 {
                let rawLine = CTLineCreateWithAttributedString(attrStr)
                let trunc = CTLineCreateTruncatedLine(rawLine, Double(maxWidthPt), .end, ellipsisLine) ?? rawLine
                var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
                let lw = CGFloat(CTLineGetTypographicBounds(trunc, &asc, &desc, &lead))
                lines.append((trunc, min(maxWidthPt, ceil(lw)), asc, desc))
                break outer
            }

            let typesetter = CTTypesetterCreateWithAttributedString(attrStr)
            var startIdx: CFIndex = 0
            let totalLen = attrStr.length
            if totalLen == 0 { continue }

            while startIdx < totalLen {
                if lines.count + 1 >= maxLines {
                    let remRange = CFRange(location: startIdx, length: totalLen - startIdx)
                    let remAttr = attrStr.attributedSubstring(from: NSRange(location: remRange.location, length: remRange.length))
                    let rawLast = CTLineCreateWithAttributedString(remAttr)
                    let trunc = CTLineCreateTruncatedLine(rawLast, Double(maxWidthPt), .end, ellipsisLine) ?? rawLast
                    var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
                    let lw = CGFloat(CTLineGetTypographicBounds(trunc, &asc, &desc, &lead))
                    lines.append((trunc, min(maxWidthPt, ceil(lw)), asc, desc))
                    break outer
                }
                let count = CTTypesetterSuggestLineBreak(typesetter, startIdx, Double(maxWidthPt))
                let len = max(1, count)
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: startIdx, length: len))
                var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
                let lw = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, &lead))
                lines.append((line, min(maxWidthPt, ceil(lw)), asc, desc))
                startIdx += len
            }
        }
        return lines
    }

    private func rasterizeString(
        text: String,
        slot: FontSlot,
        maxWidthPt: CGFloat,
        scale: CGFloat,
        maxLines: Int,
        centered: Bool,
        isColor: Bool
    ) -> (pxW: Int, pxH: Int, bpr: Int, bytes: Data)? {
        let lines = layoutLines(text: text, slot: slot, maxWidthPt: maxWidthPt, maxLines: maxLines)
        guard !lines.isEmpty else { return nil }
        let lineGapPt: CGFloat = 1.5
        let maxLineW = min(maxWidthPt, lines.map(\.width).max() ?? 1.0)
        var totalHPt: CGFloat = 0
        for (i, item) in lines.enumerated() {
            totalHPt += ceil(item.asc + item.desc + 1.0)
            if i + 1 < lines.count { totalHPt += lineGapPt }
        }

        let pxW = max(2, min(1024, Int(ceil(maxLineW * scale)) + 2))
        let pxH = max(2, min(128, Int(ceil(totalHPt * scale)) + 2))
        let bpr = isColor ? (pxW * 4) : pxW
        var data = Data(count: pxH * bpr)
        let ok: Bool = data.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            let ctx: CGContext?
            if isColor {
                let bi = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                ctx = CGContext(data: base, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: bpr, space: colorSpaceP3, bitmapInfo: bi)
            } else {
                ctx = CGContext(data: base, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: bpr, space: graySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue)
            }
            guard let ctx else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.scaleBy(x: scale, y: scale)

            var curTopPt: CGFloat = 1.0 / scale
            let boxWPt = CGFloat(pxW) / scale
            let boxHPt = CGFloat(pxH) / scale

            for item in lines {
                let xPt: CGFloat = centered ? max(0.0, (boxWPt - item.width) * 0.5) : (1.0 / scale)
                let baselineY = boxHPt - curTopPt - item.asc
                ctx.textPosition = CGPoint(x: xPt, y: baselineY)
                CTLineDraw(item.line, ctx)
                curTopPt += ceil(item.asc + item.desc + 1.0) + lineGapPt
            }
            return true
        }
        return ok ? (pxW, pxH, bpr, data) : nil
    }
}
