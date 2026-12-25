import FloatingCharCore
import SwiftUI

/// Visual Preset Gallery, exact-saving Retina Density selector, and 10-bit/16-bit Multi-Color card stack.
struct StyleControlsView: View {
    @ObservedObject var coordinator: WallpaperCoordinator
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            InsetGroupCard {
                HStack {
                    SectionHeaderLabel(title: "Built-in Wallpapers", systemImage: "sparkles.tv")
                    Spacer()
                    Text("0 MB · Live GPU")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
                builtInWallpaperGrid
            }

            if coordinator.currentPreset == nil {
                InsetGroupCard {
                    HStack {
                        SectionHeaderLabel(title: "ASCII Region", systemImage: "person.crop.rectangle")
                        Spacer()
                        if coordinator.isDownloadingAIModel {
                            AppleStatusPill(
                                text: String(format: "AI Model %.0f%%", coordinator.aiModelDownloadProgress * 100),
                                tint: .blue
                            )
                        } else if coordinator.isAnalyzingSubject {
                            AppleStatusPill(
                                text: String(format: "Extracting %.0f%%", coordinator.subjectAnalysisProgress * 100),
                                tint: .orange
                            )
                        } else if coordinator.config.maskMode != .full {
                            AppleStatusPill(
                                text: coordinator.subjectStatusLabel.isEmpty
                                    ? (coordinator.config.segmentationBackend == .birefNetLite && coordinator.isAIModelInstalled ? "BiRefNet AI" : "Vision")
                                    : coordinator.subjectStatusLabel,
                                tint: .secondary
                            )
                        }
                    }

                    Picker("ASCII Region", selection: $coordinator.config.maskMode) {
                        ForEach(ASCIIMaskMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if coordinator.config.maskMode != .full {
                        InspectorSliderRow(
                            title: "Subject Backdrop",
                            value: $coordinator.config.subjectBackdrop,
                            range: ASCIIVisualConfig.subjectBackdropRange,
                            format: "%.2f"
                        )

                        Text(
                            coordinator.config.maskMode == .subjectOnly
                                ? "Extracts the subject and merges ASCII glyphs cleanly over the untouched original background."
                                : "Renders ASCII art on the background while keeping the extracted subject crisp and clear."
                        )
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            InsetGroupCard {
                HStack {
                    SectionHeaderLabel(title: "Visual Presets", systemImage: "sparkles")
                    Spacer()
                    Text("Keeps Fine-Tune")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
                presetGrid
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Resolution & Density", systemImage: "square.grid.3x3")

                // Explicit buttons ensure clicking any preset always applies & saves exact cell width.
                HStack(spacing: 5) {
                    ForEach(HDDensityPreset.allCases, id: \.self) { preset in
                        densityButton(preset)
                    }
                }

                InspectorSliderRow(
                    title: "Cell Size",
                    value: $coordinator.config.cellWidth,
                    range: ASCIIVisualConfig.cellWidthRange,
                    format: "%.1f pt"
                )
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Color Pipeline", systemImage: "paintpalette")

                Picker("Depth", selection: $coordinator.config.colorDepth) {
                    ForEach(ColorDepth.allCases, id: \.self) { depth in
                        Text(depth.displayName).tag(depth)
                    }
                }
                .controlSize(.small)

                Picker("Mode", selection: $coordinator.config.colorMode) {
                    ForEach(ColorMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .controlSize(.small)

                if coordinator.config.colorMode == .palette {
                    Picker("Palette", selection: $coordinator.config.palette) {
                        ForEach(ColorPalette.allCases, id: \.self) { palette in
                            Text(palette.displayName).tag(palette)
                        }
                    }
                    .controlSize(.small)

                    palettePreviewBar(coordinator.config.palette)
                }

                if coordinator.config.colorMode == .tinted || coordinator.config.colorMode == .inverted {
                    nonDismissingTintControls
                }

                if coordinator.config.colorMode == .fullColor {
                    Toggle("Per-Pixel HD Color", isOn: $coordinator.config.perPixelColor)
                        .font(.system(size: 12))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
    }

    private func densityButton(_ preset: HDDensityPreset) -> some View {
        let isActive = abs(coordinator.config.cellWidth - preset.cellWidthPoints) < 0.05
        return Button {
            coordinator.setCellWidthPreset(preset)
        } label: {
            Text(preset.displayName)
                .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : Color.secondary)
        .controlSize(.mini)
    }

    private var builtInWallpaperGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(BuiltInWallpaperPreset.allCases) { preset in
                builtInWallpaperCard(preset)
            }
        }
    }

    private func builtInWallpaperCard(_ preset: BuiltInWallpaperPreset) -> some View {
        let isActive = coordinator.currentPreset == preset
        let gradientColors = preset.previewColors.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
        let borderColor: Color = isActive ? Color.accentColor : Color.primary.opacity(0.10)
        let borderWidth: CGFloat = isActive ? 1.75 : 0.75

        return Button {
            coordinator.selectPreset(preset)
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            LinearGradient(colors: gradientColors, startPoint: .bottomLeading, endPoint: .topTrailing)
                        )
                        .frame(width: 28, height: 28)
                    Image(systemName: preset.symbolName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(preset.displayName)
                        .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(preset.shortName == "Sakura" ? "Cherry Blossom" : (preset.shortName == "Ginkgo" ? "Golden Leaf" : (preset.shortName == "Aurora" ? "Northern Lights" : "ASCII Rain")))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
        }
        .buttonStyle(.plain)
        .help(preset.subtitle)
    }

    private var presetGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(StylePreset.allCases) { preset in
                presetCard(preset)
            }
        }
    }

    private func presetCard(_ preset: StylePreset) -> some View {
        let colors = presetGradientColors(preset)
        let isActive = isPresetLikelyActive(preset)
        let borderColor: Color = isActive ? Color.accentColor : Color.primary.opacity(0.10)
        let borderWidth: CGFloat = isActive ? 1.75 : 0.75

        return Button {
            coordinator.applyPreset(preset)
        } label: {
            VStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                    )
                    .frame(height: 18)
                Text(preset.displayName)
                    .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
        }
        .buttonStyle(.plain)
    }

    private func presetGradientColors(_ preset: StylePreset) -> [Color] {
        switch preset {
        case .hdColor: [.indigo, .cyan, .orange, .pink]
        case .cyberpunk: Self.paletteColors(.cyberpunk)
        case .sunset: Self.paletteColors(.sunset)
        case .matrix: Self.paletteColors(.matrix)
        case .crispMono: [Color(white: 0.15), Color(white: 0.55), Color(white: 0.95)]
        }
    }

    private func isPresetLikelyActive(_ preset: StylePreset) -> Bool {
        switch preset {
        case .hdColor: coordinator.config.colorMode == .fullColor
        case .cyberpunk: coordinator.config.colorMode == .palette && coordinator.config.palette == .cyberpunk
        case .sunset: coordinator.config.colorMode == .palette && coordinator.config.palette == .sunset
        case .matrix: coordinator.config.colorMode == .palette && coordinator.config.palette == .matrix
        case .crispMono: coordinator.config.colorMode == .monochrome
        }
    }

    private func palettePreviewBar(_ palette: ColorPalette) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(
                LinearGradient(
                    colors: Self.paletteColors(palette),
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 10)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
    }

    static func paletteColors(_ palette: ColorPalette) -> [Color] {
        switch palette {
        case .cyberpunk:
            [Color(red: 0.08, green: 0.04, blue: 0.24), Color(red: 0.75, green: 0.12, blue: 0.65), Color(red: 0.05, green: 0.85, blue: 0.98), Color(red: 1.0, green: 0.96, blue: 0.82)]
        case .sunset:
            [Color(red: 0.14, green: 0.04, blue: 0.20), Color(red: 0.76, green: 0.16, blue: 0.34), Color(red: 1.0, green: 0.52, blue: 0.18), Color(red: 1.0, green: 0.92, blue: 0.58)]
        case .ocean:
            [Color(red: 0.02, green: 0.06, blue: 0.18), Color(red: 0.04, green: 0.34, blue: 0.58), Color(red: 0.12, green: 0.78, blue: 0.82), Color(red: 0.86, green: 0.98, blue: 1.0)]
        case .synthwave:
            [Color(red: 0.07, green: 0.02, blue: 0.18), Color(red: 0.38, green: 0.10, blue: 0.72), Color(red: 1.0, green: 0.18, blue: 0.62), Color(red: 0.28, green: 0.96, blue: 0.98)]
        case .thermal:
            [Color(red: 0.06, green: 0.02, blue: 0.28), Color(red: 0.68, green: 0.08, blue: 0.42), Color(red: 0.98, green: 0.46, blue: 0.08), Color(red: 1.0, green: 0.98, blue: 0.68)]
        case .matrix:
            [Color(red: 0.01, green: 0.06, blue: 0.02), Color(red: 0.04, green: 0.38, blue: 0.14), Color(red: 0.18, green: 0.88, blue: 0.36), Color(red: 0.82, green: 1.0, blue: 0.86)]
        case .amber:
            [Color(red: 0.08, green: 0.03, blue: 0.00), Color(red: 0.56, green: 0.24, blue: 0.02), Color(red: 0.98, green: 0.64, blue: 0.12), Color(red: 1.0, green: 0.95, blue: 0.76)]
        }
    }

    private var nonDismissingTintControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(Self.swatchColors, id: \.name) { item in
                    swatchButton(name: item.name, color: item.color)
                }
            }
            InspectorSliderRow(title: "Tint Hue", value: $tintHue, range: 0...1, format: "%.2f")
                .onChange(of: tintHue) { _, newValue in
                    coordinator.config.tintColor = FloatingCharCore.RGBColor.fromHSV(hue: newValue)
                }
        }
    }

    private func swatchButton(name: String, color: FloatingCharCore.RGBColor) -> some View {
        let isSelected = coordinator.config.tintColor == color
        let strokeColor = Color.primary.opacity(isSelected ? 0.95 : 0.20)
        let lineWidth: CGFloat = isSelected ? 2.0 : 0.75
        let fillColor = Color(red: color.red, green: color.green, blue: color.blue)

        return Button {
            coordinator.config.tintColor = color
        } label: {
            Circle()
                .fill(fillColor)
                .frame(width: 18, height: 18)
                .overlay(
                    Circle().strokeBorder(strokeColor, lineWidth: lineWidth)
                )
        }
        .buttonStyle(.plain)
        .help(name)
    }
}
