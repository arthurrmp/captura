import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            captureSection
            Divider()
            toolsSection
            Divider()
            footerSection
        }
        .frame(width: 220)
    }

    private static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"

    private var headerSection: some View {
        HStack {
            Text("Captura")
                .font(.headline)
            Spacer()
            Text("v\(Self.version)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// Closes the menu bar panel before starting a capture so it isn't in the way.
    private func capture(_ start: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async(execute: start)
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
        }
        .padding(.vertical, 4)
    }

    private var toolsSection: some View {
        VStack(spacing: 2) {
            MenuButton(title: "Color Picker", shortcut: appState.preferences.colorPickerHotkey?.displayString ?? "", icon: "eyedropper") {
                capture(appState.startColorPicker)
            }
        }
        .padding(.vertical, 4)
    }

    private var footerSection: some View {
        VStack(spacing: 2) {
            MenuButton(title: "Preferences…", shortcut: "\u{2318},", icon: "gearshape") {
                dismiss()
                appState.showPreferences()
            }
            MenuButton(title: "Quit Captura", shortcut: "\u{2318}Q", icon: "xmark.circle") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.vertical, 4)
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
