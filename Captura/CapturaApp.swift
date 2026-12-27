import SwiftUI
import Combine
import ScreenCaptureKit

@main
enum Start {
    @MainActor static func main() {
        TextHelper.runIfAsked()
        CapturaApp.main()
    }
}

struct CapturaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var appState = AppState()

    // Backed by the same defaults key Preferences persists, so the Settings
    // toggle (via Preferences.save) hides/shows the icon live. AppStorage is
    // the one binding MenuBarExtra reliably observes, a hand-rolled Binding
    // into an ObservableObject never re-inserted the item.
    @AppStorage("showMenuBarIcon", store: .captura) private var showMenuBarIcon = true

    var body: some Scene {
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            Image(nsImage: .capturaMark)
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
        didSet { UserDefaults.captura.set(captureDelay, forKey: "captureDelay") }
    }

    let captureService = CaptureService()
    let hotkeyService = HotkeyService()
    let ocrService = OCRService()
    let historyService = HistoryService()

    /// For Shortcuts, which has no other way in.
    static weak var current: AppState?
    /// The capture that Shortcuts waits for.
    var request: CaptureRequest?

    private var onboardingWindow: NSWindow?
    private var onboardingModel: OnboardingModel?
    private var preferencesWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    init() {
        captureDelay = UserDefaults.captura.integer(forKey: "captureDelay")
        Self.current = self
        OpenedFiles.open = { [weak self] files in Task { await self?.openPictures(files) } }

        let arguments = ProcessInfo.processInfo.arguments

        // Dev flag: relive the onboarding (clears the completed marker).
        if Self.devHooksEnabled, arguments.contains("--reset-onboarding") {
            UserDefaults.captura.removeObject(forKey: "onboardingCompleted")
        }

        let isPreview = TestRun.isActive

        captureService.hidesDesktopFiles = { [weak self] in self?.preferences.hidesDesktopFiles ?? false }
        captureService.onScreensChanged = { [weak self] in self?.chooseAgain(displaysChanged: $0) }

        AppPresence.staysOutOfDock = isPreview

        ZoomStore.shared.onWait = { [weak self] file, zoom in
            if let card = CaptureCard.current, card.model.video?.file == file { return card.waitForCopy(zoom) }
            Task { await self?.showCard(of: file, zoom, isNew: false, isCopying: true) }
        }
        ZoomStore.shared.onMove = { [weak self] old, new, zoom in
            Task { await self?.historyService.moveRecording(old, to: new, zoom: zoom) }
        }
        ZoomStore.shared.onChange = { [weak self] file, zoom in
            Task { await self?.historyService.refreshRecording(file, zoom: zoom, onlyListed: true) }
        }

        hotkeyService.onAreaCapture = { [weak self] in self?.hotkeyCapture(.photo, \.areaHotkey) }
        hotkeyService.onWindowCapture = { [weak self] in self?.hotkeyCapture(.photo, \.windowHotkey) }
        hotkeyService.onFullscreenCapture = { [weak self] in self?.fullscreenHotkey() }
        hotkeyService.onColorPicker = { [weak self] in self?.startColorPicker() }
        hotkeyService.onOCRCapture = { [weak self] in self?.hotkeyCapture(.text, \.ocrCaptureHotkey) }
        hotkeyService.onRepeatLast = { [weak self] in self?.repeatLastCapture() }
        hotkeyService.onScrollCapture = { [weak self] in self?.hotkeyCapture(.scroll, \.scrollCaptureHotkey) }
        hotkeyService.onEditLast = { [weak self] in self?.editLastCapture() }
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

        ReopenObserver.shared.onReopen = { [weak self] in
            guard let self else { return }
            if !preferences.showMenuBarIcon {
                preferences.showMenuBarIcon = true
                HUD.show(icon: "menubar.arrow.up.rectangle", "Menu bar icon restored")
            }
            // Macs with a notch hide icons that do not fit: opening the app
            // again must always show something.
            guard !captureUIBusy, !RecordingController.isRecording else { return }
            if let open = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
                open.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else if UserDefaults.captura.bool(forKey: "onboardingCompleted") {
                showPreferences()
            } else {
                showOnboarding()
            }
        }
        ReopenObserver.shared.install()

        historyService.exportOptions = preferences.fileOptions
        historyService.keepsDays = preferences.recentsDays
        preferences.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                historyService.exportOptions = preferences.fileOptions
                historyService.keepsDays = preferences.recentsDays
            }
            .store(in: &cancellables)
        if !isPreview {
            recoverRecordings()
            Updates.shared.start()
            TextHelper.prepareNewVersion()
        }

        // The app has no visible menu bar (LSUIElement), but an installed main
        // menu still routes key equivalents, without it, ⌘C/⌘V/⌘A wouldn't
        // work in any text field.
        DispatchQueue.main.async { Self.installMainMenu() }

        // The shortcut-conflict alert must never land on top of onboarding
        // (a modal over the welcome step is the first thing a new user would
        // see); new users get the fix inline on onboarding's shortcuts step,
        // the launch alert only covers users onboarded before it existed.
        if !isPreview {
            if UserDefaults.captura.bool(forKey: "onboardingCompleted") {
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

    /// Starts at `step`, or without one where a previous run left off.
    func showOnboarding(at step: Int? = nil) {
        if let existing = onboardingWindow, existing.isVisible {
            // A capture just failed: an existing window sitting on the
            // welcome step would show marketing instead of the fix.
            if let step { onboardingModel?.step = step }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // Resume where a previous run left off: granting Screen Recording
        // forces a relaunch mid-onboarding, and starting over at the welcome
        // step reads as lost progress.
        let savedStep = min(max(UserDefaults.captura.integer(forKey: OnboardingModel.stepKey), 0), 2)
        let model = OnboardingModel(step: step ?? savedStep)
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
        ) { [weak self, weak model] _ in
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
            if model?.step == 2 {
                UserDefaults.captura.set(true, forKey: "onboardingCompleted")
                UserDefaults.captura.removeObject(forKey: OnboardingModel.stepKey)
            }
            self?.letGo(\.onboardingWindow)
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

    /// A closed window is not shown again, the next one is new. Kept, it would
    /// hold its pictures for as long as Captura runs.
    private func letGo(_ path: ReferenceWritableKeyPath<AppState, NSWindow?>) {
        // Not while it is closing: it still works on itself.
        DispatchQueue.main.async { [weak self] in
            guard let self, self[keyPath: path]?.isVisible == false else { return }
            self[keyPath: path] = nil
            SpareMemory.giveBackSoon()
        }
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
        var closeObserver: NSObjectProtocol?
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            closeObserver.map(NotificationCenter.default.removeObserver)
            self?.letGo(\.preferencesWindow)
        }
    }

    // MARK: - Captures

    /// All capture entry points funnel through here: no Screen Recording
    /// permission means no silent failures, send the user to onboarding.
    /// The system dialog is only ever requested once per launch; the
    /// onboarding window owns the rest of the flow (including relaunch).
    private func requireScreenAccess(_ action: @escaping () -> Void) {
        if ScreenPermissions.hasAccess {
            // The last screenshot is in Recents; its card must not be in the way.
            CaptureCard.close()
            action()
            return
        }
        ScreenPermissions.request()
        showOnboarding(at: OnboardingModel.permission)
    }

    private func withDelay(_ take: @escaping () -> Void) {
        let action = { [weak self] in
            self?.request?.isTaking = true
            take()
        }
        if captureDelay > 0 {
            CountdownHUD.start(seconds: captureDelay, onFire: action)
        } else {
            action()
        }
    }

    /// A capture UI is already on screen (selection, picker, scroll session,
    /// or timer countdown). Starting another would orphan the first overlay
    /// stack with no dismissal path, so every entry point checks this first.
    var captureUIBusy: Bool {
        captureService.isSelectionActive
            || ColorPickerOverlay.isActive
            || ScrollCaptureController.active != nil
            || CountdownHUD.isRunning
            || RecordingController.isPreparing
    }

    /// A capture failed AFTER a region/window was chosen, a real error, not
    /// a cancel. If the permission is the reason, route to the permission step
    /// (grant, or relaunch when a fresh grant hasn't applied yet); otherwise
    /// it was a transient failure and that page would only mislead.
    func captureFailed(_ error: Error?, _ message: String = "The picture could not be taken. Please try again") {
        request?.answer = .problem(.failed)
        Task {
            if await ScreenPermissions.isReason(for: error) {
                showOnboarding(at: OnboardingModel.permission)
            } else {
                // Without an error, what was chosen is not there any more.
                HUD.show(icon: "exclamationmark.triangle", error == nil ? "That is not on the screen any more" : message, duration: 3)
            }
        }
    }

    /// The desktop or the displays changed while choosing. The same question
    /// again, on what is there now.
    private func chooseAgain(displaysChanged: Bool) {
        guard captureService.isSelectionActive, let mode = CaptureModePicker.selectedMode else { return }
        captureService.dismissSelectionUI(keepsStill: false)
        // The bar may have to move to another display.
        let shortcut = CaptureModePicker.shortcut
        if displaysChanged { CaptureModePicker.hide() }
        CaptureModePicker.shortcut = shortcut
        start(mode)
    }

    /// The newest picture, in the editor, with its marks still editable.
    func editLastCapture() {
        guard !captureUIBusy else { return }
        guard let item = historyService.items.first(where: { !$0.isRecording }) else {
            HUD.show(icon: "photo", "No screenshot yet")
            return
        }
        CaptureCard.close()
        openFromHistory(item)
    }

    /// Every successful capture lands here: history, optional auto-save, then
    /// the card in the corner, or the editor for who prefers that.
    func handleCapture(_ capture: Capture) {
        let image = capture.image
        let item = historyService.record(capture)
        request?.answer = item.map(CaptureRequest.Answer.picture) ?? .problem(.failed)
        let isCopied = preferences.copyToClipboardAfterCapture && !preferences.openEditorAfterCapture
        // The same file for the clipboard, the folder and a drag: made once.
        let options = preferences.fileOptions, isSame = options == preferences.clipboardOptions
        let made = preferences.autoSaveToFolder || isCopied && isSame
            ? image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { EncodedPicture($0, pointSize: image.size, options: options) } : nil
        let saving = item.flatMap { item in preferences.autoSaveToFolder ? Task { await saveToFolder(item, made: made) } : nil }
        guard let item, !preferences.openEditorAfterCapture else {
            let controller = openEditor(with: image, documentURL: item.map(historyService.documentURL), shadowMargin: capture.shadowMargin)
            if let item { historyService.follow(controller, of: item) }
            return
        }
        let document = historyService.documentURL(for: item)
        if isCopied, isSame, let made {
            Clipboard.copy(made, of: document)
        } else if isCopied {
            Clipboard.copy(image, of: document, options: preferences.clipboardOptions)
        }
        let card = CaptureCard.show(
            image, isCopied: isCopied, isSaving: saving != nil, folder: preferences.saveDirectory.lastPathComponent,
            actions: .init(
                edit: { [weak self] in self?.openFromHistory(item) },
                copy: { [weak self] in self?.copy(item, made: made) },
                save: { [weak self] in await self?.saveToFolder(item, made: made) },
                prepare: { [weak self] in self?.historyService.prepareExport(item, made: made) },
                file: { [weak self] in self?.historyService.exportURL(for: item, made: made) },
                keepOnTop: { [weak self] in self?.keepOnTop(item, from: $0) },
                delete: { [weak self] in self?.historyService.delete(item) }
            )
        )
        card.item = item.id
        guard let saving else { return }
        Task {
            card.model.saved = await saving.value
            card.model.isSaving = false
        }
    }

    /// Writes the picture to the person's folder. Says so when that fails.
    func save(_ image: NSImage, name: String, isScreenshot: Bool = true) async -> URL? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let pointSize = image.size
        let options = preferences.fileOptions
        let directory = preferences.saveDirectory

        // Encoding a full-resolution capture is slow, keep it off the main thread.
        let data = await Task.detached(priority: .utility) { ImageEncoder.data(for: cgImage, pointSize: pointSize, options: options) }.value
        if let data, let url = await HistoryService.write(data, name, options.format, in: directory, isScreenshot: isScreenshot) { return url }
        HUD.show(icon: "exclamationmark.triangle", "Could not save to \(directory.lastPathComponent)", duration: 3)
        return nil
    }

    /// Global capture hotkeys: normally start a flow, but while a selection
    /// overlay is up they switch the live mode. The same shortcut again does
    /// not switch: it takes the whole screen, for a photo and a video, also
    /// when the other one was chosen in the bar meanwhile.
    func hotkeyCapture(_ mode: CaptureMode, _ shortcut: KeyPath<Preferences, HotkeyCombo?>) {
        if captureService.isSelectionActive {
            let selected = CaptureModePicker.selectedMode
            let isAgain = shortcut == CaptureModePicker.shortcut && (selected == .photo || selected == .video)
            if isAgain || selected == mode { return takeWholeScreen() }
            captureService.dismissSelectionUI()
        }
        if !captureUIBusy { CaptureModePicker.shortcut = shortcut }
        start(mode)
    }

    /// Without any more questions. The button for the whole screen leads to the
    /// options of a video.
    private func takeWholeScreen() {
        recordsAtOnce = true
        captureService.pickWholeScreen()
        recordsAtOnce = false
    }

    private var recordsAtOnce = false

    /// The shortcut to press again: the one that was used, else the usual one.
    private func again(_ usual: HotkeyCombo?, records: Bool = false) -> ShortcutAgain? {
        (CaptureModePicker.shortcut.flatMap { preferences[keyPath: $0] } ?? usual).map {
            ShortcutAgain(keys: $0.displayString, record: records ? { [weak self] in self?.takeWholeScreen() } : nil)
        }
    }

    /// Always the whole screen at once, also when a selection is up.
    func fullscreenHotkey() {
        if captureService.isSelectionActive {
            let frozen = captureService.frozenScreen
            captureService.dismissSelectionUI()
            CaptureModePicker.hide()
            // The screen stood still: the picture is the one people saw.
            // With a delay people want what is there after it.
            if let frozen, captureDelay == 0 { return take(frozen) }
        }
        startFullscreenCapture()
    }

    private func start(_ mode: CaptureMode) {
        switch mode {
        case .photo: startPhoto()
        case .video: startRecording()
        case .scroll: startScrollCapture()
        case .text: startOCRCapture()
        }
    }

    /// Shows the floating mode picker alongside the current selection UI.
    /// Selecting another mode tears the current selection down (without
    /// resolving it) and starts the chosen flow, whose own `showModePicker`
    /// call slides the thumb over, the panel itself never flickers.
    private func showModePicker(current: CaptureMode) {
        CaptureModePicker.show(selected: current, canRecord: RecordingController.active == nil, onSelect: { [weak self] mode in
            guard let self, mode != current else { return }
            captureService.dismissSelectionUI()
            start(mode)
        }, onDrag: { [weak self] phase, point, modifiers in
            // Pressing the bar and dragging out draws an area right away.
            if phase == .began { NSCursor.capture.set() }
            self?.captureService.driveSelectionDrag(phase, at: point, modifiers: modifiers)
        })
    }

    /// The shared end of every photo: remember the area for "repeat last",
    /// wait for the timer, capture, and hand off. No picture is a real failure
    /// here, the selection already happened.
    private func take(_ choice: CaptureChoice) {
        if case .region(let region) = choice.target { captureService.lastRegion = region }
        withDelay { [weak self] in
            Task { await self?.takeNow(choice) }
        }
    }

    private func takeNow(_ choice: CaptureChoice) async {
        if let capture = await captureService.capture(
            choice, roundedCorners: preferences.roundedAreaCorners, shadow: preferences.includeWindowShadow
        ) {
            handleCapture(capture)
        } else {
            captureFailed(captureService.lastError)
        }
    }

    /// Select first, then run any timer, then capture. A nil choice is a
    /// cancel.
    func startPhoto() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            // Who sets a delay wants a later moment, not this one.
            let again = again(preferences.areaHotkey ?? preferences.windowHotkey)
            captureService.selectPicture(freezes: captureDelay == 0, again: again) { [weak self] choice in
                CaptureModePicker.hide()
                guard let self, let choice else { return }
                take(choice)
            }
            showModePicker(current: .photo)
        }
    }

    func startFullscreenCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            self?.withDelay {
                // The screen under the pointer, now.
                let mouse = NSEvent.mouseLocation
                guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
                Task { await self?.takeNow(CaptureChoice(target: .screen(screen.displayID))) }
            }
        }
    }

    /// Instantly re-captures the last selected area, no selection UI.
    func repeatLastCapture() {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            guard let last = captureService.lastRegion else {
                HUD.show(icon: "rectangle.dashed", "There is no earlier area yet")
                return
            }
            switch SelectedRegion.today(last, on: NSScreen.screens.map { ($0.displayID, $0.frame, $0.backingScaleFactor) }) {
            case .region(let region):
                take(CaptureChoice(target: .region(region), source: ScreenWindow.app(over: region)))
            case .noDisplay:
                startPhoto()
                HUD.show(icon: "display", "That display is not connected", duration: 3)
            case .tooLarge:
                startPhoto()
                HUD.show(icon: "rectangle.dashed", "That area no longer fits", duration: 3)
            }
        }
    }

    /// Select an area, OCR it, and put the text straight on the clipboard.
    func startOCRCapture() { startOCRCapture(to: .general) }

    func startOCRCapture(to pasteboard: NSPasteboard) {
        guard !captureUIBusy else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            TextHelper.prepare()
            // The delay is for pictures: text is always what is there now.
            captureService.selectPicture(areaOnly: true, freezes: true, cursor: .textCapture) { [weak self] choice in
                CaptureModePicker.hide()
                guard let self, let choice else { return }
                request?.isTaking = true
                Task {
                    guard let image = await self.captureService.capture(choice)?.image else {
                        self.captureFailed(self.captureService.lastError)
                        return
                    }
                    switch await self.copyText(in: image, to: pasteboard) {
                    case .success(let text): self.request?.answer = .text(text)
                    case .failure(let problem): self.request?.answer = .problem(problem)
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
            ScrollCaptureController.start(captureService: captureService, onStopped: { [weak self] image in
                self?.historyService.record(Capture(image: image, source: ScrollCaptureController.source))
            }) { [weak self] image in
                guard let self, let image else { return }
                handleCapture(Capture(image: image, source: ScrollCaptureController.source))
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
            captureService.selectTarget(afterFlash: false, again: again(preferences.recordHotkey, records: true)) { [weak self] target in
                let shortcut = CaptureModePicker.shortcut
                CaptureModePicker.hide()
                guard let self, let target else { return }
                RecordingController.begin(
                    target: target, preferences: preferences, startsAtOnce: recordsAtOnce,
                    onChangeTarget: { [weak self] in
                        CaptureModePicker.shortcut = shortcut
                        self?.startRecording()
                    }
                ) { [weak self] url, zoom, endedByItself in
                    guard let self else { return }
                    // Nor from somebody who is choosing the next picture.
                    await recordingEnded(url, zoom, takesKeyboard: !endedByItself && !captureUIBusy)
                }
            }
            showModePicker(current: .video)
        }
    }

    func recordingEnded(_ url: URL, _ zoom: String?, takesKeyboard: Bool) async {
        let board = Clipboard.pasteboard, before = board.changeCount
        /// Not over something that was copied in the meantime.
        let copies = { [preferences] in preferences.copyAfterRecording && board.changeCount == before }
        await historyService.addRecording(url, zoom: zoom)
        if preferences.openEditorAfterRecording {
            if copies() { ZoomStore.shared.copy(url, zoom, to: board, showsWait: false) }
            openRecording(url, zoom: zoom, takesKeyboard: takesKeyboard)
        } else { await showCard(of: url, zoom, copies: copies) }
    }

    /// As after a screenshot: it waits in the corner. `isNew`: not only its file.
    private func showCard(of url: URL, _ zoom: String?, isNew: Bool = true, isCopying: Bool = false, copies: () -> Bool = { false }) async {
        // As the file will be, also while it is still being made.
        let store = ZoomStore.shared, entry = zoom.flatMap(store.entry), film = zoom.map { store.film($0, of: url) } ?? url
        let asset = AVURLAsset(url: film), generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        if let entry, !entry.wanted.isPlain, let plan = try? VideoPlan(entry, entry.wanted) { generator.videoComposition = try? await ZoomPreview.composition(for: asset, plan) }
        let length = (try? await asset.load(.duration).seconds) ?? 0, part = entry?.wanted.edits.cut ?? 0...length, seconds = part.upperBound - part.lowerBound
        guard let item = historyService.items.first(where: { $0.url == url }),
              let frame = try? await generator.image(at: CMTime(seconds: part.lowerBound + min(1, seconds / 2), preferredTimescale: 600)).image else {
            // Without a picture there is nothing to show in a corner.
            if copies() { store.copy(url, zoom, to: Clipboard.pasteboard) }
            if isNew { openRecording(url, zoom: zoom, takesKeyboard: false) }
            return
        }
        // It can be done by now, and the message was there.
        if isCopying, !(zoom.map(store.isWaitingForCopy) ?? false) { return }
        // It can get a new name in Finder while the card is there.
        let now = { [weak self] in self?.historyService.items.first { $0.url == url || zoom != nil && $0.zoom == zoom } ?? item }
        let card = CaptureCard.show(
            NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height)), isCopied: false, isSaving: false,
            folder: url.deletingLastPathComponent().lastPathComponent, video: .init(file: url, seconds: seconds),
            actions: .init(
                edit: { [weak self] in self?.openRecording(now().url, zoom: zoom) },
                copy: { store.copy(now().url, zoom, to: Clipboard.pasteboard) },
                save: { now().url },
                prepare: {},
                file: { store.handOut(now().url, zoom) },
                delete: { [weak self] in self?.historyService.delete(now()) }
            )
        )
        card.item = item.id
        var waits = isCopying
        if copies() {
            // The card says it, not a message.
            card.model.isCopying = true
            store.copy(url, zoom, to: Clipboard.pasteboard)
            waits = zoom.map(store.isWaitingForCopy) ?? false
            card.model.isCopying = waits
        }
        guard let zoom else { return }
        waits ? card.waitForCopy(zoom) : card.follow(zoom)
    }

    func toggleRecording() {
        RecordingController.active == nil ? startRecording() : RecordingController.shortcutPressed()
    }

    private func recordHotkey() {
        RecordingController.active == nil ? hotkeyCapture(.video, \.recordHotkey) : RecordingController.shortcutPressed()
    }

    func openRecording(_ url: URL, zoom: String? = nil, takesKeyboard: Bool = true) {
        // Not in two places at once.
        if CaptureCard.current?.model.video?.file == url { CaptureCard.close() }
        RecordingWindowController.show(url, zoom: zoom, preferences: preferences, takesKeyboard: takesKeyboard, onLeave: { [weak self] left, zoom in
            // Closed, and the changes are not in the file yet: the corner says when.
            Task { await self?.showCard(of: left, zoom, isNew: false) }
        }) { [weak self] changed, zoom in
            Task { await self?.historyService.refreshRecording(changed, zoom: zoom) }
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
            // The color people point at, also on a file that pictures leave out.
            ColorPickerOverlay.start { self?.captureFailed($0) }
        }
    }

    @discardableResult
    func openEditor(with image: NSImage, documentURL: URL? = nil, shadowMargin: CGFloat = 0, isNewCapture: Bool = true) -> EditorWindowController {
        let controller = EditorWindowController(
            image: image, ocrService: ocrService, preferences: preferences,
            documentURL: documentURL, shadowMargin: shadowMargin, copiesOnOpen: isNewCapture
        )
        controller.showWindow(nil)
        return controller
    }

    /// The task ends when the editor is there.
    @discardableResult
    func openFromHistory(_ item: HistoryItem) -> Task<Void, Never>? {
        if item.isRecording {
            guard FileManager.default.fileExists(atPath: item.url.path) else {
                HUD.show(icon: "exclamationmark.triangle", "The video was moved or deleted")
                Task { await historyService.refreshRecording(item.url) }
                return nil
            }
            openRecording(item.url, zoom: item.zoom)
            return nil
        }
        // Its card would go on showing the picture without the new edits.
        if CaptureCard.current?.item == item.id { CaptureCard.close() }
        let document = historyService.documentURL(for: item)
        // One editor per capture: two would overwrite each other's edits.
        if EditorWindowController.focus(documentURL: document) { return nil }
        if EditorWindowController.isStoring(documentURL: document) {
            return Task {
                await EditorWindowController.stored(documentURL: document)
                await openFromHistory(item)?.value
            }
        }
        guard let image = historyService.image(for: item) else {
            HUD.show(icon: "exclamationmark.triangle", "The picture is missing")
            return nil
        }
        return Task {
            let image = await image.unpacked()
            // Somebody chooses the next picture already: an editor would take
            // the keyboard away.
            while captureUIBusy { try? await Task.sleep(for: .milliseconds(100)) }
            // Opened twice, or thrown away meanwhile.
            guard !EditorWindowController.focus(documentURL: document), historyService.items.contains(where: { $0.id == item.id }) else { return }
            let controller = openEditor(with: image, documentURL: document, shadowMargin: historyService.shadowMargin(of: item), isNewCapture: false)
            controller.isScreenshot = item.isScreenshot
            historyService.follow(controller, of: item)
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
        if let index = arguments.firstIndex(of: "--test-speed") {
            Task { await SpeedTests.run(self, only: arguments.dropFirst(index + 1).first); exit(0) }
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
            let url = TestRun.folder.appendingPathComponent("captura-persist-io.captura")
            try? FileManager.default.removeItem(at: url)
            let controller = EditorWindowController(image: Self.previewImage(), ocrService: ocrService, preferences: preferences, documentURL: url)
            controller.showWindow(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let ok = controller.runPersistIOTest()
                try? FileManager.default.removeItem(at: url)
                exit(ok ? 0 : 1)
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
            captureService.selectTarget(afterFlash: true) { _ in CaptureModePicker.hide() }
            showModePicker(current: .photo)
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
            showOnboarding(at: OnboardingModel.permission)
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
