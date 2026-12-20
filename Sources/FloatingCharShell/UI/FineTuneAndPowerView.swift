import FloatingCharCore
import SwiftUI

private enum RampOption: String, CaseIterable, Identifiable {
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

    static func from(_ ramp: CharacterRamp) -> RampOption {
        switch ramp {
        case .dense: .dense
        case .standard: .standard
        case .minimal: .minimal
        case .blocks: .blocks
        case .custom: .custom
        }
    }
}

/// Typography, HD Optics/Tone sliders, and Playback & Power Governor controls.
struct FineTuneAndPowerView: View {
    @ObservedObject var coordinator: WallpaperCoordinator
    @State private var customRampText: String = CharacterRamp.standardCharacters

    init(coordinator: WallpaperCoordinator) {
        self.coordinator = coordinator
        if case .custom(let chars) = coordinator.config.ramp {
            _customRampText = State(initialValue: chars)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            InsetGroupCard {
                SectionHeaderLabel(title: "Typography & Framing", systemImage: "textformat")

                Picker("Ramp", selection: rampBinding) {
                    ForEach(RampOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .controlSize(.small)
                .onChange(of: coordinator.config.ramp) { _, newRamp in
                    if case .custom(let chars) = newRamp, customRampText != chars {
                        customRampText = chars
                    }
                }

                if case .custom = coordinator.config.ramp {
                    TextField("Dark → Bright characters", text: $customRampText)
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

                Picker("Framing", selection: $coordinator.config.scalingMode) {
                    ForEach(ScalingMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Optics & Tone", systemImage: "slider.horizontal.3")

                InspectorSliderRow(title: "Sharpness", value: $coordinator.config.sharpness, range: ASCIIVisualConfig.sharpnessRange, format: "%.2f")
                InspectorSliderRow(title: "Vibrancy", value: $coordinator.config.saturation, range: ASCIIVisualConfig.saturationRange, format: "%.2f")
                InspectorSliderRow(title: "Ambient Underlay", value: $coordinator.config.backgroundBleed, range: ASCIIVisualConfig.backgroundBleedRange, format: "%.2f")
                Divider()
                InspectorSliderRow(title: "Brightness", value: $coordinator.config.brightness, range: ASCIIVisualConfig.brightnessRange, format: "%+.2f")
                InspectorSliderRow(title: "Contrast", value: $coordinator.config.contrast, range: ASCIIVisualConfig.contrastRange, format: "%.2f")
                InspectorSliderRow(title: "Gamma", value: $coordinator.config.gamma, range: ASCIIVisualConfig.gammaRange, format: "%.2f")
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Playback & Power", systemImage: "bolt.batteryblock")

                InspectorSliderRow(title: "FPS Cap", value: $coordinator.config.maxFPS, range: ASCIIVisualConfig.fpsRange, format: "%.0f FPS")

                Toggle("Pause in Low Power Mode", isOn: $coordinator.config.pauseOnLowPower)
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if coordinator.currentMediaKind?.isAnimated == true {
                    Button {
                        coordinator.toggleUserPause()
                    } label: {
                        Label(
                            coordinator.isUserPaused ? "Resume Playback" : "Pause Playback",
                            systemImage: coordinator.isUserPaused ? "play.fill" : "pause.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                }

                HStack {
                    Text("Active Displays")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(coordinator.activeDisplayCount) of \(coordinator.connectedDisplays.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var rampBinding: Binding<RampOption> {
        Binding(
            get: { RampOption.from(coordinator.config.ramp) },
            set: { opt in
                switch opt {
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
