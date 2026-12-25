import Foundation

/// Real-time GPU-rendered ASCII wallpaper presets requiring zero external files
/// and minimal memory.
public enum BuiltInWallpaperPreset: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case sakuraTree
    case animeGirl
    case aurora
    case hondaFireblade

    public var id: String { rawValue }

    /// Stable numeric ID matching `ASCIIRenderer` and `proceduralCellCompute` in `ASCIIShader.metal`.
    public var shaderID: UInt32 {
        switch self {
        case .sakuraTree: 0
        case .animeGirl: 1
        case .aurora: 2
        case .hondaFireblade: 3
        }
    }

    public var displayName: String {
        switch self {
        case .sakuraTree: "Sakura Tree"
        case .animeGirl: "Anime Girl"
        case .aurora: "Aurora"
        case .hondaFireblade: "Honda Fireblade"
        }
    }

    public var shortName: String {
        switch self {
        case .sakuraTree: "Sakura"
        case .animeGirl: "Anime"
        case .aurora: "Aurora"
        case .hondaFireblade: "Fireblade"
        }
    }

    public var cardSubtitle: String {
        switch self {
        case .sakuraTree: "Cherry Blossom"
        case .animeGirl: "Blinking Portrait"
        case .aurora: "Northern Lights"
        case .hondaFireblade: "360° Superbike"
        }
    }

    public var subtitle: String {
        switch self {
        case .sakuraTree: "Swaying cherry blossoms & drifting petals"
        case .animeGirl: "Expressive anime portrait with natural blinking"
        case .aurora: "Flowing northern lights & starfield"
        case .hondaFireblade: "Spinning 3D Honda CBR1000RR-R Fireblade"
        }
    }

    public var symbolName: String {
        switch self {
        case .sakuraTree: "leaf.fill"
        case .animeGirl: "eye.fill"
        case .aurora: "sparkles"
        case .hondaFireblade: "flame.fill"
        }
    }

    /// Four-stop swatch gradient used in the preset picker UI (normalized sRGB values).
    public var previewColors: [RGBColor] {
        switch self {
        case .sakuraTree:
            [
                RGBColor(red: 0.16, green: 0.05, blue: 0.12),
                RGBColor(red: 0.68, green: 0.20, blue: 0.44),
                RGBColor(red: 0.98, green: 0.56, blue: 0.76),
                RGBColor(red: 1.00, green: 0.88, blue: 0.94)
            ]
        case .animeGirl:
            [
                RGBColor(red: 0.06, green: 0.04, blue: 0.14),
                RGBColor(red: 0.22, green: 0.18, blue: 0.48),
                RGBColor(red: 0.16, green: 0.76, blue: 0.94),
                RGBColor(red: 0.94, green: 0.56, blue: 0.82)
            ]
        case .aurora:
            [
                RGBColor(red: 0.03, green: 0.06, blue: 0.16),
                RGBColor(red: 0.10, green: 0.56, blue: 0.52),
                RGBColor(red: 0.18, green: 0.90, blue: 0.76),
                RGBColor(red: 0.62, green: 0.36, blue: 0.96)
            ]
        case .hondaFireblade:
            [
                RGBColor(red: 0.10, green: 0.04, blue: 0.12),
                RGBColor(red: 0.08, green: 0.24, blue: 0.72),
                RGBColor(red: 0.86, green: 0.12, blue: 0.16),
                RGBColor(red: 0.96, green: 0.96, blue: 0.98)
            ]
        }
    }

    /// Pure deterministic eyelid closure factor (`0.0` = open, `1.0` = closed) for the blinking
    /// Anime Girl portrait. Blinks once every `3.8s` for `~0.24s`, with a natural double-blink
    /// on every third cycle.
    public static func animeBlinkClosedFactor(at time: Double) -> Double {
        let cyclePeriod = 3.8
        let safeTime = max(0.0, time)
        let cycleIndex = Int(floor(safeTime / cyclePeriod))
        let local = safeTime - Double(cycleIndex) * cyclePeriod

        // Primary blink centered near 3.65s inside each 3.8s cycle.
        let primary = blinkPulse(local: local, start: 3.53, duration: 0.24)
        // Quick natural double-blink on every 3rd cycle.
        let secondary: Double = (cycleIndex % 3 == 2)
            ? blinkPulse(local: local, start: 3.16, duration: 0.20)
            : 0.0
        return max(primary, secondary)
    }

    private static func blinkPulse(local: Double, start: Double, duration: Double) -> Double {
        guard local >= start && local <= start + duration else { return 0.0 }
        let u = (local - start) / duration
        // Smooth raised-sine pulse peaking at 1.0 at mid-blink.
        return sin(u * .pi)
    }

    /// Fixed 56-character glyph ramp whose exact indices are addressed by `proceduralCellCompute`.
    /// Layout:
    /// - `0`: `' '` (empty)
    /// - `1...10`: `|/\\:;!irvx` (directional bark & branches)
    /// - `11...32`: `.,'~-+*coeasunyYVX08%@` (foliage & blossom density, airy -> dense)
    /// - `33...42`: `.,'*~+ovyx` (falling petals & stars)
    /// - `43...52`: `-_~=.,/\\*o` (ground horizon & settled petals)
    /// - `53...55`: `#1:` (accents)
    public static let proceduralGlyphRamp: String =
        " |/\\:;!irvx.,'~-+*coeasunyYVX08%@.,'*~+ovyx-_~=.,/\\*o#1:"
}
