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

    /// Combos that failed to register (typically owned by another app),
    /// reported once per change so the user isn't left with a shortcut that
    /// looks set but never fires.
    var onRegistrationFailures: (([String]) -> Void)?
    private var lastFailedCombos: [String] = []

    func register(preferences: Preferences) {
        unregisterAll()
        HotkeyService.shared = self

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
            var ref: EventHotKeyRef?
            let hotkeyID = EventHotKeyID(signature: OSType(0x43505452), id: id) // "CPTR"
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.modifiers,
                hotkeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr {
                hotkeyRefs.append(ref)
            } else {
                failed.append(combo.displayString)
                AppState.debugLog("hotkey \(combo.displayString) (id \(id)) FAILED to register: \(status)")
            }
        }
        AppState.debugLog("hotkeys registered: \(hotkeyRefs.count)/\(hotkeys.compactMap(\.0).count)")
        if failed != lastFailedCombos, !failed.isEmpty {
            onRegistrationFailures?(failed)
        }
        lastFailedCombos = failed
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
