import CoreML
import CryptoKit
import Foundation

/// Manages on-demand download, SHA-256 verification, compilation, and removal of the
/// MIT-licensed `BiRefNet-Lite` CoreML model (`ZhengPeng7/BiRefNet_lite`).
///
/// The compiled `.mlmodelc` lives under `~/Library/Application Support/Floating-Char/Models/`
/// so git and the `.dmg` stay lightweight. Models are loaded ONLY during extraction and
/// immediately released afterward.
public actor BiRefNetModelManager {
    public static let shared = BiRefNetModelManager()

    public static let pinnedArchiveURL = URL(
        string: "https://huggingface.co/metaclass/birefnet-lite-coreml/resolve/519543b900332b0fd834ab7a40a17099b2d2e7cb/fp16compute-fp32io/r1/BiRefNetLite-1024-FP16Compute-FP32IO-iOS17-r1.mlpackage.zip"
    )!
    public static let pinnedArchiveSHA256 = "46e7f3306069d1385761c0db86d65913dc3f980bf5348eb0c3db429e3f8414b7"
    public static let pinnedArchiveBytes: Int64 = 82_250_830
    public static let compiledModelName = "BiRefNetLite-1024-FP16.mlmodelc"
    public static let envOverrideKey = "FLOATING_CHAR_BIREFNET_MODEL_PATH"

    public let modelsDirectory: URL
    private var activeInstallTask: Task<URL, Error>?
    private var progressListeners: [UUID: @Sendable (Double) -> Void] = [:]

    public init(modelsDirectory: URL? = nil) {
        if let modelsDirectory {
            self.modelsDirectory = modelsDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.modelsDirectory = appSupport.appendingPathComponent("Floating-Char/Models", isDirectory: true)
        }
    }

    public nonisolated var installedModelURL: URL {
        modelsDirectory.appendingPathComponent(Self.compiledModelName, isDirectory: true)
    }

    public func compiledModelURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment[Self.envOverrideKey], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if Self.isValidCompiledModel(at: url) {
                return url
            }
        }
        let target = installedModelURL
        return Self.isValidCompiledModel(at: target) ? target : nil
    }

    public func isInstalled() -> Bool {
        compiledModelURL() != nil
    }

    public func installedSizeBytes() -> Int64 {
        guard let url = compiledModelURL() else { return 0 }
        return Self.directorySizeBytes(at: url)
    }

    public func deleteInstalledModel() throws {
        let fm = FileManager.default
        let target = installedModelURL
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
    }

    /// Ensures the compiled `.mlmodelc` is present on disk, deduplicating concurrent callers.
    public func ensureInstalled(onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        if let existing = compiledModelURL() {
            onProgress?(1.0)
            return existing
        }

        let listenerID = UUID()
        if let onProgress {
            progressListeners[listenerID] = onProgress
        }
        defer {
            progressListeners.removeValue(forKey: listenerID)
        }

        if let task = activeInstallTask {
            return try await task.value
        }

        let installDir = modelsDirectory
        let finalURL = installedModelURL
        let task = Task<URL, Error>(priority: .userInitiated) {
            try await Self.downloadVerifyAndCompile(
                into: installDir,
                finalURL: finalURL,
                onProgress: { [weak self] progress in
                    Task { await self?.broadcastProgress(progress) }
                }
            )
        }
        activeInstallTask = task
        do {
            let url = try await task.value
            activeInstallTask = nil
            broadcastProgress(1.0)
            return url
        } catch {
            activeInstallTask = nil
            throw error
        }
    }

    private func broadcastProgress(_ value: Double) {
        let clamped = min(1.0, max(0.0, value))
        for listener in progressListeners.values {
            listener(clamped)
        }
    }

    private static func downloadVerifyAndCompile(
        into modelsDir: URL,
        finalURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        let workDir = modelsDir.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
        }

        let zipURL = workDir.appendingPathComponent("birefnet-lite.zip")
        fm.createFile(atPath: zipURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: zipURL)

        var hasher = SHA256()
        var receivedBytes: Int64 = 0
        var lastReported: Double = -1

        do {
            let (asyncBytes, response) = try await URLSession.shared.bytes(from: pinnedArchiveURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                try? handle.close()
                throw MediaError.corruptMedia("Model download failed with HTTP \(http.statusCode).")
            }

            let expectedLength = max(response.expectedContentLength > 0 ? response.expectedContentLength : pinnedArchiveBytes, 1)
            let chunkSize = 64 * 1024
            var chunk = Data()
            chunk.reserveCapacity(chunkSize)

            for try await byte in asyncBytes {
                chunk.append(byte)
                if chunk.count >= chunkSize {
                    hasher.update(data: chunk)
                    try handle.write(contentsOf: chunk)
                    receivedBytes += Int64(chunk.count)
                    chunk.removeAll(keepingCapacity: true)

                    let progress = min(0.86, Double(receivedBytes) / Double(expectedLength) * 0.86)
                    if progress - lastReported >= 0.01 {
                        lastReported = progress
                        onProgress(progress)
                    }
                }
            }

            if !chunk.isEmpty {
                hasher.update(data: chunk)
                try handle.write(contentsOf: chunk)
                receivedBytes += Int64(chunk.count)
                chunk.removeAll(keepingCapacity: true)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        onProgress(0.88)
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digestHex == pinnedArchiveSHA256 else {
            throw MediaError.corruptMedia("BiRefNet-Lite checksum mismatch (got \(digestHex.prefix(12))).")
        }

        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try unzipArchive(zipURL, into: extractDir)
        try? fm.removeItem(at: zipURL)
        onProgress(0.92)

        guard let packageURL = findMLPackage(in: extractDir) else {
            throw MediaError.corruptMedia("Downloaded archive did not contain an .mlpackage model.")
        }

        onProgress(0.95)
        let compiledTempURL = try await MLModel.compileModel(at: packageURL)
        defer {
            try? fm.removeItem(at: compiledTempURL)
        }

        if fm.fileExists(atPath: finalURL.path) {
            try fm.removeItem(at: finalURL)
        }
        try fm.copyItem(at: compiledTempURL, to: finalURL)
        onProgress(1.0)
        return finalURL
    }

    private static func unzipArchive(_ zipURL: URL, into destination: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, destination.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "ditto failed"
            throw MediaError.corruptMedia("Failed to extract BiRefNet-Lite archive: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static func findMLPackage(in root: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "mlpackage" {
                return url
            }
        }
        return nil
    }

    private static func isValidCompiledModel(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return fm.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
            || fm.fileExists(atPath: url.appendingPathComponent("model.mil").path)
    }

    private static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
