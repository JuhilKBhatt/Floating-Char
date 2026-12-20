import AppKit
import CoreGraphics
import FloatingCharCore
import FloatingCharRenderer
import Metal
import MetalKit
import QuartzCore

/// Manages one borderless, click-through desktop `NSWindow` and on-demand 10-bit/16-bit
/// `MTKView` per `NSScreen` with non-blocking in-flight frame coalescing.
@MainActor
public final class DesktopWindowController: NSObject {
    private final class ScreenEntry {
        var spec: ScreenWindowSpec
        let window: NSWindow
        let mtkView: MTKView
        var currentColorDepth: ColorDepth

        init(spec: ScreenWindowSpec, window: NSWindow, mtkView: MTKView, colorDepth: ColorDepth) {
            self.spec = spec
            self.window = window
            self.mtkView = mtkView
            self.currentColorDepth = colorDepth
        }
    }

    private struct PendingDraw {
        let sourceTexture: MTLTexture
        let config: ASCIIVisualConfig
        let activeDisplayIDs: Set<CGDirectDisplayID>?
    }

    private let renderer: ASCIIRenderer
    private var entries: [CGDirectDisplayID: ScreenEntry] = [:]
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    private static let maxInFlightFrames = 2
    private var inFlightCount = 0
    private var pendingDraw: PendingDraw?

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
            let entry = makeEntry(for: spec, colorDepth: .tenBit)
            entries[spec.displayID] = entry
            entry.window.orderFrontRegardless()
        }

        onScreensChanged?(connectedDisplayIDs)
    }

    /// Explicitly triggers a non-blocking, Retina-aware draw on each visible display.
    /// When `maxInFlightFrames` is already active (e.g., rapid 120 Hz slider drags),
    /// coalesces into `pendingDraw` so `MTKView.currentDrawable` never freezes the UI.
    public func draw(
        sourceTexture: MTLTexture,
        config: ASCIIVisualConfig,
        activeDisplayIDs: Set<CGDirectDisplayID>? = nil
    ) {
        if inFlightCount >= Self.maxInFlightFrames {
            pendingDraw = PendingDraw(
                sourceTexture: sourceTexture,
                config: config,
                activeDisplayIDs: activeDisplayIDs
            )
            return
        }

        let targetFormat = ASCIIRenderer.pixelFormat(for: config.colorDepth)
        var submitted = 0

        for (displayID, entry) in entries {
            if let active = activeDisplayIDs, !active.contains(displayID) {
                continue
            }
            if entry.currentColorDepth != config.colorDepth {
                applyColorDepth(config.colorDepth, to: entry.mtkView)
                entry.currentColorDepth = config.colorDepth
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

            inFlightCount += 1
            submitted += 1
            do {
                try renderer.render(
                    sourceTexture: sourceTexture,
                    renderPassDescriptor: passDescriptor,
                    drawable: drawable,
                    viewportSize: entry.mtkView.drawableSize,
                    backingScaleFactor: entry.spec.backingScaleFactor,
                    outputPixelFormat: targetFormat,
                    config: config,
                    waitUntilCompleted: false,
                    completion: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.handleFrameCompleted()
                        }
                    }
                )
            } catch {
                inFlightCount = max(0, inFlightCount - 1)
                submitted = max(0, submitted - 1)
            }
        }

        if submitted == 0 {
            pendingDraw = nil
        }
    }

    private func handleFrameCompleted() {
        inFlightCount = max(0, inFlightCount - 1)
        if inFlightCount < Self.maxInFlightFrames, let next = pendingDraw {
            pendingDraw = nil
            draw(
                sourceTexture: next.sourceTexture,
                config: next.config,
                activeDisplayIDs: next.activeDisplayIDs
            )
        }
    }

    public func closeAll() {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        pendingDraw = nil
        for entry in entries.values {
            entry.window.orderOut(nil)
            entry.window.close()
        }
        entries.removeAll()
    }

    private func makeEntry(for spec: ScreenWindowSpec, colorDepth: ColorDepth) -> ScreenEntry {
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
        mtkView.framebufferOnly = true
        // Strictly on-demand rendering: static photos draw once and sit at 0% idle CPU/GPU.
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.drawableSize = CGSize(
            width: spec.frame.width * spec.backingScaleFactor,
            height: spec.frame.height * spec.backingScaleFactor
        )
        applyColorDepth(colorDepth, to: mtkView)

        window.contentView = mtkView
        return ScreenEntry(spec: spec, window: window, mtkView: mtkView, colorDepth: colorDepth)
    }

    private func applyColorDepth(_ depth: ColorDepth, to mtkView: MTKView) {
        mtkView.colorPixelFormat = ASCIIRenderer.pixelFormat(for: depth)
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.allowsNextDrawableTimeout = true
            switch depth {
            case .tenBit:
                metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
                metalLayer.wantsExtendedDynamicRangeContent = false
            case .sixteenBitHDR:
                metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedDisplayP3)
                metalLayer.wantsExtendedDynamicRangeContent = true
            case .eightBit:
                metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                metalLayer.wantsExtendedDynamicRangeContent = false
            }
        }
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
