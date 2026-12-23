import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import FloatingCharCore
import Foundation
import ImageIO

/// Headless CLI entrypoint executed when `FloatingCharApp` is spawned with `--matte-worker`.
///
/// Running CoreML / MPSGraph inside a short-lived child process guarantees the macOS kernel
/// reclaims **100% of CoreML/MPSGraph/ANE dirty pages (`0.0 MB` residue)** the moment extraction
/// completes, keeping the main wallpaper process strictly under `200 MB` RAM.
public enum BiRefNetWorkerCLI {
    public enum Kind: String, Sendable {
        case photo
        case videoInit = "video-init"
        case gif
        case video
    }

    public struct Arguments: Equatable, Sendable {
        public let kind: Kind
        public let inputURL: URL
        public let modelURL: URL
        public let dimension: Int
        public let sampleFPS: Double?
        public let outputURL: URL
    }

    public static func parseArguments(_ args: [String]) -> Arguments? {
        var values: [String: String] = [:]
        var i = 1
        while i < args.count {
            let key = args[i]
            if key == "--matte-worker" {
                i += 1
                continue
            }
            if key.hasPrefix("--"), i + 1 < args.count {
                values[key] = args[i + 1]
                i += 2
            } else {
                i += 1
            }
        }

        guard let kindRaw = values["--kind"],
              let kind = Kind(rawValue: kindRaw),
              let inputPath = values["--input"], !inputPath.isEmpty,
              let modelPath = values["--model"], !modelPath.isEmpty,
              let dimRaw = values["--dim"], let dim = Int(dimRaw), dim >= 16,
              let outPath = values["--out"], !outPath.isEmpty else {
            return nil
        }

        let sampleFPS = values["--sample-fps"].flatMap(Double.init)
        return Arguments(
            kind: kind,
            inputURL: URL(fileURLWithPath: inputPath),
            modelURL: URL(fileURLWithPath: modelPath),
            dimension: dim,
            sampleFPS: sampleFPS,
            outputURL: URL(fileURLWithPath: outPath)
        )
    }

    public static func run(arguments: [String]) async -> Int32 {
        guard let parsed = parseArguments(arguments) else {
            writeStderr("usage: --matte-worker --kind <photo|video-init|gif|video> --input <path> --model <path> --dim <int> [--sample-fps <double>] --out <path>\n")
            return 2
        }

        do {
            switch parsed.kind {
            case .photo:
                try runPhoto(parsed)
            case .videoInit:
                try await runVideoInit(parsed)
            case .gif:
                try runGIF(parsed)
            case .video:
                try await runVideo(parsed)
            }
            return 0
        } catch {
            writeStderr("BiRefNetWorkerCLI error: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func emitProgress(_ fraction: Double) {
        let clamped = min(1.0, max(0.0, fraction))
        let line = String(format: "PROGRESS:%.3f\n", clamped)
        fputs(line, stdout)
        fflush(stdout)
    }

    private static func writeStderr(_ message: String) {
        fputs(message, stderr)
        fflush(stderr)
    }

    private static func runPhoto(_ args: Arguments) throws {
        let cgImage: CGImage = try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(args.inputURL as CFURL, sourceOptions as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else {
                throw MediaError.corruptMedia(args.inputURL.lastPathComponent)
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let img = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw MediaError.corruptMedia(args.inputURL.lastPathComponent)
            }
            return img
        }

        let engine = try BiRefNetMattingEngine(compiledModelURL: args.modelURL)
        let bytes = try engine.predictMaskBytes(cgImage: cgImage, targetWidth: args.dimension, targetHeight: args.dimension)
        try Data(bytes).write(to: args.outputURL, options: .atomic)
        emitProgress(1.0)
    }

    private static func runVideoInit(_ args: Arguments) async throws {
        let asset = AVURLAsset(url: args.inputURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        let cgImage = try await generator.image(at: .zero).image

        let engine = try BiRefNetMattingEngine(compiledModelURL: args.modelURL)
        let bytes = try engine.predictMaskBytes(cgImage: cgImage, targetWidth: args.dimension, targetHeight: args.dimension)
        try Data(bytes).write(to: args.outputURL, options: .atomic)
        emitProgress(1.0)
    }

    private static func runGIF(_ args: Arguments) throws {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(args.inputURL as CFURL, sourceOptions as CFDictionary) else {
            throw MediaError.corruptMedia(args.inputURL.lastPathComponent)
        }
        let totalFrames = CGImageSourceGetCount(imageSource)
        guard totalFrames > 0 else {
            throw MediaError.corruptMedia("GIF contains no frames.")
        }

        let sliceCount = min(RAMFrameBankPlanner.maxArraySlices, totalFrames)
        let dim = args.dimension
        let sampleFPS = args.sampleFPS ?? 15.0
        let engine = try BiRefNetMattingEngine(compiledModelURL: args.modelURL)

        var output = Data(capacity: 12 + sliceCount * dim * dim)
        appendSequenceHeader(to: &output, sliceCount: 0, sampleFPS: sampleFPS)

        var previousBytes: [UInt8]?
        var writtenCount = 0
        let frameOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]

        for index in 0..<sliceCount {
            var frameErr: Error?
            autoreleasepool {
                guard let image = CGImageSourceCreateImageAtIndex(imageSource, index, frameOptions as CFDictionary) else {
                    return
                }
                do {
                    let raw = try engine.predictMaskBytes(cgImage: image, targetWidth: dim, targetHeight: dim)
                    let smoothed = BiRefNetMattingEngine.applyTemporalEMA(current: raw, previous: previousBytes)
                    previousBytes = smoothed
                    output.append(contentsOf: smoothed)
                    writtenCount += 1
                } catch {
                    frameErr = error
                }
            }
            if let frameErr { throw frameErr }
            emitProgress(min(0.99, Double(index + 1) / Double(sliceCount)))
        }

        guard writtenCount > 0 else {
            throw MediaError.corruptMedia("Failed to extract any GIF matte frames.")
        }
        patchSequenceHeader(in: &output, sliceCount: writtenCount, sampleFPS: sampleFPS)
        try output.write(to: args.outputURL, options: .atomic)
        emitProgress(1.0)
    }

    private static func runVideo(_ args: Arguments) async throws {
        let asset = AVURLAsset(url: args.inputURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw MediaError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFPSRaw = (try? await videoTrack.load(.nominalFrameRate)) ?? 30
        let nominalFPS = Double(nominalFPSRaw > 0 ? nominalFPSRaw : 30)
        let trackRange = try? await videoTrack.load(.timeRange)
        let assetDuration = (try? await asset.load(.duration)) ?? .invalid
        let rawDuration = (trackRange?.duration.isNumeric == true && (trackRange?.duration.seconds ?? 0) > 0)
            ? trackRange!.duration.seconds
            : (assetDuration.isNumeric ? assetDuration.seconds : 0)
        guard rawDuration > 0 else {
            throw MediaError.corruptMedia("Video duration is zero.")
        }

        let adaptiveFPS = min(4.0, max(1.5, 40.0 / max(1.0, rawDuration)))
        let requestedSampleFPS = args.sampleFPS ?? adaptiveFPS
        let clampedSampleFPS = max(1.0, min(requestedSampleFPS, nominalFPS))
        let stride = max(1, Int(floor(nominalFPS / clampedSampleFPS)))
        let effectiveSampleFPS = nominalFPS / Double(stride)
        let estimatedSlices = min(RAMFrameBankPlanner.maxArraySlices, max(1, Int(ceil(rawDuration * effectiveSampleFPS))))

        let isRotated = abs(preferredTransform.b) > 0.5 || abs(preferredTransform.c) > 0.5
        let displaySize = naturalSize.applying(preferredTransform)
        let uprightWidth = max(16, Int(abs(displaySize.width).rounded()))
        let uprightHeight = max(16, Int(abs(displaySize.height).rounded()))
        let decodeSize = RAMFrameBankPlanner.scaledEvenSize(width: uprightWidth, height: uprightHeight, maxDimension: 1024)

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: decodeSize.width,
            kCVPixelBufferHeightKey as String: decodeSize.height
        ]

        let output: AVAssetReaderOutput
        if isRotated {
            let comp = AVMutableVideoComposition()
            comp.renderSize = CGSize(width: decodeSize.width, height: decodeSize.height)
            comp.frameDuration = CMTime(value: 1, timescale: max(1, Int32(nominalFPS.rounded())))
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: max(rawDuration, 0.1), preferredTimescale: 600))
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            let scaleX = CGFloat(decodeSize.width) / max(1, abs(displaySize.width))
            let scaleY = CGFloat(decodeSize.height) / max(1, abs(displaySize.height))
            let transformedBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            var t = preferredTransform
            t.tx -= transformedBounds.minX
            t.ty -= transformedBounds.minY
            t = t.concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
            layerInstruction.setTransform(t, at: .zero)
            instruction.layerInstructions = [layerInstruction]
            comp.instructions = [instruction]

            let compOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: outputSettings)
            compOutput.videoComposition = comp
            compOutput.alwaysCopiesSampleData = false
            output = compOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        }

        guard reader.canAdd(output) else {
            throw MediaError.corruptMedia("Unable to attach worker video reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaError.corruptMedia(reader.error?.localizedDescription ?? "Worker failed to start AVAssetReader.")
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let dim = args.dimension
        let engine = try BiRefNetMattingEngine(compiledModelURL: args.modelURL)

        var buffer = Data(capacity: 12 + estimatedSlices * dim * dim)
        appendSequenceHeader(to: &buffer, sliceCount: 0, sampleFPS: effectiveSampleFPS)

        var previousBytes: [UInt8]?
        var decodedIndex = 0
        var writtenCount = 0
        var reachedEOF = false

        while !reachedEOF && writtenCount < estimatedSlices {
            var keptFrame = false
            var frameErr: Error?
            autoreleasepool {
                guard let sb = output.copyNextSampleBuffer() else {
                    reachedEOF = true
                    return
                }
                let keep = (decodedIndex % stride == 0)
                decodedIndex += 1
                guard keep, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                keptFrame = true
                do {
                    let raw = try engine.predictMaskBytes(pixelBuffer: pb, targetWidth: dim, targetHeight: dim)
                    let smoothed = BiRefNetMattingEngine.applyTemporalEMA(current: raw, previous: previousBytes)
                    previousBytes = smoothed
                    buffer.append(contentsOf: smoothed)
                    writtenCount += 1
                } catch {
                    frameErr = error
                }
            }
            if let frameErr { throw frameErr }
            if keptFrame {
                emitProgress(min(0.99, Double(writtenCount) / Double(max(1, estimatedSlices))))
            }
        }

        guard writtenCount > 0 else {
            throw MediaError.corruptMedia("Failed to extract any video matte frames.")
        }
        patchSequenceHeader(in: &buffer, sliceCount: writtenCount, sampleFPS: effectiveSampleFPS)
        try buffer.write(to: args.outputURL, options: .atomic)
        emitProgress(1.0)
    }

    private static func appendSequenceHeader(to data: inout Data, sliceCount: Int, sampleFPS: Double) {
        var countLE = UInt32(max(0, sliceCount)).littleEndian
        var fpsLE = sampleFPS.bitPattern.littleEndian
        withUnsafeBytes(of: &countLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &fpsLE) { data.append(contentsOf: $0) }
    }

    private static func patchSequenceHeader(in data: inout Data, sliceCount: Int, sampleFPS: Double) {
        guard data.count >= 12 else { return }
        var countLE = UInt32(max(0, sliceCount)).littleEndian
        var fpsLE = sampleFPS.bitPattern.littleEndian
        withUnsafeBytes(of: &countLE) { data.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: &fpsLE) { data.replaceSubrange(4..<12, with: $0) }
    }
}

/// Spawns `FloatingCharApp --matte-worker` to execute CoreML extraction out-of-process,
/// reclaiming 100% of CoreML/MPSGraph memory on exit.
public enum BiRefNetSubprocessRunner {
    public static let workerExecutableEnvKey = "FLOATING_CHAR_MATTE_WORKER_BIN"

    public static func locateWorkerExecutable() -> URL? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment[workerExecutableEnvKey],
           !override.isEmpty,
           fm.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        if let mainExe = Bundle.main.executableURL {
            if mainExe.lastPathComponent == "FloatingCharApp",
               fm.isExecutableFile(atPath: mainExe.path) {
                return mainExe
            }
            let sibling = mainExe.deletingLastPathComponent().appendingPathComponent("FloatingCharApp")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    public static func runPhotoSync(
        workerURL: URL,
        inputURL: URL,
        modelURL: URL,
        dimension: Int
    ) throws -> [UInt8] {
        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("fc-matte-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        let proc = Process()
        proc.executableURL = workerURL
        proc.arguments = [
            "--matte-worker",
            "--kind", BiRefNetWorkerCLI.Kind.photo.rawValue,
            "--input", inputURL.path,
            "--model", modelURL.path,
            "--dim", String(dimension),
            "--out", tempOut.path
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let start = CFAbsoluteTimeGetCurrent()
        FCLog.info("Worker", "Spawning photo worker: \(workerURL.path) dim=\(dimension) input=\(inputURL.lastPathComponent)")
        try proc.run()
        proc.waitUntilExit()
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            FCLog.error("Worker", "Photo worker exited \(proc.terminationStatus) in \(String(format: "%.2fs", elapsed)): \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
            throw MediaError.corruptMedia("Matte worker failed (\(proc.terminationStatus)): \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        FCLog.info("Worker", "Photo worker completed in \(String(format: "%.2fs", elapsed))")
        let data = try Data(contentsOf: tempOut)
        let expected = dimension * dimension
        guard data.count == expected else {
            throw MediaError.corruptMedia("Unexpected photo matte output size: \(data.count) (expected \(expected))")
        }
        return [UInt8](data)
    }

    public static func runSingleFrame(
        workerURL: URL,
        kind: BiRefNetWorkerCLI.Kind,
        inputURL: URL,
        modelURL: URL,
        dimension: Int
    ) async throws -> [UInt8] {
        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("fc-matte-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        let args = [
            "--matte-worker",
            "--kind", kind.rawValue,
            "--input", inputURL.path,
            "--model", modelURL.path,
            "--dim", String(dimension),
            "--out", tempOut.path
        ]
        let status = try await executeProcess(
            executableURL: workerURL,
            arguments: args,
            onProgress: nil,
            isCancelled: nil
        )
        guard status == 0 else {
            FCLog.error("Worker", "Single-frame worker exited \(status) for \(inputURL.lastPathComponent)")
            throw MediaError.corruptMedia("Matte worker exited with status \(status).")
        }
        let data = try Data(contentsOf: tempOut)
        let expected = dimension * dimension
        guard data.count == expected else {
            throw MediaError.corruptMedia("Unexpected matte frame output size: \(data.count) (expected \(expected))")
        }
        return [UInt8](data)
    }

    public static func runSequence(
        workerURL: URL,
        kind: BiRefNetWorkerCLI.Kind,
        inputURL: URL,
        modelURL: URL,
        dimension: Int,
        sampleFPS: Double?,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> (bytes: Data, sliceCount: Int, effectiveFPS: Double)? {
        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("fc-matte-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        var args = [
            "--matte-worker",
            "--kind", kind.rawValue,
            "--input", inputURL.path,
            "--model", modelURL.path,
            "--dim", String(dimension),
            "--out", tempOut.path
        ]
        if let sampleFPS {
            args.append(contentsOf: ["--sample-fps", String(format: "%.3f", sampleFPS)])
        }

        let start = CFAbsoluteTimeGetCurrent()
        FCLog.info("Worker", "Spawning \(kind.rawValue) sequence worker: \(workerURL.path) dim=\(dimension) input=\(inputURL.lastPathComponent)")
        let status = try await executeProcess(
            executableURL: workerURL,
            arguments: args,
            onProgress: onProgress,
            isCancelled: isCancelled
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        if isCancelled?() == true {
            FCLog.info("Worker", "Sequence worker cancelled after \(String(format: "%.2fs", elapsed))")
            return nil
        }
        guard status == 0 else {
            FCLog.error("Worker", "Sequence worker exited \(status) after \(String(format: "%.2fs", elapsed))")
            throw MediaError.corruptMedia("Matte sequence worker exited with status \(status).")
        }
        FCLog.info("Worker", "Sequence worker completed in \(String(format: "%.2fs", elapsed))")

        let data = try Data(contentsOf: tempOut)
        guard data.count >= 12 else {
            throw MediaError.corruptMedia("Matte sequence worker wrote truncated output.")
        }
        let sliceCount = Int(
            UInt32(data[0])
            | (UInt32(data[1]) << 8)
            | (UInt32(data[2]) << 16)
            | (UInt32(data[3]) << 24)
        )
        var fpsBits: UInt64 = 0
        for byteIdx in 0..<8 {
            fpsBits |= UInt64(data[4 + byteIdx]) << UInt64(byteIdx * 8)
        }
        let effectiveFPS = Double(bitPattern: fpsBits)
        let rawBytes = data.dropFirst(12)
        guard sliceCount > 0, rawBytes.count == sliceCount * dimension * dimension else {
            throw MediaError.corruptMedia("Matte sequence payload size mismatch.")
        }
        return (Data(rawBytes), sliceCount, max(0.5, effectiveFPS))
    }

    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()

        func appendAndExtractLines(_ chunk: Data) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            buffer.append(chunk)
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if let line = String(data: lineData, encoding: .utf8) {
                    lines.append(line)
                }
            }
            return lines
        }
    }

    private static func executeProcess(
        executableURL: URL,
        arguments: [String],
        onProgress: (@Sendable (Double) -> Void)?,
        isCancelled: (@Sendable () -> Bool)?
    ) async throws -> Int32 {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lineBuffer = LineBuffer()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            let lines = lineBuffer.appendAndExtractLines(chunk)
            for line in lines where line.hasPrefix("PROGRESS:") {
                if let value = Double(line.dropFirst("PROGRESS:".count)) {
                    onProgress?(min(1.0, max(0.0, value)))
                }
            }
        }

        let cancelTask: Task<Void, Never>?
        if let isCancelled {
            cancelTask = Task.detached(priority: .utility) {
                while !Task.isCancelled && proc.isRunning {
                    if isCancelled() {
                        proc.terminate()
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
        } else {
            cancelTask = nil
        }

        defer {
            cancelTask?.cancel()
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }

        return try await withCheckedThrowingContinuation { continuation in
            proc.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }
}
