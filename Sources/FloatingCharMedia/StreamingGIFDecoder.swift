import CoreGraphics
import FloatingCharCore
import Foundation
import ImageIO
import Metal

/// A single streamed GIF frame referencing a reusable ring-buffer `MTLTexture`.
public struct GIFFrame: @unchecked Sendable {
    public let index: Int
    public let texture: MTLTexture
    public let delay: TimeInterval
}

/// Streams animated GIF frames on demand via `CGImageSource` into a reusable 2-texture
/// `MTLTexture` ring buffer and a single reusable CPU RGBA buffer (bounded RAM).
public final class StreamingGIFDecoder {
    public let frameCount: Int
    public let frameSize: CGSize
    public let frameDelays: [TimeInterval]

    private let source: CGImageSource
    private let textures: [MTLTexture]
    private let width: Int
    private let height: Int
    private let bytesPerRow: Int
    private var pixelBuffer: [UInt8]
    private var nextRingSlot: Int = 0
    private var currentIndex: Int = 0

    public init(url: URL, device: MTLDevice, ringSize: Int = 2) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
            throw MediaError.corruptMedia(url.lastPathComponent)
        }

        let count = CGImageSourceGetCount(imageSource)
        guard count > 0 else {
            throw MediaError.corruptMedia("GIF contains no frames.")
        }

        guard let firstProps = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let w = firstProps[kCGImagePropertyPixelWidth] as? Int,
              let h = firstProps[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            throw MediaError.zeroDimensions
        }

        var delays: [TimeInterval] = []
        delays.reserveCapacity(count)
        for index in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(imageSource, index, nil) as? [CFString: Any]
            let gifDict = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let unclamped = (gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
            let clamped = (gifDict?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
            delays.append(GIFTiming.normalizedDelay(unclampedDelay: unclamped, clampedDelay: clamped))
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        let slots = max(1, min(ringSize, 3))
        var pool: [MTLTexture] = []
        pool.reserveCapacity(slots)
        for _ in 0..<slots {
            guard let texture = device.makeTexture(descriptor: desc) else {
                throw MediaError.metalAllocationFailed
            }
            pool.append(texture)
        }

        self.source = imageSource
        self.frameCount = count
        self.frameSize = CGSize(width: w, height: h)
        self.frameDelays = delays
        self.textures = pool
        self.width = w
        self.height = h
        self.bytesPerRow = w * 4
        self.pixelBuffer = [UInt8](repeating: 0, count: w * h * 4)
    }

    /// Decodes frame at `currentIndex`, advances `currentIndex` with wrap-around, and uploads
    /// into the next reusable ring-buffer texture slot.
    public func nextFrame() throws -> GIFFrame {
        let frame = try decodeFrame(at: currentIndex)
        currentIndex = (currentIndex + 1) % frameCount
        return frame
    }

    /// Decodes a specific frame index into the next reusable ring-buffer slot.
    public func decodeFrame(at index: Int) throws -> GIFFrame {
        let safeIndex = ((index % frameCount) + frameCount) % frameCount
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let image = CGImageSourceCreateImageAtIndex(source, safeIndex, options as CFDictionary) else {
            throw MediaError.corruptMedia("Unable to decode GIF frame \(safeIndex).")
        }

        try StaticPhotoLoader.drawRGBA(
            image: image,
            into: &pixelBuffer,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )

        let texture = textures[nextRingSlot]
        nextRingSlot = (nextRingSlot + 1) % textures.count

        pixelBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow
            )
        }

        return GIFFrame(index: safeIndex, texture: texture, delay: frameDelays[safeIndex])
    }

    public func reset() {
        currentIndex = 0
    }
}
