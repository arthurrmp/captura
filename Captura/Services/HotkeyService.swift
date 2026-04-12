import Carbon
import AppKit

final class HotkeyService {
    var onAreaCapture: (() -> Void)?
    var onWindowCapture: (() -> Void)?
    var onFullscreenCapture: (() -> Void)?
    var onColorPicker: (() -> Void)?

    private var hotkeyRefs: [EventHotKeyRef?] = []
    private static var shared: HotkeyService?

    func register(preferences: Preferences) {
        unregisterAll()
        HotkeyService.shared = self

        let hotkeys: [(HotkeyCombo?, UInt32)] = [
            (preferences.areaHotkey, 1),
            (preferences.windowHotkey, 2),
            (preferences.fullscreenHotkey, 3),
            (preferences.colorPickerHotkey, 5),
        ]

        installHandler()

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
            }
        }
    }

    private func unregisterAll() {
        for ref in hotkeyRefs {
            if let ref {
                UnregisterEventHotKey(ref)
            }
        }
        hotkeyRefs.removeAll()
    }

    private var handlerInstalled = false

    private func installHandler() {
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

            guard let service = HotkeyService.shared else { return OSStatus(eventNotHandledErr) }

            DispatchQueue.main.async {
                switch hotkeyID.id {
                case 1: service.onAreaCapture?()
                case 2: service.onWindowCapture?()
                case 3: service.onFullscreenCapture?()
                case 5: service.onColorPicker?()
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
