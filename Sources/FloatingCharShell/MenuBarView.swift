import AppKit
import FloatingCharCore
import SwiftUI

private enum RampPreset: String, CaseIterable, Identifiable {
    case standard, dense, minimal, blocks, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: "Standard"
        case .dense: "Dense"
        case .minimal: "Minimal"
        case .blocks: "Blocks"
        case .custom: "Custom"
        }
    }

    static func from(_ ramp: CharacterRamp) -> RampPreset {
        switch ramp {
        case .standard: .standard
        case .dense: .dense
        case .minimal: .minimal
        case .blocks: .blocks
        case .custom: .custom
        }
    }
}

/// Compact menu bar popover controlling wallpaper media, ASCII visual style, and playback.
public struct MenuBarView: View {
    @ObservedObject private var coordinator: WallpaperCoordinator
    @State private var customRampText: String = CharacterRamp.standardCharacters

    public init(coordinator: WallpaperCoordinator) {
        self.coordinator = coordinator
        if case .custom(let chars) = coordinator.config.ramp {
            _customRampText = State(initialValue: chars)
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()
            mediaSection
            Divider()
            styleSection
            Divider()
            playbackSection
            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 300)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Floating-Char")
                    .font(.headline)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
        }
    }

    private var statusText: String {
        if let kind = coordinator.currentMediaKind {
            if kind == .photo {
                return "Static photo (0% idle)"
            }
            if coordinator.decision.shouldAnimate {
                return "Playing \(kind.rawValue.uppercased()) at ≤\(Int(coordinator.decision.effectiveFPS)) FPS"
            }
            let reason = coordinator.decision.pauseReasons.first?.displayLabel ?? "Paused"
            return "Paused: \(reason)"
        }
        return "Choose a photo, GIF, or video"
    }

    private var statusBadge: some View {
        Circle()
            .fill(badgeColor)
            .frame(width: 9, height: 9)
    }

    private var badgeColor: Color {
        if coordinator.currentMediaKind == .photo { return .blue }
        if coordinator.decision.shouldAnimate { return .green }
        return .orange
    }

    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Choose Media…") {
                    coordinator.pickMediaWithPanel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if coordinator.currentMediaURL != nil {
                    Button("Clear") {
                        coordinator.clearMedia()
                    }
                    .controlSize(.small)
                }
            }

            if let url = coordinator.currentMediaURL {
                Text(url.lastPathComponent)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }

            if let err = coordinator.lastErrorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var styleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Ramp", selection: rampPresetBinding) {
                ForEach(RampPreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .controlSize(.small)

            if case .custom = coordinator.config.ramp {
                TextField("Dark → Bright", text: $customRampText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onChange(of: customRampText) { _, newValue in
                        coordinator.config.ramp = .custom(newValue)
                    }
            }

            Picker("Color", selection: $coordinator.config.colorMode) {
                ForEach(ColorMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .controlSize(.small)

            if coordinator.config.colorMode == .tinted || coordinator.config.colorMode == .inverted {
                ColorPicker("Tint", selection: tintColorBinding, supportsOpacity: false)
                    .controlSize(.small)
            }

            Picker("Scale", selection: $coordinator.config.scalingMode) {
                ForEach(ScalingMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)

            labeledSlider("Cell Size", value: $coordinator.config.cellWidth, range: ASCIIVisualConfig.cellWidthRange, format: "%.0f px")
            labeledSlider("Brightness", value: $coordinator.config.brightness, range: ASCIIVisualConfig.brightnessRange, format: "%+.2f")
            labeledSlider("Contrast", value: $coordinator.config.contrast, range: ASCIIVisualConfig.contrastRange, format: "%.2f")
            labeledSlider("Gamma", value: $coordinator.config.gamma, range: ASCIIVisualConfig.gammaRange, format: "%.2f")
        }
    }

    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            labeledSlider("FPS Cap", value: $coordinator.config.maxFPS, range: ASCIIVisualConfig.fpsRange, format: "%.0f FPS")

            Toggle("Pause in Low Power Mode", isOn: $coordinator.config.pauseOnLowPower)
                .controlSize(.small)

            if coordinator.currentMediaKind?.isAnimated == true {
                Button(coordinator.isUserPaused ? "Resume Playback" : "Pause Playback") {
                    coordinator.toggleUserPause()
                }
                .controlSize(.small)
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Button("Reset Defaults") {
                coordinator.resetDefaults()
            }
            .controlSize(.small)
            Spacer()
            Button("Quit") {
                coordinator.shutdown()
                NSApp.terminate(nil)
            }
            .controlSize(.small)
        }
    }

    private func labeledSlider(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .controlSize(.mini)
        }
    }

    private var rampPresetBinding: Binding<RampPreset> {
        Binding(
            get: { RampPreset.from(coordinator.config.ramp) },
            set: { preset in
                switch preset {
                case .standard: coordinator.config.ramp = .standard
                case .dense: coordinator.config.ramp = .dense
                case .minimal: coordinator.config.ramp = .minimal
                case .blocks: coordinator.config.ramp = .blocks
                case .custom: coordinator.config.ramp = .custom(customRampText)
                }
            }
        )
    }

    private var tintColorBinding: Binding<Color> {
        Binding(
            get: {
                let c = coordinator.config.tintColor
                return Color(red: c.red, green: c.green, blue: c.blue)
            },
            set: { color in
                guard let nsColor = NSColor(color).usingColorSpace(.sRGB) else { return }
                coordinator.config.tintColor = RGBColor(
                    red: Double(nsColor.redComponent),
                    green: Double(nsColor.greenComponent),
                    blue: Double(nsColor.blueComponent)
                )
            }
        )
    }
}
