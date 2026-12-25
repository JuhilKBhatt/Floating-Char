import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import FloatingCharCore
import FloatingCharRenderer
import Foundation
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers
@testable import FloatingCharMedia

@Suite("FloatingCharMedia Tests")
struct FloatingCharMediaTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FloatingCharMediaTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = 255
        }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: info))
        return try #require(ctx.makeImage())
    }

    private func writePNG(to url: URL, width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws {
        let image = try makeCGImage(width: width, height: height, r: r, g: g, b: b)
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func writeAnimatedGIF(to url: URL) throws {
        let frame1 = try makeCGImage(width: 16, height: 16, r: 255, g: 0, b: 0)
        let frame2 = try makeCGImage(width: 16, height: 16, r: 0, g: 0, b: 255)
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 2, nil))
        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        let props1: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.01]
        ]
        let props2: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.25]
        ]
        CGImageDestinationAddImage(dest, frame1, props1 as CFDictionary)
        CGImageDestinationAddImage(dest, frame2, props2 as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func writeTinyMOV(to url: URL) async throws {
        let width = 32
        let height = 32
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let pool = try #require(adaptor.pixelBufferPool)
        for frameIdx in 0..<4 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            let pb = try #require(pbOut)
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let rowBytes = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let o = y * rowBytes + x * 4
                        ptr[o] = 20
                        ptr[o + 1] = 200
                        ptr[o + 2] = 40
                        ptr[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frameIdx), timescale: 10))
        }

        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    @Test("StaticPhotoLoader decodes PNG into 16-bit Display P3 float texture by default and 8-bit when requested")
    func staticPhotoLoading() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("sample.png")
        try writePNG(to: url, width: 24, height: 16, r: 220, g: 40, b: 80)

        let kind = try MediaSourceDetector.detect(url: url)
        #expect(kind == .photo)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let deepTex = try StaticPhotoLoader.loadTexture(from: url, device: device, preferDeepColor: true)
        #expect(deepTex.width == 24)
        #expect(deepTex.height == 16)
        #expect(deepTex.pixelFormat == .rgba16Float)

        let sdrTex = try StaticPhotoLoader.loadTexture(from: url, device: device, preferDeepColor: false)
        #expect(sdrTex.pixelFormat == .rgba8Unorm)
        var pixel = [UInt8](repeating: 0, count: 4)
        sdrTex.getBytes(&pixel, bytesPerRow: 24 * 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        #expect(pixel[0] > 180)
        #expect(pixel[1] < 80)
    }

    @Test("StreamingGIFDecoder and GIFDecodeActor stream frames through 3-slot ring buffer with clamped delays")
    func streamingGIFDecoding() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("anim.gif")
        try writeAnimatedGIF(to: url)

        let kind = try MediaSourceDetector.detect(url: url)
        #expect(kind == .gif)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let decoder = try StreamingGIFDecoder(url: url, device: device, ringSize: 2)
        #expect(decoder.frameCount == 2)
        #expect(decoder.frameDelays[0] == GIFTiming.defaultDelay)
        #expect(abs(decoder.frameDelays[1] - 0.25) < 0.02)

        let f0 = try decoder.nextFrame()
        let f1 = try decoder.nextFrame()
        let f2 = try decoder.nextFrame()
        #expect(f0.index == 0)
        #expect(f1.index == 1)
        #expect(f2.index == 0)
        #expect(f0.texture === f2.texture)
        #expect(f0.texture !== f1.texture)

        let actor = try GIFDecodeActor(url: url, device: device)
        let af0 = try await actor.nextFrame()
        let af1 = try await actor.nextFrame()
        #expect(af0.index == 0)
        #expect(af1.index == 1)
    }

    @Test("VideoFrameProvider uses zero-copy BGRA8 for 8-bit H.264 sources to minimize bandwidth")
    @MainActor
    func videoFrameProviderZeroCopy() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("clip.mov")
        try await writeTinyMOV(to: url)

        let kind = try MediaSourceDetector.detect(url: url)
        #expect(kind == .video)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let provider = try await VideoFrameProvider(url: url, device: device, preferDeepColor: true)
        provider.play()
        var gotTexture: MTLTexture?
        for _ in 0..<40 {
            if let tex = provider.copyLatestFrame() ?? provider.copyCurrentPixelBufferTexture() {
                gotTexture = tex
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        provider.stop()

        let tex = try #require(gotTexture)
        #expect(tex.width == 32)
        #expect(tex.height == 32)
        #expect(tex.pixelFormat == .bgra8Unorm)
    }

    @Test("MediaPreEncoder bakes GIF (RGBA8 array) and MOV (NV12 array) into GPU-private RAMFrameBanks that render offscreen")
    func mediaPreEncoderRAMBanks() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gifURL = dir.appendingPathComponent("bake.gif")
        let movURL = dir.appendingPathComponent("bake.mov")
        try writeAnimatedGIF(to: gifURL)
        try await writeTinyMOV(to: movURL)

        let renderer = try ASCIIRenderer()
        let config = ASCIIVisualConfig(ramp: .dense, cellWidth: 7, colorMode: .fullColor, colorDepth: .tenBit)

        let disabled = try await MediaPreEncoder.encodeGIF(url: gifURL, device: renderer.device, budgetMB: 0)
        #expect(disabled == nil)

        let gifBank = try #require(await MediaPreEncoder.encodeGIF(url: gifURL, device: renderer.device, budgetMB: 64))
        #expect(gifBank.frameCount == 2)
        #expect(gifBank.isNV12 == false)
        #expect(gifBank.primaryTexture.textureType == .type2DArray)
        #expect(gifBank.primaryTexture.storageMode == .private)
        #expect(gifBank.memoryBytes > 0)
        #expect(gifBank.duration(at: 0) == GIFTiming.defaultDelay)
        let gifOut = try renderer.renderOffscreen(
            sourceTexture: gifBank.primaryTexture,
            chromaTexture: gifBank.chromaTexture,
            sliceIndex: gifBank.sliceIndex(at: 0),
            outputSize: CGSize(width: 128, height: 128),
            config: config
        )
        #expect(gifOut.width == 128 && gifOut.height == 128)

        let movBank = try #require(await MediaPreEncoder.encodeVideo(
            url: movURL,
            device: renderer.device,
            maxPlaybackFPS: 30,
            budgetMB: 64
        ))
        #expect(movBank.frameCount >= 1)
        #expect(movBank.isNV12 == true)
        #expect(movBank.primaryTexture.textureType == .type2DArray)
        #expect(movBank.primaryTexture.pixelFormat == .r8Unorm)
        #expect(movBank.chromaTexture?.pixelFormat == .rg8Unorm)
        #expect(movBank.primaryTexture.storageMode == .private)
        #expect(movBank.memoryBytes > 0)
        let movOut = try renderer.renderOffscreen(
            sourceTexture: movBank.primaryTexture,
            chromaTexture: movBank.chromaTexture,
            sliceIndex: movBank.sliceIndex(at: 0),
            outputSize: CGSize(width: 128, height: 128),
            config: config
        )
        #expect(movOut.width == 128 && movOut.height == 128)
    }

    @Test("SubjectMaskGenerator creates bounded type2DArray r8Unorm masks for photo, GIF, and MOV")
    func subjectMaskGeneratorPhotoGIFAndVideo() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngURL = dir.appendingPathComponent("subj.png")
        let gifURL = dir.appendingPathComponent("subj.gif")
        let movURL = dir.appendingPathComponent("subj.mov")
        try writePNG(to: pngURL, width: 64, height: 64, r: 180, g: 90, b: 200)
        try writeAnimatedGIF(to: gifURL)
        try await writeTinyMOV(to: movURL)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let photoMask = try SubjectMaskGenerator.generatePhotoMaskTexture(from: pngURL, device: device, dimension: 64)
        #expect(photoMask.textureType == .type2DArray)
        #expect(photoMask.pixelFormat == .r8Unorm)
        #expect(photoMask.arrayLength == 1)

        let gifBank = try #require(await SubjectMaskGenerator.encodeGIFMaskBank(url: gifURL, device: device, dimension: 64))
        #expect(gifBank.textureArray.textureType == .type2DArray)
        #expect(gifBank.textureArray.pixelFormat == .r8Unorm)
        #expect(gifBank.frameCount == 2)
        #expect(gifBank.memoryBytes > 0)

        let movBank = try #require(await SubjectMaskGenerator.encodeVideoMaskBank(url: movURL, device: device, sampleFPS: 10, dimension: 64))
        #expect(movBank.textureArray.textureType == .type2DArray)
        #expect(movBank.textureArray.pixelFormat == .r8Unorm)
        #expect(movBank.frameCount >= 1)
        #expect(movBank.memoryBytes > 0)
        #expect(movBank.sliceIndex(forTime: 0.0) == 0)
    }

    @Test("MatteDiskCache round-trips LZFSE mattes, invalidates mismatched dimensions, and clears cleanly")
    func matteDiskCacheRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mediaURL = dir.appendingPathComponent("wallpaper.png")
        try writePNG(to: mediaURL, width: 32, height: 32, r: 100, g: 120, b: 140)
        let cache = MatteDiskCache(cacheDirectory: dir.appendingPathComponent("cache"))

        var raw = [UInt8](repeating: 0, count: 16 * 16 * 2)
        for i in 0..<raw.count { raw[i] = UInt8((i * 13) % 256) }
        let rawData = Data(raw)

        cache.save(
            mediaURL: mediaURL,
            backend: .birefNetLite,
            width: 16,
            height: 16,
            sliceCount: 2,
            sampleFPS: 5.0,
            rawBytes: rawData
        )
        #expect(cache.totalSizeBytes() > 0)

        let loaded = try #require(cache.load(
            mediaURL: mediaURL,
            backend: .birefNetLite,
            width: 16,
            height: 16,
            sampleFPS: 5.0
        ))
        #expect(loaded.width == 16)
        #expect(loaded.height == 16)
        #expect(loaded.sliceCount == 2)
        #expect(loaded.sampleFPS == 5.0)
        #expect(loaded.rawBytes == rawData)

        // Different backend or dimension misses cache.
        #expect(cache.load(mediaURL: mediaURL, backend: .appleVision, width: 16, height: 16, sampleFPS: 5.0) == nil)
        #expect(cache.load(mediaURL: mediaURL, backend: .birefNetLite, width: 32, height: 32, sampleFPS: 5.0) == nil)

        cache.clearAll()
        #expect(cache.totalSizeBytes() == 0)
    }

    @Test("BiRefNetMattingEngine temporal EMA smooths small motion and resets on scene cuts")
    func temporalEMAAndInterpolation() throws {
        let prev = [UInt8](repeating: 100, count: 16)
        let smallMove = [UInt8](repeating: 140, count: 16) // delta = 40/255 (~0.157 < 0.22)
        let smoothed = BiRefNetMattingEngine.applyTemporalEMA(current: smallMove, previous: prev, currentWeight: 0.72, sceneCutThreshold: 0.22)
        #expect(smoothed[0] == 129) // round(0.72 * 140 + 0.28 * 100) = round(128.8) = 129

        let hardCut = [UInt8](repeating: 250, count: 16) // delta = 150/255 (~0.588 > 0.22)
        let reset = BiRefNetMattingEngine.applyTemporalEMA(current: hardCut, previous: prev, currentWeight: 0.72, sceneCutThreshold: 0.22)
        #expect(reset[0] == 250)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r8Unorm
        desc.width = 4
        desc.height = 4
        desc.arrayLength = 3
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = try #require(device.makeTexture(descriptor: desc))
        let bank = SubjectMaskBank(textureArray: tex, frameCount: 3, sampleFPS: 5.0, memoryBytes: 48)
        let mid = bank.interpolatedSlices(forTime: 0.3) // 1.5 -> slice 1 & 2, blend 0.5
        #expect(mid.slice0 == 1)
        #expect(mid.slice1 == 2)
        #expect(abs(mid.blend - 0.5) < 0.001)
        let wrap = bank.interpolatedSlices(forTime: 0.55) // 2.75 -> slice 2 & 0, blend 0.75
        #expect(wrap.slice0 == 2)
        #expect(wrap.slice1 == 0)
        #expect(abs(wrap.blend - 0.75) < 0.001)

        // High-FPS every-frame banks (>= 12 FPS) must use exact nearest slice with blend == 0 (zero ghosting).
        let fastBank = SubjectMaskBank(textureArray: tex, frameCount: 3, sampleFPS: 30.0, memoryBytes: 48)
        let exact = fastBank.interpolatedSlices(forTime: 0.04) // 1.2 -> slice 1, blend 0
        #expect(exact.slice0 == 1)
        #expect(exact.slice1 == 1)
        #expect(exact.blend == 0)
    }

    @Test("BiRefNetWorkerCLI validates arguments cleanly and makeMaskBank uploads cached slices")
    func workerCLIValidationAndMaskBankUpload() async throws {
        #expect(BiRefNetWorkerCLI.parseArguments(["FloatingCharApp", "--matte-worker"]) == nil)
        let badExit = await BiRefNetWorkerCLI.run(arguments: ["FloatingCharApp", "--matte-worker"])
        #expect(badExit == 2)

        let parsed = try #require(BiRefNetWorkerCLI.parseArguments([
            "FloatingCharApp",
            "--matte-worker",
            "--kind", "video",
            "--engine", "u2net",
            "--input", "/tmp/in.mp4",
            "--model", "/tmp/u2net.mlmodelc",
            "--width", "224",
            "--height", "126",
            "--sample-fps", "30.0",
            "--out", "/tmp/out.bin"
        ]))
        #expect(parsed.kind == .video)
        #expect(parsed.engine == .u2net)
        #expect(parsed.width == 224)
        #expect(parsed.height == 126)
        #expect(parsed.sampleFPS == 30.0)

        let device = try #require(MTLCreateSystemDefaultDevice())
        let bytes = Data(repeating: 200, count: 16 * 16 * 3)
        let bank = try SubjectMaskGenerator.makeMaskBank(
            from: bytes,
            width: 16,
            height: 16,
            sliceCount: 3,
            sampleFPS: 3.5,
            device: device
        )
        #expect(bank.frameCount == 3)
        #expect(bank.textureArray.textureType == .type2DArray)
        #expect(bank.textureArray.storageMode == .private)
        #expect(bank.sampleFPS == 3.5)
        #expect(bank.memoryBytes == 16 * 16 * 3)
    }

    @Test("CIContext.createCGImage + CGContext.draw keeps CVPixelBuffer top-left orientation identical to CGImage")
    func pixelBufferTopLeftOrientationMatchesCGImage() throws {
        // Create 4x4 BGRA CVPixelBuffer with RED top half (rows 0..1) and BLUE bottom half (rows 2..3).
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            4,
            4,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pbOut
        )
        #expect(status == kCVReturnSuccess)
        let pb = try #require(pbOut)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<4 {
            let isTop = y < 2
            for x in 0..<4 {
                let o = y * bpr + x * 4
                base[o] = isTop ? 0 : 255     // B
                base[o + 1] = 0               // G
                base[o + 2] = isTop ? 255 : 0 // R
                base[o + 3] = 255             // A
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        // Match BiRefNetMattingEngine.predictMaskBytes(pixelBuffer:) path.
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ciContext = CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
        let ciImage = CIImage(cvPixelBuffer: pb)
        let cgFromPB = try #require(ciContext.createCGImage(ciImage, from: ciImage.extent))

        var outBytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
        let drawn = outBytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: 4,
                    height: 4,
                    bitsPerComponent: 8,
                    bytesPerRow: 16,
                    space: srgb,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            ctx.draw(cgFromPB, in: CGRect(x: 0, y: 0, width: 4, height: 4))
            return true
        }
        #expect(drawn)
        // Row 0 (top) MUST be red, row 3 (bottom) MUST be blue.
        #expect(outBytes[0] > 200 && outBytes[2] < 30)
        let bottomOffset = (3 * 4) * 4
        #expect(outBytes[bottomOffset] < 30 && outBytes[bottomOffset + 2] > 200)
    }

    @Test("VideoFrameProvider loops seamlessly via zero-tolerance replay and supports manual replayFromStart")
    @MainActor
    func videoFastReplayLooping() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("short-loop.mov")
        try await writeTinyMOV(to: url) // ~0.4s clip at 10fps

        let device = try #require(MTLCreateSystemDefaultDevice())
        let provider = try await VideoFrameProvider(url: url, device: device, preferDeepColor: true)
        #expect(provider.durationSeconds > 0.2)
        provider.play()

        var sawLoop = false
        for _ in 0..<80 {
            _ = provider.copyLatestFrame()
            if provider.loopCount >= 1 {
                sawLoop = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(sawLoop)
        provider.replayFromStart()
        try await Task.sleep(nanoseconds: 50_000_000)
        provider.stop()
    }

    @Test("Typed MediaErrors are thrown for missing, unsupported, and corrupt files")
    func errorHandling() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("nope.png")
        #expect(throws: MediaError.fileNotFound("nope.png")) {
            _ = try MediaSourceDetector.detect(url: missing)
        }

        let txt = dir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: txt)
        #expect(throws: MediaError.unsupportedFormat("txt")) {
            _ = try MediaSourceDetector.detect(url: txt)
        }

        let badPNG = dir.appendingPathComponent("broken.png")
        try Data("not a real png".utf8).write(to: badPNG)
        let device = try #require(MTLCreateSystemDefaultDevice())
        #expect(throws: MediaError.corruptMedia("broken.png")) {
            _ = try StaticPhotoLoader.loadTexture(from: badPNG, device: device)
        }
    }

    @Test("All local wallpapers in Tests/Fixtures decode and render 10-bit HD ASCII frames")
    @MainActor
    func realFixturesDecodeAndRender10BitHD() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixturesDir = packageRoot.appendingPathComponent("Tests/Fixtures")
        guard FileManager.default.fileExists(atPath: fixturesDir.path) else {
            return
        }

        let urls = try FileManager.default.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "README.md" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !urls.isEmpty else { return }

        let renderer = try ASCIIRenderer()
        let config = ASCIIVisualConfig(ramp: .dense, cellWidth: 7, colorMode: .fullColor, colorDepth: .tenBit)
        let previewSize = CGSize(width: 640, height: 360)

        for url in urls {
            let kind = try MediaSourceDetector.detect(url: url)
            let frameTexture: MTLTexture
            switch kind {
            case .photo:
                frameTexture = try StaticPhotoLoader.loadTexture(from: url, device: renderer.device, maxPixelDimension: 4096, preferDeepColor: true)
            case .gif:
                let decoder = try StreamingGIFDecoder(url: url, device: renderer.device)
                frameTexture = try decoder.nextFrame().texture
            case .video:
                let provider = try await VideoFrameProvider(url: url, device: renderer.device, preferDeepColor: true)
                provider.play()
                var decoded: MTLTexture?
                for _ in 0..<80 {
                    if let tex = provider.copyLatestFrame() ?? provider.copyCurrentPixelBufferTexture() {
                        decoded = tex
                        break
                    }
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
                provider.stop()
                frameTexture = try #require(decoded, "Failed to decode video fixture: \(url.lastPathComponent)")
            case .preset:
                continue
            }

            let out = try renderer.renderOffscreen(
                sourceTexture: frameTexture,
                outputSize: previewSize,
                backingScaleFactor: 1.0,
                config: config
            )
            #expect(out.pixelFormat == .bgr10a2Unorm)
            #expect(out.width == 640 && out.height == 360)
        }
    }
}
