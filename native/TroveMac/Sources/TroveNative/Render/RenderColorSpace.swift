import CoreGraphics
import Foundation

/// Shared Display P3 color spaces and CoreGraphics bitmap context builders across `Render/`, `Core/`, and `AI/`.
enum RenderColorSpace {
    static let displayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    static let extendedLinearDisplayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        ?? displayP3

    /// IEEE-754 half-float premultiplied-last RGBA16F layout for `.rgba16Float` Extended Linear Display P3 textures.
    static let rgba16FloatBitmapInfo: UInt32 =
        CGBitmapInfo.floatComponents.rawValue
        | CGBitmapInfo.byteOrder16Little.rawValue
        | CGImageAlphaInfo.premultipliedLast.rawValue

    /// `bgra8Unorm` / `bgra8Unorm_srgb` premultiplied-first little-endian layout used by Metal textures.
    static let bgra32BitmapInfo: UInt32 =
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    /// Standard premultiplied-last RGBA8 layout for CGImage rendering.
    static let rgba32BitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedLast.rawValue

    /// Creates a Display P3 BGRA32 `CGContext` backed by caller-owned memory (or CoreGraphics-managed when `data == nil`).
    static func makeP3BGRAContext(
        data: UnsafeMutableRawPointer? = nil,
        width: Int,
        height: Int,
        bytesPerRow: Int? = nil
    ) -> CGContext? {
        CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow ?? (width * 4),
            space: displayP3,
            bitmapInfo: bgra32BitmapInfo
        )
    }

    /// Creates an RGBA8 Display P3 `CGContext`, runs `draw`, and returns the resulting `CGImage`.
    static func makeP3CGImage(
        width: Int,
        height: Int,
        draw: (CGContext) -> Void
    ) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: displayP3,
                  bitmapInfo: rgba32BitmapInfo
              )
        else { return nil }
        draw(ctx)
        return ctx.makeImage()
    }
}
