import CoreGraphics
import Foundation
import ImageIO
import Metal

/// Decodes and optionally downsamples a static photo once via `ImageIO` into an `MTLTexture`.
public enum StaticPhotoLoader {
    public static let defaultMaxPixelDimension = 2048

    public static func loadTexture(
        from url: URL,
        device: MTLDevice,
        maxPixelDimension: Int = defaultMaxPixelDimension
    ) throws -> MTLTexture {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            throw MediaError.corruptMedia(url.lastPathComponent)
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelDimension),
            kCGImageSourceShouldCacheImmediately: true
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MediaError.corruptMedia(url.lastPathComponent)
        }

        guard cgImage.width > 0, cgImage.height > 0 else {
            throw MediaError.zeroDimensions
        }

        return try makeRGBATexture(from: cgImage, device: device)
    }

    static func makeRGBATexture(from image: CGImage, device: MTLDevice) throws -> MTLTexture {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        try drawRGBA(image: image, into: &buffer, width: width, height: height, bytesPerRow: bytesPerRow)

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw MediaError.metalAllocationFailed
        }

        buffer.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow
            )
        }
        return texture
    }

    static func drawRGBA(
        image: CGImage,
        into buffer: inout [UInt8],
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else {
            throw MediaError.corruptMedia("Unable to rasterize image frame.")
        }
    }
}
