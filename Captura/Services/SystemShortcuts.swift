import AppKit
import Carbon

/// macOS's built-in screenshot shortcuts (the shift+cmd+3/4/5 family).
/// While one of them is enabled AND identical to a Captura hotkey (the
/// default fullscreen shortcut shift+cmd+3, for example), pressing it fires
/// both apps at once; no app can preempt the system. Captura surfaces exactly
/// those collisions and offers to turn off just the colliding built-ins,
/// reversible in System Settings > Keyboard > Keyboard Shortcuts > Screenshots.
enum SystemShortcuts {
    private static let domain = "com.apple.symbolichotkeys" as CFString
    private static let key = "AppleSymbolicHotKeys" as CFString
    /// Set once the conflict fix has been offered (onboarding's shortcuts
    /// step or the launch alert), so the user is only ever asked once.
    static let offeredKey = "offeredSystemShortcutTakeover"

    struct Conflict: Equatable {
        let id: Int
        let combo: HotkeyCombo
    }

    /// 28/29: screen to file/clipboard, 30/31: area to file/clipboard,
    /// 184: screenshot and recording options (shift+cmd+5).
    private static let systemCombos: [(id: Int, combo: HotkeyCombo)] = [
        (28, HotkeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey))),
        (29, HotkeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey | controlKey))),
        (30, HotkeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(cmdKey | shiftKey))),
        (31, HotkeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(cmdKey | shiftKey | controlKey))),
        (184, HotkeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: UInt32(cmdKey | shiftKey))),
    ]

    /// The still-enabled system shortcuts that exactly match one of the
    /// given Captura hotkeys. Empty means no key fires two apps.
    static func conflicts(with hotkeys: [HotkeyCombo]) -> [Conflict] {
        guard !hotkeys.isEmpty else { return [] }
        let dict = CFPreferencesCopyAppValue(key, domain) as? [String: Any]
        return systemCombos.compactMap { id, combo in
            guard hotkeys.contains(combo) else { return nil }
            // A missing entry is the macOS default: enabled.
            let enabled = ((dict?[String(id)] as? [String: Any])?["enabled"] as? Bool) ?? true
            return enabled ? Conflict(id: id, combo: combo) : nil
        }
    }

    /// Disables exactly the given system shortcuts and nudges the system to
    /// apply it; non-colliding built-ins stay untouched.
    static func turnOff(_ conflicts: [Conflict]) {
        guard !conflicts.isEmpty else { return }
        var dict = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
        for conflict in conflicts {
            var entry = (dict[String(conflict.id)] as? [String: Any]) ?? [:]
            entry["enabled"] = false
            dict[String(conflict.id)] = entry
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

    /// One-time launch alert for users who finished onboarding before the
    /// inline conflict fix existed; new users get it on onboarding's
    /// shortcuts step instead.
    @MainActor
    static func offerTakeoverIfNeeded(hotkeys: [HotkeyCombo]) {
        let conflicts = conflicts(with: hotkeys)
        guard !conflicts.isEmpty, !UserDefaults.standard.bool(forKey: offeredKey) else { return }
        UserDefaults.standard.set(true, forKey: offeredKey)

        let combos = conflicts.map(\.combo.displayString).joined(separator: " and ")
        let alert = NSAlert()
        alert.messageText = "Fix screenshot shortcut conflict?"
        alert.informativeText = conflicts.count == 1
            ? "\(combos) is a Captura shortcut, but macOS's built-in screenshot shortcut on the same keys is still on, so pressing it fires both. Turn the built-in one off? You can re-enable it anytime in System Settings > Keyboard > Keyboard Shortcuts > Screenshots."
            : "\(combos) are Captura shortcuts, but macOS's built-in screenshot shortcuts on the same keys are still on, so pressing them fires both. Turn the built-in ones off? You can re-enable them anytime in System Settings > Keyboard > Keyboard Shortcuts > Screenshots."
        alert.addButton(withTitle: "Turn Off")
        alert.addButton(withTitle: "Keep Both")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            turnOff(conflicts)
            HUD.show(icon: "keyboard", "Built-in shortcut\(conflicts.count == 1 ? "" : "s") turned off")
        }
    }
}
