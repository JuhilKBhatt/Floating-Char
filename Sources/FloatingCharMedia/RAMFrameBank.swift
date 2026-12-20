import CoreGraphics
import Foundation
import Metal

/// GPU-private sequence of pre-encoded video or GIF frames for zero-decoder RAM replay.
/// Replay indexes `textures` directly with zero allocations and zero CPU pixel copies.
public final class RAMFrameBank: @unchecked Sendable {
    public let textures: [MTLTexture]
    public let frameDurations: [TimeInterval]
    public let totalDuration: TimeInterval
    public let nativeFPS: Double
    public let frameSize: CGSize
    public let memoryBytes: Int

    public var frameCount: Int { textures.count }
    public var memoryMB: Double { Double(memoryBytes) / (1024.0 * 1024.0) }

    public init(
        textures: [MTLTexture],
        frameDurations: [TimeInterval],
        nativeFPS: Double,
        frameSize: CGSize,
        memoryBytes: Int
    ) {
        precondition(!textures.isEmpty, "RAMFrameBank requires at least one texture.")
        precondition(textures.count == frameDurations.count, "Frame durations must match texture count.")
        self.textures = textures
        self.frameDurations = frameDurations
        self.totalDuration = frameDurations.reduce(0, +)
        self.nativeFPS = max(1.0, nativeFPS)
        self.frameSize = frameSize
        self.memoryBytes = max(0, memoryBytes)
    }

    @inline(__always)
    public func texture(at index: Int) -> MTLTexture {
        textures[index % textures.count]
    }

    @inline(__always)
    public func duration(at index: Int) -> TimeInterval {
        frameDurations[index % frameDurations.count]
    }
}
