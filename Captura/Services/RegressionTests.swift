#if DEBUG
import Translation
import AppKit
import AVFoundation
import Carbon
import ScreenCaptureKit
import SwiftUI

/// Each check here is a bug that shipped once. `--test-regressions` needs no
/// permissions; `--test-recording` records the real screen for a few seconds.
@MainActor
enum RegressionTests {
    private static var failures = 0

    static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run(preferences: Preferences) async -> Bool {
        failures = 0
        // What is stuck can be seen.
        setvbuf(stdout, nil, _IOLBF, 0)
        // Each part can run by itself, and they can run side by side: see
        // scripts/test.sh, which asks for their names.
        let parts: [(name: String, work: () async -> Void)] = [
            ("reading", { await textRecognition() }),
            ("editor", {
                await editor(preferences)
                await covers(preferences)
                await editorEdges(preferences)
                backgrounds()
            }),
            ("ways-out", {
                secondDisplay()
                await waysOut(preferences)
                await copyOnClose(preferences)
                await together(preferences)
                await editsWithoutMarks(preferences)
            }),
            ("canvas", {
                await canvasSquares()
                blur()
            }),
            ("hiding", {
                await privateDetails(preferences)
                await hidingInSteps(preferences)
            }),
            ("lift", { await lifting(preferences) }),
            ("ai", { await AITests.run(.merging, preferences) }),
            ("ai-google", { await AITests.run(.google, preferences) }),
            ("ai-openai", { await AITests.run(.openAI, preferences) }),
            ("ai-between", { await AITests.run(.between, preferences) }),
            ("ai-marks", { await AITests.run(.marks, preferences) }),
            ("ai-tools", { await AITests.run(.tools, preferences) }),
            ("pencil", { await PencilTests.run(preferences) }),
            ("marks", {
                await marks(preferences)
                await joining(preferences)
            }),
            ("recordings", {
                gifWriter()
                await recordingFiles()
                await soundMix()
                failures += await RecordingTests.run()
                await recordingsAway()
            }),
            ("small", {
                colors()
                names()
                scrollRange()
                keys()
                await isolation(preferences)
                appNames()
                await permission()
            }),
            ("choosing", {
                areas()
                selecting()
                choosing()
                await frozenPicture()
            }),
            ("files", {
                encoder()
                clipboard()
                await recents(preferences)
                await lifetime(preferences)
            }),
            ("text-files", { await textAndFiles(preferences) }),
            ("search", { await SearchTests.run() }),
        ]
        let asked = CommandLine.arguments.last
        if asked == "parts" {
            print(parts.map(\.name).joined(separator: " "))
            return true
        }
        let isOne = parts.contains { $0.name == asked }
        for part in parts where !isOne || part.name == asked { await part.work() }
        print("regressions: \(failures) failed")
        return failures == 0
    }

    // MARK: - Small things

    private static func allText(in image: NSImage) async -> String {
        await OCRService().recognizeText(in: image).map(\.text).joined(separator: "\n")
    }

    private static func colors() {
        for hex in [0x4A90D9, 0x808080, 0x007AFF, 0x000000, 0xFFFFFF, 0xF03E2F] {
            let picture = canvas(4, 4) { context in
                context.setFillColor(Design.hex(hex).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
            let read = ColorPickerOverlay.color(in: picture, x: 2, y: 2)?.hexString ?? "none"
            check("the picked color is the color", read == String(format: "#%06X", hex), read)
        }
    }

    private static func scrollRange() {
        func starts(_ picture: ClosedRange<CGFloat>, _ content: ClosedRange<CGFloat>? = nil) -> ClosedRange<CGFloat> {
            ScrollRange.starts(picture: picture, content: content ?? picture, visible: 400, air: 20)
        }
        check("a picture that fits does not move", starts(200...300) == 50...50 && starts(200...560) == 180...180)
        check("a large one shows both edges", starts(200...1_000) == 180...620)
        check("a mark far outside can be reached", starts(200...300, 200...700) == 50...320)
        check("a mark beside it does not move the picture", starts(200...300, 150...300) == 50...50)
    }

    private static func names() {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let name = CaptureName.make("Safari", date: date)
        check("a name says the app and a plain date", name.hasPrefix("Safari 2026-12-") && !name.contains("/") && !name.contains(":"), name)
        check("no characters that break links", CaptureName.make("A/B: C#\u{200E}", date: date).hasPrefix("AB C 2026"))
        check("no app, no guess", CaptureName.make(nil, date: date).hasPrefix("Screenshot 2026") && CaptureName.make("///", date: date).hasPrefix("Screenshot 2026"))
        let taken = TestRun.folder.appendingPathComponent("a.png")
        FileManager.default.createFile(atPath: taken.path, contents: Data([1]))
        check("nothing is overwritten", CaptureName.unused("a", "png", in: TestRun.folder).lastPathComponent == "a 2.png")
    }

    /// Whatever keyboard is active while the tests run.
    private static func keys() {
        func latin(_ characters: String, _ code: Int) -> String {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
            ).map(KeyNames.latin) ?? ""
        }
        check("digits work without Shift on a French keyboard", latin("&", kVK_ANSI_1) == "1")
        check("letters work with a Russian keyboard", latin("\u{0444}", kVK_ANSI_A).unicodeScalars.allSatisfy { $0.isASCII } && !latin("\u{0444}", kVK_ANSI_A).isEmpty)
        check("the typed letter wins on Latin keyboards", latin("q", kVK_ANSI_A) == "q")
        check("Print Screen has a name", HotkeyCombo(keyCode: UInt32(kVK_F13), modifiers: 0).displayString == "F13")
        EscapeKey.take {}
        let taken = EscapeKey.isTaken
        EscapeKey.release()
        check("Escape is given back", taken && !EscapeKey.isTaken)

        // The shortcuts of macOS, with the keys a person gave them.
        func keys(_ code: Int, _ flags: NSEvent.ModifierFlags) -> String? { SystemShortcuts.combo(key: UInt16(code), flags: flags)?.displayString }
        check("no keys are no keys", keys(65535, []) == nil)
        check("arrows and F keys come with fn, letters only with the globe key",
              keys(kVK_RightArrow, [.control, .function]) == "\u{2303}\u{2192}" && keys(kVK_F11, .function) == "F11" && keys(kVK_ANSI_F, [.control, .function]) == nil)
        check("macOS tells its shortcuts", SystemShortcuts.others(with: [
            HotkeyCombo(keyCode: UInt32(kVK_ANSI_Slash), modifiers: UInt32(cmdKey | shiftKey)), HotkeyCombo(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(cmdKey)),
            HotkeyCombo(keyCode: UInt32(kVK_ANSI_Grave), modifiers: UInt32(cmdKey)), HotkeyCombo(keyCode: UInt32(kVK_F5), modifiers: UInt32(cmdKey)),
        ]).count > 0)
        check("keys that do nothing in macOS are free", SystemShortcuts.others(with: [
            HotkeyCombo(keyCode: UInt32(kVK_F12), modifiers: 0), HotkeyCombo(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(cmdKey | shiftKey)), .areaDefault, .recordDefault,
        ]).isEmpty)
        SystemShortcuts.test = [28: .earlierScreen, 31: .scrollCaptureDefault, 64: .areaDefault]
        let mine = [HotkeyCombo.areaDefault, .earlierWindow, .scrollCaptureDefault]
        check("changed keys of the macOS screenshots are found", SystemShortcuts.conflicts(with: mine).map(\.id) == [31] && SystemShortcuts.others(with: mine) == [.areaDefault])
        SystemShortcuts.turnOff(SystemShortcuts.conflicts(with: mine))
        check("only that one is turned off", SystemShortcuts.conflicts(with: mine).isEmpty && SystemShortcuts.test?.keys.sorted() == [28, 64])
        SystemShortcuts.test = nil
    }

    /// Tests share the app with the installed copy: they must not see or
    /// change its settings and pictures.
    private static func isolation(_ preferences: Preferences) async {
        let real = UserDefaults.standard.object(forKey: "backgroundPadding") as? Double
        preferences.backgroundPadding = 77
        check("tests keep their own settings", UserDefaults.captura.double(forKey: "backgroundPadding") == 77
            && UserDefaults.standard.object(forKey: "backgroundPadding") as? Double == real)
        preferences.backgroundPadding = 48
        let history = HistoryService()
        let item = history.record(Capture(image: SamplePicture.page, source: "Lake", shadowMargin: 40))
        let store = UserDefaults.captura
        func start(_ keys: [String], forgets: Bool = true) -> Int {
            if forgets { for key in ["recentsDays", "hasCoreHotkeys", "areaHotkey", "onboardingCompleted", "exportCacheOptions"] { store.removeObject(forKey: key) } }
            for key in keys { store.set(true, forKey: key) }
            return Preferences().recentsDays
        }
        check("an update keeps old pictures for a year", start(["hasCoreHotkeys"]) == 365 && start(["onboardingCompleted"]) == 365 && start(["exportCacheOptions"]) == 365)
        check("a new person starts with a month, and keeps it", start([]) == 30 && start(["onboardingCompleted"], forgets: false) == 30)
        func forget() { for key in ["hasCoreHotkeys", "areaHotkey", "windowHotkey", "fullscreenHotkey", "onboardingCompleted", "exportCacheOptions"] { store.removeObject(forKey: key) } }
        func three() -> [HotkeyCombo?] { let now = Preferences(); return [now.areaHotkey, now.windowHotkey, now.fullscreenHotkey] }
        forget()
        check("a new person has one shortcut", three() == [.areaDefault, nil, nil])
        store.set(true, forKey: "onboardingCompleted")
        check("and still after the welcome", three() == [.areaDefault, nil, nil])
        forget()
        store.set(true, forKey: "onboardingCompleted")
        check("an update keeps the three shortcuts", three() == [.earlierArea, .earlierWindow, .earlierScreen])
        let earlier = Preferences()
        earlier.fullscreenHotkey = .editLastDefault
        earlier.editLastHotkey = nil
        check("and offers the one", earlier.canUseOneShortcut)
        earlier.useOneShortcut()
        check("which leaves a person's own choice alone", three() == [.areaDefault, nil, .editLastDefault] && !earlier.canUseOneShortcut)
        earlier.areaHotkey = .earlierArea
        earlier.windowHotkey = .areaDefault
        check("no offer of keys that are taken", !earlier.canUseOneShortcut)
        forget()
        earlier.translationLastTarget = "fr"
        earlier.translationTarget = "pt-BR"
        check("a new default language counts at once", Preferences().translationLastTarget.isEmpty)
        earlier.translationTarget = "auto"
        forget()
        store.removeObject(forKey: "editLastHotkey")
        store.set(false, forKey: "hasEditLastHotkey")
        let own = Preferences()
        check("a new shortcut comes by itself", own.editLastHotkey == .editLastDefault)
        own.scrollCaptureHotkey = .editLastDefault
        store.set(false, forKey: "hasEditLastHotkey")
        store.removeObject(forKey: "editLastHotkey")
        check("but not over one of the person", Preferences().editLastHotkey == nil)
        store.removeObject(forKey: "scrollCaptureHotkey")
        store.set(false, forKey: "hasNewToolHotkeys")
        check("tests keep their own Recents", item?.url.path.hasPrefix(TestRun.folder.path) == true)
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: item?.url.path ?? "") { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(200))
        check("a window shot remembers its margin", item.map(history.shadowMargin) == 40)
        let twin = history.record(Capture(image: SamplePicture.page, source: "Lake", date: item?.date ?? Date()))
        check("two in one second are two", twin?.url != item?.url)
    }

    // MARK: - Choosing what to capture

    private static func areas() {
        let rules = AreaRules(bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), scale: 2)
        typealias Drag = (from: CGPoint, to: CGPoint, square: Bool, middle: Bool, area: CGRect)
        let drags: [Drag] = [
            (.init(x: 100.2, y: 100.3), .init(x: 200.4, y: 150.8), false, false, .init(x: 100, y: 100.5, width: 100.5, height: 50.5)),
            (.init(x: 200, y: 200), .init(x: 100, y: 50), false, false, .init(x: 100, y: 50, width: 100, height: 150)),
            // Off the screen.
            (.init(x: 900, y: 500), .init(x: 1400, y: 900), false, false, .init(x: 900, y: 500, width: 100, height: 100)),
            (.init(x: 50, y: 50), .init(x: -300, y: -10), false, false, .init(x: 0, y: 0, width: 50, height: 50)),
            // Shift, also at the edge, where the side gets shorter.
            (.init(x: 100, y: 100), .init(x: 160, y: 300), true, false, .init(x: 100, y: 100, width: 200, height: 200)),
            (.init(x: 900, y: 100), .init(x: 950, y: 500), true, false, .init(x: 900, y: 100, width: 100, height: 100)),
            (.init(x: 50, y: 300), .init(x: 10, y: 100), true, false, .init(x: 0, y: 250, width: 50, height: 50)),
            (.init(x: 1000, y: 100), .init(x: 1000, y: 180), true, false, .init(x: 920, y: 100, width: 80, height: 80)),
            // Option: the nearest edge is the limit.
            (.init(x: 100, y: 300), .init(x: 400, y: 350), false, true, .init(x: 0, y: 250, width: 200, height: 100)),
            (.init(x: 100, y: 300), .init(x: 400, y: 350), true, true, .init(x: 0, y: 200, width: 200, height: 200)),
            (.init(x: 500, y: 580), .init(x: 520, y: 300), true, true, .init(x: 480, y: 560, width: 40, height: 40)),
        ]
        for (index, drag) in drags.enumerated() {
            let area = rules.area(from: drag.from, to: drag.to, isSquare: drag.square, fromMiddle: drag.middle)
            check("area \(index + 1) is whole pixels on the screen", area == drag.area, "\(area)")
        }
        let plain = AreaRules(bounds: rules.bounds, scale: 1).area(from: .init(x: 10.4, y: 10.6), to: .init(x: 20.5, y: 30))
        check("no half points on a plain display", plain == CGRect(x: 10, y: 11, width: 11, height: 19), "\(plain)")
        check("an area that moves stays on the screen", rules.move(CGRect(x: 10, y: 10, width: 100, height: 100), by: CGSize(width: -50, height: 900)) == CGSize(width: -10, height: 490))
        check("the label is the true size", AreaRules.label(CGSize(width: 640, height: 480.5)) == "640 \u{00D7} 480.5")

        // A second display, left of the first and a little lower.
        let frame = NSRect(x: -1000, y: -200, width: 1000, height: 600)
        let region = SelectedRegion(localRect: NSRect(x: 900.3, y: -20, width: 300, height: 120), displayID: 7, frame: frame, scale: 2)
        check("the frame and the file are the same area", region.rect == CGRect(x: 900.5, y: 500, width: 99.5, height: 100)
            && region.cocoaRect == CGRect(x: -99.5, y: -200, width: 99.5, height: 100), "\(region)")

        check("the last area comes back in the same place", SelectedRegion.today(region, on: [(1, .zero, 2), (7, frame, 2)]) == .region(region))
        let moved = SelectedRegion.today(region, on: [(7, frame.offsetBy(dx: 3000, dy: 0), 2)])
        if case .region(let now) = moved { check("also when the display has moved", now.rect == region.rect && now.cocoaRect.minX == 2900.5) } else { check("also when the display has moved", false) }
        check("a display that is gone", SelectedRegion.today(region, on: [(1, frame, 2)]) == .noDisplay)
        check("an area that no longer fits", SelectedRegion.today(region, on: [(7, NSRect(x: 0, y: 0, width: 800, height: 500), 2)]) == .tooLarge)
    }

    private static func appNames() {
        func window(_ id: Int, _ app: String, _ frame: CGRect, pid: Int = 5, layer: Int = 0) -> [String: Any] {
            [kCGWindowNumber as String: CGWindowID(id), kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1.0,
             kCGWindowOwnerPID as String: pid_t(pid), kCGWindowBounds as String: frame.dictionaryRepresentation as NSDictionary, kCGWindowOwnerName as String: app]
        }
        let list = ScreenWindow.visible(in: [
            window(1, "Captura", CGRect(x: 0, y: 0, width: 2000, height: 1000), pid: 9),
            window(2, "Dock", CGRect(x: 0, y: 0, width: 2000, height: 1000), layer: 20),
            window(3, "Captura", CGRect(x: 0, y: 0, width: 300, height: 300), pid: 9),
            window(4, "Notes", CGRect(x: 400, y: 0, width: 300, height: 600)),
            window(5, "Safari", CGRect(x: 300, y: 0, width: 900, height: 800)),
        ], own: 9, documents: [3])
        check("the editor can be clicked, bars and overlays cannot", list.map(\.id) == [3, 4, 5], "\(list.map(\.id))")
        func app(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> String? {
            ScreenWindow.app(over: CGRect(x: x, y: y, width: width, height: height), in: list)
        }
        check("an area is named after the app in front", app(420, 100, 200, 200) == "Notes" && app(300, 0, 900, 800) == "Safari")
        check("no name without a clear answer", app(200, 0, 300, 100) == nil && app(1300, 100, 300, 300) == nil)
    }

    private static func permission() async {
        let declined = SCStreamError(.userDeclined), other = SCStreamError(.internalError)
        check("a refusal by macOS opens the permission page", await ScreenPermissions.isReason(for: declined, hasAccess: true) { true })
        check("so does a check that fails", await ScreenPermissions.isReason(for: other, hasAccess: true) { false })
        check("another error does not", !(await ScreenPermissions.isReason(for: other, hasAccess: true) { true }))
        check("a window that is gone does not", !(await ScreenPermissions.isReason(for: nil, hasAccess: true) { false }))
        let started = Date()
        let works = await ScreenPermissions.works(within: 0.2) { try await Task.sleep(for: .seconds(5)) }
        check("no answer in time is a no", !works && Date().timeIntervalSince(started) < 1)
    }

    /// The selection with made-up events, in a window that is never shown.
    private static func selecting() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scale = window.backingScaleFactor, pixel = 1 / scale
        var picked: [NSRect] = [], clicked: [Bool] = []
        var view = SelectionOverlayView(frame: .zero)
        func open() {
            view = SelectionOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
            view.clickableWindows = [.init(id: 1, rect: NSRect(x: 300, y: 300, width: 200, height: 200))]
            view.onSelection = { picked.append($0) }
            view.onWindow = { clicked.append($1) }
            view.onWholeScreen = {}
            view.magnify = { _, count, done in done(canvas(count, count) { $0.fill(CGRect(x: 0, y: 0, width: count, height: count)) }) }
            window.contentView = view
            picked = []
            clicked = []
        }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return }
            switch type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            case .leftMouseUp: view.mouseUp(with: event)
            default: view.mouseMoved(with: event)
            }
        }
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags = [], isDown: Bool = true) {
            NSEvent.keyEvent(
                with: isDown ? .keyDown : .keyUp, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(code)
            ).map { isDown ? view.keyDown(with: $0) : view.keyUp(with: $0) }
        }
        var loupe: LoupeView? { view.subviews.compactMap { $0 as? LoupeView }.first }

        open()
        mouse(.leftMouseDown, 100, 100)
        mouse(.leftMouseDragged, 200, 180)
        key(kVK_Space)
        mouse(.leftMouseDragged, 250, 280)
        key(kVK_Space)
        mouse(.leftMouseDragged, 260, 300)
        key(kVK_Space, isDown: false)
        mouse(.leftMouseDragged, 300, 320)
        mouse(.leftMouseUp, 300, 320)
        check("Space moves the area, then it grows on", picked == [NSRect(x: 160, y: 220, width: 140, height: 100)], "\(picked)")

        open()
        mouse(.leftMouseDown, 100, 100)
        mouse(.leftMouseDragged, 200, 200)
        key(kVK_Space)
        mouse(.leftMouseDragged, 50, 200)
        key(kVK_Space, isDown: false)
        mouse(.leftMouseUp, 50, 200)
        check("a moved area stops at the edge with its size", picked == [NSRect(x: 0, y: 100, width: 100, height: 100)], "\(picked)")

        open()
        mouse(.leftMouseDown, 200, 200, .option)
        mouse(.leftMouseDragged, 250, 230, .option)
        key(kVK_Space, .option)
        mouse(.leftMouseDragged, 260, 240, .option)
        key(kVK_Space, .option, isDown: false)
        mouse(.leftMouseDragged, 270, 240, .option)
        mouse(.leftMouseUp, 270, 240, .option)
        check("Space works together with Option", picked == [NSRect(x: 150, y: 180, width: 120, height: 60)], "\(picked)")

        open()
        mouse(.mouseMoved, 100, 100)
        check("no magnifier on its own", loupe == nil)
        key(kVK_RightArrow)
        key(kVK_UpArrow, .shift)
        check("an arrow key brings the magnifier", loupe != nil && loupe.map { !$0.frame.contains(NSPoint(x: 100, y: 100)) } == true)
        // The hand shakes a little on the button.
        mouse(.leftMouseDown, 101, 104)
        mouse(.leftMouseDragged, 300, 300)
        check("the magnifier leaves with the mouse", loupe == nil)
        key(kVK_LeftArrow)
        key(kVK_DownArrow, .shift)
        key(kVK_RightArrow, .shift)
        mouse(.leftMouseDragged, 303, 296)
        mouse(.leftMouseUp, 303, 296)
        let wanted = NSRect(x: 100 + pixel, y: 100 + 10 * pixel, width: 200 + 8 * pixel, height: 200 - 20 * pixel)
        check("arrow keys move by one pixel, or ten", picked == [wanted], "\(picked), wanted \(wanted)")

        open()
        mouse(.leftMouseDown, 400, 400, .option)
        mouse(.leftMouseUp, 401, 400, .option)
        let flipped = clicked
        open()
        mouse(.leftMouseDown, 400, 400)
        mouse(.leftMouseUp, 401, 400)
        check("Option while clicking a window is noticed", flipped == [true] && clicked == [false] && picked.isEmpty)
        for flags in [NSEvent.ModifierFlags.option, []] {
            open()
            mouse(.leftMouseDown, 400, 400, flags)
            mouse(.leftMouseDragged, 402, 402, flags)
            mouse(.leftMouseUp, 402, 402, flags)
            check("a shaking hand still clicks the window", clicked == [flags == .option] && picked.isEmpty, "\(clicked), \(picked)")
        }
        open()
        mouse(.leftMouseDown, 400, 400)
        mouse(.leftMouseDragged, 440, 440)
        mouse(.leftMouseDragged, 401, 400)
        mouse(.leftMouseUp, 401, 400)
        check("a drag that comes back picks nothing", clicked.isEmpty && picked.isEmpty)
        open()
        mouse(.leftMouseDown, 400, 400)
        for _ in 0..<6 { key(kVK_RightArrow); key(kVK_UpArrow) }
        mouse(.leftMouseUp, 400, 400)
        check("a tiny area drawn with the arrow keys counts", clicked.isEmpty && picked == [NSRect(x: 400, y: 400, width: 6 * pixel, height: 6 * pixel)], "\(picked)")

        // Shift and an arrow key: ten pixels, and the shape stays.
        func shift(_ isDown: Bool) {
            NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: isDown ? .shift : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_Shift)
            ).map(view.flagsChanged)
        }
        for letsGoFirst in [false, true] {
            open()
            mouse(.leftMouseDown, 100, 100)
            mouse(.leftMouseDragged, 400, 200)
            shift(true)
            // The hand on the button is never quite still.
            mouse(.leftMouseDragged, 401, 200, .shift)
            mouse(.leftMouseDragged, 400, 200, .shift)
            key(kVK_RightArrow, .shift)
            if letsGoFirst { shift(false) }
            mouse(.leftMouseUp, 400, 200, letsGoFirst ? [] : .shift)
            check("Shift with an arrow key keeps the shape", picked == [NSRect(x: 100, y: 100, width: 300 + 10 * pixel, height: 100)], "\(picked)")
        }
        open()
        mouse(.leftMouseDown, 100, 100, .shift)
        mouse(.leftMouseDragged, 300, 180, .shift)
        key(kVK_RightArrow, .shift)
        mouse(.leftMouseUp, 300, 180, .shift)
        check("a square stays a square", picked == [NSRect(x: 100, y: 100, width: 200 + 10 * pixel, height: 200 + 10 * pixel)], "\(picked)")
        open()
        mouse(.leftMouseDown, 100, 100)
        mouse(.leftMouseDragged, 400, 200)
        shift(true)
        mouse(.leftMouseUp, 400, 200, .shift)
        check("Shift alone still makes a square", picked == [NSRect(x: 100, y: 100, width: 300, height: 300)], "\(picked)")

        // The first moment of the flash.
        func flash(calm: Bool) -> (dark: Double, light: Double) {
            open()
            view.reducesMotion = calm
            mouse(.leftMouseDown, 100, 100)
            mouse(.leftMouseDragged, 300, 300)
            mouse(.leftMouseUp, 300, 300)
            // How much of a color there is at a place, and what is left of it.
            func depth(_ color: CGColor, _ x: CGFloat, _ layer: CALayer?) -> Double {
                guard let layer, !layer.isHidden else { return 0 }
                let start = (layer.animation(forKey: "opacity") as? CABasicAnimation)?.fromValue as? CGFloat
                let own = layer.backgroundColor == color && layer.frame.contains(NSPoint(x: x, y: 200)) ? Double(start ?? 0) + Double(layer.opacity) : 0
                return own + (layer.sublayers ?? []).reduce(0) { $0 + depth(color, x, $1) }
            }
            return (depth(.black, 50, view.layer), depth(.white, 200, view.layer))
        }
        let normal = flash(calm: false), calm = flash(calm: true)
        check("no white flash for who asked for less motion", normal == (0.3, 0.5) && calm == (0.3, 0), "\(normal), \(calm)")

        open()
        func help(_ again: ShortcutAgain?) -> String {
            view.showMessage(again)
            return view.accessibilityHelp() ?? ""
        }
        check("VoiceOver hears what to do", !help(nil).contains("Press the") && view.isAccessibilityElement() && view.accessibilityLabel() == "Choose what to capture")
        check("VoiceOver hears which keys take the whole screen", help(.init(keys: "\u{21E7}\u{2318}S")).contains("Press \u{21E7}\u{2318}S to take the whole screen"))
        check("and which keys record it", help(.init(keys: "\u{21E7}\u{2318}S") {}).contains("Press \u{21E7}\u{2318}S to record the whole screen"))
        window.close()
    }

    /// The picture is cut from the still, not from the screen of now.
    private static func frozenPicture() async {
        guard let screen = NSScreen.screens.first else { return }
        let scale = screen.backingScaleFactor, size = screen.frame.size
        let width = Int(size.width * scale), height = Int(size.height * scale)
        // Blue in the colors of the display, with a red piece at the top left.
        let still = canvas(width, height) { context in
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: Int(100 * scale), y: height - Int(150 * scale), width: Int(200 * scale), height: Int(100 * scale)))
        }
        FrozenScreens.testStill = still
        defer { FrozenScreens.testStill = nil }
        var frozen: FrozenScreens? = FrozenScreens(hidesDesktopFiles: false)
        for _ in 0..<50 where frozen?.stills.isEmpty == true { try? await Task.sleep(for: .milliseconds(10)) }
        let service = CaptureService()
        let region = SelectedRegion(localRect: NSRect(x: 100, y: size.height - 150, width: 200, height: 100), on: screen)
        let choice = CaptureChoice(target: .region(region), still: frozen?.stills[screen.displayID], source: "Lake")
        let capture = await service.capture(choice)
        let picture = capture?.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let red = picture.map { image in
            let data = pixels(image)
            return stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] == 255 && data[$0 + 1] == 0 && data[$0 + 2] == 0 }
        }
        check("an area is cut from the frozen screen, to the pixel", red == true && picture?.width == Int(200 * scale) && capture?.image.size == NSSize(width: 200, height: 100))
        check("the name of the app comes along", capture?.name.hasPrefix("Lake ") == true)
        let whole = await service.capture(CaptureChoice(target: .screen(screen.displayID), still: still))
        check("the whole screen is cut from it too", whole?.image.size == size)
        weak var gone = frozen
        frozen?.release()
        check("the memory is given back", frozen?.stills.isEmpty == true)
        frozen = nil
        check("nothing holds on to the stills", gone == nil)
        check("a black still is not used", FrozenScreens.isBlack(canvas(500, 300) { $0.setFillColor(CGColor(gray: 0, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 500, height: 300)) }) && !FrozenScreens.isBlack(still))
        let corner = FrozenScreens.pixels(of: still, CGRect(x: -7, y: -7, width: 14, height: 14)).map(pixels)
        check("the magnifier is black past the edge", corner.map { $0[2] == 0 && $0[(13 * 14 + 13) * 4 + 2] == 255 } == true)
    }

    // MARK: - Recents

    /// Its own Recents and its own Trash, with a password in the picture.
    @MainActor
    final class RecentsBox {
        let folder = TestRun.folder.appendingPathComponent("recents-\(UUID().uuidString)", isDirectory: true)
        let history: HistoryService
        private(set) var trash: [URL] = []
        var saves: URL { folder.appendingPathComponent("Desktop", isDirectory: true) }
        var directory: URL { folder.appendingPathComponent("Captura/History", isDirectory: true) }

        init(before: (URL) -> Void = { _ in }) {
            let directory = folder.appendingPathComponent("Captura/History", isDirectory: true)
            for made in [directory, folder.appendingPathComponent("Desktop"), folder.appendingPathComponent("Trash")] {
                try? FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            }
            before(directory)
            history = HistoryService(folder: folder)
            history.moveToTrash = { [unowned self] url in
                let place = CaptureName.unused(url.deletingPathExtension().lastPathComponent, url.pathExtension, in: folder.appendingPathComponent("Trash"))
                guard (try? FileManager.default.moveItem(at: url, to: place)) != nil else { return false }
                trash.append(place)
                return true
            }
        }

        static let secret = NSImage(cgImage: RegressionTests.canvas(400, 200) { context in
            for x in stride(from: 0, to: 400, by: 8) {
                context.setFillColor(CGColor(gray: x % 16 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 8, height: 200))
            }
        }, size: NSSize(width: 400, height: 200))

        /// A cover over all of it.
        func cover(_ item: HistoryItem) {
            let document = AnnotationStore.makeDocument(annotations: [BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 400, height: 200), blurRadius: 20)], background: .none, padding: 0)
            try? JSONEncoder().encode(document).write(to: history.documentURL(for: item))
        }

        static func isReadable(_ image: NSImage?) -> Bool? {
            guard let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let data = RegressionTests.pixels(picture), row = picture.height / 2 * picture.width * 4
            let values = stride(from: row + picture.width, to: row + picture.width * 3, by: 4).map { Int(data[$0]) }
            return values.max()! - values.min()! > 150
        }
        static func isReadable(_ url: URL?) -> Bool? { isReadable(url.flatMap { NSImage(contentsOf: $0) }) }

        func save(_ item: HistoryItem) async -> URL? {
            await history.save(item, to: saves) { [saves] image, name in
                let url = CaptureName.unused(name, "png", in: saves)
                guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                try? ImageEncoder.losslessPNG(for: source, pointSize: image.size)?.write(to: url)
                return url
            }
        }
        func names(_ url: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        /// What is left of a picture, its marks and its shared copy.
        var left: [String] { names(directory).filter { $0 != "Exports" } + names(directory.appendingPathComponent("Exports")) }
    }

    /// A translation or a removed background is not in the marks, so only a
    /// ready picture has it.
    private static func editsWithoutMarks(_ preferences: Preferences) async {
        let grey = NSImage(cgImage: canvas(400, 200) { $0.setFillColor(CGColor(gray: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 400, height: 200)) }, size: NSSize(width: 400, height: 200))
        let all = CGRect(x: 0, y: 0, width: 400, height: 200)
        func translate(_ editor: EditorWindowController) {
            let typography = ParagraphTypography(
                pointSize: 20, weight: .regular, design: .default, isItalic: false, textColor: .black, alignment: .left, linePitch: 24, firstBaselineY: nil,
                eraseStrips: [EraseStrip(rect: all, top: .gray, bottom: .gray, patchRect: all, patch: grey.cgImage(forProposedRect: nil, context: nil, hints: nil))]
            )
            editor.testCanvas.addAnnotation(TranslationPatchAnnotation(bounds: all, text: "", typography: typography))
        }
        func crop(_ editor: EditorWindowController) {
            editor.testCanvas.mode = .crop
            editor.testCanvas.setCropSelection(CGRect(x: 40, y: 20, width: 300, height: 160))
            editor.testCanvas.applyCrop()
        }
        let edits: [(String, (EditorWindowController) -> Void)] = [
            ("a translation", translate),
            ("a removed background", { $0.testRemoveBackground(grey) }),
            ("a crop after that", { $0.testRemoveBackground(grey); crop($0) }),
        ]
        for (name, edit) in edits {
            let box = RecentsBox(), history = box.history, item = history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
            let saved = await box.save(item)
            func open() -> EditorWindowController {
                let editor = EditorWindowController(image: RecentsBox.secret, ocrService: OCRService(), preferences: preferences, documentURL: history.documentURL(for: item), copiesOnOpen: false)
                editor.onExportPreview = { history.updateThumbnail(forCaptureAt: item.url, from: $0) }
                return editor
            }
            func change(_ work: (EditorWindowController) -> Void) async {
                let editor = open()
                work(editor)
                editor.window?.close()
                await RunningWrites.finish()
            }
            func isCovered() -> Bool { RecentsBox.isReadable(history.finished(item)) == false && RecentsBox.isReadable(history.exportURL(for: item)) == false }
            await change(edit)
            check("\(name) is in everything that leaves", isCovered() && RecentsBox.isReadable(saved) == false)
            history.exportOptions.format = history.exportOptions.format == .png ? .jpg : .png
            check("\(name) stays when the file format changes", isCovered())
            await history.clean()
            check("\(name) stays after cleaning up", isCovered())
            if name == "a translation" {
                await change { translate($0); $0.testCanvas.performUndo() }
                check("without it the picture is the first one again", RecentsBox.isReadable(history.finished(item)) == true && box.left.count == 2, "\(box.left)")
                await change(edit)
            }
            // Only the marks are left of it.
            let whole = item.url.deletingPathExtension().appendingPathExtension("finished"), hidden = box.folder.appendingPathComponent("hidden")
            try? FileManager.default.removeItem(at: box.directory.appendingPathComponent("Exports"))
            try? FileManager.default.moveItem(at: whole, to: hidden)
            check("\(name): when it is lost, nothing leaves", history.finished(item) == nil && history.exportURL(for: item) == nil)
            try? FileManager.default.moveItem(at: hidden, to: whole)
            if name == "a translation" { history.delete(item) } else {
                history.keepsDays = 1
                history.now = { Date().addingTimeInterval(3 * 86_400) }
                await history.clean()
            }
            await RunningWrites.finish()
            check("\(name) goes to the Trash as it was seen", !box.trash.isEmpty && box.trash.allSatisfy { RecentsBox.isReadable($0) == false } && box.left.isEmpty, "\(box.trash.count) \(box.left)")
        }

        // Deleted while it is open, and the same name again.
        let box = RecentsBox(), history = box.history
        func lake() -> HistoryItem { history.record(Capture(image: RecentsBox.secret, title: "Lake", isScreenshot: false))! }
        let first = lake()
        let editor = EditorWindowController(image: RecentsBox.secret, ocrService: OCRService(), preferences: preferences, documentURL: history.documentURL(for: first), copiesOnOpen: false)
        editor.onExportPreview = { history.updateThumbnail(forCaptureAt: first.url, from: $0) }
        editor.showWindow(nil)
        editor.testCanvas.addAnnotation(BlurAnnotation(bounds: all, blurRadius: 20))
        history.delete(first)
        check("deleting closes the editor of the picture", editor.window?.isVisible == false)
        await RunningWrites.finish()
        check("with the last change in the Trash", box.trash.count == 1 && RecentsBox.isReadable(box.trash.first) == false && box.left.isEmpty, "\(box.left)")
        box.cover(first)
        let second = lake()
        await RunningWrites.finish()
        check("a new picture does not get old marks", second.id == first.id && RecentsBox.isReadable(history.finished(second)) == true, "\(first.id) \(second.id) \(box.left)")

        // A large picture that was edited, and Captura starts again.
        let large = history.record(Capture(image: NSImage(cgImage: interface(5_120, 2_880), size: NSSize(width: 2_560, height: 1_440)), source: "Lake"))!
        box.cover(large)
        await RunningWrites.finish()
        _ = history.exportURL(for: large)
        let later = HistoryService(folder: box.folder)
        for _ in 0..<100 where later.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        // The work itself, however busy the Mac is.
        let before = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        if let item = later.items.first(where: { $0.id == large.id }) { await later.loadThumbnail(of: item) }
        let work = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - before) / 1_000_000_000
        check("the menu does not wait for small pictures", later.items.first { $0.id == large.id }?.thumbnail != nil && work < 0.05, "\(work) s")
    }

    /// The parts together: the editor, the file in the folder and the Trash.
    private static func together(_ preferences: Preferences) async {
        let all = CGRect(x: 0, y: 0, width: 400, height: 200)
        func open(_ box: RecentsBox, _ item: HistoryItem) -> EditorWindowController {
            let editor = EditorWindowController(
                image: box.history.image(for: item)!, ocrService: OCRService(), preferences: preferences, documentURL: box.history.documentURL(for: item), copiesOnOpen: false
            )
            box.history.follow(editor, of: item)
            return editor
        }
        func cover(_ editor: EditorWindowController) { editor.testCanvas.addAnnotation(BlurAnnotation(bounds: all, blurRadius: 20)) }
        func translate(_ editor: EditorWindowController) {
            let grey = canvas(400, 200) { $0.setFillColor(CGColor(gray: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 400, height: 200)) }
            editor.testCanvas.addAnnotation(TranslationPatchAnnotation(bounds: all, text: "", typography: ParagraphTypography(
                pointSize: 20, weight: .regular, design: .default, isItalic: false, textColor: .black, alignment: .left, linePitch: 24, firstBaselineY: nil,
                eraseStrips: [EraseStrip(rect: all, top: .gray, bottom: .gray, patchRect: all, patch: grey)]
            )))
        }
        func pressDelete(_ editor: EditorWindowController) {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: editor.window!.windowNumber, context: nil,
                characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: UInt16(kVK_Delete)
            ).map { _ = editor.testKey($0) }
        }

        // Command-Delete in the editor, at once and later.
        for (name, edit, seconds) in [("a cover", cover, 0.1), ("a cover", cover, 0.8), ("a translation", translate, 0.1), ("a translation", translate, 0.8)] {
            let box = RecentsBox(), item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
            _ = await box.save(item)
            let editor = open(box, item)
            edit(editor)
            try? await Task.sleep(for: .seconds(seconds))
            pressDelete(editor)
            await RunningWrites.finish()
            check("thrown away in the editor, \(name) stays on it", box.trash.count == 2 && box.trash.allSatisfy { RecentsBox.isReadable($0) == false } && box.left.isEmpty, "\(box.trash.count) \(box.left)")
        }

        // The Trash does not take it.
        let full = RecentsBox(), kept = full.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        full.history.moveToTrash = { _ in false }
        full.history.delete(kept)
        await RunningWrites.finish()
        check("what the Trash does not take is still there", full.history.items.map(\.id) == [kept.id] && full.history.finished(kept) != nil)

        // The disk does not take the marks.
        let locked = RecentsBox(), item = locked.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        func lock(_ isLocked: Bool, _ folder: URL) { try? FileManager.default.setAttributes([.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: folder.path) }
        lock(true, locked.directory)
        let editor = open(locked, item)
        cover(editor)
        try? await Task.sleep(for: .seconds(0.8))
        check("the editor says that a change could not be kept", editor.testState.toast?.message.contains("could not be kept") == true)
        check("and Recents does not give the original", RecentsBox.isReadable(locked.history.finished(item)) == false)
        editor.window?.close()
        await RunningWrites.finish()
        let copy = await locked.save(item)
        check("nor after closing", RecentsBox.isReadable(locked.history.finished(item)) == false && RecentsBox.isReadable(copy) != true && RecentsBox.isReadable(locked.history.exportURL(for: item)) != true)
        lock(false, locked.directory)

        // A crash with the editor open.
        let crashed = RecentsBox(), lost = crashed.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        let running = open(crashed, lost)
        translate(running)
        try? await Task.sleep(for: .seconds(1))
        await RunningWrites.finish()
        let later = HistoryService(folder: crashed.folder)
        for _ in 0..<100 where later.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        check("a crash does not cost a translation", RecentsBox.isReadable(later.items.first.flatMap(later.finished)) == false)
        running.window?.close()
        await RunningWrites.finish()

        // A joined picture without any marks.
        let box = RecentsBox(), alone = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        let file = await box.save(alone)!
        func width(_ url: URL) -> CGFloat { NSImage(contentsOf: url)?.size.width ?? 0 }
        let joining = open(box, alone)
        joining.join(RecentsBox.secret, at: .right)
        for _ in 0..<60 where width(alone.url) < 500 { try? await Task.sleep(for: .milliseconds(50)) }
        let again = await box.save(alone)
        check("saving gives the joined picture", again == file && width(file) == 816, "\(width(file))")
        joining.window?.close()
        await RunningWrites.finish()

        // Closing at once.
        let quick = open(box, alone)
        quick.join(RecentsBox.secret, at: .right)
        quick.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(origin: .zero, size: quick.testCanvas.image.size), blurRadius: 20))
        let started = Date()
        quick.window?.close()
        let seconds = Date().timeIntervalSince(started)
        check("Recents knows the picture before it is written", box.history.finished(alone)?.size.width == 1232 && RecentsBox.isReadable(box.history.finished(alone)) == false, "\(seconds) s")
        await RunningWrites.finish()
        check("and after it", box.history.finished(alone)?.size.width == 1232 && RecentsBox.isReadable(box.history.finished(alone)) == false && width(file) == 1232)

        // The folder does not take the cover.
        let other = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!, saved = await box.save(other)!
        lock(true, box.saves)
        let last = open(box, other)
        cover(last)
        last.window?.close()
        await RunningWrites.finish()
        check("a file that keeps the old picture is mentioned", RecentsBox.isReadable(saved) == false || HUD.message.contains("still shows the old picture") == true)
        lock(false, box.saves)

        let names = RecentsBox(), big = names.history.record(Capture(image: RecentsBox.secret, title: "Lake"))!
        let small = names.history.record(Capture(image: NSImage(cgImage: interface(300, 100), size: NSSize(width: 300, height: 100)), title: "lake"))!
        await RunningWrites.finish()
        check("Lake and lake are two pictures", names.history.items.count == 2 && names.history.image(for: small)?.size.width == 300 && names.history.image(for: big)?.size.width == 400, "\(names.left)")
    }

    private static func recents(_ preferences: Preferences) async {
        let box = RecentsBox(), history = box.history
        func record() -> HistoryItem { history.record(Capture(image: RecentsBox.secret, source: "Bank"))! }

        let first = record()
        check("the secret can be read before", RecentsBox.isReadable(history.finished(first)) == true)
        let saved = await box.save(first), again = await box.save(first)
        check("one file, also when saved twice", saved != nil && again == saved && box.names(box.saves).count == 1)
        box.cover(first)
        check("what leaves Recents is covered", RecentsBox.isReadable(history.finished(first)) == false && RecentsBox.isReadable(history.exportURL(for: first)) == false)
        history.updateThumbnail(forCaptureAt: first.url, from: history.finished(first)!)
        await RunningWrites.finish()
        check("the file in the folder gets the cover too", RecentsBox.isReadable(saved) == false && box.names(box.saves) == [saved!.lastPathComponent])

        let second = record(), theirs = await box.save(second)!
        try? Data("mine now".utf8).write(to: theirs)
        box.cover(second)
        history.updateThumbnail(forCaptureAt: second.url, from: history.finished(second)!)
        await RunningWrites.finish()
        check("a file somebody changed is left alone", (try? Data(contentsOf: theirs)) == Data("mine now".utf8))
        let third = record(), moved = await box.save(third)!
        try? FileManager.default.moveItem(at: moved, to: box.folder.appendingPathComponent("moved.png"))
        box.cover(third)
        history.updateThumbnail(forCaptureAt: third.url, from: history.finished(third)!)
        await RunningWrites.finish()
        check("a moved file does not come back", !FileManager.default.fileExists(atPath: moved.path))
        let fourth = record(), late = await box.save(fourth)
        box.cover(fourth)
        await history.clean()
        check("a cover reaches the folder after a crash", RecentsBox.isReadable(late) == false)

        history.delete(first)
        await RunningWrites.finish()
        check("a deleted picture and its file are in the Trash, covered", box.trash.count == 2 && box.trash.allSatisfy { RecentsBox.isReadable($0) == false } && !FileManager.default.fileExists(atPath: saved!.path))
        history.delete(second)
        await RunningWrites.finish()
        check("a changed file is not thrown away", FileManager.default.fileExists(atPath: theirs.path) && box.trash.count == 3)
        history.delete(record())
        await RunningWrites.finish()
        check("deleted while it is still being written", box.trash.count == 4 && RecentsBox.isReadable(box.trash.last) == true)
        history.clear()
        await RunningWrites.finish()
        check("Delete All keeps the files in the folder", box.trash.count == 6 && FileManager.default.fileExists(atPath: late!.path))
        check("nothing is left behind", history.items.isEmpty && box.left.isEmpty, "\(box.left)")

        // Quitting with an editor open.
        let last = record(), file = await box.save(last)
        let editor = EditorWindowController(image: RecentsBox.secret, ocrService: OCRService(), preferences: preferences, documentURL: history.documentURL(for: last), copiesOnOpen: false)
        editor.onExportPreview = { history.updateThumbnail(forCaptureAt: last.url, from: $0) }
        editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 400, height: 200), blurRadius: 20))
        EditorWindowController.closeAll()
        check("quitting knows about running writes", RunningWrites.count > 0)
        await RunningWrites.finish()
        check("quitting stores the marks of an open editor", FileManager.default.fileExists(atPath: history.documentURL(for: last).path) && RecentsBox.isReadable(file) == false && RunningWrites.count == 0)
    }

    private static func lifetime(_ preferences: Preferences) async {
        let day = 86_400.0
        func write(_ name: String, age: Double, in folder: URL) {
            let url = folder.appendingPathComponent(name)
            try? ImageEncoder.losslessPNG(for: RecentsBox.secret.cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: RecentsBox.secret.size)?.write(to: url)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age * day)], ofItemAtPath: url.path)
        }
        let box = RecentsBox { folder in
            for (name, age) in [("Capture-2026-12-01-101010.png", 2.0), ("Capture-2026-11-01-101010.png", 40), ("Lake.png", 45), ("Open.png", 50), ("New.png", 0)] { write(name, age: age, in: folder) }
            try? Data("{}".utf8).write(to: folder.appendingPathComponent("Gone.captura"))
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("Exports"), withIntermediateDirectories: true)
            try? Data("x".utf8).write(to: folder.appendingPathComponent("Exports/Gone.png"))
        }
        let history = box.history
        for _ in 0..<50 where history.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        check("old names stay, the newest is first", history.items.count == 5 && history.items.first?.id == "New.png")
        check("starting makes no small pictures", history.items.allSatisfy { $0.thumbnail == nil })
        guard let lake = history.items.first(where: { $0.id == "Lake.png" }), let open = history.items.first(where: { $0.id == "Open.png" }) else { return check("Recents loads", false) }
        box.cover(lake)
        await history.loadThumbnail(of: lake)
        check("the small picture has the cover", RecentsBox.isReadable(history.items.first { $0.id == lake.id }?.thumbnail) == false)
        let used = await history.usedBytes()
        check("the space used is counted", used > 1_000, "\(used)")

        let editor = EditorWindowController(image: RecentsBox.secret, ocrService: OCRService(), preferences: preferences, documentURL: history.documentURL(for: open), copiesOnOpen: false)
        await history.clean()
        check("after a month, only what is new or open is left", Set(history.items.map(\.id)) == ["New.png", "Capture-2026-12-01-101010.png", "Open.png"], "\(history.items.map(\.id))")
        check("careful work goes to the Trash, covered", box.trash.map(\.lastPathComponent) == ["Lake.png"] && RecentsBox.isReadable(box.trash.first) == false)
        check("nothing without a picture is left", !box.left.contains { $0.contains("Gone") || $0.contains("Lake") }, "\(box.left)")
        editor.window?.close()
        try? await Task.sleep(for: .milliseconds(100))
        history.keepsDays = 1
        await history.clean()
        check("a day is a day", history.items.map(\.id) == ["New.png"])
        for _ in 0..<3 { history.record(Capture(image: RecentsBox.secret, source: "Bank")) }
        await RunningWrites.finish()
        history.mostPictures = 2
        await history.clean()
        check("never more than the limit", history.items.count == 2 && !history.items.contains { $0.id == "New.png" })
        history.mostBytes = 1
        await history.clean()
        check("never more than the space", history.items.isEmpty && box.left.isEmpty)

        let calendar = Calendar.current, noon = calendar.date(bySettingHour: 12, minute: 5, second: 0, of: Date())!
        func name(_ days: Int, _ duration: Double? = nil) -> String {
            HistoryItem(id: "", url: box.folder, date: calendar.date(byAdding: .day, value: -days, to: noon)!, duration: duration).spokenName()
        }
        check("pictures have a name to hear", name(0).hasPrefix("Screenshot, today ") && name(1, 12).hasPrefix("Recording, 0:12, yesterday ") && !name(3).contains("day"), "\(name(0)); \(name(1, 12)); \(name(3))")
    }

    private static func recordingsAway() async {
        let disk = TestRun.folder.appendingPathComponent("disk", isDirectory: true), video = disk.appendingPathComponent("Clip.mp4")
        let stored = [["path": video.path, "date": Date().timeIntervalSinceReferenceDate, "duration": 12.0]] as [[String: Any]]
        UserDefaults.captura.set(try? JSONSerialization.data(withJSONObject: stored), forKey: "recordings")
        defer { UserDefaults.captura.removeObject(forKey: "recordings") }
        func isStored() -> Bool { UserDefaults.captura.data(forKey: "recordings").map { String(decoding: $0, as: UTF8.self).contains("Clip.mp4") } ?? false }

        let history = HistoryService(folder: disk.deletingLastPathComponent().appendingPathComponent("away"))
        history.isConnected = { _ in false }
        try? await Task.sleep(for: .milliseconds(300))
        await history.checkRecordings()
        check("a video on a disk that is away is hidden, not forgotten", history.items.isEmpty && isStored())
        try? FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try? Data("video".utf8).write(to: video)
        history.isConnected = { _ in true }
        await history.checkRecordings()
        check("it comes back with the disk", history.items.map(\.duration) == [12])
        try? FileManager.default.removeItem(at: video)
        history.isConnected = { _ in false }
        await history.refreshRecording(video)
        check("opening it when the disk just left does not forget it", history.items.isEmpty && isStored())
        history.isConnected = { _ in true }
        await history.checkRecordings()
        check("a deleted video is forgotten", history.items.isEmpty && !isStored())
        check("disks are recognized", !HistoryService.isDiskConnected("/Volumes/captura-not-mounted/a.mp4") && HistoryService.isDiskConnected("/Users/a/b.mp4"))
    }

    // MARK: - Pictures

    static func canvas(_ width: Int, _ height: Int, alpha: Bool = false, draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    static func interface(_ width: Int = 1600, _ height: Int = 1000) -> CGImage {
        canvas(width, height) { context in
            context.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for row in 0..<(height / 50) {
                ("Row \(row): the quick brown fox, 0123456789" as NSString).draw(
                    at: NSPoint(x: 40, y: row * 50 + 12),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: row % 3 == 0 ? NSColor.systemBlue : .black]
                )
            }
        }
    }

    static func pixels(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    private static func decode(_ data: Data?) -> (image: CGImage, dpi: Double)? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (image, properties?[kCGImagePropertyDPIWidth] as? Double ?? 0)
    }

    private static func meanError(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height else { return .infinity }
        let x = pixels(a), y = pixels(b)
        var sum = 0.0
        for i in x.indices { let d = Double(x[i]) - Double(y[i]); sum += d * d }
        return sum / Double(x.count)
    }

    // MARK: - Checks

    private static func textRecognition() async {
        for (width, height) in [(1, 1), (2, 2), (3, 40), (2000, 3), (40, 1)] {
            let image = canvas(width, height) { $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
            _ = await OCRService().recognizeText(in: NSImage(cgImage: image, size: NSSize(width: width, height: height)))
        }
        check("text recognition survives tiny selections", true)
        let text = await OCRService().recognizeText(in: NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500)))
        check("text recognition still reads", text.contains { $0.text.contains("quick brown fox") })
    }

    private static func encoder() {
        let size = CGSize(width: 800, height: 500)
        let source = interface()
        let plain = ImageEncoder.losslessPNG(for: source, pointSize: size)
        let compact = ImageEncoder.data(for: source, pointSize: size, options: .init())
        check("lossless PNG is exact", decode(plain).map { meanError($0.image, source) } == 0)
        check("PNG keeps the Retina density", abs((decode(compact)?.dpi ?? 0) - 144) < 1)
        check("compact PNG is much smaller", (compact?.count ?? .max) * 2 < (plain?.count ?? 0), "\(compact?.count ?? 0) of \(plain?.count ?? 0)")
        check("compact PNG looks the same", (decode(compact).map { meanError($0.image, source) } ?? .infinity) < 7)

        // What the screen sends while HDR content is visible.
        let deep = CGContext(
            data: nil, width: 1600, height: 1000, bitsPerComponent: 16, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        deep.draw(source, in: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        let normal = ImageEncoder.normalized(deep.makeImage()!)
        check("16-bit captures become 8-bit without alpha", normal.bitsPerComponent == 8 && normal.alphaInfo == .noneSkipLast)

        let window = canvas(700, 500, alpha: true) { context in
            context.setShadow(offset: .zero, blur: 40, color: CGColor(gray: 0, alpha: 0.5))
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.addPath(CGPath(roundedRect: CGRect(x: 60, y: 60, width: 580, height: 380), cornerWidth: 20, cornerHeight: 20, transform: nil))
            context.fillPath()
        }
        let shadow = decode(ImageEncoder.data(for: window, pointSize: CGSize(width: 350, height: 250), options: .init()))
        check("window shadows stay see-through", shadow.map { pixels($0.image)[3] < 10 && meanError($0.image, window) < 7 } ?? false)
        let jpeg = decode(ImageEncoder.data(for: window, pointSize: CGSize(width: 350, height: 250), options: .init(format: .jpg)))
        check("JPEG fills see-through with white", (jpeg.map { pixels($0.image)[0] } ?? 0) > 240)
        let small = decode(ImageEncoder.data(for: source, pointSize: size, options: .init(standardResolution: true)))
        check("standard resolution halves Retina", small?.image.width == 800 && small?.image.height == 500)
        for (width, height) in [(1, 1), (3, 200), (257, 1)] {
            let tiny = canvas(width, height) { $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
            let result = decode(ImageEncoder.data(for: tiny, pointSize: CGSize(width: width, height: height), options: .init()))
            check("\(width)x\(height) encodes", result?.image.width == width && result?.image.height == height)
        }
    }

    /// On a pasteboard of its own: tests must not touch what the user copied.
    private static func clipboard() {
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        Clipboard.copy(NSImage(cgImage: interface(3000, 2000), size: NSSize(width: 1500, height: 1000)), options: .init(), to: board)
        let data = board.data(forType: .png)
        check("a pasted capture is a small PNG", (data?.count ?? .max) < 1_000_000 && decode(data)?.image.width == 3000, "\((data?.count ?? 0) / 1024) KB, was \(3000 * 2000 * 4 / 1024) KB")
        check("nothing uncompressed is offered", board.pasteboardItems?.first?.types == [.png], "\(board.pasteboardItems?.first?.types.map(\.rawValue) ?? [])")
        check("other apps can read it as an image", NSImage(pasteboard: board)?.size == NSSize(width: 1500, height: 1000))
    }

    private static func blur() {
        // Black and white stripes: any leak of the original shows at once.
        let stripes = canvas(400, 200) { context in
            for x in stride(from: 0, to: 400, by: 8) {
                context.setFillColor(CGColor(gray: x % 16 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 8, height: 200))
            }
        }
        guard let made = EditorCanvasView.obscured(stripes, block: 20, isOpaque: true) else { check("blur renders", false); return }
        // As large as it is shown.
        let hidden = canvas(400, 200, alpha: true) { $0.draw(made, in: CGRect(x: 0, y: 0, width: 400, height: 200)) }
        let data = pixels(hidden)
        check("blur is solid up to its edges", stride(from: 3, to: data.count, by: 4).allSatisfy { data[$0] == 255 })
        // The last block at either side takes the color of the outermost
        // stripe, which gives nothing away; the top edge is what leaked.
        let edge = (40..<360).map { data[$0 * 4] }
        check("blur hides detail at its edge", Int(edge.max()!) - Int(edge.min()!) < 70, "range \(edge.min()!)-\(edge.max()!)")

        // Half of a large screen, while it is drawn: every step makes it again.
        let screen = interface(3600, 2000)
        let times = (0..<4).map { _ -> Duration in
            ContinuousClock().measure { _ = EditorCanvasView.obscured(screen, block: 800, isOpaque: true) }
        }
        check("a large blur is quick", times.min()! < .milliseconds(150), "\(times)")
    }

    private static func editor(_ preferences: Preferences) async {
        let file = TestRun.folder.appendingPathComponent("captura-regression-\(UUID().uuidString).captura")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500))
        let before = NSPasteboard.general.changeCount
        func open() -> EditorWindowController {
            EditorWindowController(image: image, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        }

        let first = open()
        check("reopening leaves the clipboard alone", NSPasteboard.general.changeCount == before)
        let canvas = first.testCanvas
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 300, y: 200, width: 80, height: 40), color: .systemRed, strokeWidth: 3))
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 420, y: 200, width: 80, height: 40), color: .systemBlue, strokeWidth: 5))
        canvas.selectAll()
        check("Select All keeps every color", canvas.annotations[1].color == .systemBlue && canvas.annotations[1].strokeWidth == 5)

        canvas.applyColorToSelection(.systemGreen)
        check("recoloring applies to the selection", canvas.annotations.allSatisfy { $0.color == .systemGreen })
        canvas.performUndo()
        check("recoloring can be undone", canvas.annotations[0].color == .systemRed && canvas.annotations[1].color == .systemBlue)

        canvas.applyColorToSelection(.systemPink)
        canvas.nudgeSelection(dx: 5, dy: 0)
        canvas.applyColorToSelection(.systemTeal)
        canvas.performUndo()
        check("a move between two recolors keeps its own undo step", canvas.annotations[0].color == .systemPink && canvas.annotations[0].bounds.minX == 305)
        canvas.performUndo()
        canvas.performUndo()

        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 200, y: 100, width: 400, height: 300))
        canvas.applyCrop()
        first.window?.close()

        let second = open()
        let reopened = second.testCanvas
        check("a crop survives reopening", reopened.image.size == NSSize(width: 400, height: 300), "\(reopened.image.size)")
        check("annotations stay in place after a crop", reopened.annotations.first?.bounds.origin == CGPoint(x: 100, y: 100))
        // The left edge of the red rectangle, in the cropped picture.
        let shared = AnnotationStore.render(image, documentURL: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let color = shared.map { picture -> ArraySlice<UInt8> in
            let i = ((picture.height - 240) * picture.width + 200) * 4
            return pixels(picture)[i..<i + 3]
        }.map(Array.init) ?? [0, 0, 0]
        check("sharing a closed capture includes its edits", shared?.width == 800 && color[0] > 200 && color[2] < 130, "\(color)")
        reopened.performUndo()
        check("undo brings the full capture back", reopened.image.size == image.size && reopened.annotations.first?.bounds.origin == CGPoint(x: 300, y: 200))
        second.window?.close()

        // Closing used to free the editor while AppKit was still closing it.
        weak var last: EditorWindowController?
        for _ in 0..<15 {
            autoreleasepool {
                let editor = open()
                last = editor
                // Behind the desktop: someone may be working here.
                editor.window?.level = .init(Int(CGWindowLevelForKey(.minimumWindow)) + 10)
                editor.showWindow(nil)
                editor.window?.close()
            }
            try? await Task.sleep(for: .seconds(0.01))
        }
        check("opening and closing editors quickly", true)
        // Each open capture holds tens of megabytes.
        for _ in 0..<30 where last != nil { try? await Task.sleep(for: .seconds(0.1)) }
        check("a closed editor is freed", last == nil)
    }

    // MARK: - Covers

    private static func page(_ lines: [(text: String, y: CGFloat, size: CGFloat)], _ size: CGSize = CGSize(width: 800, height: 500)) -> NSImage {
        SamplePicture.draw(size) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            for line in lines {
                (line.text as NSString).draw(at: NSPoint(x: 40, y: line.y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: line.size, weight: .semibold), .foregroundColor: NSColor.black,
                ])
            }
        }
    }

    private static func cgImage(_ image: NSImage) -> CGImage { image.cgImage(forProposedRect: nil, context: nil, hints: nil)! }

    private static func wait(_ seconds: Double = 10, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 20) where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// The buttons of the editor are plain views, so nobody else checks them.
    private static func toolbar(_ editor: EditorWindowController, beside other: EditorWindowController) async {
        func buttons(_ editor: EditorWindowController) -> [EditorToolButton] { editor.window?.toolbar?.items.compactMap { $0.view as? EditorToolButton } ?? [] }
        func button(_ name: String) -> EditorToolButton? { buttons(editor).first { $0.name == name } }
        let all = ["Undo", "Redo", "Copy text", "Remove background", "Hide private details", "Translate", "Open QR code", "Save", "Share"], state = editor.testState
        check("the toolbar has its buttons, and one for the code", buttons(editor).map(\.name) == all && buttons(editor).allSatisfy { $0.hint.text == $0.name || $0.name == "Remove background" }, "\(buttons(editor).map(\.name))")
        check("but not in another window", buttons(other).map(\.name) == all.filter { $0 != "Open QR code" })
        let isRight = button("Undo")?.isEnabled == false && button("Redo")?.isEnabled == true
        check("only what can be done is lit", isRight && button("Undo")?.accessibilityPerformPress() == false)
        _ = button("Redo")?.accessibilityPerformPress()
        check("a button does not move the window", buttons(editor).allSatisfy { !$0.mouseDownCanMoveWindow })
        check("a button does its work", editor.testCanvas.annotations.count == 1 && button("Undo")?.isEnabled == true && button("Redo")?.isEnabled == false)
        check("nothing to cut out, and the button says so", button("Remove background")?.isEnabled == false && button("Remove background")?.hint.text == "No person or thing to cut out")
        state.canLift = true
        check("something to cut out, and the button is there", button("Remove background")?.isEnabled == true && button("Remove background")?.hint.text == "Remove background")
        state.canLift = false
        state.isSubjectLifted = true
        check("the switch shows its state", button("Remove background")?.isOn == true && button("Remove background")?.hint.text == "Restore background")
        state.isSubjectLifted = false
        state.qrPayload = nil
        check("the code is gone, and so is its button", buttons(editor).map(\.name) == all.filter { $0 != "Open QR code" } && button("Translate")?.isLast == true)
        // Without a key there is nothing to press.
        let count = editor.window?.toolbar?.items.count ?? 0
        await AITests.setUp(.google)
        let new = ["Undo", "Redo", "Edit with AI"] + all.dropFirst(2).filter { $0 != "Open QR code" }, items = editor.window?.toolbar?.items ?? []
        let place = items.firstIndex { ($0.view as? EditorToolButton)?.name == "Edit with AI" } ?? 0
        check("with a key the button for AI is there, the first and alone, in every window", buttons(editor).map(\.name) == new && buttons(other).map(\.name) == new && items.count == count + 2 && items[place + 1].itemIdentifier == .space, "\(items.map(\.itemIdentifier.rawValue))")
        AIKey.shared.remove()
        check("and gone with the key", buttons(editor).map(\.name) == all.filter { $0 != "Open QR code" } && editor.window?.toolbar?.items.count == count)
    }

    private static func covers(_ preferences: Preferences) async {
        // What is hidden stays hidden, whatever button comes next.
        let picture = page([("Client Maria Santos", 300, 24), ("Invoice total due", 180, 24)])
        let area = CGRect(x: 30, y: 290, width: 300, height: 50)
        let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        let canvas = editor.testCanvas
        canvas.addAnnotation(BlurAnnotation(bounds: area))
        let read = await allText(in: canvas.coveredImage())
        check("reading text leaves out what is covered", !read.contains("Maria") && read.contains("Invoice"), read)
        check("the covered picture keeps every pixel", cgImage(canvas.coveredImage()).width == 1600)
        // Without marks the finished picture is the picture itself.
        let shape = NSImage(cgImage: Self.canvas(300, 200, alpha: true) { $0.fillEllipse(in: CGRect(x: 20, y: 20, width: 200, height: 150)) }, size: NSSize(width: 150, height: 100))
        for (name, image) in [("a page", picture), ("a see-through picture", shape)] {
            let plain = EditorWindowController(image: image, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
            let same = plain.testFinalImage() === image && pixels(cgImage(plain.testCanvas.picture())) == pixels(cgImage(image))
            plain.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 10, y: 10, width: 60, height: 60)))
            check("\(name) without marks is not made twice", same && plain.testFinalImage() !== image)
            plain.window?.close()
        }
        let file = TestRun.folder.appendingPathComponent("packed.png")
        try? ImageEncoder.losslessPNG(for: cgImage(picture), pointSize: picture.size)?.write(to: file)
        let packed = NSImage(contentsOf: file), unpacked = await packed?.unpacked(), own = await shape.unpacked()
        check("a picture from a file is the same when it is read first", own === shape && unpacked !== packed && unpacked?.size == picture.size && unpacked.map { pixels(cgImage($0)) == pixels(cgImage(picture)) } == true)

        func part(_ image: NSImage) -> CGImage { cgImage(image).cropping(to: CGRect(x: 60, y: 320, width: 600, height: 100))! }
        let before = part(canvas.renderFinalImage())
        editor.translateInPlace { $0.map { $0.uppercased() } }
        await wait { canvas.annotations.contains { $0 is TranslationPatchAnnotation } }
        let translated = Clipboard.pasteboard.string(forType: .string) ?? ""
        check("translating leaves out what is covered", translated.contains("INVOICE") && !translated.contains("MARIA"), translated)
        canvas.addAnnotation(TranslationPatchAnnotation(bounds: area, text: "CLIENTE MARIA", typography: TranslationTypography.analyze(
            lines: [ParagraphLine(rect: area, text: "Client Maria Santos")], in: cgImage(picture), imageSize: picture.size
        )))
        let after = part(canvas.renderFinalImage())
        check("a cover hides translated text too", meanError(after, before) == 0, "\(meanError(after, before))")
        canvas.addAnnotation(RectangleAnnotation(bounds: area.insetBy(dx: 60, dy: 15), color: .systemRed, strokeWidth: 4))
        check("a mark on a cover stays on top", meanError(part(canvas.renderFinalImage()), before) > 10)
        // Cropped while the text is still being read.
        editor.translateInPlace { $0 } // takes the patches away
        canvas.annotations.filter { $0 is TranslationPatchAnnotation }.forEach(canvas.removeAnnotation)
        func crop() {
            canvas.mode = .crop
            canvas.setCropSelection(CGRect(x: 0, y: 150, width: 800, height: canvas.image.size.height - 200))
            canvas.applyCrop()
        }
        editor.translateInPlace { $0 }
        crop()
        await wait { editor.testState.toast?.message.hasPrefix("The picture changed") == true }
        check("no translation in the wrong place", editor.testState.toast?.message.hasPrefix("The picture changed") == true && !canvas.annotations.contains { $0 is TranslationPatchAnnotation })
        canvas.performUndo()
        editor.performOCR()
        try? await Task.sleep(for: .milliseconds(30))
        crop()
        let cropped = canvas.image
        await wait { canvas.isTextSelectionActive }
        let boxes = canvas.testTextBlocks.map(\.rect)
        check("text is read again after a crop", canvas.isTextSelectionActive && canvas.image === cropped && boxes.count == 1 && abs(boxes[0].minY - 30) < 12, "\(boxes)")
        editor.window?.close()

        let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://example.com/ticket".utf8)])!.outputImage!
            .transformed(by: .init(scaleX: 12, y: 12))
        let square = CIContext().createCGImage(code, from: code.extent)!
        let ticket = SamplePicture.draw(NSSize(width: 500, height: 400)) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 500, height: 400))
            context.interpolationQuality = .none
            context.draw(square, in: CGRect(x: 150, y: 100, width: 200, height: 200))
        }
        let scanner = EditorWindowController(image: ticket, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        await wait { scanner.testState.qrPayload != nil }
        check("a QR code is found", scanner.testState.qrPayload != nil)
        scanner.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 140, y: 90, width: 220, height: 220)))
        await wait { scanner.testState.qrPayload == nil }
        check("a covered QR code is gone", scanner.testState.qrPayload == nil)
        scanner.testCanvas.performUndo()
        await wait { scanner.testState.qrPayload != nil }
        check("without the cover it is there again", scanner.testState.qrPayload != nil)
        let place = (try? await TextHelper.places(ofCodesIn: TextPage(ticket)!))?.first?.place ?? .zero
        check("the code is where it is in the picture", CGRect(x: 0.28, y: 0.23, width: 0.44, height: 0.54).contains(place) && place.width > 0.3, "\(place)")
        // Other processes get a picture in bands, which begin anywhere in a page of memory.
        for (width, height) in [(301, 700), (1, 300), (4_096, 257), (640, 256)] {
            let page = Self.canvas(width, height, alpha: true) { context in
                for row in 0..<40 {
                    context.setFillColor(CGColor(red: CGFloat(row % 7) / 7, green: CGFloat(row % 5) / 5, blue: 0.4, alpha: 1))
                    context.fill(CGRect(x: row, y: row * height / 40, width: width / 2 + 1, height: height / 40))
                }
            }
            let shown = Self.canvas(width, height, alpha: true) { context in
                context.setFillColor(.white)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(page, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            let read = SharedPicture(page).file.flatMap { SharedPicture.picture(in: $0.fileDescriptor, width: width, height: height) }
            check("a shared picture arrives as it is", read.map(pixels) == pixels(shown), "\(width)x\(height)")
        }
        await toolbar(scanner, beside: editor)
        scanner.window?.close()

        // Codes at every size, covered loosely and tightly.
        var seen: [(name: String, image: CGImage)] = []
        for size in [12, 16, 24, 32, 48, 64, 90, 120] as [CGFloat] {
            let code = ["482 915", "7F3K-92QX"][Int(size) / 4 % 2], font = NSFont.systemFont(ofSize: size, weight: .semibold)
            let box = (code as NSString).size(withAttributes: [.font: font])
            let picture = page([(code, 40, size)], CGSize(width: box.width + 80, height: box.height + 80))
            for area in [CGRect(x: 36, y: 38, width: box.width + 8, height: box.height + 4),
                         CGRect(x: 38, y: 38 - font.descender, width: box.width + 4, height: font.capHeight + 4)] {
                let canvas = EditorCanvasView(image: picture)
                canvas.addAnnotation(BlurAnnotation(bounds: area))
                let covered = cgImage(canvas.renderFinalImage())
                for factor in [1, 0.25] as [CGFloat] {
                    seen.append(("\(code) at \(Int(size))", ImageEncoder.scaled(covered, width: Int(CGFloat(covered.width) * factor), height: Int(CGFloat(covered.height) * factor))))
                }
            }
        }
        // One after the other: many at once wait for each other forever.
        var leaks: [String] = []
        for (name, image) in seen {
            let text = await allText(in: NSImage(cgImage: image, size: .zero))
            if !text.isEmpty { leaks.append("\(name): \(text)") }
        }
        check("nothing under a blur can be read", leaks.isEmpty, leaks.joined(separator: ", "))

        // Covers on top of each other: the strongest wins, whatever came last.
        let secret = page([("7F3K-92QX", 60, 90)], CGSize(width: 600, height: 220)), whole = CGRect(x: 30, y: 50, width: 540, height: 130)
        let rows = stride(from: CGFloat(56), to: 176, by: 12).map { BlurAnnotation(bounds: CGRect(x: 34, y: $0, width: 530, height: 12)) }
        for (name, first) in [("solid", BlurAnnotation(bounds: whole, color: .black)), ("large", BlurAnnotation(bounds: whole))] {
            let canvas = EditorCanvasView(image: secret)
            canvas.addAnnotation(first)
            let alone = cgImage(canvas.renderFinalImage())
            canvas.addAnnotations(rows)
            let both = [canvas.renderFinalImage(), canvas.coveredImage()]
            check("blurs over a \(name) cover change nothing", both.allSatisfy { meanError(cgImage($0), alone) == 0 })
            let text = await allText(in: both[0])
            check("and nothing can be read", text.isEmpty, text)
        }

        let old = #"{"backgroundID":"none","backgroundPadding":48,"annotations":[{"kind":"blur","bounds":[10,10,60,20],"blurRadius":30},{"kind":"blur","bounds":[10,60,300,200],"blurRadius":10}]}"#
        let opened = (try? JSONDecoder().decode(AnnotationDocument.self, from: Data(old.utf8)))?.annotations.compactMap(AnnotationStore.decode) as? [BlurAnnotation]
        check("blurs of older versions open and are not weaker", opened?.map(\.isSolid) == [false, false] && opened?.map(\.blockSize) == [30, 80])

        // Solid: one color, nothing else, also after saving. And in a picture
        // with see-through places, where a blur alone would let it shine through.
        let solid = BlurAnnotation(bounds: CGRect(x: 30.3, y: 290.7, width: 300, height: 50), color: .systemRed)
        let saved = AnnotationStore.encode(solid).flatMap(AnnotationStore.decode)
        let hidden = EditorCanvasView(image: picture)
        saved.map(hidden.addAnnotation)
        let inside = pixels(cgImage(hidden.renderFinalImage()).cropping(to: CGRect(x: 61, y: 319, width: 598, height: 98))!)
        check("a solid cover is one color", stride(from: 0, to: inside.count, by: 4).allSatisfy { inside[$0..<$0 + 4] == inside[0..<4] } && inside[3] == 255)
        let faint = NSImage(cgImage: Self.canvas(800, 400, alpha: true) { context in
            for x in stride(from: 0, to: 800, by: 16) { context.fill(CGRect(x: x, y: 0, width: 8, height: 400)) }
        }, size: NSSize(width: 400, height: 200))
        let see = EditorCanvasView(image: faint)
        see.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 400, height: 200)))
        let alphas = [see.renderFinalImage(), see.coveredImage()].map { image in
            let data = pixels(cgImage(image)); return (200..<600).map { Int(data[(400 * 400 / 2 + $0) * 4 + 3]) }
        }
        check("nothing shines through a see-through blur", alphas.allSatisfy { $0.max()! - $0.min()! < 40 }, "\(alphas.map { "\($0.min()!)-\($0.max()!)" })")

        // The dot in the palette.
        let first = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        check("covers start as a blur", first.testCanvas.currentCoverColor.alphaComponent == 0 && !first.testState.showsCover)
        first.testCanvas.addAnnotations([BlurAnnotation(bounds: CGRect(x: 100, y: 100, width: 80, height: 40)), RectangleAnnotation(bounds: CGRect(x: 300, y: 100, width: 80, height: 40), color: .systemRed, strokeWidth: 3)])
        first.testState.tool = .annotate(.blur)
        check("the dot is about covers with the Blur tool", first.testState.showsCover)
        first.testState.coverColor = .black
        drag(first, from: CGPoint(x: 100, y: 200), to: CGPoint(x: 180, y: 240))
        let made = first.testCanvas.annotations.last as? BlurAnnotation
        check("a color makes the next cover solid", made?.isSolid == true)
        drag(first, from: CGPoint(x: 140, y: 120), to: CGPoint(x: 141, y: 120))
        check("the dot shows the selected cover", first.testState.selectionIsCover == true && first.testState.coverColor == nil)
        drag(first, from: CGPoint(x: 300, y: 120), to: CGPoint(x: 301, y: 120))
        check("and goes back to the last choice", first.testState.selectionIsCover == false && first.testState.coverColor == .black)
        drag(first, from: CGPoint(x: 140, y: 120), to: CGPoint(x: 141, y: 120))
        first.testState.coverColor = .white
        check("a color makes the selected cover solid", (first.testCanvas.annotations.first as? BlurAnnotation)?.isSolid == true && made?.color.brightnessComponent == 0)
        first.window?.close()
        check("the last choice is kept", preferences.toolStyles["blur"]?.color == [1, 1, 1, 1], "\(preferences.toolStyles)")
        let second = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        check("also for the next picture", second.testCanvas.currentCoverColor.alphaComponent == 1)
        second.testState.coverColor = nil
        second.window?.close()
        check("a blur is kept as well", preferences.toolStyles["blur"] == ToolStyle())
    }

    /// Straight to the canvas: no real mouse, and the window is not shown.
    private static func drag(_ editor: EditorWindowController, from start: CGPoint, to end: CGPoint) {
        let canvas = editor.testCanvas
        func send(_ type: NSEvent.EventType, _ point: CGPoint, _ act: (NSEvent) -> Void) {
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ).map(act)
        }
        send(.leftMouseDown, start, canvas.mouseDown)
        send(.leftMouseDragged, end, canvas.mouseDragged)
        send(.leftMouseUp, end, canvas.mouseUp)
    }

    private static func editorEdges(_ preferences: Preferences) async {
        let size = NSSize(width: 400, height: 300)
        let picture = page([], size)
        func result(_ mark: Annotation, on image: NSImage) -> NSImage {
            let canvas = EditorCanvasView(image: image)
            canvas.addAnnotation(mark)
            return canvas.renderFinalImage()
        }
        let edges = [CGRect(x: -20, y: 100, width: 60, height: 40), CGRect(x: 370, y: 100, width: 60, height: 40), CGRect(x: 100, y: -20, width: 60, height: 40), CGRect(x: 100, y: 280, width: 60, height: 40), CGRect(x: 5, y: 5, width: 60, height: 40)]
        check("covers and highlights never make the picture larger", edges.allSatisfy {
            result(BlurAnnotation(bounds: $0), on: picture).size == size && result(HighlightAnnotation(bounds: $0, color: .systemYellow), on: picture).size == size
        })
        check("a mark near the edge does not either", result(RectangleAnnotation(bounds: CGRect(x: 5, y: 5, width: 390, height: 290), color: .systemRed, strokeWidth: 3), on: picture).size == size)

        let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        for tool in [AnnotationTool.blur, .highlight] {
            editor.testState.tool = .annotate(tool)
            drag(editor, from: CGPoint(x: 350, y: 250), to: CGPoint(x: 460, y: 340))
            let mark = editor.testCanvas.annotations.last
            check("\(tool.rawValue) stops at the edge while drawing", mark?.bounds == CGRect(x: 350, y: 250, width: 50, height: 50), "\(mark?.bounds ?? .null)")
            drag(editor, from: CGPoint(x: 370, y: 270), to: CGPoint(x: 370, y: 270))
            drag(editor, from: CGPoint(x: 370, y: 270), to: CGPoint(x: 420, y: 200))
            check("\(tool.rawValue) stops at the edge while moving", mark?.bounds == CGRect(x: 350, y: 180, width: 50, height: 50), "\(mark?.bounds ?? .null)")
            drag(editor, from: CGPoint(x: 350, y: 180), to: CGPoint(x: -90, y: 100))
            check("\(tool.rawValue) stops at the edge while resizing", mark?.bounds == CGRect(x: 0, y: 100, width: 400, height: 130), "\(mark?.bounds ?? .null)")
            editor.testCanvas.deleteSelected()
        }
        editor.window?.close()

        // Everything a mark paints fits, and not much more. On a see-through
        // picture, so its outermost pixels can be counted.
        let empty = NSImage(cgImage: canvas(800, 600, alpha: true) { _ in }, size: size)
        let curved = ArrowAnnotation(start: CGPoint(x: 100, y: 20), end: CGPoint(x: 300, y: 20), color: .systemRed, strokeWidth: 6, headLength: 30)
        curved.midPoint = CGPoint(x: 200, y: -60)
        let marks: [(String, Annotation)] = [
            ("arrow", ArrowAnnotation(start: CGPoint(x: 200, y: 150), end: CGPoint(x: 430, y: -20), color: .systemRed, strokeWidth: 4, headLength: 30)),
            ("arrow head", ArrowAnnotation(start: CGPoint(x: 100, y: 4), end: CGPoint(x: 300, y: 4), color: .systemRed, strokeWidth: 2, headLength: 30)),
            ("curved arrow", curved),
            ("line", LineAnnotation(start: CGPoint(x: -10, y: 310), end: CGPoint(x: 200, y: 100), color: .systemRed, strokeWidth: 12)),
            ("ellipse", EllipseAnnotation(bounds: CGRect(x: 300, y: 200, width: 120, height: 120), color: .systemRed, strokeWidth: 8)),
            ("text", TextAnnotation(origin: CGPoint(x: 360, y: -8), text: "Outside", color: .systemRed, fontSize: 30)),
            ("number", NumberAnnotation(target: CGPoint(x: 200, y: -40), badgeCenter: CGPoint(x: 210, y: 20), number: 3, color: .systemRed)),
        ]
        for (name, mark) in marks {
            let image = cgImage(result(mark, on: empty)), data = pixels(image)
            func alpha(_ x: Int, _ y: Int) -> UInt8 { data[(y * image.width + x) * 4 + 3] }
            func most(_ inset: Int) -> UInt8 {
                let across = inset..<image.width - inset, down = inset..<image.height - inset
                return max(across.map { max(alpha($0, inset), alpha($0, image.height - 1 - inset)) }.max()!, down.map { max(alpha(inset, $0), alpha(image.width - 1 - inset, $0)) }.max()!)
            }
            check("\(name) over the edge makes room for itself", (image.width > 800 || image.height > 600) && most(0) < 12, "\(image.width)x\(image.height), \(most(0)) at the edge")
            check("\(name) takes no more than it needs", image.width <= 940 && image.height <= 760)
        }

        // A crop is the last word, also after reopening.
        let file = TestRun.folder.appendingPathComponent("crop-\(UUID().uuidString).captura")
        let first = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        let canvas = first.testCanvas
        let across = LineAnnotation(start: CGPoint(x: 150, y: 150), end: CGPoint(x: 390, y: 150), color: .systemRed, strokeWidth: 4)
        canvas.addAnnotations([across, LineAnnotation(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 60, y: 20), color: .systemRed, strokeWidth: 4)])
        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 100, y: 100, width: 200, height: 100))
        canvas.applyCrop()
        check("marks that a crop cut off do not make it larger", canvas.renderFinalImage().size == NSSize(width: 200, height: 100))
        first.window?.close()
        check("not after closing either", AnnotationStore.render(picture, documentURL: file)?.size == NSSize(width: 200, height: 100))
        let second = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        let reopened = second.testCanvas
        check("nor after reopening", reopened.renderFinalImage().size == NSSize(width: 200, height: 100))
        reopened.annotations[0].isSelected = true
        reopened.nudgeSelection(dx: 10, dy: 0)
        check("a mark that is moved afterwards counts again", reopened.renderFinalImage().size.width > 300, "\(reopened.renderFinalImage().size)")
        reopened.performUndo()
        reopened.performUndo()
        check("undoing the crop brings everything back", reopened.renderFinalImage().size == size, "\(reopened.renderFinalImage().size)")
        second.window?.close()
    }

    private static func copyOnClose(_ preferences: Preferences) async {
        let previous = Clipboard.pasteboard, board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        Clipboard.pasteboard = board
        defer { Clipboard.pasteboard = previous; board.releaseGlobally() }
        let picture = page([("Password hunter2", 200, 40)]), document = TestRun.folder.appendingPathComponent("close-\(UUID().uuidString).captura")
        func open() -> EditorWindowController {
            EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: document, copiesOnOpen: false)
        }
        func isCovered() -> Bool {
            guard let image = decode(board.data(forType: .png))?.image, image.width == 1600 else { return false }
            let data = pixels(image.cropping(to: CGRect(x: 100, y: 500, width: 400, height: 80))!)
            return stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] < 3 }
        }
        Clipboard.copy(picture, of: document, options: .init())
        var count = board.changeCount
        open().window?.close()
        check("closing without changes leaves the clipboard alone", board.changeCount == count)
        let editor = open()
        editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 190, width: 500, height: 70), color: .black))
        check("the old picture waits until the editor closes", !isCovered())
        editor.window?.close()
        check("closing puts the finished picture on the clipboard", isCovered())

        Clipboard.copy("something else")
        count = board.changeCount
        let again = open()
        again.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 90, width: 50, height: 70)))
        again.window?.close()
        check("never over something else", board.changeCount == count && board.string(forType: .string) == "something else")
        Clipboard.copy(picture, of: document.appendingPathExtension("other"), options: .init())
        count = board.changeCount
        let other = open()
        other.testCanvas.performUndo()
        other.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 90, width: 50, height: 70)))
        other.window?.close()
        check("never over another picture", board.changeCount == count)
    }

    /// The same window, app and disk, but something is in the way.
    private static func waysOut(_ preferences: Preferences) async {
        let all = CGRect(x: 0, y: 0, width: 400, height: 200)
        let previous = Clipboard.pasteboard, board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        Clipboard.pasteboard = board
        defer { Clipboard.pasteboard = previous; board.releaseGlobally() }
        func open(_ box: RecentsBox, _ item: HistoryItem) -> EditorWindowController {
            let editor = EditorWindowController(
                image: RecentsBox.secret, ocrService: OCRService(), preferences: preferences, documentURL: box.history.documentURL(for: item), copiesOnOpen: false
            )
            box.history.follow(editor, of: item)
            return editor
        }
        func cover(_ editor: EditorWindowController) { editor.testCanvas.addAnnotation(BlurAnnotation(bounds: all, blurRadius: 20)) }
        func pasted() -> NSImage? { board.data(forType: .png).flatMap { NSImage(data: $0) } }
        func lock(_ isLocked: Bool, _ folder: URL) { try? FileManager.default.setAttributes([.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: folder.path) }

        // Covered, and then straight to a chat to paste, with the editor still open.
        var box = RecentsBox(), item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        var saved = await box.save(item)
        Clipboard.copy(RecentsBox.secret, of: box.history.documentURL(for: item), options: .init())
        var editor = open(box, item)
        cover(editor)
        check("before that the old picture is there", RecentsBox.isReadable(pasted()) == true)
        editor.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        check("going to another app takes the cover along", RecentsBox.isReadable(pasted()) == false)
        await RunningWrites.finish()
        check("also into the saved file", RecentsBox.isReadable(saved) == false)
        let count = board.changeCount
        editor.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        check("only once", board.changeCount == count)

        // Saved by hand over the file that Captura made.
        let own = RecentsBox(), kept = own.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        let file = await own.save(kept)!, elsewhere = own.folder.appendingPathComponent("copy.png")
        let writer = open(own, kept)
        writer.write(to: file, options: .init())
        writer.write(to: elsewhere, options: .init())
        await RunningWrites.finish()
        try? await Task.sleep(for: .seconds(0.2))
        cover(writer)
        writer.window?.close()
        await RunningWrites.finish()
        check("a file saved over the first one still gets the cover", RecentsBox.isReadable(file) == false)
        check("a copy somewhere else is left alone", RecentsBox.isReadable(elsewhere) == true)

        // The date of the Mac was wrong for a moment.
        let clock = RecentsBox(), old = clock.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        clock.history.testLooks = [Date()]
        clock.history.now = { Date().addingTimeInterval(365 * 86_400) }
        await clock.history.clean()
        check("a wrong date does not empty Recents", clock.history.items.map(\.id) == [old.id])
        clock.history.now = { Date().addingTimeInterval(365 * 86_400 + 90) }
        await clock.history.clean()
        check("nor a minute later", clock.history.items.map(\.id) == [old.id])
        clock.history.now = { Date().addingTimeInterval(366 * 86_400) }
        await clock.history.clean()
        check("a year and a day later it does", clock.history.items.isEmpty)
        var looks = [Date()], sure = 0
        for week in 1...10 {
            let next = HistoryService.trust(Date().addingTimeInterval(Double(week) * 7 * 86_400), after: looks)
            looks = next.looks
            sure += next.isSure ? 1 : 0
        }
        check("once a week is often enough", sure >= 4, "\(sure) of 10")

        // News behind the lock screen.
        let isAway = HUD.isAway
        var isLocked = true
        HUD.isAway = { isLocked }
        HUD.show(icon: "stop.circle", "Recording stopped", duration: 0.2, untilSeen: true)
        try? await Task.sleep(for: .seconds(0.8))
        func isShown() -> Bool { NSApp.windows.contains { $0.contentView is NSHostingView<HUDView> && $0.isVisible } }
        check("a message waits behind the lock screen", isShown())
        isLocked = false
        DistributedNotificationCenter.default().postNotificationName(HUD.unlocked, object: nil, deliverImmediately: true)
        try? await Task.sleep(for: .seconds(0.3))
        check("and is there after it", isShown())
        HUD.isAway = isAway
        HUD.show(icon: "checkmark", "Done", duration: 0.1)

        // A crop box that nobody confirmed.
        func frame(_ editor: EditorWindowController) { editor.testCanvas.mode = .crop; editor.testCanvas.setCropSelection(CGRect(x: 0, y: 0, width: 120, height: 80)) }
        frame(editor)
        editor.copyToClipboard()
        check("Copy takes the open crop", pasted()?.size == NSSize(width: 120, height: 80), "\(pasted()?.size ?? .zero)")
        await RunningWrites.finish()
        check("and so does Recents", box.history.finished(item)?.size == NSSize(width: 120, height: 80))

        // The disk does not take the picture at all.
        box = RecentsBox()
        lock(true, box.directory)
        item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        check("a picture that could not be kept can still be copied and saved", box.history.items.isEmpty && box.history.finished(item) != nil)
        saved = await box.save(item)
        check("on another disk", RecentsBox.isReadable(saved) == true)
        let next = box.history.record(Capture(image: RecentsBox.secret, source: "Lake"))!
        await RunningWrites.finish()
        check("until the next one", box.history.finished(item) == nil && box.history.finished(next) != nil)

        // It does not take the covers. Later there is room.
        box = RecentsBox()
        item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        saved = await box.save(item)
        lock(true, box.directory); lock(true, box.saves)
        editor = open(box, item)
        cover(editor)
        editor.window?.close()
        await RunningWrites.finish()
        let again = await box.save(item)
        check("the old file is not called saved", again == nil && RecentsBox.isReadable(saved) == true)
        await box.history.storeHeld()
        check("it waits as long as the disk is full", box.history.hasUnstored)
        lock(false, box.directory); lock(false, box.saves)
        await box.history.storeHeld()
        await RunningWrites.finish()
        check("then the cover is stored", !box.history.hasUnstored && RecentsBox.isReadable(box.history.finished(item)) == false && RecentsBox.isReadable(saved) == false)
        let later = HistoryService(folder: box.folder)
        for _ in 0..<100 where later.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        check("and still there after a restart", later.items.count == 1 && later.items.first.map { RecentsBox.isReadable(later.finished($0)) } == false)

        // The marks fit, the finished picture does not.
        box = RecentsBox()
        item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        await RunningWrites.finish()
        let whole = item.url.deletingPathExtension().appendingPathExtension("finished"), exports = box.directory.appendingPathComponent("Exports")
        try? FileManager.default.createDirectory(at: whole.appendingPathComponent("full"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        lock(true, exports)
        editor = open(box, item)
        let grey = canvas(400, 200) { $0.setFillColor(CGColor(gray: 0.5, alpha: 1)); $0.fill(all) }
        let stripes = canvas(400, 200) { context in
            for x in stride(from: 0, to: 400, by: 40) {
                context.setFillColor(CGColor(gray: x % 80 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 40, height: 200))
            }
        }
        editor.testRemoveBackground(NSImage(cgImage: stripes, size: all.size))
        editor.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        await RunningWrites.finish()
        check("a finished picture that did not fit is not lost", box.history.hasUnstored && RecentsBox.isReadable(box.history.finished(item)) == true && HUD.message.contains("could not be kept"), HUD.message)
        // The editor is still open, and now something in it gets a cover.
        cover(editor)
        editor.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        check("a cover after that is in Recents at once", RecentsBox.isReadable(box.history.finished(item)) == false)
        await RunningWrites.finish()
        check("and stays there", box.history.hasUnstored && RecentsBox.isReadable(box.history.finished(item)) == false)
        lock(false, exports)
        editor.window?.close()
        await RunningWrites.finish()
        check("with room again it is stored", !box.history.hasUnstored && RecentsBox.isReadable(box.history.finished(item)) == false)

        // The Trash takes the picture but not the file in the folder.
        box = RecentsBox()
        item = box.history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        saved = await box.save(item)
        let real = box.history.moveToTrash, folder = box.saves.path
        box.history.moveToTrash = { $0.path.hasPrefix(folder) ? false : await real($0) }
        box.history.delete(item)
        await RunningWrites.finish()
        check("a saved file that stays is said", HUD.message == "The file in Desktop could not be moved to the Trash", HUD.message)

        // Why a translation did not work.
        let english = ["Please bring the blue folder to the meeting on Tuesday"], target = Locale.Language(identifier: "en")
        func why(_ error: Error, _ to: Locale.Language) -> String { String(localized: EditorWindowController.whyNotTranslated(error, english, to: to)) }
        check("a translation says why not", why(TranslationError.unsupportedLanguagePairing, target) == "This text is already in English"
            && why(TranslationError.unsupportedLanguagePairing, Locale.Language(identifier: "de")).hasPrefix("This Mac cannot")
            && why(TranslationError.notInstalled, target) == "These languages are not on this Mac yet" && why(CocoaError(.fileNoSuchFile), target).hasPrefix("Could not translate"))
    }

    /// A display to the right of the first one and a little higher.
    private final class SecondScreen: NSScreen {
        override var frame: NSRect { NSRect(x: 1728, y: 100, width: 1920, height: 1080) }
    }

    @MainActor private static func secondDisplay() {
        let screen = SecondScreen(), window = SelectionOverlayWindow.makeWindow(screen)
        check("the selection is exactly on the second display", window.frame == screen.frame, "\(window.frame)")
    }

    // MARK: - Backgrounds

    private static func backgrounds() {
        // A window, with and without the shadow that macOS puts around it.
        func window(margin: CGFloat) -> NSImage {
            SamplePicture.draw(NSSize(width: 400 + margin * 2, height: 260 + margin * 2)) { context in
                let rect = CGRect(x: margin, y: margin, width: 400, height: 260)
                let shape = SamplePicture.draw(rect.size) { context in
                    context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: rect.size), cornerWidth: 22, cornerHeight: 22, transform: nil))
                    context.clip()
                    SamplePicture.page.draw(in: CGRect(origin: .zero, size: rect.size))
                }
                if margin > 0 { context.setShadow(offset: CGSize(width: 0, height: -24), blur: 60, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)) }
                context.draw(cgImage(shape), in: rect)
            }
        }
        func canvas(_ image: NSImage, margin: CGFloat = 0, _ name: String = "Paper") -> EditorCanvasView {
            let canvas = EditorCanvasView(image: image)
            canvas.shadowMargin = margin
            canvas.background = CaptureBackground.presets.first { $0.id == name }!
            canvas.backgroundPadding = 60
            return canvas
        }
        /// What the canvas shows, at the size of the file.
        func shown(_ view: EditorCanvasView, _ size: NSSize, at origin: CGPoint) -> CGImage {
            cgImage(SamplePicture.draw(size) { context in
                context.translateBy(x: -origin.x, y: -origin.y)
                view.draw(view.bounds)
            })
        }
        func worst(_ a: CGImage, _ b: CGImage) -> Int {
            guard a.width == b.width, a.height == b.height else { return 999 }
            return zip(pixels(a), pixels(b)).map { abs(Int($0) - Int($1)) }.max() ?? 999
        }

        let shot = window(margin: 40)
        check("a window with its shadow is see-through", EditorCanvasView.hasTransparency(shot) && EditorCanvasView.hasTransparency(window(margin: 0)))
        for (name, image, margin) in [("a plain picture", SamplePicture.page, 0), ("a window", window(margin: 0), 0), ("a window with its shadow", shot, 40)] as [(String, NSImage, CGFloat)] {
            let view = canvas(image, margin: margin, "Ocean")
            view.addAnnotations([
                BlurAnnotation(bounds: CGRect(x: 70, y: 60, width: 120, height: 60)),
                RectangleAnnotation(bounds: CGRect(x: image.size.width - margin - 60, y: 150, width: 90, height: 40), color: .systemRed, strokeWidth: 4),
            ])
            let file = view.renderFinalImage()
            let difference = worst(shown(view, file.size, at: CGPoint(x: margin - 60, y: margin - 60)), cgImage(file))
            check("the canvas shows \(name) on a background like the file", difference <= 2, "\(difference)")
        }

        let file = canvas(shot, margin: 40).renderFinalImage()
        check("a background replaces the margin of a window", file.size == NSSize(width: 520, height: 380), "\(file.size)")
        // The same window without any shadow gives the same picture, so
        // nothing of the old one is left beside the round corners.
        let clean = canvas(window(margin: 0)).renderFinalImage()
        let slivers = worst(cgImage(file), cgImage(clean))
        check("no slivers at round corners", slivers <= 14, "\(slivers)")
        let corner = pixels(cgImage(file).cropping(to: CGRect(x: 121, y: 121, width: 4, height: 4))!)
        check("no white card behind a window", corner[0] < 236 && corner[0] > 190, "\(corner[0])")
    }

    // MARK: - Private details

    private static func privateDetails(_ preferences: Preferences) async {
        func found(_ line: String) -> [String] { PrivateDetails.ranges(in: [line])[0].map { String(line[$0]) } }
        let hidden = [
            "Write to maria.santos+work@example.co.nz today": "maria.santos+work@example.co.nz",
            "Email: joao @ exemplo.com.br": "joao @ exemplo.com.br",
            "Call +64 21 123 4567": "+64 21 123 4567", "Tel +55 (11) 91234-5678": "+55 (11) 91234-5678",
            "Phone (555) 123-4567": "(555) 123-4567", "Phone 555-123-4567": "555-123-4567", "Mobile 021 123 4567": "021 123 4567",
            "06 12 34 56 78": "06 12 34 56 78", "555.123.4567": "555.123.4567",
            "Card 4242 4242 4242 4242 exp": "4242 4242 4242 4242", "4111-1111-1111-1111": "4111-1111-1111-1111", "Amex 378282246310005": "378282246310005",
            "OPENAI=sk-proj-Ab3dE5fGh1JkLmN0pQrS": "sk-proj-Ab3dE5fGh1JkLmN0pQrS", "aws AKIAIOSFODNN7EXAMPLE": "AKIAIOSFODNN7EXAMPLE",
            "ghp_16C7e42F292c6912E7710c838347Ae178B4a": "ghp_16C7e42F292c6912E7710c838347Ae178B4a",
            "id 550e8400-e29b-41d4-a716-446655440000": "550e8400-e29b-41d4-a716-446655440000",
            "Token: 9f86d081884c7d659a2feaa0c55ad015": "9f86d081884c7d659a2feaa0c55ad015",
            "07700 900123": "07700 900123", "Mobile 07911 123456": "07911 123456", "01632 960983": "01632 960983", "030 12345678": "030 12345678",
            "0171 1234567": "0171 1234567", "0151 23456789": "0151 23456789", "021 1234567": "021 1234567", "(020) 79460958": "(020) 79460958",
            "11 98765-4321": "11 98765-4321", "Tel 612 345 678": "612 345 678", "138 1234 5678": "138 1234 5678", "555-2019": "555-2019", "555 123 4567 250 80": "555 123 4567",
            "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            "GOCSPX-aB3dEfGhIjKlMnOpQrStUvWx": "GOCSPX-aB3dEfGhIjKlMnOpQrStUvWx",
            "Token: 123456789:AAHk3-dF_x9Lp2QwErTyUiOpAsDf-GhJkLz": "123456789:AAHk3-dF_x9Lp2QwErTyUiOpAsDf-GhJkLz",
            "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": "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",
            "https://example.com/open?token=9f86d081884c7d659a2feaa0c55ad015": "9f86d081884c7d659a2feaa0c55ad015",
            "https://example.com/u/login?email=maria%40example.com&lang=en": "maria%40example.com", "/invite/joao.silva%40exemplo.com.br/open": "joao.silva%40exemplo.com.br",
            "From o'hara@example.com": "o'hara@example.com", "maria.san...@exa...": "maria.san...@exa...", "very.long.name.of.a.person@subdomain.e\u{2026}": "very.long.name.of.a.person@subdomain.e\u{2026}",
            "write to christopher.montgomery@": "christopher.montgomery@", "ES91 2100 0418 4502 0005 1332 BIC CAIXESBB": "ES91 2100 0418 4502 0005 1332", "PL61 1090 1014 0000 0712 1981 2874 PLN": "PL61 1090 1014 0000 0712 1981 2874",
            "Room 12, 478 1234": "478 1234", "Tel: 0 532 123 45 67": "0 532 123 45 67", "0 20 7946 0958": "0 20 7946 0958", "Contact 884 6024": "884 6024",
            "IBAN: ES91 2100 0418 4502 0005 1332 BIC: CAIXESBBXXX": "ES91 2100 0418 4502 0005 1332", "BE68 5390 0754 7034 from Arthur": "BE68 5390 0754 7034", "0 800 123 456": "0 800 123 456",
            "IBAN DE89 3704 0044 0532 0130 00": "DE89 3704 0044 0532 0130 00", "GB82WEST12345698765432": "GB82WEST12345698765432", "FR14 2004 1010 0505 0001 3M02 606": "FR14 2004 1010 0505 0001 3M02 606",
            "Key sk_live_51 H8xYzAbC3dEfG7hJ": "sk_live_51 H8xYzAbC3dEfG7hJ", "Key sk_live_51H8xYzAbC3dEf G7hJ": "sk_live_51H8xYzAbC3dEf G7hJ",
            "Mobile 021884 6024": "021884 6024", "Phone 555 0199": "555 0199",
        ]
        for (line, part) in hidden.sorted(by: { $0.key < $1.key }) where found(line) != [part] { check("finds \(part)", false, "\(found(line))") }
        check("finds emails, phones, cards and keys", hidden.allSatisfy { found($0.key) == [$0.value] })
        // Always the same ones, with the signs of both kinds.
        var seed: UInt64 = 7
        func next(_ below: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % below
        }
        for signs in ["+/", "-_"] {
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789" + signs)
            let keys = (0..<500).map { _ in String((0..<40).map { _ in letters[next(64)] }) }
            let whole = keys.filter { found("Secret key: \($0)") == [$0] }.count
            check("keys with \(signs) are covered from end to end", whole >= 495, "\(whole) of 500")
        }
        let stays = [
            "24/12/2026", "2026-12-24 10:15", "24.12.2026", "December 24, 2026", "Dec 24 2026 at 10.15", "12-24-2026", "2025-2026", "20261224T101530Z",
            "$1,299.00", "1.299,00 \u{20AC}", "R$ 12.345.678,90", "$1299 000", "1 299 000 kr", "\u{20AC}640 for 3 nights", "USD 1,250,000",
            "macOS 26.2.1 (25C56)", "Version 10.15.7", "Chrome 142.0.7444.176", "Build 2026.12.24", "v1.2.3-beta.4", "192.168.100.101",
            "Order 4242 4242 4242 4241", "1920 x 1080", "3024x1964", "10:00 - 12:00", "Booking code LK-4471-09", "EditorWindowController", "Screenshot 2026-12-24 at 10.15.30.png",
            "https://example.com/some-long-page-name-2026", "internationalization2026", "twitter @captura", "100% of 1500000",
            "2023 2024 2025", "2024-2025-2026", "2026-12-24 1015", "24 12 2026 10 15", "04 12 2026 10 15", "01 20261224", "1200 1500 1800", "1024 2048 4096", "250 300 450 500",
            "10 20 30 40 50", "1024 768 1280", "640 1280", "10.20.30.40", "250 300 450", "12000 15000", "Revenue (2024) 1200 1500", "Room 300 2026",
            "10.0.0.12  GET /index.html 200 1534", "0 10 20 30 40", "Error 404 2217", "PID 512 4431", "npm i @types/node@22.1.0 react@18.3.1", "maria@macbook ~ % ls", "@MainActor", "4 apples @ 3 dollars",
            "npm i react@latest", "npm i vue@next", "uses: actions/checkout@v4", "npx create-next-app@latest", "ssh deploy@server", "0 25 50 75 100", "0 20 40 60 80 100",
            "SSH key /Users/arthur/.ssh/id_ed25519", "Key: production-server-2026", "Token expires 2026-12-24T10:15:30Z", "getUserById2FromDatabase", "node_modules/python3.11/site-packages",
        ]
        for line in stays where !found(line).isEmpty { check("leaves \(line)", false, "\(found(line))") }
        check("leaves dates, prices and versions", stays.allSatisfy { found($0).isEmpty })
        // Over two lines.
        func parts(_ lines: String...) -> [String] { zip(lines, PrivateDetails.ranges(in: lines)).flatMap { line, ranges in ranges.map { String(line[$0]) } } }
        for (lines, wanted) in [
            (["write to christopher.montgomery@", "example.com today"], ["christopher.montgomery@", "example.com"]), (["christopher.montgomery@exam", "ple.com is"], ["christopher.montgomery@exam", "ple.com"]),
            (["ana@example.", "co.nz"], ["ana@example.", "co.nz"]), (["ghp_16C7e42F292c6912E7710", "c838347Ae178B4a end"], ["ghp_16C7e42F292c6912E7710", "c838347Ae178B4a"]),
            (["ana@example.com", "today at ten"], ["ana@example.com"]), (["npm i react@latest", "then start"], []),
        ] {
            let got = parts(lines[0], lines[1])
            check("over two lines: \(lines[0])", got == wanted, "\(got)")
        }

        // Large screens and long pages: the quick reading, which is always there.
        for (name, width, height, scale, columns) in [("a 5K screen", 5_120, 2_880, 2, 3), ("a long page", 1_600, 16_000, 2, 1), ("a normal display", 1_600, 1_000, 1, 2)] {
            var emails = 0
            let picture = canvas(width, height) { context in
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                for column in 0..<columns {
                    for y in stride(from: 30, to: height / scale - 30, by: 52) {
                        ("Please write to maria.santos\(emails)@example.com today" as NSString).draw(
                            at: NSPoint(x: 30 + column * (width / scale / columns), y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.black]
                        )
                        emails += 1
                    }
                }
            }
            let start = Date(), page = TextPage(picture, isSmall: scale == 1), found = try? PrivateDetails.text(in: page, level: .fast), took = Date().timeIntervalSince(start)
            check("emails on \(name)", (found?.areas.count ?? 0) >= emails * 9 / 10 && found!.areas.count <= emails, "\(found?.areas.count ?? -1) of \(emails), \(took) s")
            let lines = (try? OCRService.recognize(page, level: .fast)) ?? []
            check("text on \(name)", lines.filter { $0.text.contains("lease") }.count >= emails * 9 / 10 && lines.count <= emails * 11 / 10, "\(lines.count) of \(emails)")
        }
        // Columns stay columns, also over the edge of a band.
        func line(_ text: String, _ x: CGFloat, _ y: CGFloat) -> RecognizedTextBlock { RecognizedTextBlock(text: text, bounds: CGRect(x: x, y: y, width: 300, height: 20), confidence: 1) }
        let columns = OCRService.joined([[line("a1", 0, 0), line("a2", 0, 30), line("b1", 400, 0), line("b2", 400, 30)], [line("a2", 0, 31), line("a3", 0, 60), line("b3", 400, 60), line("c", 0, 900)]])
        check("columns stay together over two bands", columns.map(\.text) == ["a1", "a2", "a3", "b1", "b2", "b3", "c"], "\(columns.map(\.text))")

        // The whole way, on a picture.
        let picture = page([
            ("Invoice 24.12.2026", 420, 20), ("maria@example.com", 360, 20), ("Phone +64 21 123 4567", 300, 20),
            ("Card 4242 4242 4242 4242", 240, 20), ("Key sk_live_51H8xYzAbC3dEfG7hJ", 180, 20), ("Total $1,299.00", 120, 20),
        ])
        // The helper has a test of its own (`codes`): macOS can need minutes to
        // build its reader.
        let service = OCRService()
        service.reader.details = { try PrivateDetails.text(in: $0, level: .fast) }
        let editor = EditorWindowController(image: picture, ocrService: service, preferences: preferences, copiesOnOpen: false)
        let canvas = editor.testCanvas
        editor.hideDetails()
        await wait(100) { editor.testState.toast?.message.hasPrefix("Looking") != true }
        let covers = canvas.annotations.compactMap { $0 as? BlurAnnotation }
        check("private details are covered, solid", covers.count == 4 && covers.allSatisfy(\.isSolid), "\(covers.count)")
        check("and it says so", editor.testState.toast?.message == "4 covered. Please check the rest.", editor.testState.toast?.message ?? "")
        let read = await allText(in: canvas.renderFinalImage())
        check("only they are gone", ["Invoice 24.12.2026", "Phone", "Card", "1,299"].allSatisfy(read.contains) && !["maria", "4567", "4242", "live"].contains(where: read.contains), read)
        editor.hideDetails()
        check("the second press takes them away", canvas.annotations.isEmpty)
        editor.window?.close()

        let plain = EditorWindowController(image: page([("Three nights in March", 200, 24)]), ocrService: service, preferences: preferences, copiesOnOpen: false)
        plain.hideDetails()
        await wait(100) { plain.testState.toast?.message.hasPrefix("Looking") != true }
        check("nothing found asks to look", plain.testState.toast?.message == "Nothing found. Please check yourself.")
        plain.window?.close()
    }

    /// The careful reading comes late or fails, as on a nearly full disk.
    private static func hidingInSteps(_ preferences: Preferences) async {
        struct Broken: Error {}
        let one = CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.05), wider = CGRect(x: 0.1, y: 0.79, width: 0.4, height: 0.06), two = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.05)
        let picture = page([("Three nights in March", 200, 24)])
        func editor(
            quick: @escaping @Sendable () throws -> [CGRect] = { [] }, slow: Double = 0, careful: @escaping @Sendable () throws -> [CGRect],
            faces: @escaping @Sendable () throws -> [CGRect] = { [] }
        ) -> EditorWindowController {
            let service = OCRService()
            service.reader.quickDetails = { _ in .init(areas: try quick()) }
            service.reader.details = { _ in
                try await Task.sleep(for: .seconds(slow))
                return .init(areas: try careful())
            }
            service.reader.faces = { _ in try faces() }
            service.reader.isHealthy = { true }
            service.reader.repair = { _ in true }
            let editor = EditorWindowController(image: picture, ocrService: service, preferences: preferences, copiesOnOpen: false)
            editor.hideDetails()
            return editor
        }
        func message(_ editor: EditorWindowController) -> String { editor.testState.toast?.message ?? "" }
        func isDone(_ editor: EditorWindowController) async { await wait { !message(editor).hasPrefix("Looking") } }

        var target = editor(quick: { [one] }) { throw Broken() }
        await isDone(target)
        check("a careful reading that fails takes nothing away", target.testCanvas.annotations.count == 1)
        check("and is not called complete", message(target) == "1 covered, but not everything could be read. Please check.", message(target))
        target.window?.close()

        target = editor { throw Broken() }
        await isDone(target)
        check("a failure is not nothing found", message(target) == "Could not read everything. Please check yourself.", message(target))
        target.window?.close()

        target = editor(careful: { [] }, faces: { throw Broken() })
        await isDone(target)
        check("also when only the faces fail", message(target) == "Could not read everything. Please check yourself.", message(target))
        target.window?.close()

        // A broken reader leaves out lines and says nothing.
        let seen = (0..<10).map { CGRect(x: 0.1, y: 0.05 + Double($0) * 0.09, width: 0.5, height: 0.05) }, repairs = Counter()
        for isHealthy in [false, true] {
            let service = OCRService()
            service.reader.quickDetails = { _ in .init(areas: [one], lines: seen) }
            service.reader.details = { _ in repairs.value == 0 ? .init(areas: [], lines: Array(seen.prefix(3))) : .init(areas: [two], lines: seen) }
            service.reader.faces = { _ in [] }
            service.reader.isHealthy = { isHealthy }
            service.reader.repair = { _ in repairs.next() > 0 }
            repairs.reset()
            let editor = EditorWindowController(image: picture, ocrService: service, preferences: preferences, copiesOnOpen: false)
            editor.hideDetails()
            await isDone(editor)
            check(isHealthy ? "a reader that is fine is not built again" : "missing lines are noticed, and it reads again",
                  repairs.value == (isHealthy ? 0 : 1) && message(editor) == "\(isHealthy ? 1 : 2) covered. Please check the rest.", message(editor))
            editor.window?.close()
        }

        let tries = Counter()
        target = editor { if tries.next() == 1 { throw Broken() }; return [two] }
        await isDone(target)
        check("the second try counts", message(target) == "1 covered. Please check the rest." && tries.value == 2, message(target))
        target.window?.close()

        target = editor(quick: { [one] }, slow: 0.8) { [wider, two] }
        let canvas = target.testCanvas
        await wait(0.7) { !canvas.annotations.isEmpty }
        check("what is found quickly is covered at once", canvas.annotations.count == 1 && message(target).hasPrefix("Looking"), "\(canvas.annotations.count) \(message(target))")
        await isDone(target)
        let size = picture.size, whole = CGRect(x: wider.minX * size.width, y: wider.minY * size.height, width: wider.width * size.width, height: wider.height * size.height)
        check("the rest comes, and nothing twice", canvas.annotations.count == 2 && canvas.annotations[0].bounds.contains(whole) && message(target) == "2 covered. Please check the rest.", message(target))
        canvas.performUndo()
        check("one undo takes all of them away", canvas.annotations.isEmpty)
        canvas.performRedo()
        check("and one redo brings all of them back", canvas.annotations.count == 2)
        target.hideDetails()
        check("as the second press does", canvas.annotations.isEmpty)
        canvas.performUndo()
        target.hideDetails()
        check("also after undo brought them back", canvas.annotations.isEmpty && message(target) == "Covers removed", message(target))
        target.window?.close()

        // Away before the rest was found, and with an open crop box.
        let before = Clipboard.pasteboard, board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        Clipboard.pasteboard = board
        func pasted() -> CGImage? { decode(board.data(forType: .png))?.image }
        func isBlack(_ part: CGRect) -> Bool {
            guard let picture = pasted() else { return false }
            let place = CGRect(x: part.minX * CGFloat(picture.width) + 10, y: (1 - part.maxY) * CGFloat(picture.height) + 10, width: 60, height: 10)
            return picture.cropping(to: place).map(pixels).map { data in stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] < 3 } } ?? false
        }
        target = editor(quick: { [one] }, slow: 0.5) { [one, two] }
        Clipboard.copy(picture, of: target.testPictureID, options: .init())
        target.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        await isDone(target)
        check("covers reach the clipboard after the person has left", isBlack(one) && isBlack(two))
        target.window?.close()
        target = editor { [] }
        await isDone(target)
        Clipboard.copy(picture, of: target.testPictureID, options: .init())
        target.testCanvas.addAnnotation(BlurAnnotation(bounds: PrivateDetails.cover(one, size: picture.size), color: .black))
        target.testCanvas.mode = .crop
        target.testCanvas.setCropSelection(CGRect(x: 0, y: 0, width: 300, height: 450))
        target.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        check("also with an open crop box", isBlack(one) && target.testCanvas.hasCropSelection)
        target.window?.close()

        target = editor(quick: { [one] }, slow: 2) { [one, two] }
        await wait(1) { !target.testCanvas.annotations.isEmpty }
        target.copyToClipboard()
        check("copying in the middle of it says so", HUD.message == "Picture copied, but the search for private details was not finished", HUD.message)
        Clipboard.pasteboard = before
        board.releaseGlobally()

        target = editor(quick: { [one] }, slow: 0.7) { [one, two] }
        await wait(0.5) { !target.testCanvas.annotations.isEmpty }
        target.testCanvas.performUndo()
        check("undo ends the search", target.testState.toast == nil, message(target))
        target.hideDetails()
        await wait(0.1) { false }
        await isDone(target)
        check("and the key starts a new one", target.testCanvas.annotations.count == 2 && message(target) == "2 covered. Please check the rest.", message(target))
        target.window?.close()

        target = editor { [] }
        await isDone(target)
        target.testCanvas.setCropSelection(CGRect(x: 0, y: 0, width: 400, height: 500))
        target.testCanvas.applyCrop()
        target.hideDetails()
        target.testCanvas.performUndo()
        target.testCanvas.performUndo()
        await isDone(target)
        check("undoing the crop as well leaves the redo", target.testCanvas.annotations.isEmpty && !target.testCanvas.redoActions.isEmpty, "\(target.testCanvas.redoActions.count)")
        target.window?.close()

        // Translating at the same time: the text is read again, with the covers.
        let service = OCRService(), readings = Counter()
        service.reader.fast = nil
        service.reader.accurate = { _ in
            let number = readings.next()
            try await Task.sleep(for: .seconds(0.4))
            return [RecognizedTextBlock(text: number == 1 ? "maria@example.com" : "Hello", bounds: CGRect(x: 100, y: 100, width: 400, height: 30), confidence: 1)]
        }
        service.reader.isHealthy = { true }
        service.reader.quickDetails = { _ in .init(areas: [one]) }
        service.reader.details = { _ in .init(areas: [one]) }
        service.reader.faces = { _ in [] }
        target = EditorWindowController(image: picture, ocrService: service, preferences: preferences, copiesOnOpen: false)
        target.translateInPlace { $0.map { "In other words: \($0)" } }
        target.hideDetails()
        await wait { target.testCanvas.annotations.contains { $0 is TranslationPatchAnnotation } }
        let texts = target.testCanvas.annotations.compactMap { ($0 as? TranslationPatchAnnotation)?.text }
        check("a translation does not bring back what was covered meanwhile", texts == ["In other words: Hello"], "\(texts)")
        target.window?.close()

        // Command-R, and a second time to stop it.
        service.reader.accurate = { _ in try await Task.sleep(for: .seconds(2.5)); return [] }
        target = EditorWindowController(image: picture, ocrService: service, preferences: preferences, copiesOnOpen: false)
        target.performOCR()
        await wait(0.3) { false }
        target.performOCR()
        check("the same key stops reading", message(target) == "Canceled", message(target))
        await wait(1.5) { false }
        check("and Reading text does not come back", !message(target).hasPrefix("Reading"), message(target))
        target.window?.close()

        for way in ["undo", "the key"] {
            target = editor(quick: { [one] }, slow: 0.6) { [one, two] }
            await wait(0.5) { !target.testCanvas.annotations.isEmpty }
            if way == "undo" { target.testCanvas.performUndo() } else { target.hideDetails() }
            await wait(1) { false }
            check("taken away with \(way) while it looks: nothing comes back", target.testCanvas.annotations.isEmpty && !message(target).contains("ound"), message(target))
            target.window?.close()
        }

        target = editor(quick: { [one] }, slow: 0.6) { [two] }
        await wait(0.5) { !target.testCanvas.annotations.isEmpty }
        target.testCanvas.setCropSelection(CGRect(x: 0, y: 0, width: 400, height: 500))
        target.testCanvas.applyCrop()
        await isDone(target)
        check("cropped while it looks: the rest is found in the new picture", target.testCanvas.image.size.width < 500 && target.testCanvas.annotations.contains { abs($0.bounds.midX - (two.midX * 400)) < 3 }, "\(target.testCanvas.annotations.map(\.bounds)) \(message(target))")
        target.window?.close()
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        func reset() { lock.withLock { value = 0 } }
    }

    // MARK: - Marks

    /// Straight to the canvas, like `drag`, through any points. One point is a click.
    private static func draw(_ editor: EditorWindowController, _ points: [CGPoint], _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
        let canvas = editor.testCanvas
        func send(_ type: NSEvent.EventType, _ point: CGPoint, _ act: (NSEvent) -> Void) {
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
            ).map(act)
        }
        send(.leftMouseDown, points[0], canvas.mouseDown)
        for point in points.dropFirst() { send(.leftMouseDragged, point, canvas.mouseDragged) }
        send(.leftMouseUp, points.last!, canvas.mouseUp)
    }

    private static func key(_ characters: String, _ code: Int, _ modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
        )!
    }

    /// Removing the background: known before somebody asks, at once, and back.
    private static func lifting(_ preferences: Preferences) async {
        func open(_ image: NSImage, _ document: URL? = nil) -> EditorWindowController {
            let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: preferences, documentURL: document, copiesOnOpen: false)
            editor.window?.layoutIfNeeded()
            return editor
        }
        func press(_ letter: String, _ code: Int, _ modifiers: NSEvent.ModifierFlags = .command, in editor: EditorWindowController) { _ = editor.testKey(key(letter, code, modifiers)) }
        let size = CGSize(width: 960, height: 600)
        guard let one = SpeedTests.animals(["Parrot"], size), let three = SpeedTests.animals(["Owl", "Penguin", "Zebra"], size) else { return check("this Mac has the pictures of animals", false) }

        let text = open(page([("Client Maria Santos", 300, 24), ("Invoice total due", 180, 24)]))
        await wait { text.testHasLooked }
        check("a page of text has nothing to cut out", text.testHasLooked && !text.testState.canLift)
        press("u", kVK_ANSI_U, in: text)
        await wait(3) { text.testState.toast != nil }
        check("and says so", text.testState.toast?.message == "No person or thing to cut out" && !text.testState.isSubjectLifted, text.testState.toast?.message ?? "")
        text.window?.close()

        let file = TestRun.folder.appendingPathComponent("lift-\(UUID().uuidString).captura")
        let editor = open(one, file), canvas = editor.testCanvas, state = editor.testState
        await wait { state.canLift }
        check("the button is there for a parrot", state.canLift && !state.isSubjectLifted)
        let mark = RectangleAnnotation(bounds: CGRect(x: 300, y: 200, width: 60, height: 40), color: .systemRed, strokeWidth: 3)
        canvas.addAnnotation(mark)
        let started = CACurrentMediaTime()
        press("u", kVK_ANSI_U, in: editor)
        await wait { state.isSubjectLifted }
        let took = CACurrentMediaTime() - started
        check("its background is gone at once", state.isSubjectLifted && canvas.imageHasTransparency && took < 0.5, "\(Int(took * 1000)) ms")
        check("the picture is trimmed to it", canvas.image.size.width < size.width * 0.8 && mark.bounds != CGRect(x: 300, y: 200, width: 60, height: 40), "\(canvas.image.size)")
        press("u", kVK_ANSI_U, in: editor)
        check("the same keys bring it back", !state.isSubjectLifted && canvas.image === one && mark.bounds == CGRect(x: 300, y: 200, width: 60, height: 40))
        press("u", kVK_ANSI_U, [], in: editor)
        await wait { state.isSubjectLifted }
        check("the letter alone still works", state.isSubjectLifted)
        canvas.performUndo()
        check("undo brings it back too", !state.isSubjectLifted && canvas.image === one && state.canLift)
        canvas.performRedo()
        check("and redo takes it away", state.isSubjectLifted)
        // Closed without its background: the marks are still where they were.
        editor.window?.close()
        await RunningWrites.finish()
        let again = open(one, file)
        check("the marks are in their places the next time", again.testCanvas.annotations.first?.bounds == CGRect(x: 300, y: 200, width: 60, height: 40), "\(String(describing: again.testCanvas.annotations.first?.bounds))")
        // Cropped to where nothing is.
        again.testCanvas.mode = .crop
        again.testCanvas.setCropSelection(CGRect(x: 700, y: 20, width: 240, height: 400))
        again.testCanvas.applyCrop()
        await wait { again.testHasLooked }
        check("the part without it has nothing to cut out", again.testHasLooked && !again.testState.canLift)
        again.testCanvas.performUndo()
        await wait { again.testState.canLift }
        check("and the whole picture has", again.testState.canLift)
        again.window?.close()

        let many = open(three), all = many.testCanvas
        await wait { many.testState.canLift }
        press("u", kVK_ANSI_U, in: many)
        await wait { many.testState.isSubjectLifted }
        check("all three stay, and people can choose", many.testState.toast?.message == "Background removed. All 3 things stay" && many.testState.toast?.action?.title == "Choose which", many.testState.toast?.message ?? "")
        let wide = all.image.size.width
        many.testState.toast?.action?.run()
        check("choosing shows the whole picture", all.isPickingActive && all.image === three && many.testState.toast?.action?.title == "Done")
        let first = all.pickTargets?.first?.rect ?? .zero
        draw(many, [CGPoint(x: first.midX, y: first.midY)])
        many.testState.toast?.action?.run()
        await wait { many.testState.isSubjectLifted }
        check("only what was chosen stays", many.testState.toast?.message == "Background removed. 2 of 3 things stay" && all.image.size.width < wide && !all.isPickingActive, "\(many.testState.toast?.message ?? "") \(wide) \(all.image.size.width)")
        press("u", kVK_ANSI_U, in: many)
        press("u", kVK_ANSI_U, in: many)
        await wait { many.testState.isSubjectLifted }
        check("and the choice is remembered", many.testState.toast?.message == "Background removed. 2 of 3 things stay", many.testState.toast?.message ?? "")
        many.window?.close()
    }

    private static func marks(_ preferences: Preferences) async {
        preferences.toolStyles = [:]
        let picture = page([])
        func open(_ image: NSImage? = nil, _ document: URL? = nil) -> EditorWindowController {
            let editor = EditorWindowController(image: image ?? picture, ocrService: OCRService(), preferences: preferences, documentURL: document, copiesOnOpen: false)
            // SwiftUI puts the canvas in the window with the first layout.
            editor.window?.layoutIfNeeded()
            return editor
        }
        let file = TestRun.folder.appendingPathComponent("marks-\(UUID().uuidString).captura")
        let editor = open(nil, file), canvas = editor.testCanvas

        // The pen. A circle as a hand draws it: whole pixels, and it shakes.
        check("P is the pen", editor.testKey(key("p", kVK_ANSI_P)) && editor.testState.tool == .annotate(.pen))
        let circle = (0...90).map { step -> CGPoint in
            let angle = CGFloat(step) / 90 * 2 * .pi, radius = 100 + CGFloat(step % 3 - 1) * 0.8
            return CGPoint(x: (300 + cos(angle) * radius).rounded(), y: (250 + sin(angle) * radius).rounded())
        }
        draw(editor, circle)
        let stroke = canvas.annotations.last as? PenAnnotation
        func turns(_ points: [CGPoint]) -> CGFloat {
            let angles = zip(points, points.dropFirst()).filter { $0 != $1 }.map { atan2($1.y - $0.y, $1.x - $0.x) }
            return zip(angles, angles.dropFirst()).map { abs(atan2(sin($1 - $0), cos($1 - $0))) }.max() ?? 0
        }
        let wobble = stroke?.points.map { abs(hypot($0.x - 300, $0.y - 250) - 100) }.max() ?? 99
        check("the pen makes a smooth line", (stroke.map { turns($0.points) } ?? 9) < 0.3 && turns(circle) > 0.5 && wobble < 2, "turns \(stroke.map { turns($0.points) } ?? 9), by hand \(turns(circle)), off by \(wobble)")
        let fast = [CGPoint(x: 400, y: 250), CGPoint(x: 370, y: 321), CGPoint(x: 300, y: 350), CGPoint(x: 230, y: 321), CGPoint(x: 200, y: 250)]
        let few = PenAnnotation(points: fast, color: .systemRed, strokeWidth: 3), between = CGPoint(x: 338.3, y: 342.4)
        let drawn = cgImage(SamplePicture.draw(picture.size) { few.draw(in: $0, imageSize: picture.size) })
        let pixel = (1000 - Int(between.y * 2)) * 1600 + Int(between.x * 2)
        check("a fast circle is still round", pixels(drawn)[pixel * 4 + 3] > 200)
        check("a mark is not made of the way back", canvas.annotations.count == 1)

        draw(editor, [CGPoint(x: 600, y: 100)])
        let dot = canvas.annotations.last as? PenAnnotation
        check("a click with the pen makes a dot", canvas.annotations.count == 2 && dot?.isDot == true && dot?.bounds.origin == CGPoint(x: 600, y: 100))
        draw(editor, [CGPoint(x: 600, y: 300), CGPoint(x: 640, y: 330), CGPoint(x: 700, y: 302)], .shift)
        let straight = (canvas.annotations.last as? PenAnnotation)?.points ?? []
        check("Shift draws a straight line, and level is easy", straight == [CGPoint(x: 600, y: 300), CGPoint(x: 700, y: 300)] || straight.count == 2 && abs(straight[1].y - 300) < 0.01, "\(straight)")

        // Another tool in the middle of a stroke.
        NSEvent.mouseEvent(with: .leftMouseDown, location: canvas.convert(CGPoint(x: 700, y: 60), to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1).map(canvas.mouseDown)
        let isExact = !NSEvent.isMouseCoalescingEnabled
        _ = editor.testKey(key("a", kVK_ANSI_A))
        check("a stroke gives the mouse back", isExact && NSEvent.isMouseCoalescingEnabled)
        NSEvent.mouseEvent(with: .leftMouseUp, location: canvas.convert(CGPoint(x: 700, y: 60), to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1).map(canvas.mouseUp)
        _ = editor.testKey(key("p", kVK_ANSI_P))

        draw(editor, [CGPoint(x: 400, y: 250)]) // on the circle
        check("a click on a line selects it", stroke?.isSelected == true && canvas.annotations.count == 3)
        let place = stroke?.bounds ?? .zero
        draw(editor, [CGPoint(x: 400, y: 250), CGPoint(x: 420, y: 260)])
        check("a selected line can be moved", stroke?.bounds == place.offsetBy(dx: 20, dy: 10) && canvas.annotations.count == 3)
        canvas.performUndo()
        check("and moved back", stroke?.bounds == place)
        // Down to nothing and back with a corner.
        let shape = stroke?.points ?? []
        stroke?.applyResize(handle: .topRight, delta: CGSize(width: -place.width, height: place.height))
        stroke?.applyResize(handle: .topRight, delta: CGSize(width: place.width, height: -place.height))
        check("a line that was made flat gets its shape back", zip(shape, stroke?.points ?? []).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.01 })
        canvas.duplicateSelected()
        check("a line can be duplicated", (canvas.annotations.last as? PenAnnotation)?.points.count == shape.count && canvas.annotations.count == 4)
        canvas.deleteSelected()
        canvas.performUndo()
        canvas.performRedo()
        check("and deleted", canvas.annotations.count == 3)
        editor.window?.close()
        let again = open(nil, file)
        let kept = again.testCanvas.annotations.compactMap { $0 as? PenAnnotation }
        check("lines are kept", kept.count == 3 && zip(kept[0].points, shape).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.02 } && kept[1].isDot && kept[0].strokeWidth == 3)
        again.window?.close()

        await drawingOnMarks(open)
        remembering(preferences, open)
        await numbersAndText(open)
        await lights(open)
        pointers(preferences, open)
        keysInTheEditor(open)
        spoken(open)
        check("less motion means only a fade", EditorState.Toast.slide(reducesMotion: true) == 0 && EditorState.Toast.slide(reducesMotion: false) != 0)
        preferences.toolStyles = [:]
    }

    /// "Click here", with the pointer of a Mac.
    private static func pointers(_ preferences: Preferences, _ open: (NSImage?, URL?) -> EditorWindowController) {
        preferences.toolStyles = [:]
        let editor = open(nil, nil), canvas = editor.testCanvas, state = editor.testState, picture = canvas.image.size
        func all() -> [PointerAnnotation] { canvas.annotations.compactMap { $0 as? PointerAnnotation } }
        let red = state.color
        check("K is the pointer", editor.testKey(key("k", kVK_ANSI_K)) && state.tool == .annotate(.pointer) && state.showsPointer && state.pointer == .arrow && !state.showsCover)
        draw(editor, [CGPoint(x: 150, y: 150)])
        check("a click puts its tip there", all().map(\.tip) == [CGPoint(x: 150, y: 150)] && all()[0].size == PointerAnnotation.usual, "\(all().map(\.tip))")
        for size in [CGSize(width: 180, height: 70), CGSize(width: 1512, height: 982), CGSize(width: 3840, height: 2160)] {
            let other = open(NSImage(cgImage: Self.canvas(Int(size.width), Int(size.height)) { $0.setFillColor(.white); $0.fill(CGRect(origin: .zero, size: size)) }, size: size), nil), it = other.testCanvas
            other.testState.tool = .annotate(.pointer)
            draw(other, [CGPoint(x: size.width / 2, y: size.height / 2)])
            draw(other, [CGPoint(x: size.width / 2 + 4, y: size.height / 2 - 10)])
            let one = it.annotations.last as? PointerAnnotation, zoom = 1 / it.screenPoint, high = one?.bounds.height ?? 0
            check("in a picture of \(Int(size.width)) by \(Int(size.height)) it is about as large as the pointer of a Mac", it.annotations.count == 1 && (17...24).contains(high), "\(high)")
            check("and its dot is as large as always", one?.handleSpots.first.map { abs($0.width * zoom - 10) < 0.01 } == true, "zoom \(zoom), \(one?.handleSpots.first?.width ?? 0)")
            other.window?.close()
        }
        let taken = pixels(cgImage(canvas.renderFinalImage())), wide = cgImage(canvas.renderFinalImage()).width, scale = CGFloat(wide) / picture.width
        func dark(_ x: CGFloat, _ y: CGFloat) -> Bool { taken[(Int((picture.height - y) * scale) * wide + Int(x * scale)) * 4] < 40 }
        check("it is black just beside the tip, and not on the other side of it", dark(152, 145) && !dark(144, 155))
        canvas.performUndo()
        draw(editor, [CGPoint(x: 150, y: 150), CGPoint(x: 170, y: 160), CGPoint(x: 210, y: 180)])
        check("a drag carries it, and it is one step", all().map(\.tip) == [CGPoint(x: 210, y: 180)] && canvas.undoActions.count == 1)
        draw(editor, [CGPoint(x: 214, y: 170)])
        check("a click on it selects it", all().count == 1 && all()[0].isSelected && state.showsPointer)

        // Its end, away from the tip.
        let mark = all()[0], before = mark.bounds, spot = mark.handleSpots[0], end = CGPoint(x: spot.midX, y: spot.midY)
        /// The hand on the way from the tip to the end, as many times as far.
        func at(_ far: CGFloat) -> CGPoint { CGPoint(x: 210 + (end.x - 210) * far, y: 180 + (end.y - 180) * far) }
        draw(editor, [end, at(0.5), at(0.01), at(0.02), at(1)])
        check("past the smallest size and back, it is as before", abs(mark.bounds.width - before.width) < 0.01, "\(before) \(mark.bounds)")
        canvas.performUndo()
        draw(editor, [end, at(1.3), at(2)])
        check("its end makes it larger, and the tip stays", mark.tip == CGPoint(x: 210, y: 180) && mark.bounds.width > before.width * 1.8 && abs(mark.bounds.width / mark.bounds.height - before.width / before.height) < 0.01, "\(before) \(mark.bounds)")
        state.pointer = .hand
        check("the hand is chosen for it", mark.shape == .hand && mark.tip == CGPoint(x: 210, y: 180))
        canvas.performUndo()
        check("undo brings the arrow back, and the bar shows it", mark.shape == .arrow && state.pointer == .arrow)
        state.pointer = .hand
        check("then the hand can be chosen again", mark.shape == .hand)
        canvas.performUndo()
        canvas.performRedo()
        canvas.applyColorToSelection(.systemGreen)
        check("it has no color", canvas.undoActions.count == 3)
        canvas.deselectAll()
        check("the colors of the other tools stay", state.color == red)

        // In a film nobody can take hold of what is beside it.
        let hanging = PointerAnnotation(tip: CGPoint(x: 470, y: 30), shape: .arrow, size: 5)
        hanging.isSelected = true
        ResizeHandle.room = CGRect(x: 0, y: 0, width: 500, height: 300)
        let left = hanging.handleSpots[0], hold = CGPoint(x: left.midX, y: left.midY)
        check("cut off by the edge of a film, its handle is still in the film", ResizeHandle.room.contains(left) && hanging.handleAtPoint(hold) != nil, "\(left)")
        hanging.pull(from: hold, to: CGPoint(x: 470 + (hold.x - 470) * 2, y: 30 + (hold.y - 30) * 2), before: 5)
        check("and it can be made larger", abs(hanging.size - 10) < 0.01 && hanging.tip == CGPoint(x: 470, y: 30), "\(hanging.size)")
        ResizeHandle.room = .infinite

        // On something that would be selected with another tool.
        canvas.addAnnotation(HighlightAnnotation(bounds: CGRect(x: 300, y: 100, width: 100, height: 60), color: .systemYellow))
        canvas.addAnnotation(EllipseAnnotation(bounds: CGRect(x: 300, y: 200, width: 100, height: 60), color: .systemRed, strokeWidth: 3))
        draw(editor, [CGPoint(x: 340, y: 130)])
        draw(editor, [CGPoint(x: 340, y: 230)])
        check("it is put on a highlight and in a circle, as large as the last one", all().count == 3 && all().dropFirst().allSatisfy { $0.shape == .hand && $0.size == mark.size } && !canvas.hasSelection, "\(all().map(\.tip))")

        // At the edge.
        canvas.loadAnnotations([])
        draw(editor, [CGPoint(x: picture.width - 2, y: 2)])
        check("the edge cuts it off, and the picture stays as large", all().count == 1 && canvas.renderFinalImage().size == picture)
        draw(editor, [CGPoint(x: picture.width - 30, y: 40), CGPoint(x: picture.width + 60, y: 40)])
        check("it cannot leave the picture", all().last?.tip == CGPoint(x: picture.width, y: 40), "\(String(describing: all().last?.tip))")
        canvas.deselectAll()
        canvas.loadAnnotations([PointerAnnotation(tip: CGPoint(x: 100, y: 100), shape: .hand, size: 2)])
        all()[0].isSelected = true
        for _ in 0..<12 { canvas.nudgeSelection(dx: 10, dy: -10) }
        check("the arrow keys bring the tip up to the edge", all()[0].tip.y == 0 && all()[0].tip.x == 220, "\(all()[0].tip)")
        editor.window?.close()

        let next = open(nil, nil)
        next.testState.tool = .annotate(.pointer)
        check("the hand is remembered", next.testState.pointer == .hand && next.testCanvas.currentPointer == .hand)
        next.testState.tool = .annotate(.arrow)
        check("and only shown for the pointer", !next.testState.showsPointer)
        next.window?.close()
        preferences.toolStyles = [:]
    }

    private static func drawingOnMarks(_ open: (NSImage?, URL?) -> EditorWindowController) async {
        let editor = open(nil, nil), canvas = editor.testCanvas
        let highlight = HighlightAnnotation(bounds: CGRect(x: 100, y: 100, width: 300, height: 200), color: .systemYellow)
        for (tool, count) in [(AnnotationTool.arrow, 1), (.line, 1), (.rectangle, 1), (.ellipse, 1), (.pen, 1), (.blur, 1), (.highlight, 1), (.spotlight, 1), (.magnifier, 1), (.number, 1)] {
            canvas.loadAnnotations([highlight])
            editor.testState.tool = .annotate(tool)
            draw(editor, [CGPoint(x: 150, y: 150), CGPoint(x: 200, y: 180), CGPoint(x: 260, y: 230)])
            check("\(tool.rawValue) can start on another mark", canvas.annotations.count == 1 + count && canvas.annotations.last?.tool == tool && highlight.bounds.minX == 100)
            draw(editor, [CGPoint(x: 380, y: 120)])
            check("\(tool.rawValue): a click selects", highlight.isSelected && canvas.annotations.count == 1 + count)
            draw(editor, [CGPoint(x: 380, y: 120), CGPoint(x: 390, y: 130), CGPoint(x: 400, y: 140)])
            check("\(tool.rawValue): then a drag moves", highlight.bounds.origin == CGPoint(x: 120, y: 120) && canvas.annotations.count == 1 + count, "\(highlight.bounds)")
            canvas.performUndo()
        }
        // Handles work without a selection, like before.
        let arrow = ArrowAnnotation(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 300, y: 100), color: .systemRed, strokeWidth: 3)
        canvas.loadAnnotations([arrow])
        editor.testState.tool = .annotate(.pen)
        draw(editor, [CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 160)])
        check("the end of an arrow can still be pulled", arrow.startPoint == CGPoint(x: 120, y: 160) && canvas.annotations.count == 1)
        // Handwriting: the dot of an i close to its line.
        canvas.loadAnnotations([PenAnnotation(points: [CGPoint(x: 500, y: 100), CGPoint(x: 500, y: 130)], color: .systemRed, strokeWidth: 3)])
        draw(editor, [CGPoint(x: 500, y: 137)])
        check("a dot close to a line is a dot", canvas.annotations.count == 2)
        canvas.selectAll()
        draw(editor, [CGPoint(x: 650, y: 300)])
        check("a click beside a selection only ends it", canvas.annotations.count == 2 && !canvas.hasSelection)
        editor.window?.close()
    }

    private static func remembering(_ preferences: Preferences, _ open: (NSImage?, URL?) -> EditorWindowController) {
        func isColor(_ color: NSColor, _ other: NSColor) -> Bool { zip(AnnotationStore.rgba(color), AnnotationStore.rgba(other)).allSatisfy { abs($0 - $1) < 0.06 } }
        let first = open(nil, nil), canvas = first.testCanvas, state = first.testState
        check("tools start red", isColor(canvas.currentColor, .systemRed) && canvas.currentStrokeWidth == 3)
        state.tool = .annotate(.highlight)
        check("the highlighter starts yellow", isColor(canvas.currentColor, .systemYellow))
        check("choosing a tool is not a choice of color", preferences.toolStyles.isEmpty)
        state.color = Color(nsColor: .systemGreen)
        state.tool = .annotate(.rectangle)
        check("each tool has its own color", isColor(canvas.currentColor, .systemRed))
        state.color = Color(nsColor: .systemBlue)
        canvas.onAdjustStrokeWidth?(1)
        canvas.onAdjustStrokeWidth?(1)
        draw(first, [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)])
        let old = canvas.annotations.last as? RectangleAnnotation
        check("and thickness", old?.strokeWidth == 5 && isColor(old?.color ?? .clear, .systemBlue))
        state.tool = .annotate(.arrow)
        check("the arrow is as it was", isColor(canvas.currentColor, .systemRed) && canvas.currentStrokeWidth == 3)
        draw(first, [CGPoint(x: 100, y: 150)])
        check("the dot shows the mark that is selected", old?.isSelected == true && isColor(NSColor(state.color), .systemBlue) && state.strokeWidth == 5)
        draw(first, [CGPoint(x: 500, y: 100), CGPoint(x: 600, y: 200)])
        let arrow = canvas.annotations.last
        check("looking at an old mark changes nothing", arrow is ArrowAnnotation && isColor(arrow?.color ?? .clear, .systemRed) && arrow?.strokeWidth == 3)
        // Changing an old text shows its color, and only as long as that takes.
        canvas.addAnnotation(TextAnnotation(origin: CGPoint(x: 300, y: 400), text: "Old", color: .systemBlue, fontSize: 30))
        state.tool = .annotate(.text)
        for clicks in 1...2 { draw(first, [CGPoint(x: 310, y: 415)], clicks: clicks) }
        canvas.testTyping?.insertText("er", replacementRange: NSRange(location: 3, length: 0))
        let wasBlue = canvas.isEditingText && isColor(NSColor(state.color), .systemBlue)
        canvas.commitTextEditing()
        let changed = canvas.annotations.last as? TextAnnotation
        check("after an old text the next one is red again", wasBlue && changed?.text == "Older" && isColor(changed?.color ?? .clear, .systemBlue) && isColor(canvas.currentColor, .systemRed) && isColor(NSColor(state.color), .systemRed))
        for clicks in 1...2 { draw(first, [CGPoint(x: 310, y: 415)], clicks: clicks) }
        canvas.cancelTextEditing()
        check("also when nothing was changed", isColor(canvas.currentColor, .systemRed))
        canvas.removeAnnotations(ids: Set([changed].compactMap { $0?.id }))
        state.tool = .annotate(.arrow)

        draw(first, [CGPoint(x: 100, y: 150)])
        state.color = Color(nsColor: .systemPink)
        canvas.deselectAll()
        check("a new color for a rectangle is for rectangles", isColor(canvas.currentColor, .systemRed))
        canvas.selectAll()
        state.color = Color(nsColor: .black)
        canvas.deselectAll()
        check("a color for everything is only for that", isColor(canvas.currentColor, .systemRed))
        state.backgroundPadding = 90
        check("not saved at once", preferences.toolStyles.isEmpty && preferences.backgroundPadding == 48)
        first.window?.close()
        let second = open(nil, nil)
        check("the next picture knows", preferences.toolStyles.keys.sorted() == ["highlight", "rectangle"] && isColor(second.testCanvas.currentColor, .systemRed), "\(preferences.toolStyles)")
        second.testState.tool = .annotate(.rectangle)
        check("the rectangle, too", isColor(second.testCanvas.currentColor, .systemPink) && second.testCanvas.currentStrokeWidth == 5)
        second.testState.tool = .annotate(.highlight)
        check("and the highlighter", isColor(second.testCanvas.currentColor, .systemGreen))
        check("the border is remembered, the background is not", second.testCanvas.backgroundPadding == 90 && second.testState.background == .none)
        second.window?.close()
        check("looking around saves nothing", preferences.toolStyles.count == 2)

        // A border that was chosen for another picture comes back with that
        // one, and stays there.
        let file = TestRun.folder.appendingPathComponent("border-\(UUID().uuidString).captura")
        let framed = open(nil, file)
        framed.testState.background = CaptureBackground.presets[1]
        framed.testState.backgroundPadding = 30
        framed.window?.close()
        preferences.backgroundPadding = 100
        let reopened = open(nil, file)
        check("an old picture keeps its border", reopened.testCanvas.backgroundPadding == 30)
        reopened.window?.close()
        check("and does not change the next one", preferences.backgroundPadding == 100)
        preferences.backgroundPadding = 48
        preferences.toolStyles = [:]
    }

    /// The spotlight and the magnifier. Both are made of the picture itself.
    private static func lights(_ open: (NSImage?, URL?) -> EditorWindowController) async {
        /// Gray, from 0 to 255, or -1 where nothing is. The place is in points.
        let file = TestRun.folder.appendingPathComponent("lights-\(UUID().uuidString).captura")
        let editor = open(nil, file), canvas = editor.testCanvas, state = editor.testState
        check("S is the spotlight", editor.testKey(key("s", kVK_ANSI_S)) && state.tool == .annotate(.spotlight) && state.isColorless)
        draw(editor, [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 180), CGPoint(x: 300, y: 250)])
        let one = canvas.renderFinalImage()
        check("the rest of the picture gets darker", gray(one, 200, 200) == 255 && abs(gray(one, 600, 400) - 102) <= 2 && gray(one, 102, 102) < 255, "\(gray(one, 200, 200)), \(gray(one, 600, 400)), \(gray(one, 102, 102))")
        draw(editor, [CGPoint(x: 250, y: 200), CGPoint(x: 400, y: 300), CGPoint(x: 500, y: 400)])
        let two = canvas.renderFinalImage()
        check("two lights are one darkness", canvas.annotations.count == 2 && [(200, 150), (275, 225), (450, 350)].allSatisfy { gray(two, $0, $1) == 255 } && gray(two, 600, 100) == gray(one, 600, 100))
        check("the squares show the same", isShownRight(canvas))
        draw(editor, [CGPoint(x: 700, y: 60)])
        draw(editor, [CGPoint(x: 150, y: 120)])
        check("a click in the light selects it", canvas.annotations[0].isSelected && !canvas.annotations[1].isSelected)
        draw(editor, [CGPoint(x: 150, y: 120), CGPoint(x: 100, y: 110), CGPoint(x: 20, y: 20)])
        check("it stays in the picture", canvas.annotations[0].bounds == CGRect(x: 0, y: 0, width: 200, height: 150), "\(canvas.annotations[0].bounds)")
        canvas.performUndo()
        let light = canvas.annotations[0].bounds
        state.color = Color(nsColor: .systemGreen)
        canvas.deselectAll()
        // An arrow in the light is found before the light.
        let arrow = ArrowAnnotation(start: CGPoint(x: 120, y: 150), end: CGPoint(x: 280, y: 150), color: .systemRed, strokeWidth: 4)
        canvas.addAnnotation(arrow)
        canvas.addAnnotation(SpotlightAnnotation(bounds: CGRect(x: 90, y: 90, width: 230, height: 170), radius: 8))
        draw(editor, [CGPoint(x: 200, y: 150)])
        check("a mark in the light comes first", arrow.isSelected)
        canvas.performUndo()
        canvas.performUndo()

        // The magnifier.
        let words = page([("Total 1,284.00", 400, 12), ("Hidden 4242", 300, 12)]), large = open(words, nil), glasses = large.testCanvas
        check("M is the magnifier", large.testKey(key("m", kVK_ANSI_M)) && large.testState.tool == .annotate(.magnifier) && !large.testState.isColorless)
        draw(large, [CGPoint(x: 36, y: 396), CGPoint(x: 90, y: 410), CGPoint(x: 156, y: 420)])
        let glass = glasses.annotations.last as? MagnifierAnnotation
        let factor = (glass?.bounds.width ?? 0) / (glass?.detail.width ?? 1)
        check("it opens over what somebody drew around", glass?.isSelected == true && glass?.isOpen == true && glass?.isApart == false && factor >= 2 && factor <= 4 && abs((glass?.bounds.height ?? 0) / (glass?.detail.height ?? 1) - factor) < 0.01, "\(factor) \(glass?.bounds ?? .zero)")
        check("and stays in the picture", glass.map { CGRect(x: 0, y: 0, width: 800, height: 500).contains($0.bounds) } == true)
        guard let glass else { return }
        let detail = glass.detail, before = glass.bounds
        draw(large, [CGPoint(x: before.midX, y: before.midY), CGPoint(x: before.midX + 100, y: before.midY - 90), CGPoint(x: before.midX + 300, y: before.midY - 180)])
        check("in the hand only the glass moves", glass.detail == detail && glass.isApart && glass.bounds.minX > before.minX + 200, "\(glass.bounds)")
        check("two lines lead to it", glass.lines.count == 2)
        // `picture` keeps the selection.
        let shown = glasses.picture(), read = await allText(in: shown)
        check("it shows the words again", read.components(separatedBy: "1,284.00").count == 3, read)
        check("the squares show the magnifier", isShownRight(glasses))
        check("where nothing is it is white", gray(shown, glass.bounds.maxX - 14, glass.bounds.midY) == 255)
        draw(large, [CGPoint(x: detail.midX, y: detail.midY), CGPoint(x: detail.midX, y: detail.midY - 40), CGPoint(x: detail.midX, y: detail.midY - 100)])
        let other = await allText(in: glasses.picture())
        check("what it shows can be moved", glass.detail.midY < detail.midY - 90 && other.components(separatedBy: "4242").count == 3 && other.components(separatedBy: "1,284.00").count == 2, other)
        let covered = await { () async -> String in
            glasses.addAnnotation(BlurAnnotation(bounds: glass.detail.insetBy(dx: 0, dy: 2)))
            return await allText(in: glasses.renderFinalImage())
        }()
        check("a cover hides it there, too", !covered.contains("4242") && isShownRight(glasses), covered)
        // Not even a little of it along the edge.
        let plain = open(page([]), nil), hidden = plain.testCanvas, dark = open(SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            NSColor.black.setFill()
            NSRect(x: 100, y: 100, width: 100, height: 60).fill()
        }, nil), secret = dark.testCanvas
        for canvas in [hidden, secret] {
            canvas.addAnnotations([
                BlurAnnotation(bounds: CGRect(x: 95.3, y: 95.3, width: 110, height: 70), color: .systemBlue),
                MagnifierAnnotation(detail: CGRect(x: 80, y: 80, width: 140, height: 100), bounds: CGRect(x: 400, y: 200, width: 280, height: 200), color: .white, strokeWidth: 3),
            ])
        }
        check("nothing hidden shows at the edge of a cover", meanError(cgImage(hidden.renderFinalImage()), cgImage(secret.renderFinalImage())) == 0)
        plain.window?.close()
        dark.window?.close()
        glasses.performUndo()
        glasses.deselectAll()
        draw(large, [CGPoint(x: glass.bounds.midX, y: glass.bounds.midY)])
        let size = glass.bounds.size, corner = glass.handleSpots.last.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
        draw(large, [corner, CGPoint(x: corner.x + 20, y: corner.y + 4), CGPoint(x: corner.x + 60, y: corner.y + 10)])
        check("a corner makes it larger, in the same shape", glass.bounds.width > size.width + 30 && abs(glass.bounds.width / glass.bounds.height - size.width / size.height) < 0.01, "\(size) \(glass.bounds)")
        draw(large, [CGPoint(x: glass.bounds.maxX - 6, y: glass.bounds.maxY - 6), CGPoint(x: 200, y: 200), CGPoint(x: 1, y: 1)])
        check("never smaller than what it shows", glass.bounds.width >= glass.detail.width && glass.bounds.minX >= 0)
        // Nothing cuts off a part of its edge, however far somebody pushes or pulls it.
        let whole = CGRect(x: 0, y: 0, width: 800, height: 500).insetBy(dx: -0.01, dy: -0.01), middle = CGPoint(x: glass.bounds.midX, y: glass.bounds.midY)
        draw(large, [middle, CGPoint(x: middle.x - 400, y: middle.y - 300), CGPoint(x: middle.x - 900, y: middle.y - 700)])
        check("its edge stays in the picture when it is moved", whole.contains(glass.outline) && glass.outline.minX < 0.01 && glass.outline.minY < 0.01, "\(glass.outline)")
        draw(large, [CGPoint(x: glass.bounds.maxX - 6, y: glass.bounds.maxY - 6), CGPoint(x: 700, y: 450), CGPoint(x: 1500, y: 1200)])
        check("and when it is made larger", whole.contains(glass.outline) && max(glass.outline.maxX - 800, glass.outline.maxY - 500) > -0.01, "\(glass.outline)")
        for _ in 0..<2 { glasses.performUndo() }
        glasses.duplicateSelected()
        let copy = glasses.annotations.last as? MagnifierAnnotation
        check("a second one shows the same", glasses.annotations.count == 2 && copy?.detail == glass.detail && copy?.bounds.origin != glass.bounds.origin)
        // The place of both after a crop.
        let far = glass.bounds.origin, seen = glass.detail.origin
        glasses.mode = .crop
        glasses.setCropSelection(CGRect(x: 20, y: 30, width: 760, height: 460))
        glasses.applyCrop()
        check("both go along when the picture is cropped", glass.bounds.origin == CGPoint(x: far.x - 20, y: far.y - 30) && glass.detail.origin == CGPoint(x: seen.x - 20, y: seen.y - 30), "\(glass.bounds) \(glass.detail)")
        glasses.performUndo()
        check("and back", glass.bounds.origin == far && glass.detail.origin == seen)
        large.window?.close()
        lightsAndCrops(open)

        // Kept with the picture, and the same after opening it again.
        canvas.addAnnotation(MagnifierAnnotation(detail: CGRect(x: 40, y: 40, width: 60, height: 30), bounds: CGRect(x: 500, y: 60, width: 180, height: 90), color: .white, strokeWidth: 3))
        let last = canvas.renderFinalImage()
        editor.window?.close()
        let again = open(nil, file), kept = again.testCanvas
        check("both are kept", kept.annotations.count == 3 && kept.annotations[0].bounds == light && (kept.annotations[0] as? SpotlightAnnotation)?.radius == 8 && (kept.annotations[2] as? MagnifierAnnotation)?.detail == CGRect(x: 40, y: 40, width: 60, height: 30) && meanError(cgImage(kept.renderFinalImage()), cgImage(last)) == 0)
        again.window?.close()

        // A window with see-through corners: the dark is only where the window is.
        let window = NSImage(cgImage: Self.canvas(800, 600, alpha: true) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 800, height: 600), cornerWidth: 60, cornerHeight: 60, transform: nil))
            context.fillPath()
        }, size: NSSize(width: 400, height: 300)), round = open(window, nil)
        round.testCanvas.addAnnotation(SpotlightAnnotation(bounds: CGRect(x: 100, y: 100, width: 100, height: 100), radius: 8))
        let corners = round.testCanvas.renderFinalImage()
        check("see-through corners stay see-through", gray(corners, 1, 1) == -1 && gray(corners, 150, 150) == 255 && abs(gray(corners, 300, 250) - 102) <= 2, "\(gray(corners, 1, 1)) \(gray(corners, 300, 250))")
        round.testState.background = CaptureBackground.presets[1]
        let card = round.testCanvas.renderFinalImage()
        round.testCanvas.annotations.forEach(round.testCanvas.removeAnnotation)
        let bare = round.testCanvas.renderFinalImage()
        check("and the background is not made darker", gray(card, 4, 4) == gray(bare, 4, 4) && card.size == bare.size)
        round.window?.close()
    }

    /// 0 to 255, from the bottom left. -1 is see-through.
    private static func gray(_ image: NSImage, _ x: CGFloat, _ y: CGFloat) -> Int {
        let picture = cgImage(image), scale = CGFloat(picture.width) / image.size.width
        guard let part = picture.cropping(to: CGRect(x: (x * scale).rounded(.down), y: CGFloat(picture.height) - 1 - (y * scale).rounded(.down), width: 1, height: 1)) else { return -2 }
        let data = pixels(part)
        return data[3] < 8 ? -1 : (Int(data[0]) + Int(data[1]) + Int(data[2])) / 3
    }

    private static func isShownRight(_ canvas: EditorCanvasView) -> Bool {
        canvas.testShown().map { meanError($0.shown, $0.right) < 0.6 } ?? false
    }

    /// A crop can take away what is in the light, or a part of what the glass shows.
    private static func lightsAndCrops(_ open: (NSImage?, URL?) -> EditorWindowController) {
        func crop(_ canvas: EditorCanvasView, _ area: CGRect) {
            canvas.mode = .crop
            canvas.setCropSelection(area)
            canvas.applyCrop()
        }
        /// Grey, with a dark and a light place next to each other.
        let paper = SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            NSColor.black.setFill()
            NSRect(x: 160, y: 200, width: 30, height: 100).fill()
            NSColor.white.setFill()
            NSRect(x: 190, y: 200, width: 30, height: 100).fill()
        }
        let first = open(paper, nil), canvas = first.testCanvas
        canvas.addAnnotation(SpotlightAnnotation(bounds: CGRect(x: 100, y: 210, width: 100, height: 80), radius: 8))
        let dark = gray(canvas.renderFinalImage(), 600, 100)
        crop(canvas, CGRect(x: 300, y: 50, width: 400, height: 400))
        let bright = gray(canvas.renderFinalImage(), 300, 100)
        check("a light outside the crop does not darken the rest", dark < 70 && abs(bright - 128) <= 2 && isShownRight(canvas), "\(dark) \(bright)")
        canvas.performUndo()
        check("without the crop it is there again", gray(canvas.renderFinalImage(), 600, 100) == dark)
        crop(canvas, CGRect(x: 150, y: 50, width: 400, height: 400))
        let part = canvas.renderFinalImage()
        check("a part of it stays a light", gray(part, 44, 200) == 255 && gray(part, 300, 100) == dark, "\(gray(part, 44, 200)) \(gray(part, 300, 100))")
        first.window?.close()

        let second = open(paper, nil), glasses = second.testCanvas
        // Twice as large: 140...240 is shown at 400...600.
        glasses.addAnnotation(MagnifierAnnotation(detail: CGRect(x: 140, y: 210, width: 100, height: 80), bounds: CGRect(x: 400, y: 170, width: 200, height: 160), color: .systemRed, strokeWidth: 3))
        glasses.deselectAll()
        func row(_ picture: NSImage, _ left: CGFloat, _ y: CGFloat = 250) -> [Int] { [420, 460, 520, 580].map { gray(picture, $0 - left, y) } }
        let whole = row(glasses.renderFinalImage(), 0)
        crop(glasses, CGRect(x: 175, y: 0, width: 600, height: 500))
        let cut = row(glasses.renderFinalImage(), 175)
        check("the glass has no hole where the crop cut something off", abs(whole[0] - 128) <= 2 && whole[1] < 4 && whole[2] > 251 && Array(cut[2...]) == Array(whole[2...]) && cut[0] < 200 && isShownRight(glasses), "\(whole) \(cut)")
        second.join(NSImage(cgImage: Self.canvas(100, 100) { $0.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 100, height: 100)) }, size: NSSize(width: 100, height: 100)), at: .right)
        let joined = glasses.annotations.last as? MagnifierAnnotation, after = row(glasses.renderFinalImage(), 175)
        check("beside another picture it shows the same", Array(after[2...]) == Array(whole[2...]) && joined?.detail == CGRect(x: 0, y: 210, width: 65, height: 80) && joined?.bounds == CGRect(x: 295, y: 170, width: 130, height: 160), "\(after) \(joined?.detail ?? .zero) \(joined?.bounds ?? .zero)")
        glasses.performUndo()
        glasses.performUndo()
        check("and all of it comes back", row(glasses.renderFinalImage(), 0) == whole)
        crop(glasses, CGRect(x: 300, y: 0, width: 400, height: 500))
        let gone = row(glasses.renderFinalImage(), 300)
        check("with nothing to show there is no glass", gone.allSatisfy { abs($0 - 128) <= 2 } && glasses.reachable.isEmpty, "\(gone)")
        second.window?.close()

        // The page is painted in whole pixels: a cover that ends where the detail begins.
        let plain = open(SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
        }, nil), secret = open(SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            NSColor.black.setFill()
            NSRect(x: 40, y: 200, width: 40.5, height: 100).fill()
        }, nil)
        for editor in [plain, secret] {
            editor.testCanvas.addAnnotations([
                BlurAnnotation(bounds: CGRect(x: 30, y: 190, width: 50.3, height: 120), color: .systemBlue),
                MagnifierAnnotation(detail: CGRect(x: 80.4, y: 210, width: 60, height: 80), bounds: CGRect(x: 400, y: 100, width: 240, height: 320), color: .white, strokeWidth: 3),
            ])
        }
        let glass = CGRect(x: 380, y: 80, width: 280, height: 360)
        func inside(_ editor: EditorWindowController) -> CGImage {
            let picture = cgImage(editor.testCanvas.renderFinalImage()), scale = CGFloat(picture.width) / 800
            return picture.cropping(to: CGRect(x: glass.minX * scale, y: (500 - glass.maxY) * scale, width: glass.width * scale, height: glass.height * scale))!
        }
        check("not one pixel from under a cover gets into the glass", meanError(inside(plain), inside(secret)) == 0)
        plain.window?.close()
        secret.window?.close()
    }

    private static func numbersAndText(_ open: (NSImage?, URL?) -> EditorWindowController) async {
        let editor = open(nil, nil), canvas = editor.testCanvas
        func numbers() -> [Int] { canvas.annotations.compactMap { ($0 as? NumberAnnotation)?.number }.sorted() }
        editor.testState.tool = .annotate(.number)
        draw(editor, [CGPoint(x: 100, y: 100)])
        draw(editor, [CGPoint(x: 300, y: 100)])
        canvas.performUndo()
        draw(editor, [CGPoint(x: 500, y: 100)])
        check("numbers go on after undo", numbers() == [1, 2], "\(numbers())")
        canvas.performUndo()
        canvas.performRedo()
        draw(editor, [CGPoint(x: 300, y: 300)])
        check("and after redo", numbers() == [1, 2, 3], "\(numbers())")
        // Nobody holds a mouse quite still while they click.
        func last() -> NumberAnnotation? { canvas.annotations.last as? NumberAnnotation }
        func gap() -> CGFloat { last().map { hypot($0.badgeRect.midX - ($0.tailPoint?.x ?? $0.badgeRect.midX), $0.badgeRect.midY - ($0.tailPoint?.y ?? $0.badgeRect.midY)) - $0.badgeRect.width / 2 } ?? 0 }
        let quiet = last()?.badgeRect ?? .zero
        canvas.performUndo()
        for (name, way) in [("a small step", [CGPoint(x: 301, y: 300)]), ("a shaking hand", [CGPoint(x: 306, y: 303), CGPoint(x: 312, y: 309)]), ("a way back", [CGPoint(x: 380, y: 300), CGPoint(x: 303, y: 301)])] {
            draw(editor, [CGPoint(x: 300, y: 300)] + way)
            check("a number still points after \(name)", last()?.tailPoint == CGPoint(x: 300, y: 300) && last()?.badgeRect == quiet && gap() > 10, "\(last()?.badgeRect ?? .zero), \(gap())")
            canvas.performUndo()
        }
        draw(editor, [CGPoint(x: 300, y: 300), CGPoint(x: 340, y: 260), CGPoint(x: 360, y: 240)])
        check("a drag puts its circle where the hand goes", last().map { abs($0.badgeRect.midX - 360) < 0.01 && abs($0.badgeRect.midY - 240) < 0.01 && $0.tailPoint == CGPoint(x: 300, y: 300) } == true)
        canvas.performUndo()
        let tiny = open(page([], CGSize(width: 60, height: 34)), nil)
        tiny.testState.tool = .annotate(.number)
        draw(tiny, [CGPoint(x: 30, y: 17)])
        let small = tiny.testCanvas.annotations.last as? NumberAnnotation
        check("and it points in a tiny picture", small.map { hypot($0.badgeRect.midX - 30, $0.badgeRect.midY - 17) > $0.badgeRect.width / 2 + 10 } == true, "\(small?.badgeRect ?? .zero)")
        tiny.window?.close()
        draw(editor, [CGPoint(x: 300, y: 300)])
        canvas.removeAnnotation(canvas.annotations[0])
        draw(editor, [CGPoint(x: 100, y: 300)])
        check("and after a delete", numbers() == [1, 2, 3], "\(numbers())")
        canvas.deselectAll()
        canvas.annotations[0].isSelected = true
        canvas.duplicateSelected()
        canvas.performUndo()
        canvas.annotations[0].isSelected = true
        canvas.duplicateSelected()
        check("and with duplicates", numbers() == [1, 2, 3, 4], "\(numbers())")

        // Text of several lines.
        editor.testState.tool = .annotate(.text)
        draw(editor, [CGPoint(x: 100, y: 400)])
        guard let view = canvas.testTyping, let live = canvas.testTypedText else { return check("typing starts", false) }
        check("the keys go to the text", editor.window?.firstResponder === view)
        view.insertText("Check in", replacementRange: view.selectedRange())
        let top = live.bounds.maxY
        check("the text is where the click was", abs(live.bounds.midY - 400) < 2 && live.bounds.minX == 100, "\(live.bounds)")
        view.keyDown(with: key("\r", kVK_Return, .shift))
        check("the empty new line has room", live.bounds.height > 36 && canvas.isEditingText, "\(live.bounds)")
        view.insertText("after 3 pm", replacementRange: view.selectedRange())
        check("Shift-Return makes a new line below", live.text == "Check in\nafter 3 pm" && live.bounds.maxY > top - 1.5 && live.bounds.maxY < top + 0.5, "\(live.bounds.maxY), \(top)")
        // The caret belongs to the letters that the canvas draws.
        view.textColor = .black
        let own = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: own)
        let mark = TextAnnotation(origin: .zero, text: live.text, color: .black, fontSize: live.fontSize)
        let shown = cgImage(SamplePicture.draw(view.bounds.size) { context in
            context.setShadow(offset: .zero, blur: 0, color: nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            mark.draw(in: context, imageSize: view.bounds.size)
        })
        func rows(_ image: CGImage) -> [Int] { // where letters begin and end, in points
            let data = pixels(image), scale = image.height / Int(view.bounds.height)
            let dark = (0..<image.height).map { y in (0..<image.width).contains { data[(y * image.width + $0) * 4 + 3] > 200 } }
            return dark.indices.dropFirst().filter { dark[$0] != dark[$0 - 1] }.map { $0 / max(scale, 1) }
        }
        let typed = own.cgImage.map(rows) ?? [], painted = rows(shown)
        check("typing and the mark have the same lines", !typed.isEmpty && typed.count == painted.count && zip(typed, painted).allSatisfy { abs($0 - $1) <= 1 }, "\(typed) \(painted)")
        let before = live.bounds
        view.keyDown(with: key("\r", kVK_Return))
        let done = canvas.annotations.last as? TextAnnotation
        check("Return finishes, and nothing moves", !canvas.isEditingText && done?.bounds == before && done?.text == "Check in\nafter 3 pm")
        check("and the keys belong to the tools again", editor.window?.firstResponder === canvas)

        draw(editor, [CGPoint(x: 120, y: 395)])
        check("a click selects text", done?.isSelected == true && !canvas.isEditingText)
        draw(editor, [CGPoint(x: 120, y: 395)], clicks: 2)
        check("two clicks change it", canvas.isEditingText && canvas.testTyping?.string == "Check in\nafter 3 pm" && canvas.testTypedText?.bounds == before)
        let steps = canvas.undoActions.count
        draw(editor, [CGPoint(x: 600, y: 300)])
        check("a click elsewhere finishes", !canvas.isEditingText && canvas.annotations.last === done && canvas.undoActions.count == steps)
        // Through the window, where AppKit changes firstResponder before mouseDown.
        func clickThroughWindow(_ point: CGPoint, clicks: Int = 1) {
            guard let window = editor.window, let content = window.contentView else { return }
            let place = canvas.convert(point, to: nil)
            // In a real key window, NSWindow.sendEvent calls makeFirstResponder on the
            // hit view before calling mouseDown(with:).
            let hit = content.hitTest((content.superview ?? content).convert(place, from: nil))
            if let hit, hit.acceptsFirstResponder, window.firstResponder !== hit {
                window.makeFirstResponder(hit)
            }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(
                    with: type, location: place, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
                ) {
                    if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
                }
            }
        }
        clickThroughWindow(CGPoint(x: 450, y: 180))
        canvas.testTyping?.insertText("Hello", replacementRange: NSRange(location: 0, length: 0))
        clickThroughWindow(CGPoint(x: 600, y: 120))
        let hello = canvas.annotations.last as? TextAnnotation
        check("clicking away through the window finishes text without starting another", !canvas.isEditingText && hello?.text == "Hello" && editor.window?.firstResponder === canvas)
        // Empty text box dismissed on click away.
        clickThroughWindow(CGPoint(x: 600, y: 120))
        let startedEmpty = canvas.isEditingText
        clickThroughWindow(CGPoint(x: 600, y: 200))
        check("clicking away from an empty text box dismisses it", startedEmpty && !canvas.isEditingText && canvas.annotations.last === hello)
        // Clicking away from a selected mark only deselects it for every click-placing tool.
        for tool in [AnnotationTool.text, .number, .pointer, .pen] {
            editor.testState.tool = .annotate(tool)
            canvas.select(hello!)
            let count = canvas.annotations.count
            clickThroughWindow(CGPoint(x: 600, y: 120))
            check("\(tool.rawValue): clicking away from a selection only deselects it", !canvas.hasSelection && !canvas.isEditingText && canvas.annotations.count == count)
            // Double-clicking text while another tool is active, then clicking away, only finishes editing.
            if tool != .text {
                clickThroughWindow(CGPoint(x: hello!.bounds.midX, y: hello!.bounds.midY), clicks: 2)
                let wasEditing = canvas.isEditingText
                clickThroughWindow(CGPoint(x: 600, y: 120))
                check("\(tool.rawValue): clicking away from edited text does not place a mark", wasEditing && !canvas.isEditingText && canvas.annotations.count == count)
            }
        }
        editor.testState.tool = .annotate(.text)
        draw(editor, [CGPoint(x: 600, y: 300)])
        canvas.testTyping?.insertText("A\n\n", replacementRange: NSRange(location: 0, length: 0))
        editor.testState.color = Color(nsColor: .systemGreen)
        editor.testState.tool = .annotate(.arrow)
        let last = canvas.annotations.last as? TextAnnotation
        check("another tool finishes, too", !canvas.isEditingText && last?.text == "A" && last.map { $0.color.usingColorSpace(.sRGB)!.greenComponent > 0.6 } == true)
        let saved = canvas.annotations.compactMap(AnnotationStore.encode).compactMap(AnnotationStore.decode)
        check("lines are kept when saved", (saved.first { ($0 as? TextAnnotation)?.text == "Check in\nafter 3 pm" })?.bounds == before)
        editor.window?.close()

        // A tall page is seen from far away.
        let tall = open(NSImage(cgImage: Self.canvas(1000, 6000) { $0.setFillColor(.white); $0.fill(CGRect(x: 0, y: 0, width: 1000, height: 6000)) }, size: NSSize(width: 1000, height: 6000)), nil)
        let page = tall.testCanvas
        check("everything starts larger on a tall page", page.markScale == 2.5 && page.currentStrokeWidth == 7.5 && page.currentArrowHeadLength == 45)
        tall.testState.tool = .annotate(.number)
        draw(tall, [CGPoint(x: 500, y: 3000)])
        let large = page.annotations.last as? NumberAnnotation
        check("numbers, too", large?.badgeRect.width == 70)
        let kept = large.flatMap { AnnotationStore.encode($0) }.flatMap(AnnotationStore.decode) as? NumberAnnotation
        check("their size is kept", kept?.badgeRect == large?.badgeRect && (large?.duplicated() as? NumberAnnotation)?.badgeRect.width == 70)
        tall.testState.tool = .annotate(.text)
        draw(tall, [CGPoint(x: 200, y: 1000)])
        check("and text", page.testTypedText?.fontSize == 40)
        tall.window?.close()
        check("normal pictures stay as they are", canvas.markScale == 1)
    }

    private static func keysInTheEditor(_ open: (NSImage?, URL?) -> EditorWindowController) {
        let editor = open(nil, nil), canvas = editor.testCanvas
        // A Russian keyboard: other letters, the same keys. What they are for
        // depends on the Latin keyboard of this Mac.
        for (letter, code) in [("\u{0437}", kVK_ANSI_P), ("\u{043A}", kVK_ANSI_R), ("\u{0442}", kVK_ANSI_N)] {
            let event = key(letter, code), tool = AnnotationTool.tool(forKey: KeyNames.latin(event))
            editor.testState.tool = .crop
            let used = editor.testKey(event)
            check("the key \(letter) works", tool == nil || used && editor.testState.tool == .annotate(tool!), "\(KeyNames.latin(event))")
        }
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 10, y: 10, width: 50, height: 50), color: .systemRed, strokeWidth: 3))
        let undo = key("\u{044F}", kVK_ANSI_Z, .command)
        if KeyNames.latin(undo) == "z" { check("Command keys, too", editor.testKey(undo) && canvas.annotations.isEmpty) }
        check("minus on a French keyboard is not a 6", editor.testKey(key("-", kVK_ANSI_6, .command)))

        // Plain Delete is for the mark, Command-Delete for the screenshot.
        var deleted = 0
        check("without Recents there is nothing to delete", editor.testKey(key("\u{7F}", kVK_Delete, .command)) && canvas.window != nil)
        editor.onDelete = { deleted += 1 }
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 10, y: 10, width: 50, height: 50), color: .systemRed, strokeWidth: 3))
        canvas.selectAll()
        _ = editor.testKey(key("\u{7F}", kVK_Delete))
        check("Delete only removes the mark", canvas.annotations.isEmpty && deleted == 0)
        editor.window?.close()

        let file = TestRun.folder.appendingPathComponent("delete-\(UUID().uuidString).captura")
        let bad = open(nil, file)
        var previews = 0
        bad.onDelete = { deleted += 1 }
        bad.onExportPreview = { _ in previews += 1 }
        bad.testCanvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 10, y: 10, width: 50, height: 50), color: .systemRed, strokeWidth: 3))
        _ = bad.testKey(key("\u{7F}", kVK_Delete, .command))
        check("Command-Delete throws the finished screenshot away", deleted == 1 && previews == 1 && bad.window?.isVisible == false)
    }

    private static func spoken(_ open: (NSImage?, URL?) -> EditorWindowController) {
        let editor = open(nil, nil), canvas = editor.testCanvas
        canvas.addAnnotations([
            BlurAnnotation(bounds: CGRect(x: 50, y: 50, width: 100, height: 40)),
            ArrowAnnotation(start: CGPoint(x: 200, y: 100), end: CGPoint(x: 300, y: 200), color: .systemRed, strokeWidth: 3),
            TextAnnotation(origin: CGPoint(x: 100, y: 300), text: "Check in\nafter 3 pm", color: .systemRed),
            NumberAnnotation(target: CGPoint(x: 500, y: 200), badgeCenter: CGPoint(x: 540, y: 240), number: 2, color: .systemRed),
        ])
        func elements() -> [PaintedElement] { (canvas.accessibilityChildren() ?? []).compactMap { $0 as? PaintedElement } }
        let names = elements().map { $0.accessibilityLabel() ?? "" }
        check("marks have names for VoiceOver", names == ["Cover", "Arrow", "Text: Check in after 3 pm", "Number 2"], "\(names)")
        let frame = elements()[0].accessibilityFrame(), expected = editor.window!.convertToScreen(canvas.convert(CGRect(x: 50, y: 50, width: 100, height: 40), to: nil))
        check("and a place on the screen", frame == expected && frame.width > 0, "\(frame)")
        check("VoiceOver finds the picture in the window", canvas.enclosingScrollView?.accessibilityChildren()?.contains { ($0 as? NSView) === canvas } == true)
        check("they stay the same elements", zip(elements(), elements()).allSatisfy { $0 === $1 })
        check("one can be selected", elements()[1].accessibilityPerformPress() && canvas.annotations[1].isSelected && elements()[1].isAccessibilitySelected())
        check("and deleted", elements()[0].accessibilityPerformDelete() && canvas.annotations.count == 3 && elements().count == 3)
        canvas.performUndo()
        check("with undo", elements().count == 4)
        let actions = elements()[1].accessibilityCustomActions()?.map(\.name) ?? []
        check("both are offered", actions == ["Select", "Delete"])
        editor.previewCropSelection()
        let buttons = elements()
        check("the buttons of the crop are buttons", buttons.map { $0.accessibilityLabel() ?? "" } == ["Cancel", "Crop"] && buttons.allSatisfy { $0.accessibilityRole() == .button && $0.accessibilityFrame().width > 0 })
        _ = buttons.last?.accessibilityPerformPress()
        check("Crop crops", canvas.image.size == NSSize(width: 440, height: 250), "\(canvas.image.size)")
        editor.window?.close()
    }

    // MARK: - Joined pictures

    private static func joining(_ preferences: Preferences) async {
        // Four colors, so it can be seen what is where.
        func plain(_ size: NSSize, _ hex: Int, density: CGFloat = 2) -> NSImage {
            NSImage(cgImage: Self.canvas(Int(size.width * density), Int(size.height * density)) { context in
                context.setFillColor(Design.hex(hex).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 5000, height: 5000))
            }, size: size)
        }
        func color(_ image: NSImage, _ x: CGFloat, _ y: CGFloat) -> Int {
            let image2 = cgImage(image), scale = CGFloat(image2.width) / image.size.width
            guard let part = image2.cropping(to: CGRect(x: (x * scale).rounded(.down), y: CGFloat(image2.height) - 1 - (y * scale).rounded(.down), width: 1, height: 1)) else { return -1 }
            let data = pixels(part)
            return Int(data[0]) << 16 | Int(data[1]) << 8 | Int(data[2])
        }
        let green = plain(NSSize(width: 400, height: 300), 0x20A040), blue = plain(NSSize(width: 200, height: 100), 0x2040C0, density: 1), white = 0x20A040
        let canvas = EditorCanvasView(image: green)
        let arrow = ArrowAnnotation(start: CGPoint(x: 40, y: 40), end: CGPoint(x: 200, y: 100), color: .systemRed, strokeWidth: 3)
        canvas.addAnnotation(arrow)
        canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 300, y: 200, width: 60, height: 60), color: .black))
        let alone = cgImage(canvas.renderFinalImage())
        for (side, size, origin, middle) in [
            (EditorCanvasView.Side.right, NSSize(width: 616, height: 300), CGPoint.zero, CGPoint(x: 516, y: 250)),
            (.left, NSSize(width: 616, height: 300), CGPoint(x: 216, y: 0), CGPoint(x: 100, y: 250)),
            (.top, NSSize(width: 400, height: 416), .zero, CGPoint(x: 100, y: 366)),
            (.bottom, NSSize(width: 400, height: 416), CGPoint(x: 0, y: 116), CGPoint(x: 100, y: 50)),
        ] {
            check("\(side): the pictures are joined", canvas.join(blue, at: side) && canvas.image.size == size && cgImage(canvas.image).width == Int(size.width) * 2, "\(canvas.image.size)")
            check("\(side): the new one is there", color(canvas.image, middle.x, middle.y) == 0x2040C0, String(format: "%06X", color(canvas.image, middle.x, middle.y)))
            check("\(side): the gap has the color of the edge", color(canvas.image, side == .right ? 408 : side == .left ? 208 : 300, side == .top ? 308 : side == .bottom ? 108 : 290) == white)
            let part = cgImage(canvas.renderFinalImage()).cropping(to: CGRect(x: origin.x * 2, y: (size.height - origin.y - 300) * 2, width: 800, height: 600))!
            check("\(side): the old one and its marks did not change", meanError(part, alone) == 0)
            canvas.performUndo()
            check("\(side): undo brings the old one back", canvas.image === green && canvas.capture === green && arrow.startPoint == CGPoint(x: 40, y: 40) && meanError(cgImage(canvas.renderFinalImage()), alone) == 0)
        }
        canvas.performRedo()
        check("redo joins again", canvas.image.size.height == 416 && arrow.startPoint == CGPoint(x: 40, y: 156))
        canvas.performUndo()
        check("only as large as a Mac can take", !canvas.join(NSImage(size: NSSize(width: 40_000, height: 10), flipped: false) { _ in true }, at: .right) && canvas.image === green)
        check("the side goes by the nearest edge", [CGPoint(x: 10, y: 150), CGPoint(x: 200, y: 290), CGPoint(x: 200, y: 10), CGPoint(x: 200, y: 150), CGPoint(x: 390, y: 150), CGPoint(x: -50, y: 150)].map(canvas.side) == [.left, .top, .bottom, .right, .right, .left])

        // What a crop cut off stays away.
        canvas.addAnnotation(LineAnnotation(start: CGPoint(x: 350, y: 20), end: CGPoint(x: 390, y: 20), color: .systemRed, strokeWidth: 4))
        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 0, y: 0, width: 320, height: 300))
        canvas.applyCrop()
        _ = canvas.join(blue, at: .right)
        check("marks beside a crop do not come back", canvas.annotations.count == 2 && canvas.annotations.last?.bounds.maxX == 320 && canvas.renderFinalImage().size == NSSize(width: 536, height: 300), "\(canvas.annotations.count) \(canvas.renderFinalImage().size)")
        canvas.performUndo()
        canvas.performUndo()
        check("undo does bring them back", canvas.annotations.count == 3 && canvas.image === green && canvas.annotations[1].bounds.maxX == 360)

        // A strip that is left of a large blur stays as strong as it was.
        let strong = EditorCanvasView(image: green)
        strong.addAnnotation(BlurAnnotation(bounds: CGRect(x: 20, y: 100, width: 360, height: 110)))
        strong.mode = .crop
        strong.setCropSelection(CGRect(x: 0, y: 140, width: 400, height: 40))
        strong.applyCrop()
        _ = strong.join(blue, at: .right)
        let strip = strong.annotations.first as? BlurAnnotation
        check("a blur that was cut stays as strong", strip?.bounds.height == 40 && strip?.blockSize == 44, "\(strip?.bounds ?? .zero) \(strip?.blockSize ?? 0)")

        // From the clipboard, and into Recents.
        let previous = Clipboard.pasteboard, board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        Clipboard.pasteboard = board
        defer { Clipboard.pasteboard = previous; board.releaseGlobally() }
        let history = HistoryService()
        guard let older = history.record(Capture(image: green, source: "First", shadowMargin: 40)) else { return check("recorded", false) }
        check("the margin is known before the file is there", history.shadowMargin(of: older) == 40)
        try? await Task.sleep(for: .seconds(1.1)) // dates of files are compared
        let newer = history.record(Capture(image: blue, source: "Second"))
        await wait { FileManager.default.fileExists(atPath: newer?.url.path ?? "") && history.shadowMargin(of: older) == 40 }
        func open(_ item: HistoryItem) -> EditorWindowController {
            let editor = EditorWindowController(
                image: history.image(for: item)!, ocrService: OCRService(), preferences: preferences,
                documentURL: history.documentURL(for: item), shadowMargin: history.shadowMargin(of: item), copiesOnOpen: false
            )
            editor.onExportPreview = { history.updateThumbnail(forCaptureAt: item.url, from: $0) }
            editor.onCaptureChanged = { history.replacePicture(of: item, with: $0, shadowMargin: $1) }
            editor.isKept = { history.items.contains { $0.id == item.id } }
            return editor
        }
        func date(_ item: HistoryItem) -> Date? { try? FileManager.default.attributesOfItem(atPath: item.url.path)[.modificationDate] as? Date }
        let original = try? Data(contentsOf: older.url), taken = date(older)
        let first = open(older), paste = key("v", kVK_ANSI_V, .command)
        board.clearContents()
        board.setString("words", forType: .string)
        _ = first.testKey(paste)
        check("words are not a picture", first.testCanvas.image.size == green.size && first.testState.toast?.message == "There is no picture to paste")
        Clipboard.copy(plain(NSSize(width: 150, height: 300), 0xC04020), options: .init())
        _ = first.testKey(paste)
        check("a copied picture can be pasted", first.testCanvas.image.size == NSSize(width: 566, height: 300) && first.testCanvas.shadowMargin == 0, "\(first.testCanvas.image.size)")
        first.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 430, y: 100, width: 100, height: 100), color: .black))
        await wait { (try? Data(contentsOf: older.url)) != original }
        check("it is kept while the editor is open", history.image(for: older)?.size == NSSize(width: 566, height: 300))
        first.window?.close()
        let second = open(older)
        check("a joined picture can be opened again", second.testCanvas.image.size == NSSize(width: 566, height: 300) && color(second.testCanvas.image, 500, 50) == 0xC04020 && second.testCanvas.annotations.first?.bounds.minX == 430)
        check("without the margin of a window", history.shadowMargin(of: older) == 0)
        check("it keeps its place in Recents", taken != nil && abs(date(older)!.timeIntervalSince(taken!)) < 0.01, "\(taken?.timeIntervalSince1970 ?? 0) \(date(older)?.timeIntervalSince1970 ?? 0)")
        check("nothing is left beside it", (try? FileManager.default.contentsOfDirectory(atPath: older.url.deletingLastPathComponent().path))?.contains { $0.hasPrefix(".First") || $0.contains("First") && !$0.hasSuffix(".png") && !$0.hasSuffix(".captura") } == false)
        let shared = history.exportURL(for: older).flatMap(NSImage.init(contentsOf:))
        check("dragging it out gives both pictures", shared.map { color($0, 450, 150) } == 0 && shared?.size.width == 566, "\(shared?.size ?? .zero)")
        // A crop of it, and another picture on the left of that.
        second.testCanvas.mode = .crop
        second.testCanvas.setCropSelection(CGRect(x: 366, y: 0, width: 200, height: 300))
        second.testCanvas.applyCrop()
        second.join(blue, at: .left)
        second.window?.close() // at once: the file is still being made
        await EditorWindowController.stored(documentURL: history.documentURL(for: older))
        let third = open(older)
        check("also when it is closed at once", third.testCanvas.image.size == NSSize(width: 416, height: 300) && color(third.testCanvas.image, 100, 250) == 0x2040C0 && third.testCanvas.annotations.first?.bounds == CGRect(x: 280, y: 100, width: 100, height: 100), "\(third.testCanvas.image.size) \(third.testCanvas.annotations.map(\.bounds))")

        // Undo after it was written writes the old one again.
        third.join(blue, at: .bottom)
        await wait { history.image(for: older)?.size.height == 416 }
        let written = history.image(for: older)?.size
        third.testCanvas.performUndo()
        third.window?.close()
        await EditorWindowController.stored(documentURL: history.documentURL(for: older))
        check("undo also counts for Recents", written?.height == 416 && history.image(for: older)?.size == NSSize(width: 416, height: 300), "\(written ?? .zero) \(history.image(for: older)?.size ?? .zero)")

        // Faster than the first file is written.
        guard let quick = history.record(Capture(image: green, source: "Quick", shadowMargin: 40)) else { return }
        let fast = open(quick)
        fast.join(blue, at: .right)
        fast.window?.close()
        try? await Task.sleep(for: .seconds(1))
        check("the first file does not come back over it", history.image(for: quick)?.size.width == 616 && history.shadowMargin(of: quick) == 0 && history.items.contains { $0.id == quick.id })

        // A cut-out subject: trimmed and see-through, on a capture that stays whole.
        guard let cut = history.record(Capture(image: green, source: "Cut", shadowMargin: 40)) else { return }
        await wait { history.shadowMargin(of: cut) == 40 }
        let lift = open(cut)
        lift.testCanvas.applyImageTransition(to: NSImage(cgImage: Self.canvas(200, 200, alpha: true) { $0.fillEllipse(in: CGRect(x: 50, y: 50, width: 100, height: 100)) }, size: NSSize(width: 100, height: 100)), shiftingAnnotationsBy: CGPoint(x: 150, y: 100))
        lift.join(blue, at: .right)
        let flat = lift.testCanvas.image.size, isOpaque = !lift.testCanvas.imageHasTransparency
        lift.window?.close()
        await EditorWindowController.stored(documentURL: history.documentURL(for: cut))
        let whole = open(cut)
        check("a cut-out can be joined and opened again", flat == NSSize(width: 316, height: 100) && isOpaque && whole.testCanvas.image.size == flat && whole.testCanvas.frameOrigin == .zero && whole.testCanvas.shadowMargin == 0, "\(flat) \(whole.testCanvas.image.size)")
        whole.window?.close()

        // Dropped files, and what is not a picture.
        let photo = TestRun.folder.appendingPathComponent("photo.png"), note = TestRun.folder.appendingPathComponent("note.txt")
        try? ImageEncoder.losslessPNG(for: cgImage(blue), pointSize: blue.size)?.write(to: photo)
        try? Data("note".utf8).write(to: note)
        board.clearContents()
        board.writeObjects([photo as NSURL])
        check("a picture file can be dropped", EditorWindowController.picture(on: board)?.size == blue.size)
        board.clearContents()
        board.writeObjects([note as NSURL])
        check("another file cannot", EditorWindowController.picture(on: board) == nil)

        // The drop itself, without a mouse.
        let target = EditorWindowController(image: green, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        target.window?.layoutIfNeeded()
        let view = target.testCanvas
        guard let scroll = view.enclosingScrollView else { return check("the canvas is in the window", false) }
        let drag = FakeDrag(board: board, location: view.convert(CGPoint(x: 5, y: 150), to: nil))
        check("the note is refused", scroll.draggingEntered(drag).isEmpty && view.landing == nil && !scroll.performDragOperation(drag))
        board.clearContents()
        board.writeObjects([photo as NSURL])
        check("the picture is welcome, on the left", scroll.draggingEntered(drag) == .copy && view.landing?.side == .left)
        drag.draggingLocation = view.convert(CGPoint(x: 200, y: 295), to: nil)
        check("the frame follows the pointer", scroll.draggingUpdated(drag) == .copy && view.landing?.side == .top)
        scroll.draggingExited(drag)
        check("and goes with it", view.landing == nil)
        _ = scroll.draggingEntered(drag)
        check("dropping it joins it on top", scroll.performDragOperation(drag) && view.image.size == NSSize(width: 400, height: 416) && view.landing == nil)
        target.window?.close()

        // Thrown away before its file was written.
        guard let gone = history.record(Capture(image: green, source: "Gone")) else { return }
        history.delete(gone)
        try? await Task.sleep(for: .seconds(1))
        check("what was thrown away stays away", !FileManager.default.fileExists(atPath: gone.url.path))

        // Thrown away in Recents while its editor is open.
        let left = open(cut)
        left.join(blue, at: .right)
        left.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 10, y: 10, width: 50, height: 50)))
        history.delete(cut)
        check("a deleted picture is not written again", !history.replacePicture(of: cut, with: Data([1]), shadowMargin: 0))
        left.window?.close()
        await RunningWrites.finish()
        check("not by its editor either", !FileManager.default.fileExists(atPath: cut.url.path) && !FileManager.default.fileExists(atPath: history.documentURL(for: cut).path))
    }

    private static func recordingFiles() async {
        let manager = FileManager.default
        let folder = TestRun.folder.appendingPathComponent("captura-files", isDirectory: true)
        try? manager.removeItem(at: folder)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Clip.mp4"), other = folder.appendingPathComponent("Other.mp4")
        try? Data("video".utf8).write(to: video)
        try? Data("old".utf8).write(to: other)

        try? RecordingWindowController.copy(video, to: folder.appendingPathComponent("clip.MP4"))
        check("saving a recording onto itself keeps it", (try? Data(contentsOf: video)) == Data("video".utf8))
        try? RecordingWindowController.copy(video, to: other)
        check("saving a copy replaces the old file", (try? Data(contentsOf: other)) == Data("video".utf8))
        try? RecordingWindowController.copy(folder.appendingPathComponent("missing.mp4"), to: other)
        check("a failed copy keeps the old file", (try? Data(contentsOf: other)) == Data("video".utf8))

        let raw = folder.appendingPathComponent("live.mov")
        try? Data("not finished".utf8).write(to: raw)
        let lock = RecordingFiles.Lock(raw)
        check("a recording can be locked", lock != nil)
        let taken = await RecordingFiles.recoverLeftover(raw, in: folder)
        check("another Captura leaves a live recording alone", taken == nil && manager.fileExists(atPath: raw.path))
        lock?.release()

        let gone = URL(fileURLWithPath: "/Volumes/captura-not-mounted/Videos")
        let sample = folder.appendingPathComponent("raw.mov")
        try? Data("raw".utf8).write(to: sample)
        let saved = try? await RecordingFiles.finish(raw: sample, in: gone)
        check("an unplugged drive does not lose the recording", saved.map { manager.fileExists(atPath: $0.path) } ?? false, saved?.deletingLastPathComponent().lastPathComponent ?? "lost")
        if let saved { try? manager.removeItem(at: saved) }
    }

    private static func gifWriter() {
        let file = TestRun.folder.appendingPathComponent("captura-regression.gif")
        defer { try? FileManager.default.removeItem(at: file) }
        let width = 320, height = 200
        func frame(_ step: Int) -> CGImage {
            canvas(width, height) { context in
                NSGradient(colors: [.systemTeal, .systemPurple, .systemOrange])!.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: 30)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 20 + step * 30, y: 60, width: 40, height: 40))
            }
        }
        do {
            let writer = try GIFWriter(url: file, width: width, height: height)
            for step in 0..<8 {
                var data = pixels(frame(step))
                for i in stride(from: 0, to: data.count, by: 4) { data.swapAt(i, i + 2) }
                try writer.add(data, atHundredths: step * 10)
            }
            try writer.finish(atHundredths: 100)
        } catch { check("GIF writes", false, "\(error)"); return }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { check("GIF opens", false); return }
        check("GIF has every frame", CGImageSourceGetCount(source) == 8)
        let errors = (0..<8).compactMap { i in CGImageSourceCreateImageAtIndex(source, i, nil).map { meanError($0, frame(i)) } }
        check("GIF frames look right", errors.count == 8 && errors.max()! < 60, "worst \(Int(errors.max() ?? -1))")
    }

    /// Mac sound and voice arrive as two tracks and must leave as one.
    private static func soundMix() async {
        let folder = TestRun.folder.appendingPathComponent("captura-mix", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let raw = folder.appendingPathComponent("raw.mov")
            let writer = try AVAssetWriter(outputURL: raw, fileType: .mov)
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 200,
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 200,
            ])
            writer.add(video)
            let sounds = (0..<2).map { _ in
                AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
                ])
            }
            sounds.forEach(writer.add)
            for input in [video] + sounds { input.expectsMediaDataInRealTime = true }
            guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
            writer.startSession(atSourceTime: .zero)
            for step in 0..<20 {
                let time = CMTime(value: CMTimeValue(step), timescale: 10)
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                try await ready(video, writer)
                adaptor.append(buffer!, withPresentationTime: time)
                for (index, input) in sounds.enumerated() {
                    try await ready(input, writer)
                    input.append(try tone(index == 0 ? 440 : 1_000, at: time))
                }
            }
            video.markAsFinished()
            sounds.forEach { $0.markAsFinished() }
            await writer.finishWriting()
            let result = try await RecordingFiles.finish(raw: raw, in: folder)
            let asset = AVURLAsset(url: result)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let length = try await asset.load(.duration).seconds
            check("voice and Mac sound become one track", tracks.count == 1 && result.pathExtension == "mp4", "\(tracks.count) tracks, \(result.lastPathComponent)")
            check("mixing keeps the length", abs(length - 2) < 0.2, String(format: "%.2f s", length))
            check("the raw file is cleaned up", !FileManager.default.fileExists(atPath: raw.path))
        } catch { check("sound mix", false, "\(error)") }
    }

    private static func ready(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) async throws {
        for _ in 0..<400 {
            guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
            if input.isReadyForMoreMediaData { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw RecordingError.writer(nil)
    }

    /// A tenth of a second of a sine wave.
    private static func tone(_ pitch: Double, at time: CMTime) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for i in 0..<4_800 { buffer.floatChannelData![0][i] = Float(sin(Double(i) / 48_000 * pitch * 2 * .pi) * 0.3) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: 4_800, presentationTimeStamp: time,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        CMSampleBufferSetDataBufferFromAudioBufferList(
            sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList
        )
        return sample!
    }

    // MARK: - Recording

    /// `part` runs one scenario, so they can run side by side.
    static func runRecording(_ part: String) async -> Bool {
        failures = 0
        guard let screen = NSScreen.main else { return false }
        let folder = TestRun.folder.appendingPathComponent("captura-recording-\(part)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        // Something that moves, so there are frames to record. In its own
        // process this window would be excluded, so the area is the display.
        let region = SelectedRegion(localRect: NSRect(x: 100, y: 100, width: 601, height: 401), on: screen)
        do {
            switch part {
            case "pause":
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                try await recorder.start(.region(region))
                try await Task.sleep(for: .seconds(2))
                recorder.pause()
                try await Task.sleep(for: .seconds(3))
                recorder.resume()
                async let looked = recorder.lookAgain()
                try await Task.sleep(for: .seconds(2))
                let length = try await recorder.stop()
                check("new windows can join a running recording", await looked)
                check("pauses are left out", abs(length - 4) < 0.6, String(format: "%.2f s", length))
                let file = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder)
                try await inspect(file, length: length, sounds: 0)
            case "window":
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                let id = list.first { info in
                    info[kCGWindowLayer as String] as? Int == 0
                        && ((info[kCGWindowBounds as String] as? [String: CGFloat])?["Width"] ?? 0) > 300
                }?[kCGWindowNumber as String] as? CGWindowID
                guard let id else { check("a window to record", false); break }
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                try await recorder.start(.window(id))
                try await Task.sleep(for: .seconds(3))
                let length = try await recorder.stop()
                try await inspect(try await RecordingFiles.finish(raw: recorder.rawURL, in: folder), length: length, sounds: 0)
                let missing = ScreenRecorder(rawURL: try raw("missing"), settings: RecordingSettings())
                let refused = (try? await missing.start(.window(.max))) == nil
                check("a window that is gone is refused", refused)
            case "sound":
                var settings = RecordingSettings()
                settings.systemAudio = true
                // Never the real microphone: it lights the orange dot. The voice
                // is tested with made-up sound in `RecordingTests`.
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: settings)
                try await recorder.start(.screen(screen.displayID))
                try await Task.sleep(for: .seconds(4))
                let length = try await recorder.stop()
                let file = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder)
                try await inspect(file, length: length, sounds: 1)
                check("no sound is dropped", recorder.droppedSounds == 0, "\(recorder.droppedSounds) buffers")
                let gif = try await GIFExporter.export(AVURLAsset(url: file), named: "test", in: folder) { _ in }
                check("GIF export", (CGImageSourceCreateWithURL(gif as CFURL, nil).map(CGImageSourceGetCount) ?? 0) > 0,
                      "\(RecordingWindowController.fileSize(gif)) from \(RecordingWindowController.fileSize(file))")
            case "crash":
                // Never stopped: what is on disk now is what a crash leaves.
                // An area where nothing moves is the hard case: a few points
                // of the screen's corner.
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                let still = SelectedRegion(localRect: NSRect(x: 0, y: 0, width: 40, height: 40), on: screen)
                try await recorder.start(.region(still))
                try await Task.sleep(for: .seconds(13))
                let copy = recorder.rawURL.deletingLastPathComponent().appendingPathComponent("test-crash-copy.mov")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: recorder.rawURL, to: copy)
                await recorder.cancel()
                let saved = await RecordingFiles.recover(copy, in: folder)
                check("a crashed recording can be recovered", saved != nil)
                if let saved {
                    let length = try await AVURLAsset(url: saved).load(.duration).seconds
                    check("most of it is there", length > 6, String(format: "%.1f of 13 s", length))
                }
                check("cancel deletes the file", !FileManager.default.fileExists(atPath: recorder.rawURL.path))
            case "zoom": failures += await ZoomTests.run()
            case "edit": failures += await VideoEditTests.run()
            case "pieces": failures += await PiecesTests.run(.changes)
            case "cuts": failures += await PiecesTests.run(.cuts)
            case "ahead": failures += await PiecesTests.run(.ahead)
            case "time": failures += await VideoTimeTests.run()
            case "person": failures += await FaceTests.run()
            case "look": failures += try await RecordingTests.look(made(folder))
            case "privacy": failures += try await RecordingTests.privacy(made(folder))
            default:
                return false
            }
        } catch {
            check("recording \(part)", false, "\(error)")
        }
        if !CommandLine.arguments.contains("--keep") { try? FileManager.default.removeItem(at: folder) }
        print("recording \(part): \(failures) failed")
        return failures == 0
    }

    /// The whole recording feature as a person would use it, driven from the
    /// inside: bar, countdown, pause, stop, player window, Trash. Pictures of
    /// each step go to `folder`.
    static func runFlow(_ state: AppState, folder: URL) async -> Bool {
        failures = 0
        guard let screen = NSScreen.main else { return false }
        let region = SelectedRegion(localRect: NSRect(x: 200, y: 300, width: 700, height: 420), on: screen)
        var saved: URL?
        func picture(_ name: String) async {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { return }
            // Only Captura's own windows: nobody else's screen content.
            let mine = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
            let config = CaptureService.screenshotConfiguration()
            config.width = display.width * 2
            config.height = display.height * 2
            config.backgroundColor = backdrop
            guard let image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, including: mine), configuration: config
            ) else { return }
            try? ImageEncoder.losslessPNG(for: image, pointSize: CGSize(width: display.width, height: display.height))?
                .write(to: folder.appendingPathComponent("\(name).png"))
        }
        func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        RecordingController.begin(target: .region(region), preferences: state.preferences) { url, _, _ in saved = url }
        await wait(0.8); await picture("1-bar")
        check("captures wait while the bar is up", RecordingController.isPreparing)
        RecordingController.testRecord()
        await wait(1.2); await picture("2-countdown")
        await wait(3.5); await picture("3-recording")
        check("recording started", RecordingController.isRecording)
        RecordingController.testPause()
        await wait(1); await picture("4-paused")
        RecordingController.testPause()
        await wait(1)
        RecordingController.shortcutPressed()
        for _ in 0..<40 where saved == nil { await wait(0.1) }
        check("the recording was saved", saved.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        check("nothing is left running", RecordingController.active == nil)
        guard let saved else { return false }
        await state.historyService.addRecording(saved)
        check("it shows in Recents", state.historyService.items.first?.isRecording == true)
        state.openRecording(saved)
        await wait(1.5); await picture("5-player")
        if let item = state.historyService.items.first(where: { $0.url == saved }) { state.historyService.delete(item) }
        await wait(0.7)
        check("deleting moves it to the Trash", !FileManager.default.fileExists(atPath: saved.path))
        state.showPreferences()
        await wait(0.8); await picture("6-settings")
        RecordingController.begin(target: .screen(screen.displayID), preferences: preferencesWithoutCountdown(state.preferences)) { _, _, _ in }
        RecordingController.testRecord()
        await wait(1.5)
        RecordingController.testDiscard()
        for _ in 0..<40 where RecordingController.active != nil { await wait(0.1) }
        state.preferences.recordCountdown = true
        let left = (try? FileManager.default.contentsOfDirectory(atPath: RecordingFiles.workingDirectory.path)) ?? []
        check("a deleted recording goes to the Trash", !left.contains { $0.contains("(deleted)") } && RecordingController.active == nil)
        for window in NSApp.windows where window.styleMask.contains(.titled) { window.close() }
        await wait(0.5)

        // The menu panel, in a plain window, and the editor.
        let menu = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 272, height: 480), styleMask: .borderless, backing: .buffered, defer: false)
        menu.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: MenuBarView().environmentObject(state).background(.regularMaterial))
        menu.contentView = hosting
        menu.setContentSize(hosting.fittingSize)
        menu.orderFrontRegardless()
        await wait(0.6); await picture("7-menu")
        menu.orderOut(nil)

        let editor = EditorWindowController(
            image: NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500)),
            ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false
        )
        editor.showWindow(nil)
        editor.testCanvas.addAnnotations([
            ArrowAnnotation(start: CGPoint(x: 600, y: 120), end: CGPoint(x: 420, y: 260), color: .systemRed, strokeWidth: 4),
            BlurAnnotation(bounds: CGRect(x: 60, y: 320, width: 260, height: 90)),
            NumberAnnotation(target: CGPoint(x: 300, y: 200), badgeCenter: CGPoint(x: 340, y: 240), number: 1, color: .systemRed),
        ])
        await wait(1); await picture("8-editor")
        editor.window?.close()
        state.startRecording()
        await wait(0.7); await picture("9-choose")
        CaptureModePicker.hide()
        state.captureService.dismissSelectionUI()
        print("flow: \(failures) failed")
        return failures == 0
    }

    private static func preferencesWithoutCountdown(_ preferences: Preferences) -> Preferences {
        preferences.recordCountdown = false
        return preferences
    }

    /// ScreenCaptureKit does not retain the color it is given.
    private static let backdrop = CGColor(gray: 0.55, alpha: 1)

    private static func made(_ folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func raw(_ part: String) throws -> URL {
        let url = try RecordingFiles.newRawURL().deletingLastPathComponent().appendingPathComponent("test-\(part).mov")
        try? FileManager.default.removeItem(at: url)
        return url
    }

    private static func inspect(_ file: URL, length: TimeInterval, sounds: Int) async throws {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        check("the file has the full length", abs(duration - length) < 0.25, String(format: "%.2f of %.2f s", duration, length))
        check("it is an MP4", file.pathExtension == "mp4")
        let video = try await asset.loadTracks(withMediaType: .video)
        let size = try await video.first?.load(.naturalSize) ?? .zero
        check("size is even", Int(size.width) % 2 == 0 && Int(size.height) % 2 == 0 && size.width > 0, "\(Int(size.width))x\(Int(size.height)), \(RecordingWindowController.fileSize(file))")
        check("one sound track at most", try await asset.loadTracks(withMediaType: .audio).count == sounds)
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: CMTime(seconds: duration * 0.8, preferredTimescale: 600)).image
        check("frames can be read near the end", frame.width > 0)
    }
}

/// A picture held over a window, for the tests.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingLocation: NSPoint

    init(board: NSPasteboard, location: NSPoint) {
        draggingPasteboard = board
        draggingLocation = location
    }

    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask = NSDragOperation.every
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

extension OCRService {
    /// Only the accurate reading, however long it takes, nothing when it fails.
    func recognizeText(in image: NSImage) async -> [RecognizedTextBlock] { (try? await lines(in: image, patience: .seconds(120))) ?? [] }
}
#endif
