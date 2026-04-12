import SwiftUI
import Carbon

struct PreferencesView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        TabView {
            GeneralTab()
                .environmentObject(appState)
                .tabItem { Label("General", systemImage: "gearshape") }
            HotkeysTab()
                .environmentObject(appState)
                .tabItem { Label("Hotkeys", systemImage: "keyboard") }
        }
        .frame(width: 450, height: 300)
    }
}

private struct GeneralTab: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        Form {
            Section("Capture") {
                Picker("Image format", selection: $appState.preferences.imageFormat) {
                    ForEach(Preferences.ImageFormat.allCases, id: \.self) { format in
                        Text(format.rawValue.uppercased()).tag(format)
                    }
                }
                Toggle("Window capture shadow", isOn: $appState.preferences.includeWindowShadow)
                Toggle("Rounded area capture corners", isOn: $appState.preferences.roundedAreaCorners)
                Toggle("Copy to clipboard after capture", isOn: $appState.preferences.copyToClipboardAfterCapture)
            }

            Section("Save Location") {
                HStack {
                    Text(appState.preferences.saveDirectory.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose...") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            appState.preferences.saveDirectory = url
                        }
                    }
                }
            }

            Section("System") {
                Toggle("Launch at login", isOn: $appState.preferences.launchAtLogin)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct HotkeysTab: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        Form {
            Section("Capture Shortcuts") {
                HotkeyRow(label: "Area Capture", combo: $appState.preferences.areaHotkey)
                HotkeyRow(label: "Window Capture", combo: $appState.preferences.windowHotkey)
                HotkeyRow(label: "Fullscreen", combo: $appState.preferences.fullscreenHotkey)
            }
            Section("Tools") {
                HotkeyRow(label: "Color Picker", combo: $appState.preferences.colorPickerHotkey)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

struct HotkeyRow: View {
    let label: String
    @Binding var combo: HotkeyCombo?
    @State private var isRecording = false

    var body: some View {
        HStack {
            Text(label)
            Spacer()

            if combo != nil {
                Button {
                    combo = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove shortcut")
            }

            Button(buttonLabel) {
                isRecording = true
            }
            .buttonStyle(.bordered)
            .frame(minWidth: 100)
            .background(
                HotkeyRecorderRepresentable(isRecording: $isRecording, combo: $combo)
                    .frame(width: 0, height: 0)
            )
        }
    }

    private var buttonLabel: String {
        if isRecording { return "Press keys..." }
        return combo?.displayString ?? "None"
    }
}

struct HotkeyRecorderRepresentable: NSViewRepresentable {
    @Binding var isRecording: Bool
    @Binding var combo: HotkeyCombo?

    func makeNSView(context: Context) -> HotkeyRecorderView {
        let view = HotkeyRecorderView()
        view.onRecord = { keyCode, modifiers in
            combo = HotkeyCombo(keyCode: keyCode, modifiers: modifiers)
            isRecording = false
        }
        return view
    }

    func updateNSView(_ nsView: HotkeyRecorderView, context: Context) {
        nsView.isRecording = isRecording
        if isRecording {
            nsView.window?.makeFirstResponder(nsView)
        }
    }
}

final class HotkeyRecorderView: NSView {
    var isRecording = false
    var onRecord: ((UInt32, UInt32) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { return }
        let modifiers = event.modifierFlags.carbonFlags
        guard modifiers != 0 else { return }
        onRecord?(UInt32(event.keyCode), modifiers)
    }
}

extension NSEvent.ModifierFlags {
    var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= UInt32(cmdKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        if contains(.control) { flags |= UInt32(controlKey) }
        return flags
    }
}
