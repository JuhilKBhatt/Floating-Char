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

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func setTrue() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let current = value
        lock.unlock()
        return current
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    var onTick: (() -> Void)?

    @objc func step() {
        onTick?()
    }
}

/// Encapsulates media decoding / RAM replay state for either the shared primary wallpaper or one display override.
@MainActor
private final class MediaSession {
    var url: URL?
    var kind: MediaKind?
    var detailText: String = ""
    var preset: BuiltInWallpaperPreset?
    var presetElapsedTime: Double = 0
    var lastPresetTickTime: TimeInterval = 0
    var staticTexture: MTLTexture?
    var ramBank: RAMFrameBank?
    var ramFrameIndex: Int = 0
    var nextFrameDeadline: TimeInterval = 0
    var isEncodingToRAM: Bool = false
    var ramEncodeProgress: Double = 0
    var encodeTask: Task<Void, Never>?
    var cancelEncodeFlag: AtomicFlag?

    var gifActor: GIFDecodeActor?
    var currentGIFTexture: MTLTexture?
    var nextGIFFrameDeadline: TimeInterval = 0
    var isDecodingGIFFrame = false
    var videoProvider: VideoFrameProvider?
    var scopedURL: URL?

    var singleMaskTexture: MTLTexture?
    var maskBank: SubjectMaskBank?
    var isEncodingMask: Bool = false
    var maskEncodeProgress: Double = 0
    var maskEncodeTask: Task<Void, Never>?
    var cancelMaskFlag: AtomicFlag?

    var currentTexture: MTLTexture? {
        if let staticTexture { return staticTexture }
        if let ramBank { return ramBank.primaryTexture }
        return currentGIFTexture ?? videoProvider?.currentTexture
    }

    var hasActiveSource: Bool {
        preset != nil || currentTexture != nil
    }

    func makePayload(
        maskMode: ASCIIMaskMode,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil
    ) -> DisplayDrawPayload? {
        if let preset {
            return DisplayDrawPayload(
                preset: preset,
                time: presetElapsedTime,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize
            )
        }
        let useMask = maskMode != .full
        let resolvedMaskTex: MTLTexture? = useMask ? (maskBank?.textureArray ?? singleMaskTexture) : nil

        if let staticTexture {
            return DisplayDrawPayload(
                sourceTexture: staticTexture,
                maskTexture: resolvedMaskTex,
                maskSliceIndex: 0,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize
            )
        }
        // In Subject Only / Background mode, prefer native-resolution VideoFrameProvider so the non-ASCII region stays sharp.
        if useMask, kind == .video, let videoProvider, let tex = videoProvider.currentTexture {
            let interp: (slice0: Int, slice1: Int, blend: Float) = maskBank?.interpolatedSlices(forTime: videoProvider.currentTimeSeconds) ?? (0, 0, 0)
            return DisplayDrawPayload(
                sourceTexture: tex,
                maskTexture: resolvedMaskTex,
                maskSliceIndex: interp.slice0,
                maskSliceIndex1: interp.slice1,
                maskBlend: interp.blend,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize
            )
        }
        if let ramBank {
            let interp: (slice0: Int, slice1: Int, blend: Float) = maskBank?.interpolatedSlices(forFrame: ramFrameIndex) ?? (0, 0, 0)
            return DisplayDrawPayload(
                sourceTexture: ramBank.primaryTexture,
                chromaTexture: ramBank.chromaTexture,
                sliceIndex: ramBank.sliceIndex(at: ramFrameIndex),
                sourceDisplaySize: ramBank.displayAspectSize,
                maskTexture: resolvedMaskTex,
                maskSliceIndex: interp.slice0,
                maskSliceIndex1: interp.slice1,
                maskBlend: interp.blend,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize
            )
        }
        if let tex = currentGIFTexture ?? videoProvider?.currentTexture {
            let interp: (slice0: Int, slice1: Int, blend: Float)
            if kind == .video, let videoProvider {
                interp = maskBank?.interpolatedSlices(forTime: videoProvider.currentTimeSeconds) ?? (0, 0, 0)
            } else {
                interp = maskBank?.interpolatedSlices(forFrame: ramFrameIndex) ?? (0, 0, 0)
            }
            return DisplayDrawPayload(
                sourceTexture: tex,
                maskTexture: resolvedMaskTex,
                maskSliceIndex: interp.slice0,
                maskSliceIndex1: interp.slice1,
                maskBlend: interp.blend,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize
            )
        }
        return nil
    }

    var sourceMaxFPS: Double {
        if preset != nil {
            return 120.0
        }
        if let ramBank {
            return ramBank.nativeFPS
        }
        if let videoProvider {
            return Double(max(1, videoProvider.nominalFrameRate))
        }
        if gifActor != nil {
            return 30.0
        }
        return 1.0
    }

    func pause() {
        videoProvider?.pause()
    }

    func playIfVideo() {
        videoProvider?.play()
    }

    func replay() {
        if preset != nil {
            presetElapsedTime = 0
            lastPresetTickTime = ProcessInfo.processInfo.systemUptime
        } else if let ramBank {
            ramFrameIndex = 0
            nextFrameDeadline = ProcessInfo.processInfo.systemUptime + ramBank.duration(at: 0)
        } else if let videoProvider {
            videoProvider.replayFromStart()
        } else if let gifActor {
            nextGIFFrameDeadline = 0
            Task { await gifActor.reset() }
        }
    }

    func cancelBackgroundEncode() {
        cancelEncodeFlag?.setTrue()
        cancelEncodeFlag = nil
        encodeTask?.cancel()
        encodeTask = nil
        isEncodingToRAM = false
        ramEncodeProgress = 0
    }

    func cancelMaskEncode() {
        cancelMaskFlag?.setTrue()
        cancelMaskFlag = nil
        maskEncodeTask?.cancel()
        maskEncodeTask = nil
        isEncodingMask = false
        maskEncodeProgress = 0
    }

    func stopLiveDecoders() {
        videoProvider?.stop()
        videoProvider = nil
        gifActor = nil
        isDecodingGIFFrame = false
        currentGIFTexture = nil
        nextGIFFrameDeadline = 0
    }

    func release() {
        cancelBackgroundEncode()
        cancelMaskEncode()
        stopLiveDecoders()
        singleMaskTexture = nil
        maskBank = nil
        ramBank = nil
        ramFrameIndex = 0
        nextFrameDeadline = 0
        staticTexture = nil
        preset = nil
        presetElapsedTime = 0
        lastPresetTickTime = 0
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

            if oldValue.maskMode != config.maskMode {
                handleMaskModeChanged(from: oldValue.maskMode, to: config.maskMode)
            } else if oldValue.segmentationBackend != config.segmentationBackend, config.maskMode != .full {
                for session in activeMediaSessions() {
                    session.cancelMaskEncode()
                    session.singleMaskTexture = nil
                    session.maskBank = nil
                }
                refreshMaskStatus()
                ensureSubjectMasksIfNeeded()
            }

            redrawCurrentFrameNow(allDisplays: true)

            if oldValue.syncLockScreenWallpaper != config.syncLockScreenWallpaper {
                if config.syncLockScreenWallpaper {
                    syncLockScreenWallpapersNow()
                } else {
                    lockScreenSyncWorkItem?.cancel()
                    lockScreenSyncWorkItem = nil
                    if attachDesktopWindows {
                        lockScreenSync.restoreOriginalWallpapers(displays: connectedDisplays)
                    }
                    lockScreenSyncStatus = "Off"
                }
            } else if config.syncLockScreenWallpaper {
                scheduleLockScreenSync()
            }
        }
    }

    @Published public var displaySelection: DisplaySelectionConfig {
        didSet {
            guard displaySelection != oldValue else { return }
            settingsStore.saveDisplaySelection(displaySelection)
            windowController?.updateDisplaySelection(displaySelection)
            refreshRAMStatus()
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
            scheduleLockScreenSync()
        }
    }

    @Published public private(set) var connectedDisplays: [DisplayDescriptor] = []
    @Published public private(set) var currentMediaURL: URL?
    @Published public private(set) var currentPreset: BuiltInWallpaperPreset?
    @Published public private(set) var currentMediaKind: MediaKind?
    @Published public private(set) var mediaDetailText: String = ""
    @Published public private(set) var isLoadingMedia: Bool = false
    @Published public private(set) var isUserPaused: Bool = false
    @Published public private(set) var decision: PlaybackDecision
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var perDisplayMediaVersion: Int = 0
    @Published public private(set) var isEncodingRAM: Bool = false
    @Published public private(set) var ramEncodeProgress: Double = 0
    @Published public private(set) var isReplayingFromRAM: Bool = false
    @Published public private(set) var ramBankMemoryMB: Double = 0
    @Published public private(set) var isAnalyzingSubject: Bool = false
    @Published public private(set) var subjectAnalysisProgress: Double = 0
    @Published public private(set) var isDownloadingAIModel: Bool = false
    @Published public private(set) var aiModelDownloadProgress: Double = 0
    @Published public private(set) var isAIModelInstalled: Bool = false
    @Published public private(set) var aiModelSizeMB: Double = 0
    @Published public private(set) var matteCacheSizeMB: Double = 0
    @Published public private(set) var subjectStatusLabel: String = ""
    @Published public private(set) var launchAtLoginEnabled: Bool = false
    @Published public private(set) var lockScreenSyncStatus: String = "Idle"
    @Published public private(set) var isSyncingLockScreen: Bool = false

    public let performanceMonitor = PerformanceMonitor()
    public var launchAtLoginBackendLabel: String { launchAtLogin.backendLabel }

    /// Exposed for deterministic verification that static photos stop all timers and draw once.
    public private(set) var drawCount: Int = 0
    public var hasActivePlaybackTimer: Bool { displayLink != nil || playbackTimer != nil }
    internal var primaryHasRAMBankForTesting: Bool { primarySession.ramBank != nil }

    private let settingsStore: AppSettingsStore
    private let attachDesktopWindows: Bool
    private let allowModelAutoDownload: Bool
    private let modelManager: BiRefNetModelManager
    private let u2netModelManager: U2NetModelManager
    private let matteDiskCache: MatteDiskCache
    private let renderer: ASCIIRenderer?
    private let windowController: DesktopWindowController?
    private let systemMonitor: SystemMonitor
    private let launchAtLogin: LaunchAtLoginManager
    private let lockScreenSync: LockScreenWallpaperSync

    private var governor = PlaybackGovernor()
    private let primarySession = MediaSession()
    private var perDisplaySessions: [String: MediaSession] = [:]

    private var playbackTimer: Timer?
    private var displayLink: CADisplayLink?
    private let displayLinkProxy = DisplayLinkProxy()
    private var activeDriverFPS: Double = 0
    private var lastAnimationTick: CFTimeInterval = 0

    private var saveWorkItem: DispatchWorkItem?
    private var lockScreenSyncWorkItem: DispatchWorkItem?
    private var primaryLoadGeneration: UInt64 = 0
    private var perDisplayLoadGenerations: [String: UInt64] = [:]
    private var hasStarted = false

    public init(
        settingsStore: AppSettingsStore = AppSettingsStore(),
        attachDesktopWindows: Bool = true,
        allowModelAutoDownload: Bool? = nil,
        modelManager: BiRefNetModelManager = .shared,
        u2netModelManager: U2NetModelManager = .shared,
        matteDiskCache: MatteDiskCache = .shared,
        launchAtLogin: LaunchAtLoginManager = LaunchAtLoginManager(),
        lockScreenSync: LockScreenWallpaperSync? = nil
    ) {
        self.settingsStore = settingsStore
        self.attachDesktopWindows = attachDesktopWindows
        self.allowModelAutoDownload = allowModelAutoDownload ?? attachDesktopWindows
        self.modelManager = modelManager
        self.u2netModelManager = u2netModelManager
        self.matteDiskCache = matteDiskCache
        self.launchAtLogin = launchAtLogin
        self.lockScreenSync = lockScreenSync ?? LockScreenWallpaperSync(settingsStore: settingsStore)
        let loadedConfig = settingsStore.loadConfig()
        let loadedSelection = settingsStore.loadDisplaySelection()
        self.config = loadedConfig
        self.displaySelection = loadedSelection
        self.launchAtLoginEnabled = launchAtLogin.isEnabled
        self.lockScreenSyncStatus = loadedConfig.syncLockScreenWallpaper ? "Ready" : "Off"
        self.systemMonitor = SystemMonitor()

        let createdRenderer = try? ASCIIRenderer()
        self.renderer = createdRenderer
        if let createdRenderer {
            FCLog.info("Init", "Metal renderer ready on GPU '\(createdRenderer.device.name)'")
        } else {
            FCLog.error("Init", "Failed to initialize ASCIIRenderer (Metal device or shader missing)")
        }
        FCLog.info("Init", "Loaded config: maskMode=\(loadedConfig.maskMode.rawValue) backend=\(loadedConfig.segmentationBackend.rawValue) ramBudget=\(loadedConfig.ramCacheBudgetMB)MB maxFPS=\(Int(loadedConfig.maxFPS)) colorDepth=\(loadedConfig.colorDepth.rawValue)")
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
        refreshAIModelStatus()
        refreshMatteCacheStatus()

        if let saved = settingsStore.loadMediaURL() {
            FCLog.info("Startup", "Restoring saved wallpaper: \(saved.url.path) (securityScoped=\(saved.isSecurityScoped))")
            if saved.isSecurityScoped, saved.url.startAccessingSecurityScopedResource() {
                primarySession.scopedURL = saved.url
            }
            Task { [weak self] in
                await self?.loadMedia(from: saved.url, persistSelection: false)
            }
        } else if let savedPreset = settingsStore.loadPrimaryPreset() {
            FCLog.info("Startup", "Restoring saved preset wallpaper: \(savedPreset.rawValue)")
            selectPreset(savedPreset, persistSelection: false)
        } else {
            FCLog.info("Startup", "No saved wallpaper found")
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

        let perDisplaySavedPresets = settingsStore.loadPerDisplayPresets()
        for (uuid, preset) in perDisplaySavedPresets where perDisplaySaved[uuid] == nil {
            selectPreset(preset, forDisplayUUID: uuid, persistSelection: false)
        }
    }

    public func shutdown() {
        lockScreenSyncWorkItem?.cancel()
        lockScreenSyncWorkItem = nil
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

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAtLogin.setEnabled(enabled)
            launchAtLoginEnabled = launchAtLogin.isEnabled
        } catch {
            launchAtLoginEnabled = launchAtLogin.isEnabled
            lastErrorMessage = error.localizedDescription
        }
    }

    public func syncLockScreenWallpapersNow() {
        lockScreenSyncWorkItem?.cancel()
        lockScreenSyncWorkItem = nil
        guard attachDesktopWindows,
              let renderer,
              !isSyncingLockScreen else { return }

        let enabled = displaySelection.enabledDisplays(from: connectedDisplays)
        let hasPrimarySource = primarySession.hasActiveSource
        let hasAnySeparateSource = displaySelection.wallpaperMode == .separate
            && perDisplaySessions.values.contains { $0.hasActiveSource }
        guard !enabled.isEmpty, hasPrimarySource || hasAnySeparateSource else { return }

        let mode = displaySelection.wallpaperMode
        let snapshotConfig = config
        let payloadClosure = makePayloadClosure(mode: mode, enabled: enabled)
        let syncHelper = lockScreenSync

        isSyncingLockScreen = true
        lockScreenSyncStatus = "Syncing…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let count = try await syncHelper.sync(
                    displays: enabled,
                    payloadForDisplay: payloadClosure,
                    renderer: renderer,
                    config: snapshotConfig
                )
                self.isSyncingLockScreen = false
                if count > 0 {
                    let df = DateFormatter()
                    df.timeStyle = .short
                    self.lockScreenSyncStatus = "Synced \(count) display\(count == 1 ? "" : "s") · \(df.string(from: Date()))"
                } else {
                    self.lockScreenSyncStatus = "Ready"
                }
            } catch {
                self.isSyncingLockScreen = false
                self.lockScreenSyncStatus = "Sync failed"
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func scheduleLockScreenSync(delay: TimeInterval = 0.75) {
        lockScreenSyncWorkItem?.cancel()
        lockScreenSyncWorkItem = nil
        guard attachDesktopWindows, config.syncLockScreenWallpaper else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncLockScreenWallpapersNow()
            }
        }
        lockScreenSyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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
        settingsStore.clearAllPerDisplayPresets()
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

    public func presetForDisplay(_ displayUUID: String) -> BuiltInWallpaperPreset? {
        perDisplaySessions[displayUUID]?.preset
    }

    public func assignedMediaDetail(for displayUUID: String) -> String {
        perDisplaySessions[displayUUID]?.detailText ?? ""
    }

    // MARK: - Built-in Procedural Wallpaper Presets

    public func selectPreset(
        _ preset: BuiltInWallpaperPreset,
        forDisplayUUID uuid: String? = nil,
        persistSelection: Bool = true
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let detail = "Built-in Preset · GPU Live · 0 MB"

        if let uuid {
            perDisplayLoadGenerations[uuid] = (perDisplayLoadGenerations[uuid] ?? 0) &+ 1
            let session = sessionForDisplay(uuid)
            session.release()
            session.stopScopedAccess()
            session.preset = preset
            session.kind = .preset
            session.presetElapsedTime = 0
            session.lastPresetTickTime = now
            session.detailText = detail
            if persistSelection {
                settingsStore.savePerDisplayMediaURL(nil, forDisplayUUID: uuid)
                settingsStore.savePerDisplayPreset(preset, forDisplayUUID: uuid)
            }
            perDisplayMediaVersion &+= 1
        } else {
            primaryLoadGeneration &+= 1
            isLoadingMedia = false
            lastErrorMessage = nil
            primarySession.release()
            primarySession.stopScopedAccess()
            primarySession.preset = preset
            primarySession.kind = .preset
            primarySession.presetElapsedTime = 0
            primarySession.lastPresetTickTime = now
            primarySession.detailText = detail
            currentMediaURL = nil
            currentPreset = preset
            currentMediaKind = .preset
            mediaDetailText = detail
            if persistSelection {
                settingsStore.saveMediaURL(nil)
                settingsStore.savePrimaryPreset(preset)
            }
        }

        FCLog.info("Preset", "Activated built-in preset '\(preset.displayName)' (display=\(uuid ?? "primary"))")
        refreshRAMStatus()
        refreshMaskStatus()
        updateGovernorMediaKind()
        syncPlaybackState()
        redrawCurrentFrameNow(allDisplays: true)
        scheduleLockScreenSync()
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
        FCLog.info("Picker", "Opening NSOpenPanel for wallpaper media selection")
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose Wallpaper Media"
        panel.level = .modalPanel
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .gif, .movie, .video, .mpeg4Movie, .quickTimeMovie]
        if let dir = currentMediaURL?.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                FCLog.info("Picker", "NSOpenPanel dismissed (response=\(response.rawValue))")
                return
            }
            FCLog.info("Picker", "User selected media: \(url.path)")
            onSelect(url)
        }
    }

    public func loadAdjacentMedia(offset: Int) async {
        if let activePreset = currentPreset {
            let all = BuiltInWallpaperPreset.allCases
            guard all.count > 1, let idx = all.firstIndex(of: activePreset) else { return }
            let nextIdx = (idx + offset + all.count) % all.count
            selectPreset(all[nextIdx], persistSelection: true)
            return
        }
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
            let msg = RendererError.metalDeviceUnavailable.localizedDescription
            FCLog.error("Media", "loadMedia aborted — \(msg)")
            lastErrorMessage = msg
            return
        }

        primaryLoadGeneration &+= 1
        let generation = primaryLoadGeneration
        FCLog.info("Media", "loadMedia[gen=\(generation)] start: \(url.path) (persist=\(persistSelection))")
        isLoadingMedia = true
        lastErrorMessage = nil

        do {
            try await loadIntoSession(
                primarySession,
                url: url,
                device: device,
                isStillValid: { [weak self] in self?.primaryLoadGeneration == generation }
            )
            guard primaryLoadGeneration == generation else {
                FCLog.info("Media", "loadMedia[gen=\(generation)] superseded before completion")
                return
            }

            currentMediaURL = primarySession.url
            currentPreset = nil
            currentMediaKind = primarySession.kind
            mediaDetailText = primarySession.detailText
            if persistSelection {
                settingsStore.savePrimaryPreset(nil)
                settingsStore.saveMediaURL(url)
            }
            isLoadingMedia = false
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
            FCLog.info("Media", "loadMedia[gen=\(generation)] ready: kind=\(primarySession.kind?.rawValue ?? "nil") detail='\(primarySession.detailText)' drawCount=\(drawCount)")
            scheduleLockScreenSync()
            ensureSubjectMasksIfNeeded()
        } catch {
            guard primaryLoadGeneration == generation else { return }
            FCLog.error("Media", "loadMedia[gen=\(generation)] FAILED: \(error.localizedDescription)")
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

            if persistSelection {
                settingsStore.savePerDisplayPreset(nil, forDisplayUUID: uuid)
                settingsStore.savePerDisplayMediaURL(url, forDisplayUUID: uuid)
            }
            isLoadingMedia = false
            perDisplayMediaVersion &+= 1
            updateGovernorMediaKind()
            syncPlaybackState()
            redrawCurrentFrameNow(allDisplays: true)
            scheduleLockScreenSync()
            ensureSubjectMasksIfNeeded()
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
        currentPreset = nil
        currentMediaKind = nil
        mediaDetailText = ""
        lastErrorMessage = nil
        settingsStore.saveMediaURL(nil)
        settingsStore.savePrimaryPreset(nil)
        refreshRAMStatus()
        updateGovernorMediaKind()
        syncPlaybackState()
        let hasRemainingMedia = displaySelection.wallpaperMode == .separate
            && perDisplaySessions.values.contains { $0.hasActiveSource }
        if !hasRemainingMedia && attachDesktopWindows {
            lockScreenSyncWorkItem?.cancel()
            lockScreenSyncWorkItem = nil
            lockScreenSync.restoreOriginalWallpapers(displays: connectedDisplays)
            lockScreenSyncStatus = config.syncLockScreenWallpaper ? "Ready" : "Off"
        }
    }

    public func clearMediaForDisplay(_ uuid: String) {
        perDisplayLoadGenerations[uuid] = (perDisplayLoadGenerations[uuid] ?? 0) &+ 1
        if let session = perDisplaySessions.removeValue(forKey: uuid) {
            session.release()
            session.stopScopedAccess()
        }
        settingsStore.savePerDisplayMediaURL(nil, forDisplayUUID: uuid)
        settingsStore.savePerDisplayPreset(nil, forDisplayUUID: uuid)
        perDisplayMediaVersion &+= 1
        refreshRAMStatus()
        updateGovernorMediaKind()
        syncPlaybackState()
        redrawCurrentFrameNow(allDisplays: true)
        scheduleLockScreenSync()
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
        isStillValid: @escaping @MainActor @Sendable () -> Bool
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

            let budgetMB = config.ramCacheBudgetMB
            if budgetMB > 0 {
                startRAMPreEncodeGIF(session: session, url: url, device: device, budgetMB: budgetMB, isStillValid: isStillValid)
            } else {
                refreshRAMStatus()
            }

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

            let budgetMB = config.ramCacheBudgetMB
            if budgetMB > 0 && config.maskMode == .full {
                startRAMPreEncodeVideo(
                    session: session,
                    url: url,
                    device: device,
                    maxPlaybackFPS: config.maxFPS,
                    budgetMB: budgetMB,
                    durationSeconds: provider.durationSeconds,
                    isStillValid: isStillValid
                )
            } else {
                refreshRAMStatus()
            }

        case .preset:
            break
        }
    }

    private func startRAMPreEncodeGIF(
        session: MediaSession,
        url: URL,
        device: MTLDevice,
        budgetMB: Int,
        isStillValid: @escaping @MainActor @Sendable () -> Bool
    ) {
        let sendableDevice = SendableDevice(device: device)
        let cancelFlag = AtomicFlag()
        session.cancelEncodeFlag = cancelFlag
        session.isEncodingToRAM = true
        session.ramEncodeProgress = 0
        refreshRAMStatus()

        let progressHandler: @Sendable (Double) -> Void = { [weak self, weak session] progress in
            guard !cancelFlag.get() else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, !cancelFlag.get(), isStillValid() else { return }
                session.ramEncodeProgress = progress
                self.refreshRAMStatus()
            }
        }

        session.encodeTask = Task.detached(priority: .utility) { [weak self, weak session] in
            let bank = try? await MediaPreEncoder.encodeGIF(
                url: url,
                device: sendableDevice.device,
                budgetMB: budgetMB,
                onProgress: progressHandler,
                isCancelled: { cancelFlag.get() }
            )

            await MainActor.run { [weak self, weak session] in
                guard let self, let session else { return }
                if cancelFlag.get() || !isStillValid() {
                    FCLog.info("RAM", "GIF RAM pre-encode cancelled for \(url.lastPathComponent)")
                    return
                }
                session.isEncodingToRAM = false
                session.ramEncodeProgress = bank != nil ? 1.0 : 0
                session.encodeTask = nil
                session.cancelEncodeFlag = nil

                if let bank {
                    session.ramBank = bank
                    session.ramFrameIndex = 0
                    session.nextFrameDeadline = ProcessInfo.processInfo.systemUptime + bank.duration(at: 0)
                    session.stopLiveDecoders()
                    session.detailText = String(
                        format: "%dx%d · GIF (%df) · RAM %.0f MB",
                        Int(bank.frameSize.width),
                        Int(bank.frameSize.height),
                        bank.frameCount,
                        bank.memoryMB
                    )
                    FCLog.info("RAM", "GIF RAM bank ready: \(session.detailText)")
                    if session === self.primarySession {
                        self.mediaDetailText = session.detailText
                    } else {
                        self.perDisplayMediaVersion &+= 1
                    }
                    self.syncPlaybackState()
                    self.redrawCurrentFrameNow(allDisplays: true)
                }
                self.refreshRAMStatus()
            }
        }
    }

    private func startRAMPreEncodeVideo(
        session: MediaSession,
        url: URL,
        device: MTLDevice,
        maxPlaybackFPS: Double,
        budgetMB: Int,
        durationSeconds: Double,
        isStillValid: @escaping @MainActor @Sendable () -> Bool
    ) {
        let sendableDevice = SendableDevice(device: device)
        let cancelFlag = AtomicFlag()
        session.cancelEncodeFlag = cancelFlag
        session.isEncodingToRAM = true
        session.ramEncodeProgress = 0
        refreshRAMStatus()

        let progressHandler: @Sendable (Double) -> Void = { [weak self, weak session] progress in
            guard !cancelFlag.get() else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, !cancelFlag.get(), isStillValid() else { return }
                session.ramEncodeProgress = progress
                self.refreshRAMStatus()
            }
        }

        session.encodeTask = Task.detached(priority: .utility) { [weak self, weak session] in
            let bank = try? await MediaPreEncoder.encodeVideo(
                url: url,
                device: sendableDevice.device,
                maxPlaybackFPS: maxPlaybackFPS,
                budgetMB: budgetMB,
                onProgress: progressHandler,
                isCancelled: { cancelFlag.get() }
            )

            await MainActor.run { [weak self, weak session] in
                guard let self, let session else { return }
                if cancelFlag.get() || !isStillValid() {
                    FCLog.info("RAM", "Video RAM pre-encode cancelled for \(url.lastPathComponent)")
                    return
                }
                session.isEncodingToRAM = false
                session.ramEncodeProgress = bank != nil ? 1.0 : 0
                session.encodeTask = nil
                session.cancelEncodeFlag = nil

                if let bank {
                    session.ramBank = bank
                    session.ramFrameIndex = 0
                    session.nextFrameDeadline = ProcessInfo.processInfo.systemUptime + bank.duration(at: 0)
                    // Keep AVPlayer alive when Subject Only / Background mode needs full-resolution video backgrounds.
                    if self.config.maskMode == .full {
                        session.stopLiveDecoders()
                    }
                    let durationText = durationSeconds > 0 ? String(format: "%.0fs · ", durationSeconds) : ""
                    session.detailText = String(
                        format: "%dx%d · %@%.0f FPS · RAM %.0f MB",
                        Int(bank.frameSize.width),
                        Int(bank.frameSize.height),
                        durationText,
                        bank.nativeFPS,
                        bank.memoryMB
                    )
                    FCLog.info("RAM", "Video RAM bank ready: \(session.detailText)")
                    if session === self.primarySession {
                        self.mediaDetailText = session.detailText
                    } else {
                        self.perDisplayMediaVersion &+= 1
                    }
                    self.syncPlaybackState()
                    self.redrawCurrentFrameNow(allDisplays: true)
                }
                self.refreshRAMStatus()
            }
        }
    }

    private func refreshRAMStatus() {
        var activeSessions: [MediaSession] = [primarySession]
        if displaySelection.wallpaperMode == .separate {
            activeSessions.append(contentsOf: perDisplaySessions.values)
        }
        let encoding = activeSessions.filter(\.isEncodingToRAM)
        isEncodingRAM = !encoding.isEmpty
        if let first = encoding.first {
            ramEncodeProgress = first.ramEncodeProgress
        } else {
            ramEncodeProgress = 0
        }
        let baked = activeSessions.compactMap(\.ramBank)
        isReplayingFromRAM = !baked.isEmpty
        ramBankMemoryMB = baked.reduce(0.0) { $0 + $1.memoryMB }
    }

    /// Awaits completion of any in-flight background RAM pre-encode tasks (used by unit tests).
    internal func waitForRAMEncodesForTesting() async {
        while let task = primarySession.encodeTask {
            await task.value
        }
        for session in perDisplaySessions.values {
            while let task = session.encodeTask {
                await task.value
            }
        }
    }

    /// Awaits completion of any in-flight Vision subject mask tasks (used by unit tests).
    internal func waitForSubjectMasksForTesting() async {
        while let task = primarySession.maskEncodeTask {
            await task.value
        }
        for session in perDisplaySessions.values {
            while let task = session.maskEncodeTask {
                await task.value
            }
        }
    }

    public func refreshAIModelStatus() {
        let biref = modelManager
        let u2net = u2netModelManager
        Task { @MainActor [weak self] in
            let birefInstalled = await biref.isInstalled()
            let u2netInstalled = await u2net.isInstalled()
            let birefBytes = birefInstalled ? await biref.installedSizeBytes() : 0
            let u2netBytes = u2netInstalled ? await u2net.installedSizeBytes() : 0
            guard let self else { return }
            self.isAIModelInstalled = birefInstalled || u2netInstalled
            self.aiModelSizeMB = Double(birefBytes + u2netBytes) / (1024.0 * 1024.0)
        }
    }

    public func refreshMatteCacheStatus() {
        let bytes = matteDiskCache.totalSizeBytes()
        matteCacheSizeMB = Double(bytes) / (1024.0 * 1024.0)
    }

    public func downloadAIModelNow() {
        guard !isDownloadingAIModel else { return }
        isDownloadingAIModel = true
        aiModelDownloadProgress = 0
        subjectStatusLabel = "Downloading AI Models…"
        let biref = modelManager
        let u2net = u2netModelManager
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await biref.ensureInstalled(onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.aiModelDownloadProgress = progress * 0.5
                    }
                })
                _ = try await u2net.ensureInstalled(onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.aiModelDownloadProgress = 0.5 + progress * 0.5
                    }
                })
                self.isDownloadingAIModel = false
                self.aiModelDownloadProgress = 1.0
                self.subjectStatusLabel = ""
                self.refreshAIModelStatus()
                if self.config.maskMode != .full && self.config.segmentationBackend == .birefNetLite {
                    for session in self.activeMediaSessions() {
                        session.cancelMaskEncode()
                        session.singleMaskTexture = nil
                        session.maskBank = nil
                    }
                    self.ensureSubjectMasksIfNeeded()
                }
            } catch {
                self.isDownloadingAIModel = false
                self.aiModelDownloadProgress = 0
                self.subjectStatusLabel = "Download failed"
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func removeInstalledAIModel() {
        guard !isDownloadingAIModel else { return }
        let biref = modelManager
        let u2net = u2netModelManager
        Task { @MainActor [weak self] in
            do {
                try await biref.deleteInstalledModel()
                try await u2net.deleteInstalledModel()
                self?.refreshAIModelStatus()
            } catch {
                self?.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func clearMatteCache() {
        matteDiskCache.clearAll()
        refreshMatteCacheStatus()
    }

    private func handleMaskModeChanged(from oldMode: ASCIIMaskMode, to newMode: ASCIIMaskMode) {
        guard let device = renderer?.device else { return }
        if newMode != .full {
            // Reclaim duplicate 48 MB video RAM banks while live 1080p VideoFrameProvider drives masked video.
            for session in activeMediaSessions() where session.kind == .video {
                session.cancelBackgroundEncode()
                session.ramBank = nil
            }
            refreshRAMStatus()

            ensureSubjectMasksIfNeeded()
            let sessions = activeMediaSessions()
            for session in sessions where session.kind == .video && session.videoProvider == nil {
                guard let url = session.url else { continue }
                let preferDeep = config.colorDepth.usesDeepColorPipeline
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, session.url == url, self.config.maskMode != .full else { return }
                    guard let provider = try? await VideoFrameProvider(url: url, device: device, preferDeepColor: preferDeep) else { return }
                    guard session.url == url, self.config.maskMode != .full else {
                        provider.stop()
                        return
                    }
                    session.videoProvider = provider
                    if self.decision.shouldAnimate {
                        provider.play()
                    }
                    self.syncPlaybackState()
                    self.redrawCurrentFrameNow(allDisplays: true)
                }
            }
        } else if oldMode != .full {
            // Release active mask textures (already persisted in MatteDiskCache) and restore zero-decoder RAM replay.
            for session in activeMediaSessions() {
                session.cancelMaskEncode()
                session.maskBank = nil
                session.singleMaskTexture = nil
            }
            refreshMaskStatus()

            let budgetMB = config.ramCacheBudgetMB
            for session in activeMediaSessions() where session.kind == .video {
                if session.ramBank != nil {
                    session.stopLiveDecoders()
                } else if budgetMB > 0, let url = session.url, !session.isEncodingToRAM {
                    let duration = session.videoProvider?.durationSeconds ?? 0
                    startRAMPreEncodeVideo(
                        session: session,
                        url: url,
                        device: device,
                        maxPlaybackFPS: config.maxFPS,
                        budgetMB: budgetMB,
                        durationSeconds: duration,
                        isStillValid: { [weak session] in session?.url == url }
                    )
                }
            }
            refreshRAMStatus()
            syncPlaybackState()
        }
    }

    private func activeMediaSessions() -> [MediaSession] {
        var list: [MediaSession] = [primarySession]
        if displaySelection.wallpaperMode == .separate {
            list.append(contentsOf: perDisplaySessions.values)
        }
        return list
    }

    private func ensureSubjectMasksIfNeeded() {
        guard config.maskMode != .full, let device = renderer?.device else { return }
        for session in activeMediaSessions() {
            guard let url = session.url, let kind = session.kind else { continue }
            switch kind {
            case .photo:
                guard session.singleMaskTexture == nil, !session.isEncodingMask else { continue }
                startPhotoMaskTask(session: session, url: url, device: device)
            case .gif:
                guard session.maskBank == nil, !session.isEncodingMask else { continue }
                startGIFMaskTask(session: session, url: url, device: device)
            case .video:
                guard session.maskBank == nil, !session.isEncodingMask else { continue }
                startVideoMaskTask(session: session, url: url, device: device)
            case .preset:
                break
            }
        }
    }

    private func refreshMaskStatus() {
        let encoding = activeMediaSessions().filter(\.isEncodingMask)
        isAnalyzingSubject = !encoding.isEmpty
        subjectAnalysisProgress = encoding.first?.maskEncodeProgress ?? 0
    }

    private func resolveMaskBackendAndModelURL(for kind: MediaKind) async -> (backend: SubjectSegmentationBackend, modelURL: URL?, label: String) {
        let requested = config.segmentationBackend
        guard requested == .birefNetLite else {
            FCLog.info("Mask", "Selected backend: Apple Vision (built-in)")
            return (.appleVision, nil, "Vision")
        }

        // Route videos & animated GIFs to fast every-frame U²-Net (ANE), photos to sharp BiRefNet-Lite (1024px).
        if kind == .video || kind == .gif {
            if let existing = await u2netModelManager.compiledModelURL() {
                FCLog.info("Mask", "Selected backend: U²-Net every-frame (\(existing.path))")
                return (.birefNetLite, existing, "U²-Net AI")
            }
            if allowModelAutoDownload {
                isDownloadingAIModel = true
                aiModelDownloadProgress = 0
                subjectStatusLabel = "Downloading Video AI…"
                FCLog.info("Mask", "Downloading U²-Net video/GIF model...")
                do {
                    let installed = try await u2netModelManager.ensureInstalled(onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.aiModelDownloadProgress = progress
                        }
                    })
                    isDownloadingAIModel = false
                    aiModelDownloadProgress = 1.0
                    subjectStatusLabel = ""
                    refreshAIModelStatus()
                    FCLog.info("Mask", "U²-Net ready at \(installed.path)")
                    return (.birefNetLite, installed, "U²-Net AI")
                } catch {
                    isDownloadingAIModel = false
                    aiModelDownloadProgress = 0
                    FCLog.warn("Mask", "U²-Net download failed (\(error.localizedDescription)) — checking BiRefNet fallback")
                }
            }
            if let fallback = await modelManager.compiledModelURL() {
                FCLog.info("Mask", "Falling back to BiRefNet-Lite for \(kind.rawValue)")
                return (.birefNetLite, fallback, "BiRefNet AI")
            }
            return (.appleVision, nil, "Vision")
        }

        if let existing = await modelManager.compiledModelURL() {
            FCLog.info("Mask", "Selected backend: BiRefNet-Lite (\(existing.path))")
            return (.birefNetLite, existing, "BiRefNet AI")
        }
        guard allowModelAutoDownload else {
            FCLog.info("Mask", "BiRefNet-Lite not installed and auto-download disabled — using Apple Vision fallback")
            return (.appleVision, nil, "Vision")
        }

        isDownloadingAIModel = true
        aiModelDownloadProgress = 0
        subjectStatusLabel = "Downloading AI Model…"
        FCLog.info("Mask", "Downloading BiRefNet-Lite model...")
        do {
            let installed = try await modelManager.ensureInstalled(onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.aiModelDownloadProgress = progress
                }
            })
            isDownloadingAIModel = false
            aiModelDownloadProgress = 1.0
            subjectStatusLabel = ""
            refreshAIModelStatus()
            FCLog.info("Mask", "BiRefNet-Lite ready at \(installed.path)")
            return (.birefNetLite, installed, "BiRefNet AI")
        } catch {
            isDownloadingAIModel = false
            aiModelDownloadProgress = 0
            subjectStatusLabel = "Using Vision fallback"
            FCLog.warn("Mask", "BiRefNet-Lite download failed (\(error.localizedDescription)) — falling back to Vision")
            return (.appleVision, nil, "Vision")
        }
    }

    private func startPhotoMaskTask(session: MediaSession, url: URL, device: MTLDevice) {
        let sendableDevice = SendableDevice(device: device)
        let cancelFlag = AtomicFlag()
        let cache = matteDiskCache
        session.cancelMaskFlag = cancelFlag
        session.isEncodingMask = true
        session.maskEncodeProgress = 0.2
        refreshMaskStatus()

        session.maskEncodeTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session, !cancelFlag.get(), session.url == url else { return }
            let resolved = await self.resolveMaskBackendAndModelURL(for: .photo)
            guard !cancelFlag.get(), session.url == url else { return }
            self.subjectStatusLabel = resolved.label

            let wrapped: SendableTexture? = await Task.detached(priority: .userInitiated) {
                let maskTex = try? SubjectMaskGenerator.generatePhotoMaskTexture(
                    from: url,
                    device: sendableDevice.device,
                    backend: resolved.backend,
                    compiledModelURL: resolved.modelURL,
                    diskCache: cache
                )
                return maskTex.map { SendableTexture(texture: $0) }
            }.value

            guard !cancelFlag.get(), session.url == url else { return }
            session.isEncodingMask = false
            session.maskEncodeProgress = wrapped != nil ? 1.0 : 0
            session.maskEncodeTask = nil
            session.cancelMaskFlag = nil
            if let wrapped {
                session.singleMaskTexture = wrapped.texture
                self.redrawCurrentFrameNow(allDisplays: true)
                self.scheduleLockScreenSync()
            }
            self.refreshMaskStatus()
            self.refreshMatteCacheStatus()
        }
    }

    private func startGIFMaskTask(session: MediaSession, url: URL, device: MTLDevice) {
        let sendableDevice = SendableDevice(device: device)
        let cancelFlag = AtomicFlag()
        let cache = matteDiskCache
        session.cancelMaskFlag = cancelFlag
        session.isEncodingMask = true
        session.maskEncodeProgress = 0
        refreshMaskStatus()

        let progressHandler: @Sendable (Double) -> Void = { [weak self, weak session] progress in
            guard !cancelFlag.get() else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, !cancelFlag.get(), session.url == url else { return }
                session.maskEncodeProgress = progress
                self.refreshMaskStatus()
            }
        }

        session.maskEncodeTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session, !cancelFlag.get(), session.url == url else { return }
            let resolved = await self.resolveMaskBackendAndModelURL(for: .gif)
            guard !cancelFlag.get(), session.url == url else { return }
            self.subjectStatusLabel = resolved.label

            let bank = await Task.detached(priority: .utility) { [weak self, weak session] in
                if resolved.label != "U²-Net AI",
                   let firstTex = try? SubjectMaskGenerator.generatePhotoMaskTexture(
                    from: url,
                    device: sendableDevice.device,
                    dimension: resolved.backend == .birefNetLite ? 512 : 256,
                    backend: resolved.backend,
                    compiledModelURL: resolved.modelURL
                   ) {
                    let wrapped = SendableTexture(texture: firstTex)
                    await MainActor.run { [weak self, weak session] in
                        guard let self, let session, !cancelFlag.get(), session.url == url else { return }
                        session.singleMaskTexture = wrapped.texture
                        self.redrawCurrentFrameNow(allDisplays: true)
                    }
                }
                return try? await SubjectMaskGenerator.encodeGIFMaskBank(
                    url: url,
                    device: sendableDevice.device,
                    backend: resolved.backend,
                    compiledModelURL: resolved.modelURL,
                    diskCache: cache,
                    onProgress: progressHandler,
                    isCancelled: { cancelFlag.get() }
                )
            }.value

            guard !cancelFlag.get(), session.url == url else { return }
            session.isEncodingMask = false
            session.maskEncodeProgress = bank != nil ? 1.0 : 0
            session.maskEncodeTask = nil
            session.cancelMaskFlag = nil
            if let bank {
                session.maskBank = bank
                self.redrawCurrentFrameNow(allDisplays: true)
                self.scheduleLockScreenSync()
            }
            self.refreshMaskStatus()
            self.refreshMatteCacheStatus()
        }
    }

    private func startVideoMaskTask(session: MediaSession, url: URL, device: MTLDevice) {
        let sendableDevice = SendableDevice(device: device)
        let cancelFlag = AtomicFlag()
        let cache = matteDiskCache
        session.cancelMaskFlag = cancelFlag
        session.isEncodingMask = true
        session.maskEncodeProgress = 0
        refreshMaskStatus()

        let progressHandler: @Sendable (Double) -> Void = { [weak self, weak session] progress in
            guard !cancelFlag.get() else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, !cancelFlag.get(), session.url == url else { return }
                session.maskEncodeProgress = progress
                self.refreshMaskStatus()
            }
        }

        session.maskEncodeTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session, !cancelFlag.get(), session.url == url else { return }
            let resolved = await self.resolveMaskBackendAndModelURL(for: .video)
            guard !cancelFlag.get(), session.url == url else { return }
            self.subjectStatusLabel = resolved.label

            let bank = await Task.detached(priority: .utility) { [weak self, weak session] in
                if let initialTex = try? await SubjectMaskGenerator.generateInitialVideoMaskTexture(
                    from: url,
                    device: sendableDevice.device,
                    backend: resolved.backend,
                    compiledModelURL: resolved.modelURL
                ) {
                    let wrapped = SendableTexture(texture: initialTex)
                    await MainActor.run { [weak self, weak session] in
                        guard let self, let session, !cancelFlag.get(), session.url == url else { return }
                        session.singleMaskTexture = wrapped.texture
                        self.redrawCurrentFrameNow(allDisplays: true)
                    }
                }
                return try? await SubjectMaskGenerator.encodeVideoMaskBank(
                    url: url,
                    device: sendableDevice.device,
                    backend: resolved.backend,
                    compiledModelURL: resolved.modelURL,
                    diskCache: cache,
                    onProgress: progressHandler,
                    isCancelled: { cancelFlag.get() }
                )
            }.value

            guard !cancelFlag.get(), session.url == url else { return }
            session.isEncodingMask = false
            session.maskEncodeProgress = bank != nil ? 1.0 : 0
            session.maskEncodeTask = nil
            session.cancelMaskFlag = nil
            if let bank {
                session.maskBank = bank
                self.redrawCurrentFrameNow(allDisplays: true)
                self.scheduleLockScreenSync()
            }
            self.refreshMaskStatus()
            self.refreshMatteCacheStatus()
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
        } else if kinds.contains(.preset) {
            governor.inputs.mediaKind = .preset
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
        let oldDecision = decision
        let newDecision = governor.decision
        decision = newDecision
        if newDecision != oldDecision {
            let reasons = newDecision.pauseReasons.map(\.displayLabel).joined(separator: ",")
            FCLog.info("Governor", "shouldAnimate=\(newDecision.shouldAnimate) effectiveFPS=\(Int(newDecision.effectiveFPS)) pauseReasons=[\(reasons)]")
        }

        let shouldPollOcclusion = newDecision.shouldAnimate || newDecision.pauseReasons.contains(.allDisplaysOccluded)
        systemMonitor.setOcclusionPollingActive(shouldPollOcclusion)

        guard newDecision.shouldAnimate, newDecision.effectiveFPS > 0 else {
            stopDriver()
            primarySession.pause()
            for session in perDisplaySessions.values { session.pause() }
            return
        }

        primarySession.playIfVideo()
        var activeSessions: [MediaSession] = [primarySession]
        if displaySelection.wallpaperMode == .separate {
            for session in perDisplaySessions.values {
                session.playIfVideo()
                activeSessions.append(session)
            }
        } else {
            for session in perDisplaySessions.values { session.pause() }
        }

        // Pace driver strictly to source native FPS so RAM replay / 30fps video never wakes unnecessarily.
        let maxSourceFPS = activeSessions
            .filter { $0.kind?.isAnimated == true }
            .map(\.sourceMaxFPS)
            .max() ?? newDecision.effectiveFPS
        let targetFPS = min(newDecision.effectiveFPS, max(1.0, maxSourceFPS))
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

        let useLiveVideoForMask = config.maskMode != .full
        for session in sessionsToTick {
            if useLiveVideoForMask, session.kind == .video, let provider = session.videoProvider {
                if provider.copyLatestFrame() != nil {
                    anyUpdated = true
                }
                continue
            }

            if let bank = session.ramBank {
                if now >= session.nextFrameDeadline {
                    session.ramFrameIndex = (session.ramFrameIndex + 1) % bank.frameCount
                    session.nextFrameDeadline = now + bank.duration(at: session.ramFrameIndex)
                    anyUpdated = true
                }
                continue
            }

            switch session.kind {
            case .photo, .none:
                break
            case .preset:
                let dt = session.lastPresetTickTime > 0 ? (now - session.lastPresetTickTime) : (1.0 / max(1.0, activeDriverFPS))
                session.lastPresetTickTime = now
                session.presetElapsedTime += min(0.1, max(0.0, dt))
                anyUpdated = true
            case .gif:
                guard let actor = session.gifActor, !session.isDecodingGIFFrame, now >= session.nextGIFFrameDeadline else { continue }
                session.isDecodingGIFFrame = true
                Task { [weak self, weak session] in
                    let frame = try? await actor.nextFrame()
                    guard let self, let session, session.ramBank == nil else { return }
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
        let hasPrimarySource = primarySession.hasActiveSource
        let hasAnySeparateSource = displaySelection.wallpaperMode == .separate && perDisplaySessions.values.contains { $0.hasActiveSource }
        guard hasPrimarySource || hasAnySeparateSource else { return }

        drawCount += 1
        guard let windowController else { return }

        let activeFilter: Set<CGDirectDisplayID>? = allDisplays ? nil : {
            let ids = governor.activeDisplayIDs
            return ids.isEmpty ? Set<CGDirectDisplayID>() : ids
        }()
        if let filter = activeFilter, filter.isEmpty { return }

        let mode = displaySelection.wallpaperMode
        windowController.draw(
            payloadForDisplay: makePayloadClosure(mode: mode, enabled: enabled),
            config: config,
            activeDisplayIDs: activeFilter
        )
    }

    private func makePayloadClosure(
        mode: MultiDisplayWallpaperMode,
        enabled: [DisplayDescriptor]
    ) -> (DisplayDescriptor) -> DisplayDrawPayload? {
        let unionFrame = (mode == .span) ? DisplaySpanLayout.unionFrame(of: enabled) : .zero
        let maskMode = config.maskMode
        return { descriptor in
            switch mode {
            case .mirror:
                return self.primarySession.makePayload(maskMode: maskMode)
            case .span:
                let region = DisplaySpanLayout.viewportRegion(for: descriptor.frame, in: unionFrame)
                let framingSize = CGSize(
                    width: unionFrame.width * descriptor.backingScaleFactor,
                    height: unionFrame.height * descriptor.backingScaleFactor
                )
                return self.primarySession.makePayload(
                    maskMode: maskMode,
                    viewportRegion: region,
                    framingViewportSize: framingSize
                )
            case .separate:
                let session = self.perDisplaySessions[descriptor.uuid] ?? self.primarySession
                return session.makePayload(maskMode: maskMode)
            }
        }
    }
}
