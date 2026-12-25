import Foundation

/// Real-time GPU-generated ASCII wallpaper presets requiring zero bundled media files
/// and zero decoded frame RAM.
public enum BuiltInWallpaperPreset: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case sakuraTree
    case autumnGinkgo
    case midnightAurora
    case digitalRain

    public var id: String { rawValue }

    /// Stable numeric ID matching `proceduralCellCompute` in `ASCIIShader.metal`.
    public var shaderID: UInt32 {
        switch self {
        case .sakuraTree: 0
        case .autumnGinkgo: 1
        case .midnightAurora: 2
        case .digitalRain: 3
        }
    }

    public var displayName: String {
        switch self {
        case .sakuraTree: "Sakura Tree"
        case .autumnGinkgo: "Autumn Ginkgo"
        case .midnightAurora: "Midnight Aurora"
        case .digitalRain: "Digital Rain"
        }
    }

    public var shortName: String {
        switch self {
        case .sakuraTree: "Sakura"
        case .autumnGinkgo: "Ginkgo"
        case .midnightAurora: "Aurora"
        case .digitalRain: "Rain"
        }
    }

    public var subtitle: String {
        switch self {
        case .sakuraTree: "Swaying cherry blossoms & drifting petals"
        case .autumnGinkgo: "Golden foliage & autumn breeze"
        case .midnightAurora: "Flowing northern lights & starfield"
        case .digitalRain: "Cascading glowing ASCII rain trails"
        }
    }

    public var symbolName: String {
        switch self {
        case .sakuraTree: "leaf.fill"
        case .autumnGinkgo: "wind"
        case .midnightAurora: "sparkles"
        case .digitalRain: "chevron.left.forwardslash.chevron.right"
        }
    }

    /// Four-stop swatch gradient used in the preset picker UI (normalized sRGB hex values).
    public var previewColors: [RGBColor] {
        switch self {
        case .sakuraTree:
            [
                RGBColor(red: 0.16, green: 0.05, blue: 0.12),
                RGBColor(red: 0.68, green: 0.20, blue: 0.44),
                RGBColor(red: 0.98, green: 0.56, blue: 0.76),
                RGBColor(red: 1.00, green: 0.88, blue: 0.94)
            ]
        case .autumnGinkgo:
            [
                RGBColor(red: 0.14, green: 0.08, blue: 0.02),
                RGBColor(red: 0.58, green: 0.34, blue: 0.07),
                RGBColor(red: 0.94, green: 0.72, blue: 0.22),
                RGBColor(red: 1.00, green: 0.93, blue: 0.62)
            ]
        case .midnightAurora:
            [
                RGBColor(red: 0.03, green: 0.06, blue: 0.16),
                RGBColor(red: 0.10, green: 0.56, blue: 0.52),
                RGBColor(red: 0.18, green: 0.90, blue: 0.76),
                RGBColor(red: 0.62, green: 0.36, blue: 0.96)
            ]
        case .digitalRain:
            [
                RGBColor(red: 0.01, green: 0.06, blue: 0.02),
                RGBColor(red: 0.04, green: 0.38, blue: 0.14),
                RGBColor(red: 0.18, green: 0.88, blue: 0.36),
                RGBColor(red: 0.82, green: 1.00, blue: 0.86)
            ]
        }
    }

    /// Fixed 56-character glyph ramp whose exact indices are addressed by `proceduralCellCompute`.
    /// Layout:
    /// - `0`: `' '` (empty)
    /// - `1...10`: `|/\\:;!irvx` (directional bark & branches)
    /// - `11...32`: `.,'~-+*coeasunyYVX08%@` (foliage & blossom density, airy -> dense)
    /// - `33...42`: `.,'*~+ovyx` (falling petals & stars)
    /// - `43...52`: `-_~=.,/\\*o` (ground horizon & settled petals)
    /// - `53...55`: `#1:` (rain & accent glyphs)
    public static let proceduralGlyphRamp: String =
        " |/\\:;!irvx.,'~-+*coeasunyYVX08%@.,'*~+ovyx-_~=.,/\\*o#1:"
}
