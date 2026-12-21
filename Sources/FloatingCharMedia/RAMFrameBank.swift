import CoreGraphics
import Foundation
import Metal

/// GPU-private `type2DArray` sequence of pre-encoded video (NV12 Y+CbCr) or GIF (RGBA8) frames.
/// Using 1–2 texture arrays instead of hundreds of individual `MTLTexture`s eliminates per-frame
/// GPU page-alignment waste and Metal resource descriptor overhead.
public final class RAMFrameBank: @unchecked Sendable {
    /// `.type2DArray` holding either NV12 luma (`.r8Unorm`) or RGBA8 color (`.rgba8Unorm`).
    public let primaryTexture: MTLTexture
    /// `.type2DArray` holding half-resolution NV12 chroma (`.rg8Unorm`), or `nil` for RGBA8 GIFs.
    public let chromaTexture: MTLTexture?
    public let frameDurations: [TimeInterval]
    public let totalDuration: TimeInterval
    public let nativeFPS: Double
    public let frameSize: CGSize
    /// True source aspect size (e.g. 1280×720) used for Fit/Fill UV math even when storage is anisotropic.
    public let displayAspectSize: CGSize
    public let memoryBytes: Int

    public var isNV12: Bool { chromaTexture != nil }
    public var frameCount: Int { frameDurations.count }
    public var memoryMB: Double { Double(memoryBytes) / (1024.0 * 1024.0) }

    public init(
        primaryTexture: MTLTexture,
        chromaTexture: MTLTexture? = nil,
        frameDurations: [TimeInterval],
        nativeFPS: Double,
        frameSize: CGSize,
        displayAspectSize: CGSize? = nil,
        memoryBytes: Int
    ) {
        precondition(!frameDurations.isEmpty, "RAMFrameBank requires at least one frame.")
        precondition(primaryTexture.textureType == .type2DArray, "RAMFrameBank requires a type2DArray texture.")
        precondition(frameDurations.count <= primaryTexture.arrayLength, "Frame count exceeds texture array length.")
        if let chromaTexture {
            precondition(chromaTexture.textureType == .type2DArray, "Chroma texture must be type2DArray.")
            precondition(frameDurations.count <= chromaTexture.arrayLength, "Frame count exceeds chroma array length.")
        }
        self.primaryTexture = primaryTexture
        self.chromaTexture = chromaTexture
        self.frameDurations = frameDurations
        self.totalDuration = frameDurations.reduce(0, +)
        self.nativeFPS = max(1.0, nativeFPS)
        self.frameSize = frameSize
        self.displayAspectSize = displayAspectSize ?? frameSize
        self.memoryBytes = max(0, memoryBytes)
    }

    /// Backwards-compatible accessor returning the primary array texture.
    @inline(__always)
    public func texture(at index: Int) -> MTLTexture {
        primaryTexture
    }

    @inline(__always)
    public func sliceIndex(at index: Int) -> Int {
        index % frameDurations.count
    }

    @inline(__always)
    public func duration(at index: Int) -> TimeInterval {
        frameDurations[index % frameDurations.count]
    }
}
