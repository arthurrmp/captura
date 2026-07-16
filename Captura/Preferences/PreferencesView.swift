import SwiftUI
import Carbon

struct PreferencesView: View {
    @EnvironmentObject var appState: AppState
    @State private var selectedTab =
        ProcessInfo.processInfo.arguments.contains("--preview-hotkeys") ? 1 : 0

    var body: some View {
        TabView(selection: $selectedTab) {
            GeneralTab()
                .environmentObject(appState)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(0)
            HotkeysTab()
                .environmentObject(appState)
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
                .tag(1)
        }
        .frame(width: 480, height: 460)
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
                Toggle("Auto-save captures to folder", isOn: $appState.preferences.autoSaveToFolder)
                Picker("Translate to", selection: $appState.preferences.translationTarget) {
                    Text("System language").tag("auto")
                    Divider()
                    Text("English").tag("en")
                    Text("Portugu\u{00EA}s (Brasil)").tag("pt-BR")
                    Text("Espa\u{00F1}ol").tag("es")
                    Text("Fran\u{00E7}ais").tag("fr")
                    Text("Deutsch").tag("de")
                    Text("Italiano").tag("it")
                    Text("\u{65E5}\u{672C}\u{8A9E}").tag("ja")
                    Text("\u{D55C}\u{AD6D}\u{C5B4}").tag("ko")
                    Text("\u{4E2D}\u{6587}").tag("zh-Hans")
                }
                Toggle(isOn: $appState.preferences.censorSensitiveCaptures) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Blur sensitive captures in Recents")
                        Text("Detected fully on-device by Apple's Sensitive Content Analysis. Nothing ever leaves your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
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
                Toggle(isOn: $appState.preferences.launchAtLogin) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at login")
                        Text("Captura starts in the background, ready on its hotkeys.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $appState.preferences.showMenuBarIcon) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Always show in menu bar")
                        Text("When hidden, hotkeys keep working. Open Captura again to bring the icon back.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

/// Visible only while a Captura hotkey collides with a still-enabled macOS
/// screenshot shortcut (both would fire on one keypress), plus a "Fixed"
/// confirmation after turning the built-in off. Lives at the top of the
/// Shortcuts tab: right where a collision gets created.
private struct ShortcutConflictBanner: View {
    @EnvironmentObject var appState: AppState
    @State private var fixedConflicts: [SystemShortcuts.Conflict] = []

    var body: some View {
        // Computed inline on every body pass (recording a hotkey below
        // republishes preferences and re-renders this tab): a hidden banner
        // resolves to EmptyView, where onAppear/onReceive may never fire.
        let conflicts = SystemShortcuts.conflicts(with: appState.preferences.allHotkeys)
        if !conflicts.isEmpty || !fixedConflicts.isEmpty {
                let shown = conflicts.isEmpty ? fixedConflicts : conflicts
                let combos = shown.map(\.combo.displayString).joined(separator: " and ")
                HStack(spacing: 11) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 27, height: 27)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.gradient))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(conflicts.isEmpty ? "Conflict fixed" : "Shortcut conflict")
                            .font(.system(size: 13, weight: .medium))
                        Text(conflicts.isEmpty
                            ? "Only Captura fires on \(combos) now. Re-enable the built-in in System Settings > Keyboard."
                            : conflicts.count == 1
                                ? "\(combos) is also macOS's built-in screenshot shortcut; pressing it fires both."
                                : "\(combos) are also macOS's built-in screenshot shortcuts; pressing them fires both.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 12)

                    if conflicts.isEmpty {
                        Label("Fixed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                    } else {
                        Button("Turn Off") {
                            fixedConflicts = conflicts
                            SystemShortcuts.turnOff(conflicts)
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(.quinary))
                .padding(.bottom, 6)
        }
    }
}

private struct HotkeysTab: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ShortcutConflictBanner()

                sectionHeader("Capture")
                card {
                    ShortcutRow(icon: "rectangle.dashed", tint: .blue, title: "Area Capture",
                                combo: $appState.preferences.areaHotkey, others: others(excluding: \.areaHotkey))
                    divider
                    ShortcutRow(icon: "macwindow", tint: .cyan, title: "Window Capture",
                                combo: $appState.preferences.windowHotkey, others: others(excluding: \.windowHotkey))
                    divider
                    ShortcutRow(icon: "desktopcomputer", tint: .teal, title: "Fullscreen",
                                combo: $appState.preferences.fullscreenHotkey, others: others(excluding: \.fullscreenHotkey))
                    divider
                    ShortcutRow(icon: "arrow.up.and.down.text.horizontal", tint: .orange, title: "Scrolling Capture",
                                combo: $appState.preferences.scrollCaptureHotkey, others: others(excluding: \.scrollCaptureHotkey))
                    divider
                    ShortcutRow(icon: "arrow.counterclockwise", tint: .pink, title: "Repeat Last Area",
                                combo: $appState.preferences.repeatLastHotkey, others: others(excluding: \.repeatLastHotkey))
                }

                sectionHeader("Tools")
                    .padding(.top, 10)
                card {
                    ShortcutRow(icon: "text.viewfinder", tint: .purple, title: "Capture Text (OCR)",
                                combo: $appState.preferences.ocrCaptureHotkey, others: others(excluding: \.ocrCaptureHotkey))
                    divider
                    ShortcutRow(icon: "eyedropper", tint: .green, title: "Color Picker",
                                combo: $appState.preferences.colorPickerHotkey, others: others(excluding: \.colorPickerHotkey))
                }

                Text("Click a shortcut to change it. Duplicates shake and are refused.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var divider: some View {
        Divider().padding(.leading, 50)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 12).fill(.quinary))
    }

    /// Every combo except the row's own, for duplicate rejection.
    private func others(excluding keyPath: KeyPath<Preferences, HotkeyCombo?>) -> [HotkeyCombo] {
        let preferences = appState.preferences
        let all: [KeyPath<Preferences, HotkeyCombo?>] = [
            \.areaHotkey, \.windowHotkey, \.fullscreenHotkey, \.scrollCaptureHotkey,
            \.repeatLastHotkey, \.ocrCaptureHotkey, \.colorPickerHotkey,
        ]
        return all.filter { $0 != keyPath }.compactMap { preferences[keyPath: $0] }
    }
}
