import AppKit

/// macOS's built-in screenshot shortcuts (shift+cmd+3/4/5 family). While they
/// are enabled the system fires alongside Captura; no app can preempt them.
/// Captura offers to take them over by disabling them, the same approach
/// every screenshot app uses, and it is reversible in System Settings >
/// Keyboard > Keyboard Shortcuts > Screenshots.
enum SystemShortcuts {
    private static let domain = "com.apple.symbolichotkeys" as CFString
    private static let key = "AppleSymbolicHotKeys" as CFString
    /// 28/29: screen to file/clipboard, 30/31: area to file/clipboard,
    /// 184: screenshot and recording options (shift+cmd+5).
    private static let screenshotIDs = [28, 29, 30, 31, 184]

    /// True while any built-in screenshot shortcut still fires.
    static var anyEnabled: Bool {
        guard let dict = CFPreferencesCopyAppValue(key, domain) as? [String: Any] else {
            return true // never customized: everything is at its default, enabled
        }
        for id in screenshotIDs {
            guard let entry = dict[String(id)] as? [String: Any],
                  let enabled = entry["enabled"] as? Bool else {
                return true // missing entry means default, which is enabled
            }
            if enabled { return true }
        }
        return false
    }

    /// Disables the built-in shortcuts and nudges the system to apply it.
    static func takeOver() {
        var dict = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
        for id in screenshotIDs {
            var entry = (dict[String(id)] as? [String: Any]) ?? [:]
            entry["enabled"] = false
            dict[String(id)] = entry
        }
        CFPreferencesSetAppValue(key, dict as CFDictionary, domain)
        CFPreferencesAppSynchronize(domain)

        let task = Process()
        task.executableURL = URL(
            fileURLWithPath: "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"
        )
        task.arguments = ["-u"]
        try? task.run()
    }

    /// One-time offer on launch when the system shortcuts would collide.
    @MainActor
    static func offerTakeoverIfNeeded() {
        let offeredKey = "offeredSystemShortcutTakeover"
        guard anyEnabled, !UserDefaults.standard.bool(forKey: offeredKey) else { return }
        UserDefaults.standard.set(true, forKey: offeredKey)

        let alert = NSAlert()
        alert.messageText = "Take over screenshot shortcuts?"
        alert.informativeText = "macOS's built-in \u{21E7}\u{2318}3, \u{21E7}\u{2318}4 and \u{21E7}\u{2318}5 are still active and will fire alongside Captura. Let Captura own screenshots by turning them off? You can re-enable them anytime in System Settings > Keyboard > Keyboard Shortcuts > Screenshots."
        alert.addButton(withTitle: "Take Over")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            takeOver()
            HUD.show(icon: "keyboard", "Captura now owns the screenshot shortcuts")
        }
    }
}
