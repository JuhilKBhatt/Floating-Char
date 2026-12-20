import AppKit
import CoreGraphics
import FloatingCharCore
import FloatingCharRenderer
import Metal
import MetalKit

/// Manages one borderless, click-through desktop `NSWindow` and on-demand `MTKView` per `NSScreen`.
@MainActor
public final class DesktopWindowController: NSObject {
    private final class ScreenEntry {
        var spec: ScreenWindowSpec
        let window: NSWindow
        let mtkView: MTKView

        init(spec: ScreenWindowSpec, window: NSWindow, mtkView: MTKView) {
            self.spec = spec
            self.window = window
            self.mtkView = mtkView
        }
    }

    private let renderer: ASCIIRenderer
    private var entries: [CGDirectDisplayID: ScreenEntry] = [:]
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    public var onScreensChanged: ((Set<CGDirectDisplayID>) -> Void)?
    public var connectedDisplayIDs: Set<CGDirectDisplayID> {
        Set(entries.keys)
    }

    public init(renderer: ASCIIRenderer) {
        self.renderer = renderer
        super.init()
        reconcileScreens()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileScreens()
            }
        }
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Reconciles live `NSWindow` instances against currently attached `NSScreen`s.
    public func reconcileScreens() {
        let specs = NSScreen.screens.compactMap { screen -> ScreenWindowSpec? in
            guard let id = Self.displayID(for: screen) else { return nil }
            return ScreenWindowSpec(
                displayID: id,
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }

        let existingSpecs = entries.mapValues(\.spec)
        let diff = ScreenReconciliationDiff.compute(existing: existingSpecs, current: specs)

        for id in diff.toRemove {
            entries[id]?.window.orderOut(nil)
            entries[id]?.window.close()
            entries.removeValue(forKey: id)
        }

        for spec in diff.toUpdate {
            guard let entry = entries[spec.displayID] else { continue }
            entry.spec = spec
            entry.window.setFrame(spec.frame, display: false)
            entry.window.level = NSWindow.Level(rawValue: spec.windowLevel)
            entry.window.ignoresMouseEvents = spec.ignoresMouseEvents
            entry.window.collectionBehavior = NSWindow.CollectionBehavior(rawValue: spec.collectionBehaviorRawValue)
            entry.mtkView.drawableSize = CGSize(
                width: spec.frame.width * spec.backingScaleFactor,
                height: spec.frame.height * spec.backingScaleFactor
            )
        }

        for spec in diff.toAdd {
            let entry = makeEntry(for: spec)
            entries[spec.displayID] = entry
            entry.window.orderBack(nil)
        }

        onScreensChanged?(connectedDisplayIDs)
    }

    /// Explicitly triggers a single on-demand Metal draw on each visible display.
    public func draw(
        sourceTexture: MTLTexture,
        config: ASCIIVisualConfig,
        activeDisplayIDs: Set<CGDirectDisplayID>? = nil
    ) {
        for (displayID, entry) in entries {
            if let active = activeDisplayIDs, !active.contains(displayID) {
                continue
            }
            guard let passDescriptor = entry.mtkView.currentRenderPassDescriptor,
                  let drawable = entry.mtkView.currentDrawable else {
                continue
            }
            passDescriptor.colorAttachments[0].loadAction = .clear
            passDescriptor.colorAttachments[0].storeAction = .store
            passDescriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: config.backgroundColor.red,
                green: config.backgroundColor.green,
                blue: config.backgroundColor.blue,
                alpha: 1
            )

            try? renderer.render(
                sourceTexture: sourceTexture,
                renderPassDescriptor: passDescriptor,
                drawable: drawable,
                viewportSize: entry.mtkView.drawableSize,
                config: config,
                waitUntilCompleted: false
            )
        }
    }

    public func closeAll() {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        for entry in entries.values {
            entry.window.orderOut(nil)
            entry.window.close()
        }
        entries.removeAll()
    }

    private func makeEntry(for spec: ScreenWindowSpec) -> ScreenEntry {
        let window = NSWindow(
            contentRect: spec.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: spec.windowLevel)
        window.ignoresMouseEvents = spec.ignoresMouseEvents
        window.collectionBehavior = NSWindow.CollectionBehavior(rawValue: spec.collectionBehaviorRawValue)
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false

        let mtkView = MTKView(frame: CGRect(origin: .zero, size: spec.frame.size), device: renderer.device)
        mtkView.autoresizingMask = [.width, .height]
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        // Strictly on-demand rendering: static photos draw once and sit at 0% idle CPU/GPU.
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.drawableSize = CGSize(
            width: spec.frame.width * spec.backingScaleFactor,
            height: spec.frame.height * spec.backingScaleFactor
        )

        window.contentView = mtkView
        return ScreenEntry(spec: spec, window: window, mtkView: mtkView)
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
