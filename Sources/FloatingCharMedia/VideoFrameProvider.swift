import AVFoundation
import CoreVideo
import Foundation
import Metal

/// Hardware-decoded, seamlessly looping video provider using `AVQueuePlayer`,
/// `AVPlayerLooper`, `AVPlayerItemVideoOutput`, and a reusable `CVMetalTextureCache`
/// for zero-copy `CVPixelBuffer` → `MTLTexture` handoff.
@MainActor
public final class VideoFrameProvider {
    public let url: URL
    public let nominalFrameRate: Float

    private let player: AVQueuePlayer
    private let looper: AVPlayerLooper
    private let videoOutput: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private var currentCVTexture: CVMetalTexture?

    public private(set) var currentTexture: MTLTexture?
    public private(set) var isPlaying: Bool = false

    private static nonisolated func loadNominalFrameRate(from url: URL) async throws -> Float {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw MediaError.corruptMedia(error.localizedDescription)
        }
        guard let videoTrack = tracks.first else {
            throw MediaError.noVideoTrack
        }
        let fps = (try? await videoTrack.load(.nominalFrameRate)) ?? 30
        return fps > 0 ? fps : 30
    }

    public init(url: URL, device: MTLDevice) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let fps = try await Self.loadNominalFrameRate(from: url)
        let asset = AVURLAsset(url: url)
        let templateItem = AVPlayerItem(asset: asset)

        let outputAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttributes)
        templateItem.add(output)

        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let createdCache = cache else {
            throw MediaError.metalAllocationFailed
        }

        let queuePlayer = AVQueuePlayer()
        queuePlayer.isMuted = true
        queuePlayer.actionAtItemEnd = .none
        queuePlayer.preventsDisplaySleepDuringVideoPlayback = false

        let playerLooper = AVPlayerLooper(player: queuePlayer, templateItem: templateItem)

        self.url = url
        self.nominalFrameRate = fps > 0 ? fps : 30
        self.player = queuePlayer
        self.looper = playerLooper
        self.videoOutput = output
        self.textureCache = createdCache
    }

    public func play() {
        player.play()
        isPlaying = true
    }

    public func pause() {
        player.pause()
        isPlaying = false
    }

    public func stop() {
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
        currentCVTexture = nil
        currentTexture = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        isPlaying = false
    }

    /// Pulls a new hardware-decoded frame if available and wraps it zero-copy as an `MTLTexture`.
    /// Returns the new `MTLTexture`, or `nil` when no newer frame is ready for `hostTime`.
    public func copyLatestFrame(forHostTime hostTime: CFTimeInterval = CACurrentMediaTime()) -> MTLTexture? {
        guard let cache = textureCache else { return nil }

        // Ensure the active item carries our video output (AVPlayerLooper duplicates items).
        if let currentItem = player.currentItem, !currentItem.outputs.contains(videoOutput) {
            currentItem.add(videoOutput)
        }

        let itemTime = videoOutput.itemTime(forHostTime: hostTime)
        guard itemTime.isValid, videoOutput.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return nil
        }

        return wrapPixelBuffer(pixelBuffer, cache: cache)
    }

    /// Zero-copy wraps a `CVPixelBuffer` into an `MTLTexture` using the cached `CVMetalTextureCache`.
    func wrapPixelBuffer(_ pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess,
              let created = cvTexture,
              let metalTexture = CVMetalTextureGetTexture(created) else {
            return nil
        }

        // Retain the CVMetalTexture backing for the lifetime of the current frame.
        currentCVTexture = created
        currentTexture = metalTexture
        return metalTexture
    }

    /// Utility to check whether a pixel buffer is available synchronously (used by tests & warmup).
    public func copyCurrentPixelBufferTexture() -> MTLTexture? {
        guard let cache = textureCache,
              let currentItem = player.currentItem else { return nil }
        if !currentItem.outputs.contains(videoOutput) {
            currentItem.add(videoOutput)
        }
        let itemTime = currentItem.currentTime()
        guard itemTime.isValid,
              let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return nil
        }
        return wrapPixelBuffer(pixelBuffer, cache: cache)
    }
}
