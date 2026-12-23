import CryptoKit
import FloatingCharCore
import Foundation

/// LZFSE-compressed disk cache for extracted `.r8Unorm` foreground mattes.
/// Re-selecting a previously analyzed photo, GIF, or video loads instantaneously with zero AI cost.
public final class MatteDiskCache: @unchecked Sendable {
    public static let shared = MatteDiskCache()

    public struct CachedMatte: Sendable {
        public let width: Int
        public let height: Int
        public let sliceCount: Int
        public let sampleFPS: Double
        public let rawBytes: Data

        public init(width: Int, height: Int, sliceCount: Int, sampleFPS: Double, rawBytes: Data) {
            self.width = width
            self.height = height
            self.sliceCount = sliceCount
            self.sampleFPS = sampleFPS
            self.rawBytes = rawBytes
        }
    }

    private static let magic: [UInt8] = [0x46, 0x43, 0x4D, 0x32] // "FCM2"
    private static let formatVersion: UInt32 = 1
    private static let headerSize = 32
    public static let defaultMaxCacheBytes: Int64 = 200 * 1024 * 1024

    public let cacheDirectory: URL
    public let maxCacheBytes: Int64

    public init(cacheDirectory: URL? = nil, maxCacheBytes: Int64 = defaultMaxCacheBytes) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.cacheDirectory = caches.appendingPathComponent("Floating-Char/Mattes", isDirectory: true)
        }
        self.maxCacheBytes = max(1024 * 1024, maxCacheBytes)
    }

    public func cacheKey(
        mediaURL: URL,
        backend: SubjectSegmentationBackend,
        width: Int,
        height: Int,
        sampleFPS: Double
    ) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: mediaURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fpsTag = Int((sampleFPS * 100.0).rounded())
        let payload = "v1|\(mediaURL.standardizedFileURL.path)|\(fileSize)|\(Int64(mtime.rounded()))|\(backend.rawValue)|\(width)x\(height)|\(fpsTag)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(for key: String) -> URL {
        cacheDirectory.appendingPathComponent("\(key).fcmatte")
    }

    public func load(
        mediaURL: URL,
        backend: SubjectSegmentationBackend,
        width: Int,
        height: Int,
        sampleFPS: Double
    ) -> CachedMatte? {
        let key = cacheKey(mediaURL: mediaURL, backend: backend, width: width, height: height, sampleFPS: sampleFPS)
        let url = fileURL(for: key)
        guard let fileData = try? Data(contentsOf: url),
              fileData.count > Self.headerSize else {
            return nil
        }

        let header = fileData.prefix(Self.headerSize)
        guard Array(header.prefix(4)) == Self.magic else { return nil }

        let version = header.readUInt32LE(at: 4)
        let cachedW = Int(header.readUInt32LE(at: 8))
        let cachedH = Int(header.readUInt32LE(at: 12))
        let sliceCount = Int(header.readUInt32LE(at: 16))
        let fpsBits = header.readUInt64LE(at: 20)
        let rawByteCount = Int(header.readUInt32LE(at: 28))
        let cachedFPS = Double(bitPattern: fpsBits)

        guard version == Self.formatVersion,
              cachedW == width,
              cachedH == height,
              sliceCount > 0,
              rawByteCount == cachedW * cachedH * sliceCount else {
            return nil
        }

        let compressed = fileData.dropFirst(Self.headerSize)
        guard let rawBytes = try? (compressed as NSData).decompressed(using: .lzfse) as Data,
              rawBytes.count == rawByteCount else {
            return nil
        }

        // Touch modification date for LRU eviction.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)

        return CachedMatte(
            width: cachedW,
            height: cachedH,
            sliceCount: sliceCount,
            sampleFPS: cachedFPS,
            rawBytes: rawBytes
        )
    }

    public func save(
        mediaURL: URL,
        backend: SubjectSegmentationBackend,
        width: Int,
        height: Int,
        sliceCount: Int,
        sampleFPS: Double,
        rawBytes: Data
    ) {
        let expected = width * height * sliceCount
        guard width > 0, height > 0, sliceCount > 0, rawBytes.count == expected else { return }

        guard let compressed = try? (rawBytes as NSData).compressed(using: .lzfse) as Data else {
            return
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        var output = Data(capacity: Self.headerSize + compressed.count)
        output.append(contentsOf: Self.magic)
        output.appendUInt32LE(Self.formatVersion)
        output.appendUInt32LE(UInt32(width))
        output.appendUInt32LE(UInt32(height))
        output.appendUInt32LE(UInt32(sliceCount))
        output.appendUInt64LE(sampleFPS.bitPattern)
        output.appendUInt32LE(UInt32(expected))
        output.append(compressed)

        let key = cacheKey(mediaURL: mediaURL, backend: backend, width: width, height: height, sampleFPS: sampleFPS)
        let target = fileURL(for: key)
        try? output.write(to: target, options: .atomic)
        evictIfNeeded()
    }

    public func totalSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for url in urls where url.pathExtension == "fcmatte" {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    public func clearAll() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in urls where url.pathExtension == "fcmatte" {
            try? fm.removeItem(at: url)
        }
    }

    private func evictIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var total: Int64 = 0
        for url in urls where url.pathExtension == "fcmatte" {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let mtime = vals?.contentModificationDate ?? .distantPast
            entries.append((url, size, mtime))
            total += size
        }

        guard total > maxCacheBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > maxCacheBytes else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

private extension Data {
    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt64LE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let s = startIndex + offset
        let b0 = UInt32(self[s])
        let b1 = UInt32(self[s + 1]) << 8
        let b2 = UInt32(self[s + 2]) << 16
        let b3 = UInt32(self[s + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(at: offset))
        let hi = UInt64(readUInt32LE(at: offset + 4)) << 32
        return lo | hi
    }
}
