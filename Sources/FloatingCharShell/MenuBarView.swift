import AppKit
import FloatingCharCore
import SwiftUI

private enum InspectorTab: String, CaseIterable, Identifiable {
    case style
    case fineTune
    case displays
    case settings

    var id: String { rawValue }

    var label: String {
        switch self {
        case .style: "Style"
        case .fineTune: "Fine-Tune"
        case .displays: "Displays"
        case .settings: "Settings"
        }
    }
}

/// Apple macOS Sonoma/Sequoia–styled control surface shared by both the menu bar popover
/// and the detachable translucent Inspector window.
public struct MenuBarView: View {
    @ObservedObject private var coordinator: WallpaperCoordinator
    private let onPopOut: (() -> Void)?
    private let onToggleAlwaysOnTop: (() -> Void)?
    private let isAlwaysOnTop: Bool

    @State private var selectedTab: InspectorTab = .style

    private var isMenuBarPopover: Bool { onPopOut != nil }

    public init(
        coordinator: WallpaperCoordinator,
        onPopOut: (() -> Void)? = nil,
        isAlwaysOnTop: Bool = false,
        onToggleAlwaysOnTop: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onPopOut = onPopOut
        self.isAlwaysOnTop = isAlwaysOnTop
        self.onToggleAlwaysOnTop = onToggleAlwaysOnTop
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 16)
                .padding(.top, onPopOut == nil ? 10 : 14)
                .padding(.bottom, 12)

            mediaHeroCard
                .padding(.horizontal, 14)
                .padding(.bottom, 12)

            Picker("Section", selection: $selectedTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    switch selectedTab {
                    case .style:
                        StyleControlsView(coordinator: coordinator)
                    case .fineTune:
                        FineTuneAndPowerView(coordinator: coordinator)
                    case .displays:
                        DisplaySelectorView(coordinator: coordinator)
                    case .settings:
                        SettingsAndDiagnosticsView(coordinator: coordinator)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(minHeight: isMenuBarPopover ? 360 : 240, maxHeight: .infinity)

            Divider()

            footerSection
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(
            minWidth: isMenuBarPopover ? 392 : 364,
            idealWidth: isMenuBarPopover ? 392 : 408,
            maxWidth: isMenuBarPopover ? 392 : .infinity,
            minHeight: isMenuBarPopover ? 640 : 496,
            idealHeight: isMenuBarPopover ? 640 : 646,
            maxHeight: isMenuBarPopover ? 640 : .infinity
        )
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            FloatingCharLogoView(size: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Floating-Char")
                        .font(.system(size: 14, weight: .semibold))
                    AppleStatusPill(text: coordinator.config.colorDepth.shortBadge, tint: .accentColor)
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6.5, height: 6.5)
                    Text(statusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if coordinator.isLoadingMedia {
                ProgressView()
                    .controlSize(.small)
            }

            if let onToggleAlwaysOnTop {
                Button {
                    onToggleAlwaysOnTop()
                } label: {
                    Image(systemName: isAlwaysOnTop ? "pin.fill" : "pin")
                        .foregroundStyle(isAlwaysOnTop ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(isAlwaysOnTop ? "Unpin Inspector window" : "Keep Inspector on top")
            }

            if let onPopOut {
                Button {
                    onPopOut()
                } label: {
                    Image(systemName: "macwindow.on.rectangle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Open floating Inspector window")
            }
        }
    }

    private var statusDotColor: Color {
        if coordinator.isLoadingMedia { return .yellow }
        if coordinator.isDownloadingAIModel { return .blue }
        if coordinator.isAnalyzingSubject { return .orange }
        if !coordinator.connectedDisplays.isEmpty && coordinator.activeDisplayCount == 0 { return .orange }
        if coordinator.currentMediaKind == .photo { return .blue }
        if coordinator.decision.shouldAnimate { return .green }
        return .orange
    }

    private var statusSubtitle: String {
        if coordinator.isLoadingMedia { return "Loading wallpaper…" }
        if coordinator.isDownloadingAIModel {
            return String(format: "Downloading AI Model · %.0f%%", coordinator.aiModelDownloadProgress * 100)
        }
        if coordinator.isAnalyzingSubject {
            return String(format: "Extracting foreground · %.0f%%", coordinator.subjectAnalysisProgress * 100)
        }
        if !coordinator.connectedDisplays.isEmpty && coordinator.activeDisplayCount == 0 {
            return "No displays selected"
        }
        guard let kind = coordinator.currentMediaKind else {
            return "Select a photo, GIF, or video"
        }
        let displaySuffix = coordinator.connectedDisplays.count > 1
            ? " · \(coordinator.activeDisplayCount)/\(coordinator.connectedDisplays.count) displays"
            : ""
        if kind == .photo {
            return "Static photo · 0% idle\(displaySuffix)"
        }
        if coordinator.isEncodingRAM {
            return String(format: "Caching RAM · %.0f%%", coordinator.ramEncodeProgress * 100) + displaySuffix
        }
        if coordinator.decision.shouldAnimate {
            if kind == .preset {
                return "PRESET · ≤\(Int(coordinator.decision.effectiveFPS)) Hz\(displaySuffix)"
            }
            let ramTag = coordinator.isReplayingFromRAM ? " · RAM" : ""
            return "\(kind.rawValue.uppercased())\(ramTag) · ≤\(Int(coordinator.decision.effectiveFPS)) Hz\(displaySuffix)"
        }
        let reason = coordinator.decision.pauseReasons.first?.displayLabel ?? "Paused"
        return "\(reason)\(displaySuffix)"
    }

    private var mediaHeroCard: some View {
        InsetGroupCard(padding: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 36, height: 36)
                    Image(systemName: mediaIconName)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(hasActiveWallpaper ? Color.accentColor : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(activeWallpaperTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(mediaMetaLine)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if hasActiveWallpaper {
                    HStack(spacing: 3) {
                        if coordinator.currentMediaKind?.isAnimated == true {
                            Button {
                                coordinator.replayMedia()
                            } label: {
                                Image(systemName: "arrow.counterclockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Replay from start")
                        }

                        Button {
                            Task { await coordinator.loadAdjacentMedia(offset: -1) }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(coordinator.currentPreset != nil ? "Previous built-in wallpaper" : "Previous wallpaper in folder")

                        Button {
                            Task { await coordinator.loadAdjacentMedia(offset: 1) }
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(coordinator.currentPreset != nil ? "Next built-in wallpaper" : "Next wallpaper in folder")
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    coordinator.pickMediaWithPanel()
                } label: {
                    Label("Choose Media…", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if hasActiveWallpaper {
                    Button {
                        coordinator.clearMedia()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Clear wallpaper")
                }
            }

            if let err = coordinator.lastErrorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if coordinator.isDownloadingAIModel {
                HStack(spacing: 6) {
                    ProgressView(value: coordinator.aiModelDownloadProgress)
                        .controlSize(.mini)
                    Text(String(format: "AI Model · %.0f%%", coordinator.aiModelDownloadProgress * 100))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.blue)
                        .fixedSize()
                }
            } else if coordinator.isAnalyzingSubject {
                HStack(spacing: 6) {
                    ProgressView(value: coordinator.subjectAnalysisProgress)
                        .controlSize(.mini)
                    Text(String(format: "Extracting foreground · %.0f%%", coordinator.subjectAnalysisProgress * 100))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.orange)
                        .fixedSize()
                }
            } else if coordinator.isEncodingRAM {
                HStack(spacing: 6) {
                    ProgressView(value: coordinator.ramEncodeProgress)
                        .controlSize(.mini)
                    Text(String(format: "Caching RAM · %.0f%%", coordinator.ramEncodeProgress * 100))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            } else if coordinator.isReplayingFromRAM {
                Label(
                    String(format: "RAM Replay · %.0f MB (Decoder Off)", coordinator.ramBankMemoryMB),
                    systemImage: "memorychip.fill"
                )
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.green)
            } else if coordinator.currentMediaURL != nil && coordinator.config.maskMode != .full {
                let regionLabel = coordinator.config.maskMode == .subjectOnly ? "Subject ASCII" : "Background ASCII"
                let engineLabel = coordinator.subjectStatusLabel.isEmpty
                    ? (coordinator.config.segmentationBackend == .birefNetLite ? "BiRefNet AI" : "Vision")
                    : coordinator.subjectStatusLabel
                Label("\(regionLabel) · \(engineLabel)", systemImage: "person.crop.rectangle")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var hasActiveWallpaper: Bool {
        coordinator.currentMediaURL != nil || coordinator.currentPreset != nil
    }

    private var activeWallpaperTitle: String {
        if let preset = coordinator.currentPreset {
            return preset.displayName
        }
        return coordinator.currentMediaURL?.lastPathComponent ?? "No Wallpaper Selected"
    }

    private var mediaIconName: String {
        switch coordinator.currentMediaKind {
        case .photo: "photo.fill"
        case .gif: "sparkles.rectangle.stack.fill"
        case .video: "film.fill"
        case .preset: coordinator.currentPreset?.symbolName ?? "sparkles"
        case .none: "photo.badge.plus"
        }
    }

    private var mediaMetaLine: String {
        if !coordinator.mediaDetailText.isEmpty {
            return coordinator.mediaDetailText
        }
        return "PNG, JPEG, HEIC, AVIF, TIFF, GIF, MP4, MOV"
    }

    private var footerSection: some View {
        HStack {
            Text("v\(AppVersion.marketing)")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)

            Spacer()

            Button("Quit") {
                coordinator.shutdown()
                NSApp.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11.5, weight: .medium))
        }
    }
}
