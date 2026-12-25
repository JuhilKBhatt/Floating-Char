import CoreGraphics
import Foundation

/// Kind of loaded wallpaper media source.
public enum MediaKind: String, Equatable, Sendable {
    case photo
    case gif
    case video
    case preset

    public var isAnimated: Bool {
        self != .photo
    }
}

/// Ordered reasons why live wallpaper playback may be paused.
public enum PauseReason: String, CaseIterable, Equatable, Hashable, Sendable {
    case userPaused
    case displayAsleep
    case screenLocked
    case allDisplaysOccluded
    case lowPowerMode
    case noMediaLoaded

    public var displayLabel: String {
        switch self {
        case .userPaused: "Paused"
        case .displayAsleep: "Display Asleep"
        case .screenLocked: "Screen Locked"
        case .allDisplaysOccluded: "Desktop Covered"
        case .lowPowerMode: "Low Power Mode"
        case .noMediaLoaded: "No Media"
        }
    }
}

/// Resolved playback instruction emitted by `PlaybackGovernor`.
public struct PlaybackDecision: Equatable, Sendable {
    public let shouldAnimate: Bool
    public let effectiveFPS: Double
    public let pauseReasons: [PauseReason]

    public var isPaused: Bool { !shouldAnimate }

    public init(shouldAnimate: Bool, effectiveFPS: Double, pauseReasons: [PauseReason]) {
        self.shouldAnimate = shouldAnimate
        self.effectiveFPS = shouldAnimate ? max(0, effectiveFPS) : 0
        self.pauseReasons = pauseReasons
    }
}

/// Immutable snapshot of inputs consumed by `PlaybackGovernor`.
public struct GovernorInputs: Equatable, Sendable {
    public var mediaKind: MediaKind?
    public var isUserPaused: Bool
    public var isDisplayAsleep: Bool
    public var isScreenLocked: Bool
    public var isLowPowerMode: Bool
    public var pauseOnLowPower: Bool
    public var maxFPS: Double
    public var occludedDisplayIDs: Set<UInt32>
    public var connectedDisplayIDs: Set<UInt32>

    public init(
        mediaKind: MediaKind? = nil,
        isUserPaused: Bool = false,
        isDisplayAsleep: Bool = false,
        isScreenLocked: Bool = false,
        isLowPowerMode: Bool = false,
        pauseOnLowPower: Bool = false,
        maxFPS: Double = ASCIIVisualConfig.defaultMaxFPS,
        occludedDisplayIDs: Set<UInt32> = [],
        connectedDisplayIDs: Set<UInt32> = []
    ) {
        self.mediaKind = mediaKind
        self.isUserPaused = isUserPaused
        self.isDisplayAsleep = isDisplayAsleep
        self.isScreenLocked = isScreenLocked
        self.isLowPowerMode = isLowPowerMode
        self.pauseOnLowPower = pauseOnLowPower
        self.maxFPS = maxFPS.clamped(to: ASCIIVisualConfig.fpsRange)
        self.occludedDisplayIDs = occludedDisplayIDs
        self.connectedDisplayIDs = connectedDisplayIDs
    }
}

/// Pure battery, thermal, sleep, and occlusion state machine governing wallpaper playback.
public struct PlaybackGovernor: Equatable, Sendable {
    public var inputs: GovernorInputs

    public init(inputs: GovernorInputs = GovernorInputs()) {
        self.inputs = inputs
    }

    public var decision: PlaybackDecision {
        guard let mediaKind = inputs.mediaKind else {
            return PlaybackDecision(shouldAnimate: false, effectiveFPS: 0, pauseReasons: [.noMediaLoaded])
        }

        // Static photos render once and never keep playback timers alive.
        guard mediaKind.isAnimated else {
            let reasons = inputs.isUserPaused ? [PauseReason.userPaused] : []
            return PlaybackDecision(shouldAnimate: false, effectiveFPS: 0, pauseReasons: reasons)
        }

        var reasons: [PauseReason] = []
        if inputs.isUserPaused { reasons.append(.userPaused) }
        if inputs.isDisplayAsleep { reasons.append(.displayAsleep) }
        if inputs.isScreenLocked { reasons.append(.screenLocked) }
        if !inputs.connectedDisplayIDs.isEmpty &&
            inputs.connectedDisplayIDs.isSubset(of: inputs.occludedDisplayIDs) {
            reasons.append(.allDisplaysOccluded)
        }
        if inputs.isLowPowerMode && inputs.pauseOnLowPower {
            reasons.append(.lowPowerMode)
        }

        guard reasons.isEmpty else {
            return PlaybackDecision(shouldAnimate: false, effectiveFPS: 0, pauseReasons: reasons)
        }

        let cappedFPS = inputs.maxFPS.clamped(to: ASCIIVisualConfig.fpsRange)
        let effectiveFPS = inputs.isLowPowerMode
            ? min(cappedFPS, ASCIIVisualConfig.lowPowerMaxFPS)
            : cappedFPS

        return PlaybackDecision(shouldAnimate: true, effectiveFPS: effectiveFPS, pauseReasons: [])
    }

    /// Returns connected display IDs that are currently visible (not occluded).
    public var activeDisplayIDs: Set<UInt32> {
        inputs.connectedDisplayIDs.subtracting(inputs.occludedDisplayIDs)
    }
}

/// Pure geometric occlusion calculator using screen and window rectangles.
public enum OcclusionCalculator {
    public static let defaultThreshold: Double = 0.85

    /// Computes the fraction [0, 1] of `screenFrame` covered by the union/bounding coverage
    /// of the supplied on-screen window frames. Uses exact grid/strip decomposition (sweep-line
    /// over X intervals) so overlapping windows are never double-counted.
    public static func coverageFraction(screenFrame: CGRect, windowFrames: [CGRect]) -> Double {
        let screenArea = Double(screenFrame.width * screenFrame.height)
        guard screenArea > 0 else { return 0 }

        let clipped = windowFrames.compactMap { frame -> CGRect? in
            let inter = frame.intersection(screenFrame)
            guard !inter.isNull, !inter.isEmpty, inter.width > 0, inter.height > 0 else {
                return nil
            }
            return inter
        }
        guard !clipped.isEmpty else { return 0 }

        // Fast path: any single window covering >= 99.9% of the screen.
        for rect in clipped {
            let ratio = Double(rect.width * rect.height) / screenArea
            if ratio >= 0.999 {
                return 1.0
            }
        }

        // Exact union area via X-coordinate sweep line.
        var xs = Set<CGFloat>()
        xs.reserveCapacity(clipped.count * 2)
        for rect in clipped {
            xs.insert(rect.minX)
            xs.insert(rect.maxX)
        }
        let sortedX = xs.sorted()

        var coveredArea: Double = 0
        for i in 0..<(sortedX.count - 1) {
            let x0 = sortedX[i]
            let x1 = sortedX[i + 1]
            let stripWidth = Double(x1 - x0)
            guard stripWidth > 0 else { continue }

            var yIntervals: [(CGFloat, CGFloat)] = []
            for rect in clipped where rect.minX <= x0 && rect.maxX >= x1 {
                yIntervals.append((rect.minY, rect.maxY))
            }
            guard !yIntervals.isEmpty else { continue }

            yIntervals.sort { $0.0 < $1.0 }
            var currentStart = yIntervals[0].0
            var currentEnd = yIntervals[0].1
            var mergedHeight: Double = 0
            for interval in yIntervals.dropFirst() {
                if interval.0 <= currentEnd {
                    currentEnd = max(currentEnd, interval.1)
                } else {
                    mergedHeight += Double(currentEnd - currentStart)
                    currentStart = interval.0
                    currentEnd = interval.1
                }
            }
            mergedHeight += Double(currentEnd - currentStart)
            coveredArea += stripWidth * mergedHeight
        }

        return (coveredArea / screenArea).clamped(to: 0...1)
    }

    public static func isDisplayOccluded(
        screenFrame: CGRect,
        windowFrames: [CGRect],
        threshold: Double = defaultThreshold
    ) -> Bool {
        coverageFraction(screenFrame: screenFrame, windowFrames: windowFrames) >= threshold
    }
}
