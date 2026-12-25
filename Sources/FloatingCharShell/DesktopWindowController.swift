import AppKit
import ColorSync
import CoreGraphics
import FloatingCharCore
import FloatingCharRenderer
import Metal
import QuartzCore

/// Per-display render payload supporting Mirror, Span (overlap), Separate wallpapers,
/// and compact `type2DArray` NV12/RGBA8 RAM frame banks.
public struct DisplayDrawPayload {
    public enum Source {
        case media(
            sourceTexture: MTLTexture,
            chromaTexture: MTLTexture?,
            sliceIndex: Int,
            sourceDisplaySize: CGSize?,
            maskTexture: MTLTexture?,
            maskSliceIndex: Int,
            maskSliceIndex1: Int,
            maskBlend: Float
        )
        case preset(BuiltInWallpaperPreset, time: Double)
    }

    public let source: Source
    public let viewportRegion: ViewportRegion
    public let framingViewportSize: CGSize?

    public init(
        sourceTexture: MTLTexture,
        chromaTexture: MTLTexture? = nil,
        sliceIndex: Int = 0,
        sourceDisplaySize: CGSize? = nil,
        maskTexture: MTLTexture? = nil,
        maskSliceIndex: Int = 0,
        maskSliceIndex1: Int? = nil,
        maskBlend: Float = 0,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil
    ) {
        self.source = .media(
            sourceTexture: sourceTexture,
            chromaTexture: chromaTexture,
            sliceIndex: sliceIndex,
            sourceDisplaySize: sourceDisplaySize,
            maskTexture: maskTexture,
            maskSliceIndex: maskSliceIndex,
            maskSliceIndex1: maskSliceIndex1 ?? maskSliceIndex,
            maskBlend: maskBlend
        )
        self.viewportRegion = viewportRegion
        self.framingViewportSize = framingViewportSize
    }

    public init(
        preset: BuiltInWallpaperPreset,
        time: Double,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil
    ) {
        self.source = .preset(preset, time: time)
        self.viewportRegion = viewportRegion
        self.framingViewportSize = framingViewportSize
    }
}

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
        // Double-buffered drawables cut unified memory footprint by 33% (~23-50 MB saved across monitors).
        metalLayer.maximumDrawableCount = 2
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

/// Lock-protected frame telemetry shared between Metal's completion thread and `@MainActor`,
/// eliminating per-frame `Task { @MainActor }` allocations on the playback hot path.
private final class TelemetryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlightCount = 0
    private var lastGPUMilliseconds: Double = 0
    private var presentTimestamps: [CFTimeInterval] = []
    private var lastPresentTime: CFTimeInterval = 0
    private var hasPendingDraw = false

    func canSubmit(maxInFlight: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlightCount < maxInFlight
    }

    func markPendingDraw(_ pending: Bool) {
        lock.lock()
        hasPendingDraw = pending
        lock.unlock()
    }

    func recordSubmit(now: CFTimeInterval) {
        lock.lock()
        inFlightCount += 1
        lastPresentTime = now
        presentTimestamps.append(now)
        if presentTimestamps.count > 240 {
            let cutoff = now - 1.5
            presentTimestamps.removeAll { $0 < cutoff }
        }
        lock.unlock()
    }

    func recordSubmitFailure() {
        lock.lock()
        inFlightCount = max(0, inFlightCount - 1)
        lock.unlock()
    }

    /// Returns `true` only when a coalesced pending draw should wake `@MainActor`.
    func recordCompleted(gpuMS: Double) -> Bool {
        lock.lock()
        inFlightCount = max(0, inFlightCount - 1)
        if gpuMS > 0 {
            lastGPUMilliseconds = lastGPUMilliseconds == 0
                ? gpuMS
                : (lastGPUMilliseconds * 0.75 + gpuMS * 0.25)
        }
        let shouldWake = hasPendingDraw && inFlightCount < DesktopWindowController.maxInFlightFrames
        lock.unlock()
        return shouldWake
    }

    func snapshot(now: CFTimeInterval) -> (gpuMS: Double, fps: Double) {
        lock.lock()
        defer { lock.unlock() }
        let gpuMS = lastGPUMilliseconds
        guard lastPresentTime > 0, now - lastPresentTime < 1.25 else {
            return (gpuMS, 0)
        }
        let cutoff = now - 1.0
        var count = 0
        for ts in presentTimestamps where ts >= cutoff {
            count += 1
        }
        return (gpuMS, Double(count))
    }

    func resetPending() {
        lock.lock()
        hasPendingDraw = false
        lock.unlock()
    }
}

/// Manages one borderless, click-through desktop `NSWindow` and layer-hosted `DesktopMetalView`
/// per enabled `NSScreen` with non-blocking in-flight frame coalescing and zero-alloc GPU telemetry.
@MainActor
public final class DesktopWindowController: NSObject {
    private final class ScreenEntry {
        var descriptor: DisplayDescriptor
        var spec: ScreenWindowSpec
        let window: NSWindow
        let metalView: DesktopMetalView
        var currentColorDepth: ColorDepth
        let passDescriptor: MTLRenderPassDescriptor

        init(descriptor: DisplayDescriptor, spec: ScreenWindowSpec, window: NSWindow, metalView: DesktopMetalView, colorDepth: ColorDepth) {
            self.descriptor = descriptor
            self.spec = spec
            self.window = window
            self.metalView = metalView
            self.currentColorDepth = colorDepth
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            self.passDescriptor = pass
        }
    }

    private let renderer: ASCIIRenderer
    private let framebufferOnly: Bool
    private var entries: [CGDirectDisplayID: ScreenEntry] = [:]
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    fileprivate nonisolated static let maxInFlightFrames = 2
    private let telemetry = TelemetryBox()
    private var pendingPayloads: [CGDirectDisplayID: DisplayDrawPayload] = [:]
    private var pendingConfig: ASCIIVisualConfig?

    // Real-time GPU & FPS telemetry (lock-backed, zero MainActor hops on hot path).
    public var lastGPUMilliseconds: Double {
        telemetry.snapshot(now: CACurrentMediaTime()).gpuMS
    }

    public var measuredFPS: Double {
        telemetry.snapshot(now: CACurrentMediaTime()).fps
    }

    /// Retains the most recently presented drawable texture per display (used by tests when `framebufferOnly == false`).
    internal private(set) var lastPresentedTextures: [CGDirectDisplayID: MTLTexture] = [:]

    public private(set) var connectedDisplays: [DisplayDescriptor] = []
    public private(set) var selectionConfig: DisplaySelectionConfig

    public var onScreensChanged: ((Set<CGDirectDisplayID>) -> Void)?
    public var onDisplaysChanged: (([DisplayDescriptor], Set<CGDirectDisplayID>) -> Void)?
    public var connectedDisplayIDs: Set<CGDirectDisplayID> {
        Set(entries.keys)
    }

    public var enabledDisplays: [DisplayDescriptor] {
        selectionConfig.enabledDisplays(from: connectedDisplays)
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

        let descriptorMap = Dictionary(uniqueKeysWithValues: discovered.map { ($0.displayID, $0) })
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
            pendingPayloads.removeValue(forKey: id)
        }

        for spec in diff.toUpdate {
            guard let entry = entries[spec.displayID] else { continue }
            if let desc = descriptorMap[spec.displayID] {
                entry.descriptor = desc
            }
            entry.spec = spec
            entry.window.setFrame(spec.frame, display: false)
            entry.window.level = NSWindow.Level(rawValue: spec.windowLevel)
            entry.window.ignoresMouseEvents = spec.ignoresMouseEvents
            entry.window.collectionBehavior = NSWindow.CollectionBehavior(rawValue: spec.collectionBehaviorRawValue)
            entry.metalView.updateGeometry(frame: spec.frame, backingScaleFactor: spec.backingScaleFactor)
        }

        for spec in diff.toAdd {
            guard let desc = descriptorMap[spec.displayID] else { continue }
            let entry = makeEntry(descriptor: desc, spec: spec, colorDepth: .tenBit)
            entries[spec.displayID] = entry
            entry.window.orderFrontRegardless()
        }

        let activeIDs = connectedDisplayIDs
        if !diff.toAdd.isEmpty || !diff.toUpdate.isEmpty || !diff.toRemove.isEmpty {
            let summary = entries.values.map {
                "\($0.descriptor.name)(id=\($0.descriptor.displayID), \(Int($0.metalView.metalLayer.drawableSize.width))x\(Int($0.metalView.metalLayer.drawableSize.height)))"
            }.joined(separator: ", ")
            FCLog.info("Display", "Reconciled screens (+\(diff.toAdd.count) ~\(diff.toUpdate.count) -\(diff.toRemove.count)): [\(summary)]")
        }
        onScreensChanged?(activeIDs)
        onDisplaysChanged?(discovered, activeIDs)
    }

    /// Convenience single-texture draw (mirrors across all targeted displays).
    public func draw(
        sourceTexture: MTLTexture,
        config: ASCIIVisualConfig,
        activeDisplayIDs: Set<CGDirectDisplayID>? = nil,
        waitUntilCompleted: Bool = false
    ) {
        draw(
            payloadForDisplay: { _ in DisplayDrawPayload(sourceTexture: sourceTexture) },
            config: config,
            activeDisplayIDs: activeDisplayIDs,
            waitUntilCompleted: waitUntilCompleted
        )
    }

    /// Draws per-display payloads (supporting Mirror, Span/Overlap, and Separate wallpapers).
    public func draw(
        payloadForDisplay: (DisplayDescriptor) -> DisplayDrawPayload?,
        config: ASCIIVisualConfig,
        activeDisplayIDs: Set<CGDirectDisplayID>? = nil,
        waitUntilCompleted: Bool = false
    ) {
        var resolved: [CGDirectDisplayID: DisplayDrawPayload] = [:]
        for (displayID, entry) in entries {
            if let active = activeDisplayIDs, !active.contains(displayID) {
                continue
            }
            if let payload = payloadForDisplay(entry.descriptor) {
                resolved[displayID] = payload
            }
        }
        if resolved.isEmpty {
            if entries.isEmpty {
                FCLog.warn("Renderer", "draw() called with zero active display windows")
            }
            return
        }

        if !waitUntilCompleted && !telemetry.canSubmit(maxInFlight: Self.maxInFlightFrames) {
            for (id, payload) in resolved {
                pendingPayloads[id] = payload
            }
            pendingConfig = config
            telemetry.markPendingDraw(true)
            return
        }

        submit(payloads: resolved, config: config, waitUntilCompleted: waitUntilCompleted)
    }

    private func submit(
        payloads: [CGDirectDisplayID: DisplayDrawPayload],
        config: ASCIIVisualConfig,
        waitUntilCompleted: Bool
    ) {
        let targetFormat = ASCIIRenderer.pixelFormat(for: config.colorDepth)
        let now = CACurrentMediaTime()
        let box = telemetry

        for (displayID, payload) in payloads {
            guard let entry = entries[displayID] else { continue }
            if entry.currentColorDepth != config.colorDepth {
                entry.metalView.applyColorDepth(config.colorDepth)
                entry.currentColorDepth = config.colorDepth
            }
            guard let drawable = entry.metalView.metalLayer.nextDrawable() else {
                continue
            }

            let passDescriptor = entry.passDescriptor
            passDescriptor.colorAttachments[0].texture = drawable.texture

            box.recordSubmit(now: now)
            if !framebufferOnly {
                lastPresentedTextures[displayID] = drawable.texture
            }
            do {
                let onComplete: @Sendable (Double) -> Void = { [weak self] gpuMS in
                    if box.recordCompleted(gpuMS: gpuMS) {
                        Task { @MainActor [weak self] in
                            self?.flushPendingDrawIfNeeded()
                        }
                    }
                }
                switch payload.source {
                case let .media(
                    sourceTexture, chromaTexture, sliceIndex, sourceDisplaySize,
                    maskTexture, maskSliceIndex, maskSliceIndex1, maskBlend
                ):
                    try renderer.render(
                        sourceTexture: sourceTexture,
                        chromaTexture: chromaTexture,
                        sliceIndex: sliceIndex,
                        sourceDisplaySize: sourceDisplaySize,
                        maskTexture: maskTexture,
                        maskSliceIndex: maskSliceIndex,
                        maskSliceIndex1: maskSliceIndex1,
                        maskBlend: maskBlend,
                        renderPassDescriptor: passDescriptor,
                        drawable: drawable,
                        viewportSize: entry.metalView.metalLayer.drawableSize,
                        backingScaleFactor: entry.spec.backingScaleFactor,
                        outputPixelFormat: targetFormat,
                        viewportRegion: payload.viewportRegion,
                        framingViewportSize: payload.framingViewportSize,
                        config: config,
                        waitUntilCompleted: waitUntilCompleted,
                        completion: onComplete
                    )
                case let .preset(preset, time):
                    try renderer.renderProcedural(
                        preset: preset,
                        time: time,
                        renderPassDescriptor: passDescriptor,
                        drawable: drawable,
                        viewportSize: entry.metalView.metalLayer.drawableSize,
                        backingScaleFactor: entry.spec.backingScaleFactor,
                        outputPixelFormat: targetFormat,
                        viewportRegion: payload.viewportRegion,
                        framingViewportSize: payload.framingViewportSize,
                        config: config,
                        waitUntilCompleted: waitUntilCompleted,
                        completion: onComplete
                    )
                }
            } catch {
                box.recordSubmitFailure()
                FCLog.error("Renderer", "render() failed on display \(displayID): \(error.localizedDescription)")
            }
            passDescriptor.colorAttachments[0].texture = nil
        }
    }

    private func flushPendingDrawIfNeeded() {
        guard telemetry.canSubmit(maxInFlight: Self.maxInFlightFrames),
              let nextConfig = pendingConfig,
              !pendingPayloads.isEmpty else {
            return
        }
        let nextPayloads = pendingPayloads
        pendingPayloads.removeAll()
        pendingConfig = nil
        telemetry.markPendingDraw(false)
        submit(payloads: nextPayloads, config: nextConfig, waitUntilCompleted: false)
    }

    public func closeAll() {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        pendingPayloads.removeAll()
        pendingConfig = nil
        telemetry.resetPending()
        lastPresentedTextures.removeAll()
        for entry in entries.values {
            entry.passDescriptor.colorAttachments[0].texture = nil
            entry.window.orderOut(nil)
            entry.window.close()
        }
        entries.removeAll()
    }

    private func makeEntry(descriptor: DisplayDescriptor, spec: ScreenWindowSpec, colorDepth: ColorDepth) -> ScreenEntry {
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
        return ScreenEntry(descriptor: descriptor, spec: spec, window: window, metalView: metalView, colorDepth: colorDepth)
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
