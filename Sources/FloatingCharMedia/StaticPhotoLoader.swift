import CoreGraphics
import Foundation
import ImageIO
import Metal

/// Decodes and downsamples a static photo once via `ImageIO` into an `MTLTexture` capped for
/// ASCII cell sampling so static photos stay well under strict memory budgets.
public enum StaticPhotoLoader {
    public static let defaultMaxPixelDimension = 1600

    public static func loadTexture(
        from url: URL,
        device: MTLDevice,
        maxPixelDimension: Int = defaultMaxPixelDimension,
        preferDeepColor: Bool = true
    ) throws -> MTLTexture {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let cgImage: CGImage = try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else {
                throw MediaError.corruptMedia(url.lastPathComponent)
            }

            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelDimension),
                kCGImageSourceShouldCacheImmediately: false
            ]

            guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw MediaError.corruptMedia(url.lastPathComponent)
            }
            return decoded
        }

        guard cgImage.width > 0, cgImage.height > 0 else {
            throw MediaError.zeroDimensions
        }

        let useDeep = preferDeepColor || cgImage.bitsPerComponent > 8
        if useDeep, let deepTexture = try? makeRGBA16FloatTexture(from: cgImage, device: device) {
            return deepTexture
        }
        return try makeRGBATexture(from: cgImage, device: device)
    }

    public static func makeRGBA16FloatTexture(from image: CGImage, device: MTLDevice) throws -> MTLTexture {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 8
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue

        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 16,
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
            throw MediaError.corruptMedia("Unable to rasterize 16-bit Display P3 image.")
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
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
        bytesPerRow: Int,
        useDisplayP3: Bool = true
    ) throws {
        let colorSpace = (useDisplayP3 ? CGColorSpace(name: CGColorSpace.displayP3) : nil)
            ?? CGColorSpaceCreateDeviceRGB()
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
