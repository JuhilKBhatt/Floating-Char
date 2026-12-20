import AppKit
import Combine
import FloatingCharCore
import FloatingCharMedia
import FloatingCharRenderer
import Foundation
import Metal

/// Main-actor coordinator wiring `AppSettingsStore`, `PlaybackGovernor`, `SystemMonitor`,
/// media decoders, `ASCIIRenderer`, and `DesktopWindowController`.
@MainActor
public final class WallpaperCoordinator: ObservableObject {
    @Published public var config: ASCIIVisualConfig {
        didSet {
            guard config != oldValue else { return }
            settingsStore.saveConfig(config)
            governor.inputs.maxFPS = config.maxFPS
            governor.inputs.pauseOnLowPower = config.pauseOnLowPower
            syncPlaybackState()
            redrawCurrentFrameIfAvailable()
        }
    }

    @Published public private(set) var currentMediaURL: URL?
    @Published public private(set) var currentMediaKind: MediaKind?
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
    private var gifDecoder: StreamingGIFDecoder?
    private var currentGIFTexture: MTLTexture?
    private var nextGIFFrameDeadline: TimeInterval = 0
    private var videoProvider: VideoFrameProvider?
    private var scopedMediaURL: URL?
    private var playbackTimer: Timer?
    private var activeTimerInterval: TimeInterval = 0
    private var hasStarted = false

    public init(
        settingsStore: AppSettingsStore = AppSettingsStore(),
        attachDesktopWindows: Bool = true
    ) {
        self.settingsStore = settingsStore
        let loadedConfig = settingsStore.loadConfig()
        self.config = loadedConfig
        self.systemMonitor = SystemMonitor()

        let createdRenderer = try? ASCIIRenderer()
        self.renderer = createdRenderer
        if attachDesktopWindows, let createdRenderer {
            self.windowController = DesktopWindowController(renderer: createdRenderer)
        } else {
            self.windowController = nil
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
            windowController?.onScreensChanged = { [weak self] ids in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.governor.inputs.connectedDisplayIDs = ids
                    self.systemMonitor.updateTrackedDisplays(ids)
                    self.syncPlaybackState()
                    self.redrawCurrentFrameIfAvailable()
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
                self.governor.inputs.isDisplayAsleep = state.isDisplayAsleep
                self.governor.inputs.isScreenLocked = state.isScreenLocked
                self.governor.inputs.isLowPowerMode = state.isLowPowerMode
                self.governor.inputs.occludedDisplayIDs = state.occludedDisplayIDs
                self.syncPlaybackState()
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
        stopTimer()
        releaseCurrentMedia()
        systemMonitor.stop()
        windowController?.closeAll()
        if let scoped = scopedMediaURL {
            scoped.stopAccessingSecurityScopedResource()
            scopedMediaURL = nil
        }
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
        config = settingsStore.resetConfig()
    }

    public func pickMediaWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose Wallpaper Media"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .gif, .movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                await self?.loadMedia(from: url, persistSelection: true)
            }
        }
    }

    public func loadMedia(from url: URL, persistSelection: Bool = true) async {
        guard let device = renderer?.device else {
            lastErrorMessage = RendererError.metalDeviceUnavailable.localizedDescription
            return
        }

        lastErrorMessage = nil
        stopTimer()
        releaseCurrentMedia()

        do {
            let kind = try MediaSourceDetector.detect(url: url)
            switch kind {
            case .photo:
                let texture = try StaticPhotoLoader.loadTexture(from: url, device: device)
                staticTexture = texture
                currentMediaKind = .photo
                currentMediaURL = url
                governor.inputs.mediaKind = .photo
                if persistSelection { settingsStore.saveMediaURL(url) }
                syncPlaybackState()
                drawTexture(texture)

            case .gif:
                let decoder = try StreamingGIFDecoder(url: url, device: device, ringSize: 2)
                gifDecoder = decoder
                let firstFrame = try decoder.nextFrame()
                currentGIFTexture = firstFrame.texture
                nextGIFFrameDeadline = ProcessInfo.processInfo.systemUptime + firstFrame.delay
                currentMediaKind = .gif
                currentMediaURL = url
                governor.inputs.mediaKind = .gif
                if persistSelection { settingsStore.saveMediaURL(url) }
                drawTexture(firstFrame.texture)
                syncPlaybackState()

            case .video:
                let provider = try await VideoFrameProvider(url: url, device: device)
                videoProvider = provider
                currentMediaKind = .video
                currentMediaURL = url
                governor.inputs.mediaKind = .video
                if persistSelection { settingsStore.saveMediaURL(url) }
                syncPlaybackState()
                if let initial = provider.copyLatestFrame() ?? provider.copyCurrentPixelBufferTexture() {
                    drawTexture(initial)
                }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            currentMediaKind = nil
            currentMediaURL = nil
            governor.inputs.mediaKind = nil
            syncPlaybackState()
        }
    }

    public func clearMedia() {
        stopTimer()
        releaseCurrentMedia()
        currentMediaURL = nil
        currentMediaKind = nil
        lastErrorMessage = nil
        governor.inputs.mediaKind = nil
        settingsStore.saveMediaURL(nil)
        syncPlaybackState()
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
            guard let decoder = gifDecoder else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextGIFFrameDeadline, let frame = try? decoder.nextFrame() {
                currentGIFTexture = frame.texture
                nextGIFFrameDeadline = now + frame.delay
                drawTexture(frame.texture)
            }
        case .video:
            if let texture = videoProvider?.copyLatestFrame() {
                drawTexture(texture)
            }
        }
    }

    private func redrawCurrentFrameIfAvailable() {
        if let texture = staticTexture ?? currentGIFTexture ?? videoProvider?.currentTexture {
            drawTexture(texture)
        }
    }

    private func drawTexture(_ texture: MTLTexture) {
        drawCount += 1
        guard let windowController else { return }
        let activeIDs = governor.activeDisplayIDs
        windowController.draw(
            sourceTexture: texture,
            config: config,
            activeDisplayIDs: activeIDs.isEmpty ? nil : activeIDs
        )
    }

    private func releaseCurrentMedia() {
        videoProvider?.stop()
        videoProvider = nil
        gifDecoder = nil
        currentGIFTexture = nil
        staticTexture = nil
        nextGIFFrameDeadline = 0
    }
}
