import AppKit
import CoreGraphics
import FloatingCharCore
import Foundation

/// Lightweight snapshot of a window entry from `CGWindowListCopyWindowInfo`.
public struct WindowInfoRecord: Equatable, Sendable {
    public let ownerPID: pid_t
    public let layer: Int
    public let alpha: Double
    public let bounds: CGRect

    public init(ownerPID: pid_t, layer: Int, alpha: Double, bounds: CGRect) {
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.bounds = bounds
    }
}

/// Filters on-screen window metadata to standard application windows relevant for occlusion checks.
public enum OcclusionWindowFilter {
    /// Converts an AppKit bottom-left `visibleFrame` into Quartz top-left coordinates
    /// matching `CGWindowListCopyWindowInfo` (excluding Menu Bar and Dock).
    public static func quartzVisibleBounds(
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: visibleFrame.minX,
            y: primaryScreenHeight - visibleFrame.maxY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    /// Excludes desktop/background/dock layers, our own app windows, nearly transparent overlays,
    /// and tiny menu/status items.
    public static func occludingFrames(
        from records: [WindowInfoRecord],
        ownPID: pid_t
    ) -> [CGRect] {
        records.compactMap { record in
            guard record.ownerPID != ownPID else { return nil }
            guard record.layer == 0 else { return nil }
            guard record.alpha >= 0.9 else { return nil }
            guard record.bounds.width >= 100, record.bounds.height >= 100 else { return nil }
            return record.bounds
        }
    }

    /// Computes which display IDs have `>= threshold` occlusion in Quartz display coordinates.
    public static func occludedDisplayIDs(
        displayBounds: [CGDirectDisplayID: CGRect],
        records: [WindowInfoRecord],
        ownPID: pid_t,
        threshold: Double = OcclusionCalculator.defaultThreshold
    ) -> Set<CGDirectDisplayID> {
        let frames = occludingFrames(from: records, ownPID: ownPID)
        guard !frames.isEmpty else { return [] }

        var occluded = Set<CGDirectDisplayID>()
        for (id, rect) in displayBounds {
            if OcclusionCalculator.isDisplayOccluded(
                screenFrame: rect,
                windowFrames: frames,
                threshold: threshold
            ) {
                occluded.insert(id)
            }
        }
        return occluded
    }
}

/// Monitors display sleep/wake, screen lock/unlock, Low Power Mode, and 1 Hz desktop occlusion.
@MainActor
public final class SystemMonitor {
    public struct State: Equatable, Sendable {
        public var isDisplayAsleep: Bool = false
        public var isScreenLocked: Bool = false
        public var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
        public var occludedDisplayIDs: Set<CGDirectDisplayID> = []
    }

    public private(set) var state = State()
    public var onChange: ((State) -> Void)?

    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var powerObserver: NSObjectProtocol?
    private var occlusionTimer: Timer?
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private var trackedDisplayIDs: Set<CGDirectDisplayID> = []

    public init() {}

    public func start(trackedDisplayIDs: Set<CGDirectDisplayID>) {
        self.trackedDisplayIDs = trackedDisplayIDs
        stop()

        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.update { $0.isDisplayAsleep = true } }
        })
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.update { $0.isDisplayAsleep = false } }
        })
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isOcclusionPollingActive else { return }
                self.pollOcclusion()
            }
        })
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isOcclusionPollingActive else { return }
                self.pollOcclusion()
            }
        })

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(distCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.update { $0.isScreenLocked = true } }
        })
        distributedObservers.append(distCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.update { $0.isScreenLocked = false } }
        })

        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in self?.update { $0.isLowPowerMode = lowPower } }
        }

        state.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        pollOcclusion()
        setOcclusionPollingActive(true)
    }

    /// Enables or suspends background occlusion polling so idle static/paused states wake 0 times/sec.
    public func setOcclusionPollingActive(_ active: Bool) {
        if !active {
            occlusionTimer?.invalidate()
            occlusionTimer = nil
            return
        }
        guard occlusionTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollOcclusion() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        occlusionTimer = timer
    }

    public var isOcclusionPollingActive: Bool {
        occlusionTimer != nil
    }

    public func updateTrackedDisplays(_ ids: Set<CGDirectDisplayID>) {
        trackedDisplayIDs = ids
        pollOcclusion()
    }

    public func stop() {
        occlusionTimer?.invalidate()
        occlusionTimer = nil

        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for obs in distributedObservers { distCenter.removeObserver(obs) }
        distributedObservers.removeAll()

        if let obs = powerObserver {
            NotificationCenter.default.removeObserver(obs)
            powerObserver = nil
        }
    }

    /// Queries on-screen window bounds (no Screen Recording permission required).
    public func pollOcclusion() {
        guard !trackedDisplayIDs.isEmpty else {
            update { $0.occludedDisplayIDs = [] }
            return
        }

        let screens = NSScreen.screens
        let mainID = CGMainDisplayID()
        let primaryHeight = screens.first(where: { DesktopWindowController.displayID(for: $0) == mainID })?.frame.height
            ?? screens.first?.frame.height
            ?? 0
        var visibleBoundsByID: [CGDirectDisplayID: CGRect] = [:]
        visibleBoundsByID.reserveCapacity(screens.count)
        for screen in screens {
            if let id = DesktopWindowController.displayID(for: screen) {
                visibleBoundsByID[id] = OcclusionWindowFilter.quartzVisibleBounds(
                    visibleFrame: screen.visibleFrame,
                    primaryScreenHeight: primaryHeight
                )
            }
        }

        let displayBounds = Dictionary(uniqueKeysWithValues: trackedDisplayIDs.map { id in
            (id, visibleBoundsByID[id] ?? CGDisplayBounds(id))
        })

        let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let records = rawList.compactMap { dict -> WindowInfoRecord? in
            guard let pid = (dict[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                return nil
            }
            let alpha = (dict[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            return WindowInfoRecord(ownerPID: pid, layer: layer, alpha: alpha, bounds: rect)
        }

        let occluded = OcclusionWindowFilter.occludedDisplayIDs(
            displayBounds: displayBounds,
            records: records,
            ownPID: ownPID
        )
        update { $0.occludedDisplayIDs = occluded }
    }

    private func update(_ mutate: (inout State) -> Void) {
        var next = state
        mutate(&next)
        guard next != state else { return }
        state = next
        onChange?(next)
    }
}
