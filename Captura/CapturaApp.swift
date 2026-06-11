import SwiftUI
import Combine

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
    private var cancellables = Set<AnyCancellable>()

    init() {
        hotkeyService.onAreaCapture = { [weak self] in self?.startAreaCapture() }
        hotkeyService.onWindowCapture = { [weak self] in self?.startWindowCapture() }
        hotkeyService.onFullscreenCapture = { [weak self] in self?.startFullscreenCapture() }
        hotkeyService.onColorPicker = { [weak self] in self?.startColorPicker() }
        hotkeyService.register(preferences: preferences)

        // Re-register global hotkeys whenever any preference changes so edits
        // in the Preferences window take effect immediately.
        preferences.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                hotkeyService.register(preferences: preferences)
            }
            .store(in: &cancellables)

        if !UserDefaults.standard.bool(forKey: "onboardingCompleted") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.showOnboarding()
            }
        }

        if ProcessInfo.processInfo.arguments.contains("--preview-editor") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.openEditor(with: Self.previewImage())
            }
        }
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
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 380),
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
