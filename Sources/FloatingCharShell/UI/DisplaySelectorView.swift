import FloatingCharCore
import SwiftUI

/// System Settings → Displays–inspired selector supporting Automatic all-display mirroring
/// and Manual per-display selection keyed by stable hardware UUIDs.
struct DisplaySelectorView: View {
    @ObservedObject var coordinator: WallpaperCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            InsetGroupCard {
                HStack {
                    SectionHeaderLabel(title: "Display Mode", systemImage: "display.2")
                    Spacer()
                    AppleStatusPill(
                        text: summaryBadgeText,
                        tint: activeCount == 0 ? .orange : .accentColor
                    )
                }

                Picker("Display Mode", selection: modeBinding) {
                    ForEach(DisplaySelectionMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(modeDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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
                        Text("Click a screen to toggle")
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

    private var activeCount: Int {
        coordinator.activeDisplayCount
    }

    private var totalCount: Int {
        coordinator.connectedDisplays.count
    }

    private var summaryBadgeText: String {
        if totalCount == 0 { return "None" }
        if activeCount == 0 { return "0 of \(totalCount)" }
        return "\(activeCount) of \(totalCount) Active"
    }

    private var modeDescription: String {
        switch coordinator.displaySelection.mode {
        case .automatic:
            "Automatically mirrors the live ASCII wallpaper across all connected displays, including newly plugged-in monitors."
        case .manual:
            "Renders only on the displays you select below. Unselected screens reveal your native macOS wallpaper at 0% GPU cost."
        }
    }

    private var modeBinding: Binding<DisplaySelectionMode> {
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
                    arrangementBezel(display: display, rect: rect, enabled: enabled)
                }
            }
        }
    }

    private func arrangementBezel(display: DisplayDescriptor, rect: CGRect, enabled: Bool) -> some View {
        let borderColor: Color = enabled ? Color.accentColor : Color.primary.opacity(0.18)
        let fillColors: [Color] = enabled
            ? [Color.accentColor.opacity(0.32), Color.indigo.opacity(0.28)]
            : [Color.secondary.opacity(0.12), Color.secondary.opacity(0.08)]

        return Button {
            coordinator.toggleDisplay(display.uuid)
        } label: {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        LinearGradient(colors: fillColors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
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
        .help(enabled ? "Disable ASCII on \(display.name)" : "Enable ASCII on \(display.name)")
    }

    private func displayRow(_ display: DisplayDescriptor) -> some View {
        let isEnabled = coordinator.displaySelection.isDisplayEnabled(display.uuid)
        let iconName = display.name.localizedCaseInsensitiveContains("built-in") ? "laptopcomputer" : "display"

        return HStack(spacing: 10) {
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

            if coordinator.displaySelection.mode == .automatic {
                AppleStatusPill(text: "Auto", tint: .green)
            } else {
                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { _ in coordinator.toggleDisplay(display.uuid) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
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
    ) -> (rects: [String: CGRect], bounds: CGRect) {
        let union = displays.dropFirst().reduce(displays[0].frame) { $0.union($1.frame) }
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
            // Flip Y from AppKit bottom-left origin to SwiftUI top-left origin.
            let y = originY + (union.maxY - f.maxY) * scale
            let rect = CGRect(x: x, y: y, width: f.width * scale, height: f.height * scale)
                .insetBy(dx: 2, dy: 2)
            result[display.uuid] = rect
        }
        return (result, union)
    }
}
