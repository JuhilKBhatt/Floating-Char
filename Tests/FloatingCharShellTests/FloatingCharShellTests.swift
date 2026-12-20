import AppKit
import CoreGraphics
import FloatingCharCore
import Testing
@testable import FloatingCharShell

@Suite("FloatingCharShell Tests")
struct FloatingCharShellTests {
    @Test("ScreenWindowSpec applies desktop window level, click-through, and Space pinning")
    func desktopWindowSpecDefaults() {
        let spec = ScreenWindowSpec(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0
        )
        #expect(spec.windowLevel == Int(CGWindowLevelForKey(.desktopWindow)))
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
            // Ignored: own process
            WindowInfoRecord(ownerPID: ownPID, layer: 0, alpha: 1.0, bounds: screen),
            // Ignored: desktop / dock / overlay layer
            WindowInfoRecord(ownerPID: 100, layer: -2147483623, alpha: 1.0, bounds: screen),
            // Ignored: translucent overlay
            WindowInfoRecord(ownerPID: 101, layer: 0, alpha: 0.4, bounds: screen),
            // Ignored: tiny utility window
            WindowInfoRecord(ownerPID: 102, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 40, height: 40))
        ]
        #expect(OcclusionWindowFilter.occludedDisplayIDs(displayBounds: [1: screen], records: records, ownPID: ownPID).isEmpty)

        // Adding a maximized normal app window occludes display 1.
        var withApp = records
        withApp.append(WindowInfoRecord(ownerPID: 200, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 980, height: 1000)))
        let occluded = OcclusionWindowFilter.occludedDisplayIDs(displayBounds: [1: screen], records: withApp, ownPID: ownPID)
        #expect(occluded == [1])

        // Wire into PlaybackGovernor -> pauses animated playback when all displays are occluded.
        var gov = PlaybackGovernor(inputs: GovernorInputs(
            mediaKind: .video,
            connectedDisplayIDs: [1]
        ))
        #expect(gov.decision.shouldAnimate)
        gov.inputs.occludedDisplayIDs = occluded
        #expect(!gov.decision.shouldAnimate)
        #expect(gov.decision.pauseReasons == [.allDisplaysOccluded])
    }
}
