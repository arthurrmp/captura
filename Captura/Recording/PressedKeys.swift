import AppKit
import Carbon

/// The shortcuts somebody presses during a recording, to show them in the video.
///
/// Only shortcuts, and keys that write nothing, such as Esc or an arrow. What
/// somebody types is never kept, not even for a moment: a letter alone is not a
/// shortcut, and in a password field macOS tells nobody about the keys.
enum PressedKeys {
    struct Press: Codable, Equatable, Sendable {
        /// Seconds in the film.
        var time: Double
        /// With spaces between them, such as "⇧ ⌘ S".
        var keys: String
    }

    /// Nil for what belongs to a text. `isTyping`: letters came just before, and then
    /// Return and the arrows belong to them too.
    static func name(_ code: Int, _ flags: NSEvent.ModifierFlags, isTyping: Bool) -> String? {
        let mods = flags.intersection([.command, .control, .option, .shift]), special = names[code]
        let isShortcut = !mods.isDisjoint(with: [.command, .control])
        if !isShortcut {
            // Option with a letter writes one too: on many keyboards an @.
            guard special != nil else { return nil }
            if silent.contains(code) == false, mods.subtracting(.shift).isEmpty { return nil }
            if isTyping, !always.contains(code) { return nil }
        }
        guard let key = special ?? KeyNames.printed(UInt32(code)) else { return nil }
        let signs: [(NSEvent.ModifierFlags, String)] = [(.control, "\u{2303}"), (.option, "\u{2325}"), (.shift, "\u{21E7}"), (.command, "\u{2318}")]
        return (signs.filter { mods.contains($0.0) }.map(\.1) + [key]).joined(separator: " ")
    }

    /// In words where the key has words on it: few people know the sign for Esc.
    private static let names: [Int: String] = {
        var names = [
            kVK_Escape: "Esc", kVK_Return: String(localized: "Return"), kVK_ANSI_KeypadEnter: String(localized: "Enter"), kVK_Tab: String(localized: "Tab"), kVK_Space: KeyNames.space, kVK_Delete: String(localized: "Delete key", defaultValue: "Delete"), kVK_ForwardDelete: "\u{2326}",
            kVK_LeftArrow: "\u{2190}", kVK_RightArrow: "\u{2192}", kVK_UpArrow: "\u{2191}", kVK_DownArrow: "\u{2193}",
            kVK_Home: String(localized: "Home"), kVK_End: String(localized: "End"), kVK_PageUp: String(localized: "Page Up"), kVK_PageDown: String(localized: "Page Down"),
        ]
        for (index, code) in functions.enumerated() { names[code] = "F\(index + 1)" }
        return names
    }()
    private static let functions = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    /// They write nothing, so they are shown alone too. Not Space and Delete.
    private static let silent = Set(functions + [
        kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
    ])
    /// Nobody needs them for a text.
    private static let always = Set(functions + [kVK_Escape])

    // MARK: - In the video

    /// What is shown for a while: one shortcut, or some that came quickly.
    struct Sign: Equatable, Sendable {
        var words: [String]
        /// Seconds of the video.
        var start: Double, end: Double
        /// Nothing directly before or after it: it comes and goes softly.
        var isFirst = true, isLast = true

        func share(at clock: Double) -> Double {
            guard clock >= start - 1e-6, clock < end - 1e-6 else { return 0 }
            let coming = isFirst ? (clock - start) / PressedKeys.coming : 1, going = isLast ? (end - clock) / PressedKeys.going : 1
            // Never nothing at the moment it comes.
            return max(0, min(1, coming + 0.4, going))
        }

        func isChanging(at clock: Double) -> Bool {
            let tiny = 2 * VideoPlan.Time.step
            return start - tiny < clock && clock < start + tiny + (isFirst ? PressedKeys.coming : 0) || end - tiny - (isLast ? PressedKeys.going : 0) < clock && clock < end + tiny
        }
    }

    /// How long one stays, and until when the next one stands beside it.
    static let stays = 1.8, together = 0.9
    private static let coming = 0.08, going = 0.25, most = 3

    /// `start` and `end` are in the time of the video: what was pressed before is cut off.
    static func signs(_ presses: [Press], _ time: VideoTime, from start: Double = 0, until end: Double) -> [Sign] {
        var signs: [Sign] = [], last = (keys: "", count: 0)
        for press in presses where !time.skips(press.time) {
            let now = time.clock(press.time)
            guard now >= start - 1e-6 else { continue }
            guard now < end else { break }
            guard var sign = signs.last, now < sign.end else {
                signs.append(Sign(words: [press.keys], start: now, end: min(end, now + stays)))
                last = (press.keys, 1)
                continue
            }
            let isSame = last.keys == press.keys
            last = (press.keys, isSame ? last.count + 1 : 1)
            var words = sign.words
            if isSame { words[words.count - 1] = "\(press.keys) \u{00D7}\(last.count)" } else if now - sign.start < together { words = (words + [press.keys]).suffix(most) } else { words = [press.keys] }
            (sign.end, sign.isLast) = (now, false)
            // Two at the same moment: only the second.
            if now - sign.start < VideoPlan.Time.step / 2 { signs.removeLast(); signs.append(Sign(words: words, start: sign.start, end: min(end, now + stays), isFirst: sign.isFirst)); continue }
            signs[signs.count - 1] = sign
            signs.append(Sign(words: words, start: now, end: min(end, now + stays), isFirst: false))
        }
        return signs
    }

    /// How high they are in a video of this size.
    static func height(in all: CGSize) -> Double { max(26, min(all.width, all.height) * 0.055) }

    /// In a video of this size, from the top left: below in the middle, and above when
    /// somebody's face is there.
    static func box(_ size: CGSize, in all: CGSize, face: CGRect?) -> CGRect {
        let air = min(all.width, all.height) * 0.05, low = CGRect(x: (all.width - size.width) / 2, y: all.height - air - size.height, width: size.width, height: size.height)
        guard let face, face.insetBy(dx: -air / 3, dy: -air / 3).intersects(low) else { return low }
        return CGRect(origin: CGPoint(x: low.minX, y: air), size: size)
    }

    /// White on dark, like every message of Captura.
    static func picture(_ words: [String], height: Double, _ space: CGColorSpace) -> CGImage? {
        let size = height * 0.5, gap = height * 0.18, side = height * 0.42
        let font = CTFontCreateUIFontForLanguage(.system, size, nil).map { CTFontCreateCopyWithSymbolicTraits($0, 0, nil, .traitBold, .traitBold) ?? $0 }
        guard let font else { return nil }
        let lines = words.map { word -> CTLine in
            let text = NSMutableAttributedString(string: word, attributes: [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
            // Between two signs only half a space.
            for (index, letter) in word.utf16.enumerated() where letter == 32 { text.addAttribute(.init(kCTKernAttributeName as String), value: -size * 0.08, range: NSRange(location: index, length: 1)) }
            return CTLineCreateWithAttributedString(text)
        }
        let widths = lines.map { max(height, CTLineGetTypographicBounds($0, nil, nil, nil) + 2 * side) }
        let all = widths.reduce(0, +) + gap * Double(words.count - 1), width = Int((all / 2).rounded(.up)) * 2, high = Int((height / 2).rounded(.up)) * 2
        guard width > 0, let context = CGContext(
            data: nil, width: width, height: high, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        var x = 0.0
        for (line, wide) in zip(lines, widths) {
            let box = CGRect(x: x, y: 0, width: wide, height: Double(high))
            context.setFillColor(CGColor(srgbRed: 0x17 / 255.0, green: 0x18 / 255.0, blue: 0x1B / 255.0, alpha: 0.86))
            context.addPath(CGPath(roundedRect: box, cornerWidth: box.height / 2, cornerHeight: box.height / 2, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: x + (wide - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2, y: (Double(high) - CTFontGetCapHeight(font)) / 2)
            CTLineDraw(line, context)
            x += wide + gap
        }
        return context.makeImage()
    }
}

/// Listens to shortcuts while a recording runs, when somebody asked for that. macOS
/// wants a permission for it, because it is about the keyboard.
@MainActor
final class KeyListener {
    private var monitors: [Any] = []
    private var typedAt = 0.0
    private let recorder: ScreenRecorder
    #if DEBUG
    /// Only for the one test that presses real keys.
    static var isForReal = false
    #endif

    private let isInVideo: () -> Bool

    /// `area`: what is recorded, on the screen.
    init(_ target: CaptureTarget, area: @escaping () -> NSRect?, recorder: ScreenRecorder) {
        self.recorder = recorder
        isInVideo = {
            guard let app = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return true }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            return Self.isInVideo(target, area(), app: Int(app), windows: Self.windows().map { ($0.id, $0.owner, NSRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)) })
        }
        let others = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in MainActor.assumeIsolated { self?.hear(event) } }
        let own = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.hear(event) }
            return event
        }
        monitors = [others, own].compactMap { $0 }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    /// Somebody can answer a message elsewhere while a window is filmed: what they press
    /// there is not in the video. `windows`: from the front to the back.
    nonisolated static func isInVideo(_ target: CaptureTarget, _ area: NSRect?, app: Int, windows: [(id: CGWindowID, owner: Int, frame: NSRect)]) -> Bool {
        if case .window(let id) = target { return windows.first { $0.id == id }.map { $0.owner == app } ?? false }
        // Its first window has the keyboard. Without one it is the desktop, or a menu bar.
        guard let area, let window = windows.first(where: { $0.owner == app }) else { return true }
        return window.frame.intersects(area)
    }

    private static func windows() -> [(id: CGWindowID, owner: Int, frame: CGRect)] {
        ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []).compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0, info[kCGWindowAlpha as String] as? Double != 0, let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let owner = info[kCGWindowOwnerPID as String] as? Int, let bounds = info[kCGWindowBounds as String], let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary) else { return nil }
            return (id, owner, frame)
        }
    }

    func hear(_ event: NSEvent) {
        guard !event.isARepeat, !IsSecureEventInputEnabled() else { return }
        let isTyping = event.timestamp - typedAt < 2
        guard let keys = PressedKeys.name(Int(event.keyCode), event.modifierFlags, isTyping: isTyping) else {
            // Only that something was typed, and not what.
            typedAt = event.timestamp
            return
        }
        guard isInVideo() else { return }
        recorder.notePress(keys, ago: max(0, ProcessInfo.processInfo.systemUptime - event.timestamp))
    }
}
