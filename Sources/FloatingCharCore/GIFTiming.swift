import Foundation

/// Normalizes animated GIF frame delays according to standard browser/ImageIO conventions.
public enum GIFTiming {
    /// Minimum delay before a frame is treated as broken/zero-delay and clamped.
    public static let minimumThreshold: TimeInterval = 0.02
    /// Fallback duration applied when a frame delay is missing, invalid, or below `minimumThreshold`.
    public static let defaultDelay: TimeInterval = 0.10

    /// Prefers `unclampedDelay` (from `kCGImagePropertyGIFUnclampedDelayTime`) over
    /// `clampedDelay` (`kCGImagePropertyGIFDelayTime`), clamping delays `< 0.02s` to `0.10s`.
    public static func normalizedDelay(
        unclampedDelay: TimeInterval?,
        clampedDelay: TimeInterval?
    ) -> TimeInterval {
        let candidate: TimeInterval?
        if let unclamped = unclampedDelay, unclamped.isFinite, unclamped > 0 {
            candidate = unclamped
        } else if let clamped = clampedDelay, clamped.isFinite, clamped > 0 {
            candidate = clamped
        } else {
            candidate = nil
        }

        guard let value = candidate, value >= minimumThreshold else {
            return defaultDelay
        }
        return value
    }
}
