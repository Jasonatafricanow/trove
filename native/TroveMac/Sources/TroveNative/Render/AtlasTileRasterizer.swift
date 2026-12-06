import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Shared Atlas UV & Blit Helpers

enum AtlasSlotUV {
    @inline(__always)
    static func compute(
        slot: Int,
        tilesPerSide: Int,
        tilesPerSlice: Int,
        cellPx: Int,
        pageSize: Int,
        cw: Int,
        ch: Int,
        boxX: Int,
        boxY: Int
    ) -> (slice: UInt16, uvRect: SIMD4<Float>, aspect: Float) {
        let slice = slot / tilesPerSlice
        let inSlice = slot % tilesPerSlice
        let col = inSlice % tilesPerSide
        let row = inSlice / tilesPerSide
        let ox = Float(col * cellPx)
        let oy = Float(row * cellPx)
        let invPage = 1.0 / Float(pageSize)
        let u0 = (ox + Float(boxX) + 0.5) * invPage
        let v0 = (oy + Float(boxY) + 0.5) * invPage
        let uSpan = Float(max(0, cw - 1)) * invPage
        let vSpan = Float(max(0, ch - 1)) * invPage
        return (
            UInt16(slice),
            SIMD4<Float>(u0, v0, uSpan, vSpan),
            Float(cw) / Float(max(1, ch))
        )
    }
}

enum AtlasBlitHelper {
    static func copySlices(
        blit: MTLBlitCommandEncoder,
        from oldTex: MTLTexture,
        to dstTex: MTLTexture,
        sliceCount: Int,
        mipCount: Int,
        pageSize: Int,
        minMipDim: Int = 4
    ) {
        let copySlices = min(sliceCount, min(oldTex.arrayLength, dstTex.arrayLength))
        guard copySlices > 0 else { return }
        let safeMips = min(mipCount, min(oldTex.mipmapLevelCount, dstTex.mipmapLevelCount))
        for mip in 0..<safeMips {
            let dim = max(minMipDim, pageSize >> mip)
            for s in 0..<copySlices {
                blit.copy(
                    from: oldTex,
                    sourceSlice: s,
                    sourceLevel: mip,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: dim, height: dim, depth: 1),
                    to: dstTex,
                    destinationSlice: s,
                    destinationLevel: mip,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
            }
        }
    }
}

/// Shared image loading + Lanczos3 edge-extruded BGRA tile builder for L0 ASTC and L1 Array Atlases.
/// Unifies L0/L1 rasterization in Display P3 to match L2 and `CAMetalLayer` with zero gamut shift on tier promotion.
enum AtlasTileRasterizer {
    static let rasterColorSpaceName: CFString = CGColorSpace.displayP3
    private static var srgbSpace: CGColorSpace { RenderColorSpace.sRGB }
    static var displayP3Space: CGColorSpace { RenderColorSpace.displayP3 }
    private static let astcUTType: CFString = "org.khronos.astc" as CFString

    static let rawImageExts: Set<String> = [
        "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef",
        "iiq", "3fr", "srw", "gpr", "x3f",
    ]

    static func isRAWURL(_ url: URL) -> Bool {
        rawImageExts.contains(url.pathExtension.lowercased())
    }

    /// Shared `CGImageSource` decode helper with RAW embedded-JPEG fast path and EXIF transform.
    private static func decodeImageFromSource(
        _ src: CGImageSource,
        contentMaxPx: Int,
        isRaw: Bool,
        allowOriginalFallback: Bool
    ) -> CGImage? {
        let decodeMax = max(contentMaxPx * 2, 256)
        let rawMinAcceptable = min(decodeMax, max(240, (contentMaxPx * 110) / 100))
        var cgImg: CGImage?
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = MediaImageDecoder.extractOrientation(from: props)

        if isRaw {
            // Fast path: extract embedded JPEG preview inside camera RAW container without full demosaicing,
            // rejecting tiny DCF 160x120 EXIF thumbnails that blur L1 256px tiles.
            let embeddedOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeMax,
                kCGImageSourceShouldCache: false,
            ]
            if let embedded = CGImageSourceCreateThumbnailAtIndex(src, 0, embeddedOpts as CFDictionary),
               max(embedded.width, embedded.height) >= rawMinAcceptable
            {
                cgImg = embedded
            }
        } else if let props,
                  let pw = props[kCGImagePropertyPixelWidth] as? Int,
                  let ph = props[kCGImagePropertyPixelHeight] as? Int,
                  max(pw, ph) > 0,
                  max(pw, ph) <= decodeMax,
                  orientation == 1
        {
            // Fast path strictly for already-upright images (EXIF orientation == 1); rotated images
            // fall through to `CreateThumbnailWithTransform: true` so L0/L1 always match L2 orientation.
            cgImg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        }

        if cgImg == nil {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeMax,
                kCGImageSourceShouldCache: false,
            ]
            cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
        }
        if cgImg == nil, allowOriginalFallback,
           let rawImg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        {
            cgImg = orientation == 1 ? rawImg : MediaImageDecoder.applyEXIFOrientation(rawImg, orientation: orientation)
        }
        guard let image = cgImg, image.width > 0, image.height > 0 else { return nil }
        return image
    }

    /// Decode an image URL into a premultiplied BGRA8 (Display P3 by default) `cellPx x cellPx` canvas
    /// with aspect-preserved Lanczos3-scaled content centered inside `contentMaxPx`
    /// and edge pixels extruded to the full `cellPx x cellPx` boundary.
    /// RAW camera files prioritize embedded JPEG preview extraction (`CreateThumbnailFromImageIfAbsent`)
    /// for 10–30× faster wall decoding.
    static func rasterizeExtrudedBGRA(
        url: URL,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let image = decodeImageFromSource(
                src,
                contentMaxPx: contentMaxPx,
                isRaw: isRAWURL(url),
                allowOriginalFallback: allowOriginalFallback
              )
        else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Decode in-memory image bytes (e.g. embedded PSD/Procreate/Sketch JPEG/PNG previews or extracted
    /// container thumbnails) directly into a Display P3 edge-extruded BGRA8 tile buffer with zero disk I/O.
    static func rasterizeExtrudedBGRA(
        data: Data,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard !data.isEmpty, cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary),
              let image = decodeImageFromSource(
                src,
                contentMaxPx: contentMaxPx,
                isRaw: false,
                allowOriginalFallback: allowOriginalFallback
              )
        else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Decode an embedded preview slice (`EmbeddedPreviewLoc`, e.g. PSD `8BIM` JPEG or RAW embedded IFD)
    /// directly into a Display P3 edge-extruded BGRA8 tile buffer without loading the entire host file.
    static func rasterizeExtrudedBGRA(
        url: URL,
        embeddedPreview loc: EmbeddedPreviewLoc,
        cellPx: Int,
        contentMaxPx: Int,
        maxPreviewBytes: UInt64 = MediaImageDecoder.maxEmbeddedPreviewBytes,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let decodeMax = max(contentMaxPx * 2, 256)
        guard let image = MediaImageDecoder.loadEmbeddedPreviewCGImage(
            at: url,
            loc: loc,
            maxPixelSize: decodeMax,
            maxPreviewBytes: maxPreviewBytes
        ) else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Fast-path rasterizer for RAW+JPEG/HEIC compound pairs: prefers the lightweight companion preview URL
    /// when present on disk (avoiding full RAW demosaic), falling back cleanly to `primaryURL`.
    static func rasterizeExtrudedBGRA(
        primaryURL: URL,
        companionPreviewURL: URL?,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        if let companion = companionPreviewURL,
           companion.standardizedFileURL.path != primaryURL.standardizedFileURL.path,
           FileManager.default.fileExists(atPath: companion.path),
           let tile = rasterizeExtrudedBGRA(
               url: companion,
               cellPx: cellPx,
               contentMaxPx: contentMaxPx,
               allowOriginalFallback: allowOriginalFallback,
               useDisplayP3: useDisplayP3
           )
        {
            return tile
        }
        return rasterizeExtrudedBGRA(
            url: primaryURL,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            allowOriginalFallback: allowOriginalFallback,
            useDisplayP3: useDisplayP3
        )
    }

    /// Rasterize an already-decoded `CGImage` (e.g. video poster, PDF page, SVG, 3D, or font specimen)
    /// into a premultiplied BGRA8 (Display P3 by default) `cellPx x cellPx` edge-extruded tile buffer.
    static func rasterizeExtrudedBGRA(
        cgImage image: CGImage,
        cellPx: Int,
        contentMaxPx: Int,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let alphaInfo = image.alphaInfo
        let sourceMayHaveAlpha = alphaInfo != .none && alphaInfo != .noneSkipFirst && alphaInfo != .noneSkipLast
        let targetSpace = useDisplayP3 ? displayP3Space : srgbSpace

        // Step 1: Convert source CGImage to canonical premultiplied BGRA8888 (Display P3 unified for L0 & L1).
        let srcBPR = srcW * 4
        var srcBuf = [UInt8](repeating: 0, count: srcH * srcBPR)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drewSrc: Bool = srcBuf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: srcW,
                    height: srcH,
                    bitsPerComponent: 8,
                    bytesPerRow: srcBPR,
                    space: targetSpace,
                    bitmapInfo: bitmapInfo
                  )
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return true
        }
        guard drewSrc else { return nil }

        let scale = min(Double(contentMaxPx) / Double(srcW), Double(contentMaxPx) / Double(srcH))
        let dstW = max(1, min(contentMaxPx, Int((Double(srcW) * scale).rounded())))
        let dstH = max(1, min(contentMaxPx, Int((Double(srcH) * scale).rounded())))

        let scaledBPR = dstW * 4
        let scaledBuf: [UInt8]
        if dstW == srcW && dstH == srcH {
            scaledBuf = srcBuf
        } else {
            var dst = [UInt8](repeating: 0, count: dstH * scaledBPR)
            let err = srcBuf.withUnsafeBytes { sRaw in
                dst.withUnsafeMutableBytes { dRaw in
                    var vSrc = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: sRaw.baseAddress),
                        height: vImagePixelCount(srcH),
                        width: vImagePixelCount(srcW),
                        rowBytes: srcBPR
                    )
                    var vDst = vImage_Buffer(
                        data: dRaw.baseAddress,
                        height: vImagePixelCount(dstH),
                        width: vImagePixelCount(dstW),
                        rowBytes: scaledBPR
                    )
                    return vImageScale_ARGB8888(&vSrc, &vDst, nil, vImage_Flags(kvImageHighQualityResampling))
                }
            }
            guard err == kvImageNoError else { return nil }
            scaledBuf = dst
        }

        var hasAlpha = false
        if sourceMayHaveAlpha {
            var i = 3
            while i < scaledBuf.count {
                if scaledBuf[i] < 252 {
                    hasAlpha = true
                    break
                }
                i += 4
            }
        }

        // Step 2: Center inside cellPx x cellPx and extrude edge pixels to tile boundaries.
        let boxX = (cellPx - dstW) / 2
        let boxY = (cellPx - dstH) / 2
        let cellBPR = cellPx * 4
        var cellBuf = [UInt8](repeating: 0, count: cellPx * cellBPR)

        cellBuf.withUnsafeMutableBytes { dRaw in
            scaledBuf.withUnsafeBytes { sRaw in
                guard let dstBase = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                let copyRowBytes = dstW * 4
                for y in 0..<dstH {
                    let sRow = srcBase + y * scaledBPR
                    let dRow = dstBase + (boxY + y) * cellBPR + boxX * 4
                    memcpy(dRow, sRow, copyRowBytes)

                    let leftPixel = UnsafeRawPointer(sRow).load(as: UInt32.self)
                    let rightPixel = UnsafeRawPointer(sRow + (dstW - 1) * 4).load(as: UInt32.self)
                    let dRowFull = UnsafeMutableRawPointer(dstBase + (boxY + y) * cellBPR)
                        .assumingMemoryBound(to: UInt32.self)
                    for x in 0..<boxX {
                        dRowFull[x] = leftPixel
                    }
                    for x in (boxX + dstW)..<cellPx {
                        dRowFull[x] = rightPixel
                    }
                }
                let topRow = dstBase + boxY * cellBPR
                for y in 0..<boxY {
                    memcpy(dstBase + y * cellBPR, topRow, cellBPR)
                }
                let botRow = dstBase + (boxY + dstH - 1) * cellBPR
                for y in (boxY + dstH)..<cellPx {
                    memcpy(dstBase + y * cellBPR, botRow, cellBPR)
                }
            }
        }

        return (cellBuf, dstW, dstH, boxX, boxY, hasAlpha)
    }

    /// Downsample `w x h` BGRA8888 by 2x into `w/2 x h/2` using Lanczos3/high-quality vImage resampling.
    static func downsampleHalfBGRA(_ src: [UInt8], width: Int, height: Int) -> [UInt8]? {
        let nw = max(4, width / 2)
        let nh = max(4, height / 2)
        var dst = [UInt8](repeating: 0, count: nh * nw * 4)
        let err = src.withUnsafeBytes { sRaw in
            dst.withUnsafeMutableBytes { dRaw in
                var vSrc = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sRaw.baseAddress),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 4
                )
                var vDst = vImage_Buffer(
                    data: dRaw.baseAddress,
                    height: vImagePixelCount(nh),
                    width: vImagePixelCount(nw),
                    rowBytes: nw * 4
                )
                return vImageScale_ARGB8888(&vSrc, &vDst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return err == kvImageNoError ? dst : nil
    }

    /// Encode a premultiplied BGRA8 buffer (Display P3 by default) into raw ASTC payload bytes (without 16-byte header).
    /// Supports hardware-accelerated `blockSize = 8` (ASTC 8×8, 75% VRAM reduction) and `blockSize = 4` (ASTC 4×4).
    static func encodeASTCPayload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        blockSize: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        let effBlock = (blockSize == 8) ? 8 : 4
        let bpr = width * 4
        guard width > 0, height > 0, bgra.count >= height * bpr else { return nil }

        // Khronos `.astc` stores blocks bottom-to-top (OpenGL origin), so Apple ImageIO's
        // `org.khronos.astc` encoder vertically flips the input CGImage rows. Pre-flip rows
        // here so the stripped raw ASTC payload uploads upright into Metal's top-left MTLTexture.
        var flippedData = Data(count: height * bpr)
        bgra.withUnsafeBytes { sRaw in
            flippedData.withUnsafeMutableBytes { dRaw in
                guard let sBase = sRaw.baseAddress, let dBase = dRaw.baseAddress else { return }
                for y in 0..<height {
                    memcpy(dBase.advanced(by: y * bpr), sBase.advanced(by: (height - 1 - y) * bpr), bpr)
                }
            }
        }

        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let provider = CGDataProvider(data: flippedData as CFData),
              let cgImg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              )
        else { return nil }

        guard let out = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(out, astcUTType, 1, nil)
        else { return nil }
        let encOpts: [CFString: Any]? = effBlock == 8
            ? [kCGImagePropertyASTCBlockSize: NSNumber(value: 0x88)]
            : nil
        CGImageDestinationAddImage(dest, cgImg, encOpts as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let nsData = out as Data
        let blocksX = (width + effBlock - 1) / effBlock
        let blocksY = (height + effBlock - 1) / effBlock
        let expectedPayload = blocksX * blocksY * 16
        guard nsData.count >= 16 + expectedPayload else { return nil }
        return nsData.subdata(in: 16..<(16 + expectedPayload))
    }

    /// Encode a premultiplied BGRA8 Display P3 buffer (dimensions multiple of 4) into raw ASTC 4x4 payload bytes.
    static func encodeASTC4x4Payload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        encodeASTCPayload(bgra: bgra, width: width, height: height, blockSize: 4, colorSpace: colorSpace)
    }

    /// Encode a premultiplied BGRA8 Display P3 buffer (dimensions multiple of 8) into raw ASTC 8x8 payload bytes.
    static func encodeASTC8x8Payload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        encodeASTCPayload(bgra: bgra, width: width, height: height, blockSize: 8, colorSpace: colorSpace)
    }

    /// Generate ASTC mip chain payloads concatenated (mip 0 ..< mipCount) for a `cellPx x cellPx` extruded BGRA buffer.
    /// Defaults to `L0AstcAtlasStore.defaultAstcBlockSize` (8×8) and Display P3 for 4× VRAM & disk reduction with zero gamut shift.
    static func encodeASTCMipChain(
        bgra: [UInt8],
        cellPx: Int,
        mipCount: Int,
        blockSize: Int = L0AstcAtlasStore.defaultAstcBlockSize,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        let effBlock = (blockSize == 8) ? 8 : 4
        var combined = Data(capacity: expectedTotalAstcBytes(cellPx: cellPx, mipCount: mipCount, blockSize: effBlock))
        var curBuf = bgra
        var curDim = cellPx
        for mip in 0..<mipCount {
            guard let payload = encodeASTCPayload(bgra: curBuf, width: curDim, height: curDim, blockSize: effBlock, colorSpace: colorSpace) else {
                return nil
            }
            combined.append(payload)
            if mip + 1 < mipCount {
                guard let next = downsampleHalfBGRA(curBuf, width: curDim, height: curDim) else {
                    return nil
                }
                curBuf = next
                curDim /= 2
            }
        }
        return combined
    }

    static func expectedTotalAstcBytes(
        cellPx: Int,
        mipCount: Int,
        blockSize: Int = L0AstcAtlasStore.defaultAstcBlockSize
    ) -> Int {
        let effBlock = (blockSize == 8) ? 8 : 4
        var total = 0
        var dim = cellPx
        for _ in 0..<mipCount {
            let bx = (dim + effBlock - 1) / effBlock
            let by = (dim + effBlock - 1) / effBlock
            total += bx * by * 16
            dim = max(effBlock, dim / 2)
        }
        return total
    }
}
