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

    /// They can be a shortcut on their own. F13 is Print Screen on a Windows keyboard.
    static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19,
    ].map(UInt32.init)

    static func modifierParts(from modifiers: UInt32) -> [String] {
        var parts: [String] = []
        if modifiers & UInt32(controlKey) != 0 { parts.append("\u{2303}") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("\u{2325}") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("\u{21E7}") }
        if modifiers & UInt32(cmdKey) != 0 { parts.append("\u{2318}") }
        return parts
    }

    /// The one shortcut people need. The others are extra.
    static let areaDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey))
    /// What Captura had before: three shortcuts, like macOS.
    static let earlierArea = HotkeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: UInt32(cmdKey | shiftKey))
    static let earlierWindow = HotkeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: UInt32(cmdKey | shiftKey))
    static let earlierScreen = HotkeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey))
    static let colorPickerDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let ocrCaptureDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let repeatLastDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    /// Next to Apple's own shift-command-5. Not V: with these modifiers that
    /// is Paste and Match Style in most apps.
    static let recordDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let editLastDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(cmdKey | shiftKey | optionKey))
    static let scrollCaptureDefault = HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey | optionKey))
}

private func keyCodeToString(_ keyCode: UInt32) -> String {
    let symbols: [Int: String] = [
        kVK_Space: KeyNames.space, kVK_Return: "\u{21A9}", kVK_Tab: "\u{21E5}", kVK_Delete: "\u{232B}",
        kVK_ForwardDelete: "\u{2326}", kVK_Escape: "\u{238B}", kVK_Home: "\u{2196}", kVK_End: "\u{2198}",
        kVK_PageUp: "\u{21DE}", kVK_PageDown: "\u{21DF}",
        kVK_LeftArrow: "\u{2190}", kVK_RightArrow: "\u{2192}", kVK_UpArrow: "\u{2191}", kVK_DownArrow: "\u{2193}",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
    ]
    return symbols[Int(keyCode)] ?? KeyNames.printed(keyCode) ?? "?"
}

/// How a tool of the editor was used last.
struct ToolStyle: Codable, Equatable {
    /// sRGB red, green, blue, alpha. Nil for the blur tool means blurred; a
    /// color means a solid cover.
    var color: [Double]?
    var strokeWidth: Double?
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

    /// Opens the newest picture in the editor.
    @Published var editLastHotkey: HotkeyCombo? {
        didSet { save() }
    }

    /// Every assigned hotkey, for conflict checks against the system's own.
    var allHotkeys: [HotkeyCombo] {
        [areaHotkey, windowHotkey, fullscreenHotkey, scrollCaptureHotkey,
         repeatLastHotkey, ocrCaptureHotkey, colorPickerHotkey, recordHotkey, editLastHotkey].compactMap { $0 }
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
    /// New recordings start with the zoom on clicks.
    @Published var recordZoom: Bool {
        didSet { save() }
    }
    /// How close it goes in them.
    @Published var recordCloseness: Double {
        didSet { save() }
    }
    /// The editor opens after a recording, instead of the card.
    @Published var openEditorAfterRecording: Bool {
        didSet { save() }
    }
    /// Films the person too. Where they are in the video, and how large.
    @Published var recordCamera: Bool {
        didSet { save() }
    }
    /// `AVCaptureDevice.uniqueID`. Empty: the one macOS uses.
    @Published var cameraID: String {
        didSet { save() }
    }
    @Published var recordFacePlace: CGPoint {
        didSet { save() }
    }
    @Published var recordFaceSize: Double {
        didSet { save() }
    }
    /// Shows shortcuts in the video.
    @Published var recordKeys: Bool {
        didSet { save() }
    }
    @Published var recordCountdown: Bool {
        didSet { save() }
    }
    /// The file of a new recording goes to the clipboard.
    @Published var copyAfterRecording: Bool {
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
    /// The mouse pointer is in screenshots. For videos it is `recordCursor`.
    @Published var showsPointer: Bool {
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
    /// Leaves the files on the desktop out of pictures and videos.
    @Published var hidesDesktopFiles: Bool {
        didSet { save() }
    }
    static let recentsChoices: [(days: Int, title: String)] = [(1, String(localized: "A day")), (7, String(localized: "A week")), (30, String(localized: "A month")), (365, String(localized: "A year"))]
    /// How long Recents keeps a picture.
    @Published var recentsDays: Int {
        didSet { save() }
    }
    /// `AVCaptureDevice.uniqueID`, or empty for the one macOS uses.
    @Published var microphoneID: String {
        didSet { save() }
    }
    /// By `AnnotationTool.rawValue`.
    @Published var toolStyles: [String: ToolStyle] {
        didSet { save() }
    }
    @Published var backgroundPadding: Double {
        didSet { save() }
    }
    /// BCP-47 identifier or "auto" (primary system language). Choosing it
    /// counts from the next picture on, whatever was used last.
    @Published var translationTarget: String {
        didSet {
            translationLastTarget = ""
            save()
        }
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
        let defaults = UserDefaults.captura
        // Presence of the marker (not of any one hotkey's data) decides
        // whether stored values win: `saveHotkey` removes the key for a
        // cleared shortcut, so key-presence would resurrect defaults for all
        // four core hotkeys the moment the user clears the Area one.
        // The areaHotkey check keeps upgrades from pre-marker builds working.
        let hasExisting = defaults.bool(forKey: "hasCoreHotkeys") || defaults.data(forKey: "areaHotkey") != nil

        // Shortcuts are only stored once one was changed.
        let isKnown = hasExisting || ["onboardingCompleted", "exportCacheOptions", "lastCaptureRegion", "recordings"].contains { defaults.object(forKey: $0) != nil }

        if hasExisting {
            self.areaHotkey = Self.loadHotkey(defaults, key: "areaHotkey")
            self.windowHotkey = Self.loadHotkey(defaults, key: "windowHotkey")
            self.fullscreenHotkey = Self.loadHotkey(defaults, key: "fullscreenHotkey")
            self.colorPickerHotkey = Self.loadHotkey(defaults, key: "colorPickerHotkey")
        } else {
            // An update never changes the keys somebody knows: Settings offers it.
            self.areaHotkey = isKnown ? .earlierArea : .areaDefault
            self.windowHotkey = isKnown ? .earlierWindow : nil
            self.fullscreenHotkey = isKnown ? .earlierScreen : nil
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
        self.editLastHotkey = Self.loadHotkey(defaults, key: "editLastHotkey")
        self.hidesDesktopFiles = defaults.bool(forKey: "hidesDesktopFiles")
        // Who used Captura before this could be chosen may have pictures that
        // are months old: an update must not take them away.
        let days = defaults.integer(forKey: "recentsDays"), isChosen = Self.recentsChoices.contains { $0.days == days }
        self.recentsDays = isChosen ? days : isKnown ? 365 : 30
        self.microphoneID = defaults.string(forKey: "microphoneID") ?? ""
        self.toolStyles = defaults.data(forKey: "toolStyles").flatMap { try? JSONDecoder().decode([String: ToolStyle].self, from: $0) } ?? [:]
        self.backgroundPadding = defaults.object(forKey: "backgroundPadding") as? Double ?? 48
        self.compactFiles = defaults.object(forKey: "compactFiles") as? Bool ?? true
        self.standardResolution = defaults.bool(forKey: "standardResolution")
        self.recordQuality = RecordingQuality(rawValue: defaults.string(forKey: "recordQuality") ?? "") ?? .balanced
        self.recordFPS = defaults.integer(forKey: "recordFPS") == 60 ? 60 : 30
        self.recordMicrophone = defaults.bool(forKey: "recordMicrophone")
        self.recordSystemAudio = defaults.bool(forKey: "recordSystemAudio")
        self.recordCursor = defaults.object(forKey: "recordCursor") as? Bool ?? true
        self.recordClicks = defaults.object(forKey: "recordClicks") as? Bool ?? true
        self.recordZoom = defaults.bool(forKey: "recordZoom")
        self.recordCloseness = (defaults.object(forKey: "recordCloseness") as? Double).map { min(max($0, ZoomCamera.choices.lowerBound), ZoomCamera.choices.upperBound) } ?? ZoomCamera.usual
        self.openEditorAfterRecording = defaults.bool(forKey: "openEditorAfterRecording")
        self.recordCamera = defaults.bool(forKey: "recordCamera")
        self.cameraID = defaults.string(forKey: "cameraID") ?? ""
        func share(_ key: String) -> Double { min(max(defaults.object(forKey: key) as? Double ?? 1, 0), 1) }
        self.recordFacePlace = CGPoint(x: share("recordFaceX"), y: share("recordFaceY"))
        self.recordFaceSize = min(max(defaults.object(forKey: "recordFaceSize") as? Double ?? Face.usual, Face.sizes.lowerBound), Face.sizes.upperBound)
        self.recordKeys = defaults.bool(forKey: "recordKeys")
        self.recordCountdown = defaults.object(forKey: "recordCountdown") as? Bool ?? true
        self.copyAfterRecording = defaults.bool(forKey: "copyAfterRecording")

        if let path = defaults.string(forKey: "saveDirectory"),
           let url = URL(string: path) {
            self.saveDirectory = url
        } else {
            self.saveDirectory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
        }

        self.imageFormat = ImageFormat(rawValue: defaults.string(forKey: "imageFormat") ?? "") ?? .png
        self.includeWindowShadow = defaults.object(forKey: "includeWindowShadow") as? Bool ?? true
        self.showsPointer = defaults.bool(forKey: "showsPointer")
        self.roundedAreaCorners = defaults.object(forKey: "roundedAreaCorners") as? Bool ?? false
        self.copyToClipboardAfterCapture = defaults.object(forKey: "copyToClipboardAfterCapture") as? Bool ?? true
        self.autoSaveToFolder = defaults.object(forKey: "autoSaveToFolder") as? Bool ?? false
        self.openEditorAfterCapture = defaults.bool(forKey: "openEditorAfterCapture")
        self.showMenuBarIcon = defaults.object(forKey: "showMenuBarIcon") as? Bool ?? true
        self.translationTarget = defaults.string(forKey: "translationTarget") ?? "auto"
        self.translationLastSource = defaults.string(forKey: "translationLastSource") ?? "auto"
        self.translationLastTarget = defaults.string(forKey: "translationLastTarget") ?? ""
        self.launchAtLogin = SMAppService.mainApp.status == .enabled

        // New here, unless the person already uses these keys for something.
        if !defaults.bool(forKey: "hasEditLastHotkey"), !allHotkeys.contains(.editLastDefault) { editLastHotkey = .editLastDefault }
        // Decided once: the next start would take a new person for an old one.
        if !isChosen { defaults.set(recentsDays, forKey: "recentsDays") }
        if !hasExisting { saveCoreHotkeys(defaults) }
    }

    /// Whether one shortcut can take the place of the three from before.
    var canUseOneShortcut: Bool {
        areaHotkey == .earlierArea && action(with: .areaDefault, except: \.areaHotkey) == nil
    }

    /// Beside the main shortcut: a good choice, and only a choice.
    var mainShortcutAdvice: String {
        let advice = areaHotkey == .areaDefault ? String(localized: "Recommended.") : String(localized: "We recommend \(HotkeyCombo.areaDefault.displayString).")
        return areaHotkey == nil ? advice : advice + Locale.betweenSentences + String(localized: "Click the keys to change them.")
    }

    /// Only those that nobody changed: the rest is somebody's own choice.
    func useOneShortcut() {
        areaHotkey = .areaDefault
        if windowHotkey == .earlierWindow { windowHotkey = nil }
        if fullscreenHotkey == .earlierScreen { fullscreenHotkey = nil }
    }

    private func saveCoreHotkeys(_ defaults: UserDefaults) {
        Self.saveHotkey(defaults, key: "areaHotkey", combo: areaHotkey)
        Self.saveHotkey(defaults, key: "windowHotkey", combo: windowHotkey)
        Self.saveHotkey(defaults, key: "fullscreenHotkey", combo: fullscreenHotkey)
        Self.saveHotkey(defaults, key: "colorPickerHotkey", combo: colorPickerHotkey)
        defaults.set(true, forKey: "hasCoreHotkeys")
    }

    private var revertingLaunchAtLogin = false

    private func applyLaunchAtLogin() {
        guard !revertingLaunchAtLogin, !TestRun.isActive else { return }
        let service = SMAppService.mainApp
        if launchAtLogin { try? service.register() } else { try? service.unregister() }
        guard launchAtLogin != (service.status == .enabled) else { return }
        // Revert the toggle so the UI doesn't claim a state the system
        // rejected (the flag suppresses the didSet re-entry).
        revertingLaunchAtLogin = true
        launchAtLogin.toggle()
        revertingLaunchAtLogin = false
        guard service.status == .requiresApproval else { return }
        SMAppService.openSystemSettingsLoginItems()
        MainActor.assumeIsolated { HUD.show(icon: "switch.2", "macOS has this switched off. Turn on Captura in the list", duration: 6) }
    }

    private func save() {
        let defaults = UserDefaults.captura
        saveCoreHotkeys(defaults)
        Self.saveHotkey(defaults, key: "ocrCaptureHotkey", combo: ocrCaptureHotkey)
        Self.saveHotkey(defaults, key: "repeatLastHotkey", combo: repeatLastHotkey)
        Self.saveHotkey(defaults, key: "scrollCaptureHotkey", combo: scrollCaptureHotkey)
        Self.saveHotkey(defaults, key: "recordHotkey", combo: recordHotkey)
        defaults.set(true, forKey: "hasRecordHotkey")
        Self.saveHotkey(defaults, key: "editLastHotkey", combo: editLastHotkey)
        defaults.set(true, forKey: "hasEditLastHotkey")
        defaults.set(hidesDesktopFiles, forKey: "hidesDesktopFiles")
        defaults.set(recentsDays, forKey: "recentsDays")
        defaults.set(microphoneID, forKey: "microphoneID")
        defaults.set(try? JSONEncoder().encode(toolStyles), forKey: "toolStyles")
        defaults.set(backgroundPadding, forKey: "backgroundPadding")
        defaults.set(compactFiles, forKey: "compactFiles")
        defaults.set(standardResolution, forKey: "standardResolution")
        defaults.set(recordQuality.rawValue, forKey: "recordQuality")
        defaults.set(recordFPS, forKey: "recordFPS")
        defaults.set(recordMicrophone, forKey: "recordMicrophone")
        defaults.set(recordSystemAudio, forKey: "recordSystemAudio")
        defaults.set(recordCursor, forKey: "recordCursor")
        defaults.set(recordClicks, forKey: "recordClicks")
        defaults.set(recordZoom, forKey: "recordZoom")
        defaults.set(recordCloseness, forKey: "recordCloseness")
        defaults.set(openEditorAfterRecording, forKey: "openEditorAfterRecording")
        defaults.set(recordCamera, forKey: "recordCamera")
        defaults.set(cameraID, forKey: "cameraID")
        defaults.set(recordFacePlace.x, forKey: "recordFaceX")
        defaults.set(recordFacePlace.y, forKey: "recordFaceY")
        defaults.set(recordFaceSize, forKey: "recordFaceSize")
        defaults.set(recordKeys, forKey: "recordKeys")
        defaults.set(recordCountdown, forKey: "recordCountdown")
        defaults.set(copyAfterRecording, forKey: "copyAfterRecording")
        defaults.set(true, forKey: "hasNewToolHotkeys")
        defaults.set(saveDirectory.absoluteString, forKey: "saveDirectory")
        defaults.set(imageFormat.rawValue, forKey: "imageFormat")
        defaults.set(includeWindowShadow, forKey: "includeWindowShadow")
        defaults.set(showsPointer, forKey: "showsPointer")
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
