import AppKit
import Carbon
import ServiceManagement
import UniformTypeIdentifiers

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
    /// Next to Apple's own shift-command-5. Not V: with these modifiers that
    /// is Paste and Match Style in most apps.
    static let recordDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: UInt32(cmdKey | shiftKey | optionKey))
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
        UInt32(kVK_Space): "Space", UInt32(kVK_Return): "\u{21A9}",
        UInt32(kVK_Tab): "\u{21E5}", UInt32(kVK_Delete): "\u{232B}",
        UInt32(kVK_ForwardDelete): "\u{2326}", UInt32(kVK_Escape): "\u{238B}",
        UInt32(kVK_Home): "\u{2196}", UInt32(kVK_End): "\u{2198}",
        UInt32(kVK_PageUp): "\u{21DE}", UInt32(kVK_PageDown): "\u{21DF}",
        UInt32(kVK_LeftArrow): "\u{2190}", UInt32(kVK_RightArrow): "\u{2192}",
        UInt32(kVK_UpArrow): "\u{2191}", UInt32(kVK_DownArrow): "\u{2193}",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3",
        UInt32(kVK_F4): "F4", UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6",
        UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8", UInt32(kVK_F9): "F9",
        UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".",
        UInt32(kVK_ANSI_Slash): "/", UInt32(kVK_ANSI_Backslash): "\\",
        UInt32(kVK_ANSI_Grave): "`",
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

    @Published var recordHotkey: HotkeyCombo? {
        didSet { save() }
    }

    /// Every assigned hotkey, for conflict checks against the system's own.
    var allHotkeys: [HotkeyCombo] {
        [areaHotkey, windowHotkey, fullscreenHotkey, scrollCaptureHotkey,
         repeatLastHotkey, ocrCaptureHotkey, colorPickerHotkey, recordHotkey].compactMap { $0 }
    }

    @Published var saveDirectory: URL {
        didSet { save() }
    }
    @Published var imageFormat: ImageFormat {
        didSet { save() }
    }
    /// Smaller files that look the same (see `ImageEncoder`).
    @Published var compactFiles: Bool {
        didSet { save() }
    }
    /// One pixel per point instead of Retina density.
    @Published var standardResolution: Bool {
        didSet { save() }
    }
    @Published var recordQuality: RecordingQuality {
        didSet { save() }
    }
    @Published var recordFPS: Int {
        didSet { save() }
    }
    @Published var recordMicrophone: Bool {
        didSet { save() }
    }
    @Published var recordSystemAudio: Bool {
        didSet { save() }
    }
    @Published var recordCursor: Bool {
        didSet { save() }
    }
    @Published var recordClicks: Bool {
        didSet { save() }
    }
    @Published var recordCountdown: Bool {
        didSet { save() }
    }

    /// How files leave the app. The clipboard always gets a PNG: it is the
    /// one format every app can paste.
    var fileOptions: ImageEncoder.Options {
        .init(format: imageFormat, compact: compactFiles, standardResolution: standardResolution)
    }
    var clipboardOptions: ImageEncoder.Options {
        .init(format: .png, compact: compactFiles, standardResolution: standardResolution)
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
    /// Instead of the card in the corner.
    @Published var openEditorAfterCapture: Bool {
        didSet { save() }
    }
    @Published var showMenuBarIcon: Bool {
        didSet { save() }
    }
    /// BCP-47 identifier or "auto" (primary system language).
    @Published var translationTarget: String {
        didSet { save() }
    }
    /// Last pair picked in the editor's translate popover. Source is a BCP-47
    /// identifier or "auto" (detect); target is empty until first use.
    @Published var translationLastSource: String {
        didSet { save() }
    }
    @Published var translationLastTarget: String {
        didSet { save() }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            save()
            applyLaunchAtLogin()
        }
    }

    enum ImageFormat: String, CaseIterable {
        case png, jpg, heic

        var contentType: UTType {
            switch self {
            case .png: return .png
            case .jpg: return .jpeg
            case .heic: return .heic
            }
        }
    }

    init() {
        let defaults = UserDefaults.standard
        // Presence of the marker (not of any one hotkey's data) decides
        // whether stored values win: `saveHotkey` removes the key for a
        // cleared shortcut, so key-presence would resurrect defaults for all
        // four core hotkeys the moment the user clears the Area one.
        // The areaHotkey check keeps upgrades from pre-marker builds working.
        let hasExisting = defaults.bool(forKey: "hasCoreHotkeys") || defaults.data(forKey: "areaHotkey") != nil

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

        self.recordHotkey = defaults.bool(forKey: "hasRecordHotkey")
            ? Self.loadHotkey(defaults, key: "recordHotkey") : .recordDefault
        self.compactFiles = defaults.object(forKey: "compactFiles") as? Bool ?? true
        self.standardResolution = defaults.bool(forKey: "standardResolution")
        self.recordQuality = RecordingQuality(rawValue: defaults.string(forKey: "recordQuality") ?? "") ?? .balanced
        self.recordFPS = defaults.integer(forKey: "recordFPS") == 60 ? 60 : 30
        self.recordMicrophone = defaults.bool(forKey: "recordMicrophone")
        self.recordSystemAudio = defaults.bool(forKey: "recordSystemAudio")
        self.recordCursor = defaults.object(forKey: "recordCursor") as? Bool ?? true
        self.recordClicks = defaults.object(forKey: "recordClicks") as? Bool ?? true
        self.recordCountdown = defaults.object(forKey: "recordCountdown") as? Bool ?? true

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
        self.openEditorAfterCapture = defaults.bool(forKey: "openEditorAfterCapture")
        self.showMenuBarIcon = defaults.object(forKey: "showMenuBarIcon") as? Bool ?? true
        self.translationTarget = defaults.string(forKey: "translationTarget") ?? "auto"
        self.translationLastSource = defaults.string(forKey: "translationLastSource") ?? "auto"
        self.translationLastTarget = defaults.string(forKey: "translationLastTarget") ?? ""
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private var revertingLaunchAtLogin = false

    private func applyLaunchAtLogin() {
        guard !revertingLaunchAtLogin else { return }
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Revert the toggle so the UI doesn't claim a state the system
            // rejected (the flag suppresses the didSet re-entry).
            revertingLaunchAtLogin = true
            launchAtLogin = SMAppService.mainApp.status == .enabled
            revertingLaunchAtLogin = false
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
        Self.saveHotkey(defaults, key: "recordHotkey", combo: recordHotkey)
        defaults.set(true, forKey: "hasRecordHotkey")
        defaults.set(compactFiles, forKey: "compactFiles")
        defaults.set(standardResolution, forKey: "standardResolution")
        defaults.set(recordQuality.rawValue, forKey: "recordQuality")
        defaults.set(recordFPS, forKey: "recordFPS")
        defaults.set(recordMicrophone, forKey: "recordMicrophone")
        defaults.set(recordSystemAudio, forKey: "recordSystemAudio")
        defaults.set(recordCursor, forKey: "recordCursor")
        defaults.set(recordClicks, forKey: "recordClicks")
        defaults.set(recordCountdown, forKey: "recordCountdown")
        defaults.set(true, forKey: "hasCoreHotkeys")
        defaults.set(true, forKey: "hasNewToolHotkeys")
        defaults.set(saveDirectory.absoluteString, forKey: "saveDirectory")
        defaults.set(imageFormat.rawValue, forKey: "imageFormat")
        defaults.set(includeWindowShadow, forKey: "includeWindowShadow")
        defaults.set(roundedAreaCorners, forKey: "roundedAreaCorners")
        defaults.set(copyToClipboardAfterCapture, forKey: "copyToClipboardAfterCapture")
        defaults.set(autoSaveToFolder, forKey: "autoSaveToFolder")
        defaults.set(openEditorAfterCapture, forKey: "openEditorAfterCapture")
        defaults.set(showMenuBarIcon, forKey: "showMenuBarIcon")
        defaults.set(translationTarget, forKey: "translationTarget")
        defaults.set(translationLastSource, forKey: "translationLastSource")
        defaults.set(translationLastTarget, forKey: "translationLastTarget")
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
