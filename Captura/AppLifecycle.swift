import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Captura lives in the menu bar: closing a window never means quitting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting loses nothing: open editors store their marks, a recording is
    /// saved, and pictures that are being written get a moment.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        EditorWindowController.closeAll()
        guard RecordingController.active != nil || RunningWrites.count > 0 else { return .terminateNow }
        Task { @MainActor in
            await RecordingController.finishBeforeQuit()
            await RunningWrites.finish()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Clipboard.settle() }
        AppState.debugLog("app terminating (clean exit)")
    }
}

/// Files that are being written right now. Quitting waits for them.
@MainActor
enum RunningWrites {
    static var count = 0

    /// Not for ever: a network disk that is gone must not hold up a shutdown.
    static func finish(within seconds: Double = 5) async {
        let end = Date().addingTimeInterval(seconds)
        while count > 0, Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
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

    static func opened(_ owner: AnyObject) {
        if windows.isEmpty {
            let front = NSWorkspace.shared.frontmostApplication
            cameFrom = front == .current ? nil : front
        }
        windows.insert(ObjectIdentifier(owner))
        // Somebody may be working while the tests run.
        guard !staysOutOfDock else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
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
