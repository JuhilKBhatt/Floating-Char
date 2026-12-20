import AppKit
import CoreGraphics
import FloatingCharCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FloatingCharShell

@Suite("FloatingCharShell Tests")
struct FloatingCharShellTests {
    @Test("ScreenWindowSpec sits above desktop wallpaper and below Finder desktop icons")
    func desktopWindowSpecDefaults() {
        let spec = ScreenWindowSpec(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0
        )
        #expect(spec.windowLevel == Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        #expect(spec.windowLevel > Int(CGWindowLevelForKey(.desktopWindow)))
        #expect(spec.windowLevel < Int(CGWindowLevelForKey(.desktopIconWindow)))
        #expect(spec.ignoresMouseEvents == true)
        let behavior = NSWindow.CollectionBehavior(rawValue: spec.collectionBehaviorRawValue)
        #expect(behavior.contains(.canJoinAllSpaces))
        #expect(behavior.contains(.stationary))
        #expect(behavior.contains(.ignoresCycle))
    }

    @Test("ScreenReconciliationDiff detects added, updated, and removed displays")
    func screenReconciliation() {
        let d1 = ScreenWindowSpec(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScaleFactor: 2)
        let d2 = ScreenWindowSpec(displayID: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), backingScaleFactor: 1)
        let d1Resized = ScreenWindowSpec(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), backingScaleFactor: 2)
        let d3 = ScreenWindowSpec(displayID: 3, frame: CGRect(x: -1080, y: 0, width: 1080, height: 1920), backingScaleFactor: 1)

        let diff = ScreenReconciliationDiff.compute(
            existing: [1: d1, 2: d2],
            current: [d1Resized, d3]
        )
        #expect(diff.toAdd == [d3])
        #expect(diff.toUpdate == [d1Resized])
        #expect(diff.toRemove == [2])
    }

    @Test("OcclusionWindowFilter ignores own PID, non-zero layers, transparent, and tiny windows")
    func occlusionWindowFiltering() {
        let ownPID: pid_t = 42
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)

        let records: [WindowInfoRecord] = [
            WindowInfoRecord(ownerPID: ownPID, layer: 0, alpha: 1.0, bounds: screen),
            WindowInfoRecord(ownerPID: 100, layer: -2147483623, alpha: 1.0, bounds: screen),
            WindowInfoRecord(ownerPID: 101, layer: 0, alpha: 0.4, bounds: screen),
            WindowInfoRecord(ownerPID: 102, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 40, height: 40))
        ]
        #expect(OcclusionWindowFilter.occludedDisplayIDs(displayBounds: [1: screen], records: records, ownPID: ownPID).isEmpty)

        var withApp = records
        withApp.append(WindowInfoRecord(ownerPID: 200, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 980, height: 1000)))
        let occluded = OcclusionWindowFilter.occludedDisplayIDs(displayBounds: [1: screen], records: withApp, ownPID: ownPID)
        #expect(occluded == [1])

        var gov = PlaybackGovernor(inputs: GovernorInputs(mediaKind: .video, connectedDisplayIDs: [1]))
        #expect(gov.decision.shouldAnimate)
        gov.inputs.occludedDisplayIDs = occluded
        #expect(!gov.decision.shouldAnimate)
        #expect(gov.decision.pauseReasons == [.allDisplaysOccluded])
    }

    @Test("AppSettingsStore round-trips HD 10-bit ASCIIVisualConfig and media URL")
    func settingsPersistence() throws {
        let suiteName = "FloatingCharTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        var config = ASCIIVisualConfig(
            ramp: .custom(" .#X"),
            cellWidth: 6.5,
            colorMode: .palette,
            colorDepth: .sixteenBitHDR,
            palette: .synthwave,
            scalingMode: .fit,
            brightness: 0.2,
            contrast: 1.5,
            gamma: 1.2,
            saturation: 1.4,
            sharpness: 0.7,
            backgroundBleed: 0.15,
            perPixelColor: true,
            maxFPS: 24,
            pauseOnLowPower: true
        )
        store.saveConfig(config)
        #expect(store.loadConfig() == config)

        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("fc-\(UUID().uuidString).png")
        try Data("stub".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        store.saveMediaURL(tempFile)
        let resolved = try #require(store.loadMediaURL())
        #expect(resolved.url.standardizedFileURL == tempFile.standardizedFileURL)

        config = store.resetConfig()
        #expect(config == ASCIIVisualConfig())
        #expect(store.loadConfig() == ASCIIVisualConfig())
    }

    @Test("WallpaperCoordinator loads static photo async, draws once with zero timer, presets & folder navigation work")
    @MainActor
    func coordinatorStaticPhotoPresetsAndNav() async throws {
        let suiteName = "FloatingCharCoordTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-nav-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = dir.appendingPathComponent("a.png")
        let p2 = dir.appendingPathComponent("b.png")
        for url in [p1, p2] {
            var pixels = [UInt8](repeating: 200, count: 8 * 8 * 4)
            let space = CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let ctx = try #require(CGContext(data: &pixels, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: space, bitmapInfo: info))
            let img = try #require(ctx.makeImage())
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
        }

        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(settingsStore: store, attachDesktopWindows: false)
        await coordinator.loadMedia(from: p1, persistSelection: true)

        #expect(coordinator.currentMediaKind == .photo)
        #expect(coordinator.drawCount == 1)
        #expect(!coordinator.hasActivePlaybackTimer)
        #expect(!coordinator.decision.shouldAnimate)
        #expect(!coordinator.isLoadingMedia)

        await coordinator.loadAdjacentMedia(offset: 1)
        #expect(coordinator.currentMediaURL?.lastPathComponent == "b.png")

        coordinator.applyPreset(.cyberpunk)
        #expect(coordinator.config.colorMode == .palette)
        #expect(coordinator.config.palette == .cyberpunk)
        coordinator.flushPendingPersistence()
        #expect(store.loadConfig().palette == .cyberpunk)

        coordinator.toggleUserPause()
        #expect(coordinator.isUserPaused)
        #expect(coordinator.decision.pauseReasons == [.userPaused])

        coordinator.toggleUserPause()
        #expect(!coordinator.isUserPaused)
        coordinator.shutdown()
    }
}
