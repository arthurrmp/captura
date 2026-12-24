import Carbon
import SwiftUI

enum SettingsPage: Int, CaseIterable, Identifiable {
    case general, screenshots, recording, shortcuts

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .screenshots: "Screenshots"
        case .recording: "Recording"
        case .shortcuts: "Shortcuts"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .screenshots: "camera.viewfinder"
        case .recording: "video"
        case .shortcuts: "keyboard"
        }
    }
}

struct PreferencesView: View {
    @EnvironmentObject var appState: AppState
    @State var page = SettingsPage.general

    /// The window all settings live in; the picture reaches under its title bar.
    @MainActor
    static func window(_ state: AppState, page: SettingsPage = .general) -> NSWindow {
        .captura(
            "Captura Settings", size: NSSize(width: 770, height: 720), style: .miniaturizable, hasToolbar: true,
            content: PreferencesView(page: page).environmentObject(state)
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.zIndex(1)
            Group {
                switch page {
                case .general: GeneralPage(preferences: appState.preferences)
                case .screenshots: ScreenshotsPage(preferences: appState.preferences)
                case .recording: RecordingPage(preferences: appState.preferences)
                case .shortcuts: ShortcutsPage(preferences: appState.preferences)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.stageBleed, Self.sidebarWidth)
        }
        .background(Design.ground)
        .foregroundStyle(Design.ink)
        .tint(Design.ink)
    }

    private static let sidebarWidth: CGFloat = 196

    /// Floats on the page like the sidebars of macOS, with the picture
    /// running on behind it.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Captura")
                .font(.system(size: 17, weight: .semibold))
                .padding(.leading, 11)
                .padding(.bottom, 14)
            ForEach(SettingsPage.allCases) { item in
                Button { page = item } label: {
                    Hover { hovered in
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 18)
                            Text(item.title).font(.system(size: 13, weight: item == page ? .semibold : .medium))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(item == page ? Design.fillHover : hovered ? Design.fill : .clear)
                        )
                        .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(item.rawValue + 1)")), modifiers: .command)
                .accessibilityAddTraits(item == page ? .isSelected : [])
            }
            Spacer()
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.system(size: 11))
                .foregroundStyle(Design.quiet)
                .padding(.leading, 11)
        }
        .padding(.horizontal, 8)
        .padding(.top, 54)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity)
        .background(sidebarShape.fill(Design.sidebar.opacity(0.7)))
        .glassEffect(.regular, in: sidebarShape)
        .padding(8)
        .frame(width: Self.sidebarWidth)
    }
}

// MARK: - Building blocks

/// 8 points inside the window, whose own corner is about 18 on macOS 27.
private let sidebarShape = RoundedRectangle(cornerRadius: Design.Radius.item, style: .continuous)


/// Picture on top, settings under it.
private struct SettingsScroll<Stage: View, Content: View>: View {
    @ViewBuilder let stage: Stage
    @ViewBuilder let content: Content
    @State private var hasMore = false

    var body: some View {
        VStack(spacing: 0) {
            stage
            ScrollView {
                VStack(alignment: .leading, spacing: 26) { content }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY < $0.contentSize.height - 4 } action: { hasMore = $1 }
            .overlay(alignment: .bottom) {
                // There is more below.
                LinearGradient(colors: [Design.ground.opacity(0), Design.ground], startPoint: .top, endPoint: .bottom)
                    .frame(height: 36)
                    .opacity(hasMore ? 1 : 0)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Design.quiet) }
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(subviews: rows) { row in
                        if row.id != rows.first?.id { Rectangle().fill(Design.line).frame(height: 1) }
                        row
                    }
                }
            }
        }
    }
}

private struct RowText: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13))
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Design.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 16) {
            RowText(title: title, detail: detail)
            Spacer(minLength: 0)
            control
        }
        .padding(.vertical, 9)
        .frame(minHeight: 42)
    }
}

private struct SwitchRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { RowText(title: title, detail: detail) }
            .toggleStyle(InkSwitch())
            .padding(.vertical, 9)
            .frame(minHeight: 42)
    }
}

// MARK: - General

private struct GeneralPage: View {
    @EnvironmentObject private var appState: AppState
    @State private var usedBytes = 0
    @ObservedObject var preferences: Preferences
    @ObservedObject private var updates = Updates.shared

    private static let languages = [
        ("auto", "The language of this Mac"), ("en", "English"), ("pt-BR", "Portugu\u{00EA}s (Brasil)"),
        ("es", "Espa\u{00F1}ol"), ("fr", "Fran\u{00E7}ais"), ("de", "Deutsch"), ("it", "Italiano"),
        ("ja", "\u{65E5}\u{672C}\u{8A9E}"), ("ko", "\u{D55C}\u{AD6D}\u{C5B4}"), ("zh-Hans", "\u{4E2D}\u{6587}"),
    ].map { (value: $0.0, title: $0.1) }

    var body: some View {
        SettingsScroll {
            GeneralStage(preferences: preferences)
        } content: {
            SettingsGroup(title: "Captura on this Mac") {
                SwitchRow(title: "Open when you log in", detail: "Runs quietly, so the shortcuts always work.", isOn: $preferences.launchAtLogin)
                SwitchRow(
                    title: "Show in the menu bar",
                    detail: "Shortcuts work without it. To bring it back, open Captura again.",
                    isOn: $preferences.showMenuBarIcon
                )
            }
            if updates.isOn {
                SettingsGroup(title: "Updates") {
                    SwitchRow(title: "Look for new versions", detail: "Once a day. You decide when to install.", isOn: $updates.isAutomatic)
                    SettingsRow(title: updates.waiting.map { "Version \($0) is ready" } ?? "Version \(version)", detail: lastCheck) {
                        Button(updates.waiting == nil ? "Look now" : "Update\u{2026}", action: updates.check).buttonStyle(.quiet)
                    }
                }
            }
            SettingsGroup(title: "Files") {
                SettingsRow(title: "Save to", detail: folder) {
                    Button("Change\u{2026}", action: chooseFolder).buttonStyle(.quiet)
                }
                SettingsRow(title: "Keep recents for", detail: used) {
                    InkMenu(label: "Keep recents for", options: Preferences.recentsChoices.map { ($0.days, $0.title) }, selection: $preferences.recentsDays)
                }
                .task { usedBytes = await appState.historyService.usedBytes() }
            }
            SettingsGroup(title: "Translation") {
                SettingsRow(title: "Translate pictures to") {
                    InkMenu(label: "Translate pictures to", options: Self.languages, selection: $preferences.translationTarget)
                }
            }
        }
    }

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    private var lastCheck: String? {
        updates.lastCheck.map { "Last looked \($0.formatted(.relative(presentation: .named)))." }
    }

    private var used: String? {
        usedBytes > 0 ? "Using \(ByteCountFormatter.string(fromByteCount: Int64(usedBytes), countStyle: .file)) on this Mac." : nil
    }

    private var folder: String {
        (preferences.saveDirectory.path as NSString).abbreviatingWithTildeInPath
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = preferences.saveDirectory
        panel.prompt = "Save here"
        if panel.runModal() == .OK, let url = panel.url {
            preferences.saveDirectory = url
        }
    }
}

// MARK: - Screenshots

private struct ScreenshotsPage: View {
    @ObservedObject var preferences: Preferences
    @State private var lit: ScreenshotsHint?

    var body: some View {
        SettingsScroll {
            ScreenshotsStage(preferences: preferences, lit: lit)
        } content: {
            SettingsGroup(title: "File size") {
                SettingsRow(title: "Format", detail: "PNG opens everywhere. HEIC is smallest for photos.") {
                    Choice(
                        label: "Format", options: Preferences.ImageFormat.allCases.map { ($0, $0.rawValue.uppercased()) },
                        selection: $preferences.imageFormat
                    )
                }
                .onHover { point(.file, $0) }
                SwitchRow(
                    title: "Make files smaller", detail: "Looks the same. Turn it off to keep every shade.",
                    isOn: $preferences.compactFiles
                )
                .onHover { point(.file, $0) }
                SwitchRow(
                    title: "Save at half size", detail: "The smallest files, with softer text.",
                    isOn: $preferences.standardResolution
                )
                .onHover { point(.file, $0) }
            }
            SettingsGroup(title: "Look") {
                SwitchRow(
                    title: "Shadow around windows", detail: "Hold Option while you click to do the opposite once.",
                    isOn: $preferences.includeWindowShadow
                )
                .onHover { point(.window, $0) }
                SwitchRow(title: "Round corners on areas", isOn: $preferences.roundedAreaCorners).onHover { point(.area, $0) }
                SwitchRow(
                    title: "Hide desktop files", detail: "Leaves out what lies on your desktop, in pictures and videos.",
                    isOn: $preferences.hidesDesktopFiles
                )
                .onHover { point(.desktop, $0) }
            }
            SettingsGroup(title: "After each screenshot") {
                SwitchRow(title: "Copy it", detail: "Ready to paste right away.", isOn: $preferences.copyToClipboardAfterCapture)
                    .onHover { point(.copy, $0) }
                SwitchRow(
                    title: "Save it to \(preferences.saveDirectory.lastPathComponent)",
                    detail: "Without this, screenshots only stay in Recents.", isOn: $preferences.autoSaveToFolder
                )
                .onHover { point(.save, $0) }
                SwitchRow(
                    title: "Open the editor", detail: "Without this, a small picture waits in the corner for a moment.",
                    isOn: $preferences.openEditorAfterCapture
                )
                .onHover { point(.editor, $0) }
            }
        }
    }

    private func point(_ row: ScreenshotsHint, _ isInside: Bool) {
        if isInside { lit = row } else if lit == row { lit = nil }
    }
}

// MARK: - Recording

private struct RecordingPage: View {
    @ObservedObject var preferences: Preferences

    var body: some View {
        SettingsScroll {
            RecordingStage(preferences: preferences)
        } content: {
            SettingsGroup(title: "Video") {
                SettingsRow(title: "Quality", detail: quality) {
                    Choice(
                        label: "Quality", options: [(.small, "Small"), (.balanced, "Balanced"), (.high, "Best")],
                        selection: $preferences.recordQuality
                    )
                }
                SettingsRow(title: "Frames per second", detail: "60 looks smoother and makes bigger files.") {
                    Choice(label: "Frames per second", options: [(30, "30"), (60, "60")], selection: $preferences.recordFPS)
                }
                SwitchRow(title: "Count down before it starts", isOn: $preferences.recordCountdown)
            }
            SettingsGroup(title: "Pointer") {
                SwitchRow(title: "Show the pointer", isOn: $preferences.recordCursor)
                SwitchRow(title: "Highlight clicks", isOn: $preferences.recordClicks)
                    .disabled(!preferences.recordCursor)
            }
            SettingsGroup(title: "Sound") {
                SwitchRow(title: "Microphone", detail: "Your voice.", isOn: $preferences.recordMicrophone)
                SwitchRow(title: "Mac sound", detail: "Music, videos and calls.", isOn: $preferences.recordSystemAudio)
            }
            Text("Recordings are saved to \(preferences.saveDirectory.lastPathComponent). Captura never deletes them by itself.")
                .font(.system(size: 12))
                .foregroundStyle(Design.quiet)
        }
    }

    private var quality: String {
        switch preferences.recordQuality {
        case .small: "Easiest to send."
        case .balanced: "Sharp text, good for almost everything."
        case .high: "Every pixel, bigger files."
        }
    }
}

// MARK: - Shortcuts

/// The actions that can have a shortcut, in the order the app lists them.
struct ShortcutAction: Identifiable {
    let title: String
    let icon: String
    let path: ReferenceWritableKeyPath<Preferences, HotkeyCombo?>
    var id: String { title }

    static let screenshots = [
        ShortcutAction(title: "Area", icon: "rectangle.dashed", path: \.areaHotkey),
        ShortcutAction(title: "Window", icon: "macwindow", path: \.windowHotkey),
        ShortcutAction(title: "Whole screen", icon: "display", path: \.fullscreenHotkey),
        ShortcutAction(title: "Scrolling page", icon: "arrow.up.and.down.text.horizontal", path: \.scrollCaptureHotkey),
        ShortcutAction(title: "The same area again", icon: "arrow.counterclockwise", path: \.repeatLastHotkey),
        ShortcutAction(title: "Edit the last screenshot", icon: "pencil", path: \.editLastHotkey),
    ]
    static let record = ShortcutAction(title: "Record the screen", icon: "video", path: \.recordHotkey)
    static let tools = [
        record,
        ShortcutAction(title: "Copy text from the screen", icon: "text.viewfinder", path: \.ocrCaptureHotkey),
        ShortcutAction(title: "Pick a color", icon: "eyedropper", path: \.colorPickerHotkey),
    ]
}

extension Preferences {
    /// Every combo except the one of `path`, to refuse duplicates.
    func hotkeys(except path: KeyPath<Preferences, HotkeyCombo?>) -> [HotkeyCombo] {
        (ShortcutAction.screenshots + ShortcutAction.tools).filter { $0.path != path }.compactMap { self[keyPath: $0.path] }
    }
}

private struct ShortcutsPage: View {
    @ObservedObject var preferences: Preferences
    @State private var lit: String?

    var body: some View {
        SettingsScroll {
            KeyboardStage(used: preferences.allHotkeys, lit: combo)
        } content: {
            ShortcutConflictNote(preferences: preferences)
            SettingsGroup(title: "Take a screenshot", detail: "Click a shortcut to change it.") {
                ForEach(ShortcutAction.screenshots) { row($0) }
            }
            SettingsGroup(title: "Record and tools") {
                ForEach(ShortcutAction.tools) { row($0) }
            }
        }
    }

    /// The row under the pointer, or the most used shortcut.
    private var combo: HotkeyCombo? {
        let all = ShortcutAction.screenshots + ShortcutAction.tools
        guard let action = all.first(where: { $0.id == lit }) ?? all.first else { return nil }
        return preferences[keyPath: action.path]
    }

    private func row(_ action: ShortcutAction) -> some View {
        ShortcutRow(action: action, preferences: preferences)
            .onHover { inside in
                if inside { lit = action.id } else if lit == action.id { lit = nil }
            }
    }
}

/// Shown while a Captura shortcut is also a macOS screenshot shortcut (both
/// would fire), and to confirm after the macOS one was turned off.
struct ShortcutConflictNote: View {
    @ObservedObject var preferences: Preferences
    var onShown: () -> Void = {}
    @State private var fixed: [SystemShortcuts.Conflict] = []

    var body: some View {
        // Computed on every pass: changing a shortcut below can create or
        // solve a conflict, and a hidden note would never get onAppear.
        let conflicts = SystemShortcuts.conflicts(with: preferences.allHotkeys)
        if !conflicts.isEmpty || !fixed.isEmpty {
            let shown = conflicts.isEmpty ? fixed : conflicts
            let keys = shown.map(\.combo.displayString).joined(separator: " and ")
            HStack(spacing: 14) {
                Image(systemName: conflicts.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(conflicts.isEmpty ? Design.ink : .orange)
                RowText(
                    title: conflicts.isEmpty ? "Only Captura answers to \(keys) now" : "macOS also uses \(keys)",
                    detail: conflicts.isEmpty
                        ? "You can turn the macOS shortcut on again in System Settings, under Keyboard."
                        : "Pressing it starts both apps. Turn off the macOS one?"
                )
                Spacer(minLength: 0)
                if !conflicts.isEmpty {
                    Button("Turn off") {
                        fixed = conflicts
                        SystemShortcuts.turnOff(conflicts)
                    }
                    .buttonStyle(.ink)
                }
            }
            .padding(14)
            .background(RoundedRectangle.panel.fill(Design.fill))
            .onAppear(perform: onShown)
        }
    }
}
