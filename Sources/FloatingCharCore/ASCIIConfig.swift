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

/// Output coloring mode applied in the Metal ASCII shader.
public enum ColorMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case monochrome
    case tinted
    case fullColor
    case inverted

    public var displayName: String {
        switch self {
        case .monochrome: "Monochrome"
        case .tinted: "Tinted"
        case .fullColor: "Full Color"
        case .inverted: "Inverted"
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

/// Normalized linear/sRGB color value (0.0...1.0 per channel).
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
}

/// User-configurable visual and playback parameters for ASCII rendering.
public struct ASCIIVisualConfig: Equatable, Hashable, Codable, Sendable {
    public static let cellWidthRange: ClosedRange<Double> = 4...40
    public static let brightnessRange: ClosedRange<Double> = -0.5...0.5
    public static let contrastRange: ClosedRange<Double> = 0.25...3.0
    public static let gammaRange: ClosedRange<Double> = 0.25...3.0
    public static let fpsRange: ClosedRange<Double> = 1...30
    public static let defaultMaxFPS: Double = 30
    public static let lowPowerMaxFPS: Double = 15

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
    public var maxFPS: Double {
        didSet { maxFPS = maxFPS.clamped(to: Self.fpsRange) }
    }
    public var pauseOnLowPower: Bool
    public var fontName: String

    public init(
        ramp: CharacterRamp = .standard,
        cellWidth: Double = 10,
        colorMode: ColorMode = .tinted,
        scalingMode: ScalingMode = .fill,
        tintColor: RGBColor = .terminalGreen,
        backgroundColor: RGBColor = .black,
        brightness: Double = 0,
        contrast: Double = 1.1,
        gamma: Double = 1.0,
        maxFPS: Double = defaultMaxFPS,
        pauseOnLowPower: Bool = false,
        fontName: String = "Menlo-Regular"
    ) {
        if case .custom(let raw) = ramp, raw.isEmpty {
            self.ramp = .custom(CharacterRamp.standardCharacters)
        } else {
            self.ramp = ramp
        }
        self.cellWidth = cellWidth.clamped(to: Self.cellWidthRange)
        self.colorMode = colorMode
        self.scalingMode = scalingMode
        self.tintColor = tintColor
        self.backgroundColor = backgroundColor
        self.brightness = brightness.clamped(to: Self.brightnessRange)
        self.contrast = contrast.clamped(to: Self.contrastRange)
        self.gamma = gamma.clamped(to: Self.gammaRange)
        self.maxFPS = maxFPS.clamped(to: Self.fpsRange)
        self.pauseOnLowPower = pauseOnLowPower
        self.fontName = fontName.isEmpty ? "Menlo-Regular" : fontName
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
