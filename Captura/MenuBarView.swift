import SwiftUI
import UniformTypeIdentifiers

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            captureSection
            Divider()
            toolsSection
            RecentCapturesSection(history: appState.historyService)
            Divider()
            footerSection
        }
        .frame(width: 272)
    }

    private static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"

    private var headerSection: some View {
        HStack(spacing: 6) {
            Text("Captura")
                .font(.headline)
            Text("v\(Self.version)")
                .font(.caption2)
                .foregroundStyle(.quaternary)
            Spacer()
            TimerControl()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var captureSection: some View {
        VStack(spacing: 2) {
            MenuButton(title: "Area Capture", shortcut: appState.preferences.areaHotkey?.displayString ?? "", icon: "rectangle.dashed") {
                capture(appState.startAreaCapture)
            }
            MenuButton(title: "Window Capture", shortcut: appState.preferences.windowHotkey?.displayString ?? "", icon: "macwindow") {
                capture(appState.startWindowCapture)
            }
            MenuButton(title: "Fullscreen", shortcut: appState.preferences.fullscreenHotkey?.displayString ?? "", icon: "desktopcomputer") {
                capture(appState.startFullscreenCapture)
            }
            MenuButton(title: "Scrolling Capture", shortcut: appState.preferences.scrollCaptureHotkey?.displayString ?? "", icon: "arrow.up.and.down.text.horizontal") {
                capture(appState.startScrollCapture)
            }
            MenuButton(title: "Repeat Last Area", shortcut: appState.preferences.repeatLastHotkey?.displayString ?? "", icon: "arrow.counterclockwise") {
                capture(appState.repeatLastCapture)
            }
        }
        .padding(.vertical, 4)
    }

    private var toolsSection: some View {
        VStack(spacing: 2) {
            MenuButton(title: "Capture Text (OCR)", shortcut: appState.preferences.ocrCaptureHotkey?.displayString ?? "", icon: "text.viewfinder") {
                capture(appState.startOCRCapture)
            }
            MenuButton(title: "Color Picker", shortcut: appState.preferences.colorPickerHotkey?.displayString ?? "", icon: "eyedropper") {
                capture(appState.startColorPicker)
            }
        }
        .padding(.vertical, 4)
    }

    private var footerSection: some View {
        VStack(spacing: 2) {
            MenuButton(title: "Settings…", shortcut: "", icon: "gearshape") {
                dismissPanel()
                appState.showPreferences()
            }
            MenuButton(title: "Quit Captura", shortcut: "", icon: "xmark.circle") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.vertical, 4)
    }

    @Environment(\.dismiss) private var dismiss

    private func dismissPanel() {
        dismiss()
    }

    /// Closes the menu bar panel before starting a capture so it isn't in the way.
    private func capture(_ start: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async(execute: start)
    }
}

// MARK: - Self-timer control

private struct TimerControl: View {
    @EnvironmentObject var appState: AppState

    private let options = [0, 3, 10]

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "timer")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.trailing, 3)
            ForEach(options, id: \.self) { seconds in
                Button {
                    appState.captureDelay = seconds
                } label: {
                    Text(seconds == 0 ? "off" : "\(seconds)s")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .fixedSize()
                        .foregroundStyle(appState.captureDelay == seconds ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            if appState.captureDelay == seconds {
                                Capsule().fill(Color.accentColor)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize()
        .padding(2)
        .background(Capsule().fill(.quinary))
        .help("Self-timer delay before each capture")
    }
}

// MARK: - Recent captures

private struct RecentCapturesSection: View {
    /// Observed directly, history changes live in this nested object and
    /// would never re-render the panel through AppState alone.
    @ObservedObject var history: HistoryService
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if !history.items.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(history.items.prefix(10)) { item in
                            RecentThumbnail(item: item, censor: appState.preferences.censorSensitiveCaptures) {
                                dismiss()
                                DispatchQueue.main.async {
                                    appState.openFromHistory(item)
                                }
                            } onDelete: {
                                history.delete(item)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            .padding(.vertical, 8)
        }
    }
}

private struct RecentThumbnail: View {
    let item: HistoryItem
    /// Blur is applied only when the censor setting is on.
    let censor: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var isBlurred: Bool { item.isSensitive && censor }

    var body: some View {
        Button(action: onOpen) {
            Image(nsImage: item.thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: 74, height: 52)
                .blur(radius: isBlurred ? 10 : 0)
                .compositingGroup()
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay {
                    if isBlurred {
                        Text("\u{1F648}")
                            .font(.system(size: 22))
                            .shadow(radius: 2)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(isHovered ? Color.accentColor : .white.opacity(0.15), lineWidth: 1)
                )
                // The blur effect distorts the implicit hover/hit region;
                // pin it to the visible rounded rect.
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .draggable(item.url)
        .contextMenu {
            Button("Open in Editor", action: onOpen)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            }
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .help("Click to edit · drag out to export")
    }
}

private struct MenuButton: View {
    let title: String
    let shortcut: String
    let icon: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                Text(title)
                Spacer()
                Text(shortcut)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isHovered ? Color.accentColor.opacity(0.15) : Color.clear)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .padding(.horizontal, 4)
    }
}
