import SwiftUI
import Combine
import ScreenCaptureKit
import SensitiveContentAnalysis

@main
struct CapturaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var appState = AppState()

    // Backed by the same defaults key Preferences persists, so the Settings
    // toggle (via Preferences.save) hides/shows the icon live. AppStorage is
    // the one binding MenuBarExtra reliably observes, a hand-rolled Binding
    // into an ObservableObject never re-inserted the item.
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true

    var body: some Scene {
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            Image(systemName: "camera.viewfinder")
        }
        .menuBarExtraStyle(.window)
    }
}

/// Re-opening the app (Finder, Dock, Spotlight) while it's already running
/// restores a hidden menu bar icon, the documented way back after
/// "Hide menu bar icon". Uses the reopen Apple Event directly because a
/// delegate adaptor would displace SwiftUI's own app delegate.
final class ReopenObserver: NSObject {
    static let shared = ReopenObserver()
    var onReopen: (() -> Void)?

    func install() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleReopen(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication)
        )
    }

    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        onReopen?()
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var preferences = Preferences()
    @Published var captureDelay: Int {
        didSet { UserDefaults.standard.set(captureDelay, forKey: "captureDelay") }
    }

    let captureService = CaptureService()
    let hotkeyService = HotkeyService()
    let ocrService = OCRService()
    let historyService = HistoryService()

    private var onboardingWindow: NSWindow?
    private var onboardingModel: OnboardingModel?
    private var preferencesWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    init() {
        captureDelay = UserDefaults.standard.integer(forKey: "captureDelay")

        let arguments = ProcessInfo.processInfo.arguments

        // Dev flag: relive the onboarding (clears the completed marker).
        if Self.devHooksEnabled, arguments.contains("--reset-onboarding") {
            UserDefaults.standard.removeObject(forKey: "onboardingCompleted")
        }

        let isPreview = Self.devHooksEnabled && arguments.contains {
            $0.hasPrefix("--preview") || $0.hasPrefix("--test-") || $0.hasPrefix("--dump-") || $0 == "--capture-menubar"
        }

        hotkeyService.onAreaCapture = { [weak self] in self?.hotkeyCapture(.area) }
        hotkeyService.onWindowCapture = { [weak self] in self?.hotkeyCapture(.window) }
        hotkeyService.onFullscreenCapture = { [weak self] in self?.hotkeyCapture(.screen) }
        hotkeyService.onColorPicker = { [weak self] in self?.startColorPicker() }
        hotkeyService.onOCRCapture = { [weak self] in self?.hotkeyCapture(.text) }
        hotkeyService.onRepeatLast = { [weak self] in self?.repeatLastCapture() }
        hotkeyService.onScrollCapture = { [weak self] in self?.hotkeyCapture(.scroll) }
        hotkeyService.onRecord = { [weak self] in self?.recordHotkey() }

        // Dev/preview instances must NOT register global hotkeys: they would
        // steal them from the installed app while tests run.
        if !isPreview {
            hotkeyService.onRegistrationFailures = { failed in
                Task { @MainActor in
                    HUD.show(
                        icon: "keyboard",
                        failed.count == 1
                            ? "Shortcut \(failed[0]) is in use by another app"
                            : "Shortcuts in use by another app: \(failed.joined(separator: "  "))",
                        duration: 3.5
                    )
                }
            }
            hotkeyService.register(preferences: preferences)

            // Re-register global hotkeys whenever any preference changes so
            // edits in the Settings window take effect immediately.
            preferences.objectWillChange
                .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
                .sink { [weak self] in
                    guard let self else { return }
                    hotkeyService.register(preferences: preferences)
                }
                .store(in: &cancellables)
        }

        // Republish nested preference changes so the scene (menu bar icon
        // visibility) and panel labels react immediately.
        preferences.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        historyService.censorEnabled = preferences.censorSensitiveCaptures
        preferences.$censorSensitiveCaptures
            .sink { [weak self] enabled in self?.historyService.censorEnabled = enabled }
            .store(in: &cancellables)

        ReopenObserver.shared.onReopen = { [weak self] in
            guard let self else { return }
            if !preferences.showMenuBarIcon {
                preferences.showMenuBarIcon = true
                HUD.show(icon: "menubar.arrow.up.rectangle", "Menu bar icon restored")
            }
        }
        ReopenObserver.shared.install()

        historyService.exportOptions = preferences.fileOptions
        preferences.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                historyService.exportOptions = preferences.fileOptions
            }
            .store(in: &cancellables)
        if !isPreview { recoverRecordings() }

        // The app has no visible menu bar (LSUIElement), but an installed main
        // menu still routes key equivalents, without it, ⌘C/⌘V/⌘A wouldn't
        // work in any text field.
        DispatchQueue.main.async { Self.installMainMenu() }

        // The shortcut-conflict alert must never land on top of onboarding
        // (a modal over the welcome step is the first thing a new user would
        // see); new users get the fix inline on onboarding's shortcuts step,
        // the launch alert only covers users onboarded before it existed.
        if !isPreview {
            if UserDefaults.standard.bool(forKey: "onboardingCompleted") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    SystemShortcuts.offerTakeoverIfNeeded(hotkeys: self.preferences.allHotkeys)
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.showOnboarding()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            let windows = NSApp.windows.map { "\(type(of: $0)) \(Int($0.frame.width))x\(Int($0.frame.height)) visible=\($0.isVisible)" }
            Self.debugLog("windows after 3s: \(windows)")
        }

        if isPreview {
            Self.debugLog("preview hooks scheduled: \(arguments.dropFirst())")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Self.debugLog("running preview hooks")
                self.runPreviewHooks(arguments: arguments)
            }
        }
    }

    /// Preview/test CLI hooks only exist in debug builds; release binaries
    /// must not carry reachable test paths, exit() calls, or /tmp writes.
    nonisolated static let devHooksEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// Diagnostics are opt-in for normal runs (--verbose or CAPTURA_DEBUG=1)
    /// and automatic for dev hooks; stdout is block-buffered when piped, so
    /// logging goes to a file.
    nonisolated static let debugLoggingEnabled: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--verbose") { return true }
        if ProcessInfo.processInfo.environment["CAPTURA_DEBUG"] != nil { return true }
        return devHooksEnabled && arguments.contains {
            $0.hasPrefix("--preview") || $0.hasPrefix("--test-") || $0.hasPrefix("--dump-")
                || $0.hasPrefix("--probe-") || $0 == "--capture-menubar" || $0.hasPrefix("--snapshot")
        }
    }()

    nonisolated static func debugLog(_ message: String) {
        guard debugLoggingEnabled else { return }
        let line = "\(Date()) \(message)\n"
        let url = URL(fileURLWithPath: "/tmp/captura-debug.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Main menu

    private static func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Captura", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Captura", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    // MARK: - Windows

    func showOnboarding(startAtPermission: Bool = false) {
        if let existing = onboardingWindow, existing.isVisible {
            if startAtPermission {
                // A capture just failed: an existing window sitting on the
                // welcome step would show marketing instead of the fix.
                onboardingModel?.step = 1
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // Resume where a previous run left off: granting Screen Recording
        // forces a relaunch mid-onboarding, and starting over at the welcome
        // step reads as lost progress.
        let savedStep = min(max(UserDefaults.standard.integer(forKey: OnboardingModel.stepKey), 0), 2)
        let model = OnboardingModel(step: startAtPermission ? 1 : savedStep)
        let window = OnboardingWindow.window(model: model, preferences: preferences) { [weak self] in
            self?.onboardingWindow?.close()
        }
        // Closing the window at the final step counts as done: everything
        // after the permission grant is optional, and re-running onboarding
        // on every launch reads as a bug.
        var closeObserver: NSObjectProtocol?
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak model] _ in
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
            if model?.step == 2 {
                UserDefaults.standard.set(true, forKey: "onboardingCompleted")
                UserDefaults.standard.removeObject(forKey: OnboardingModel.stepKey)
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window
        onboardingModel = model
    }

    func dismissOnboarding() {
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    func showPreferences() {
        if let existing = preferencesWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = PreferencesView.window(
            self, page: ProcessInfo.processInfo.arguments.contains("--preview-hotkeys") ? .shortcuts : .general
        )
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow = window
    }

    // MARK: - Captures

    /// All capture entry points funnel through here: no Screen Recording
    /// permission means no silent failures, send the user to onboarding.
    /// The system dialog is only ever requested once per launch; the
    /// onboarding window owns the rest of the flow (including relaunch).
    private func requireScreenAccess(_ action: @escaping () -> Void) {
        if ScreenPermissions.hasAccess {
            action()
            return
        }
        ScreenPermissions.request()
        showOnboarding(startAtPermission: true)
    }

    private func withDelay(_ action: @escaping () -> Void) {
        if captureDelay > 0 {
            CountdownHUD.start(seconds: captureDelay, onFire: action)
        } else {
            action()
        }
    }

    /// A capture UI is already on screen (selection, picker, scroll session,
    /// or timer countdown). Starting another would orphan the first overlay
    /// stack with no dismissal path, so every entry point checks this first.
    private var captureUIBusy: Bool {
        captureService.isSelectionActive
            || ColorPickerOverlay.isActive
            || ScrollCaptureController.active != nil
            || CountdownHUD.isRunning
            || RecordingController.isPreparing
    }

    /// A capture failed AFTER a region/window was chosen, a real error, not
    /// a cancel. If Screen Recording access is missing, route to the
    /// permission step (grant, or relaunch when a fresh grant hasn't applied
    /// yet); otherwise it was a transient failure and the permission screen
    /// would only mislead.
    private func captureFailed() {
        if ScreenPermissions.hasAccess {
            HUD.show(icon: "exclamationmark.triangle", "Capture failed, please try again")
        } else {
            showOnboarding(startAtPermission: true)
        }
    }

    /// Every successful capture lands here: history, optional auto-save, editor.
    func handleCapture(_ image: NSImage) {
        let item = historyService.record(image)
        if preferences.autoSaveToFolder {
            autoSave(image)
        }
        let controller = openEditor(with: image, documentURL: item.map(historyService.documentURL))
        if let item {
            controller.onExportPreview = { [weak self] rendered in
                self?.historyService.updateThumbnail(forCaptureAt: item.url, from: rendered)
            }
        }
    }

    private func autoSave(_ image: NSImage) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let pointSize = image.size
        let options = preferences.fileOptions
        let format = options.format
        let directory = preferences.saveDirectory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let base = "Captura-\(formatter.string(from: Date()))"

        // Never clobber an earlier capture: bump a suffix on collision.
        var url = directory.appendingPathComponent("\(base).\(format.rawValue)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base)-\(counter).\(format.rawValue)")
            counter += 1
        }

        // Encoding a full-resolution capture is slow, keep it off the main thread.
        Task.detached(priority: .utility) {
            let data = ImageEncoder.data(for: cgImage, pointSize: pointSize, options: options)
            do {
                guard let data else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .withoutOverwriting)
            } catch {
                await MainActor.run {
                    HUD.show(icon: "exclamationmark.triangle", "Couldn't auto-save to \(directory.lastPathComponent)")
                }
            }
        }
    }

    /// Global capture hotkeys: normally start a flow, but while a selection
    /// overlay is up they switch the live mode (pressing the window-capture
    /// hotkey with the area overlay open means "window mode now", not
    /// "ignore me"). Re-triggering the mode already on screen is a no-op.
    private func hotkeyCapture(_ mode: CaptureMode) {
        let switching = captureService.isSelectionActive
        if switching {
            guard CaptureModePicker.selectedMode != mode else { return }
            captureService.dismissSelectionUI()
        }
        switch mode {
        case .area: startAreaCapture()
        case .window: startWindowCapture()
        case .scroll: startScrollCapture()
        case .text: startOCRCapture()
        case .record: startRecording()
        case .screen:
            // Direct hotkey keeps the instant fullscreen shot; as a mode
            // switch it arms click-to-capture like the bar's Screen segment.
            switching ? startScreenPick() : startFullscreenCapture()
        }
    }

    /// Shows the floating mode picker alongside the current selection UI.
    /// Selecting another mode tears the current selection down (without
    /// resolving it) and starts the chosen flow, whose own `showModePicker`
    /// call slides the thumb over, the panel itself never flickers.
    private func showModePicker(current: CaptureMode) {
        CaptureModePicker.show(selected: current, onSelect: { [weak self] mode in
            guard let self, mode != current else { return }
            captureService.dismissSelectionUI()
            switch mode {
            case .area: startAreaCapture()
            case .window: startWindowCapture()
            case .scroll: startScrollCapture()
            case .text: startOCRCapture()
            case .record: startRecording()
            case .screen: startScreenPick()
            }
        }, onDrag: { [weak self] phase, point, modifiers in
            guard let self else { return }
            if phase == .began {
                ensureAreaSelectionForBarDrag()
                NSCursor.capture.set()
            }
            captureService.driveSelectionDrag(phase, at: point, modifiers: modifiers)
        })
    }

    /// Pressing a bar segment and dragging out draws an area selection right
    /// away. If another mode's overlay is up, swap it for the crosshair one
    /// first (skipping the busy guard: replacing the live selection is the
    /// point here).
    private func ensureAreaSelectionForBarDrag() {
        guard !captureService.isAreaSelectionActive else { return }
        captureService.dismissSelectionUI()
        captureService.selectRegion { [weak self] region in
            CaptureModePicker.hide()
            guard let self, let region else { return }
            captureSelectedRegion(region)
        }
        showModePicker(current: .area)
    }

    /// Shared tail of every area-style selection (crosshair mode, or a drag
    /// inside the window/screen pickers): remember it for "repeat last",
    /// honor the timer, capture, and hand off. A nil image here is a real
    /// failure, the selection already happened.
    private func captureSelectedRegion(_ region: SelectedRegion) {
        captureService.lastRegion = region
        withDelay { [weak self] in
            guard let self else { return }
            Task {
                if let image = await self.captureService.captureRegion(region, roundedCorners: self.preferences.roundedAreaCorners) {
                    self.handleCapture(image)
                } else {
                    self.captureFailed()
                }
            }
        }
    }

    func startAreaCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            // Select first, then run any timer, then capture, a nil region
            // is a cancel.
            captureService.selectRegion { [weak self] region in
                CaptureModePicker.hide()
                guard let self, let region else { return }
                captureSelectedRegion(region)
            }
            showModePicker(current: .area)
        }
    }

    func startWindowCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectWindow { [weak self] windowID in
                CaptureModePicker.hide()
                guard let self, let windowID else { return }
                withDelay { [weak self] in
                    guard let self else { return }
                    Task {
                        if let image = await self.captureService.captureWindowImage(windowID: windowID, shadow: self.preferences.includeWindowShadow) {
                            self.handleCapture(image)
                        } else {
                            self.captureFailed()
                        }
                    }
                }
            }
            showModePicker(current: .window)
        }
    }

    /// "Screen" mode reached via the mode picker: arms a click-to-capture
    /// overlay instead of firing instantly, so cycling modes with Tab can
    /// pass through Screen without taking a shot. The fullscreen hotkey and
    /// menu item keep their immediate capture.
    func startScreenPick() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectScreen { [weak self] screen in
                CaptureModePicker.hide()
                guard let self, let screen else { return }
                withDelay { [weak self] in
                    guard let self else { return }
                    captureService.captureFullscreen(screen: screen) { [weak self] image in
                        guard let self else { return }
                        if let image {
                            handleCapture(image)
                        } else {
                            captureFailed()
                        }
                    }
                }
            }
            showModePicker(current: .screen)
        }
    }

    func startFullscreenCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            withDelay { [weak self] in
                guard let self else { return }
                captureService.captureFullscreen { [weak self] image in
                    guard let self else { return }
                    if let image {
                        handleCapture(image)
                    } else {
                        captureFailed()
                    }
                }
            }
        }
    }

    /// Instantly re-captures the last selected area, no selection UI.
    func repeatLastCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            guard captureService.lastRegion != nil else {
                HUD.show(icon: "rectangle.dashed", "No previous area capture")
                return
            }
            withDelay { [weak self] in
                guard let self else { return }
                captureService.repeatLastCapture(roundedCorners: preferences.roundedAreaCorners) { [weak self] image in
                    guard let self else { return }
                    if let image {
                        handleCapture(image)
                    } else {
                        captureFailed()
                    }
                }
            }
        }
    }

    /// Select an area, OCR it, and put the text straight on the clipboard.
    func startOCRCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectRegion(cursor: .textCapture) { [weak self] region in
                CaptureModePicker.hide()
                guard let self, let region else { return }
                Task {
                    guard let image = await self.captureService.captureRegion(region, roundedCorners: false) else {
                        self.captureFailed()
                        return
                    }
                    let text = await self.ocrService.recognizeAllText(in: image)
                    if text.isEmpty {
                        HUD.show(icon: "text.magnifyingglass", "No text found")
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        HUD.show(icon: "doc.on.clipboard.fill", "Copied \(text.count) characters")
                    }
                }
            }
            showModePicker(current: .text)
        }
    }

    /// Capture an entire scrolling page: select a region, scroll, stitch.
    func startScrollCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            ScrollCaptureController.start(captureService: captureService) { [weak self] image in
                guard let self, let image else { return }
                handleCapture(image)
            }
            showModePicker(current: .scroll)
        }
    }

    // MARK: - Recording

    /// Pick an area, window or screen, then the recording bar takes over.
    /// Screenshots keep working while a recording runs.
    func startRecording() {
        guard !captureUIBusy, RecordingController.active == nil else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectRecordingTarget { [weak self] target in
                CaptureModePicker.hide()
                guard let self, let target else { return }
                RecordingController.begin(
                    target: target, preferences: preferences,
                    onChangeTarget: { [weak self] in self?.startRecording() }
                ) { [weak self] url in
                    guard let self else { return }
                    openRecording(url)
                    await historyService.addRecording(url)
                }
            }
            showModePicker(current: .record)
        }
    }

    func toggleRecording() {
        RecordingController.active == nil ? startRecording() : RecordingController.shortcutPressed()
    }

    private func recordHotkey() {
        RecordingController.active == nil ? hotkeyCapture(.record) : RecordingController.shortcutPressed()
    }

    func openRecording(_ url: URL) {
        RecordingWindowController.show(url) { [weak self] changed in
            Task { await self?.historyService.refreshRecording(changed) }
        }
    }

    /// A recording that was running when the app or the Mac went down.
    private func recoverRecordings() {
        let folder = preferences.saveDirectory
        Task {
            for raw in RecordingFiles.leftovers() {
                guard let saved = await RecordingFiles.recoverLeftover(raw, in: folder) else { continue }
                await historyService.addRecording(saved)
                HUD.show(icon: "arrow.counterclockwise", "Recovered an unfinished recording", duration: 4)
            }
        }
    }

    func startColorPicker() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            ColorPickerOverlay.start(onFailure: { self?.captureFailed() })
        }
    }

    @discardableResult
    func openEditor(with image: NSImage, documentURL: URL? = nil, isNewCapture: Bool = true) -> EditorWindowController {
        let controller = EditorWindowController(
            image: image, ocrService: ocrService, preferences: preferences,
            documentURL: documentURL, copiesOnOpen: isNewCapture
        )
        controller.showWindow(nil)
        return controller
    }

    func openFromHistory(_ item: HistoryItem) {
        if item.isRecording {
            guard FileManager.default.fileExists(atPath: item.url.path) else {
                HUD.show(icon: "exclamationmark.triangle", "The video was moved or deleted")
                Task { await historyService.refreshRecording(item.url) }
                return
            }
            openRecording(item.url)
            return
        }
        let document = historyService.documentURL(for: item)
        // One editor per capture: two would overwrite each other's edits.
        if EditorWindowController.focus(documentURL: document) { return }
        guard let image = historyService.image(for: item) else {
            HUD.show(icon: "exclamationmark.triangle", "Capture file is missing")
            return
        }
        let controller = openEditor(with: image, documentURL: document, isNewCapture: false)
        controller.onExportPreview = { [weak self] rendered in
            self?.historyService.updateThumbnail(forCaptureAt: item.url, from: rendered)
        }
    }

    // MARK: - Preview hooks (UI verification without real captures)

    private func runPreviewHooks(arguments: [String]) {
        #if DEBUG
        if arguments.contains("--test-regressions") {
            Task { exit(await RegressionTests.run(preferences: preferences) ? 0 : 1) }
            return
        }
        if let index = arguments.firstIndex(of: "--test-recording"), index + 1 < arguments.count {
            Task { exit(await RegressionTests.runRecording(arguments[index + 1]) ? 0 : 1) }
            return
        }
        if let index = arguments.firstIndex(of: "--preview-gallery"), index + 1 < arguments.count {
            let folder = URL(fileURLWithPath: arguments[index + 1])
            Task { await Gallery.run(self, folder: folder); exit(0) }
            return
        }
        if let index = arguments.firstIndex(of: "--test-flow"), index + 1 < arguments.count {
            let folder = URL(fileURLWithPath: arguments[index + 1])
            Task { exit(await RegressionTests.runFlow(self, folder: folder) ? 0 : 1) }
            return
        }
        #endif
        if arguments.contains("--test-stitch") {
            let ok = ScrollStitcherTests.run()
            exit(ok ? 0 : 1)
        }
        if arguments.contains("--test-typography") {
            let ok = TypographyTests.run()
            exit(ok ? 0 : 1)
        }
        if arguments.contains("--test-persist") {
            let ok = PersistenceTests.run()
            exit(ok ? 0 : 1)
        }
        if arguments.contains("--test-persist-io") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("captura-persist-io.captura")
            try? FileManager.default.removeItem(at: url)
            let controller = EditorWindowController(image: Self.previewImage(), ocrService: ocrService, preferences: preferences, documentURL: url)
            controller.showWindow(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let ok = controller.runPersistIOTest()
                try? FileManager.default.removeItem(at: url)
                exit(ok ? 0 : 1)
            }
        }
        if arguments.contains("--test-sensitivity") {
            Task {
                let analyzer = SCSensitivityAnalyzer()
                print("analysisPolicy: \(analyzer.analysisPolicy.rawValue) (0 = disabled)")
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("captura-sca-probe.png")
                if let tiff = Self.previewImage().tiffRepresentation,
                   let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? data.write(to: url)
                    do {
                        let result = try await analyzer.analyzeImage(at: url)
                        print("analyzeImage OK, isSensitive=\(result.isSensitive)")
                    } catch {
                        print("analyzeImage FAILED: \(error)")
                    }
                }
                exit(0)
            }
        }
        if arguments.contains("--preview-editor") {
            openEditor(with: Self.previewImage())
        }
        if arguments.contains("--preview-crop") {
            let controller = openEditor(with: Self.previewImage())
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                controller.previewCropSelection()
            }
        }
        if arguments.contains("--probe-hittest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                guard let window = NSApp.windows.max(by: { $0.frame.width < $1.frame.width }),
                      let contentView = window.contentView else { return }

                func dumpTree(_ view: NSView, depth: Int) {
                    let indent = String(repeating: "  ", count: depth)
                    Self.debugLog("\(indent)\(type(of: view)) frame=\(NSIntegralRect(view.frame)) areas=\(view.trackingAreas.count)")
                    if depth < 4 {
                        for sub in view.subviews {
                            dumpTree(sub, depth: depth + 1)
                        }
                    }
                }
                Self.debugLog("=== view tree ===")
                dumpTree(contentView, depth: 0)

                // NSHostingView is flipped: these are top-left-origin coords.
                let size = contentView.bounds.size
                let probes: [(String, NSPoint)] = [
                    ("palette (bottom-center)", NSPoint(x: size.width / 2, y: size.height - 37)),
                    ("action bar (top-right)", NSPoint(x: size.width - 140, y: 54)),
                    ("canvas (center)", NSPoint(x: size.width / 2, y: size.height / 2)),
                ]
                for (label, point) in probes {
                    let superPoint = contentView.superview.map { contentView.convert(point, to: $0) } ?? point
                    var chain: [String] = []
                    var current: NSView? = contentView.hitTest(superPoint)
                    while let view = current, chain.count < 6 {
                        chain.append("\(type(of: view))")
                        current = view.superview
                    }
                    Self.debugLog("hit \(label) @\(point): \(chain.joined(separator: " < "))")
                }
            }
        }
        if arguments.contains("--preview-background") {
            let controller = openEditor(with: Self.previewImage())
            controller.applyPreviewBackground()
        }
        if arguments.contains("--preview-overhang") {
            let controller = EditorWindowController(image: Self.previewImage(), ocrService: ocrService, preferences: preferences)
            controller.showWindow(nil)
            controller.addPreviewOverhangAnnotations()
        }
        if arguments.contains("--preview-translate") {
            let controller = openEditor(with: Self.translatePreviewImage())
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                controller.translateInPlace { texts in texts.map { $0.uppercased() } }
            }
        }
        if arguments.contains("--preview-translate-picker") {
            let controller = openEditor(with: Self.translatePreviewImage())
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                controller.translateCapture()
            }
            // The generic --snapshot-dir pass can miss popover windows, so
            // render the popover's content view explicitly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                for window in NSApp.windows where window.className.contains("Popover") {
                    guard let view = window.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: "/tmp/captura-translate-popover.png"))
                    }
                }
            }
        }
        if arguments.contains("--preview-qr") {
            let controller = openEditor(with: Self.qrPreviewImage())
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                controller.openQR()
            }
        }
        if arguments.contains("--test-lift-undo") {
            let controller = openEditor(with: Self.previewImage())
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                controller.debugVerifyImageEditUndo()
                exit(0)
            }
        }
        if arguments.contains("--preview-fullscreen") {
            startFullscreenCapture()
        }
        if arguments.contains("--preview-selection") {
            captureService.selectRegion { _ in CaptureModePicker.hide() }
            showModePicker(current: .area)
        }
        if arguments.contains("--preview-scroll") {
            let screen = NSScreen.main ?? NSScreen.screens[0]
            let rect = CGRect(x: 200, y: 160, width: 700, height: 500)
            let region = SelectedRegion(
                rect: rect,
                displayID: screen.displayID,
                cocoaRect: CGRect(
                    x: screen.frame.origin.x + rect.minX,
                    y: screen.frame.maxY - rect.maxY,
                    width: rect.width,
                    height: rect.height
                )
            )
            ScrollCaptureController.start(region: region, uiOnly: !CGPreflightScreenCaptureAccess()) { [weak self] image in
                guard let self, let image else { return }
                openEditor(with: image)
            }
        }
        if arguments.contains("--dump-cursors") {
            for (name, cursor) in [("capture", NSCursor.capture), ("textCapture", NSCursor.textCapture)] {
                let image = cursor.image
                // Rasterize at 4x so the tiny cursor is inspectable.
                let scaled = NSImage(size: NSSize(width: image.size.width * 4, height: image.size.height * 4))
                scaled.lockFocus()
                NSGraphicsContext.current?.imageInterpolation = .high
                image.draw(in: NSRect(origin: .zero, size: scaled.size))
                scaled.unlockFocus()
                if let tiff = scaled.tiffRepresentation,
                   let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/captura-cursor-\(name).png"))
                }
            }
            exit(0)
        }
        if arguments.contains("--preview-prefs") {
            showPreferences()
        }
        if arguments.contains("--preview-hide-icon") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                Task { await Self.captureMenuBar(to: "/tmp/captura-icon-before.png") }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                Self.debugLog("setting showMenuBarIcon = false")
                self.preferences.showMenuBarIcon = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                Task {
                    await Self.captureMenuBar(to: "/tmp/captura-icon-after.png")
                    self.preferences.showMenuBarIcon = true
                    try? await Task.sleep(for: .seconds(1))
                    NSApp.terminate(nil)
                }
            }
        }
        if arguments.contains("--preview-onboarding") {
            showOnboarding()
        }
        if arguments.contains("--preview-permissions") {
            showOnboarding(startAtPermission: true)
        }
        if arguments.contains("--preview-hud") {
            HUD.show(icon: "eyedropper.full", "#4A90D9 copied", swatch: .systemBlue, duration: 10)
        }

        // `--capture-menubar <path>` captures the top strip of the main
        // display via SCK, diagnoses both TCC state and icon visibility.
        if let index = arguments.firstIndex(of: "--capture-menubar"), index + 1 < arguments.count {
            let path = arguments[index + 1]
            Task { @MainActor in
                Self.debugLog("preflight=\(CGPreflightScreenCaptureAccess())")
                let ok = await Self.captureMenuBar(to: path)
                exit(ok ? 0 : 1)
            }
        }

        // `--snapshot-dir <path>` renders every visible window's content view
        // to PNG (no Screen Recording permission needed) and quits.
        if let index = arguments.firstIndex(of: "--snapshot-dir"), index + 1 < arguments.count {
            let dir = arguments[index + 1]
            Self.debugLog("snapshot scheduled to \(dir)")
            // Late enough for the slowest preview (OCR + typography analysis
            // + background reconstruction in --preview-translate).
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
                Self.debugLog("snapshotting \(NSApp.windows.count) windows")
                Self.snapshotWindows(to: dir)
                Self.debugLog("snapshot done, terminating")
                NSApp.terminate(nil)
            }
        }
    }

    @discardableResult
    private static func captureMenuBar(to path: String) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return false }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let config = CaptureService.screenshotConfiguration()
            let rect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: 40)
            config.sourceRect = rect
            config.width = Int(rect.width * scale)
            config.height = Int(rect.height * scale)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rep = NSBitmapImageRep(cgImage: image)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            Self.debugLog("menubar captured to \(path)")
            return true
        } catch {
            Self.debugLog("menubar capture FAILED: \(error)")
            return false
        }
    }

    private static func snapshotWindows(to dir: String) {
        for window in NSApp.windows {
            func findScroll(_ view: NSView) -> FittingScrollView? {
                if let scroll = view as? FittingScrollView { return scroll }
                for sub in view.subviews {
                    if let found = findScroll(sub) { return found }
                }
                return nil
            }
            if let contentView = window.contentView, let scroll = findScroll(contentView) {
                debugLog("at snapshot: mag=\(scroll.magnification) clipBounds=\(scroll.contentView.bounds) clipFrame=\(scroll.contentView.frame)")
            }
        }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (index, window) in NSApp.windows.enumerated() {
            guard window.isVisible, let view = window.contentView, view.bounds.width > 1 else { continue }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { continue }
            let name = "window-\(index)-\(Int(view.bounds.width))x\(Int(view.bounds.height)).png"
            try? data.write(to: url.appendingPathComponent(name))
        }
    }

    /// A capture-like image with text paragraphs on varied backgrounds
    /// (dev hook for in-place translation).
    /// Exercises the typography matcher: mixed sizes, weights, colors,
    /// center/right alignment and a gradient banner.
    private static func translatePreviewImage() -> NSImage {
        let size = NSSize(width: 900, height: 640)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()

        func attrs(_ pointSize: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> [NSAttributedString.Key: Any] {
            [.font: NSFont.systemFont(ofSize: pointSize, weight: weight), .foregroundColor: color]
        }

        ("Design que respeita seu foco" as NSString)
            .draw(at: NSPoint(x: 60, y: 560), withAttributes: attrs(34, .bold, NSColor(calibratedWhite: 0.1, alpha: 1)))

        let body = attrs(20, .regular, NSColor(calibratedWhite: 0.3, alpha: 1))
        ("Bem-vindo ao Captura, a melhor ferramenta de captura" as NSString).draw(at: NSPoint(x: 60, y: 500), withAttributes: body)
        ("de tela para o seu Mac. Rapida, bonita e privada." as NSString).draw(at: NSPoint(x: 60, y: 472), withAttributes: body)

        // Centered pair around x = 450.
        let caption = attrs(17, .medium, NSColor(calibratedRed: 0.25, green: 0.3, blue: 0.75, alpha: 1))
        for (text, y) in [("Todas as traducoes acontecem", CGFloat(404)), ("no seu computador.", CGFloat(378))] {
            let width = (text as NSString).size(withAttributes: caption).width
            (text as NSString).draw(at: NSPoint(x: 450 - width / 2, y: y), withAttributes: caption)
        }

        // Gradient banner: per-line background sampling has to track it.
        let banner = NSRect(x: 60, y: 130, width: 780, height: 190)
        NSGradient(
            starting: NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.32, alpha: 1),
            ending: NSColor(calibratedRed: 0.38, green: 0.16, blue: 0.45, alpha: 1)
        )?.draw(in: banner, angle: 90)
        let light = attrs(22, .bold, NSColor(calibratedWhite: 0.97, alpha: 1))
        ("Nenhum dado sai da sua maquina." as NSString).draw(at: NSPoint(x: 90, y: 250), withAttributes: light)
        ("A privacidade vem em primeiro lugar." as NSString).draw(at: NSPoint(x: 90, y: 214), withAttributes: light)

        // Right-aligned pair ending at x = 840.
        let footer = attrs(15, .semibold, NSColor(calibratedRed: 0.55, green: 0.28, blue: 0.1, alpha: 1))
        for (text, y) in [("Feito em Sao Paulo", CGFloat(84)), ("com carinho", CGFloat(60))] {
            let width = (text as NSString).size(withAttributes: footer).width
            (text as NSString).draw(at: NSPoint(x: 840 - width, y: y), withAttributes: footer)
        }

        image.unlockFocus()
        return image
    }

    /// A capture-like image containing a scannable QR code (dev hook).
    private static func qrPreviewImage() -> NSImage {
        let size = NSSize(width: 900, height: 620)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.93, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        for (payload, x) in [("https://github.com/arthurrmp/captura", CGFloat(120)), ("https://shottr.cc", CGFloat(520))] {
            if let filter = CIFilter(name: "CIQRCodeGenerator") {
                filter.setValue(payload.data(using: .utf8), forKey: "inputMessage")
                if let output = filter.outputImage {
                    let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
                    if let cg = CIContext().createCGImage(scaled, from: scaled.extent) {
                        NSImage(cgImage: cg, size: .zero).draw(in: NSRect(x: x, y: 180, width: 260, height: 260))
                    }
                }
            }
        }
        ("Scan me" as NSString).draw(at: NSPoint(x: 390, y: 100), withAttributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .semibold),
            .foregroundColor: NSColor.darkGray,
        ])
        image.unlockFocus()
        return image
    }

    private static func previewImage() -> NSImage {
        let size = NSSize(width: 1200, height: 760)
        let image = NSImage(size: size)
        image.lockFocus()
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.16, green: 0.31, blue: 0.65, alpha: 1),
            NSColor(calibratedRed: 0.55, green: 0.23, blue: 0.58, alpha: 1),
            NSColor(calibratedRed: 0.90, green: 0.45, blue: 0.30, alpha: 1),
        ])
        gradient?.draw(in: NSRect(origin: .zero, size: size), angle: 35)
        let text = "Sample Capture" as NSString
        text.draw(at: NSPoint(x: 80, y: 600), withAttributes: [
            .font: NSFont.systemFont(ofSize: 48, weight: .bold),
            .foregroundColor: NSColor.white,
        ])
        image.unlockFocus()
        return image
    }
}
