import SwiftUI

@main
struct CapturaApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            Image(systemName: "camera.viewfinder")
        }
        .menuBarExtraStyle(.window)

        Window("Welcome", id: "onboarding") {
            OnboardingWindow(preferences: appState.preferences) {
                appState.dismissOnboarding()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var preferences = Preferences()

    let captureService = CaptureService()
    let hotkeyService = HotkeyService()
    let ocrService = OCRService()

    private var onboardingWindow: NSWindow?
    private var preferencesWindow: NSWindow?

    init() {
        hotkeyService.onAreaCapture = { [weak self] in self?.startAreaCapture() }
        hotkeyService.onWindowCapture = { [weak self] in self?.startWindowCapture() }
        hotkeyService.onFullscreenCapture = { [weak self] in self?.startFullscreenCapture() }
        hotkeyService.onColorPicker = { [weak self] in self?.startColorPicker() }
        hotkeyService.register(preferences: preferences)

        if !UserDefaults.standard.bool(forKey: "onboardingCompleted") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.showOnboarding()
            }
        }
    }

    func showOnboarding() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Captura"
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OnboardingWindow(preferences: preferences) {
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
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Captura Preferences"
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

    func startAreaCapture() {
        captureService.startAreaSelection(roundedCorners: preferences.roundedAreaCorners) { [weak self] image in
            guard let self, let image else { return }
            self.openEditor(with: image)
        }
    }

    func startWindowCapture() {
        captureService.startWindowCapture(shadow: preferences.includeWindowShadow) { [weak self] image in
            guard let self, let image else { return }
            self.openEditor(with: image)
        }
    }

    func startFullscreenCapture() {
        captureService.captureFullscreen { [weak self] image in
            guard let self, let image else { return }
            self.openEditor(with: image)
        }
    }

    func startColorPicker() {
        ColorPickerOverlay.start()
    }

    func openEditor(with image: NSImage) {
        let controller = EditorWindowController(image: image, ocrService: ocrService, preferences: preferences)
        controller.showWindow(nil)
    }
}
