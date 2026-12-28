import AppKit
import Carbon

/// The shortcuts of macOS itself, with the keys they really have on this Mac.
/// While one of them is on AND identical to a Captura shortcut (shift+cmd+3
/// for example), one press starts both; no app can preempt the system.
/// Captura says so, and offers to turn off the ones for screenshots, which
/// can be undone in System Settings > Keyboard > Keyboard Shortcuts.
enum SystemShortcuts {
    /// Set once the conflict fix has been offered (onboarding's shortcuts
    /// step or the launch alert), so the user is only ever asked once.
    static let offeredKey = "offeredSystemShortcutTakeover"

    struct Shortcut: Equatable {
        let id: Int
        let combo: HotkeyCombo
    }

    /// What System Settings lists under Screenshots: the screen as a file and
    /// copied, an area as a file and copied, the options, and from macOS 27
    /// Siri about an area and a window.
    private static let screenshots = [28, 29, 30, 31, 184, 261, 263]
    /// The rest of its list. macOS says that more are on (the old Dashboard,
    /// a Touch Bar this Mac does not have), but those do nothing. The ones
    /// that arrange windows with the globe key look the same as Control and
    /// an arrow, so they are not here.
    private static let others = [7...13, 15...15, 17...17, 19...19, 21...21, 23...23, 25...27, 32...37, 52...57, 59...61, 64...65, 79...82, 98...98,
                                 156...156, 159...160, 162...163, 175...175, 179...179, 190...190, 215...219, 222...233, 235...239, 256...258, 260...260].flatMap(Array.init)

    /// For test runs: a Mac with these, which are on.
    static var test: [Int: HotkeyCombo]?

    // MARK: - What macOS has

    /// macOS has no public way to ask for one of its shortcuts. When a later
    /// one has no answer, Captura just does not know about them.
    private static func call<T>(_ name: String, _: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
    }
    private static let isOn = call("CGSIsSymbolicHotKeyEnabled", (@convention(c) (Int32) -> Bool).self)
    private static let keys = call("CGSGetSymbolicHotKeyValue", (@convention(c) (Int32, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt64>) -> Int32).self)
    private static let turn = call("CGSSetSymbolicHotKeyEnabled", (@convention(c) (Int32, Bool) -> Int32).self)

    private static func on(_ ids: [Int]) -> [Shortcut] {
        if let test { return ids.compactMap { id in test[id].map { Shortcut(id: id, combo: $0) } } }
        return ids.compactMap { id in
            guard quieted.contains(id) || isOn?(Int32(id)) == true else { return nil }
            var letter = UInt16(0), key = UInt16(0), flags = UInt64(0)
            guard keys?(Int32(id), &letter, &key, &flags) == 0 else { return nil }
            return combo(key: key, flags: NSEvent.ModifierFlags(rawValue: UInt(flags))).map { Shortcut(id: id, combo: $0) }
        }
    }

    /// Nil for no keys, and for keys that need the globe key, which a Captura
    /// shortcut never does. Arrows and F keys always say they do.
    static func combo(key: UInt16, flags: NSEvent.ModifierFlags) -> HotkeyCombo? {
        let code = UInt32(key), own = HotkeyCombo.functionKeys + [
            kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
        ].map(UInt32.init)
        guard key != .max, !flags.contains(.function) || own.contains(code) else { return nil }
        return HotkeyCombo(keyCode: code, modifiers: flags.carbonFlags)
    }

    /// The macOS screenshot shortcuts that one of these Captura shortcuts also
    /// starts. Empty means no key fires two apps.
    static func conflicts(with hotkeys: [HotkeyCombo]) -> [Shortcut] {
        on(screenshots).filter { hotkeys.contains($0.combo) }
    }

    /// The Captura shortcuts that are also something else in macOS, like
    /// Spotlight. Only the person can decide about those.
    static func others(with hotkeys: [HotkeyCombo]) -> [HotkeyCombo] {
        let taken = on(others).map(\.combo)
        return hotkeys.filter(taken.contains)
    }

    // MARK: - Turning them off

    private static var quieted: [Int] = []
    /// macOS does nothing while the person holds these modifiers to choose a
    /// new shortcut; nil gives its own back. It would last until the next
    /// login, so quitting gives them back, too.
    static func quiet(_ modifiers: UInt32?) {
        for id in quieted { _ = turn?(Int32(id), true) }
        quieted = []
        guard let modifiers, test == nil else { return }
        quieted = on(screenshots + others).filter { $0.combo.modifiers == modifiers }.map(\.id)
        for id in quieted { _ = turn?(Int32(id), false) }
    }

    /// Disables exactly the given system shortcuts, like System Settings does;
    /// non-colliding built-ins stay untouched.
    static func turnOff(_ shortcuts: [Shortcut]) {
        guard !shortcuts.isEmpty else { return }
        guard !TestRun.isActive else { return shortcuts.forEach { test?[$0.id] = nil } }
        quieted.removeAll { id in shortcuts.contains { $0.id == id } }
        let domain = "com.apple.symbolichotkeys" as CFString, key = "AppleSymbolicHotKeys" as CFString
        CFPreferencesAppSynchronize(domain)
        var dict = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
        for shortcut in shortcuts {
            var entry = (dict[String(shortcut.id)] as? [String: Any]) ?? [:]
            entry["enabled"] = false
            dict[String(shortcut.id)] = entry
            // At once; the rest takes a moment.
            _ = turn?(Int32(shortcut.id), false)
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
        guard !conflicts.isEmpty, !UserDefaults.captura.bool(forKey: offeredKey) else { return }
        UserDefaults.captura.set(true, forKey: offeredKey)

        let combos = conflicts.map(\.combo.displayString).formatted(.list(type: .and).locale(.words))
        let alert = NSAlert()
        // The same words as in the settings.
        alert.messageText = String(localized: "macOS also uses \(combos) for screenshots")
        alert.informativeText = conflicts.count == 1
            ? String(localized: "One press starts both. Turn off the macOS one? You can turn it on again in System Settings, under Keyboard.")
            : String(localized: "One press starts both. Turn off the macOS ones? You can turn them on again in System Settings, under Keyboard.")
        alert.addButton(withTitle: String(localized: "Turn off"))
        alert.addButton(withTitle: String(localized: "Keep both"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            turnOff(conflicts)
            HUD.show(icon: "keyboard", "Only Captura answers to \(combos) now")
        }
    }
}
