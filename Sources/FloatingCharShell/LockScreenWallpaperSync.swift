import AppKit
import CoreGraphics
import FloatingCharCore
import FloatingCharRenderer
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

public enum LockScreenSyncError: Error, LocalizedError {
    case imageCreationFailed
    case destinationCreationFailed
    case finalizeFailed

    public var errorDescription: String? {
        switch self {
        case .imageCreationFailed: "Failed to build PNG image from rendered ASCII frame."
        case .destinationCreationFailed: "Failed to create PNG file destination for Lock Screen wallpaper."
        case .finalizeFailed: "Failed to write Lock Screen wallpaper PNG to disk."
        }
    }
}

/// Renders crisp ASCII snapshots to disk and registers them as each display's system wallpaper
/// via `NSWorkspace.setDesktopImageURL`, so the ASCII wallpaper stays visible on the macOS
/// Lock Screen and during system startup (when macOS hides live app windows).
@MainActor
public final class LockScreenWallpaperSync {
    public let storageDirectory: URL
    private let settingsStore: AppSettingsStore
    private let readCurrentWallpaper: (CGDirectDisplayID) -> URL?
    private let applyWallpaper: (URL, CGDirectDisplayID) throws -> Void
    private var revision: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)

    public init(
        settingsStore: AppSettingsStore,
        storageDirectory: URL? = nil,
        readCurrentWallpaper: ((CGDirectDisplayID) -> URL?)? = nil,
        applyWallpaper: ((URL, CGDirectDisplayID) throws -> Void)? = nil
    ) {
        self.settingsStore = settingsStore
        let defaultDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Floating-Char/LockScreen", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("Floating-Char/LockScreen", isDirectory: true)
        self.storageDirectory = storageDirectory ?? defaultDir

        self.readCurrentWallpaper = readCurrentWallpaper ?? { displayID in
            guard let screen = Self.screen(for: displayID) else { return nil }
            return NSWorkspace.shared.desktopImageURL(for: screen)
        }
        self.applyWallpaper = applyWallpaper ?? { url, displayID in
            guard let screen = Self.screen(for: displayID) else { return }
            try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
        }
    }

    /// Encodes tightly packed `.bgra8Unorm` pixel bytes into a Display P3 PNG with zero channel swizzling.
    public static nonisolated func encodeBGRA8ToPNG(
        bytes: [UInt8],
        width: Int,
        height: Int,
        to url: URL
    ) throws {
        guard width > 0, height > 0, bytes.count >= width * height * 4 else {
            throw LockScreenSyncError.imageCreationFailed
        }

        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let bytesPerRow = width * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        let cgImage: CGImage = try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress,
                  let data = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), bytesPerRow * height),
                  let provider = CGDataProvider(data: data),
                  let image = CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                  ) else {
                throw LockScreenSyncError.imageCreationFailed
            }
            return image
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw LockScreenSyncError.destinationCreationFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw LockScreenSyncError.finalizeFailed
        }
    }

    /// Renders and applies an ASCII snapshot PNG for each enabled display that has a payload.
    /// Returns the number of displays synced.
    public func sync(
        displays: [DisplayDescriptor],
        payloadForDisplay: (DisplayDescriptor) -> DisplayDrawPayload?,
        renderer: ASCIIRenderer,
        config: ASCIIVisualConfig
    ) async throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let savedOriginals = settingsStore.loadOriginalWallpaperPaths()
        let storagePrefix = storageDirectory.standardizedFileURL.path
        var syncedCount = 0

        for display in displays {
            guard let payload = payloadForDisplay(display) else { continue }

            let nativeW = max(1, display.pixelWidth)
            let nativeH = max(1, display.pixelHeight)
            let maxEdge = 2560
            let scaleRatio = nativeW > maxEdge ? Double(maxEdge) / Double(nativeW) : 1.0
            let targetW = max(16, Int((Double(nativeW) * scaleRatio).rounded()))
            let targetH = max(16, Int((Double(nativeH) * scaleRatio).rounded()))
            let effectiveScale = max(1.0, display.backingScaleFactor * scaleRatio)

            let bytesPerRow = targetW * 4
            let bytes: [UInt8] = try autoreleasepool {
                let outTex: MTLTexture
                switch payload.source {
                case let .media(
                    sourceTexture, chromaTexture, sliceIndex, sourceDisplaySize,
                    maskTexture, maskSliceIndex, maskSliceIndex1, maskBlend
                ):
                    outTex = try renderer.renderOffscreen(
                        sourceTexture: sourceTexture,
                        chromaTexture: chromaTexture,
                        sliceIndex: sliceIndex,
                        sourceDisplaySize: sourceDisplaySize,
                        maskTexture: maskTexture,
                        maskSliceIndex: maskSliceIndex,
                        maskSliceIndex1: maskSliceIndex1,
                        maskBlend: maskBlend,
                        outputSize: CGSize(width: targetW, height: targetH),
                        backingScaleFactor: effectiveScale,
                        pixelFormat: .bgra8Unorm,
                        viewportRegion: payload.viewportRegion,
                        framingViewportSize: payload.framingViewportSize,
                        config: config
                    )
                case let .preset(preset, time):
                    outTex = try renderer.renderProceduralOffscreen(
                        preset: preset,
                        time: max(2.0, time),
                        outputSize: CGSize(width: targetW, height: targetH),
                        backingScaleFactor: effectiveScale,
                        pixelFormat: .bgra8Unorm,
                        viewportRegion: payload.viewportRegion,
                        framingViewportSize: payload.framingViewportSize,
                        config: config
                    )
                }

                var buffer = [UInt8](repeating: 0, count: bytesPerRow * targetH)
                outTex.getBytes(
                    &buffer,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, targetW, targetH),
                    mipmapLevel: 0
                )
                return buffer
            }

            // Record the user's pre-Floating-Char wallpaper once so we can restore it later.
            if savedOriginals[display.uuid] == nil,
               let currentURL = readCurrentWallpaper(display.displayID) {
                let currentPath = currentURL.standardizedFileURL.path
                if !currentPath.hasPrefix(storagePrefix) {
                    settingsStore.saveOriginalWallpaperPath(currentPath, forDisplayUUID: display.uuid)
                }
            }

            revision &+= 1
            let safeUUID = Self.sanitizeFilenameComponent(display.uuid)
            let prefix = "lockscreen-\(safeUUID)-"
            let newURL = storageDirectory.appendingPathComponent("\(prefix)\(revision).png")

            // Encode PNG off the main thread so UI sliders stay responsive.
            let dirURL = storageDirectory
            let encodedBytes = bytes
            try await Task.detached(priority: .utility) {
                try Self.encodeBGRA8ToPNG(bytes: encodedBytes, width: targetW, height: targetH, to: newURL)
                if let entries = try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) {
                    for entry in entries where entry.lastPathComponent.hasPrefix(prefix) && entry.lastPathComponent != newURL.lastPathComponent {
                        try? FileManager.default.removeItem(at: entry)
                    }
                }
            }.value

            try applyWallpaper(newURL, display.displayID)
            syncedCount += 1
        }

        return syncedCount
    }

    /// Restores saved pre-Floating-Char macOS system wallpapers for the provided displays.
    public func restoreOriginalWallpapers(displays: [DisplayDescriptor]) {
        let saved = settingsStore.loadOriginalWallpaperPaths()
        guard !saved.isEmpty else { return }
        let fm = FileManager.default

        for display in displays {
            guard let path = saved[display.uuid] else { continue }
            let url = URL(fileURLWithPath: path)
            if fm.fileExists(atPath: url.path) {
                try? applyWallpaper(url, display.displayID)
            }
            settingsStore.saveOriginalWallpaperPath(nil, forDisplayUUID: display.uuid)
        }
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }.reduce(into: "") { $0.append($1) }
    }

    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { DesktopWindowController.displayID(for: $0) == displayID }
    }
}
