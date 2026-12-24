import Carbon
import AppKit

final class HotkeyService {
    var onAreaCapture: (() -> Void)?
    var onWindowCapture: (() -> Void)?
    var onFullscreenCapture: (() -> Void)?
    var onColorPicker: (() -> Void)?
    var onOCRCapture: (() -> Void)?
    var onRepeatLast: (() -> Void)?
    var onScrollCapture: (() -> Void)?
    var onRecord: (() -> Void)?
    var onEditLast: (() -> Void)?

    private var hotkeyRefs: [EventHotKeyRef?] = []
    private static var shared: HotkeyService?
    private weak var preferences: Preferences?
    private var secondTry: DispatchWorkItem?

    /// While someone chooses new keys, the old ones must not start anything.
    static var isPaused = false {
        didSet {
            guard isPaused != oldValue, let shared, let preferences = shared.preferences else { return }
            isPaused ? shared.unregisterAll() : shared.register(preferences: preferences)
        }
    }

    /// Combos another app keeps for itself, reported once per change so the
    /// user isn't left with a shortcut that looks set but never fires.
    var onRegistrationFailures: (([String]) -> Void)?
    private var lastFailedCombos: [String] = []

    func register(preferences: Preferences, isSecondTry: Bool = false) {
        unregisterAll()
        secondTry?.cancel()
        HotkeyService.shared = self
        self.preferences = preferences
        guard !Self.isPaused else { return }

        let hotkeys: [(HotkeyCombo?, UInt32)] = [
            (preferences.areaHotkey, 1),
            (preferences.windowHotkey, 2),
            (preferences.fullscreenHotkey, 3),
            (preferences.colorPickerHotkey, 5),
            (preferences.ocrCaptureHotkey, 6),
            (preferences.repeatLastHotkey, 7),
            (preferences.scrollCaptureHotkey, 8),
            (preferences.recordHotkey, 9),
            (preferences.editLastHotkey, 10),
        ]

        Self.installHandler()

        var failed: [String] = []
        for (optionalCombo, id) in hotkeys {
            guard let combo = optionalCombo else { continue }
            // Alone, so one press never starts Captura and another app. When
            // another app was first with that, this one waits behind it.
            if let ref = Self.take(combo, id: id, alone: true) {
                hotkeyRefs.append(ref)
            } else {
                failed.append(combo.displayString)
                hotkeyRefs.append(Self.take(combo, id: id, alone: false))
                AppState.debugLog("hotkey \(combo.displayString) (id \(id)) belongs to another app")
            }
        }
        AppState.debugLog("hotkeys registered: \(hotkeyRefs.count)/\(hotkeys.compactMap(\.0).count)")
        if !failed.isEmpty, failed != lastFailedCombos, !isSecondTry {
            // Perhaps an older Captura that is just closing.
            let again = DispatchWorkItem { [weak self, weak preferences] in
                guard let self, let preferences else { return }
                register(preferences: preferences, isSecondTry: true)
            }
            secondTry = again
            return DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: again)
        }
        if failed != lastFailedCombos, !failed.isEmpty {
            onRegistrationFailures?(failed)
        }
        lastFailedCombos = failed
    }

    /// Nil when another app has these keys alone.
    fileprivate static func take(_ combo: HotkeyCombo, id: UInt32, alone: Bool) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers, EventHotKeyID(signature: OSType(0x43505452), id: id), // "CPTR"
            GetApplicationEventTarget(), OptionBits(alone ? kEventHotKeyExclusive : kEventHotKeyNoOptions), &ref
        )
        return status == noErr ? ref : nil
    }

    private func unregisterAll() {
        for ref in hotkeyRefs {
            if let ref {
                UnregisterEventHotKey(ref)
            }
        }
        hotkeyRefs.removeAll()
    }

    private static var handlerInstalled = false

    fileprivate static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotkeyID = EventHotKeyID()
            GetEventParameter(event,
                              EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID),
                              nil,
                              MemoryLayout<EventHotKeyID>.size,
                              nil,
                              &hotkeyID)

            DispatchQueue.main.async {
                AppState.debugLog("hotkey fired: id \(hotkeyID.id)")
                if hotkeyID.id == EscapeKey.id { return EscapeKey.pressed() }
                if let combo = KeyGrab.combo(hotkeyID.id) { return KeyGrab.pressed(combo) }
                guard let service = HotkeyService.shared else { return }
                switch hotkeyID.id {
                case 1: service.onAreaCapture?()
                case 2: service.onWindowCapture?()
                case 3: service.onFullscreenCapture?()
                case 5: service.onColorPicker?()
                case 6: service.onOCRCapture?()
                case 7: service.onRepeatLast?()
                case 8: service.onScrollCapture?()
                case 9: service.onRecord?()
                case 10: service.onEditLast?()
                default: break
                }
            }
            return noErr
        }, 1, &eventType, nil, nil)
    }

    deinit {
        unregisterAll()
    }
}

/// Escape for a moment, whatever app is in front, without any permission: for
/// a countdown or a scrolling capture, while the person uses another app.
/// Give it back at once: as long as it is taken, no other app gets Escape.
enum EscapeKey {
    fileprivate static let id: UInt32 = 100
    private static var ref: EventHotKeyRef?
    private static var action: (() -> Void)?

    static var isTaken: Bool { ref != nil }

    static func take(_ action: @escaping () -> Void) {
        release()
        HotkeyService.installHandler()
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape), 0, EventHotKeyID(signature: OSType(0x43505452), id: id), GetApplicationEventTarget(), 0, &ref
        )
        guard status == noErr else { ref = nil; return }
        self.action = action
    }

    static func release() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        action = nil
    }

    static func pressed() { action?() }
}

/// Every key for a moment, while someone chooses a new shortcut. Keys that
/// already start something never arrive in the window: macOS or the other app
/// gets them first. So this takes them, and keeps macOS quiet, but only while
/// the person holds the modifiers in Captura's own window.
enum KeyGrab {
    private static var refs: [EventHotKeyRef] = []
    private static var owner: ObjectIdentifier?
    private static var action: ((HotkeyCombo) -> Void)?
    private(set) static var held: UInt32?

    static func begin(_ view: AnyObject, _ action: @escaping (HotkeyCombo) -> Void) {
        owner = ObjectIdentifier(view)
        self.action = action
        HotkeyService.isPaused = true
        HotkeyService.installHandler()
        hold(NSEvent.modifierFlags.carbonFlags)
    }

    /// Test runs do not take the keys of the person at the Mac, unless they ask.
    static var isForReal = !TestRun.isActive

    /// The modifiers changed.
    static func hold(_ modifiers: UInt32) {
        guard modifiers != held else { return }
        release()
        // Never away from Captura: these are the keys of every app.
        guard action != nil, NSApp.isActive, isForReal else { return }
        held = modifiers
        let isShortcut = modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
        SystemShortcuts.quiet(modifiers)
        refs = (isShortcut ? keys : HotkeyCombo.functionKeys).compactMap {
            let combo = HotkeyCombo(keyCode: $0, modifiers: modifiers)
            return HotkeyService.take(combo, id: id(combo), alone: true) ?? HotkeyService.take(combo, id: id(combo), alone: false)
        }
    }

    /// The keys are chosen, or not. They stay taken until the person lets one go:
    /// the same press must not start the new shortcut.
    static func end(_ view: ObjectIdentifier) {
        guard owner == view else { return }
        owner = nil
        action = nil
        let start = Date()
        func letGo() {
            guard owner == nil else { return }
            if NSApp.isActive, let held, held != 0, NSEvent.modifierFlags.carbonFlags == held, Date().timeIntervalSince(start) < 3 {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { letGo() }
            }
            release()
            HotkeyService.isPaused = false
        }
        letGo()
    }

    private static func release() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
        if held != nil { SystemShortcuts.quiet(nil) }
        held = nil
    }

    fileprivate static func pressed(_ combo: HotkeyCombo) { action?(combo) }

    /// All but Escape (it cancels), the modifiers, and Tab, which changes the app.
    private static let keys: [UInt32] = (0..<127).filter { $0 != kVK_Escape && $0 != kVK_Tab && !(kVK_RightCommand...kVK_Function).contains($0) }.map(UInt32.init)

    private static let mark: UInt32 = 1 << 31
    private static func id(_ combo: HotkeyCombo) -> UInt32 { mark | combo.modifiers << 8 | combo.keyCode }
    fileprivate static func combo(_ id: UInt32) -> HotkeyCombo? {
        id & mark == 0 ? nil : HotkeyCombo(keyCode: id & 0xFF, modifiers: (id & ~mark) >> 8)
    }
}
