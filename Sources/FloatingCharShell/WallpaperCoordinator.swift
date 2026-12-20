import AppKit
import Combine
import FloatingCharCore
import FloatingCharMedia
import FloatingCharRenderer
import Foundation
import Metal
import QuartzCore

private struct SendableTexture: @unchecked Sendable {
    let texture: MTLTexture
}

private struct SendableDevice: @unchecked Sendable {
    let device: MTLDevice
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    var onTick: (() -> Void)?

    @objc func step() {
        onTick?()
    }
}

/// Encapsulates media decoding state for either the shared primary wallpaper or one display override.
@MainActor
private final class MediaSession {
    var url: URL?
    var kind: MediaKind?
    var detailText: String = ""
    var staticTexture: MTLTexture?
    var gifActor: GIFDecodeActor?
    var currentGIFTexture: MTLTexture?
    var nextGIFFrameDeadline: TimeInterval = 0
    var isDecodingGIFFrame = false
    var videoProvider: VideoFrameProvider?
    var scopedURL: URL?

    var currentTexture: MTLTexture? {
        staticTexture ?? currentGIFTexture ?? videoProvider?.currentTexture
    }

    func pause() {
        videoProvider?.pause()
    }

    func playIfVideo() {
        videoProvider?.play()
    }

    func replay() {
        if let videoProvider {
            videoProvider.replayFromStart()
        } else if let gifActor {
            nextGIFFrameDeadline = 0
            Task { await gifActor.reset() }
        }
    }

    func release() {
        videoProvider?.stop()
        videoProvider = nil
        gifActor = nil
        isDecodingGIFFrame = false
        currentGIFTexture = nil
        staticTexture = nil
        nextGIFFrameDeadline = 0
        url = nil
        kind = nil
        detailText = ""
    }

    func stopScopedAccess() {
        if let scoped = scopedURL {
            scoped.stopAccessingSecurityScopedResource()
            scopedURL = nil
        }
    }
}

/// One-click color-style presets (intentionally preserve Resolution/Density and Fine-Tune settings).
public enum StylePreset: String, CaseIterable, Identifiable, Sendable {
    case hdColor
    case cyberpunk
    case sunset
    case matrix
    case crispMono

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hdColor: "HD Color"
        case .cyberpunk: "Cyberpunk"
        case .sunset: "Sunset"
        case .matrix: "Matrix"
        case .crispMono: "Mono"
        }
    }
}

/// Main-actor coordinator wiring `AppSettingsStore`, `PlaybackGovernor`, `SystemMonitor`,
/// `PerformanceMonitor`, 120 Hz `CADisplayLink`, per-display `MediaSession`s (Mirror / Span /
/// Separate), `ASCIIRenderer`, and `DesktopWindowController`.
@MainActor
public final class WallpaperCoordinator: ObservableObject {
    @Published public var config: ASCIIVisualConfig {
        didSet {
            guard config != oldValue else { return }
            scheduleConfigSave()

            let fpsChanged = oldValue.maxFPS != config.maxFPS
            let lowPowerChanged = oldValue.pauseOnLowPower != config.pauseOnLowPower
            if fpsChanged || lowPowerChanged {
                governor.inputs.maxFPS = config.maxFPS
                governor.inputs.pauseOnLowPower = config.pauseOnLowPower
                syncPlaybackState()
            }

            redrawCurrentFrameNow(allDisplays: true)
        }
    }

    @Published public var displaySelection: DisplaySelectionConfig {
        didSet {
            guard displaySelection != oldValue else { return }
            settingsStore.saveDisplaySelection(displaySelection)
            windowController?.updateDisplaySelection(displaySelection)
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
        }
    }

    @Published public private(set) var connectedDisplays: [DisplayDescriptor] = []
    @Published public private(set) var currentMediaURL: URL?
    @Published public private(set) var currentMediaKind: MediaKind?
    @Published public private(set) var mediaDetailText: String = ""
    @Published public private(set) var isLoadingMedia: Bool = false
    @Published public private(set) var isUserPaused: Bool = false
    @Published public private(set) var decision: PlaybackDecision
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var perDisplayMediaVersion: Int = 0

    public let performanceMonitor = PerformanceMonitor()

    /// Exposed for deterministic verification that static photos stop all timers and draw once.
    public private(set) var drawCount: Int = 0
    public var hasActivePlaybackTimer: Bool { displayLink != nil || playbackTimer != nil }

    private let settingsStore: AppSettingsStore
    private let attachDesktopWindows: Bool
    private let renderer: ASCIIRenderer?
    private let windowController: DesktopWindowController?
    private let systemMonitor: SystemMonitor

    private var governor = PlaybackGovernor()
    private let primarySession = MediaSession()
    private var perDisplaySessions: [String: MediaSession] = [:]

    private var playbackTimer: Timer?
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = DisplayLinkProxy()
    private var activeDriverFPS: Double = 0
    private var lastAnimationTick: CFTimeInterval = 0

    private var saveWorkItem: DispatchWorkItem?
    private var primaryLoadGeneration: UInt64 = 0
    private var perDisplayLoadGenerations: [String: UInt64] = [:]
    private var hasStarted = false

    public init(
        settingsStore: AppSettingsStore = AppSettingsStore(),
        attachDesktopWindows: Bool = true
    ) {
        self.settingsStore = settingsStore
        self.attachDesktopWindows = attachDesktopWindows
        let loadedConfig = settingsStore.loadConfig()
        let loadedSelection = settingsStore.loadDisplaySelection()
        self.config = loadedConfig
        self.displaySelection = loadedSelection
        self.systemMonitor = SystemMonitor()

        let createdRenderer = try? ASCIIRenderer()
        self.renderer = createdRenderer
        if attachDesktopWindows, let createdRenderer {
            let controller = DesktopWindowController(renderer: createdRenderer, selectionConfig: loadedSelection)
            self.windowController = controller
            self.connectedDisplays = controller.connectedDisplays
            performanceMonitor.setRendererMetricsProvider { [weak controller] in
                guard let controller else { return (0, 0) }
                return (controller.lastGPUMilliseconds, controller.measuredFPS)
            }
        } else {
            self.windowController = nil
            self.connectedDisplays = []
        }

        self.governor = PlaybackGovernor(inputs: GovernorInputs(
            mediaKind: nil,
            isUserPaused: false,
            isDisplayAsleep: false,
            isScreenLocked: false,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            pauseOnLowPower: loadedConfig.pauseOnLowPower,
            maxFPS: loadedConfig.maxFPS,
            occludedDisplayIDs: [],
            connectedDisplayIDs: windowController?.connectedDisplayIDs ?? []
        ))
        self.decision = governor.decision

        displayLinkProxy.onTick = { [weak self] in
            self?.handleDisplayLinkTick()
        }

        if attachDesktopWindows {
            if createdRenderer == nil {
                lastErrorMessage = RendererError.metalDeviceUnavailable.localizedDescription
            }
            windowController?.onDisplaysChanged = { [weak self] displays, activeIDs in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.connectedDisplays = displays
                    self.governor.inputs.connectedDisplayIDs = activeIDs
                    self.systemMonitor.updateTrackedDisplays(activeIDs)
                    self.updateGovernorMediaKind()
                    self.syncPlaybackState()
                    self.redrawCurrentFrameNow(allDisplays: true)
                }
            }
        }
    }

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        systemMonitor.onChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previouslyOccluded = self.governor.inputs.occludedDisplayIDs
                self.governor.inputs.isDisplayAsleep = state.isDisplayAsleep
                self.governor.inputs.isScreenLocked = state.isScreenLocked
                self.governor.inputs.isLowPowerMode = state.isLowPowerMode
                self.governor.inputs.occludedDisplayIDs = state.occludedDisplayIDs
                self.syncPlaybackState()
                let newlyVisible = previouslyOccluded.subtracting(state.occludedDisplayIDs)
                if !newlyVisible.isEmpty {
                    self.redrawCurrentFrameNow(allDisplays: true)
                }
            }
        }
        systemMonitor.start(trackedDisplayIDs: windowController?.connectedDisplayIDs ?? [])

        if let saved = settingsStore.loadMediaURL() {
            if saved.isSecurityScoped, saved.url.startAccessingSecurityScopedResource() {
                primarySession.scopedURL = saved.url
            }
            Task { [weak self] in
                await self?.loadMedia(from: saved.url, persistSelection: false)
            }
        }

        let perDisplaySaved = settingsStore.loadPerDisplayMediaURLs()
        for (uuid, entry) in perDisplaySaved {
            let session = sessionForDisplay(uuid)
            if entry.isSecurityScoped, entry.url.startAccessingSecurityScopedResource() {
                session.scopedURL = entry.url
            }
            Task { [weak self] in
                await self?.loadMedia(from: entry.url, forDisplayUUID: uuid, persistSelection: false)
            }
        }
    }

    public func shutdown() {
        flushPendingPersistence()
        stopDriver()
        performanceMonitor.stopMonitoring()
        primarySession.release()
        primarySession.stopScopedAccess()
        for session in perDisplaySessions.values {
            session.release()
            session.stopScopedAccess()
        }
        perDisplaySessions.removeAll()
        systemMonitor.stop()
        windowController?.closeAll()
    }

    public func flushPendingPersistence() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        settingsStore.saveConfig(config)
    }

    public func toggleUserPause() {
        isUserPaused.toggle()
        governor.inputs.isUserPaused = isUserPaused
        syncPlaybackState()
    }

    public func setUserPaused(_ paused: Bool) {
        isUserPaused = paused
        governor.inputs.isUserPaused = paused
        syncPlaybackState()
    }

    public func replayMedia() {
        primarySession.replay()
        for session in perDisplaySessions.values {
            session.replay()
        }
        redrawCurrentFrameNow(allDisplays: true)
    }

    public func resetDefaults() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        config = settingsStore.resetConfig()
        flushPendingPersistence()
    }

    public func resetDisplayLayout() {
        displaySelection = settingsStore.resetDisplaySelection()
        for uuid in Array(perDisplaySessions.keys) {
            clearMediaForDisplay(uuid)
        }
        settingsStore.clearAllPerDisplayMediaURLs()
    }

    // MARK: - Density & Style Presets (Non-Clobbering)

    /// Explicitly updates and immediately persists a Resolution & Density preset.
    public func setCellWidthPreset(_ preset: HDDensityPreset) {
        config.cellWidth = preset.cellWidthPoints
        flushPendingPersistence()
    }

    /// Updates only the color-style mode/palette so Fine-Tune and Resolution/Density settings are preserved.
    public func applyPreset(_ preset: StylePreset) {
        var next = config
        switch preset {
        case .hdColor:
            next.colorMode = .fullColor
            next.perPixelColor = true
        case .cyberpunk:
            next.colorMode = .palette
            next.palette = .cyberpunk
        case .sunset:
            next.colorMode = .palette
            next.palette = .sunset
        case .matrix:
            next.colorMode = .palette
            next.palette = .matrix
        case .crispMono:
            next.colorMode = .monochrome
        }
        config = next
        flushPendingPersistence()
    }

    // MARK: - Multi-Display Selection & Modes

    public func setDisplaySelectionMode(_ mode: DisplaySelectionMode) {
        var next = displaySelection
        next.setMode(mode, connected: connectedDisplays)
        displaySelection = next
    }

    public func setWallpaperMode(_ mode: MultiDisplayWallpaperMode) {
        var next = displaySelection
        next.wallpaperMode = mode
        displaySelection = next
    }

    public func toggleDisplay(_ uuid: String) {
        var next = displaySelection
        next.toggleDisplay(uuid, connected: connectedDisplays)
        displaySelection = next
    }

    public func selectAllDisplays() {
        var next = displaySelection
        next.selectAll(connected: connectedDisplays)
        displaySelection = next
    }

    public func selectMainDisplayOnly() {
        var next = displaySelection
        next.selectOnlyMain(connected: connectedDisplays)
        displaySelection = next
    }

    public var activeDisplayCount: Int {
        displaySelection.enabledDisplays(from: connectedDisplays).count
    }

    public func assignedMediaURL(for displayUUID: String) -> URL? {
        perDisplaySessions[displayUUID]?.url
    }

    public func assignedMediaDetail(for displayUUID: String) -> String {
        perDisplaySessions[displayUUID]?.detailText ?? ""
    }

    /// Seed connected display descriptors in unit tests where `attachDesktopWindows == false`.
    internal func setTestConnectedDisplays(_ displays: [DisplayDescriptor]) {
        connectedDisplays = displays
        governor.inputs.connectedDisplayIDs = Set(displaySelection.enabledDisplays(from: displays).map(\.displayID))
    }

    // MARK: - Media Picking & Navigation

    public func pickMediaWithPanel() {
        presentMediaPanel { [weak self] url in
            Task { @MainActor [weak self] in
                await self?.loadMedia(from: url, persistSelection: true)
            }
        }
    }

    public func pickMediaForDisplay(_ uuid: String) {
        presentMediaPanel { [weak self] url in
            Task { @MainActor [weak self] in
                await self?.loadMedia(from: url, forDisplayUUID: uuid, persistSelection: true)
            }
        }
    }

    private func presentMediaPanel(onSelect: @escaping (URL) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose Wallpaper Media"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .gif, .movie, .video, .mpeg4Movie, .quickTimeMovie]
        if let dir = currentMediaURL?.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }
    }

    public func loadAdjacentMedia(offset: Int) async {
        guard let currentURL = currentMediaURL else { return }
        let directory = currentURL.deletingLastPathComponent()
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentTypeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let supported = contents
            .filter { (try? MediaSourceDetector.detect(url: $0)) != nil }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        guard supported.count > 1,
              let idx = supported.firstIndex(where: { $0.standardizedFileURL == currentURL.standardizedFileURL }) else {
            return
        }

        let nextIdx = (idx + offset + supported.count) % supported.count
        await loadMedia(from: supported[nextIdx], persistSelection: true)
    }

    public func loadMedia(from url: URL, persistSelection: Bool = true) async {
        guard let device = renderer?.device else {
            lastErrorMessage = RendererError.metalDeviceUnavailable.localizedDescription
            return
        }

        primaryLoadGeneration &+= 1
        let generation = primaryLoadGeneration
        isLoadingMedia = true
        lastErrorMessage = nil

        do {
            try await loadIntoSession(
                primarySession,
                url: url,
                device: device,
                isStillValid: { [weak self] in self?.primaryLoadGeneration == generation }
            )
            guard primaryLoadGeneration == generation else { return }

            currentMediaURL = primarySession.url
            currentMediaKind = primarySession.kind
            mediaDetailText = primarySession.detailText
            if persistSelection { settingsStore.saveMediaURL(url) }
            isLoadingMedia = false
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
        } catch {
            guard primaryLoadGeneration == generation else { return }
            isLoadingMedia = false
            lastErrorMessage = error.localizedDescription
            primarySession.release()
            currentMediaKind = nil
            currentMediaURL = nil
            mediaDetailText = ""
            updateGovernorMediaKind()
            syncPlaybackState()
        }
    }

    public func loadMedia(from url: URL, forDisplayUUID uuid: String, persistSelection: Bool = true) async {
        guard let device = renderer?.device else {
            lastErrorMessage = RendererError.metalDeviceUnavailable.localizedDescription
            return
        }

        let nextGen = (perDisplayLoadGenerations[uuid] ?? 0) &+ 1
        perDisplayLoadGenerations[uuid] = nextGen
        isLoadingMedia = true
        lastErrorMessage = nil

        let session = sessionForDisplay(uuid)
        do {
            try await loadIntoSession(
                session,
                url: url,
                device: device,
                isStillValid: { [weak self] in self?.perDisplayLoadGenerations[uuid] == nextGen }
            )
            guard perDisplayLoadGenerations[uuid] == nextGen else { return }

            if persistSelection { settingsStore.savePerDisplayMediaURL(url, forDisplayUUID: uuid) }
            isLoadingMedia = false
            perDisplayMediaVersion &+= 1
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
        } catch {
            guard perDisplayLoadGenerations[uuid] == nextGen else { return }
            isLoadingMedia = false
            lastErrorMessage = error.localizedDescription
            session.release()
            perDisplaySessions.removeValue(forKey: uuid)
            perDisplayMediaVersion &+= 1
            updateGovernorMediaKind()
            syncPlaybackState()
        }
    }

    public func clearMedia() {
        primaryLoadGeneration &+= 1
        isLoadingMedia = false
        primarySession.release()
        currentMediaURL = nil
        currentMediaKind = nil
        mediaDetailText = ""
        lastErrorMessage = nil
        settingsStore.saveMediaURL(nil)
        updateGovernorMediaKind()
        syncPlaybackState()
    }

    public func clearMediaForDisplay(_ uuid: String) {
        perDisplayLoadGenerations[uuid] = (perDisplayLoadGenerations[uuid] ?? 0) &+ 1
        if let session = perDisplaySessions.removeValue(forKey: uuid) {
            session.release()
            session.stopScopedAccess()
        }
        settingsStore.savePerDisplayMediaURL(nil, forDisplayUUID: uuid)
        perDisplayMediaVersion &+= 1
        updateGovernorMediaKind()
        syncPlaybackState()
        redrawCurrentFrameNow(allDisplays: true)
    }

    private func sessionForDisplay(_ uuid: String) -> MediaSession {
        if let existing = perDisplaySessions[uuid] {
            return existing
        }
        let created = MediaSession()
        perDisplaySessions[uuid] = created
        return created
    }

    private func loadIntoSession(
        _ session: MediaSession,
        url: URL,
        device: MTLDevice,
        isStillValid: @escaping () -> Bool
    ) async throws {
        let preferDeep = config.colorDepth.usesDeepColorPipeline
        let sendableDevice = SendableDevice(device: device)

        let detectedKind = try await Task.detached(priority: .userInitiated) {
            try MediaSourceDetector.detect(url: url)
        }.value
        guard isStillValid() else { return }

        switch detectedKind {
        case .photo:
            let wrappedTexture = try await Task.detached(priority: .userInitiated) {
                SendableTexture(texture: try StaticPhotoLoader.loadTexture(
                    from: url,
                    device: sendableDevice.device,
                    maxPixelDimension: StaticPhotoLoader.defaultMaxPixelDimension,
                    preferDeepColor: true
                ))
            }.value
            guard isStillValid() else { return }

            session.release()
            session.staticTexture = wrappedTexture.texture
            session.kind = .photo
            session.url = url
            let bitLabel = wrappedTexture.texture.pixelFormat == .rgba16Float ? "16-bit P3" : "8-bit"
            session.detailText = "\(wrappedTexture.texture.width)×\(wrappedTexture.texture.height) · \(bitLabel)"

        case .gif:
            let actor = try await Task.detached(priority: .userInitiated) {
                try GIFDecodeActor(url: url, device: sendableDevice.device, ringSize: 3)
            }.value
            let firstFrame = try await actor.nextFrame()
            guard isStillValid() else { return }

            session.release()
            session.gifActor = actor
            session.currentGIFTexture = firstFrame.texture
            session.nextGIFFrameDeadline = ProcessInfo.processInfo.systemUptime + firstFrame.delay
            session.kind = .gif
            session.url = url
            session.detailText = "\(Int(actor.frameSize.width))×\(Int(actor.frameSize.height)) · GIF (\(actor.frameCount)f)"

        case .video:
            let provider = try await VideoFrameProvider(url: url, device: device, preferDeepColor: preferDeep)
            guard isStillValid() else {
                provider.stop()
                return
            }

            session.release()
            session.videoProvider = provider
            session.kind = .video
            session.url = url
            let depthText = preferDeep ? "10-bit+" : "8-bit"
            let durationText = provider.durationSeconds > 0 ? String(format: "%.0fs · ", provider.durationSeconds) : ""
            if let initial = provider.copyLatestFrame() ?? provider.copyCurrentPixelBufferTexture() ?? provider.currentTexture {
                session.detailText = "\(initial.width)×\(initial.height) · \(durationText)\(Int(provider.nominalFrameRate.rounded())) FPS · \(depthText)"
            } else {
                session.detailText = "\(durationText)\(Int(provider.nominalFrameRate.rounded())) FPS · \(depthText)"
            }
        }
    }

    private func updateGovernorMediaKind() {
        var activeSessions: [MediaSession] = [primarySession]
        if displaySelection.wallpaperMode == .separate {
            activeSessions.append(contentsOf: perDisplaySessions.values)
        }
        let kinds = activeSessions.compactMap(\.kind)
        if kinds.contains(.video) {
            governor.inputs.mediaKind = .video
        } else if kinds.contains(.gif) {
            governor.inputs.mediaKind = .gif
        } else if kinds.contains(.photo) {
            governor.inputs.mediaKind = .photo
        } else {
            governor.inputs.mediaKind = nil
        }
    }

    private func scheduleConfigSave() {
        saveWorkItem?.cancel()
        let snapshot = config
        let store = settingsStore
        let item = DispatchWorkItem {
            store.saveConfig(snapshot)
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func syncPlaybackState() {
        let newDecision = governor.decision
        decision = newDecision

        guard newDecision.shouldAnimate, newDecision.effectiveFPS > 0 else {
            stopDriver()
            primarySession.pause()
            for session in perDisplaySessions.values { session.pause() }
            return
        }

        primarySession.playIfVideo()
        if displaySelection.wallpaperMode == .separate {
            for session in perDisplaySessions.values { session.playIfVideo() }
        } else {
            for session in perDisplaySessions.values { session.pause() }
        }

        let targetFPS = newDecision.effectiveFPS
        if !hasActivePlaybackTimer || abs(activeDriverFPS - targetFPS) > 0.5 {
            startDriver(fps: targetFPS)
        }
    }

    private func startDriver(fps: Double) {
        stopDriver()
        activeDriverFPS = fps
        lastAnimationTick = 0

        if attachDesktopWindows, let screen = NSScreen.main ?? NSScreen.screens.first {
            let link = screen.displayLink(target: displayLinkProxy, selector: #selector(DisplayLinkProxy.step))
            let minFPS = Float(min(30.0, fps))
            let maxFPS = Float(max(1.0, min(120.0, fps)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let interval = 1.0 / max(1.0, fps)
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickPlayback()
                }
            }
            timer.tolerance = interval * 0.15
            RunLoop.main.add(timer, forMode: .common)
            playbackTimer = timer
        }
    }

    private func stopDriver() {
        displayLink?.invalidate()
        displayLink = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        activeDriverFPS = 0
        lastAnimationTick = 0
    }

    private func handleDisplayLinkTick() {
        guard decision.shouldAnimate, activeDriverFPS > 0 else {
            stopDriver()
            return
        }
        let now = CACurrentMediaTime()
        let minInterval = (1.0 / activeDriverFPS) * 0.90
        guard now - lastAnimationTick >= minInterval else { return }
        lastAnimationTick = now
        tickPlayback()
    }

    private func tickPlayback() {
        guard decision.shouldAnimate else {
            stopDriver()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        var anyUpdated = false

        var sessionsToTick: [MediaSession] = [primarySession]
        if displaySelection.wallpaperMode == .separate {
            sessionsToTick.append(contentsOf: perDisplaySessions.values)
        }

        for session in sessionsToTick {
            switch session.kind {
            case .photo, .none:
                break
            case .gif:
                guard let actor = session.gifActor, !session.isDecodingGIFFrame, now >= session.nextGIFFrameDeadline else { continue }
                session.isDecodingGIFFrame = true
                Task { [weak self, weak session] in
                    let frame = try? await actor.nextFrame()
                    guard let self, let session else { return }
                    session.isDecodingGIFFrame = false
                    guard let frame, self.decision.shouldAnimate else { return }
                    session.currentGIFTexture = frame.texture
                    session.nextGIFFrameDeadline = ProcessInfo.processInfo.systemUptime + frame.delay
                    self.redrawCurrentFrameNow(allDisplays: false)
                }
            case .video:
                if session.videoProvider?.copyLatestFrame() != nil {
                    anyUpdated = true
                }
            }
        }

        if anyUpdated {
            redrawCurrentFrameNow(allDisplays: false)
        }
    }

    private func redrawCurrentFrameNow(allDisplays: Bool) {
        let enabled = displaySelection.enabledDisplays(from: connectedDisplays)
        let hasPrimaryTexture = primarySession.currentTexture != nil
        let hasAnySeparateTexture = displaySelection.wallpaperMode == .separate && perDisplaySessions.values.contains { $0.currentTexture != nil }
        guard hasPrimaryTexture || hasAnySeparateTexture else { return }

        drawCount += 1
        guard let windowController else { return }

        let activeFilter: Set<CGDirectDisplayID>? = allDisplays ? nil : {
            let ids = governor.activeDisplayIDs
            return ids.isEmpty ? Set<CGDirectDisplayID>() : ids
        }()
        if let filter = activeFilter, filter.isEmpty { return }

        let mode = displaySelection.wallpaperMode
        let unionFrame = (mode == .span) ? DisplaySpanLayout.unionFrame(of: enabled) : .zero

        windowController.draw(
            payloadForDisplay: { descriptor in
                switch mode {
                case .mirror:
                    guard let tex = primarySession.currentTexture else { return nil }
                    return DisplayDrawPayload(sourceTexture: tex)
                case .span:
                    guard let tex = primarySession.currentTexture else { return nil }
                    let region = DisplaySpanLayout.viewportRegion(for: descriptor.frame, in: unionFrame)
                    let framingSize = CGSize(
                        width: unionFrame.width * descriptor.backingScaleFactor,
                        height: unionFrame.height * descriptor.backingScaleFactor
                    )
                    return DisplayDrawPayload(
                        sourceTexture: tex,
                        viewportRegion: region,
                        framingViewportSize: framingSize
                    )
                case .separate:
                    let session = perDisplaySessions[descriptor.uuid] ?? primarySession
                    guard let tex = session.currentTexture else { return nil }
                    return DisplayDrawPayload(sourceTexture: tex)
                }
            },
            config: config,
            activeDisplayIDs: activeFilter
        )
    }
}
