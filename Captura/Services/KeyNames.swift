import AppKit
import Carbon

/// What is printed on a key, on the keyboard the person really has. Shortcuts
/// are stored by position; a German or French keyboard has other letters
/// there than an American one.
enum KeyNames {
    static let space = String(localized: "Space")

    /// For showing: the letter of the current keyboard, or nil for keys that
    /// have a symbol instead.
    static func printed(_ keyCode: UInt32) -> String? {
        character(keyCode, layout(TISCopyCurrentKeyboardLayoutInputSource()))
            .flatMap { $0.isEmpty ? nil : $0.uppercased() }
    }

    /// For typing: the Latin letter a key stands for, also while a Russian,
    /// Greek or Japanese layout is active. Digits are digits, with or without
    /// Shift (a French keyboard needs Shift for them).
    static func latin(_ event: NSEvent) -> String {
        let code = UInt32(event.keyCode)
        if let digit = digits[Int(code)] { return digit }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if let scalar = typed.unicodeScalars.first, scalar.isASCII, scalar.value >= 32 { return typed }
        return character(code, layout(TISCopyCurrentASCIICapableKeyboardLayoutInputSource()))?.lowercased() ?? typed
    }

    private static let digits: [Int: String] = [
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Keypad0: "0", kVK_ANSI_Keypad1: "1", kVK_ANSI_Keypad2: "2", kVK_ANSI_Keypad3: "3", kVK_ANSI_Keypad4: "4",
        kVK_ANSI_Keypad5: "5", kVK_ANSI_Keypad6: "6", kVK_ANSI_Keypad7: "7", kVK_ANSI_Keypad8: "8", kVK_ANSI_Keypad9: "9",
    ]

    private static func layout(_ source: Unmanaged<TISInputSource>?) -> Data? {
        guard let source = source?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    }

    static func character(_ keyCode: UInt32, _ layout: Data?) -> String? {
        guard let layout else { return nil }
        return layout.withUnsafeBytes { bytes -> String? in
            guard let base = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var dead: UInt32 = 0, length = 0
            var text = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                base, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, text.count, &length, &text
            )
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: text, count: length).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        }
    }
}
