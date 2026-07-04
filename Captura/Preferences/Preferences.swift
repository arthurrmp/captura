import AppKit
import Carbon
import ServiceManagement

struct HotkeyCombo: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    /// One entry per keycap: modifier symbols in canonical order, then the key.
    var displayParts: [String] {
        var parts = Self.modifierParts(from: modifiers)
        parts.append(keyCodeToString(keyCode))
        return parts
    }

    var displayString: String {
        displayParts.joined()
    }

    static func modifierParts(from modifiers: UInt32) -> [String] {
        var parts: [String] = []
        if modifiers & UInt32(controlKey) != 0 { parts.append("\u{2303}") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("\u{2325}") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("\u{21E7}") }
        if modifiers & UInt32(cmdKey) != 0 { parts.append("\u{2318}") }
        return parts
    }

    static let areaDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: UInt32(cmdKey | shiftKey))
    static let windowDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: UInt32(cmdKey | shiftKey))
    static let fullscreenDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey))
    static let colorPickerDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let ocrCaptureDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let repeatLastDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let scrollCaptureDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey | optionKey))
}

private func keyCodeToString(_ keyCode: UInt32) -> String {
    let mapping: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",
    ]
    return mapping[keyCode] ?? "?"
}

final class Preferences: ObservableObject {
    @Published var areaHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var windowHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var fullscreenHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var colorPickerHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var ocrCaptureHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var repeatLastHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var scrollCaptureHotkey: HotkeyCombo? {
        didSet { save() }
    }
    @Published var saveDirectory: URL {
        didSet { save() }
    }
    @Published var imageFormat: ImageFormat {
        didSet { save() }
    }
    @Published var includeWindowShadow: Bool {
        didSet { save() }
    }
    @Published var roundedAreaCorners: Bool {
        didSet { save() }
    }
    @Published var copyToClipboardAfterCapture: Bool {
        didSet { save() }
    }
    @Published var autoSaveToFolder: Bool {
        didSet { save() }
    }
    @Published var showMenuBarIcon: Bool {
        didSet { save() }
    }
    @Published var censorSensitiveCaptures: Bool {
        didSet { save() }
    }
    /// BCP-47 identifier or "auto" (primary system language).
    @Published var translationTarget: String {
        didSet { save() }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            save()
            applyLaunchAtLogin()
        }
    }

    enum ImageFormat: String, CaseIterable {
        case png, jpg
        var utType: String {
            switch self {
            case .png: return "public.png"
            case .jpg: return "public.jpeg"
            }
        }
    }

    init() {
        let defaults = UserDefaults.standard
        let hasExisting = defaults.data(forKey: "areaHotkey") != nil

        if hasExisting {
            self.areaHotkey = Self.loadHotkey(defaults, key: "areaHotkey")
            self.windowHotkey = Self.loadHotkey(defaults, key: "windowHotkey")
            self.fullscreenHotkey = Self.loadHotkey(defaults, key: "fullscreenHotkey")
            self.colorPickerHotkey = Self.loadHotkey(defaults, key: "colorPickerHotkey")
        } else {
            self.areaHotkey = .areaDefault
            self.windowHotkey = .windowDefault
            self.fullscreenHotkey = .fullscreenDefault
            self.colorPickerHotkey = .colorPickerDefault
        }

        // Newer shortcuts get defaults unless the user has explicitly set or
        // cleared them (tracked separately so upgrades pick them up).
        if defaults.bool(forKey: "hasNewToolHotkeys") {
            self.ocrCaptureHotkey = Self.loadHotkey(defaults, key: "ocrCaptureHotkey")
            self.repeatLastHotkey = Self.loadHotkey(defaults, key: "repeatLastHotkey")
            self.scrollCaptureHotkey = Self.loadHotkey(defaults, key: "scrollCaptureHotkey")
        } else {
            self.ocrCaptureHotkey = .ocrCaptureDefault
            self.repeatLastHotkey = .repeatLastDefault
            self.scrollCaptureHotkey = .scrollCaptureDefault
        }

        if let path = defaults.string(forKey: "saveDirectory"),
           let url = URL(string: path) {
            self.saveDirectory = url
        } else {
            self.saveDirectory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
        }

        self.imageFormat = ImageFormat(rawValue: defaults.string(forKey: "imageFormat") ?? "") ?? .png
        self.includeWindowShadow = defaults.object(forKey: "includeWindowShadow") as? Bool ?? true
        self.roundedAreaCorners = defaults.object(forKey: "roundedAreaCorners") as? Bool ?? false
        self.copyToClipboardAfterCapture = defaults.object(forKey: "copyToClipboardAfterCapture") as? Bool ?? true
        self.autoSaveToFolder = defaults.object(forKey: "autoSaveToFolder") as? Bool ?? false
        self.showMenuBarIcon = defaults.object(forKey: "showMenuBarIcon") as? Bool ?? true
        self.censorSensitiveCaptures = defaults.object(forKey: "censorSensitiveCaptures") as? Bool ?? true
        self.translationTarget = defaults.string(forKey: "translationTarget") ?? "auto"
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            print("Failed to update launch at login: \(error)")
        }
    }

    private func save() {
        let defaults = UserDefaults.standard
        Self.saveHotkey(defaults, key: "areaHotkey", combo: areaHotkey)
        Self.saveHotkey(defaults, key: "windowHotkey", combo: windowHotkey)
        Self.saveHotkey(defaults, key: "fullscreenHotkey", combo: fullscreenHotkey)
        Self.saveHotkey(defaults, key: "colorPickerHotkey", combo: colorPickerHotkey)
        Self.saveHotkey(defaults, key: "ocrCaptureHotkey", combo: ocrCaptureHotkey)
        Self.saveHotkey(defaults, key: "repeatLastHotkey", combo: repeatLastHotkey)
        Self.saveHotkey(defaults, key: "scrollCaptureHotkey", combo: scrollCaptureHotkey)
        defaults.set(true, forKey: "hasNewToolHotkeys")
        defaults.set(saveDirectory.absoluteString, forKey: "saveDirectory")
        defaults.set(imageFormat.rawValue, forKey: "imageFormat")
        defaults.set(includeWindowShadow, forKey: "includeWindowShadow")
        defaults.set(roundedAreaCorners, forKey: "roundedAreaCorners")
        defaults.set(copyToClipboardAfterCapture, forKey: "copyToClipboardAfterCapture")
        defaults.set(autoSaveToFolder, forKey: "autoSaveToFolder")
        defaults.set(showMenuBarIcon, forKey: "showMenuBarIcon")
        defaults.set(censorSensitiveCaptures, forKey: "censorSensitiveCaptures")
        defaults.set(translationTarget, forKey: "translationTarget")
        defaults.set(launchAtLogin, forKey: "launchAtLogin")
    }

    private static func loadHotkey(_ defaults: UserDefaults, key: String) -> HotkeyCombo? {
        guard let data = defaults.data(forKey: key),
              let dict = try? JSONDecoder().decode([String: UInt32].self, from: data) else { return nil }
        guard let keyCode = dict["keyCode"], let modifiers = dict["modifiers"] else { return nil }
        return HotkeyCombo(keyCode: keyCode, modifiers: modifiers)
    }

    private static func saveHotkey(_ defaults: UserDefaults, key: String, combo: HotkeyCombo?) {
        guard let combo else {
            defaults.removeObject(forKey: key)
            return
        }
        let dict: [String: UInt32] = ["keyCode": combo.keyCode, "modifiers": combo.modifiers]
        if let data = try? JSONEncoder().encode(dict) {
            defaults.set(data, forKey: key)
        }
    }
}
