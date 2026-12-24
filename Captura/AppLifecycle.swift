import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Captura lives in the menu bar: closing a window never means quitting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { OpenedFiles.add(urls) }
    }

    /// Quitting loses nothing: open editors store their marks, a recording is
    /// saved, and pictures that are being written get a moment.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        EditorWindowController.closeAll()
        RecordingWindowController.closeAll()
        if waitsForVideo(sender) { return .terminateCancel }
        // The page so far goes to Recents, as with Escape.
        ScrollCaptureController.active?.cancel()
        if let history = AppState.current?.historyService, history.hasUnstored {
            RunningWrites.count += 1
            Task {
                await history.storeHeld()
                RunningWrites.count -= 1
            }
        }
        // The video is safe without its zoom, and Captura goes on with it at the
        // next start.
        if !ZoomStore.shared.jobs.isEmpty {
            RunningWrites.count += 1
            Task {
                await ZoomStore.shared.cancelAll()
                RunningWrites.count -= 1
            }
        }
        guard RecordingController.active != nil || ScrollCaptureController.active != nil || RunningWrites.count > 0 else { return .terminateNow }
        Task { @MainActor in await RecordingController.finishBeforeQuit() }
        var end: Date?
        // A timer, not a task: when the quit itself comes from a task, no other
        // task runs any more, and Captura would hang for ever.
        let timer = Timer(timeInterval: 0.03, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard RecordingController.active == nil else { return }
                // Not for ever: a network disk that is gone must not hold up
                // a shutdown.
                let last = end ?? Date().addingTimeInterval(5)
                end = last
                guard RunningWrites.count == 0 && ScrollCaptureController.active == nil || Date() > last else { return }
                timer.invalidate()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return .terminateLater
    }

    @MainActor private static var isOwnQuit = false
    /// The videos somebody already waited for. Quitting again means it.
    @MainActor private static var insisted: Set<String> = []

    /// A video whose covers are not in the file yet: quitting now would leave it in
    /// the folder with everything to see. So first the video, then the quit, by
    /// itself. Whoever quits a second time means it, and macOS is not held up.
    @MainActor
    private func waitsForVideo(_ app: NSApplication) -> Bool {
        let store = ZoomStore.shared, isOwn = Self.isOwnQuit
        Self.isOwnQuit = false
        let isEndOfDay = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        guard !isEndOfDay, !store.uncovered.isEmpty, isOwn || !store.uncovered.isSubset(of: Self.insisted) else { return false }
        Self.insisted = store.uncovered
        store.tryAllAgain()
        HUD.show(icon: "hourglass", "Saving the video, then Captura quits", duration: 600)
        Task {
            // The work rests while something is recorded.
            await RecordingController.finishBeforeQuit()
            while !store.uncovered.isSubset(of: store.failed) { try? await Task.sleep(for: .milliseconds(100)) }
            // It did not work, and a message says so: somebody has to see it.
            guard store.uncovered.isEmpty else { return }
            // Not from inside a task, nor from the main queue: see above.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    Self.isOwnQuit = true
                    app.terminate(nil)
                }
            }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Clipboard.settle() }
        SystemShortcuts.quiet(nil)
        AppState.debugLog("app terminating (clean exit)")
    }
}

/// Files that are being written right now. Quitting waits for them.
@MainActor
enum RunningWrites {
    static var count = 0

    static func finish() async {
        while count > 0 { try? await Task.sleep(for: .milliseconds(30)) }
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
