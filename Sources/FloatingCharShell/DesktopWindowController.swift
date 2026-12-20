import AppKit
import ColorSync
import CoreGraphics
import FloatingCharCore
import FloatingCharRenderer
import Metal
import QuartzCore

/// Layer-hosted `NSView` backed directly by a triple-buffered `CAMetalLayer`.
/// Unlike `MTKView.currentDrawable` (which caches a single zombie drawable when `isPaused = true`),
/// calling `metalLayer.nextDrawable()` acquires a fresh drawable on every on-demand render pass.
@MainActor
final class DesktopMetalView: NSView {
    let metalLayer = CAMetalLayer()

    override var isOpaque: Bool { true }

    init(
        frame: CGRect,
        device: MTLDevice,
        backingScaleFactor: CGFloat,
        colorDepth: ColorDepth,
        framebufferOnly: Bool
    ) {
        super.init(frame: frame)
        let scale = max(1.0, backingScaleFactor)
        metalLayer.device = device
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.displaySyncEnabled = true
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = framebufferOnly
        metalLayer.contentsScale = scale
        metalLayer.frame = CGRect(origin: .zero, size: frame.size)
        metalLayer.drawableSize = CGSize(width: frame.width * scale, height: frame.height * scale)
        applyColorDepth(colorDepth)

        self.layer = metalLayer
        self.wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func updateGeometry(frame: CGRect, backingScaleFactor: CGFloat) {
        let scale = max(1.0, backingScaleFactor)
        self.frame = CGRect(origin: .zero, size: frame.size)
        metalLayer.frame = CGRect(origin: .zero, size: frame.size)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: frame.width * scale, height: frame.height * scale)
    }

    func applyColorDepth(_ depth: ColorDepth) {
        metalLayer.pixelFormat = ASCIIRenderer.pixelFormat(for: depth)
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

/// Manages one borderless, click-through desktop `NSWindow` and layer-hosted `DesktopMetalView`
/// per `NSScreen` with non-blocking in-flight frame coalescing.
@MainActor
public final class DesktopWindowController: NSObject {
    private final class ScreenEntry {
        var spec: ScreenWindowSpec
        let window: NSWindow
        let metalView: DesktopMetalView
        var currentColorDepth: ColorDepth

        init(spec: ScreenWindowSpec, window: NSWindow, metalView: DesktopMetalView, colorDepth: ColorDepth) {
            self.spec = spec
            self.window = window
            self.metalView = metalView
            self.currentColorDepth = colorDepth
        }
    }

    private struct PendingDraw {
        let sourceTexture: MTLTexture
        let config: ASCIIVisualConfig
        let activeDisplayIDs: Set<CGDirectDisplayID>?
    }

    private let renderer: ASCIIRenderer
    private let framebufferOnly: Bool
    private var entries: [CGDirectDisplayID: ScreenEntry] = [:]
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    private static let maxInFlightFrames = 2
    private var inFlightCount = 0
    private var pendingDraw: PendingDraw?

    /// Retains the most recently presented drawable texture per display (used by tests when `framebufferOnly == false`).
    internal private(set) var lastPresentedTextures: [CGDirectDisplayID: MTLTexture] = [:]

    public private(set) var connectedDisplays: [DisplayDescriptor] = []
    public private(set) var selectionConfig: DisplaySelectionConfig

    public var onScreensChanged: ((Set<CGDirectDisplayID>) -> Void)?
    public var onDisplaysChanged: (([DisplayDescriptor], Set<CGDirectDisplayID>) -> Void)?
    public var connectedDisplayIDs: Set<CGDirectDisplayID> {
        Set(entries.keys)
    }

    public init(
        renderer: ASCIIRenderer,
        selectionConfig: DisplaySelectionConfig = DisplaySelectionConfig(),
        framebufferOnly: Bool = true
    ) {
        self.renderer = renderer
        self.selectionConfig = selectionConfig
        self.framebufferOnly = framebufferOnly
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

    public func updateDisplaySelection(_ config: DisplaySelectionConfig) {
        guard selectionConfig != config else { return }
        selectionConfig = config
        reconcileScreens()
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Reconciles live `NSWindow` instances against currently attached `NSScreen`s
    /// filtered by `selectionConfig` (automatic = all displays, manual = selected UUIDs).
    public func reconcileScreens() {
        let mainID = CGMainDisplayID()
        let discovered: [DisplayDescriptor] = NSScreen.screens.compactMap { screen in
            guard let id = Self.displayID(for: screen) else { return nil }
            let uuid = Self.displayUUID(for: id)
            return DisplayDescriptor(
                displayID: id,
                uuid: uuid,
                name: screen.localizedName,
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor,
                isMain: id == mainID
            )
        }.sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
            return lhs.displayID < rhs.displayID
        }
        connectedDisplays = discovered

        let enabled = selectionConfig.enabledDisplays(from: discovered)
        let specs = enabled.map { descriptor in
            ScreenWindowSpec(
                displayID: descriptor.displayID,
                frame: descriptor.frame,
                backingScaleFactor: descriptor.backingScaleFactor
            )
        }

        let existingSpecs = entries.mapValues(\.spec)
        let diff = ScreenReconciliationDiff.compute(existing: existingSpecs, current: specs)

        for id in diff.toRemove {
            entries[id]?.window.orderOut(nil)
            entries[id]?.window.close()
            entries.removeValue(forKey: id)
            lastPresentedTextures.removeValue(forKey: id)
        }

        for spec in diff.toUpdate {
            guard let entry = entries[spec.displayID] else { continue }
            entry.spec = spec
            entry.window.setFrame(spec.frame, display: false)
            entry.window.level = NSWindow.Level(rawValue: spec.windowLevel)
            entry.window.ignoresMouseEvents = spec.ignoresMouseEvents
            entry.window.collectionBehavior = NSWindow.CollectionBehavior(rawValue: spec.collectionBehaviorRawValue)
            entry.metalView.updateGeometry(frame: spec.frame, backingScaleFactor: spec.backingScaleFactor)
        }

        for spec in diff.toAdd {
            let entry = makeEntry(for: spec, colorDepth: .tenBit)
            entries[spec.displayID] = entry
            entry.window.orderFrontRegardless()
        }

        let activeIDs = connectedDisplayIDs
        onScreensChanged?(activeIDs)
        onDisplaysChanged?(discovered, activeIDs)
    }

    /// Explicitly triggers a non-blocking, Retina-aware draw on each targeted display.
    /// Acquires a fresh `CAMetalDrawable` via `metalLayer.nextDrawable()` on every draw pass.
    public func draw(
        sourceTexture: MTLTexture,
        config: ASCIIVisualConfig,
        activeDisplayIDs: Set<CGDirectDisplayID>? = nil,
        waitUntilCompleted: Bool = false
    ) {
        if !waitUntilCompleted && inFlightCount >= Self.maxInFlightFrames {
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
                entry.metalView.applyColorDepth(config.colorDepth)
                entry.currentColorDepth = config.colorDepth
            }
            guard let drawable = entry.metalView.metalLayer.nextDrawable() else {
                continue
            }

            let passDescriptor = MTLRenderPassDescriptor()
            passDescriptor.colorAttachments[0].texture = drawable.texture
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
            lastPresentedTextures[displayID] = drawable.texture
            do {
                try renderer.render(
                    sourceTexture: sourceTexture,
                    renderPassDescriptor: passDescriptor,
                    drawable: drawable,
                    viewportSize: entry.metalView.metalLayer.drawableSize,
                    backingScaleFactor: entry.spec.backingScaleFactor,
                    outputPixelFormat: targetFormat,
                    config: config,
                    waitUntilCompleted: waitUntilCompleted,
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
        lastPresentedTextures.removeAll()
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

        let metalView = DesktopMetalView(
            frame: spec.frame,
            device: renderer.device,
            backingScaleFactor: spec.backingScaleFactor,
            colorDepth: colorDepth,
            framebufferOnly: framebufferOnly
        )
        metalView.autoresizingMask = [.width, .height]

        window.contentView = metalView
        return ScreenEntry(spec: spec, window: window, metalView: metalView, colorDepth: colorDepth)
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func displayUUID(for displayID: CGDirectDisplayID) -> String {
        if let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let string = CFUUIDCreateString(nil, uuidRef) as String? {
            return string
        }
        return String(displayID)
    }
}
