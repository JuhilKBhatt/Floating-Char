import FloatingCharCore
import SwiftUI

/// Settings tab showing real-time CPU/RAM/GPU/FPS telemetry, 120 Hz ProMotion refresh controls,
/// Power Governor status, version number, and reset actions.
struct SettingsAndDiagnosticsView: View {
    @ObservedObject var coordinator: WallpaperCoordinator
    @ObservedObject var performanceMonitor: PerformanceMonitor

    private static let refreshPresets: [Double] = [24, 30, 60, 120]

    init(coordinator: WallpaperCoordinator) {
        self.coordinator = coordinator
        self.performanceMonitor = coordinator.performanceMonitor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            InsetGroupCard {
                HStack {
                    SectionHeaderLabel(title: "Real-Time Performance", systemImage: "gauge.with.dots.needle.33percent")
                    Spacer()
                    AppleStatusPill(
                        text: performanceMonitor.isMonitoring ? "LIVE" : "IDLE",
                        tint: .green
                    )
                }

                telemetryGrid

                HStack {
                    Text("Governor State")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(governorSummary)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Frame Rate & Power", systemImage: "bolt.batteryblock")

                HStack(spacing: 5) {
                    ForEach(Self.refreshPresets, id: \.self) { hz in
                        refreshRateButton(hz)
                    }
                }

                InspectorSliderRow(
                    title: "Max Refresh Rate",
                    value: $coordinator.config.maxFPS,
                    range: ASCIIVisualConfig.fpsRange,
                    format: "%.0f Hz"
                )

                Toggle("Pause in Low Power Mode", isOn: $coordinator.config.pauseOnLowPower)
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("RAM Replay Cache")
                            .font(.system(size: 12))
                        Spacer()
                        Text(ramCacheBadgeText)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Picker("RAM Replay Cache", selection: ramCacheBudgetBinding) {
                        ForEach(RAMFrameBankPlanner.supportedBudgetsMB, id: \.self) { mb in
                            Text(Self.budgetLabel(mb)).tag(mb)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.mini)

                    Text("Pre-encodes videos & GIFs into GPU memory at load so decoders shut down completely during replay.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                if coordinator.currentMediaKind?.isAnimated == true {
                    HStack(spacing: 8) {
                        Button {
                            coordinator.toggleUserPause()
                        } label: {
                            Label(
                                coordinator.isUserPaused ? "Resume" : "Pause",
                                systemImage: coordinator.isUserPaused ? "play.fill" : "pause.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)

                        Button {
                            coordinator.replayMedia()
                        } label: {
                            Label("Replay", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                    }
                }
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Foreground AI Extraction", systemImage: "sparkles.rectangle.stack")

                Picker("Engine", selection: $coordinator.config.segmentationBackend) {
                    ForEach(SubjectSegmentationBackend.allCases, id: \.self) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }
                .controlSize(.small)

                if coordinator.isDownloadingAIModel {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Downloading BiRefNet-Lite (MIT)…")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f%%", coordinator.aiModelDownloadProgress * 100))
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.blue)
                        }
                        ProgressView(value: coordinator.aiModelDownloadProgress)
                            .controlSize(.small)
                    }
                } else {
                    HStack {
                        Text(
                            coordinator.isAIModelInstalled
                                ? String(format: "Ready · %.0f MB disk · 0 MB idle RAM", coordinator.aiModelSizeMB)
                                : "Not downloaded (~78 MB, MIT)"
                        )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        Spacer()
                        if coordinator.isAIModelInstalled {
                            Button("Remove") {
                                coordinator.removeInstalledAIModel()
                            }
                            .controlSize(.mini)
                        } else {
                            Button("Download") {
                                coordinator.downloadAIModelNow()
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                Divider()

                HStack {
                    Text(String(format: "Saved Mattes · %.1f MB", coordinator.matteCacheSizeMB))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Cache") {
                        coordinator.clearMatteCache()
                    }
                    .controlSize(.mini)
                    .disabled(coordinator.matteCacheSizeMB < 0.05)
                }

                Text("BiRefNet-Lite (1024px) for Photos · U²-Net (Every-Frame ANE) for Videos & GIFs. Extracted mattes cache on disk and workers exit immediately for 0 MB idle AI RAM.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "System & Lock Screen", systemImage: "lock.display")

                HStack {
                    Toggle("Launch at Login", isOn: launchAtLoginBinding)
                        .font(.system(size: 12))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Spacer()
                    Text(coordinator.launchAtLoginBackendLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                Divider()

                Toggle("Sync Lock Screen & Startup", isOn: $coordinator.config.syncLockScreenWallpaper)
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                HStack {
                    Text(coordinator.lockScreenSyncStatus)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        coordinator.syncLockScreenWallpapersNow()
                    } label: {
                        Text(coordinator.isSyncingLockScreen ? "Syncing…" : "Sync Now")
                    }
                    .controlSize(.mini)
                    .disabled(coordinator.currentMediaURL == nil || coordinator.isSyncingLockScreen)
                }

                Text("macOS hides live app windows on the Lock Screen and during boot. Syncing writes a crisp ASCII snapshot to your system wallpaper so it stays visible while locked and at startup.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InsetGroupCard {
                HStack(spacing: 12) {
                    FloatingCharLogoView(size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Floating-Char")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(AppVersion.displayString)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("Metal 10-Bit Display P3 · Up to 120 Hz")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }

                Divider()

                HStack(spacing: 8) {
                    Button("Reset Style") {
                        coordinator.resetDefaults()
                    }
                    .controlSize(.small)

                    Button("Reset Displays") {
                        coordinator.resetDisplayLayout()
                    }
                    .controlSize(.small)

                    Spacer()
                }
            }
        }
        .onAppear {
            coordinator.performanceMonitor.startMonitoring()
            coordinator.refreshAIModelStatus()
            coordinator.refreshMatteCacheStatus()
        }
        .onDisappear {
            coordinator.performanceMonitor.stopMonitoring()
        }
    }

    private var telemetryGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]
        return LazyVGrid(columns: columns, spacing: 8) {
            metricTile(
                title: "CPU Usage",
                value: String(format: "%.1f%%", performanceMonitor.cpuPercent),
                icon: "cpu",
                tint: performanceMonitor.cpuPercent < 5 ? .green : .orange
            )
            metricTile(
                title: "Memory",
                value: String(format: "%.0f MB", performanceMonitor.memoryMB),
                icon: "memorychip",
                tint: .blue
            )
            metricTile(
                title: "GPU Frame",
                value: performanceMonitor.gpuFrameMS > 0
                    ? String(format: "%.2f ms", performanceMonitor.gpuFrameMS)
                    : "Idle",
                icon: "sparkles.tv",
                tint: .purple
            )
            metricTile(
                title: "Frame Rate",
                value: performanceMonitor.liveFPS > 0
                    ? String(format: "%.0f FPS", performanceMonitor.liveFPS)
                    : "Static · 0",
                icon: "waveform.path.ecg",
                tint: .teal
            )
        }
    }

    private func metricTile(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func refreshRateButton(_ hz: Double) -> some View {
        let isActive = abs(coordinator.config.maxFPS - hz) < 0.5
        return Button("\(Int(hz)) Hz") {
            coordinator.config.maxFPS = hz
            coordinator.flushPendingPersistence()
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : Color.secondary)
        .controlSize(.mini)
        .frame(maxWidth: .infinity)
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { coordinator.launchAtLoginEnabled },
            set: { coordinator.setLaunchAtLogin($0) }
        )
    }

    private var ramCacheBudgetBinding: Binding<Int> {
        Binding(
            get: { coordinator.config.ramCacheBudgetMB },
            set: { newValue in
                coordinator.config.ramCacheBudgetMB = newValue
                coordinator.flushPendingPersistence()
            }
        )
    }

    private static func budgetLabel(_ mb: Int) -> String {
        mb == 0 ? "Off" : "\(mb)M"
    }

    private var ramCacheBadgeText: String {
        if coordinator.isEncodingRAM {
            return String(format: "Caching %.0f%%", coordinator.ramEncodeProgress * 100)
        }
        if coordinator.isReplayingFromRAM {
            return String(format: "Active · %.0f MB", coordinator.ramBankMemoryMB)
        }
        if coordinator.config.ramCacheBudgetMB == 0 {
            return "Stream"
        }
        return "\(coordinator.config.ramCacheBudgetMB) MB cap"
    }

    private var governorSummary: String {
        if coordinator.currentMediaKind == .photo {
            return "Static (0% idle)"
        }
        if coordinator.isEncodingRAM {
            return String(format: "Caching RAM · %.0f%%", coordinator.ramEncodeProgress * 100)
        }
        if coordinator.decision.shouldAnimate {
            let suffix = coordinator.isReplayingFromRAM ? " · RAM" : ""
            return "Active · ≤\(Int(coordinator.decision.effectiveFPS)) Hz\(suffix)"
        }
        return coordinator.decision.pauseReasons.first?.displayLabel ?? "Paused"
    }
}
