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
                    .id(ShortcutConflictNote.page)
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
    @ObservedObject private var key = AIKey.shared
    @State private var asksForKey = false
    @State private var removesKey = false
    @State private var asksForModel = false
    @State private var modelName = ""
    private static let otherModel = "\u{2026}"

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
                SettingsRow(title: "See the welcome again", detail: "What Captura does, what it needs from macOS, and the main shortcut.") {
                    Button("Show") { appState.showOnboarding(at: OnboardingModel.first) }.buttonStyle(.quiet)
                }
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
                SwitchRow(
                    title: "Save screenshots there too",
                    detail: "Videos are always saved. Without this, screenshots only stay in Recents.", isOn: $preferences.autoSaveToFolder
                )
                SettingsRow(title: "Keep Recents for", detail: used) {
                    InkMenu(label: "Keep Recents for", options: Preferences.recentsChoices.map { ($0.days, $0.title) }, selection: $preferences.recentsDays)
                }
                .task { usedBytes = await appState.historyService.usedBytes() }
            }
            SettingsGroup(title: "Translation") {
                SettingsRow(title: "Default language", detail: "For Translate, until you choose another there.") {
                    InkMenu(label: "Default language", options: Self.languages, selection: $preferences.translationTarget)
                }
            }
            SettingsGroup(title: "Edit with AI") {
                if let kept = key.kept {
                    SettingsRow(title: "Your key from \(kept.service.name)", detail: "Ends in \(kept.ending). It is in the keychain of this Mac.") {
                        Button("Remove\u{2026}") { removesKey = true }.buttonStyle(.quiet)
                            .alert("Remove your key?", isPresented: $removesKey) {
                                Button("Remove", role: .destructive, action: key.remove)
                                Button("Cancel", role: .cancel) {}
                            } message: { Text("To edit with AI again, you need to paste a key again.") }
                    }
                    SettingsRow(title: "AI model", detail: "Automatic takes the newest one from \(kept.service.name). Each has its own quality and price.") {
                        InkMenu(label: "AI model", options: key.options + [(Self.otherModel, "Another one\u{2026}")], selection: Binding { key.choice } set: { id in
                            guard id == Self.otherModel else { return key.choice = id }
                            (modelName, asksForModel) = ("", true)
                        })
                        .alert("Which model?", isPresented: $asksForModel) {
                            TextField("Name of the model", text: $modelName)
                            Button("Use it") { key.choose(named: modelName) }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text("Only for a model that is not in the list. Write its name as \(kept.service.name) writes it for developers.") }
                    }
                    .task { await key.look() }
                } else {
                    SettingsRow(title: "Your own key", detail: "For changing pictures with your words. Without a key, no picture leaves this Mac.") {
                        Button("Add a key\u{2026}") { asksForKey = true }
                            .buttonStyle(.quiet)
                            // Stays while people get the key in their browser.
                            .sheet(isPresented: $asksForKey) { AIKeyForm(onCancel: { asksForKey = false }, onDone: { asksForKey = false }).padding(20).frame(width: 360) }
                    }
                }
            }
        }
    }

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    private var lastCheck: String? {
        updates.lastCheck.map { "Last looked \($0.formatted(.relative(presentation: .named)))." }
    }

    private var used: String? {
        guard usedBytes > 0 else { return nil }
        // The oldest go sooner when there are too many, so it says when.
        let (most, pictures) = (appState.historyService.mostBytes, appState.historyService.mostPictures)
        func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        return "Using \(size(usedBytes)). After \(pictures.formatted()) pictures or \(size(most)), the oldest go first."
    }

    private var folder: String {
        let path = (preferences.saveDirectory.path as NSString).abbreviatingWithTildeInPath
        return path.hasPrefix("~/") ? String(path.dropFirst(2)) : path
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
    @State private var isAtZoom = false

    var body: some View {
        SettingsScroll {
            RecordingStage(preferences: preferences, showsZoom: isAtZoom)
        } content: {
            SettingsGroup(title: "Video") {
                SettingsRow(title: "Quality", detail: quality) {
                    Choice(
                        label: "Quality", options: RecordingQuality.allCases.map { ($0, $0.title) },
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
                SwitchRow(
                    title: "Zoom in on clicks",
                    detail: "The video moves closer where you click and follows the pointer. You can change it for each video.",
                    isOn: $preferences.recordZoom
                )
                .onHover { isAtZoom = $0 }
                // From here on the picture shows the switch, not the pointer.
                .onChange(of: preferences.recordZoom) { isAtZoom = false }
                if preferences.recordZoom {
                    SettingsRow(title: "How close") { CloserSlider(value: $preferences.recordCloseness).frame(width: 220) }
                        .transition(.opacity)
                }
            }
            .animation(Design.reducesMotion ? nil : .snappy(duration: 0.25), value: preferences.recordZoom)
            SettingsGroup(title: "Sound") {
                SwitchRow(title: "Microphone", detail: "Your voice.", isOn: $preferences.recordMicrophone)
                SwitchRow(title: "Mac sound", detail: "Music, videos and calls.", isOn: $preferences.recordSystemAudio)
            }
            SettingsGroup(title: "After each recording") {
                SwitchRow(title: "Copy it", detail: "Ready to paste as a file. It takes the place of what you copied before.", isOn: $preferences.copyAfterRecording)
                SwitchRow(
                    title: "Open the editor", detail: "Without this, a small picture waits in the corner for a moment.",
                    isOn: $preferences.openEditorAfterRecording
                )
            }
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
    var detail: String?
    let path: ReferenceWritableKeyPath<Preferences, HotkeyCombo?>
    var id: String { title }

    /// The one that leads to everything.
    static let main = ShortcutAction(
        title: "Capture", icon: "camera",
        detail: "Drag over an area or click a window. Press it again for the whole screen. Video, Scroll and Text are in the bar at the bottom.", path: \.areaHotkey
    )
    /// The same as the main one. Only for who has keys for it from before.
    static let window = ShortcutAction(title: "Window", icon: "macwindow", path: \.windowHotkey)
    static let more = [
        ShortcutAction(title: "Whole screen", icon: "display", path: \.fullscreenHotkey),
        ShortcutAction(title: "Scrolling page", icon: "arrow.up.and.down.text.horizontal", path: \.scrollCaptureHotkey),
        ShortcutAction(title: "The same area again", icon: "arrow.counterclockwise", path: \.repeatLastHotkey),
        ShortcutAction(title: "Edit the last screenshot", icon: "pencil", path: \.editLastHotkey),
    ]
    static let tools = [
        ShortcutAction(title: "Record the screen", icon: "video", path: \.recordHotkey),
        ShortcutAction(title: "Copy text from the screen", icon: "text.viewfinder", path: \.ocrCaptureHotkey),
        ShortcutAction(title: "Pick a color", icon: "eyedropper", path: \.colorPickerHotkey),
    ]
    static let all = [main, window] + more + tools
}

extension Preferences {
    /// What these keys already do in Captura, apart from `path`.
    func action(with combo: HotkeyCombo, except path: KeyPath<Preferences, HotkeyCombo?>) -> ShortcutAction? {
        ShortcutAction.all.first { $0.path != path && self[keyPath: $0.path] == combo }
    }
}

private struct ShortcutsPage: View {
    @ObservedObject var preferences: Preferences
    @State private var lit: String?

    var body: some View {
        ShowsConflicts(preferences: preferences) {
            SettingsScroll {
                KeyboardStage(used: preferences.allHotkeys, lit: combo)
            } content: {
                ShortcutConflictNote(preferences: preferences)
                if preferences.canUseOneShortcut {
                    SettingsNote(
                        icon: "keyboard", title: "Recommended: one shortcut for everything",
                        detail: "\u{21E7}\u{2318}S takes the place of \u{21E7}\u{2318}1, 2 and 3. Where it means Save As, Captura opens instead.",
                        button: "Use \u{21E7}\u{2318}S", isMain: true, action: preferences.useOneShortcut
                    )
                }
                SettingsGroup(title: "Main shortcut", detail: preferences.canUseOneShortcut ? "Click the keys to change them." : preferences.mainShortcutAdvice) { row(.main) }
                SettingsGroup(title: "Extra shortcuts") {
                    if preferences.windowHotkey != nil { row(.window) }
                    ForEach(ShortcutAction.more + ShortcutAction.tools) { row($0) }
                }
            }
        }
    }

    /// The row under the pointer, or the most used shortcut.
    private var combo: HotkeyCombo? {
        preferences[keyPath: (ShortcutAction.all.first { $0.id == lit } ?? .main).path]
    }

    private func row(_ action: ShortcutAction) -> some View {
        ShortcutRow(action: action, preferences: preferences)
            .onHover { inside in
                if inside { lit = action.id } else if lit == action.id { lit = nil }
            }
    }
}

/// Scrolls to the top, where the note is, when new keys need an answer: the
/// changed row may be far down.
struct ShowsConflicts<Content: View>: View {
    @ObservedObject var preferences: Preferences
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            content.onChange(of: preferences.allHotkeys) { old, new in
                let added = new.filter { !old.contains($0) }
                guard !SystemShortcuts.conflicts(with: added).isEmpty || !SystemShortcuts.others(with: added).isEmpty else { return }
                // Once the note is there.
                DispatchQueue.main.async { withAnimation(Design.reducesMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo(ShortcutConflictNote.page, anchor: .top) } }
            }
        }
    }
}

/// Shown while macOS answers to a Captura shortcut too (both would start),
/// and to confirm after the macOS one was turned off.
struct ShortcutConflictNote: View {
    /// The page it is at the top of.
    static let page = "page"
    @ObservedObject var preferences: Preferences
    var onShown: () -> Void = {}
    @State private var fixed: [HotkeyCombo] = []
    @State private var reads = 0

    var body: some View {
        // Computed on every pass: changing a shortcut below can create or
        // solve a conflict, and a hidden note would never get onAppear.
        let _ = reads
        let all = preferences.allHotkeys
        let conflicts = SystemShortcuts.conflicts(with: all)
        let others = SystemShortcuts.others(with: all)
        let solved = fixed.filter(all.contains)
        VStack(spacing: 8) {
            if !conflicts.isEmpty {
                note(
                    "exclamationmark.triangle.fill", "macOS also uses \(names(conflicts.map(\.combo))) for screenshots",
                    "One press starts both. Turn off the macOS \(conflicts.count == 1 ? "one" : "ones")?", "Turn off"
                ) {
                    fixed = conflicts.map(\.combo)
                    SystemShortcuts.turnOff(conflicts)
                    reads += 1
                }
            }
            if !others.isEmpty {
                note(
                    "exclamationmark.triangle.fill", "macOS also uses \(names(others))",
                    "One press starts both. Choose other keys, or turn off the macOS \(others.count == 1 ? "one" : "ones").", "Open System Settings"
                ) {
                    URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts").map { _ = NSWorkspace.shared.open($0) }
                }
            }
            if conflicts.isEmpty, !solved.isEmpty {
                note(
                    "checkmark.circle.fill", "Only Captura answers to \(names(solved)) now",
                    "You can turn the macOS \(solved.count == 1 ? "shortcut" : "shortcuts") on again in System Settings, under Keyboard."
                )
            }
        }
        // The person comes back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reads += 1 }
    }

    private func names(_ combos: [HotkeyCombo]) -> String {
        combos.map(\.displayString).formatted(.list(type: .and).locale(Locale(identifier: "en")))
    }

    private func note(_ icon: String, _ title: String, _ detail: String, _ button: String? = nil, _ action: @escaping () -> Void = {}) -> some View {
        // One filled button: the thing most people do next is choosing other keys.
        SettingsNote(icon: icon, title: title, detail: detail, button: button, isMain: button == "Turn off", action: action)
            .onAppear(perform: onShown)
    }
}

/// Something to know, above the settings it is about.
private struct SettingsNote: View {
    let icon: String
    let title: String
    let detail: String
    var button: String?
    var isMain = false
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundStyle(Design.ink)
            RowText(title: title, detail: detail)
            Spacer(minLength: 0)
            if let button { Button(button, action: action).buttonStyle(isMain ? .ink : .quiet) }
        }
        .padding(14)
        .background(RoundedRectangle.panel.fill(Design.fill))
    }
}
