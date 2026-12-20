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

    private var governorSummary: String {
        if coordinator.currentMediaKind == .photo {
            return "Static (0% idle)"
        }
        if coordinator.decision.shouldAnimate {
            return "Active · ≤\(Int(coordinator.decision.effectiveFPS)) Hz"
        }
        return coordinator.decision.pauseReasons.first?.displayLabel ?? "Paused"
    }
}
