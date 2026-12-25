import FloatingCharCore
import SwiftUI

/// System Settings → Displays–inspired selector supporting:
/// - **Automatic / Manual** display ON/OFF toggles (unselected screens reveal native wallpaper)
/// - **Mirror / Span (Overlap) / Per Display** multi-display wallpaper modes
/// - Independent media picker per display in `Per Display` mode
struct DisplaySelectorView: View {
    @ObservedObject var coordinator: WallpaperCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            InsetGroupCard {
                HStack {
                    SectionHeaderLabel(title: "Multi-Display Layout", systemImage: "rectangle.split.2x1")
                    Spacer()
                    AppleStatusPill(
                        text: summaryBadgeText,
                        tint: activeCount == 0 ? .orange : .accentColor
                    )
                }

                Picker("Wallpaper Layout", selection: wallpaperModeBinding) {
                    ForEach(MultiDisplayWallpaperMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(coordinator.displaySelection.wallpaperMode.descriptionText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InsetGroupCard {
                SectionHeaderLabel(title: "Display Power", systemImage: "display.2")

                Picker("Display Mode", selection: selectionModeBinding) {
                    ForEach(DisplaySelectionMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if coordinator.displaySelection.mode == .manual && !coordinator.connectedDisplays.isEmpty {
                    HStack(spacing: 8) {
                        Button("All Displays") {
                            coordinator.selectAllDisplays()
                        }
                        .controlSize(.small)

                        Button("Main Only") {
                            coordinator.selectMainDisplayOnly()
                        }
                        .controlSize(.small)

                        Spacer()
                    }
                }
            }

            if !coordinator.connectedDisplays.isEmpty {
                InsetGroupCard {
                    HStack {
                        SectionHeaderLabel(title: "Arrangement", systemImage: "rectangle.3.group")
                        Spacer()
                        Text("Click a screen to turn ON/OFF")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }

                    displayArrangementCanvas
                        .frame(height: 118)
                }
            }

            InsetGroupCard(padding: 8) {
                if coordinator.connectedDisplays.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "display.trianglebadge.exclamationmark")
                            .foregroundStyle(.secondary)
                        Text("No displays detected.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                } else {
                    ForEach(Array(coordinator.connectedDisplays.enumerated()), id: \.element.id) { index, display in
                        if index > 0 {
                            Divider()
                                .padding(.leading, 34)
                        }
                        displayRow(display)
                    }
                }
            }
        }
    }

    private var activeCount: Int { coordinator.activeDisplayCount }
    private var totalCount: Int { coordinator.connectedDisplays.count }

    private var summaryBadgeText: String {
        if totalCount == 0 { return "None" }
        return "\(activeCount) of \(totalCount) Active"
    }

    private var wallpaperModeBinding: Binding<MultiDisplayWallpaperMode> {
        Binding(
            get: { coordinator.displaySelection.wallpaperMode },
            set: { coordinator.setWallpaperMode($0) }
        )
    }

    private var selectionModeBinding: Binding<DisplaySelectionMode> {
        Binding(
            get: { coordinator.displaySelection.mode },
            set: { coordinator.setDisplaySelectionMode($0) }
        )
    }

    private var displayArrangementCanvas: some View {
        GeometryReader { proxy in
            let displays = coordinator.connectedDisplays
            let layout = computeCanvasLayout(displays: displays, canvasSize: proxy.size)
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.035))

                ForEach(displays) { display in
                    let rect = layout.rects[display.uuid] ?? .zero
                    let enabled = coordinator.displaySelection.isDisplayEnabled(display.uuid)
                    arrangementBezel(display: display, rect: rect, enabled: enabled, unionRect: layout.drawBounds)
                }
            }
        }
    }

    private func arrangementBezel(
        display: DisplayDescriptor,
        rect: CGRect,
        enabled: Bool,
        unionRect: CGRect
    ) -> some View {
        let isSpan = coordinator.displaySelection.wallpaperMode == .span
        let borderColor: Color = enabled ? Color.accentColor : Color.primary.opacity(0.18)

        let fillView: LinearGradient = {
            if !enabled {
                return LinearGradient(colors: [Color.secondary.opacity(0.10), Color.secondary.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            if isSpan && unionRect.width > 0 {
                // Continuous visual gradient hinting that one wallpaper spans seamlessly across monitors.
                let startU = UnitPoint(x: (rect.minX - unionRect.minX) / unionRect.width, y: 0.2)
                let endU = UnitPoint(x: (rect.maxX - unionRect.minX) / unionRect.width, y: 0.8)
                return LinearGradient(colors: [Color.indigo.opacity(0.45), Color.cyan.opacity(0.38), Color.pink.opacity(0.38)], startPoint: startU, endPoint: endU)
            }
            return LinearGradient(colors: [Color.accentColor.opacity(0.32), Color.indigo.opacity(0.28)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }()

        return Button {
            coordinator.toggleDisplay(display.uuid)
        } label: {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(fillView)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: enabled ? 1.75 : 1.0)
                    )
                    .overlay {
                        VStack(spacing: 2) {
                            Text(shortDisplayName(display.name))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(enabled ? .primary : .secondary)
                                .lineLimit(1)
                            Text("\(display.pixelWidth)×\(display.pixelHeight)")
                                .font(.system(size: 8.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(4)
                    }

                Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary.opacity(0.6))
                    .padding(4)
            }
        }
        .buttonStyle(.plain)
        .frame(width: max(46, rect.width), height: max(34, rect.height))
        .position(x: rect.midX, y: rect.midY)
        .help(enabled ? "Turn off ASCII on \(display.name)" : "Turn on ASCII on \(display.name)")
    }

    private func displayRow(_ display: DisplayDescriptor) -> some View {
        let isEnabled = coordinator.displaySelection.isDisplayEnabled(display.uuid)
        let iconName = display.name.localizedCaseInsensitiveContains("built-in") ? "laptopcomputer" : "display"
        let assignedURL = coordinator.assignedMediaURL(for: display.uuid)
        let assignedPreset = coordinator.presetForDisplay(display.uuid)
        let hasOverride = assignedURL != nil || assignedPreset != nil
        let assignedLabel = assignedPreset?.displayName ?? assignedURL?.lastPathComponent ?? "Using shared wallpaper"
        let showPerDisplayPicker = coordinator.displaySelection.wallpaperMode == .separate

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isEnabled ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12))
                        .frame(width: 28, height: 28)
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(display.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        if display.isMain {
                            AppleStatusPill(text: "Main", tint: .secondary)
                        }
                    }
                    Text(display.resolutionText)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { _ in coordinator.toggleDisplay(display.uuid) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .help("Turn ASCII wallpaper on or off for \(display.name)")
            }

            if showPerDisplayPicker {
                HStack(spacing: 6) {
                    Text(assignedLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(hasOverride ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 38)
                    Spacer()
                    if hasOverride {
                        Button("Reset") {
                            coordinator.clearMediaForDisplay(display.uuid)
                        }
                        .controlSize(.mini)
                    }
                    Menu("Preset") {
                        ForEach(BuiltInWallpaperPreset.allCases) { preset in
                            Button(preset.displayName) {
                                coordinator.selectPreset(preset, forDisplayUUID: display.uuid)
                            }
                        }
                    }
                    .controlSize(.mini)
                    .fixedSize()
                    Button("Choose…") {
                        coordinator.pickMediaForDisplay(display.uuid)
                    }
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
    }

    private func shortDisplayName(_ name: String) -> String {
        if name.localizedCaseInsensitiveContains("built-in") { return "Built-in" }
        return name
    }

    private func computeCanvasLayout(
        displays: [DisplayDescriptor],
        canvasSize: CGSize
    ) -> (rects: [String: CGRect], drawBounds: CGRect) {
        let union = DisplaySpanLayout.unionFrame(of: displays)
        let padding: CGFloat = 14
        let availW = max(1, canvasSize.width - padding * 2)
        let availH = max(1, canvasSize.height - padding * 2)
        let scale = min(availW / max(1, union.width), availH / max(1, union.height))
        let drawW = union.width * scale
        let drawH = union.height * scale
        let originX = (canvasSize.width - drawW) * 0.5
        let originY = (canvasSize.height - drawH) * 0.5

        var result: [String: CGRect] = [:]
        for display in displays {
            let f = display.frame
            let x = originX + (f.minX - union.minX) * scale
            let y = originY + (union.maxY - f.maxY) * scale
            let rect = CGRect(x: x, y: y, width: f.width * scale, height: f.height * scale)
                .insetBy(dx: 2, dy: 2)
            result[display.uuid] = rect
        }
        return (result, CGRect(x: originX, y: originY, width: drawW, height: drawH))
    }
}
