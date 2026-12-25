import CoreGraphics
import Foundation
import Testing
@testable import FloatingCharCore

@Suite("FloatingCharCore Tests")
struct FloatingCharCoreTests {
    // MARK: - CharacterRamp & ASCIIVisualConfig

    @Test("Preset ramps are non-empty and custom empty ramp falls back to standard")
    func characterRamps() {
        #expect(!CharacterRamp.standard.glyphs.isEmpty)
        #expect(!CharacterRamp.dense.glyphs.isEmpty)
        #expect(!CharacterRamp.minimal.glyphs.isEmpty)
        #expect(!CharacterRamp.blocks.glyphs.isEmpty)
        #expect(CharacterRamp.custom("").characters == CharacterRamp.standardCharacters)
        #expect(CharacterRamp.custom(" .#").glyphs == [" ", ".", "#"])
    }

    @Test("Default config targets HD 10-bit P3 full color with sensible tuning")
    func defaultHDConfig() {
        let config = ASCIIVisualConfig()
        #expect(config.colorMode == .fullColor)
        #expect(config.colorDepth == .tenBit)
        #expect(config.cellWidth == HDDensityPreset.hd.cellWidthPoints)
        #expect(config.perPixelColor == true)
        #expect(config.saturation > 1.0)
        #expect(config.sharpness > 0.0)
        #expect(config.backgroundBleed >= 0.0)
        #expect(ColorPalette.allCases.count == 7)
        #expect(ColorPalette.cyberpunk.code == 0)
        #expect(ColorPalette.amber.code == 6)
    }

    @Test("ASCIIVisualConfig clamps out-of-range parameters including HD controls")
    func configClamping() {
        var config = ASCIIVisualConfig(
            ramp: .custom(""),
            cellWidth: 200,
            brightness: -5,
            contrast: 99,
            gamma: 0.01,
            saturation: 10,
            sharpness: -2,
            backgroundBleed: 3,
            maxFPS: 120,
            fontName: ""
        )
        #expect(config.cellWidth == ASCIIVisualConfig.cellWidthRange.upperBound)
        #expect(config.brightness == ASCIIVisualConfig.brightnessRange.lowerBound)
        #expect(config.contrast == ASCIIVisualConfig.contrastRange.upperBound)
        #expect(config.gamma == ASCIIVisualConfig.gammaRange.lowerBound)
        #expect(config.saturation == ASCIIVisualConfig.saturationRange.upperBound)
        #expect(config.sharpness == ASCIIVisualConfig.sharpnessRange.lowerBound)
        #expect(config.backgroundBleed == ASCIIVisualConfig.backgroundBleedRange.upperBound)
        #expect(config.maxFPS == ASCIIVisualConfig.fpsRange.upperBound)
        #expect(config.fontName == "Menlo-Regular")
        #expect(config.ramp.characters == CharacterRamp.standardCharacters)

        config.cellWidth = 0.5
        config.maxFPS = 0
        #expect(config.cellWidth == ASCIIVisualConfig.cellWidthRange.lowerBound)
        #expect(config.maxFPS == ASCIIVisualConfig.fpsRange.lowerBound)
    }

    @Test("ASCIIVisualConfig decodes legacy JSON missing new HD 10-bit fields")
    func backwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "ramp": { "blocks": {} },
          "cellWidth": 12,
          "colorMode": "tinted",
          "scalingMode": "fit",
          "tintColor": { "red": 0.2, "green": 0.9, "blue": 0.4 },
          "backgroundColor": { "red": 0, "green": 0, "blue": 0 },
          "brightness": 0.1,
          "contrast": 1.3,
          "gamma": 1.0,
          "maxFPS": 24,
          "pauseOnLowPower": true,
          "fontName": "Monaco"
        }
        """
        let decoded = try JSONDecoder().decode(ASCIIVisualConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.ramp == .blocks)
        #expect(decoded.cellWidth == 12)
        #expect(decoded.colorMode == .tinted)
        #expect(decoded.colorDepth == .tenBit)
        #expect(decoded.palette == .cyberpunk)
        #expect(decoded.perPixelColor == true)
        #expect(decoded.fontName == "Monaco")
        #expect(decoded.pauseOnLowPower == true)
        #expect(decoded.syncLockScreenWallpaper == true)
        #expect(decoded.maskMode == .subjectOnly)
    }

    // MARK: - ASCIIGridCalculator

    @Test("Grid metrics calculate positive columns and rows respecting cell aspect ratio")
    func gridMetrics() {
        let metrics = ASCIIGridCalculator.gridMetrics(
            viewportSize: CGSize(width: 1920, height: 1080),
            cellWidth: 10,
            cellAspectRatio: 2.0
        )
        #expect(metrics.columns == 192)
        #expect(metrics.rows == 54)
        #expect(metrics.cellWidth == 10)
        #expect(metrics.cellHeight == 20)

        let tiny = ASCIIGridCalculator.gridMetrics(viewportSize: .zero, cellWidth: 10)
        #expect(tiny.columns == 1)
        #expect(tiny.rows == 1)
    }

    @Test("UV transform fits and fills mismatched aspect ratios accurately")
    func uvTransform() {
        let fit = ASCIIGridCalculator.uvTransform(
            sourceSize: CGSize(width: 100, height: 100),
            viewportSize: CGSize(width: 200, height: 100),
            mode: .fit
        )
        #expect(fit.scaleX == 2.0)
        #expect(fit.scaleY == 1.0)
        let leftEdge = fit.map(viewportU: 0.0, viewportV: 0.5)
        #expect(!fit.isInsideSource(u: leftEdge.u, v: leftEdge.v))
        let center = fit.map(viewportU: 0.5, viewportV: 0.5)
        #expect(fit.isInsideSource(u: center.u, v: center.v))

        let fill = ASCIIGridCalculator.uvTransform(
            sourceSize: CGSize(width: 100, height: 100),
            viewportSize: CGSize(width: 200, height: 100),
            mode: .fill
        )
        #expect(fill.scaleX == 1.0)
        #expect(fill.scaleY == 0.5)
        let topEdge = fill.map(viewportU: 0.5, viewportV: 0.0)
        #expect(fill.isInsideSource(u: topEdge.u, v: topEdge.v))
    }

    @Test("Rec. 709 luminance, tone adjustment, and glyph mapping match expectations")
    func luminanceAndGlyphMapping() {
        #expect(abs(ASCIIGridCalculator.rec709Luminance(red: 1, green: 0, blue: 0) - 0.2126) < 0.0001)
        #expect(abs(ASCIIGridCalculator.rec709Luminance(red: 0, green: 1, blue: 0) - 0.7152) < 0.0001)
        #expect(abs(ASCIIGridCalculator.rec709Luminance(red: 0, green: 0, blue: 1) - 0.0722) < 0.0001)

        #expect(ASCIIGridCalculator.adjustLuminance(0.2, inverted: true) == 0.8)
        #expect(ASCIIGridCalculator.glyphIndex(forLuminance: 0.0, rampCount: 10) == 0)
        #expect(ASCIIGridCalculator.glyphIndex(forLuminance: 1.0, rampCount: 10) == 9)
        #expect(ASCIIGridCalculator.glyphIndex(forLuminance: 0.5, rampCount: 5) == 2)
        #expect(ASCIIGridCalculator.glyphIndex(forLuminance: 0.9, rampCount: 1) == 0)
    }

    // MARK: - GIFTiming

    @Test("GIF delay normalization clamps sub-20ms, zero, negative, and NaN delays to 0.10s")
    func gifTiming() {
        #expect(GIFTiming.normalizedDelay(unclampedDelay: 0.05, clampedDelay: 0.10) == 0.05)
        #expect(GIFTiming.normalizedDelay(unclampedDelay: 0.01, clampedDelay: 0.10) == 0.10)
        #expect(GIFTiming.normalizedDelay(unclampedDelay: 0.0, clampedDelay: 0.04) == 0.04)
        #expect(GIFTiming.normalizedDelay(unclampedDelay: nil, clampedDelay: 0.005) == 0.10)
        #expect(GIFTiming.normalizedDelay(unclampedDelay: .nan, clampedDelay: -1) == 0.10)
        #expect(GIFTiming.normalizedDelay(unclampedDelay: nil, clampedDelay: nil) == 0.10)
    }

    // MARK: - PlaybackGovernor & OcclusionCalculator

    @Test("PlaybackGovernor pauses static photos, sleep, lock, user pause, and full occlusion")
    func governorTransitions() {
        var gov = PlaybackGovernor()
        #expect(gov.decision.pauseReasons == [.noMediaLoaded])

        gov.inputs.mediaKind = .photo
        gov.inputs.connectedDisplayIDs = [1]
        #expect(!gov.decision.shouldAnimate)
        #expect(gov.decision.effectiveFPS == 0)

        gov.inputs.mediaKind = .video
        gov.inputs.maxFPS = 30
        #expect(gov.decision.shouldAnimate)
        #expect(gov.decision.effectiveFPS == 30)

        gov.inputs.isLowPowerMode = true
        #expect(gov.decision.shouldAnimate)
        #expect(gov.decision.effectiveFPS == 15)

        gov.inputs.pauseOnLowPower = true
        #expect(!gov.decision.shouldAnimate)
        #expect(gov.decision.pauseReasons.contains(.lowPowerMode))

        gov.inputs.pauseOnLowPower = false
        gov.inputs.isDisplayAsleep = true
        #expect(gov.decision.pauseReasons.contains(.displayAsleep))

        gov.inputs.isDisplayAsleep = false
        gov.inputs.isScreenLocked = true
        #expect(gov.decision.pauseReasons.contains(.screenLocked))

        gov.inputs.isScreenLocked = false
        gov.inputs.connectedDisplayIDs = [1, 2]
        gov.inputs.occludedDisplayIDs = [1]
        #expect(gov.decision.shouldAnimate)
        #expect(gov.activeDisplayIDs == [2])

        gov.inputs.occludedDisplayIDs = [1, 2]
        #expect(!gov.decision.shouldAnimate)
        #expect(gov.decision.pauseReasons.contains(.allDisplaysOccluded))
    }

    @Test("OcclusionCalculator computes exact union coverage without double-counting overlaps")
    func occlusionUnion() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let leftHalf = CGRect(x: 0, y: 0, width: 500, height: 1000)
        let frac = OcclusionCalculator.coverageFraction(screenFrame: screen, windowFrames: [leftHalf, leftHalf])
        #expect(abs(frac - 0.5) < 0.001)
        #expect(!OcclusionCalculator.isDisplayOccluded(screenFrame: screen, windowFrames: [leftHalf, leftHalf]))

        let rightHalf = CGRect(x: 500, y: 0, width: 500, height: 1000)
        #expect(OcclusionCalculator.isDisplayOccluded(screenFrame: screen, windowFrames: [leftHalf, rightHalf]))

        #expect(OcclusionCalculator.defaultThreshold == 0.85)

        let mostlyCovered = CGRect(x: 0, y: 0, width: 860, height: 1000)
        #expect(OcclusionCalculator.isDisplayOccluded(screenFrame: screen, windowFrames: [mostlyCovered]))

        let partiallyCovered = CGRect(x: 0, y: 0, width: 800, height: 1000)
        #expect(!OcclusionCalculator.isDisplayOccluded(screenFrame: screen, windowFrames: [partiallyCovered]))

        let offScreen = CGRect(x: 2000, y: 2000, width: 1000, height: 1000)
        #expect(OcclusionCalculator.coverageFraction(screenFrame: screen, windowFrames: [offScreen]) == 0)
    }

    @Test("ASCIIVisualConfig empty JSON decodes identically to default initializer")
    func emptyJSONMatchesDefaults() throws {
        let decoded = try JSONDecoder().decode(ASCIIVisualConfig.self, from: Data("{}".utf8))
        #expect(decoded == ASCIIVisualConfig())
    }

    @Test("DisplaySelectionConfig supports automatic mirroring, manual selection, and Codable round-trip")
    func displaySelectionModes() throws {
        let builtIn = DisplayDescriptor(displayID: 1, uuid: "uuid-builtin", name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScaleFactor: 2, isMain: true)
        let external = DisplayDescriptor(displayID: 2, uuid: "uuid-ext", name: "Studio Display", frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440), backingScaleFactor: 2, isMain: false)
        let connected = [builtIn, external]

        // Automatic enables all connected displays including newly added monitors.
        var config = DisplaySelectionConfig()
        #expect(config.mode == .automatic)
        #expect(config.enabledDisplays(from: connected) == connected)
        #expect(config.isDisplayEnabled("uuid-future"))

        // Toggling a display in Automatic switches to Manual excluding only that display.
        config.toggleDisplay("uuid-ext", connected: connected)
        #expect(config.mode == .manual)
        #expect(config.enabledDisplays(from: connected) == [builtIn])

        // Toggling back on adds it in Manual mode.
        config.toggleDisplay("uuid-ext", connected: connected)
        #expect(config.enabledDisplays(from: connected).count == 2)

        // Switching Automatic -> Manual with empty selection seeds all connected displays.
        var fresh = DisplaySelectionConfig(mode: .automatic, selectedDisplayUUIDs: [])
        fresh.setMode(.manual, connected: connected)
        #expect(fresh.mode == .manual)
        #expect(fresh.selectedDisplayUUIDs == ["uuid-builtin", "uuid-ext"])

        fresh.selectOnlyMain(connected: connected)
        #expect(fresh.enabledDisplays(from: connected) == [builtIn])

        fresh.selectAll(connected: connected)
        #expect(fresh.enabledDisplays(from: connected).count == 2)

        let data = try JSONEncoder().encode(fresh)
        let decoded = try JSONDecoder().decode(DisplaySelectionConfig.self, from: data)
        #expect(decoded == fresh)
        #expect(builtIn.resolutionText == "3024×1964 · 2×")
    }

    @Test("120Hz FPS range, widened brightness range, AppVersion, and Span layout math")
    func highRefreshBrightnessAndSpanLayout() throws {
        #expect(ASCIIVisualConfig.fpsRange == 1...120)
        #expect(ASCIIVisualConfig.brightnessRange == -1.0...1.5)
        #expect(AppVersion.marketing == "1.11.1")
        #expect(ASCIIVisualConfig.defaultMaxFPS == 30)
        #expect(ASCIIVisualConfig().maskMode == .subjectOnly)
        #expect(ASCIIMaskMode.full.shaderCode == 0)
        #expect(ASCIIMaskMode.subjectOnly.shaderCode == 1)
        #expect(ASCIIMaskMode.backgroundOnly.shaderCode == 2)
        #expect(ASCIIVisualConfig().syncLockScreenWallpaper == true)
        #expect(ASCIIVisualConfig().ramCacheBudgetMB == RAMFrameBankPlanner.defaultBudgetMB)
        #expect(RAMFrameBankPlanner.defaultBudgetMB == 64)
        #expect(RAMFrameBankPlanner.budgetRangeMB == 0...96)

        var cfg = ASCIIVisualConfig(brightness: 1.2, maxFPS: 120)
        #expect(cfg.brightness == 1.2)
        #expect(cfg.maxFPS == 120)
        cfg.brightness = 5.0
        cfg.maxFPS = 240
        #expect(cfg.brightness == 1.5)
        #expect(cfg.maxFPS == 120)

        let left = DisplayDescriptor(displayID: 1, uuid: "left", name: "Left", frame: CGRect(x: 0, y: 0, width: 1000, height: 1000), backingScaleFactor: 2, isMain: true)
        let right = DisplayDescriptor(displayID: 2, uuid: "right", name: "Right", frame: CGRect(x: 1000, y: 0, width: 1000, height: 1000), backingScaleFactor: 2, isMain: false)
        let union = DisplaySpanLayout.unionFrame(of: [left, right])
        #expect(union == CGRect(x: 0, y: 0, width: 2000, height: 1000))

        let leftRegion = DisplaySpanLayout.viewportRegion(for: left.frame, in: union)
        let rightRegion = DisplaySpanLayout.viewportRegion(for: right.frame, in: union)
        #expect(leftRegion == ViewportRegion(offsetU: 0.0, offsetV: 0.0, scaleU: 0.5, scaleV: 1.0))
        #expect(rightRegion == ViewportRegion(offsetU: 0.5, offsetV: 0.0, scaleU: 0.5, scaleV: 1.0))

        // Legacy DisplaySelectionConfig JSON missing wallpaperMode defaults to .mirror.
        let legacySel = try JSONDecoder().decode(DisplaySelectionConfig.self, from: Data(#"{"mode":"manual","selectedDisplayUUIDs":["left"]}"#.utf8))
        #expect(legacySel.wallpaperMode == .mirror)
        #expect(legacySel.mode == .manual)
    }

    @Test("RAMFrameBankPlanner enforces isotropic HD >=640px quality floor & falls back cleanly on long videos")
    func ramFrameBankPlanner() {
        #expect(RAMFrameBankPlanner.planVideo(naturalWidth: 1280, naturalHeight: 720, durationSeconds: 22, nominalFPS: 30, maxPlaybackFPS: 30, budgetMB: 0) == nil)
        #expect(RAMFrameBankPlanner.planVideo(naturalWidth: 0, naturalHeight: 720, durationSeconds: 10, nominalFPS: 30, maxPlaybackFPS: 30, budgetMB: 64) == nil)
        #expect(RAMFrameBankPlanner.planVideo(naturalWidth: 1280, naturalHeight: 720, durationSeconds: 0, nominalFPS: 30, maxPlaybackFPS: 30, budgetMB: 64) == nil)
        #expect(RAMFrameBankPlanner.verticalCompressionFactor == 1.0)

        // Short 8s 1080p ~30fps loop fits within 64 MB NV12 at crisp isotropic >=640x360.
        let planShort = RAMFrameBankPlanner.planVideo(
            naturalWidth: 1920,
            naturalHeight: 1080,
            durationSeconds: 8.0,
            nominalFPS: 30.0,
            maxPlaybackFPS: 30,
            budgetMB: 64
        )
        #expect(planShort != nil)
        if let planShort {
            #expect(planShort.width >= 640)
            #expect(planShort.height >= 360)
            #expect(planShort.width % 2 == 0 && planShort.height % 2 == 0)
            #expect(planShort.estimatedBytes <= 64 * 1024 * 1024)
            // Verify square-pixel isotropic aspect ratio (~16:9, zero 0.55x vertical squash).
            let ratio = Double(planShort.width) / Double(planShort.height)
            #expect(abs(ratio - (16.0 / 9.0)) < 0.05)
        }

        // 12s 4K 60fps capped at 30fps steps cleanly to stride 3 (20fps) to preserve crisp >=640x360 inside 96 MB.
        let plan4K = RAMFrameBankPlanner.planVideo(
            naturalWidth: 3840,
            naturalHeight: 2160,
            durationSeconds: 12.0,
            nominalFPS: 60.0,
            maxPlaybackFPS: 30,
            budgetMB: 96
        )
        #expect(plan4K != nil)
        if let plan4K {
            #expect(plan4K.frameStride == 3)
            #expect(plan4K.effectiveFPS <= 30.01)
            #expect(plan4K.width >= 640 && plan4K.height >= 360)
            #expect(plan4K.estimatedBytes <= 96 * 1024 * 1024)
        }

        // Long 4K/HD video that would crush below 640px wide returns nil -> keeps native zero-copy streaming!
        #expect(RAMFrameBankPlanner.planVideo(
            naturalWidth: 3840,
            naturalHeight: 2160,
            durationSeconds: 25.0,
            nominalFPS: 30,
            maxPlaybackFPS: 30,
            budgetMB: 32
        ) == nil)
        #expect(RAMFrameBankPlanner.planVideo(
            naturalWidth: 3840,
            naturalHeight: 2160,
            durationSeconds: 60.0,
            nominalFPS: 60,
            maxPlaybackFPS: 30,
            budgetMB: 96
        ) == nil)

        // GIF planning keeps small GIFs native and downscales oversized ones.
        let gifSmall = RAMFrameBankPlanner.planGIF(width: 240, height: 180, frameCount: 30, budgetMB: 64)
        #expect(gifSmall?.width == 240 && gifSmall?.height == 180)
        #expect(RAMFrameBankPlanner.planGIF(width: 480, height: 270, frameCount: 50, budgetMB: 0) == nil)

        // Config clamps legacy oversized budgets (e.g. 384 MB) down to 96 MB max.
        let clamped = ASCIIVisualConfig(ramCacheBudgetMB: 384)
        #expect(clamped.ramCacheBudgetMB == RAMFrameBankPlanner.budgetRangeMB.upperBound)
    }

    @Test("SubjectSegmentationBackend and subjectBackdrop clamp and decode backward-compatibly")
    func segmentationConfigRoundTripAndBackwardCompat() throws {
        let clampedHigh = ASCIIVisualConfig(subjectBackdrop: 1.8)
        let clampedLow = ASCIIVisualConfig(subjectBackdrop: -0.4)
        #expect(clampedHigh.subjectBackdrop == 1.0)
        #expect(clampedLow.subjectBackdrop == 0.0)

        let original = ASCIIVisualConfig(
            maskMode: .subjectOnly,
            segmentationBackend: .appleVision,
            subjectBackdrop: 0.42
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ASCIIVisualConfig.self, from: encoded)
        #expect(decoded.maskMode == .subjectOnly)
        #expect(decoded.segmentationBackend == .appleVision)
        #expect(decoded.subjectBackdrop == 0.42)

        // Legacy JSON missing v1.8 keys decodes cleanly with defaults.
        let legacyJSON = Data(#"{"maskMode":"subjectOnly","cellWidth":8.0}"#.utf8)
        let legacy = try JSONDecoder().decode(ASCIIVisualConfig.self, from: legacyJSON)
        #expect(legacy.maskMode == .subjectOnly)
        #expect(legacy.segmentationBackend == .birefNetLite)
        #expect(legacy.subjectBackdrop == 0.84)
    }

    @Test("BuiltInWallpaperPreset ramp indices, blink curve, and PlaybackGovernor lifecycle for .preset")
    func builtInPresetsAndGovernor() {
        #expect(BuiltInWallpaperPreset.allCases == [.sakuraTree, .animeGirl, .aurora, .hondaFireblade])
        #expect(BuiltInWallpaperPreset.sakuraTree.shaderID == 0)
        #expect(BuiltInWallpaperPreset.animeGirl.shaderID == 1)
        #expect(BuiltInWallpaperPreset.aurora.shaderID == 2)
        #expect(BuiltInWallpaperPreset.hondaFireblade.shaderID == 3)

        // Verify deterministic natural blink cycle (open at t=1.0s, closed at t=3.65s).
        #expect(BuiltInWallpaperPreset.animeBlinkClosedFactor(at: 1.0) == 0.0)
        #expect(BuiltInWallpaperPreset.animeBlinkClosedFactor(at: 3.65) > 0.9)
        // Verify double-blink occurs on 3rd cycle (cycleIndex = 2, t ≈ 2 * 3.8 + 3.26 = 10.86s).
        #expect(BuiltInWallpaperPreset.animeBlinkClosedFactor(at: 2 * 3.8 + 3.26) > 0.9)

        let ramp = BuiltInWallpaperPreset.proceduralGlyphRamp
        #expect(ramp.count == 56)
        #expect(ramp.first == " ")
        #expect(Set(BuiltInWallpaperPreset.allCases.map(\.shaderID)).count == BuiltInWallpaperPreset.allCases.count)
        #expect(MediaKind.preset.isAnimated == true)

        var gov = PlaybackGovernor(inputs: GovernorInputs(
            mediaKind: .preset,
            maxFPS: 30,
            connectedDisplayIDs: [1]
        ))
        #expect(gov.decision.shouldAnimate == true)
        #expect(gov.decision.effectiveFPS == 30)

        gov.inputs.isDisplayAsleep = true
        #expect(gov.decision.shouldAnimate == false)
        #expect(gov.decision.pauseReasons.contains(.displayAsleep))

        gov.inputs.isDisplayAsleep = false
        gov.inputs.occludedDisplayIDs = [1]
        #expect(gov.decision.shouldAnimate == false)
        #expect(gov.decision.pauseReasons.contains(.allDisplaysOccluded))

        gov.inputs.occludedDisplayIDs = []
        gov.inputs.isLowPowerMode = true
        #expect(gov.decision.shouldAnimate == true)
        #expect(gov.decision.effectiveFPS <= 15)
    }
}
