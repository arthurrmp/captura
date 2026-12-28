import AppKit
import ApplicationServices
import ScreenCaptureKit

enum ScreenPermissions {
    /// Non-prompting TCC check, safe to poll.
    static var hasAccess: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Shows the system permission dialog (at most once per launch, repeated
    /// requests just re-present the dialog and read as a bug).
    private static var requested = false
    static func request() {
        guard !requested else { return }
        requested = true
        CGRequestScreenCaptureAccess()
    }

    /// True when ScreenCaptureKit actually works. A fresh grant only applies
    /// after the app relaunches, so this can be false while `hasAccess` is
    /// true, that's the "relaunch needed" state.
    @MainActor
    static func verifyWorks() async -> Bool {
        guard hasAccess else { return false }
        return await works(within: 3) { _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
    }

    /// Without the right permission macOS sometimes never answers. No answer
    /// in time is a no.
    @MainActor
    static func works(within seconds: Double, _ check: @escaping () async throws -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            var isAnswered = false
            func answer(_ works: Bool) {
                guard !isAnswered else { return }
                isAnswered = true
                continuation.resume(returning: works)
            }
            Task { @MainActor in
                do { try await check(); answer(true) } catch { answer(false) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                answer(false)
            }
        }
    }

    /// Is the permission why a picture failed? macOS says so in its error, or
    /// the real check does. No error at all means that the window or the
    /// display was gone.
    @MainActor
    static func isReason(
        for error: Error?, hasAccess: Bool = hasAccess, works: () async -> Bool = verifyWorks
    ) async -> Bool {
        guard hasAccess else { return true }
        guard let error else { return false }
        if (error as? SCStreamError)?.code == .userDeclined { return true }
        return !(await works())
    }

    /// Accessibility lets Captura post scroll events for auto-scrolling
    /// captures. Applies live, no relaunch needed.
    static var accessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        if let url = URL(string: pane) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Jumps straight to the Screen Recording pane in System Settings.
    static func openSystemSettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        if let url = URL(string: pane) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Relaunches the app (needed for a Screen Recording grant to apply).
    /// Terminates only once the replacement instance actually launched,
    /// otherwise quitting here reads as a crash at the exact moment the user
    /// granted permission.
    @MainActor
    static func relaunch() {
        let url = Bundle.main.bundleURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            DispatchQueue.main.async {
                if app != nil, error == nil {
                    // Small delay so the new instance is on its feet before
                    // this one disappears.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        NSApp.terminate(nil)
                    }
                } else {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "Couldn't Relaunch Captura")
                    alert.informativeText = String(localized: "Please quit and reopen Captura manually so the permission takes effect.")
                    alert.runModal()
                }
            }
        }
    }
}
