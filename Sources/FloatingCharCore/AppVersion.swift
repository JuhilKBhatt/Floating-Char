import Foundation

/// Single source of truth for the Floating-Char marketing and build version.
public enum AppVersion {
    public static let marketing = "1.8.0"
    public static let build = "2026.12.23"
    public static var displayString: String { "Version \(marketing) (\(build))" }
}
