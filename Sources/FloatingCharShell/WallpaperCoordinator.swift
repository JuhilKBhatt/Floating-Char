import AppKit
import Combine
import FloatingCharCore
import FloatingCharMedia
import FloatingCharRenderer
import Foundation
import Metal

private struct SendableTexture: @unchecked Sendable {
    let texture: MTLTexture
}

private struct SendableDevice: @unchecked Sendable {
    let device: MTLDevice
}

/// One-click curated visual presets combining HD density, 10-bit/16-bit color, and ramps.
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
/// async off-main-thread media decoders, `ASCIIRenderer`, and `DesktopWindowController`.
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

    /// Exposed for deterministic verification that static photos stop all timers and draw once.
    public private(set) var drawCount: Int = 0
    public var hasActivePlaybackTimer: Bool { playbackTimer != nil }

    private let settingsStore: AppSettingsStore
    private let renderer: ASCIIRenderer?
    private let windowController: DesktopWindowController?
    private let systemMonitor: SystemMonitor

    private var governor = PlaybackGovernor()
    private var staticTexture: MTLTexture?
    private var gifActor: GIFDecodeActor?
    private var currentGIFTexture: MTLTexture?
    private var nextGIFFrameDeadline: TimeInterval = 0
    private var isDecodingGIFFrame = false
    private var videoProvider: VideoFrameProvider?
    private var scopedMediaURL: URL?
    private var playbackTimer: Timer?
    private var activeTimerInterval: TimeInterval = 0
    private var saveWorkItem: DispatchWorkItem?
    private var loadGeneration: UInt64 = 0
    private var hasStarted = false

    public init(
        settingsStore: AppSettingsStore = AppSettingsStore(),
        attachDesktopWindows: Bool = true
    ) {
        self.settingsStore = settingsStore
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
                scopedMediaURL = saved.url
            }
            Task { [weak self] in
                await self?.loadMedia(from: saved.url, persistSelection: false)
            }
        }
    }

    public func shutdown() {
        flushPendingPersistence()
        stopTimer()
        releaseCurrentMedia()
        systemMonitor.stop()
        windowController?.closeAll()
        if let scoped = scopedMediaURL {
            scoped.stopAccessingSecurityScopedResource()
            scopedMediaURL = nil
        }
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

    public func resetDefaults() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        config = settingsStore.resetConfig()
    }

    public func setDisplaySelectionMode(_ mode: DisplaySelectionMode) {
        var next = displaySelection
        next.setMode(mode, connected: connectedDisplays)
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

    /// Number of connected displays currently active under `displaySelection`.
    public var activeDisplayCount: Int {
        displaySelection.enabledDisplays(from: connectedDisplays).count
    }

    /// Seed connected display descriptors in unit tests where `attachDesktopWindows == false`.
    internal func setTestConnectedDisplays(_ displays: [DisplayDescriptor]) {
        connectedDisplays = displays
        governor.inputs.connectedDisplayIDs = Set(displaySelection.enabledDisplays(from: displays).map(\.displayID))
    }

    public func applyPreset(_ preset: StylePreset) {
        var next = config
        switch preset {
        case .hdColor:
            next.ramp = .dense
            next.cellWidth = HDDensityPreset.hd.cellWidthPoints
            next.colorMode = .fullColor
            next.colorDepth = .tenBit
            next.perPixelColor = true
            next.saturation = 1.2
            next.sharpness = 0.5
            next.contrast = 1.15
            next.brightness = 0.0
            next.backgroundBleed = 0.08
        case .cyberpunk:
            next.ramp = .dense
            next.cellWidth = HDDensityPreset.hd.cellWidthPoints
            next.colorMode = .palette
            next.palette = .cyberpunk
            next.colorDepth = .tenBit
            next.sharpness = 0.6
            next.contrast = 1.25
            next.backgroundBleed = 0.10
        case .sunset:
            next.ramp = .standard
            next.cellWidth = HDDensityPreset.hd.cellWidthPoints
            next.colorMode = .palette
            next.palette = .sunset
            next.colorDepth = .tenBit
            next.sharpness = 0.4
            next.contrast = 1.15
            next.backgroundBleed = 0.08
        case .matrix:
            next.ramp = .dense
            next.cellWidth = 8.0
            next.colorMode = .palette
            next.palette = .matrix
            next.sharpness = 0.55
            next.contrast = 1.35
            next.backgroundBleed = 0.04
        case .crispMono:
            next.ramp = .dense
            next.cellWidth = HDDensityPreset.ultraHD.cellWidthPoints
            next.colorMode = .monochrome
            next.sharpness = 0.65
            next.contrast = 1.30
            next.backgroundBleed = 0.0
        }
        config = next
    }

    public func pickMediaWithPanel() {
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
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                await self?.loadMedia(from: url, persistSelection: true)
            }
        }
    }

    /// Steps backward (`-1`) or forward (`+1`) through supported sibling media files in the same folder.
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

        loadGeneration &+= 1
        let generation = loadGeneration
        isLoadingMedia = true
        lastErrorMessage = nil

        let preferDeep = config.colorDepth.usesDeepColorPipeline

        let sendableDevice = SendableDevice(device: device)

        do {
            let detectedKind = try await Task.detached(priority: .userInitiated) {
                try MediaSourceDetector.detect(url: url)
            }.value
            guard generation == loadGeneration else { return }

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
                let texture = wrappedTexture.texture
                guard generation == loadGeneration else { return }

                stopTimer()
                releaseCurrentMedia()
                staticTexture = texture
                currentMediaKind = .photo
                currentMediaURL = url
                let bitLabel = texture.pixelFormat == .rgba16Float ? "16-bit P3" : "8-bit"
                mediaDetailText = "\(texture.width)×\(texture.height) · \(bitLabel)"
                governor.inputs.mediaKind = .photo
                if persistSelection { settingsStore.saveMediaURL(url) }
                isLoadingMedia = false
                syncPlaybackState()
                drawTextureNow(texture, allDisplays: true)

            case .gif:
                let actor = try await Task.detached(priority: .userInitiated) {
                    try GIFDecodeActor(url: url, device: sendableDevice.device, ringSize: 3)
                }.value
                let firstFrame = try await actor.nextFrame()
                guard generation == loadGeneration else { return }

                stopTimer()
                releaseCurrentMedia()
                gifActor = actor
                currentGIFTexture = firstFrame.texture
                nextGIFFrameDeadline = ProcessInfo.processInfo.systemUptime + firstFrame.delay
                currentMediaKind = .gif
                currentMediaURL = url
                mediaDetailText = "\(Int(actor.frameSize.width))×\(Int(actor.frameSize.height)) · GIF (\(actor.frameCount)f)"
                governor.inputs.mediaKind = .gif
                if persistSelection { settingsStore.saveMediaURL(url) }
                isLoadingMedia = false
                drawTextureNow(firstFrame.texture)
                syncPlaybackState()

            case .video:
                let provider = try await VideoFrameProvider(url: url, device: device, preferDeepColor: preferDeep)
                guard generation == loadGeneration else {
                    provider.stop()
                    return
                }

                stopTimer()
                releaseCurrentMedia()
                videoProvider = provider
                currentMediaKind = .video
                currentMediaURL = url
                let depthText = preferDeep ? "10-bit+" : "8-bit"
                mediaDetailText = "Video · \(Int(provider.nominalFrameRate.rounded())) FPS · \(depthText)"
                governor.inputs.mediaKind = .video
                if persistSelection { settingsStore.saveMediaURL(url) }
                isLoadingMedia = false
                syncPlaybackState()
                if let initial = provider.copyLatestFrame() ?? provider.copyCurrentPixelBufferTexture() {
                    mediaDetailText = "\(initial.width)×\(initial.height) · \(Int(provider.nominalFrameRate.rounded())) FPS · \(depthText)"
                    drawTextureNow(initial)
                }
            }
        } catch {
            guard generation == loadGeneration else { return }
            isLoadingMedia = false
            lastErrorMessage = error.localizedDescription
            currentMediaKind = nil
            currentMediaURL = nil
            mediaDetailText = ""
            governor.inputs.mediaKind = nil
            syncPlaybackState()
        }
    }

    public func clearMedia() {
        loadGeneration &+= 1
        isLoadingMedia = false
        stopTimer()
        releaseCurrentMedia()
        currentMediaURL = nil
        currentMediaKind = nil
        mediaDetailText = ""
        lastErrorMessage = nil
        governor.inputs.mediaKind = nil
        settingsStore.saveMediaURL(nil)
        syncPlaybackState()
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

    private func redrawCurrentFrameNow(allDisplays: Bool) {
        if let texture = staticTexture ?? currentGIFTexture ?? videoProvider?.currentTexture {
            drawTextureNow(texture, allDisplays: allDisplays)
        }
    }

    private func syncPlaybackState() {
        let newDecision = governor.decision
        decision = newDecision

        guard newDecision.shouldAnimate, newDecision.effectiveFPS > 0 else {
            stopTimer()
            videoProvider?.pause()
            return
        }

        if currentMediaKind == .video {
            videoProvider?.play()
        }

        let targetInterval = 1.0 / newDecision.effectiveFPS
        if playbackTimer == nil || abs(activeTimerInterval - targetInterval) > 0.002 {
            startTimer(interval: targetInterval)
        }
    }

    private func startTimer(interval: TimeInterval) {
        stopTimer()
        activeTimerInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickPlayback()
            }
        }
        timer.tolerance = interval * 0.15
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }

    private func stopTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        activeTimerInterval = 0
    }

    private func tickPlayback() {
        guard decision.shouldAnimate else {
            stopTimer()
            return
        }

        switch currentMediaKind {
        case .photo, .none:
            stopTimer()
        case .gif:
            guard let actor = gifActor, !isDecodingGIFFrame else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= nextGIFFrameDeadline else { return }
            isDecodingGIFFrame = true
            let gen = loadGeneration
            Task { [weak self] in
                let frame = try? await actor.nextFrame()
                guard let self else { return }
                self.isDecodingGIFFrame = false
                guard gen == self.loadGeneration, let frame, self.decision.shouldAnimate else { return }
                self.currentGIFTexture = frame.texture
                self.nextGIFFrameDeadline = ProcessInfo.processInfo.systemUptime + frame.delay
                self.drawTextureNow(frame.texture, allDisplays: false)
            }
        case .video:
            if let texture = videoProvider?.copyLatestFrame() {
                drawTextureNow(texture, allDisplays: false)
            }
        }
    }

    private func drawTextureNow(_ texture: MTLTexture, allDisplays: Bool = true) {
        drawCount += 1
        guard let windowController else { return }
        if allDisplays {
            windowController.draw(
                sourceTexture: texture,
                config: config,
                activeDisplayIDs: nil
            )
        } else {
            let activeIDs = governor.activeDisplayIDs
            guard !activeIDs.isEmpty else { return }
            windowController.draw(
                sourceTexture: texture,
                config: config,
                activeDisplayIDs: activeIDs
            )
        }
    }

    private func releaseCurrentMedia() {
        videoProvider?.stop()
        videoProvider = nil
        gifActor = nil
        isDecodingGIFFrame = false
        currentGIFTexture = nil
        staticTexture = nil
        nextGIFFrameDeadline = 0
    }
}
