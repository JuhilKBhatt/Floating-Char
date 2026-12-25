import AppKit
import AVFoundation
import CoreGraphics
import FloatingCharCore
import FloatingCharMedia
import FloatingCharRenderer
import Foundation
import ImageIO
import Metal
import SwiftUI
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
        coordinator.config.maskMode = .full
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

    @Test("Changing config settings updates live DesktopWindowController CAMetalLayer drawables")
    @MainActor
    func liveDrawableUpdatesAcrossSettingChanges() throws {
        let renderer = try ASCIIRenderer()
        let controller = DesktopWindowController(renderer: renderer, framebufferOnly: false)
        defer { controller.closeAll() }

        guard let displayID = controller.connectedDisplayIDs.sorted().first else {
            return
        }

        // Solid white 16x16 source texture so tinted/inverted modes produce unmistakable pixel colors.
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 16, mipmapped: false)
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared
        let source = try #require(renderer.device.makeTexture(descriptor: srcDesc))
        let whiteBytes = [UInt8](repeating: 255, count: 16 * 16 * 4)
        source.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0, withBytes: whiteBytes, bytesPerRow: 16 * 4)

        func avgBGR10A2(_ texture: MTLTexture) -> (r: Double, g: Double, b: Double) {
            let step = max(1, texture.width / 32)
            let sampleCols = texture.width / step
            let sampleRows = texture.height / step
            var words = [UInt32](repeating: 0, count: texture.width * texture.height)
            texture.getBytes(&words, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            var sumR = 0.0, sumG = 0.0, sumB = 0.0
            var count = 0.0
            for ry in 0..<sampleRows {
                for rx in 0..<sampleCols {
                    let w = words[(ry * step) * texture.width + (rx * step)]
                    sumB += Double(w & 0x3FF) / 1023.0
                    sumG += Double((w >> 10) & 0x3FF) / 1023.0
                    sumR += Double((w >> 20) & 0x3FF) / 1023.0
                    count += 1.0
                }
            }
            return (sumR / count, sumG / count, sumB / count)
        }

        // Frame 1: Coral Red tint
        let redConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .tinted, colorDepth: .tenBit, tintColor: .coralRed, backgroundColor: .black, backgroundBleed: 0)
        controller.draw(sourceTexture: source, config: redConfig, waitUntilCompleted: true)
        let tex1 = try #require(controller.lastPresentedTextures[displayID])
        let avg1 = avgBGR10A2(tex1)
        #expect(avg1.r > avg1.b * 2.0)

        // Frame 2: Electric Cyan tint
        let cyanConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .tinted, colorDepth: .tenBit, tintColor: .electricCyan, backgroundColor: .black, backgroundBleed: 0)
        controller.draw(sourceTexture: source, config: cyanConfig, waitUntilCompleted: true)
        let tex2 = try #require(controller.lastPresentedTextures[displayID])
        let avg2 = avgBGR10A2(tex2)
        #expect(avg2.b > avg2.r * 2.0)
        #expect(avg2.g > avg2.r * 2.0)

        // Frame 3: Inverted on white input -> dark background/empty glyphs
        let invConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .inverted, colorDepth: .tenBit, tintColor: .white, backgroundColor: .black, backgroundBleed: 0)
        controller.draw(sourceTexture: source, config: invConfig, waitUntilCompleted: true)
        let tex3 = try #require(controller.lastPresentedTextures[displayID])
        let avg3 = avgBGR10A2(tex3)
        #expect(avg3.r < 0.1 && avg3.g < 0.1 && avg3.b < 0.1)
    }

    @Test("Mutating WallpaperCoordinator config synchronously triggers redraws on every edit")
    @MainActor
    func coordinatorConfigChangesTriggerRedraw() async throws {
        let suiteName = "FloatingCharRedrawTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempPNG = FileManager.default.temporaryDirectory.appendingPathComponent("fc-redraw-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }

        var pixels = [UInt8](repeating: 220, count: 8 * 8 * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(CGContext(data: &pixels, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: space, bitmapInfo: info))
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(tempPNG as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))

        let coordinator = WallpaperCoordinator(settingsStore: AppSettingsStore(defaults: defaults), attachDesktopWindows: false)
        await coordinator.loadMedia(from: tempPNG, persistSelection: false)
        #expect(coordinator.drawCount == 1)

        coordinator.config.cellWidth = 12
        #expect(coordinator.drawCount == 2)

        coordinator.config.colorMode = .palette
        #expect(coordinator.drawCount == 3)

        coordinator.config.colorDepth = .eightBit
        #expect(coordinator.drawCount == 4)

        coordinator.applyPreset(.sunset)
        #expect(coordinator.drawCount == 5)

        coordinator.shutdown()
    }

    @Test("AppSettingsStore round-trips DisplaySelectionConfig")
    func displaySelectionPersistence() throws {
        let suiteName = "FloatingCharDisplaySel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        #expect(store.loadDisplaySelection() == DisplaySelectionConfig())

        let custom = DisplaySelectionConfig(mode: .manual, selectedDisplayUUIDs: ["uuid-a", "uuid-b"])
        store.saveDisplaySelection(custom)
        #expect(store.loadDisplaySelection() == custom)

        let reset = store.resetDisplaySelection()
        #expect(reset == DisplaySelectionConfig())
        #expect(store.loadDisplaySelection() == DisplaySelectionConfig())
    }

    @Test("DesktopWindowController creates and tears down windows for manual selective display mode")
    @MainActor
    func manualDisplaySelectionWindowLifecycle() throws {
        let renderer = try ASCIIRenderer()
        let controller = DesktopWindowController(renderer: renderer)
        defer { controller.closeAll() }

        let allConnected = controller.connectedDisplays
        guard !allConnected.isEmpty else { return }

        #expect(controller.connectedDisplayIDs.count == allConnected.count)

        controller.updateDisplaySelection(DisplaySelectionConfig(mode: .manual, selectedDisplayUUIDs: []))
        #expect(controller.connectedDisplayIDs.isEmpty)

        controller.updateDisplaySelection(DisplaySelectionConfig(mode: .manual, selectedDisplayUUIDs: [allConnected[0].uuid]))
        #expect(controller.connectedDisplayIDs == [allConnected[0].displayID])

        controller.updateDisplaySelection(DisplaySelectionConfig(mode: .automatic))
        #expect(controller.connectedDisplayIDs.count == allConnected.count)
    }

    @Test("WallpaperCoordinator display selection actions persist and update active display count")
    @MainActor
    func coordinatorDisplaySelectionActions() throws {
        let suiteName = "FloatingCharCoordDisp-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(settingsStore: store, attachDesktopWindows: false)
        let main = DisplayDescriptor(displayID: 1, uuid: "u-main", name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScaleFactor: 2, isMain: true)
        let ext = DisplayDescriptor(displayID: 2, uuid: "u-ext", name: "External", frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080), backingScaleFactor: 1, isMain: false)
        coordinator.setTestConnectedDisplays([main, ext])

        #expect(coordinator.activeDisplayCount == 2)
        coordinator.toggleDisplay("u-ext")
        #expect(coordinator.displaySelection.mode == .manual)
        #expect(coordinator.activeDisplayCount == 1)
        #expect(store.loadDisplaySelection().selectedDisplayUUIDs == ["u-main"])

        coordinator.selectMainDisplayOnly()
        #expect(coordinator.activeDisplayCount == 1)

        coordinator.selectAllDisplays()
        #expect(coordinator.activeDisplayCount == 2)

        coordinator.setDisplaySelectionMode(.automatic)
        #expect(coordinator.displaySelection.mode == .automatic)
        #expect(store.loadDisplaySelection().mode == .automatic)
        coordinator.shutdown()
    }

    @Test("Visual presets preserve Fine-Tune & cellWidth, and density presets persist immediately")
    @MainActor
    func presetsPreserveFineTuneAndDensityPersists() throws {
        let suiteName = "FloatingCharPresetKeep-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(settingsStore: store, attachDesktopWindows: false)

        // Customize Fine-Tune + cellWidth
        coordinator.config.cellWidth = 14.5
        coordinator.config.brightness = 0.8
        coordinator.config.contrast = 1.7
        coordinator.config.gamma = 1.5
        coordinator.config.sharpness = 1.1
        coordinator.config.saturation = 1.6
        coordinator.config.backgroundBleed = 0.25
        coordinator.config.ramp = .blocks
        coordinator.config.fontName = "Monaco"
        coordinator.config.scalingMode = .fit

        // Switch presets -> MUST preserve all Fine-Tune & cellWidth settings!
        coordinator.applyPreset(.cyberpunk)
        #expect(coordinator.config.colorMode == .palette)
        #expect(coordinator.config.palette == .cyberpunk)
        #expect(coordinator.config.cellWidth == 14.5)
        #expect(coordinator.config.brightness == 0.8)
        #expect(coordinator.config.contrast == 1.7)
        #expect(coordinator.config.gamma == 1.5)
        #expect(coordinator.config.sharpness == 1.1)
        #expect(coordinator.config.saturation == 1.6)
        #expect(coordinator.config.backgroundBleed == 0.25)
        #expect(coordinator.config.ramp == .blocks)
        #expect(coordinator.config.fontName == "Monaco")
        #expect(coordinator.config.scalingMode == .fit)

        // Immediately persisted without waiting for debounce!
        #expect(store.loadConfig().palette == .cyberpunk)
        #expect(store.loadConfig().brightness == 0.8)

        // Density preset explicitly updates & persists immediately!
        coordinator.setCellWidthPreset(.ultraHD)
        #expect(coordinator.config.cellWidth == HDDensityPreset.ultraHD.cellWidthPoints)
        #expect(store.loadConfig().cellWidth == HDDensityPreset.ultraHD.cellWidthPoints)

        coordinator.config.cellWidth = 8.4
        coordinator.setCellWidthPreset(.hd)
        #expect(coordinator.config.cellWidth == HDDensityPreset.hd.cellWidthPoints)
        #expect(store.loadConfig().cellWidth == HDDensityPreset.hd.cellWidthPoints)

        coordinator.shutdown()
    }

    @Test("Per-display separate wallpaper assignments persist and load independently")
    @MainActor
    func perDisplayMediaAssignments() async throws {
        let suiteName = "FloatingCharPerDisp-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-perdisp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = dir.appendingPathComponent("left.png")
        let p2 = dir.appendingPathComponent("right.png")
        for url in [p1, p2] {
            var pixels = [UInt8](repeating: 180, count: 8 * 8 * 4)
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
        coordinator.setWallpaperMode(.separate)
        await coordinator.loadMedia(from: p1, forDisplayUUID: "uuid-left", persistSelection: true)
        await coordinator.loadMedia(from: p2, forDisplayUUID: "uuid-right", persistSelection: true)

        #expect(coordinator.assignedMediaURL(for: "uuid-left")?.lastPathComponent == "left.png")
        #expect(coordinator.assignedMediaURL(for: "uuid-right")?.lastPathComponent == "right.png")

        let persisted = store.loadPerDisplayMediaURLs()
        #expect(persisted["uuid-left"]?.url.lastPathComponent == "left.png")
        #expect(persisted["uuid-right"]?.url.lastPathComponent == "right.png")

        coordinator.clearMediaForDisplay("uuid-left")
        #expect(coordinator.assignedMediaURL(for: "uuid-left") == nil)
        #expect(store.loadPerDisplayMediaURLs()["uuid-left"] == nil)
        coordinator.shutdown()
    }

    @Test("PerformanceMonitor samples valid memory/CPU and BrandLogo generates template icon")
    @MainActor
    func performanceTelemetryAndBrandLogo() {
        let monitor = PerformanceMonitor()
        monitor.sampleOnce()
        #expect(monitor.memoryMB > 0)
        #expect(monitor.cpuPercent >= 0)

        let icon = BrandLogo.menuBarIcon
        #expect(icon.isTemplate == true)
        #expect(icon.size.width == 18 && icon.size.height == 18)

        let appIcon = BrandLogo.appIconImage(size: 128)
        #expect(appIcon.size.width == 128 && appIcon.size.height == 128)
    }

    @Test("WallpaperCoordinator pre-encodes animated GIF into RAM bank and SystemMonitor suspends idle polling")
    @MainActor
    func ramPreEncodeAndIdleOcclusionPolling() async throws {
        let suiteName = "FloatingCharRAMCoord-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempGIF = FileManager.default.temporaryDirectory.appendingPathComponent("fc-ram-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: tempGIF) }

        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        var redBytes = [UInt8](repeating: 255, count: 16 * 16 * 4)
        var blueBytes = [UInt8](repeating: 255, count: 16 * 16 * 4)
        for i in stride(from: 0, to: redBytes.count, by: 4) {
            redBytes[i] = 255; redBytes[i + 1] = 20; redBytes[i + 2] = 20; redBytes[i + 3] = 255
            blueBytes[i] = 20; blueBytes[i + 1] = 20; blueBytes[i + 2] = 255; blueBytes[i + 3] = 255
        }
        let f1 = try #require(CGContext(data: &redBytes, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: space, bitmapInfo: info)?.makeImage())
        let f2 = try #require(CGContext(data: &blueBytes, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: space, bitmapInfo: info)?.makeImage())

        let dest = try #require(CGImageDestinationCreateWithURL(tempGIF as CFURL, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.1]]
        CGImageDestinationAddImage(dest, f1, frameProps as CFDictionary)
        CGImageDestinationAddImage(dest, f2, frameProps as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        let tempModelsDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-gif-models-\(UUID().uuidString)")
        let tempCacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-gif-cache-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempModelsDir)
            try? FileManager.default.removeItem(at: tempCacheDir)
        }
        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(
            settingsStore: store,
            attachDesktopWindows: false,
            allowModelAutoDownload: false,
            modelManager: BiRefNetModelManager(modelsDirectory: tempModelsDir),
            matteDiskCache: MatteDiskCache(cacheDirectory: tempCacheDir)
        )
        coordinator.config.segmentationBackend = .appleVision
        await coordinator.loadMedia(from: tempGIF, persistSelection: false)
        await coordinator.waitForRAMEncodesForTesting()
        // Allow MainActor hop that applies the finished bank.
        try await Task.sleep(nanoseconds: 30_000_000)

        #expect(coordinator.isEncodingRAM == false)
        #expect(coordinator.isReplayingFromRAM == true)
        #expect(coordinator.ramBankMemoryMB > 0)

        coordinator.clearMedia()
        #expect(coordinator.isReplayingFromRAM == false)
        #expect(coordinator.ramBankMemoryMB == 0)
        coordinator.shutdown()

        let monitor = SystemMonitor()
        monitor.setOcclusionPollingActive(true)
        #expect(monitor.isOcclusionPollingActive == true)
        monitor.setOcclusionPollingActive(false)
        #expect(monitor.isOcclusionPollingActive == false)
        monitor.stop()
    }

    @Test("MenuBarView popover fittingSize allocates full height for tab content without collapsing ScrollView")
    @MainActor
    func menuBarPopoverFittingSizeDoesNotCollapse() throws {
        let suiteName = "FloatingCharPopoverLayout-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(settingsStore: store, attachDesktopWindows: false)
        defer { coordinator.shutdown() }

        let popoverHosting = NSHostingView(rootView: MenuBarView(coordinator: coordinator, onPopOut: {}))
        popoverHosting.layoutSubtreeIfNeeded()
        let popoverSize = popoverHosting.fittingSize
        #expect(popoverSize.width == 392)
        #expect(popoverSize.height == 640)

        popoverHosting.frame = NSRect(origin: .zero, size: popoverSize)
        popoverHosting.layoutSubtreeIfNeeded()

        func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        if let scrollView = findScrollView(in: popoverHosting) {
            #expect(scrollView.frame.height >= 350)
        }

        let inspectorHosting = NSHostingView(rootView: MenuBarView(coordinator: coordinator, onPopOut: nil))
        inspectorHosting.layoutSubtreeIfNeeded()
        #expect(inspectorHosting.fittingSize.height >= 496)
    }

    @Test("LaunchAtLoginManager writes, verifies, and removes a standalone LaunchAgent plist")
    func launchAtLoginLaunchAgentLifecycle() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FloatingCharLaunchAgent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = LaunchAtLoginManager(
            launchAgentsDirectory: dir,
            executablePath: "/Applications/FloatingCharApp",
            isAppBundle: false
        )
        #expect(manager.backendLabel == "LaunchAgent")
        #expect(manager.isEnabled == false)

        try manager.setEnabled(true)
        #expect(manager.isEnabled == true)

        let data = try Data(contentsOf: manager.plistURL)
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == LaunchAtLoginManager.agentLabel)
        #expect(plist["ProgramArguments"] as? [String] == ["/Applications/FloatingCharApp"])
        #expect(plist["RunAtLoad"] as? Bool == true)

        try manager.setEnabled(false)
        #expect(manager.isEnabled == false)
        #expect(!FileManager.default.fileExists(atPath: manager.plistURL.path))
    }

    @Test("LockScreenWallpaperSync renders valid Display P3 PNGs, rotates filenames, saves & restores originals")
    @MainActor
    func lockScreenWallpaperSyncSnapshotRotationAndRestore() async throws {
        let suiteName = "FloatingCharLockSync-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FloatingCharLockSyncDir-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempRoot.appendingPathComponent("LockScreen", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Create a dummy original macOS wallpaper file so restoreOriginalWallpapers sees it exists.
        let originalURL = tempRoot.appendingPathComponent("original-wallpaper.png")
        try Data("orig".utf8).write(to: originalURL)

        var appliedURLs: [URL] = []
        let store = AppSettingsStore(defaults: defaults)
        let syncer = LockScreenWallpaperSync(
            settingsStore: store,
            storageDirectory: storageDir,
            readCurrentWallpaper: { _ in originalURL },
            applyWallpaper: { url, _ in appliedURLs.append(url) }
        )

        let renderer = try ASCIIRenderer()
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 16, mipmapped: false)
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared
        let source = try #require(renderer.device.makeTexture(descriptor: srcDesc))
        var redBytes = [UInt8](repeating: 255, count: 16 * 16 * 4)
        for i in stride(from: 0, to: redBytes.count, by: 4) {
            redBytes[i] = 255; redBytes[i + 1] = 20; redBytes[i + 2] = 20; redBytes[i + 3] = 255
        }
        source.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0, withBytes: redBytes, bytesPerRow: 16 * 4)

        let display = DisplayDescriptor(
            displayID: 1,
            uuid: "TEST-DISPLAY-UUID",
            name: "Test Display",
            frame: CGRect(x: 0, y: 0, width: 128, height: 128),
            backingScaleFactor: 1.0,
            isMain: true
        )
        let config = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .tinted, tintColor: .coralRed, backgroundColor: .black, backgroundBleed: 0)

        let synced1 = try await syncer.sync(
            displays: [display],
            payloadForDisplay: { _ in DisplayDrawPayload(sourceTexture: source) },
            renderer: renderer,
            config: config
        )
        #expect(synced1 == 1)
        let firstURL = try #require(appliedURLs.last)
        #expect(FileManager.default.fileExists(atPath: firstURL.path))
        #expect(store.loadOriginalWallpaperPaths()["TEST-DISPLAY-UUID"] == originalURL.standardizedFileURL.path)

        // Verify encoded PNG preserves red/blue channel order (no BGRA <-> RGBA swap).
        let imgSource = try #require(CGImageSourceCreateWithURL(firstURL as CFURL, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
        var rgba = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        let ctx = try #require(CGContext(
            data: &rgba,
            width: cgImage.width,
            height: cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: cgImage.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        var maxR: UInt8 = 0
        var maxB: UInt8 = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            if rgba[i] > maxR { maxR = rgba[i] }
            if rgba[i + 2] > maxB { maxB = rgba[i + 2] }
        }
        #expect(maxR > 180)
        #expect(maxB < 120)

        // Second sync rotates to a new filename and cleans up the old PNG.
        let synced2 = try await syncer.sync(
            displays: [display],
            payloadForDisplay: { _ in DisplayDrawPayload(sourceTexture: source) },
            renderer: renderer,
            config: config
        )
        #expect(synced2 == 1)
        let secondURL = try #require(appliedURLs.last)
        #expect(secondURL != firstURL)
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))

        // Restore brings back the saved original wallpaper URL and clears saved path.
        syncer.restoreOriginalWallpapers(displays: [display])
        #expect(appliedURLs.last == originalURL)
        #expect(store.loadOriginalWallpaperPaths()["TEST-DISPLAY-UUID"] == nil)
    }

    @Test("OcclusionWindowFilter converts AppKit visibleFrame to Quartz bounds and detects tiled dual-monitor coverage")
    func quartzVisibleFrameOcclusionDetection() {
        let primaryHeight: CGFloat = 1440
        // Primary 3440x1440 with 31px menu bar + 95px Dock -> visibleFrame height 1314 at y=95
        let primaryVisible = OcclusionWindowFilter.quartzVisibleBounds(
            visibleFrame: CGRect(x: 0, y: 95, width: 3440, height: 1314),
            primaryScreenHeight: primaryHeight
        )
        #expect(primaryVisible == CGRect(x: 0, y: 31, width: 3440, height: 1314))

        // Secondary 1540x720 positioned below primary with 31px menu bar -> y = 1440 - (-31) = 1471
        let secondaryVisible = OcclusionWindowFilter.quartzVisibleBounds(
            visibleFrame: CGRect(x: 944, y: -720, width: 1540, height: 689),
            primaryScreenHeight: primaryHeight
        )
        #expect(secondaryVisible == CGRect(x: 944, y: 1471, width: 1540, height: 689))

        let records: [WindowInfoRecord] = [
            WindowInfoRecord(ownerPID: 53096, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 31, width: 2100, height: 1314)),
            WindowInfoRecord(ownerPID: 53096, layer: 0, alpha: 1.0, bounds: CGRect(x: 2101, y: 31, width: 1244, height: 1314)),
            WindowInfoRecord(ownerPID: 53096, layer: 0, alpha: 1.0, bounds: CGRect(x: 944, y: 1471, width: 1540, height: 689))
        ]
        let occluded = OcclusionWindowFilter.occludedDisplayIDs(
            displayBounds: [3: primaryVisible, 2: secondaryVisible],
            records: records,
            ownPID: 999
        )
        #expect(occluded == [2, 3])
    }

    @Test("WallpaperCoordinator generates subject mask lazily on static photo with zero active timer")
    @MainActor
    func coordinatorSubjectOnlyPhotoMask() async throws {
        let suiteName = "FloatingCharMaskCoord-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempPNG = FileManager.default.temporaryDirectory.appendingPathComponent("fc-mask-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }

        var pixels = [UInt8](repeating: 200, count: 64 * 64 * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(CGContext(data: &pixels, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: space, bitmapInfo: info))
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(tempPNG as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))

        let tempModelsDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-empty-models-\(UUID().uuidString)")
        let tempCacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-empty-cache-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempModelsDir)
            try? FileManager.default.removeItem(at: tempCacheDir)
        }

        let coordinator = WallpaperCoordinator(
            settingsStore: AppSettingsStore(defaults: defaults),
            attachDesktopWindows: false,
            allowModelAutoDownload: false,
            modelManager: BiRefNetModelManager(modelsDirectory: tempModelsDir),
            matteDiskCache: MatteDiskCache(cacheDirectory: tempCacheDir)
        )
        // Default config now starts in .subjectOnly foreground ASCII mode.
        #expect(coordinator.config.maskMode == .subjectOnly)
        coordinator.config.segmentationBackend = .appleVision
        await coordinator.loadMedia(from: tempPNG, persistSelection: false)
        await coordinator.waitForSubjectMasksForTesting()
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(coordinator.isAnalyzingSubject == false)
        #expect(coordinator.drawCount >= 1)
        #expect(coordinator.hasActivePlaybackTimer == false)
        coordinator.shutdown()
    }

    @Test("WallpaperCoordinator releases duplicate video RAM bank when switching to Subject Only mode")
    @MainActor
    func coordinatorReleasesVideoRAMBankInMaskedMode() async throws {
        let suiteName = "FloatingCharMaskRAM-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempCacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-matte-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }

        let tempVideoURL = tempCacheDir.appendingPathComponent("short_hd.mov")
        try FileManager.default.createDirectory(at: tempCacheDir, withIntermediateDirectories: true)
        do {
            let writer = try AVAssetWriter(outputURL: tempVideoURL, fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 640,
                AVVideoHeightKey: 360
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 640,
                    kCVPixelBufferHeightKey as String: 360
                ]
            )
            writer.add(input)
            writer.startWriting()
            writer.startSession(atSourceTime: .zero)
            for frame in 0..<24 {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, nil, &pb)
                if let pb {
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let base = CVPixelBufferGetBaseAddress(pb) {
                        memset(base, Int32(frame * 8), CVPixelBufferGetBytesPerRow(pb) * 360)
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    adaptor.append(pb, withPresentationTime: CMTime(value: Int64(frame), timescale: 24))
                }
            }
            input.markAsFinished()
            await writer.finishWriting()
        }

        let coordinator = WallpaperCoordinator(
            settingsStore: AppSettingsStore(defaults: defaults),
            attachDesktopWindows: false,
            allowModelAutoDownload: false,
            matteDiskCache: MatteDiskCache(cacheDirectory: tempCacheDir)
        )
        coordinator.config.ramCacheBudgetMB = 32
        coordinator.config.maskMode = .full
        await coordinator.loadMedia(from: tempVideoURL, persistSelection: false)
        await coordinator.waitForRAMEncodesForTesting()
        #expect(coordinator.primaryHasRAMBankForTesting == true)

        coordinator.config.segmentationBackend = .appleVision
        coordinator.config.maskMode = .subjectOnly
        #expect(coordinator.primaryHasRAMBankForTesting == false)
        await coordinator.waitForSubjectMasksForTesting()
        #expect(coordinator.isAnalyzingSubject == false)
        coordinator.shutdown()
    }

    @Test("AppSettingsStore persists primary and per-display built-in presets")
    func settingsStorePersistsPresets() throws {
        let suiteName = "FloatingCharPresetStore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppSettingsStore(defaults: defaults)
        #expect(store.loadPrimaryPreset() == nil)
        #expect(store.loadPerDisplayPresets().isEmpty)

        store.savePrimaryPreset(.sakuraTree)
        store.savePerDisplayPreset(.aurora, forDisplayUUID: "disp-A")
        store.savePerDisplayPreset(.hondaFireblade, forDisplayUUID: "disp-B")

        #expect(store.loadPrimaryPreset() == .sakuraTree)
        let perDisplay = store.loadPerDisplayPresets()
        #expect(perDisplay["disp-A"] == .aurora)
        #expect(perDisplay["disp-B"] == .hondaFireblade)

        store.savePerDisplayPreset(nil, forDisplayUUID: "disp-A")
        #expect(store.loadPerDisplayPresets()["disp-A"] == nil)

        store.clearAllPerDisplayPresets()
        #expect(store.loadPerDisplayPresets().isEmpty)
        store.savePrimaryPreset(nil)
        #expect(store.loadPrimaryPreset() == nil)
    }

    @Test("WallpaperCoordinator selects, cycles, persists, and syncs built-in presets")
    @MainActor
    func coordinatorPresetLifecycleAndLockScreenSync() async throws {
        let suiteName = "FloatingCharPresetCoord-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-preset-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = AppSettingsStore(defaults: defaults)
        let coordinator = WallpaperCoordinator(
            settingsStore: store,
            attachDesktopWindows: false,
            allowModelAutoDownload: false
        )

        coordinator.selectPreset(.sakuraTree)
        #expect(coordinator.currentPreset == .sakuraTree)
        #expect(coordinator.currentMediaURL == nil)
        #expect(coordinator.currentMediaKind == .preset)
        #expect(coordinator.decision.shouldAnimate == true)
        #expect(coordinator.hasActivePlaybackTimer == true)
        #expect(store.loadPrimaryPreset() == .sakuraTree)

        await coordinator.loadAdjacentMedia(offset: 1)
        #expect(coordinator.currentPreset == .animeGirl)
        await coordinator.loadAdjacentMedia(offset: -1)
        #expect(coordinator.currentPreset == .sakuraTree)

        // Verify per-display preset assignment in Separate mode.
        coordinator.selectPreset(.aurora, forDisplayUUID: "ext-1")
        #expect(coordinator.presetForDisplay("ext-1") == .aurora)
        #expect(store.loadPerDisplayPresets()["ext-1"] == .aurora)

        // Verify LockScreenWallpaperSync can render a procedural preset snapshot to PNG.
        let renderer = try ASCIIRenderer()
        let syncer = LockScreenWallpaperSync(
            settingsStore: store,
            storageDirectory: tempDir,
            readCurrentWallpaper: { _ in nil },
            applyWallpaper: { _, _ in }
        )
        let display = DisplayDescriptor(
            displayID: 1,
            uuid: "main-1",
            name: "Main",
            frame: CGRect(x: 0, y: 0, width: 640, height: 360),
            backingScaleFactor: 1.0,
            isMain: true
        )
        let count = try await syncer.sync(
            displays: [display],
            payloadForDisplay: { _ in DisplayDrawPayload(preset: .sakuraTree, time: 2.5) },
            renderer: renderer,
            config: ASCIIVisualConfig(cellWidth: 8, colorMode: .fullColor)
        )
        #expect(count == 1)

        coordinator.clearMedia()
        #expect(coordinator.currentPreset == nil)
        #expect(coordinator.currentMediaKind == nil)
        #expect(coordinator.hasActivePlaybackTimer == false)
        #expect(store.loadPrimaryPreset() == nil)
        coordinator.shutdown()
    }
}
