import AVFoundation
import CoreVideo
import Foundation
import Metal

/// Hardware-decoded, seamlessly looping video provider using `AVQueuePlayer`,
/// `AVPlayerLooper`, `AVPlayerItemVideoOutput`, and a reusable `CVMetalTextureCache`
/// for zero-copy `CVPixelBuffer` → `MTLTexture` handoff (16-bit half-float for 10-bit video).
@MainActor
public final class VideoFrameProvider {
    public let url: URL
    public let nominalFrameRate: Float
    public let videoPixelFormat: MTLPixelFormat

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

    private static nonisolated func loadInitialCGImage(from url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 4096, height: 4096)
        return try? await generator.image(at: .zero).image
    }

    public init(url: URL, device: MTLDevice, preferDeepColor: Bool = true) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let fps = try await Self.loadNominalFrameRate(from: url)
        let initialCGImage = await Self.loadInitialCGImage(from: url)
        let asset = AVURLAsset(url: url)
        let templateItem = AVPlayerItem(asset: asset)

        let cvFormat: OSType = preferDeepColor ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let metalFormat: MTLPixelFormat = preferDeepColor ? .rgba16Float : .bgra8Unorm

        let outputAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: cvFormat,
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
        self.nominalFrameRate = fps
        self.videoPixelFormat = metalFormat
        self.player = queuePlayer
        self.looper = playerLooper
        self.videoOutput = output
        self.textureCache = createdCache

        // Seed an immediate frame texture so editing settings while paused/occluded still redraws.
        if let cgImage = initialCGImage {
            if preferDeepColor, let deepTex = try? StaticPhotoLoader.makeRGBA16FloatTexture(from: cgImage, device: device) {
                self.currentTexture = deepTex
            } else {
                self.currentTexture = try? StaticPhotoLoader.makeRGBATexture(from: cgImage, device: device)
            }
        }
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

    public func copyLatestFrame(forHostTime hostTime: CFTimeInterval = CACurrentMediaTime()) -> MTLTexture? {
        guard let cache = textureCache else { return nil }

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

    func wrapPixelBuffer(_ pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let pfType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let format: MTLPixelFormat = (pfType == kCVPixelFormatType_64RGBAHalf) ? .rgba16Float : .bgra8Unorm

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            format,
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

        currentCVTexture = created
        currentTexture = metalTexture
        return metalTexture
    }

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
