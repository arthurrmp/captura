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

/// Captura shows in the Dock only while it has a window, and gives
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

/// Without an Edit menu, ⌘V, ⌘C, ⌘A and ⌘Z do nothing where people type. Soon
/// after the start SwiftUI puts its own menu in the place of any other, and that
/// has none for an app that lives in the menu bar.
@MainActor
final class MainMenu {
    static let shared = MainMenu()
    private var changes: NSKeyValueObservation?

    func keepComplete() {
        // `NSApp` is there from the next moment on.
        DispatchQueue.main.async { [self] in
            complete()
            // Later: whoever changes the menu may not be done with it.
            changes = NSApp.observe(\.mainMenu) { _, _ in DispatchQueue.main.async { MainMenu.shared.complete() } }
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
                DispatchQueue.main.async { MainMenu.shared.complete() }
            }
        }
    }

    /// Adds what is not in the menu.
    private func complete() {
        let main = NSApp.mainMenu ?? NSMenu()
        func has(_ action: Selector) -> Bool { main.items.contains { $0.submenu?.items.contains { $0.action == action } == true } }
        func add(_ title: String, at place: Int, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
            menu.items = items
            item.submenu = menu
            main.insertItem(item, at: min(place, main.items.count))
        }
        if !has(#selector(NSApplication.terminate)) {
            add("Captura", at: 0, [
                NSMenuItem(title: String(localized: "About Captura"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""), .separator(),
                NSMenuItem(title: String(localized: "Quit Captura"), action: #selector(NSApplication.terminate), keyEquivalent: "q"),
            ])
        }
        if !has(#selector(NSText.paste)) {
            add(String(localized: "Edit menu", defaultValue: "Edit"), at: 1, [
                NSMenuItem(title: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z"),
                NSMenuItem(title: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z"), .separator(),
                NSMenuItem(title: String(localized: "Cut"), action: #selector(NSText.cut), keyEquivalent: "x"),
                NSMenuItem(title: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: String(localized: "Paste"), action: #selector(NSText.paste), keyEquivalent: "v"),
                NSMenuItem(title: String(localized: "Select All"), action: #selector(NSText.selectAll), keyEquivalent: "a"),
            ])
        }
        if !has(#selector(NSWindow.performClose)) {
            add(String(localized: "File menu", defaultValue: "File"), at: 1, [NSMenuItem(title: String(localized: "Close Window"), action: #selector(NSWindow.performClose), keyEquivalent: "w")])
        }
        if NSApp.mainMenu !== main { NSApp.mainMenu = main }
    }
}
