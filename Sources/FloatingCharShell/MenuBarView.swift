import AppKit
import FloatingCharCore
import SwiftUI

private enum RampPreset: String, CaseIterable, Identifiable {
    case dense, standard, minimal, blocks, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .dense: "Dense"
        case .standard: "Standard"
        case .minimal: "Minimal"
        case .blocks: "Blocks"
        case .custom: "Custom"
        }
    }

    static func from(_ ramp: CharacterRamp) -> RampPreset {
        switch ramp {
        case .dense: .dense
        case .standard: .standard
        case .minimal: .minimal
        case .blocks: .blocks
        case .custom: .custom
        }
    }
}

/// Shared HD ASCII control panel used inside both the menu bar popover and detached Inspector window.
public struct MenuBarView: View {
    @ObservedObject private var coordinator: WallpaperCoordinator
    private let onPopOut: (() -> Void)?

    @State private var customRampText: String = CharacterRamp.standardCharacters
    @State private var tintHue: Double = 0.38

    private static let swatchColors: [(name: String, color: FloatingCharCore.RGBColor)] = [
        ("Green", .terminalGreen),
        ("Cyan", .electricCyan),
        ("Magenta", .neonMagenta),
        ("Amber", .warmAmber),
        ("Violet", .royalViolet),
        ("Coral", .coralRed),
        ("Ice", .iceBlue),
        ("White", .white)
    ]

    public init(coordinator: WallpaperCoordinator, onPopOut: (() -> Void)? = nil) {
        self.coordinator = coordinator
        self.onPopOut = onPopOut
        if case .custom(let chars) = coordinator.config.ramp {
            _customRampText = State(initialValue: chars)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    mediaSection
                    Divider()
                    presetsSection
                    Divider()
                    hdColorSection
                    Divider()
                    glyphSection
                    Divider()
                    playbackSection
                }
                .padding(14)
            }

            Divider()
            footerSection
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 320, idealWidth: onPopOut == nil ? 360 : 340, maxHeight: onPopOut == nil ? 900 : 580)
    }

    private var headerSection: some View {
        HStack(spacing: 8) {
            statusBadge
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Floating-Char")
                        .font(.headline)
                    Text(coordinator.config.colorDepth.shortBadge)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.secondary.opacity(0.18)))
                }
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if coordinator.isLoadingMedia {
                ProgressView()
                    .controlSize(.small)
            }
            if let onPopOut {
                Button {
                    onPopOut()
                } label: {
                    Image(systemName: "macwindow.on.rectangle")
                }
                .buttonStyle(.borderless)
                .help("Open floating Inspector window")
            }
        }
    }

    private var statusText: String {
        if coordinator.isLoadingMedia { return "Loading wallpaper…" }
        if let kind = coordinator.currentMediaKind {
            if kind == .photo { return "Static photo · 0% idle" }
            if coordinator.decision.shouldAnimate {
                return "\(kind.rawValue.uppercased()) · ≤\(Int(coordinator.decision.effectiveFPS)) FPS"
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
        if coordinator.isLoadingMedia { return .yellow }
        if coordinator.currentMediaKind == .photo { return .blue }
        if coordinator.decision.shouldAnimate { return .green }
        return .orange
    }

    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("Choose Media…") {
                    coordinator.pickMediaWithPanel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if coordinator.currentMediaURL != nil {
                    Button {
                        Task { await coordinator.loadAdjacentMedia(offset: -1) }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .controlSize(.small)
                    .help("Previous media in folder")

                    Button {
                        Task { await coordinator.loadAdjacentMedia(offset: 1) }
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .controlSize(.small)
                    .help("Next media in folder")

                    Spacer()
                    Button("Clear") {
                        coordinator.clearMedia()
                    }
                    .controlSize(.small)
                }
            }

            if let url = coordinator.currentMediaURL {
                VStack(alignment: .leading, spacing: 1) {
                    Text(url.lastPathComponent)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !coordinator.mediaDetailText.isEmpty {
                        Text(coordinator.mediaDetailText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let err = coordinator.lastErrorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Quick Presets")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                ForEach(StylePreset.allCases) { preset in
                    Button(preset.displayName) {
                        coordinator.applyPreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
    }

    private var hdColorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("HD & Multi-Color")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 4) {
                ForEach(HDDensityPreset.allCases, id: \.self) { preset in
                    densityButton(preset)
                }
            }

            labeledSlider("Cell Size", value: $coordinator.config.cellWidth, range: ASCIIVisualConfig.cellWidthRange, format: "%.1f pt")

            Picker("Color Depth", selection: $coordinator.config.colorDepth) {
                ForEach(ColorDepth.allCases, id: \.self) { depth in
                    Text(depth.displayName).tag(depth)
                }
            }
            .controlSize(.small)

            Picker("Color Mode", selection: $coordinator.config.colorMode) {
                ForEach(ColorMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .controlSize(.small)

            if coordinator.config.colorMode == .palette {
                Picker("Palette", selection: $coordinator.config.palette) {
                    ForEach(ColorPalette.allCases, id: \.self) { pal in
                        Text(pal.displayName).tag(pal)
                    }
                }
                .controlSize(.small)
            }

            if coordinator.config.colorMode == .tinted || coordinator.config.colorMode == .inverted {
                nonDismissingTintControls
            }

            if coordinator.config.colorMode == .fullColor {
                Toggle("Per-Pixel HD Color", isOn: $coordinator.config.perPixelColor)
                    .controlSize(.small)
            }

            labeledSlider("Sharpness", value: $coordinator.config.sharpness, range: ASCIIVisualConfig.sharpnessRange, format: "%.2f")
            labeledSlider("Vibrancy", value: $coordinator.config.saturation, range: ASCIIVisualConfig.saturationRange, format: "%.2f")
            labeledSlider("Ambient Underlay", value: $coordinator.config.backgroundBleed, range: ASCIIVisualConfig.backgroundBleedRange, format: "%.2f")
        }
    }

    /// Swatch presets + inline hue slider avoid macOS `ColorPicker` closing `MenuBarExtra(.window)`.
    private var nonDismissingTintControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(Self.swatchColors, id: \.name) { item in
                    swatchButton(name: item.name, color: item.color)
                }
            }
            labeledSlider("Tint Hue", value: $tintHue, range: 0...1, format: "%.2f")
                .onChange(of: tintHue) { _, newValue in
                    coordinator.config.tintColor = FloatingCharCore.RGBColor.fromHSV(hue: newValue)
                }
        }
    }

    private func densityButton(_ preset: HDDensityPreset) -> some View {
        let isActive = abs(coordinator.config.cellWidth - preset.cellWidthPoints) < 0.4
        return Button(preset.displayName) {
            coordinator.config.cellWidth = preset.cellWidthPoints
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : Color.secondary)
        .controlSize(.mini)
    }

    private func swatchButton(name: String, color: FloatingCharCore.RGBColor) -> some View {
        let isSelected: Bool = coordinator.config.tintColor == color
        let strokeColor: Color = Color.primary.opacity(isSelected ? 0.9 : 0.2)
        let lineWidth: CGFloat = isSelected ? 2 : 1
        let fillColor = Color(red: color.red, green: color.green, blue: color.blue)
        return Button {
            coordinator.config.tintColor = color
        } label: {
            Circle()
                .fill(fillColor)
                .frame(width: 16, height: 16)
                .overlay(
                    Circle().strokeBorder(strokeColor, lineWidth: lineWidth)
                )
        }
        .buttonStyle(.plain)
        .help(name)
    }

    private var glyphSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Glyphs & Tone")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("Ramp", selection: rampPresetBinding) {
                ForEach(RampPreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .controlSize(.small)
            .onChange(of: coordinator.config.ramp) { _, newRamp in
                if case .custom(let chars) = newRamp, customRampText != chars {
                    customRampText = chars
                }
            }

            if case .custom = coordinator.config.ramp {
                TextField("Dark → Bright", text: $customRampText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onChange(of: customRampText) { _, newValue in
                        coordinator.config.ramp = .custom(newValue)
                    }
            }

            Picker("Font", selection: $coordinator.config.fontName) {
                ForEach(ASCIIVisualConfig.supportedFonts, id: \.id) { font in
                    Text(font.label).tag(font.id)
                }
            }
            .controlSize(.small)

            Picker("Scale", selection: $coordinator.config.scalingMode) {
                ForEach(ScalingMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)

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
                case .dense: coordinator.config.ramp = .dense
                case .standard: coordinator.config.ramp = .standard
                case .minimal: coordinator.config.ramp = .minimal
                case .blocks: coordinator.config.ramp = .blocks
                case .custom: coordinator.config.ramp = .custom(customRampText)
                }
            }
        )
    }
}
