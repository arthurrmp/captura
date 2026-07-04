import SwiftUI
import Combine
import ScreenCaptureKit
import SensitiveContentAnalysis

@main
struct CapturaApp: App {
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
    private var preferencesWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    init() {
        captureDelay = UserDefaults.standard.integer(forKey: "captureDelay")

        let arguments = ProcessInfo.processInfo.arguments

        // Dev flag: relive the onboarding (clears the completed marker).
        if arguments.contains("--reset-onboarding") {
            UserDefaults.standard.removeObject(forKey: "onboardingCompleted")
        }

        let isPreview = arguments.contains {
            $0.hasPrefix("--preview") || $0.hasPrefix("--test-") || $0.hasPrefix("--dump-") || $0 == "--capture-menubar"
        }

        hotkeyService.onAreaCapture = { [weak self] in self?.startAreaCapture() }
        hotkeyService.onWindowCapture = { [weak self] in self?.startWindowCapture() }
        hotkeyService.onFullscreenCapture = { [weak self] in self?.startFullscreenCapture() }
        hotkeyService.onColorPicker = { [weak self] in self?.startColorPicker() }
        hotkeyService.onOCRCapture = { [weak self] in self?.startOCRCapture() }
        hotkeyService.onRepeatLast = { [weak self] in self?.repeatLastCapture() }
        hotkeyService.onScrollCapture = { [weak self] in self?.startScrollCapture() }

        // Dev/preview instances must NOT register global hotkeys: they would
        // steal them from the installed app while tests run.
        if !isPreview {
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

        // Forensics for "the app closed itself" reports: clean exits leave no
        // crash log, but they do leave this line.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            AppState.debugLog("app terminating (clean exit)")
        }

        // The app has no visible menu bar (LSUIElement), but an installed main
        // menu still routes key equivalents, without it, ⌘C/⌘V/⌘A wouldn't
        // work in any text field.
        DispatchQueue.main.async { Self.installMainMenu() }

        if !isPreview, !UserDefaults.standard.bool(forKey: "onboardingCompleted") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.showOnboarding()
            }
        }

        if !isPreview {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                SystemShortcuts.offerTakeoverIfNeeded()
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

    /// Diagnostics are opt-in for normal runs (--verbose or CAPTURA_DEBUG=1)
    /// and automatic for dev hooks; stdout is block-buffered when piped, so
    /// logging goes to a file.
    nonisolated static let debugLoggingEnabled: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--verbose") { return true }
        if ProcessInfo.processInfo.environment["CAPTURA_DEBUG"] != nil { return true }
        return arguments.contains {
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
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Captura"
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OnboardingWindow(
            preferences: preferences,
            initialStep: startAtPermission ? 1 : 0
        ) {
            window.close()
        })
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window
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

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Captura Settings"
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView:
            PreferencesView()
                .environmentObject(self)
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

    /// A capture failed AFTER a region/window was chosen, a real error, not
    /// a cancel. Route to the permission step, which shows the right state
    /// (grant, or relaunch when a fresh grant hasn't applied yet).
    private func captureFailed() {
        showOnboarding(startAtPermission: true)
    }

    /// Every successful capture lands here: history, optional auto-save, editor.
    func handleCapture(_ image: NSImage) {
        historyService.record(image)
        if preferences.autoSaveToFolder {
            autoSave(image)
        }
        openEditor(with: image)
    }

    private func autoSave(_ image: NSImage) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let format = preferences.imageFormat
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = preferences.saveDirectory
            .appendingPathComponent("Captura-\(formatter.string(from: Date())).\(format.rawValue)")
        // Encoding a full-resolution capture is slow, keep it off the main thread.
        Task.detached(priority: .utility) {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            let data: Data? = switch format {
            case .png: rep.representation(using: .png, properties: [:])
            case .jpg: rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
            }
            try? data?.write(to: url)
        }
    }

    func startAreaCapture() {
        requireScreenAccess { [weak self] in
            guard let self else { return }
            // Select first, then run any timer, then capture, a nil region is
            // a cancel, but a nil image after selection is a real failure.
            captureService.selectRegion { [weak self] region in
                guard let self, let region else { return }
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
        }
    }

    func startWindowCapture() {
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectWindow { [weak self] windowID in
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
        }
    }

    func startFullscreenCapture() {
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
        requireScreenAccess { [weak self] in
            guard let self else { return }
            captureService.selectRegion(cursor: .textCapture) { [weak self] region in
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
        }
    }

    /// Capture an entire scrolling page: select a region, scroll, stitch.
    func startScrollCapture() {
        guard ScrollCaptureController.active == nil else { return }
        requireScreenAccess { [weak self] in
            guard let self else { return }
            ScrollCaptureController.start(captureService: captureService) { [weak self] image in
                guard let self, let image else { return }
                handleCapture(image)
            }
        }
    }

    func startColorPicker() {
        requireScreenAccess {
            ColorPickerOverlay.start()
        }
    }

    @discardableResult
    func openEditor(with image: NSImage) -> EditorWindowController {
        let controller = EditorWindowController(image: image, ocrService: ocrService, preferences: preferences)
        controller.showWindow(nil)
        return controller
    }

    func openFromHistory(_ item: HistoryItem) {
        guard let image = historyService.image(for: item) else {
            HUD.show(icon: "exclamationmark.triangle", "Capture file is missing")
            return
        }
        openEditor(with: image)
    }

    // MARK: - Preview hooks (UI verification without real captures)

    private func runPreviewHooks(arguments: [String]) {
        if arguments.contains("--test-stitch") {
            let ok = ScrollStitcherTests.run()
            exit(ok ? 0 : 1)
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
            captureService.selectRegion { _ in }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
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
    private static func translatePreviewImage() -> NSImage {
        let size = NSSize(width: 900, height: 640)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()

        let dark: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.15, alpha: 1),
        ]
        ("Bem-vindo ao Captura, a melhor ferramenta de captura" as NSString).draw(at: NSPoint(x: 60, y: 540), withAttributes: dark)
        ("de tela para o seu Mac. Rapida, bonita e privada." as NSString).draw(at: NSPoint(x: 60, y: 512), withAttributes: dark)

        ("Todas as traducoes acontecem no seu computador." as NSString).draw(at: NSPoint(x: 60, y: 420), withAttributes: dark)

        NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.32, alpha: 1).setFill()
        NSRect(x: 60, y: 160, width: 780, height: 180).fill()
        let light: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 22, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.95, alpha: 1),
        ]
        ("Nenhum dado sai da sua maquina." as NSString).draw(at: NSPoint(x: 90, y: 280), withAttributes: light)
        ("A privacidade vem em primeiro lugar." as NSString).draw(at: NSPoint(x: 90, y: 246), withAttributes: light)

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
