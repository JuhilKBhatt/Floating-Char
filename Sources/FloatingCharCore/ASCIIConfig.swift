import Foundation

/// Predefined or custom character ramps ordered from darkest to brightest glyph density.
public enum CharacterRamp: Equatable, Hashable, Codable, Sendable {
    case standard
    case dense
    case minimal
    case blocks
    case custom(String)

    public static let standardCharacters = " .:-=+*#%@"
    public static let denseCharacters = " .'`^\",:;Il!i><~+_-?][}{1)(|/tfjrxnuvczXYUJCLQ0OZmwqpdbkhao*#MW&8%B@$"
    public static let minimalCharacters = " .:+*#"
    public static let blockCharacters = " ░▒▓█"

    /// Sanitized non-empty character ramp string.
    public var characters: String {
        switch self {
        case .standard:
            Self.standardCharacters
        case .dense:
            Self.denseCharacters
        case .minimal:
            Self.minimalCharacters
        case .blocks:
            Self.blockCharacters
        case .custom(let raw):
            raw.isEmpty ? Self.standardCharacters : raw
        }
    }

    /// Individual Unicode grapheme clusters ordered from darkest to brightest.
    public var glyphs: [Character] {
        Array(characters)
    }

    public var displayName: String {
        switch self {
        case .standard: "Standard"
        case .dense: "Dense"
        case .minimal: "Minimal"
        case .blocks: "Blocks"
        case .custom: "Custom"
        }
    }
}

/// Controls which region of the frame renders as ASCII art versus smooth original media.
public enum ASCIIMaskMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case full
    case subjectOnly
    case backgroundOnly

    public var displayName: String {
        switch self {
        case .full: "Full Screen"
        case .subjectOnly: "Subject Only"
        case .backgroundOnly: "Background"
        }
    }

    public var shaderCode: UInt32 {
        switch self {
        case .full: 0
        case .subjectOnly: 1
        case .backgroundOnly: 2
        }
    }
}

/// Foreground/background segmentation engine used for Subject Only and Background ASCII modes.
public enum SubjectSegmentationBackend: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case birefNetLite
    case appleVision

    public var displayName: String {
        switch self {
        case .birefNetLite: "Auto AI (BiRefNet + U²-Net)"
        case .appleVision: "Apple Vision (Built-in)"
        }
    }
}

/// Output coloring mode applied in the Metal ASCII shader.
public enum ColorMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case fullColor
    case palette
    case tinted
    case monochrome
    case inverted

    public var displayName: String {
        switch self {
        case .fullColor: "Full Color"
        case .palette: "Palette"
        case .tinted: "Tinted"
        case .monochrome: "Monochrome"
        case .inverted: "Inverted"
        }
    }
}

/// Render target color bit-depth and gamut mode.
public enum ColorDepth: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case tenBit
    case sixteenBitHDR
    case eightBit

    public var displayName: String {
        switch self {
        case .tenBit: "10-Bit P3"
        case .sixteenBitHDR: "16-Bit HDR"
        case .eightBit: "8-Bit sRGB"
        }
    }

    public var shortBadge: String {
        switch self {
        case .tenBit: "10-BIT"
        case .sixteenBitHDR: "16-BIT HDR"
        case .eightBit: "8-BIT"
        }
    }

    public var usesDeepColorPipeline: Bool {
        self != .eightBit
    }
}

/// Smooth 4-stop multi-color palettes mapped across luminance in 10-bit/16-bit precision.
public enum ColorPalette: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case cyberpunk
    case sunset
    case ocean
    case synthwave
    case thermal
    case matrix
    case amber

    public var displayName: String {
        switch self {
        case .cyberpunk: "Cyberpunk"
        case .sunset: "Sunset"
        case .ocean: "Ocean"
        case .synthwave: "Synthwave"
        case .thermal: "Thermal"
        case .matrix: "Matrix"
        case .amber: "Amber"
        }
    }

    /// Stable numeric identifier matching `ASCIIShader.metal`.
    public var code: UInt32 {
        switch self {
        case .cyberpunk: 0
        case .sunset: 1
        case .ocean: 2
        case .synthwave: 3
        case .thermal: 4
        case .matrix: 5
        case .amber: 6
        }
    }
}

/// Quick ASCII grid density presets expressed in display points (automatically scaled for Retina).
public enum HDDensityPreset: String, CaseIterable, Equatable, Sendable {
    case ultraHD
    case hd
    case balanced
    case retro

    public var displayName: String {
        switch self {
        case .ultraHD: "Ultra HD"
        case .hd: "HD"
        case .balanced: "Balanced"
        case .retro: "Retro"
        }
    }

    public var cellWidthPoints: Double {
        switch self {
        case .ultraHD: 4.5
        case .hd: 7.0
        case .balanced: 10.0
        case .retro: 16.0
        }
    }
}

/// Aspect-ratio framing mode when mapping source media onto a display viewport.
public enum ScalingMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case fit
    case fill

    public var displayName: String {
        switch self {
        case .fit: "Fit"
        case .fill: "Fill"
        }
    }
}

/// Normalized linear/sRGB/P3 color value (0.0...1.0 per channel).
public struct RGBColor: Equatable, Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red.clamped(to: 0...1)
        self.green = green.clamped(to: 0...1)
        self.blue = blue.clamped(to: 0...1)
    }

    public static let white = RGBColor(red: 1, green: 1, blue: 1)
    public static let black = RGBColor(red: 0, green: 0, blue: 0)
    public static let terminalGreen = RGBColor(red: 0.20, green: 0.95, blue: 0.45)
    public static let electricCyan = RGBColor(red: 0.08, green: 0.88, blue: 1.0)
    public static let neonMagenta = RGBColor(red: 1.0, green: 0.22, blue: 0.72)
    public static let warmAmber = RGBColor(red: 1.0, green: 0.68, blue: 0.16)
    public static let royalViolet = RGBColor(red: 0.64, green: 0.36, blue: 1.0)
    public static let coralRed = RGBColor(red: 1.0, green: 0.32, blue: 0.28)
    public static let iceBlue = RGBColor(red: 0.56, green: 0.84, blue: 1.0)

    /// Creates an RGB color from normalized HSV values (`0...1`).
    public static func fromHSV(hue: Double, saturation: Double = 0.88, value: Double = 1.0) -> RGBColor {
        let h = (hue.truncatingRemainder(dividingBy: 1.0) + 1.0).truncatingRemainder(dividingBy: 1.0) * 6.0
        let s = saturation.clamped(to: 0...1)
        let v = value.clamped(to: 0...1)
        let c = v * s
        let x = c * (1.0 - abs(h.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = v - c
        let (r, g, b): (Double, Double, Double) = switch Int(h) {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        return RGBColor(red: r + m, green: g + m, blue: b + m)
    }
}

/// User-configurable visual and playback parameters for HD 10-bit/16-bit ASCII rendering.
public struct ASCIIVisualConfig: Equatable, Hashable, Codable, Sendable {
    /// Cell width in display points (automatically multiplied by `backingScaleFactor` for Retina HD).
    public static let cellWidthRange: ClosedRange<Double> = 3.0...36.0
    public static let brightnessRange: ClosedRange<Double> = -1.0...1.5
    public static let contrastRange: ClosedRange<Double> = 0.25...3.0
    public static let gammaRange: ClosedRange<Double> = 0.25...3.0
    public static let saturationRange: ClosedRange<Double> = 0.0...2.5
    public static let sharpnessRange: ClosedRange<Double> = 0.0...1.5
    public static let backgroundBleedRange: ClosedRange<Double> = 0.0...0.5
    public static let subjectBackdropRange: ClosedRange<Double> = 0.0...1.0
    public static let fpsRange: ClosedRange<Double> = 1...120
    public static let defaultMaxFPS: Double = 30
    public static let lowPowerMaxFPS: Double = 15

    public static let supportedFonts: [(id: String, label: String)] = [
        ("Menlo-Regular", "Menlo"),
        ("SFMono-Regular", "SF Mono"),
        ("Monaco", "Monaco"),
        ("CourierNewPSMT", "Courier New"),
        ("AndaleMono", "Andale Mono")
    ]

    public var ramp: CharacterRamp {
        didSet {
            if case .custom(let raw) = ramp, raw.isEmpty {
                ramp = .custom(CharacterRamp.standardCharacters)
            }
        }
    }
    public var cellWidth: Double {
        didSet { cellWidth = cellWidth.clamped(to: Self.cellWidthRange) }
    }
    public var colorMode: ColorMode
    public var maskMode: ASCIIMaskMode
    public var segmentationBackend: SubjectSegmentationBackend
    public var subjectBackdrop: Double {
        didSet { subjectBackdrop = subjectBackdrop.clamped(to: Self.subjectBackdropRange) }
    }
    public var colorDepth: ColorDepth
    public var palette: ColorPalette
    public var scalingMode: ScalingMode
    public var tintColor: RGBColor
    public var backgroundColor: RGBColor
    public var brightness: Double {
        didSet { brightness = brightness.clamped(to: Self.brightnessRange) }
    }
    public var contrast: Double {
        didSet { contrast = contrast.clamped(to: Self.contrastRange) }
    }
    public var gamma: Double {
        didSet { gamma = gamma.clamped(to: Self.gammaRange) }
    }
    public var saturation: Double {
        didSet { saturation = saturation.clamped(to: Self.saturationRange) }
    }
    public var sharpness: Double {
        didSet { sharpness = sharpness.clamped(to: Self.sharpnessRange) }
    }
    public var backgroundBleed: Double {
        didSet { backgroundBleed = backgroundBleed.clamped(to: Self.backgroundBleedRange) }
    }
    public var perPixelColor: Bool
    public var maxFPS: Double {
        didSet { maxFPS = maxFPS.clamped(to: Self.fpsRange) }
    }
    public var pauseOnLowPower: Bool
    public var syncLockScreenWallpaper: Bool
    public var ramCacheBudgetMB: Int {
        didSet { ramCacheBudgetMB = ramCacheBudgetMB.clamped(to: RAMFrameBankPlanner.budgetRangeMB) }
    }
    public var fontName: String

    public init(
        ramp: CharacterRamp = .dense,
        cellWidth: Double = HDDensityPreset.hd.cellWidthPoints,
        colorMode: ColorMode = .fullColor,
        maskMode: ASCIIMaskMode = .subjectOnly,
        segmentationBackend: SubjectSegmentationBackend = .birefNetLite,
        subjectBackdrop: Double = 0.84,
        colorDepth: ColorDepth = .tenBit,
        palette: ColorPalette = .cyberpunk,
        scalingMode: ScalingMode = .fill,
        tintColor: RGBColor = .terminalGreen,
        backgroundColor: RGBColor = .black,
        brightness: Double = 0.0,
        contrast: Double = 1.15,
        gamma: Double = 1.25,
        saturation: Double = 1.25,
        sharpness: Double = 0.50,
        backgroundBleed: Double = 0.16,
        perPixelColor: Bool = true,
        maxFPS: Double = defaultMaxFPS,
        pauseOnLowPower: Bool = false,
        syncLockScreenWallpaper: Bool = true,
        ramCacheBudgetMB: Int = RAMFrameBankPlanner.defaultBudgetMB,
        fontName: String = "Menlo-Regular"
    ) {
        if case .custom(let raw) = ramp, raw.isEmpty {
            self.ramp = .custom(CharacterRamp.standardCharacters)
        } else {
            self.ramp = ramp
        }
        self.cellWidth = cellWidth.clamped(to: Self.cellWidthRange)
        self.colorMode = colorMode
        self.maskMode = maskMode
        self.segmentationBackend = segmentationBackend
        self.subjectBackdrop = subjectBackdrop.clamped(to: Self.subjectBackdropRange)
        self.colorDepth = colorDepth
        self.palette = palette
        self.scalingMode = scalingMode
        self.tintColor = tintColor
        self.backgroundColor = backgroundColor
        self.brightness = brightness.clamped(to: Self.brightnessRange)
        self.contrast = contrast.clamped(to: Self.contrastRange)
        self.gamma = gamma.clamped(to: Self.gammaRange)
        self.saturation = saturation.clamped(to: Self.saturationRange)
        self.sharpness = sharpness.clamped(to: Self.sharpnessRange)
        self.backgroundBleed = backgroundBleed.clamped(to: Self.backgroundBleedRange)
        self.perPixelColor = perPixelColor
        self.maxFPS = maxFPS.clamped(to: Self.fpsRange)
        self.pauseOnLowPower = pauseOnLowPower
        self.syncLockScreenWallpaper = syncLockScreenWallpaper
        self.ramCacheBudgetMB = ramCacheBudgetMB.clamped(to: RAMFrameBankPlanner.budgetRangeMB)
        self.fontName = fontName.isEmpty ? "Menlo-Regular" : fontName
    }

    public init(from decoder: Decoder) throws {
        let d = ASCIIVisualConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            ramp: try container.decodeIfPresent(CharacterRamp.self, forKey: .ramp) ?? d.ramp,
            cellWidth: try container.decodeIfPresent(Double.self, forKey: .cellWidth) ?? d.cellWidth,
            colorMode: try container.decodeIfPresent(ColorMode.self, forKey: .colorMode) ?? d.colorMode,
            maskMode: try container.decodeIfPresent(ASCIIMaskMode.self, forKey: .maskMode) ?? d.maskMode,
            segmentationBackend: try container.decodeIfPresent(SubjectSegmentationBackend.self, forKey: .segmentationBackend) ?? d.segmentationBackend,
            subjectBackdrop: try container.decodeIfPresent(Double.self, forKey: .subjectBackdrop) ?? d.subjectBackdrop,
            colorDepth: try container.decodeIfPresent(ColorDepth.self, forKey: .colorDepth) ?? d.colorDepth,
            palette: try container.decodeIfPresent(ColorPalette.self, forKey: .palette) ?? d.palette,
            scalingMode: try container.decodeIfPresent(ScalingMode.self, forKey: .scalingMode) ?? d.scalingMode,
            tintColor: try container.decodeIfPresent(RGBColor.self, forKey: .tintColor) ?? d.tintColor,
            backgroundColor: try container.decodeIfPresent(RGBColor.self, forKey: .backgroundColor) ?? d.backgroundColor,
            brightness: try container.decodeIfPresent(Double.self, forKey: .brightness) ?? d.brightness,
            contrast: try container.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast,
            gamma: try container.decodeIfPresent(Double.self, forKey: .gamma) ?? d.gamma,
            saturation: try container.decodeIfPresent(Double.self, forKey: .saturation) ?? d.saturation,
            sharpness: try container.decodeIfPresent(Double.self, forKey: .sharpness) ?? d.sharpness,
            backgroundBleed: try container.decodeIfPresent(Double.self, forKey: .backgroundBleed) ?? d.backgroundBleed,
            perPixelColor: try container.decodeIfPresent(Bool.self, forKey: .perPixelColor) ?? d.perPixelColor,
            maxFPS: try container.decodeIfPresent(Double.self, forKey: .maxFPS) ?? d.maxFPS,
            pauseOnLowPower: try container.decodeIfPresent(Bool.self, forKey: .pauseOnLowPower) ?? d.pauseOnLowPower,
            syncLockScreenWallpaper: try container.decodeIfPresent(Bool.self, forKey: .syncLockScreenWallpaper) ?? d.syncLockScreenWallpaper,
            ramCacheBudgetMB: try container.decodeIfPresent(Int.self, forKey: .ramCacheBudgetMB) ?? d.ramCacheBudgetMB,
            fontName: try container.decodeIfPresent(String.self, forKey: .fontName) ?? d.fontName
        )
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
