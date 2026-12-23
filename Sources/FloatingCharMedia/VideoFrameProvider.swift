import AVFoundation
import CoreVideo
import FloatingCharCore
import Foundation
import Metal

/// Hardware-decoded, instant-replay looping video provider backed by a single `AVPlayer` +
/// single `AVPlayerItem` permanently bound to `AVPlayerItemVideoOutput` and a reusable
/// `CVMetalTextureCache` (avoiding `AVPlayerLooper` item-detachment stalls on replay).
@MainActor
public final class VideoFrameProvider {
    public let url: URL
    public let nominalFrameRate: Float
    public let durationSeconds: Double
    public let videoPixelFormat: MTLPixelFormat

    private let player: AVPlayer
    private let playerItem: AVPlayerItem
    private let videoOutput: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private var currentCVTexture: CVMetalTexture?
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    private var isSeekingToStart = false

    public private(set) var currentTexture: MTLTexture?
    public private(set) var isPlaying: Bool = false
    public private(set) var loopCount: Int = 0

    public var currentTimeSeconds: Double {
        let s = playerItem.currentTime().seconds
        return (s.isFinite && s >= 0) ? s : 0
    }

    private static nonisolated func loadVideoMetadata(from url: URL) async throws -> (fps: Float, duration: CMTime, isDeepColorSource: Bool, naturalSize: CGSize, isRotated: Bool) {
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
        let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
        let preferredTransform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
        let isRotated = abs(preferredTransform.b) > 0.5 || abs(preferredTransform.c) > 0.5
        let trackRange = try? await videoTrack.load(.timeRange)
        let assetDuration = (try? await asset.load(.duration)) ?? .invalid
        let rawDuration = (trackRange?.duration.isNumeric == true && (trackRange?.duration.seconds ?? 0) > 0)
            ? trackRange!.duration
            : assetDuration

        let formats = (try? await videoTrack.load(.formatDescriptions)) ?? []
        let isDeep = formats.contains { desc in
            if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                if let depth = (exts[kCMFormatDescriptionExtension_Depth as String] as? NSNumber)?.intValue, depth > 24, depth != 32 {
                    return true
                }
                if let transfer = exts[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
                   transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                    || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                    return true
                }
                if let fullRangeDepth = (exts["BitsPerComponent"] as? NSNumber)?.intValue, fullRangeDepth > 8 {
                    return true
                }
            }
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            // ProRes 422/4444 and 10-bit HEVC Main10 often report subType 'apch'/'apcn'/'ap4h'.
            return subType == kCMVideoCodecType_AppleProRes422HQ
                || subType == kCMVideoCodecType_AppleProRes4444
                || subType == kCMVideoCodecType_AppleProRes4444XQ
        }
        return (fps > 0 ? fps : 30, rawDuration, isDeep, naturalSize, isRotated)
    }

    private static nonisolated func loadInitialCGImage(from url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        return try? await generator.image(at: .zero).image
    }

    public init(url: URL, device: MTLDevice, preferDeepColor: Bool = true, maxOutputDimension: Int = 1920) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let metadata = try await Self.loadVideoMetadata(from: url)
        let initialCGImage = await Self.loadInitialCGImage(from: url)
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)

        if metadata.duration.isNumeric && metadata.duration.seconds > 0 {
            item.forwardPlaybackEndTime = metadata.duration
        }

        let useDeepOutput = preferDeepColor && metadata.isDeepColorSource
        let cvFormat: OSType = useDeepOutput ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let metalFormat: MTLPixelFormat = useDeepOutput ? .rgba16Float : .bgra8Unorm

        var outputAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: cvFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        // Cap 4K+ video outputs to 1080p in hardware VideoToolbox to keep RAM strictly < 200 MB.
        let natW = Int(abs(metadata.naturalSize.width).rounded())
        let natH = Int(abs(metadata.naturalSize.height).rounded())
        if !metadata.isRotated && max(natW, natH) > maxOutputDimension && natW > 0 && natH > 0 {
            let scaled = RAMFrameBankPlanner.scaledEvenSize(width: natW, height: natH, maxDimension: maxOutputDimension)
            outputAttributes[kCVPixelBufferWidthKey as String] = scaled.width
            outputAttributes[kCVPixelBufferHeightKey as String] = scaled.height
        }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttributes)
        output.suppressesPlayerRendering = true
        item.add(output)

        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let createdCache = cache else {
            throw MediaError.metalAllocationFailed
        }

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = true
        avPlayer.actionAtItemEnd = .none
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        avPlayer.preventsDisplaySleepDuringVideoPlayback = false

        self.url = url
        self.nominalFrameRate = metadata.fps
        self.durationSeconds = (metadata.duration.isNumeric && metadata.duration.seconds > 0)
            ? metadata.duration.seconds
            : 0
        self.videoPixelFormat = metalFormat
        self.player = avPlayer
        self.playerItem = item
        self.videoOutput = output
        self.textureCache = createdCache

        // Seed an immediate frame texture so editing settings while paused/occluded still redraws.
        if let cgImage = initialCGImage {
            if useDeepOutput, let deepTex = try? StaticPhotoLoader.makeRGBA16FloatTexture(from: cgImage, device: device) {
                self.currentTexture = deepTex
            } else {
                self.currentTexture = try? StaticPhotoLoader.makeRGBATexture(from: cgImage, device: device)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.loopToBeginning()
            }
        }
    }

    deinit {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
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

    /// Immediately seeks back to frame 0 with zero tolerance and resumes playback if active.
    public func replayFromStart() {
        guard !isSeekingToStart else { return }
        isSeekingToStart = true
        let shouldResume = isPlaying
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeekingToStart = false
                if shouldResume && self.isPlaying {
                    self.player.play()
                }
            }
        }
    }

    private func loopToBeginning() {
        guard isPlaying, !isSeekingToStart else { return }
        isSeekingToStart = true
        loopCount += 1
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeekingToStart = false
                if self.isPlaying {
                    self.player.play()
                }
            }
        }
    }

    public func stop() {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentCVTexture = nil
        currentTexture = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        isSeekingToStart = false
        isPlaying = false
    }

    public func copyLatestFrame(forHostTime hostTime: CFTimeInterval = CACurrentMediaTime()) -> MTLTexture? {
        guard let cache = textureCache else { return nil }

        // Proactive near-end wrap eliminates trailing silence/container-padding stalls.
        if isPlaying && !isSeekingToStart && durationSeconds > 0.2 {
            let currentSec = playerItem.currentTime().seconds
            if currentSec.isFinite && currentSec >= durationSeconds - 0.025 {
                loopToBeginning()
            }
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
        guard let cache = textureCache else { return nil }
        let itemTime = playerItem.currentTime()
        guard itemTime.isValid,
              let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return nil
        }
        return wrapPixelBuffer(pixelBuffer, cache: cache)
    }
}
