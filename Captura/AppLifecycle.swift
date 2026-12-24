import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Captura lives in the menu bar: closing a window never means quitting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting while recording saves the recording first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard RecordingController.active != nil else { return .terminateNow }
        Task { @MainActor in
            await RecordingController.finishBeforeQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Clipboard.settle() }
        AppState.debugLog("app terminating (clean exit)")
    }
}

/// Captura shows in the Dock only while it has a document window, and gives
/// the keyboard back to the app you came from when the last one closes, so
/// "copy, then paste" works without a click in between.
@MainActor
enum AppPresence {
    private static var windows: Set<ObjectIdentifier> = []
    /// Test runs quit in the middle of things, and the Dock then keeps their
    /// icon until it restarts: hundreds of them after a day of testing.
    static var staysOutOfDock = false
    private static weak var cameFrom: NSRunningApplication?

    static func opened(_ owner: AnyObject, takesKeyboard: Bool = true) {
        if windows.isEmpty {
            let front = NSWorkspace.shared.frontmostApplication
            cameFrom = front == .current ? nil : front
        }
        windows.insert(ObjectIdentifier(owner))
        guard !staysOutOfDock else { return } // nor take the keyboard from whoever works there
        NSApp.setActivationPolicy(.regular)
        if takesKeyboard { NSApp.activate(ignoringOtherApps: true) }
    }

    static func closed(_ owner: AnyObject) {
        windows.remove(ObjectIdentifier(owner))
        guard windows.isEmpty else { return }
        // Only when the user is still here: closing a window in the
        // background must not pull another app forward.
        if NSApp.isActive, let cameFrom, !cameFrom.isTerminated {
            NSApp.yieldActivation(to: cameFrom)
            cameFrom.activate(from: .current)
        }
        cameFrom = nil
        NSApp.setActivationPolicy(.accessory)
    }
}
