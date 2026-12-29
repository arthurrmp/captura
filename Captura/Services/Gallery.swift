#if DEBUG
import AppKit
import AVFoundation
import Carbon
import ScreenCaptureKit
import SwiftUI

/// Photographs every screen of the app: `--preview-gallery <folder>
/// [--light] [--only name,name]`. Used to review the design and to compare it before and
/// after a change.
///
/// It must not disturb whoever is using the Mac: all windows are kept behind
/// the desktop picture, nothing takes focus, and only Captura's own windows
/// end up in the pictures. Made-up content stands in for real captures.
@MainActor
enum Gallery {
    private static var folder = URL(fileURLWithPath: "/tmp")
    private static var backdrop: NSWindow?
    private static var only: Set<String> = []
    private(set) static var isForReadme = false
    fileprivate static let floor = Int(CGWindowLevelForKey(.minimumWindow)) + 10

    static func run(_ state: AppState, folder: URL) async {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let arguments = ProcessInfo.processInfo.arguments
        NSApp.appearance = NSAppearance(named: arguments.contains("--light") ? .aqua : .darkAqua)
        if let index = arguments.firstIndex(of: "--only"), index + 1 < arguments.count {
            only = Set(arguments[index + 1].split(separator: ",").map(String.init))
        }
        if only.contains("real-keys") { return await realKeys(state) }
        if only.contains("real-clicks") { return await realClicks(state) }
        if only.contains("real-menu") { return await realMenu(state) }
        if only.contains("real-lines") { return await realLines() }
        keepWindowsBehindTheDesktop()
        // Only by name, and then nothing else: the pictures of README.md.
        if only.contains("readme") {
            isForReadme = true
            return await readme(state)
        }
        showBackdrop()
        // The overlay must not bring the real screen into the pictures.
        if let screen = NSScreen.main { FrozenScreens.testStill = wallpaper(screen.frame.size).cgImage(forProposedRect: nil, context: nil, hints: nil) }
        SystemShortcuts.test = [:]
        if only.contains("updates") {
            Updates.shared.gallery()
            only = ["settings-general", "menu"]
        }

        for (index, name) in settingsTabs.enumerated() where wants("settings-\(name)") {
            await window("settings-\(name)", settings(state, tab: index), settle: name == "screenshots" ? 4 : 0.9)
        }
        if only.contains("clicks") { await clicks(state) }
        if wants("keys") { await keys(state) }
        if wants("menu") {
            state.historyService.galleryItems(pictures())
            await window("menu", panel(MenuBarView().environmentObject(state), radius: 14))
        }
        if wants("search") { await search(state) }
        for step in 0..<3 where wants("welcome-\(step + 1)") {
            await window("welcome-\(step + 1)", welcome(state, step: step), settle: 2.2)
        }
        if wants("editor") { await editor(state) }
        if wants("covers") { await covers(state) }
        if wants("lift") { await lift(state) }
        if wants("ask") { await ask(state) }
        if wants("words") { await words(state) }
        if wants("marks") { await marks(state) }
        if wants("pencil") { await pencil(state) }
        if wants("look") { await look(state) }
        if wants("scrolling") { await scrolling(state) }
        if wants("popovers") {
            let editorState = EditorState()
            editorState.backdropImage = SamplePicture.page
            editorState.background = CaptureBackground.presets[3]
            await window("popover-color", panel(ColorSwatchPopover(selection: .constant(Color(nsColor: .systemRed))), radius: 14))
            await window("popover-cover", panel(CoverSwatchPopover(selection: .constant(nil)), radius: 14))
            await window("popover-background", panel(BackgroundPopover(state: editorState), radius: 14))
            editorState.canUndo = true
            await window("popover-pen", panel(PenPalette(state: editorState, scale: 1, undo: {}, close: {}), radius: 14))
            await window("popover-ask", panel(AskPopover(state: editorState, onAsk: { _ in }), radius: 14))
        }
        if wants("crop") {
            let controller = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
            controller.window?.setContentSize(NSSize(width: 1080, height: 700))
            controller.showWindow(nil)
            await wait(0.6)
            controller.previewCropSelection()
            await wait(0.6)
            if let window = controller.window { await picture("crop", around: window.frame.insetBy(dx: -40, dy: -40)) }
            controller.window?.close()
        }
        if wants("loupe") {
            let loupe = LoupeView(frame: NSRect(x: 0, y: 0, width: LoupeView.side, height: LoupeView.height))
            loupe.capturedImage = loupeSample()
            loupe.currentColor = Design.hex(0x2F6670)
            let window = NSWindow(contentRect: loupe.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView = loupe
            await self.window("loupe", window)
        }
        if wants("hud") { await hud() }
        if wants("choose") { await choose(state) }
        if wants("modes") { await modes(state) }
        if wants("aim") { await aim() }
        if wants("glide") { await glide() }
        if only.contains("freeze") { await freeze(state) }
        // Two halves that can run side by side.
        if wants("stage") {
            for (name, hint) in [("rest", nil), ("file", .file), ("window", .window), ("area", .area), ("desktop", .desktop), ("copy", .copy), ("editor", .editor)] as [(String, ScreenshotsHint?)] {
                let view = NSHostingView(rootView: ScreenshotsStage(preferences: state.preferences, lit: hint).environment(\.stageBleed, 0).frame(width: 574))
                let stage = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 574, height: 212), styleMask: .borderless, backing: .buffered, defer: false)
                stage.contentView = view
                await window("stage-\(name)", stage, settle: 1.3)
            }
        }
        if wants("card-use") { await card(looks: false) }
        if wants("card-look") { await card(looks: true) }
        if wants("card-video") { await videoCard(state) }
        if only.contains("card-real") { await realCard(state) }
        if wants("pinned") { await pinned(state) }
        if only.contains("old") { await oldRecents(state) }
        if only.contains("speed") { await speed(state) }
        if wants("recents") { await recents(state) }
        if wants("text") { await text(state) }
        if wants("open") { await open(state) }
        if only.contains("shortcuts") { await shortcuts(state) }
        if only.contains("quit-video") { await quitVideo(state) }
        if only.contains("quit") || only.contains("quit-stuck") { await quit(state) }
        if wants("record") { await record(state) }
        if wants("lights") { await lights(state) }
        if wants("pointer") { await pointer(state) }
        if wants("pointer-sizes") { await pointerSizes(state) }
        if wants("zoom") { await zoom(state) }
        if only.contains("record-use") { await recordingUse(state) }
        if wants("scroll") { await scroll() }
        if wants("player") { await player(state) }
        if wants("video-edit") { await videoEdit(state) }
        if wants("video-time") { await videoTime(state) }
        if wants("video-person") { await videoPerson(state) }
        if only.contains("video-edit-demo") { await videoEditDemo(state) }
        print("gallery: \(folder.path)")
    }

    private static func wants(_ name: String) -> Bool { only.isEmpty || only.contains { name.hasPrefix($0) } }
    private static func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    // MARK: - Windows

    private static let settingsTabs = SettingsPage.allCases.map { "\($0)" }

    private static func settings(_ state: AppState, tab: Int) -> NSWindow {
        PreferencesView.window(state, page: SettingsPage.allCases[tab])
    }

    private static func welcome(_ state: AppState, step: Int) -> NSWindow {
        OnboardingWindow.window(model: OnboardingModel(step: step), preferences: state.preferences) {}
    }

    /// Clicks through the settings window without the real mouse: pages, a
    /// switch (twice, so nothing stays changed) and a choice.
    private static func clicks(_ state: AppState) async {
        let window = PreferencesView.window(state)
        window.orderFrontRegardless()
        await wait(0.6)
        func click(_ x: CGFloat, _ y: CGFloat) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: window.frame.height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(window.sendEvent)
                await wait(0.05)
            }
            await wait(0.4)
        }
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") \(name)") }
        let preferences = state.preferences
        let shadow = preferences.includeWindowShadow, format = preferences.imageFormat
        await click(80, 149) // Screenshots
        await click(300, 484) // the words of "Shadow around windows"
        check("words switch the switch", preferences.includeWindowShadow != shadow)
        await click(722, 484)
        check("the switch switches back", preferences.includeWindowShadow == shadow)
        await click(665, 284) // JPG
        check("a choice is chosen", preferences.imageFormat == .jpg)
        preferences.imageFormat = format
        await click(80, 223) // Shortcuts
        await picture("click-shortcuts", around: window.frame)
        await click(710, 279) // the first shortcut
        await picture("click-recorder", around: window.frame)
        window.orderOut(nil)
    }

    /// Choosing new keys: some that Captura has already, some of macOS, and
    /// what the page says about them.
    private static func keys(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") keys: \(name) \(detail)") }
        let preferences = state.preferences
        // Someone gave "Copy picture of selected area" these keys.
        SystemShortcuts.test = [31: .areaDefault]
        // Somebody who has Captura since before there was one shortcut.
        (preferences.areaHotkey, preferences.windowHotkey, preferences.fullscreenHotkey) = (.earlierArea, .earlierWindow, .earlierScreen)
        defer { preferences.useOneShortcut() }
        for (path, name) in [(\Preferences.areaHotkey, "first"), (\.colorPickerHotkey, "last")] {
            let window = settings(state, tab: 3), before = preferences[keyPath: path]
            window.orderFrontRegardless()
            await wait(0.6)
            func all(_ view: NSView) -> [RecorderNSView] { (view as? RecorderNSView).map { [$0] } ?? view.subviews.flatMap(all) }
            guard let content = window.contentView, let scroll = all(content).first?.enclosingScrollView else { return check("a page with shortcuts", false) }
            func press(_ code: Int, _ flags: NSEvent.ModifierFlags) async {
                guard let field = all(content).first(where: \.isRecording) else { return check("the field listens", false) }
                for (type, flags) in [(NSEvent.EventType.flagsChanged, flags), (.keyDown, flags), (.flagsChanged, [])] {
                    guard let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)
                    ) else { continue }
                    type == .keyDown ? field.keyDown(with: event) : field.flagsChanged(with: event)
                    await wait(0.1)
                }
                await wait(0.5)
            }
            if name == "last" { scroll.documentView?.scroll(NSPoint(x: 0, y: 10_000)); await wait(0.3) }
            let fields = all(content).map { ($0, $0.convert($0.bounds, to: nil).midY) }.sorted { $0.1 > $1.1 }
            guard let field = name == "first" ? fields.first : fields.last else { return check("a field", false) }
            let place = NSPoint(x: window.frame.width - 60, y: field.1)
            // The first click only wakes a window of an app in the background.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp] {
                NSEvent.mouseEvent(
                    with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(window.sendEvent)
                await wait(0.05)
            }
            await wait(0.4)
            check("\(name): a click starts listening", all(content).contains(where: \.isRecording))
            await press(kVK_ANSI_2, [.command, .shift])
            check("\(name): keys of another action are refused", preferences[keyPath: path] == before)
            await picture("keys-\(name)-refused", around: window.frame)
            await press(kVK_ANSI_A, [.shift])
            check("\(name): Shift alone is refused", preferences[keyPath: path] == before)
            if name == "first" { await picture("keys-letter", around: window.frame) }
            await press(kVK_ANSI_S, [.command, .shift])
            check("\(name): the keys of the macOS screenshot are taken", preferences[keyPath: path]?.displayString == "\u{21E7}\u{2318}S" && !all(content).contains(where: \.isRecording))
            await wait(0.4)
            check("\(name): the question is on screen", scroll.contentView.bounds.minY == 0, "\(scroll.contentView.bounds.minY)")
            await picture("keys-\(name)-question", around: window.frame)
            if name == "last" {
                SystemShortcuts.turnOff(SystemShortcuts.conflicts(with: preferences.allHotkeys))
                check("the macOS one is off", SystemShortcuts.conflicts(with: preferences.allHotkeys).isEmpty)
            }
            preferences[keyPath: path] = before
            window.orderOut(nil)
        }
        let spotlight = HotkeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey)), area = preferences.areaHotkey
        SystemShortcuts.test = [64: spotlight]
        preferences.areaHotkey = spotlight
        await window("keys-spotlight", settings(state, tab: 3))
        SystemShortcuts.test = [28: .earlierScreen, 64: spotlight]
        await window("keys-both", settings(state, tab: 3))
        await window("keys-welcome", welcome(state, step: 2), settle: 2.2)
        SystemShortcuts.test = [:]
        preferences.areaHotkey = area
    }

    /// `--only real-keys`: the real thing, with the settings of this Mac. It
    /// takes the front for a moment and presses real keys, so only by name.
    /// The menu as macOS opens it, and a click on the search sign in it: the
    /// keyboard has to be in the field then. Only by name, and not while
    /// somebody uses the Mac, because it takes the keyboard.
    private static func realMenu(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") real menu: \(name) \(detail)") }
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) >= 5 else { return print("SKIP real menu: someone is using the Mac") }
        state.historyService.galleryItems(pictures())
        await wait(1)
        let open = Selector(("_requestExpandedInterfaceSession")), cancel = Selector(("cancel")), front = NSWorkspace.shared.frontmostApplication
        guard let icon = NSApp.windows.first(where: { "\(type(of: $0))" == "NSStatusBarWindow" })?.value(forKey: "statusItem") as? NSObject, icon.responds(to: open) else { return check("there is an icon", false) }
        func sign(in element: NSObject, depth: Int = 0) -> NSObject? {
            if element.value(forKey: "accessibilityLabel") as? String == "Search in Recents" { return element }
            guard depth < 20 else { return nil }
            return (element.value(forKey: "accessibilityChildren") as? [NSObject] ?? []).lazy.compactMap { sign(in: $0, depth: depth + 1) }.first
        }
        // Another window can have the keyboard while the menu is open.
        for (scene, isBehind, hold) in [("a click", false, 0.08), ("a slow click", false, 0.5), ("a click behind another app", true, 0.08), ("a slow click behind another app", true, 0.5), ("VoiceOver behind another app", true, nil), ("a click after that", false, 0.08)] {
            _ = icon.perform(open)
            await wait(0.6)
            if isBehind {
                NSApp.deactivate()
                front?.activate()
                await wait(0.4)
            }
            guard let menu = NSApp.windows.first(where: { "\(type(of: $0))".hasPrefix("MenuBarExtraWindow") && $0.isVisible }) else { check("\(scene): it is open", false); continue }
            func field(in view: NSView?) -> NSTextField? { view as? NSTextField ?? view?.subviews.lazy.compactMap(field).first }
            let before = "had the keyboard: \(menu.isKeyWindow)"
            if let hold { await click(NSPoint(x: menu.frame.width - 22, y: menu.frame.height - searchSign), in: menu, hold: hold) } else { _ = (menu.contentView.flatMap { sign(in: $0) } as AnyObject).accessibilityPerformPress?() }
            await wait(0.7)
            check("\(scene) opens the search", field(in: menu.contentView) != nil)
            check("\(scene): the field has the keyboard", menu.isKeyWindow && menu.firstResponder is NSTextView, before)
            if let session = icon.value(forKey: "expandedInterfaceSession") as? NSObject, session.responds(to: cancel) { _ = session.perform(cancel) }
            await wait(0.4)
        }
        front?.activate()
    }

    /// The cross and its lines with the real mouse: macOS shows no pointer of its own, and
    /// what is painted is where the mouse is. Only by name, and not while somebody uses the
    /// Mac: it moves the pointer for a second, and puts it back.
    private static func realLines() async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") real lines: \(name) \(detail)") }
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) >= 5 else { return print("SKIP real lines: someone is using the Mac") }
        guard let screen = NSScreen.screens.first, let start = CGEvent(source: nil)?.location else { return }
        SelectionOverlayView.isForReal = true
        let service = CaptureService()
        func open() {
            service.selectPicture(freezes: false) { _ in }
            CaptureModePicker.show(selected: .photo, canRecord: true, onSelect: { _ in }, onDrag: { _, _, _ in })
        }
        func move(_ place: CGPoint) { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: place, mouseButton: .left)?.post(tap: .cghidEventTap) }
        open()
        func name(_ cursor: NSCursor?) -> String { cursor.map { "\($0.image.size) \($0.hotSpot)" } ?? "none" }
        await wait(0.3)
        check("no pointer before the first move", NSCursor.currentSystem?.image.size == NSCursor.nothing.image.size, name(NSCursor.currentSystem))
        guard let view = NSApp.windows.lazy.compactMap({ $0.contentView as? SelectionOverlayView }).first(where: { $0.window?.frame == screen.frame }), let window = view.window else { return check("it is open", false) }
        var far: [Double] = [], isHidden = true
        for index in 0..<120 {
            let place = CGPoint(x: 300 + Double(index) * 8, y: 300 + 150 * sin(Double(index) / 12))
            move(place)
            await wait(0.008)
            let real = window.mouseLocationOutsideOfEventStream
            if let painted = view.testMouse { far.append(hypot(painted.x - real.x, painted.y - real.y)) }
            if index % 20 == 10 { isHidden = isHidden && NSCursor.currentSystem?.image.size == NSCursor.nothing.image.size }
        }
        let sorted = far.sorted()
        check("no pointer while it moves", isHidden, name(NSCursor.currentSystem))
        check("what is painted is where the mouse is", far.count > 100 && sorted[far.count / 2] < 9, "usual \(sorted.isEmpty ? -1 : sorted[far.count / 2]) points, worst \(sorted.last ?? -1), at 1000 points a second")
        // With the pointer of macOS, if there is one.
        let config = SCScreenshotConfiguration()
        config.showsCursor = true
        if let content = try? await SCShareableContent.current, let display = content.displays.first(where: { $0.displayID == screen.displayID }),
           let shot = try? await SCScreenshotManager.captureScreenshot(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config).sdrImage {
            let scale = Double(shot.width) / screen.frame.width, mouse = CGEvent(source: nil)!.location
            if let piece = shot.cropping(to: CGRect(x: (mouse.x - 60) * scale, y: (mouse.y - 40) * scale, width: 120 * scale, height: 80 * scale)) {
                try? NSBitmapImageRep(cgImage: piece).representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("real-lines.png"))
            }
        }
        // Over the bar with the modes, also when another one was chosen there.
        if let bar = NSApp.windows.first(where: CaptureModePicker.isBar)?.frame {
            func isArrow() -> Bool { NSCursor.currentSystem?.image.size == NSCursor.arrow.image.size }
            func painted() -> NSPoint? { NSApp.windows.lazy.compactMap { $0.contentView as? SelectionOverlayView }.first { $0.window?.frame == screen.frame }?.testMouse }
            for step in 0...10 { move(CGPoint(x: bar.midX - 40 + Double(step) * 4, y: screen.frame.maxY - bar.midY)); await wait(0.02) }
            check("over the bar there is the arrow, and no cross", isArrow() && painted() == nil, name(NSCursor.currentSystem))
            service.dismissSelectionUI()
            open()
            await wait(0.4)
            check("also after another mode was chosen", isArrow() && painted() == nil, name(NSCursor.currentSystem))
            for step in 0...10 { move(CGPoint(x: bar.midX, y: screen.frame.maxY - bar.midY - Double(step) * 20)); await wait(0.02) }
            check("beside it there is the cross again", NSCursor.currentSystem?.image.size == NSCursor.nothing.image.size && painted() != nil, name(NSCursor.currentSystem))
        }
        for step in 0..<10 { move(CGPoint(x: 500 + Double(step) * 5, y: 400)) }
        service.dismissSelectionUI()
        CaptureModePicker.hide()
        for step in 10..<20 { move(CGPoint(x: 500 + Double(step) * 5, y: 400)) }
        await wait(0.4)
        check("the pointer is back", NSCursor.currentSystem?.image.size != NSCursor.nothing.image.size, name(NSCursor.currentSystem))
        CGWarpMouseCursorPosition(start)
        SelectionOverlayView.isForReal = false
    }

    /// How far the search sign is from the top of the menu.
    private static let searchSign: CGFloat = 180

    private static func click(_ spot: NSPoint, in window: NSWindow, hold: Double = 0.08) async {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
            await wait(hold)
        }
    }

    /// Presses the real mouse button in the window of another app called
    /// "target" (900 x 620, never in front) while it is recorded. Only by name,
    /// and not while somebody uses the Mac.
    private static func realClicks(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") real clicks: \(name) \(detail)") }
        let anything = CGEventType(rawValue: ~0)!, preferences = state.preferences
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anything) >= 5 else { return print("SKIP real clicks: someone is using the Mac") }
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let info = list.first(where: { $0[kCGWindowOwnerName as String] as? String == "target" }), let id = info[kCGWindowNumber as String] as? CGWindowID,
              let frame = CGRect(dictionaryRepresentation: info[kCGWindowBounds as String] as! CFDictionary), let screen = NSScreen.main else { return check("a window to click", false) }
        ClickListener.isForReal = true
        preferences.recordCountdown = false
        preferences.saveDirectory = TestRun.folder.appendingPathComponent("real-clicks", isDirectory: true)
        let area = SelectedRegion(localRect: NSRect(x: frame.minX, y: screen.frame.height - frame.maxY, width: frame.width, height: frame.height), on: screen)
        for (name, target) in [("a window", CaptureTarget.window(id)), ("an area", .region(area))] {
            var zoom: String?
            RecordingController.begin(target: target, preferences: preferences) { _, id, _ in zoom = id }
            RecordingController.testRecord()
            for _ in 0..<100 where !RecordingController.isRecording { await wait(0.05) }
            await wait(0.8)
            let before = CGEvent(source: nil)?.location ?? .zero
            func press(_ x: Double, _ y: Double, dragTo end: CGPoint? = nil) async {
                func post(_ type: CGEventType, _ x: Double, _ y: Double) async {
                    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y), mouseButton: .left)?.post(tap: .cghidEventTap)
                    await wait(0.08)
                }
                await post(.mouseMoved, x, y)
                await post(.leftMouseDown, x, y)
                if let end { await post(.leftMouseDragged, end.x, end.y) }
                await post(.leftMouseUp, end.map { Double($0.x) } ?? x, end.map { Double($0.y) } ?? y)
            }
            await press(0.25, 0.3)
            await wait(0.4)
            await press(0.5, 0.6, dragTo: CGPoint(x: 0.7, y: 0.7))
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: before, mouseButton: .left)?.post(tap: .cghidEventTap)
            await wait(1.6)
            RecordingController.shortcutPressed()
            for _ in 0..<200 where RecordingController.active != nil { await wait(0.05) }
            let items = zoom.flatMap(ZoomStore.shared.entry)?.activity.items ?? []
            func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.01 }
            check("\(name) knows a click and a drag", items.count == 2 && near(items[0].box.minX, 0.25) && near(items[0].box.minY, 0.3) && items[0].box.width < 0.01
                && near(items[1].box.minX, 0.5) && near(items[1].box.maxX, 0.7) && near(items[1].box.maxY, 0.7), items.map { String(format: "%.2f to %.2f s, %.2f %.2f to %.2f %.2f", $0.start, $0.end, $0.box.minX, $0.box.minY, $0.box.maxX, $0.box.maxY) }.joined(separator: "; "))
        }
    }

    private static func realKeys(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") real keys: \(name) \(detail)") }
        SystemShortcuts.test = nil
        KeyGrab.isForReal = true
        let preferences = state.preferences, anything = CGEventType(rawValue: ~0)!
        let window = PreferencesView.window(state, page: .shortcuts)
        window.makeKeyAndOrderFront(nil)
        await wait(0.6)
        func all(_ view: NSView) -> [RecorderNSView] { (view as? RecorderNSView).map { [$0] } ?? view.subviews.flatMap(all) }
        guard let first = window.contentView.map(all)?.max(by: { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }) else { return check("a field", false) }
        for _ in 0..<150 where CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anything) < 2 { await wait(0.1) }
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anything) >= 2 else { return print("SKIP real keys: someone is using the Mac") }
        let front = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await wait(0.5)
        for (name, code, flags, keys) in [
            ("keys of macOS", kVK_ANSI_S, CGEventFlags([.maskCommand, .maskShift]), "\u{21E7}\u{2318}S"),
            ("Siri or the Finder", kVK_Space, [.maskCommand, .maskAlternate], "\u{2325}\u{2318}Space"),
            ("keys of another app", kVK_ANSI_J, [.maskCommand, .maskShift, .maskAlternate, .maskControl], "\u{2303}\u{2325}\u{21E7}\u{2318}J"),
        ] {
            let field = first
            // The real pointer, and back to where it was.
            let place = window.convertPoint(toScreen: NSPoint(x: window.frame.width - 60, y: field.convert(field.bounds, to: nil).midY))
            let top = NSScreen.screens[0].frame.maxY, before = NSEvent.mouseLocation
            for (type, point) in [(CGEventType.mouseMoved, place), (.leftMouseDown, place), (.leftMouseUp, place), (.mouseMoved, before)] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: point.x, y: top - point.y), mouseButton: .left)?.post(tap: .cghidEventTap)
                await wait(0.08)
            }
            await wait(0.3)
            guard field.isRecording, NSApp.isActive, window.isKeyWindow else {
                check("\(name): listens", false, "listens \(field.isRecording), active \(NSApp.isActive), key \(window.isKeyWindow), pointer \(NSEvent.mouseLocation), field \(place), page \(field.enclosingScrollView?.contentView.bounds ?? .zero)")
                break
            }
            let modifiers: [(Int, CGEventFlags)] = [(kVK_Shift, .maskShift), (kVK_Command, .maskCommand), (kVK_Option, .maskAlternate), (kVK_Control, .maskControl)].filter { flags.contains($0.1) }
            let source = CGEventSource(stateID: .hidSystemState)
            var held = CGEventFlags()
            func send(_ code: Int, _ down: Bool) async {
                let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
                event?.flags = held
                event?.post(tap: .cghidEventTap)
                await wait(0.06)
            }
            for (key, flag) in modifiers { held.insert(flag); await send(key, true) }
            check("\(name): held while the modifiers are down", KeyGrab.held != nil)
            await send(code, true)
            await send(code, false)
            for (key, flag) in modifiers.reversed() { held.remove(flag); await send(key, false) }
            await wait(0.8)
            check("\(name): they are the new shortcut", preferences.areaHotkey?.displayString == keys, preferences.areaHotkey?.displayString ?? "none")
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            check("\(name): macOS does nothing", !windows.contains { ($0[kCGWindowOwnerName as String] as? String)?.lowercased().hasPrefix("screen") == true && $0[kCGWindowLayer as String] as? Int != 0 }
                && NSApp.isActive, "in front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"), last touched by a person \(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)) s")
            if code != kVK_ANSI_J { check("\(name): it is on again, and known", !(SystemShortcuts.conflicts(with: preferences.allHotkeys).map(\.combo) + SystemShortcuts.others(with: preferences.allHotkeys)).filter { $0 == preferences.areaHotkey }.isEmpty) }
            check("\(name): everything is given back", KeyGrab.held == nil)
        }
        window.orderOut(nil)
        front?.activate()
    }

    // MARK: - Scenes

    private static func editor(_ state: AppState) async {
        let controller = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        controller.window?.setContentSize(NSSize(width: 1080, height: 700))
        controller.showWindow(nil)
        controller.testCanvas.addAnnotations([
            ArrowAnnotation(start: CGPoint(x: 640, y: 150), end: CGPoint(x: 470, y: 250), color: .systemRed, strokeWidth: 4),
            BlurAnnotation(bounds: CGRect(x: 60, y: 60, width: 250, height: 60)),
            NumberAnnotation(target: CGPoint(x: 560, y: 390), badgeCenter: CGPoint(x: 610, y: 430), number: 1, color: .systemRed),
        ])
        await wait(1)
        guard let window = controller.window else { return }
        await picture("editor", around: window.frame.insetBy(dx: -40, dy: -40))
        // The toolbar, without the real mouse: undo, then redo.
        func click(_ x: CGFloat) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: window.frame.height - 25), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(window.sendEvent)
                await wait(0.05)
            }
            await wait(0.4)
        }
        let before = controller.testCanvas.undoActions.count
        await click(107)
        print("\(controller.testCanvas.undoActions.count == before - 1 ? "PASS" : "FAIL") toolbar undo")
        await click(140)
        print("\(controller.testCanvas.undoActions.count == before ? "PASS" : "FAIL") toolbar redo")
        print("\(window.contentMinSize.width >= 640 && window.contentMinSize.height >= 380 ? "PASS" : "FAIL") editor keeps its smallest size \(window.contentMinSize)")
        let canvas = controller.testCanvas, size = window.frame.size
        let misses = { (y: CGFloat, from: CGFloat, to: CGFloat) in stride(from: from, through: to, by: 3).filter { !canvas.testIsOverChrome(NSPoint(x: $0, y: y)) } }
        let top = [6, 25, 46].flatMap { misses(size.height - $0, 4, size.width - 4) }
        print("\(top.isEmpty ? "PASS" : "FAIL") arrow cursor over the toolbar \(top)")
        let tools = misses(42, size.width / 2 - 205, size.width / 2 + 205)
        print("\(tools.count <= 5 ? "PASS" : "FAIL") arrow cursor over the tools \(tools.map { $0 - size.width / 2 })")
        print("\(canvas.testIsOverChrome(NSPoint(x: size.width / 2, y: size.height / 2)) ? "FAIL" : "PASS") drawing cursor over the picture")
        await hints(window, "editor")
        window.setContentSize(window.contentMinSize)
        await wait(0.6)
        await picture("editor-small", around: window.frame.insetBy(dx: -40, dy: -40))
        // Zoomed in: the picture runs under the toolbar.
        controller.testCanvas.enclosingScrollView?.magnification = 1.6
        await wait(0.4)
        await picture("editor-zoomed", around: window.frame.insetBy(dx: -40, dy: -40))
        window.close()
        await wait(0.3)
    }

    /// Covers of both kinds, private details, and a window on a background.
    private static func covers(_ state: AppState) async {
        func open(_ image: NSImage, margin: CGFloat = 0) async -> EditorWindowController {
            let controller = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, shadowMargin: margin, copiesOnOpen: false)
            controller.window?.setContentSize(NSSize(width: 1080, height: 700))
            controller.showWindow(nil)
            await wait(0.6)
            return controller
        }
        func picture(_ name: String, of controller: EditorWindowController) async {
            await wait(0.6)
            if let window = controller.window { await self.picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        }
        let editor = await open(SamplePicture.page), canvas = editor.testCanvas
        editor.testState.tool = .annotate(.blur)
        canvas.addAnnotations([
            BlurAnnotation(bounds: CGRect(x: 50, y: 376, width: 220, height: 50)),
            BlurAnnotation(bounds: CGRect(x: 50, y: 352, width: 240, height: 24)),
        ])
        await picture("covers-blur", of: editor)
        editor.testState.coverColor = .black
        canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 62, y: 74, width: 212, height: 34), color: canvas.currentCoverColor))
        await picture("covers-solid", of: editor)
        editor.window?.close()

        let private_ = SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            for (index, line) in ["Booking for 24 December 2026", "maria.santos@example.com", "+64 21 123 4567", "Card 4242 4242 4242 4242", "Total $1,299.00", "sk_live_51H8xYzAbC3dEfG7hJ"].enumerated() {
                (line as NSString).draw(at: NSPoint(x: 70, y: 400 - index * 60), withAttributes: [.font: NSFont.systemFont(ofSize: 20, weight: .medium), .foregroundColor: Design.hex(0x1B2A30)])
            }
        }
        let details = await open(private_)
        details.hideDetails()
        for _ in 0..<300 where details.testCanvas.annotations.isEmpty { await wait(0.1) }
        await picture("covers-private", of: details)
        details.window?.close()

        let shape = SamplePicture.draw(NSSize(width: 640, height: 400)) { context in
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 640, height: 400), cornerWidth: 18, cornerHeight: 18, transform: nil))
            context.clip()
            SamplePicture.page.draw(in: CGRect(x: 0, y: 0, width: 640, height: 400))
        }
        let shot = SamplePicture.draw(NSSize(width: 720, height: 480)) { context in
            context.setShadow(offset: CGSize(width: 0, height: -24), blur: 60, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            shape.draw(in: CGRect(x: 40, y: 40, width: 640, height: 400))
        }
        let framed = await open(shot, margin: 40)
        await picture("window-plain", of: framed)
        framed.testState.background = CaptureBackground.presets[3]
        await picture("window-background", of: framed)
        let file = framed.testCanvas.renderFinalImage()
        if let image = file.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            try? ImageEncoder.losslessPNG(for: image, pointSize: file.size)?.write(to: folder.appendingPathComponent("window-file.png"))
        }
        framed.window?.close()
    }

    /// The service of `AITests` chooses the lines that fit, out of the question
    /// that it gets.
    private static func answers(_ kind: MarkWords.Kind?, _ fits: @escaping @Sendable (String) -> Bool = { _ in false }) {
        answers { find in [AITests.step(kind ?? .picture, find(fits))] }
    }

    /// The same for several tools: `find` gives the numbers of the lines.
    private static func answers(_ steps: @escaping @Sendable (_ find: (@Sendable (String) -> Bool) -> [Int]) -> [[String: Any]]) {
        AITests.Line.service = { _, body in
            let ask = (body["input"] as? [[String: Any]])?.last?["text"] as? String ?? ""
            let lines = ask.split(separator: "\n").compactMap { $0.firstMatch(of: /^(\d+) \(\d+, \d+\): (.*)$/) }
            if ProcessInfo.processInfo.environment["CAPTURA_SHOW_QUESTION"] != nil { print(ask) }
            let said = ["steps": steps { fits in lines.filter { fits(String($0.output.2)) }.map { Int($0.output.1)! } }]
            let text = String(decoding: try! JSONSerialization.data(withJSONObject: said), as: UTF8.self)
            return .init(body: try! JSONSerialization.data(withJSONObject: ["steps": [["type": "model_output", "content": [["type": "text", "text": text]]]]]), seconds: 0.5)
        }
    }

    /// Marks that somebody asked for with words.
    private static func words(_ state: AppState) async {
        let size = NSSize(width: 960, height: 560)
        let people = [("Maria Santos", "maria.santos@example.com", "Designer"), ("John Miller", "john@example.com", "Developer"), ("Aiko Tanaka", "aiko.t@example.com", "Product manager"), ("Tom Becker", "tom@example.com", "Support")]
        let page = SamplePicture.draw(size) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ value: Int = 0x1B2A30) {
                (string as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: Design.hex(value)])
            }
            text("Team", 56, 470, 30, .bold)
            Design.hex(0x15404F).setFill()
            NSBezierPath(roundedRect: NSRect(x: 740, y: 468, width: 164, height: 38), xRadius: 10, yRadius: 10).fill()
            text("Invite somebody", 762, 478, 15, .semibold, 0xFFFFFF)
            for (index, person) in people.enumerated() {
                let y = CGFloat(384 - index * 72)
                Design.hex(0xE3E7E9).setFill()
                NSRect(x: 56, y: y + 50, width: 848, height: 1).fill()
                Design.hex([0xE98A7B, 0x8FC3D6, 0x7FAE9A, 0xF3C98B][index]).setFill()
                NSBezierPath(ovalIn: NSRect(x: 56, y: y - 6, width: 36, height: 36)).fill()
                text(person.0, 108, y, 16, .semibold)
                text(person.1, 340, y, 15, .regular, 0x60707A)
                text(person.2, 700, y, 15, .regular, 0x32434B)
            }
            text("Monthly cost", 56, 84, 15, .regular, 0x60707A)
            text("$640.00", 160, 80, 20, .semibold)
        }
        let editor = EditorWindowController(image: page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false), look = editor.testState
        editor.window?.setContentSize(NSSize(width: 1120, height: 760))
        editor.showWindow(nil)
        guard let window = editor.window else { return }
        await wait(0.6)
        await AITests.setUp(.google)
        let wishes: [(name: String, words: String, kind: MarkWords.Kind, fits: @Sendable (String) -> Bool)] = [
            ("arrow", "put one arrow on each name", .arrow, { line in people.contains { line.contains($0.0) } }), ("blur", "blur all the emails", .blur, { $0.contains("@") }),
            ("number", "number the names", .number, { line in people.contains { line.contains($0.0) } }), ("highlight", "highlight the price", .highlight, { $0.contains("$") }),
            ("box", "put a box around the invite button", .box, { $0.contains("Invite") }), ("underline", "underline the names", .underline, { line in people.contains { line.contains($0.0) } }), ("circle", "circle the price", .circle, { $0.contains("$") }), ("roles", "point at the job titles", .arrow, { line in people.contains { $0.2 == line } }),
        ]
        for wish in wishes {
            answers(wish.kind, wish.fits)
            if wish.name == "arrow" {
                editor.askForChange()
                look.askWords = wish.words
                await wait(0.7)
                await picture("words-0-question", around: window.frame.insetBy(dx: -40, dy: -40))
                look.askWords = "remove the invite button"
                look.pictureWords = look.askWords
                await wait(0.4)
                await picture("words-0-picture", around: window.frame.insetBy(dx: -40, dy: -40))
                look.askShown = false
                await wait(0.4)
            }
            editor.ask(wish.words)
            for _ in 0..<400 where look.toast?.icon == EditorState.Toast.busy { await wait(0.05) }
            print("words: \(wish.words): \(look.toast?.message ?? "nothing said")")
            await wait(0.5)
            await picture("words-\(wish.name)", around: window.frame.insetBy(dx: -40, dy: -40))
            editor.testCanvas.performUndo()
        }
        // Several tools in one sentence.
        let more: [(name: String, words: String, steps: @Sendable ((@Sendable (String) -> Bool) -> [Int]) -> [[String: Any]])] = [
            ("tools", "cross out John, write New beside Aiko, a star beside each job, and say that the price is too high", { find in [
                AITests.step(.cross, find { $0.contains("John Miller") }), AITests.step(.text, find { $0.contains("Aiko Tanaka") }, ["say": "New", "color": "green"]),
                AITests.step(.text, find { line in people.contains { $0.2 == line } }, ["say": "\u{2605}", "color": "orange", "size": "large"]),
                AITests.step(.circle, find { $0.contains("$") }), AITests.step(.text, find { $0.contains("$") }, ["say": "This is too much for a team of four people, can we pay less?"]),
                AITests.step(.arrow, ["path": [["x": 208, "y": 835], ["x": 855, "y": 130]], "color": "purple"]),
                AITests.step(.pen, ["path": [["x": 200, "y": 120], ["x": 215, "y": 150], ["x": 250, "y": 70]], "color": "green", "size": "large"]),
            ] }),
            ("frame", "only the list, on a blue background, and hide Tom", { find in [
                AITests.step(.crop, ["things": [["box": [170, 40, 790, 960]]]]), AITests.step(.background, ["say": "Ocean"]), AITests.step(.blur, find { $0.contains("Tom Becker") || $0.contains("tom@") }, ["color": "black"]),
            ] }),
        ]
        for wish in more {
            answers(wish.steps)
            editor.ask(wish.words)
            for _ in 0..<400 where look.toast?.icon == EditorState.Toast.busy { await wait(0.05) }
            print("words: \(wish.words): \(look.toast?.message ?? "nothing said")")
            await wait(0.7)
            await picture("words-\(wish.name)", around: window.frame.insetBy(dx: -40, dy: -40))
            look.toast?.action?.run()
        }
        window.close()
        await crowded(state)
        AIKey.shared.remove()
    }

    /// Little room, a long sentence, and buttons of every shape.
    private static func crowded(_ state: AppState) async {
        let size = NSSize(width: 1040, height: 700)
        let people = ["Maria Santos", "John Miller", "Aiko Tanaka", "Tom Becker", "Priya Nair", "Leo Rossi", "Ana Costa"]
        let page = SamplePicture.draw(size) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ value: Int = 0x1B2A30) {
                (string as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: Design.hex(value)])
            }
            for (index, name) in people.enumerated() {
                let y = CGFloat(650 - index * 26)
                Design.hex(0xE3E7E9).setFill()
                NSRect(x: 20, y: y - 5, width: 520, height: 1).fill()
                text("\(10_042 + index * 100)", 20, y); text(name, 74, y); text("\(name.split(separator: " ")[0].lowercased())@example.com", 168, y); text("$1,\(240 + index * 13).00", 420, y); text("Active", 500, y)
            }
            for (index, line) in ["Your payment could not be processed because the card", "was declined by your bank. Please check the number and", "the date, or use another card. We will try again in three", "days, and then the account will be closed."].enumerated() { text(line, 590, CGFloat(640 - index * 20)) }
            Design.hex(0x1C1E20).setFill()
            NSRect(x: 0, y: 0, width: 1040, height: 420).fill()
            Design.hex(0x1C8CF0).setFill()
            NSBezierPath(roundedRect: NSRect(x: 40, y: 340, width: 150, height: 36), xRadius: 18, yRadius: 18).fill()
            NSBezierPath(roundedRect: NSRect(x: 230, y: 340, width: 150, height: 36), xRadius: 8, yRadius: 8).fill()
            text("Continue", 86, 350, 0xFFFFFF); text("New project", 272, 350, 0xFFFFFF)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: 246, y: 350, width: 16, height: 16)).fill()
            text("Total $1,640.00", 40, 280, 0xFFFFFF); text("Due on December 24, 2026", 40, 250, 0xB9C2C7)
            for (index, step) in ["Download the file", "Open it", "Start the app"].enumerated() { text(step, 420, CGFloat(360 - index * 34), 0xFFFFFF) }
        }
        let editor = EditorWindowController(image: page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false), look = editor.testState
        editor.window?.setContentSize(NSSize(width: 1160, height: 860))
        editor.showWindow(nil)
        guard let window = editor.window else { return }
        await wait(0.6)
        let isName: @Sendable (String) -> Bool = { people.contains($0) }
        let all: [[(String, MarkWords.Kind, @Sendable (String) -> Bool)]] = [
            [("arrow on each name", .arrow, isName), ("box around the payment error", .box, { $0.hasPrefix("Your payment") }), ("box around the continue button", .box, { $0 == "Continue" }), ("box around new project", .box, { $0.contains("New project") }), ("highlight the total price", .highlight, { $0.hasPrefix("Total") })],
            [("number the names", .number, isName), ("arrow to the payment error", .arrow, { $0.hasPrefix("Your payment") }), ("arrow to continue", .arrow, { $0 == "Continue" }), ("blur the prices", .blur, { $0.contains("$") })],
            [("underline the names", .underline, isName), ("underline the payment error", .underline, { $0.hasPrefix("Your payment") }), ("circle continue", .circle, { $0 == "Continue" }), ("circle the due date", .circle, { $0.hasPrefix("Due") }), ("underline the total", .underline, { $0.hasPrefix("Total") })],
        ]
        for (index, wishes) in all.enumerated() {
            for (words, kind, fits) in wishes {
                answers(kind, fits)
                editor.ask(words)
                for _ in 0..<400 where look.toast?.icon == EditorState.Toast.busy { await wait(0.05) }
                print("words: crowded: \(words): \(look.toast?.message ?? "nothing said")")
            }
            await wait(0.4)
            await picture("words-crowded-\(index + 1)", around: window.frame.insetBy(dx: -10, dy: -10))
            for _ in wishes { editor.testCanvas.performUndo() }
        }
        answers { find in [
            AITests.step(.text, find(isName), ["say": "\u{2713}", "color": "green"]), AITests.step(.cross, find { $0 == "Open it" }), AITests.step(.text, find { $0 == "Continue" }, ["say": "Press this one first", "color": "yellow"]),
            AITests.step(.text, find { $0.hasPrefix("Your payment") }, ["say": "Who gets this message?", "size": "large"]), AITests.step(.arrow, ["path": [["x": 86, "y": 590], ["x": 300, "y": 488]]]),
            AITests.step(.text, find { $0.hasPrefix("Due") }, ["say": "Late", "size": "small"]), AITests.step(.line, ["path": [["x": 390, "y": 460], ["x": 390, "y": 640]], "color": "gray"]),
        ] }
        editor.ask("notes everywhere")
        for _ in 0..<400 where look.toast?.icon == EditorState.Toast.busy { await wait(0.05) }
        await wait(0.4)
        await picture("words-crowded-notes", around: window.frame.insetBy(dx: -10, dy: -10))
        window.close()
    }

    /// Changing a picture with words: the key, the question, waiting, the
    /// result, and a problem. The service is in `AITests`.
    private static func ask(_ state: AppState) async {
        let editor = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false), look = editor.testState
        editor.window?.setContentSize(NSSize(width: 1080, height: 700))
        editor.showWindow(nil)
        guard let window = editor.window else { return }
        func picture(_ name: String) async {
            await wait(0.7)
            await self.picture("ask-\(name)", around: window.frame.insetBy(dx: -40, dy: -40))
        }
        await wait(0.6)
        editor.askForChange()
        await picture("1-key")
        look.asksForKey = false
        await wait(0.6)
        await AITests.setUp(.google)
        editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 170, y: 78, width: 104, height: 28)))
        editor.testCanvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 216, y: 176), end: CGPoint(x: 357, y: 163), color: .systemRed, strokeWidth: 4))
        editor.testCanvas.deselectAll()
        await wait(0.4)
        editor.askForChange()
        await picture("2-question")
        look.askWords = "Make the button green"
        await picture("3-words")
        look.askShown = false
        AITests.paintsButton()
        await wait(0.4)
        editor.change(look.askWords)
        await picture("4-waiting")
        for _ in 0..<200 where look.toast?.icon == EditorState.Toast.busy { await wait(0.05) }
        await picture("5-done")
        AITests.Line.service = { _, _ in .init(status: 402, body: Data(#"{"error":{"status":"payment_required"}}"#.utf8)) }
        editor.change("Something")
        await wait(0.3)
        await picture("6-credit")
        window.setContentSize(NSSize(width: 640, height: 440))
        await picture("7-small")
        await AITests.setUp(.openAI)
        look.askWords = ""
        await wait(0.4)
        editor.askForChange()
        await picture("8-openai")
        look.askShown = false
        AITests.paintsButton()
        await wait(0.4)
        editor.change("Make the button green")
        await picture("9-openai-waiting")
        editor.window?.close()
        for name in ["with", "without"] {
            if name == "without" { AIKey.shared.remove() }
            let page = settings(state, tab: 0)
            page.setFrameOrigin(NSPoint(x: 200, y: 200))
            page.orderFrontRegardless()
            await wait(0.8)
            func scroll(_ view: NSView) {
                if let view = view as? NSScrollView, let all = view.documentView { all.scroll(NSPoint(x: 0, y: all.isFlipped ? all.frame.height : 0)) }
                view.subviews.forEach(scroll)
            }
            page.contentView.map(scroll)
            await wait(0.6)
            await self.picture("ask-settings-\(name)", around: page.frame.insetBy(dx: -40, dy: -40))
            page.close()
        }
        AIKey.shared.remove()
    }

    /// Without the background: one thing, several, and choosing.
    private static func lift(_ state: AppState) async {
        for names in [["Parrot"], ["Owl", "Penguin", "Zebra"]] {
            guard let image = SpeedTests.animals(names, NSSize(width: 960, height: 600)) else { return print("no pictures of animals on this Mac") }
            let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false), look = editor.testState
            editor.window?.setContentSize(NSSize(width: 1080, height: 700))
            editor.showWindow(nil)
            for _ in 0..<200 where !look.canLift { await wait(0.05) }
            func picture(_ name: String) async {
                await wait(0.6)
                if let window = editor.window { await self.picture("lift-\(names.count)-\(name)", around: window.frame.insetBy(dx: -40, dy: -40)) }
            }
            await picture("before")
            editor.liftSubject()
            for _ in 0..<200 where !look.isSubjectLifted { await wait(0.02) }
            await picture("after")
            if names.count > 1 {
                look.toast?.action?.run()
                let canvas = editor.testCanvas
                if let second = canvas.pickTargets?.last?.rect {
                    for (type, act) in [(NSEvent.EventType.leftMouseDown, canvas.mouseDown), (.leftMouseUp, canvas.mouseUp)] {
                        NSEvent.mouseEvent(
                            with: type, location: canvas.convert(CGPoint(x: second.midX, y: second.midY), to: nil), modifierFlags: [], timestamp: 0,
                            windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                        ).map(act)
                    }
                }
                await picture("choose")
            }
            editor.window?.close()
        }
    }

    /// The pictures at the top of README.md: the tools at work, nothing in the way.
    private static func readme(_ state: AppState) async {
        func look(_ name: String, _ window: NSWindow) async { await picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }

        // Choosing, as on a small screen: the message, the window and the bar.
        showBackdrop()
        let top = NSScreen.main!.frame.height, page = NSRect(x: 300, y: top - 700, width: 800, height: 500)
        let small = NSRect(x: 120, y: top - 850, width: 1160, height: 780)
        let overlay = NSPanel(contentRect: small, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.isReleasedWhenClosed = false
        overlay.level = .screenSaver
        let view = SelectionOverlayView(frame: NSRect(origin: .zero, size: small.size)), inside = page.offsetBy(dx: -small.minX, dy: -small.minY)
        view.onWindow = { _, _ in }
        view.onWholeScreen = {}
        view.showMessage(state.preferences.areaHotkey.map { ShortcutAgain(keys: $0.displayString) })
        overlay.contentView = view
        overlay.orderFrontRegardless()
        CaptureModePicker.show(selected: .photo, onSelect: { _ in }, onDrag: { _, _, _ in })
        await wait(0.6)
        if let bar = NSApp.windows.first(where: CaptureModePicker.isBar) {
            bar.setFrameOrigin(NSPoint(x: small.midX - bar.frame.width / 2, y: small.minY + 60 - bar.frame.height / 2))
        }
        view.clickableWindows = [.init(id: 1, rect: inside)]
        // The lines that meet at the pointer run between the words.
        NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: inside.minX + 330, y: inside.minY + 45), modifierFlags: [], timestamp: 0,
            windowNumber: overlay.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ).map(view.mouseMoved)
        await wait(0.4)
        await picture("readme-choose", around: small)
        CaptureModePicker.hide()
        overlay.orderOut(nil)
        showBackdrop(hasPage: false)

        let editor = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        editor.window?.setContentSize(NSSize(width: 1080, height: 700))
        editor.showWindow(nil)
        await wait(0.8)
        let arrow = ArrowAnnotation(start: CGPoint(x: 216, y: 176), end: CGPoint(x: 357, y: 163), color: .systemRed, strokeWidth: 4)
        arrow.midPoint = CGPoint(x: 284, y: 186)
        editor.testCanvas.addAnnotations([
            HighlightAnnotation(bounds: CGRect(x: 55, y: 267, width: 202, height: 25), color: .systemYellow),
            PenAnnotation(points: (0...40).map { step in
                let angle = CGFloat(step) / 40 * 2.15 * .pi + 2, wobble = 1 + 0.04 * sin(CGFloat(step))
                return CGPoint(x: 411 + cos(angle) * 48 * wobble, y: 162 + sin(angle) * 25 * wobble)
            }, color: .systemRed, strokeWidth: 3),
            TextAnnotation(origin: CGPoint(x: 62, y: 168), text: "Cheaper in April?", color: .systemRed),
            arrow,
            BlurAnnotation(bounds: CGRect(x: 170, y: 78, width: 104, height: 28)),
        ])
        editor.testCanvas.deselectAll()
        await wait(0.6)
        if let window = editor.window { await look("readme-editor", window) }
        editor.window?.close()

        let mail = SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            func text(_ words: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight, _ color: Int) {
                (words as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: Design.hex(color)])
            }
            text("Your booking", 80, 390, 28, .bold, 0x1B2A30)
            for (row, (name, value)) in [("Email", "maria.santos@example.com"), ("Phone", "+64 21 123 4567"), ("Card", "4242 4242 4242 4242"), ("Key", "sk_live_51H8xYzAbC3dEfG7hJ"), ("Total", "$640.00")].enumerated() {
                text(name, 80, 316 - CGFloat(row) * 50, 18, .regular, 0x60707A)
                text(value, 190, 316 - CGFloat(row) * 50, 18, .medium, 0x1B2A30)
            }
        }
        let secrets = EditorWindowController(image: mail, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        secrets.window?.setContentSize(NSSize(width: 1080, height: 700))
        secrets.showWindow(nil)
        await wait(0.8)
        secrets.hideDetails()
        for _ in 0..<200 where secrets.testCanvas.annotations.count < 4 { await wait(0.1) }
        await wait(1.5)
        if let window = secrets.window { await look("readme-private", window) }
        secrets.window?.close()

        // The menu beside the card, first at rest and then under the pointer.
        let table = NSRect(x: 300, y: 200, width: 880, height: 540)
        state.historyService.galleryItems(pictures())
        let menu = panel(MenuBarView().environmentObject(state), radius: 14)
        menu.isReleasedWhenClosed = false
        menu.setFrameOrigin(NSPoint(x: table.maxX - 72 - menu.frame.width, y: table.midY - menu.frame.height / 2))
        menu.orderFrontRegardless()
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        let card = CaptureCard.show(SamplePicture.page, isCopied: true, isSaving: false, folder: "Desktop", actions: .init(edit: {}, copy: {}, save: { nil }, prepare: {}, file: { nil }))
        await wait(1)
        for (name, middle) in [("rest", table.midY + 104), ("buttons", table.midY - 104)] {
            let size = card.testPanel.frame.size
            card.testPanel.setFrameOrigin(NSPoint(x: table.minX + 238 - size.width / 2, y: middle - size.height / 2))
            if name == "buttons" { CaptureCard.testPointer = NSPoint(x: table.minX + 238, y: middle) }
            await wait(1)
            await picture("readme-card-\(name)", around: table)
        }
        CaptureCard.testPointer = nil
        CaptureCard.close()
        menu.orderOut(nil)
        state.historyService.galleryItems([])

        let short = folder.appendingPathComponent("Safari 2026-12-24 at 11.01.10.mp4")
        try? FileManager.default.removeItem(at: short)
        if let activity = try? await ZoomTests.demo(short, isShort: true), let id = await ZoomStore.shared.add(short, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced) {
            ZoomStore.shared.set(true, closer: ZoomCamera.usual, id, file: short)
            await ZoomStore.shared.finish(id)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("readme-zoom.mp4"))
            try? FileManager.default.copyItem(at: short, to: folder.appendingPathComponent("readme-zoom.mp4"))
        }

        let file = folder.appendingPathComponent("Safari 2026-12-24 at 11.02.40.mp4")
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file), let id = await ZoomStore.shared.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced) else { return }
        await state.historyService.addRecording(file, zoom: id)
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (film, window) = await RecordingWindowController.testOpened(file) else { return }
        await wait(1)
        film.go(to: 2.55)
        await wait(0.5)
        /// From 0 to 1 over the film, from the top left.
        func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let all = film.canvas.imageRect
            return CGPoint(x: all.minX + x * all.width, y: all.maxY - y * all.height)
        }
        func area(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect { CGRect(origin: place(x, y + height), size: CGSize(width: width * film.canvas.imageRect.width, height: height * film.canvas.imageRect.height)) }
        let pointer = ArrowAnnotation(start: place(0.3, 0.71), end: place(0.473, 0.664), color: .systemRed, strokeWidth: 5)
        pointer.time = 2...6
        film.canvas.addAnnotations([HighlightAnnotation(bounds: area(0.146, 0.456, 0.208, 0.044), color: .systemYellow), BlurAnnotation(bounds: area(0.262, 0.752, 0.1, 0.05))])
        // Added last: the line below shows when it is there.
        film.canvas.addAnnotation(pointer)
        film.canvas.deselectAll()
        // The message about the cover goes by itself.
        await wait(7)
        await look("readme-video", window)
        window.close()
    }

    /// The pen, typing, selected marks, a tall page and a picture that is
    /// held over the editor.
    private static func marks(_ state: AppState) async {
        func open(_ image: NSImage, _ size: NSSize = NSSize(width: 1080, height: 700)) async -> EditorWindowController {
            let controller = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
            controller.window?.setContentSize(size)
            controller.showWindow(nil)
            await wait(0.8)
            return controller
        }
        func picture(_ name: String, of controller: EditorWindowController) async {
            await wait(0.6)
            if let window = controller.window { await self.picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        }
        func draw(_ canvas: EditorCanvasView, _ points: [CGPoint]) {
            func send(_ type: NSEvent.EventType, _ point: CGPoint, _ act: (NSEvent) -> Void) {
                NSEvent.mouseEvent(
                    with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(act)
            }
            send(.leftMouseDown, points[0], canvas.mouseDown)
            for point in points.dropFirst() { send(.leftMouseDragged, point, canvas.mouseDragged) }
            send(.leftMouseUp, points.last!, canvas.mouseUp)
        }
        let editor = await open(SamplePicture.page), canvas = editor.testCanvas
        editor.testState.tool = .annotate(.pen)
        // Around the price, a tick, and a shaky line under the title.
        draw(canvas, (0...40).map { step in
            let angle = CGFloat(step) / 40 * 2.15 * .pi + 2, wobble = 1 + 0.05 * sin(CGFloat(step))
            return CGPoint(x: (411 + cos(angle) * 48 * wobble).rounded(), y: (162 + sin(angle) * 25 * wobble).rounded())
        })
        draw(canvas, [CGPoint(x: 262, y: 256), CGPoint(x: 268, y: 248), CGPoint(x: 274, y: 242), CGPoint(x: 281, y: 254), CGPoint(x: 294, y: 272), CGPoint(x: 304, y: 284)])
        editor.testState.color = Color(nsColor: .systemBlue)
        draw(canvas, stride(from: CGFloat(60), through: 210, by: 5).map { CGPoint(x: $0, y: 384 + (sin($0 / 9) * 3).rounded()) })
        draw(canvas, [CGPoint(x: 216, y: 390)])
        await picture("marks-pen", of: editor)
        draw(canvas, [CGPoint(x: 135, y: 384)])
        await picture("marks-pen-selected", of: editor)
        editor.testState.tool = .annotate(.text)
        draw(canvas, [CGPoint(x: 80, y: 180)])
        canvas.testTyping?.insertText("Ask for the boat\nand a late check-out", replacementRange: NSRange(location: 0, length: 0))
        await picture("marks-typing", of: editor)
        canvas.commitTextEditing()
        await picture("marks-typed", of: editor)
        for side in [EditorCanvasView.Side.right, .left, .top, .bottom] {
            canvas.landing = (CGSize(width: 640, height: 400), side)
            await picture("marks-landing-\(side)", of: editor)
        }
        canvas.landing = nil
        editor.join(SamplePicture.lake(.evening), at: .right)
        await picture("marks-joined", of: editor)
        editor.window?.setContentSize(editor.window!.contentMinSize)
        await picture("marks-small", of: editor)
        editor.window?.close()

        // A long page: marks that can be read when all of it is seen.
        let long = await open(SamplePicture.draw(NSSize(width: 1400, height: 4200)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 1400, height: 4200).fill()
            for row in 0..<3 { SamplePicture.page.draw(in: NSRect(x: 100, y: 200 + row * 1300, width: 1200, height: 750)) }
        })
        long.testState.tool = .annotate(.number)
        draw(long.testCanvas, [CGPoint(x: 800, y: 3300)])
        draw(long.testCanvas, [CGPoint(x: 800, y: 2000)])
        long.testState.tool = .annotate(.arrow)
        draw(long.testCanvas, [CGPoint(x: 300, y: 1300), CGPoint(x: 700, y: 900)])
        long.testState.tool = .annotate(.text)
        draw(long.testCanvas, [CGPoint(x: 200, y: 1400)])
        long.testCanvas.testTyping?.insertText("The same button again", replacementRange: NSRange(location: 0, length: 0))
        await picture("marks-long", of: long)
        long.window?.close()
        await wait(0.3)
    }

    /// What an Apple Pencil draws, and what it opens.
    private static func pencil(_ state: AppState) async {
        let editor = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        editor.window?.setContentSize(NSSize(width: 1080, height: 700))
        editor.showWindow(nil)
        await wait(0.6)
        guard let window = editor.window else { return }
        let canvas = editor.testCanvas
        func picture(_ name: String) async {
            await wait(0.6)
            await self.picture(name, around: window.frame.insetBy(dx: -40, dy: -40))
        }
        var hand = PencilTests.Hand(window: window, canvas: canvas)
        // A word: letters that lean, pressed on the way down.
        func wave(_ count: Int, from start: CGPoint, _ width: CGFloat, _ height: CGFloat) -> [CGPoint] {
            (0...count * 16).map { step in
                let turn = CGFloat(step) / 16 * 2 * .pi
                return CGPoint(x: start.x + turn / (2 * .pi) * width - cos(turn) * width * 0.5 + sin(turn) * height * 0.25, y: start.y + sin(turn) * height)
            }
        }
        hand.draw(wave(7, from: CGPoint(x: 80, y: 385), 22, 13)) { 0.35 - 0.28 * cos(Double($0) / 16 * 2 * .pi) }
        hand.draw([CGPoint(x: 262, y: 256), CGPoint(x: 266, y: 251), CGPoint(x: 270, y: 246), CGPoint(x: 274, y: 242), CGPoint(x: 281, y: 254), CGPoint(x: 294, y: 272), CGPoint(x: 308, y: 290)], { 0.25 + 0.1 * Double($0) }, later: 0.5)
        hand.draw((0...50).map { step in
            let angle = CGFloat(step) / 50 * 2.1 * .pi + 2
            return CGPoint(x: 411 + cos(angle) * 50, y: 162 + sin(angle) * 26)
        }, { 0.1 + 0.6 * sin(Double($0) / 50 * .pi) }, later: 0.5)
        hand.draw([CGPoint(x: 330, y: 385)], later: 0.5)
        await picture("pencil-ink")
        editor.testState.penWish.send(.palette)
        await picture("pencil-palette")
        window.childWindows?.forEach { $0.close() }
        await wait(0.4)
        editor.testState.penWish.send(.eraser)
        hand.time += 5
        hand.down(CGPoint(x: 80, y: 420))
        hand.move(CGPoint(x: 130, y: 370))
        await picture("pencil-eraser")
        hand.up(CGPoint(x: 130, y: 370))
        window.close()
    }

    private static func look(_ state: AppState) async {
        func open(_ image: NSImage, margin: CGFloat = 0, _ size: NSSize = NSSize(width: 1080, height: 700)) async -> EditorWindowController {
            let controller = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, shadowMargin: margin, copiesOnOpen: false)
            controller.window?.setContentSize(size)
            controller.showWindow(nil)
            await wait(0.8)
            return controller
        }
        func picture(_ name: String, of controller: EditorWindowController) async {
            await wait(0.6)
            if let window = controller.window { await self.picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        }
        func page(_ paper: NSColor, _ ink: NSColor) -> NSImage {
            SamplePicture.draw(NSSize(width: 800, height: 500)) { _ in
                paper.setFill(); NSRect(x: 0, y: 0, width: 800, height: 500).fill()
                for row in 0..<20 { ("Row \(row) some words of a page that a person reads, again and again and again" as NSString).draw(at: NSPoint(x: 20, y: 470 - row * 24), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: ink]) }
            }
        }
        let white = page(.white, .black)
        let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .systemPink, .white, .black]
        let marks = await open(white)
        for (i, color) in colors.enumerated() {
            let x = 40 + CGFloat(i) * 80
            marks.testCanvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: x, y: 40, width: 60, height: 60), color: color, strokeWidth: 8, filled: i % 2 == 0))
            marks.testCanvas.addAnnotation(LineAnnotation(start: CGPoint(x: x, y: 120), end: CGPoint(x: x + 60, y: 180), color: color, strokeWidth: 6))
            marks.testCanvas.addAnnotation(HighlightAnnotation(bounds: CGRect(x: x, y: 200, width: 70, height: 100), color: color))
            marks.testCanvas.addAnnotation(TextAnnotation(origin: CGPoint(x: x, y: 320), text: "Text", color: color, fontSize: 24))
        }
        marks.testCanvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 100, y: 400), end: CGPoint(x: 600, y: 440), color: .systemRed, strokeWidth: 4))
        marks.testCanvas.addAnnotation(HighlightAnnotation(bounds: CGRect(x: 200, y: 380, width: 200, height: 80), color: .systemYellow))
        await picture("look-marks", of: marks)
        let night = await open(page(Design.hex(0x1E1F22), Design.hex(0xD5D7DB)))
        for (i, color) in colors.enumerated() { night.testCanvas.addAnnotation(HighlightAnnotation(bounds: CGRect(x: 40 + CGFloat(i) * 80, y: 200, width: 70, height: 100), color: color)) }
        for row in [2, 5] { night.testCanvas.addAnnotation(HighlightAnnotation(bounds: CGRect(x: 18, y: CGFloat(469 - row * 24), width: 330, height: 21), color: .systemYellow)) }
        night.testCanvas.deselectAll()
        await picture("look-highlight-dark", of: night)
        night.close()
        marks.window?.setContentSize(NSSize(width: 700, height: 500))
        await picture("look-marks-fit", of: marks)
        marks.testCanvas.mode = .crop
        marks.testCanvas.setCropSelection(CGRect(x: 100, y: 100, width: 400, height: 300))
        await picture("look-crop", of: marks)
        marks.testCanvas.cancelCrop()
        marks.testCanvas.mode = .select
        marks.testCanvas.enterTextSelection(pixelBlocks: [RecognizedTextBlock(text: "a", bounds: CGRect(x: 100, y: 100, width: 500, height: 40), confidence: 1), RecognizedTextBlock(text: "b", bounds: CGRect(x: 100, y: 300, width: 700, height: 40), confidence: 1)])
        await picture("look-text", of: marks)
        marks.testCanvas.exitTextSelection()
        let shape = SamplePicture.draw(NSSize(width: 800, height: 500)) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fillEllipse(in: CGRect(x: 300, y: 100, width: 300, height: 300))
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        marks.testCanvas.enterPicking([.init(rect: CGRect(x: 300, y: 100, width: 300, height: 300), mask: shape, label: "Person"), .init(rect: CGRect(x: 50, y: 50, width: 100, height: 100), mask: nil, label: "Code")], allowsMultiple: true, initialSelection: [0]) { _ in }
        await picture("look-pick", of: marks)
        marks.testCanvas.exitPicking()
        marks.testCanvas.selectAll()
        await picture("look-chosen", of: marks)
        marks.window?.close()

        let shot = SamplePicture.draw(NSSize(width: 720, height: 480)) { context in
            context.setShadow(offset: CGSize(width: 0, height: -24), blur: 60, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            SamplePicture.draw(NSSize(width: 640, height: 400)) { context in
                context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 640, height: 400), cornerWidth: 18, cornerHeight: 18, transform: nil))
                context.clip()
                SamplePicture.page.draw(in: CGRect(x: 0, y: 0, width: 640, height: 400))
            }.draw(in: CGRect(x: 40, y: 40, width: 640, height: 400))
        }
        let see = await open(shot, margin: 40)
        see.testCanvas.addAnnotations([
            BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 200, height: 160)), BlurAnnotation(bounds: CGRect(x: 100, y: 300, width: 200, height: 60), color: .black),
            HighlightAnnotation(bounds: CGRect(x: 400, y: 0, width: 200, height: 160), color: .systemYellow), ArrowAnnotation(start: CGPoint(x: 600, y: 300), end: CGPoint(x: 760, y: 200), color: .systemRed, strokeWidth: 5),
        ])
        await picture("look-see", of: see)
        for preset in CaptureBackground.presets.dropFirst() {
            see.testState.background = preset
            await picture("look-see-\(preset.id)", of: see)
        }
        see.window?.close()

        let card = await open(white)
        card.testCanvas.addAnnotations([
            BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 200, height: 160)), HighlightAnnotation(bounds: CGRect(x: 400, y: 0, width: 200, height: 160), color: .systemYellow),
            ArrowAnnotation(start: CGPoint(x: 600, y: 300), end: CGPoint(x: 860, y: 200), color: .systemRed, strokeWidth: 5),
        ])
        card.testState.background = CaptureBackground.presets[2]
        await picture("look-card", of: card)
        card.window?.close()

        let tall = await open(SamplePicture.draw(NSSize(width: 1000, height: 6000)) { _ in
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1000, height: 6000).fill()
            for row in 0..<240 { ("Row \(row) some words of a page that a person reads, again and again and again and again" as NSString).draw(at: NSPoint(x: 20, y: 5970 - row * 25), withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black]) }
            for row in 0..<6 { SamplePicture.page.draw(in: NSRect(x: 100, y: 100 + row * 1000, width: 800, height: 500)) }
        })
        tall.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 100, y: 3000, width: 800, height: 500)))
        await picture("look-tall", of: tall)
        for zoom in [0.3, 0.6, 1.3] as [CGFloat] {
            tall.testCanvas.enclosingScrollView?.setMagnification(zoom, centeredAt: CGPoint(x: 700, y: 3300))
            await picture("look-tall-\(Int(zoom * 100))", of: tall)
        }
        tall.window?.close()
        await wait(0.3)
    }

    /// Pushes the picture around with made-up scroll events.
    private static func scrolling(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") scrolling: \(name) \(detail)") }
        for (name, size) in [("small", NSSize(width: 250, height: 210)), ("page", SamplePicture.page.size), ("long", NSSize(width: 500, height: 3_000))] {
            let controller = EditorWindowController(image: SamplePicture.hills(size), ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
            controller.showWindow(nil)
            await wait(0.6)
            guard let window = controller.window, let scroll = controller.testCanvas.enclosingScrollView as? FittingScrollView else { return check("an editor", false) }
            let canvas = controller.testCanvas
            // The place of the picture between the toolbar and the tools.
            func place() -> (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
                let safe = scroll.safeAreaInsets, picture = canvas.convert(canvas.imageRect, to: nil), all = scroll.convert(scroll.bounds, to: nil)
                return (picture.minX - all.minX, all.maxX - picture.maxX, all.maxY - safe.top - picture.maxY, picture.minY - all.minY - safe.bottom)
            }
            func push(_ x: Int32, _ y: Int32) async {
                for _ in 0..<12 {
                    CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0).flatMap(NSEvent.init(cgEvent:)).map(scroll.scrollWheel)
                }
                await wait(0.4)
            }
            func text(_ place: (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat)) -> String { "\(Int(place.left)) \(Int(place.right)) \(Int(place.top)) \(Int(place.bottom))" }
            let start = place()
            check("\(name) starts in the middle", abs(start.left - start.right) < 2 && abs(start.top - start.bottom) < 2, text(start))
            var isStill = true
            for (x, y) in [(300, 300), (-300, -300), (0, 300)] as [(Int32, Int32)] {
                await push(x, y)
                let now = place()
                isStill = isStill && abs(now.left - start.left) < 1 && abs(now.top - start.top) < 1
            }
            check("\(name) stays there", isStill && !scroll.hasVerticalScroller, text(place()))
            await picture("scrolling-\(name)", around: window.frame.insetBy(dx: -40, dy: -40))

            scroll.setMagnification(scroll.magnification * 6, centeredAt: NSPoint(x: canvas.imageRect.midX, y: canvas.imageRect.midY))
            await wait(0.2)
            // Sideways and up or down one after the other, like a wheel.
            for _ in 0..<2 { await push(400, 0); await push(0, 400) }
            let first = place()
            for _ in 0..<2 { await push(-400, 0); await push(0, -400) }
            let last = place()
            check("\(name), zoomed in, shows every corner and stops there", abs(first.left - 20) < 2 && abs(first.top - 20) < 2 && abs(last.right - 20) < 2 && abs(last.bottom - 20) < 2, "\(text(first)), \(text(last))")
            if name == "page" {
                scroll.fitContent()
                canvas.mode = .crop
                canvas.setCropSelection(CGRect(x: 0, y: 0, width: 200, height: 150))
                canvas.applyCrop()
                await wait(0.3)
                let cropped = place()
                check("a crop goes to the middle", abs(cropped.left - cropped.right) < 2 && abs(cropped.top - cropped.bottom) < 2, text(cropped))
            }
            window.close()
        }
    }

    /// Every hint of a window: is it there, how large is the area, and one
    /// picture from each end of the window.
    private static func hints(_ window: NSWindow, _ name: String) async {
        func all(_ view: NSView) -> [HintView] { (view as? HintView).map { [$0] } ?? view.subviews.flatMap(all) }
        let found = all(window.contentView?.superview ?? window.contentView!)
        for view in found {
            let frame = view.convert(view.bounds, to: nil)
            print("hint \(name): \(view.text) \(view.keys ?? "-") \(Int(frame.width))x\(Int(frame.height)) at \(Int(frame.midX)),\(Int(frame.midY))")
        }
        // As when the pointer comes and goes.
        if let view = found.last, let event = NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ) {
            view.mouseEntered(with: event)
            await wait(0.3)
            let early = HintPanel.shared.isVisible
            await wait(0.6)
            let shown = HintPanel.shared.isVisible
            view.mouseExited(with: event)
            print("\(!early && shown && !HintPanel.shared.isVisible ? "PASS" : "FAIL") \(name) hint comes and goes")
        }
        for (index, view) in [found.first, found.last, found.first { $0.text == "Translate" }].compactMap({ $0 }).enumerated() {
            HintPanel.shared.show(view)
            await wait(0.4)
            await picture("hint-\(name)-\(index)", around: window.frame.insetBy(dx: -40, dy: -40))
            HintPanel.shared.hide()
        }
    }

    private static func hud() async {
        HUD.show(icon: "doc.on.clipboard.fill", "Text copied", duration: 20)
        await wait(0.6)
        await picture("hud", around: bottomStrip(width: 520))
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
    }

    private static func choose(_ state: AppState) async {
        let screen = NSScreen.main!
        let overlay = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.isReleasedWhenClosed = false
        overlay.level = .screenSaver
        let view = SelectionOverlayView(frame: screen.frame)
        view.onWindow = { _, _ in }
        view.onWholeScreen = {}
        view.showMessage(state.preferences.areaHotkey.map { ShortcutAgain(keys: $0.displayString) })
        overlay.contentView = view
        overlay.orderFrontRegardless()
        CaptureModePicker.show(selected: .photo, onSelect: { _ in }, onDrag: { _, _, _ in })
        await wait(0.6)
        await picture("choose-start", around: screen.frame)
        let page = NSRect(x: 300, y: screen.frame.height - 700, width: 800, height: 500)
        view.clickableWindows = [.init(id: 1, rect: page)]
        NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: page.midX, y: page.minY + 90), modifierFlags: [], timestamp: 0,
            windowNumber: overlay.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ).map(view.mouseMoved)
        await wait(0.7)
        await picture("choose-window", around: screen.frame)
        let top = screen.frame.height
        view.externalDrag(.began, at: NSPoint(x: 330, y: top - 230), modifiers: [])
        view.externalDrag(.moved, at: NSPoint(x: 900, y: top - 600), modifiers: [])
        await wait(0.4)
        await picture("choose-drag", around: screen.frame)
        CaptureModePicker.hide()
        overlay.orderOut(nil)
        await wait(0.3)
    }

    /// The light on its way: out of nothing, to a window beside it, to a small one on
    /// that, and away. One row for each, a picture every 50 ms.
    private static func glide() async {
        let size = CGSize(width: 900, height: 560), scale = 0.4, count = 8
        let page = CGRect(x: 60, y: 90, width: 420, height: 330), note = CGRect(x: 560, y: 200, width: 280, height: 300), small = CGRect(x: 610, y: 260, width: 160, height: 120)
        let still = wallpaper(size)
        let sheet = SamplePicture.draw(NSSize(width: size.width * scale * Double(count), height: size.height * scale * 4)) { context in
            var focus = SelectionFocus()
            let layers = SelectionLayers()
            for (row, target) in [SelectionFocus.Target.window(page), .window(note), .window(small), .nothing].enumerated() {
                focus.aim(at: target)
                for column in 0..<count {
                    layers.update(.init(bounds: CGRect(origin: .zero, size: size))) {
                        $0.dim(aroundWindow: focus.rect, inside: focus.inside, outside: focus.outside)
                        $0.viewfinder(around: focus.rect.intersection(CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)), radius: SelectionLayers.windowRadius, share: focus.frame, dashShare: focus.dashes)
                    }
                    context.saveGState()
                    context.scaleBy(x: scale, y: scale)
                    context.translateBy(x: Double(column) * size.width, y: Double(3 - row) * size.height)
                    still.draw(in: CGRect(origin: .zero, size: size))
                    for window in [page, note, small] {
                        NSColor.white.setFill()
                        NSBezierPath(roundedRect: window, xRadius: 16, yRadius: 16).fill()
                        NSColor.black.withAlphaComponent(0.15).setStroke()
                        NSBezierPath(roundedRect: window, xRadius: 16, yRadius: 16).stroke()
                    }
                    layers.root.render(in: context)
                    context.restoreGState()
                    for _ in 0..<6 { focus.go(0.05 / 6) }
                }
                for _ in 0..<120 { focus.go(1 / 120) }
            }
        }
        guard let image = sheet.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("glide.png"))
    }

    /// The arrow keys and their magnifier, before and during a drag.
    private static func aim() async {
        let screen = NSScreen.main!
        var choice: CaptureChoice?
        let service = CaptureService()
        service.selectPicture(freezes: true) { choice = $0 }
        await wait(0.6)
        guard let view = NSApp.windows.compactMap({ $0.contentView as? SelectionOverlayView }).first, let window = view.window else { return }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ).map(window.sendEvent)
        }
        // Straight to the view: which screen gets a key depends on the real mouse.
        view.keyView = nil
        func key(_ code: Int) {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)
            ).map(view.keyDown)
        }
        let top = screen.frame.height - 200
        view.clickableWindows = []
        mouse(.mouseMoved, 362, top - 107)
        key(124)
        await wait(0.3)
        await picture("aim-start", around: NSRect(x: 200, y: top - 300, width: 700, height: 400))
        mouse(.leftMouseDown, 330, top - 30)
        mouse(.leftMouseDragged, 700, top - 82)
        mouse(.leftMouseDragged, 640, top - 300)
        key(125)
        await wait(0.3)
        // Asks macOS who would get a click there: nobody clicks.
        func takesClick(_ point: NSPoint, _ window: NSWindow) -> Bool {
            var above = 0
            for _ in 0..<500 {
                above = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: above)
                if above == window.windowNumber { return true }
                if above == 0 { return false }
            }
            return false
        }
        let holes = [NSPoint(x: 400, y: top - 120), NSPoint(x: 600, y: top - 200)], dark = [NSPoint(x: 1000, y: 500), NSPoint(x: 2, y: 2), NSPoint(x: 330, y: top - 100)]
        let see = SelectionOverlayWindow.makeWindow(screen), plain = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        plain.isOpaque = false
        plain.backgroundColor = .clear
        plain.level = .screenSaver
        for clear in [see, plain] { clear.isReleasedWhenClosed = false; clear.orderFrontRegardless() }
        await wait(0.3)
        // An empty window lets clicks through, unless it says no: that is why
        // the clear parts are safe, and that this question means something.
        let missed = (holes + dark).filter { !takesClick($0, window) }, isSafe = holes.allSatisfy { takesClick($0, see) && !takesClick($0, plain) }
        print("\(missed.isEmpty && isSafe ? "PASS" : "FAIL") aim: a click lands on the overlay everywhere \(missed)")
        see.orderOut(nil)
        plain.orderOut(nil)
        await picture("aim-drag", around: NSRect(x: 200, y: top - 460, width: 900, height: 520))
        key(126)
        mouse(.leftMouseUp, 640, top - 300)
        await wait(0.6)
        let size = CGSize(width: 310, height: 270)
        if case .region(let region) = choice?.target {
            print("\(region.rect.size == size ? "PASS" : "FAIL") aim: the area ends where the keys put it \(region.rect.size)")
        } else { print("FAIL aim: an area") }
    }

    /// The frozen screen, on the real one. Nothing of it is saved. Run it
    /// alone: a busy Mac makes the stills late, and then the screen stays live.
    private static func freeze(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") freeze: \(name) \(detail)") }
        let service = state.captureService, screen = NSScreen.main!
        let sample = FrozenScreens.testStill
        FrozenScreens.testStill = nil
        var stills: [StillWindow] { NSApp.windows.compactMap { $0 as? StillWindow }.filter(\.isVisible) }
        var overlays: [NSWindow] { NSApp.windows.filter { $0.isVisible && $0.contentView is SelectionOverlayView } }
        func content(_ window: NSWindow?) -> CGImage? { window?.contentView?.layer?.contents.map { $0 as! CGImage } }

        // White on white: only the shadow shows where one window ends.
        func white(_ frame: NSRect, _ level: Int) -> NSWindow {
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.backgroundColor = .white
            window.orderFrontRegardless()
            window.level = NSWindow.Level(level)
            return window
        }
        let page = white(NSRect(x: 200, y: 200, width: 900, height: 700), floor + 1), note = white(NSRect(x: 400, y: 400, width: 400, height: 300), floor + 2)
        await wait(0.6)
        do {
            let all = try await CaptureService.shareableContent()
            guard let display = all.displays.first(where: { $0.displayID == screen.displayID }) else { return }
            let mine = all.windows.filter { [page, note].map { CGWindowID($0.windowNumber) }.contains($0.windowID) }
            let filter = SCContentFilter(display: display, including: mine)
            let area = CGRect(x: 550, y: screen.frame.height - 398, width: 100, height: 30)
            func darkest(_ image: CGImage) -> Int { rgba(image).enumerated().filter { $0.offset % 4 < 3 }.map { Int($0.element) }.min() ?? -1 }
            let new = try await CaptureService.still(filter, area: area, pixels: CaptureService.pixels(area.size, filter))
            let config = CaptureService.screenshotConfiguration()
            config.sourceRect = area
            config.width = new.width
            config.height = new.height
            let old = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            check("a white window on a white page has its shadow", darkest(new) < 250, "darkest \(darkest(new)), with the older call \(darkest(ImageEncoder.normalized(old)))")
        } catch { check("shadows", false, "\(error)") }
        // Captura's own windows by themselves, and Option for the opposite.
        for flips in [false, true] {
            let choice = CaptureChoice(target: .window(CGWindowID(note.windowNumber)), source: "Captura", flipsShadow: flips)
            let capture = await service.capture(choice, shadow: true)
            let margin: CGFloat = flips ? 0 : 40
            check("a window \(flips ? "with Option" : "with its shadow")", capture?.shadowMargin == margin
                && capture?.image.size == NSSize(width: 400 + 2 * margin, height: 300 + 2 * margin), "\(capture?.image.size ?? .zero)")
        }
        // With an open popover that sticks out of the window.
        let popover = white(NSRect(x: 700, y: 350, width: 300, height: 200), floor + 3)
        popover.backgroundColor = .red
        note.addChildWindow(popover, ordered: .above)
        await wait(0.4)
        let both = await service.capture(CaptureChoice(target: .window(CGWindowID(note.windowNumber)), source: "Captura"))?.image
        check("a popover does not make its window smaller", both?.size == NSSize(width: 600, height: 350) || both?.size == NSSize(width: 400, height: 300), "\(both?.size ?? .zero)")
        note.removeChildWindow(popover)
        popover.orderOut(nil)
        page.orderOut(nil)
        note.orderOut(nil)

        // How long people wait for it.
        var used: [Int] = []
        for round in 1...6 {
            // The same without a still, to compare.
            state.captureDelay = 3
            let live = CACurrentMediaTime()
            state.startPhoto()
            let openLive = CACurrentMediaTime() - live
            CaptureModePicker.hide()
            service.dismissSelectionUI()
            state.captureDelay = 0
            await wait(0.3)
            let started = CACurrentMediaTime()
            state.startPhoto()
            let open = CACurrentMediaTime() - started
            for _ in 0..<200 where stills.count < NSScreen.screens.count { try? await Task.sleep(for: .milliseconds(3)) }
            let still = CACurrentMediaTime() - started
            check("round \(round) freezes in time", still < FrozenScreens.patience, "overlay \(Int(open * 1000)) ms (live \(Int(openLive * 1000)) ms), still \(Int(still * 1000)) ms")
            CaptureModePicker.hide()
            service.dismissSelectionUI()
            await wait(0.4)
            check("round \(round) leaves nothing behind", stills.isEmpty && overlays.isEmpty)
            used.append(memory())
        }
        // One still of a large display is 34 MB.
        check("the memory comes back", used.last! - used[1] < 30, "\(used) MB")

        // The same pixels on the screen as in the still.
        state.startPhoto()
        await wait(0.6)
        if let window = stills.first(where: { $0.frame == screen.frame }), let still = content(window),
           let all = try? await CaptureService.shareableContent(),
           let display = all.displays.first(where: { $0.displayID == screen.displayID }),
           let mine = all.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
            let filter = SCContentFilter(display: display, including: [mine])
            let shown = try? await CaptureService.still(filter, pixels: CGSize(width: still.width, height: still.height))
            let a = rgba(ImageEncoder.normalized(still)), b = shown.map(rgba) ?? []
            let worst = a.count == b.count ? zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } : 255
            check("the still on the screen is exactly the screen", worst <= 1, "largest difference \(worst) of 255, \(still.width)x\(still.height)")
        } else { check("a still to look at", false) }

        // From mode to mode.
        let first = content(stills.first), window = overlays.first
        func press(_ mode: Int) async {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, characters: "\(mode)", charactersIgnoringModifiers: "\(mode)", isARepeat: false, keyCode: [18, 19, 20, 21][mode - 1]
            ).map { NSApp.postEvent($0, atStart: false) }
            await wait(0.5)
        }
        await press(4)
        check("Text keeps the same moment", CaptureModePicker.selectedMode == .text && content(stills.first) === first && first != nil)
        await press(2)
        check("Video is live, in the same windows", CaptureModePicker.selectedMode == .video && stills.isEmpty && overlays.first === window && overlays.count == NSScreen.screens.count)
        await press(3)
        check("Scroll is live", CaptureModePicker.selectedMode == .scroll && stills.isEmpty)
        await press(1)
        check("Photo freezes again, at a new moment", stills.count == NSScreen.screens.count && content(stills.first) !== first)
        let old = content(stills.first)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await wait(0.6)
        check("another desktop asks again, with a new still", CaptureModePicker.selectedMode == .photo && overlays.count == NSScreen.screens.count
            && stills.count == NSScreen.screens.count && content(stills.first) !== old)
        CaptureModePicker.hide()
        service.dismissSelectionUI()
        await wait(0.3)

        state.captureDelay = 3
        state.startPhoto()
        await wait(0.5)
        check("with a delay the screen stays live", overlays.count == NSScreen.screens.count && stills.isEmpty)
        CaptureModePicker.hide()
        service.dismissSelectionUI()
        state.captureDelay = 0
        await wait(0.3)

        // A real area, live and from the still: the same way and the same size.
        for freezes in [true, false] {
            var choice: CaptureChoice?
            service.selectPicture(freezes: freezes) { choice = $0 }
            await wait(0.5)
            let view = overlays.first?.contentView as? SelectionOverlayView
            view?.externalDrag(.began, at: NSPoint(x: 100.2, y: 100.4), modifiers: [])
            view?.externalDrag(.moved, at: NSPoint(x: 400, y: 300), modifiers: [])
            view?.externalDrag(.ended, at: NSPoint(x: 400, y: 300), modifiers: [])
            guard let choice else { check("an area is chosen", false); continue }
            let capture = await service.capture(choice)
            let pixels = capture?.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            check("an area \(freezes ? "from the still" : "taken live")", (choice.still != nil) == freezes && pixels?.width == Int(300 * screen.backingScaleFactor)
                && capture?.image.size == NSSize(width: 300, height: 199.5), "\(capture?.image.size ?? .zero)")
            await wait(0.6)
        }
        check("all gone at the end", stills.isEmpty && overlays.isEmpty)
        FrozenScreens.testStill = sample
    }

    private static func rgba(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    /// What Activity Monitor would say, in MB.
    private static func memory() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint / 1_048_576)
    }

    /// The bar and the overlay of the running app, without the real mouse:
    /// every way to change the mode and to say what to capture.
    private static func modes(_ state: AppState) async {
        let service = state.captureService
        var bar: NSPanel? { NSApp.windows.first { CaptureModePicker.isBar($0) } as? NSPanel }
        var overlay: SelectionOverlayView? {
            NSApp.windows.filter { $0.isVisible && !$0.ignoresMouseEvents }.compactMap { $0.contentView as? SelectionOverlayView }.first
        }
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") modes: \(name)") }
        func isOn(_ mode: CaptureMode) -> Bool {
            CaptureModePicker.selectedMode == mode && service.isSelectionActive
                && (overlay?.onWindow != nil) == (mode == .photo || mode == .video)
        }
        func press(_ key: String, _ code: UInt16 = 0) async {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: bar?.windowNumber ?? 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            ).map { NSApp.postEvent($0, atStart: false) }
            await wait(0.4)
        }
        func mouse(_ window: NSWindow?, _ points: NSPoint...) async {
            guard let window else { return }
            for (type, point) in [(NSEvent.EventType.leftMouseDown, points[0])] + points.dropFirst().map({ (.leftMouseDragged, $0) }) + [(.leftMouseUp, points.last!)] {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(window.sendEvent)
                await wait(0.05)
            }
            await wait(0.4)
        }

        state.startPhoto()
        await wait(0.8)
        check("opens on photo", isOn(.photo))
        await picture("modes-photo", around: NSScreen.main!.frame)
        await mouse(bar, NSPoint(x: 101, y: 26))
        check("click on Video", isOn(.video))
        await wait(0.3)
        await picture("modes-video", around: NSScreen.main!.frame)
        await press("3"); check("3 is scroll", isOn(.scroll))
        await press("&", 18); check("the first key of a French keyboard is photo", isOn(.photo))
        await press("4"); check("4 is text", isOn(.text))
        await picture("modes-text", around: NSScreen.main!.frame)
        await press("\t", 48); check("tab goes back to photo", isOn(.photo))
        for _ in 0..<9 { await press("\t", 48) }
        check("tab goes around", isOn(.video))
        CaptureModePicker.hide()
        service.dismissSelectionUI()
        await wait(0.3)
        check("no overlay is left behind", overlay == nil)
        state.startRecording()
        await wait(0.3)
        check("the recording shortcut opens video", isOn(.video))
        CaptureModePicker.hide()
        service.dismissSelectionUI()
        await wait(0.3)

        // The shortcut that opened it, again, after another choice in the bar.
        // Only the countdown: nothing is recorded.
        state.preferences.recordCountdown = true
        func isCounting() async -> Bool {
            for _ in 0..<100 where !RecordingController.testIsCounting { await wait(0.01) }
            return RecordingController.testIsCounting && RecordingController.testTarget == "Whole screen"
        }
        state.hotkeyCapture(.photo, \.areaHotkey)
        await wait(0.5)
        await mouse(bar, NSPoint(x: 101, y: 26))
        await picture("modes-again", around: NSScreen.main!.frame)
        check("Video keeps the shortcut that opened it", isOn(.video))
        state.hotkeyCapture(.photo, \.areaHotkey)
        check("it counts down for the whole screen", await isCounting() && overlay == nil && bar == nil)
        await picture("modes-again-counting", around: NSScreen.main!.frame)
        state.hotkeyCapture(.photo, \.areaHotkey)
        check("once more changes nothing", RecordingController.testIsCounting && !service.isSelectionActive)
        EscapeKey.pressed()
        check("Escape stops it", RecordingController.active == nil)
        state.hotkeyCapture(.video, \.recordHotkey)
        await wait(0.3)
        state.hotkeyCapture(.video, \.recordHotkey)
        check("the same with the shortcut for video", await isCounting())
        EscapeKey.pressed()
        state.startRecording()
        await wait(0.3)
        service.pickWholeScreen()
        await wait(0.3)
        check("the button leads to the options", RecordingController.isPreparing && !RecordingController.testIsCounting)
        RecordingController.testClose()
        // The way back from the options, and a display that changes meanwhile.
        for name in ["after Choose something else", "after a display changed"] {
            state.hotkeyCapture(.photo, \.areaHotkey)
            await wait(0.3)
            await press("2")
            if name.hasSuffix("else") {
                service.pickWholeScreen()
                RecordingController.testChangeTarget()
            } else {
                service.onScreensChanged?(true)
            }
            await wait(0.5)
            check("\(name) it is still Video", isOn(.video))
            state.hotkeyCapture(.photo, \.areaHotkey)
            check("\(name) the shortcut still records", await isCounting())
            EscapeKey.pressed()
        }
        state.hotkeyCapture(.photo, \.areaHotkey)
        await wait(0.3)
        await press("2")
        if let overlay, let message = overlay.subviews.first {
            await picture("modes-again-message", around: message.frame.insetBy(dx: -20, dy: -20))
            await mouse(overlay.window, NSPoint(x: message.frame.maxX - 130, y: message.frame.midY))
        }
        check("a click on the keys records too", await isCounting())
        EscapeKey.pressed()
        for (name, open, key) in [
            ("another photo shortcut", { state.hotkeyCapture(.photo, \.areaHotkey) }, "2"), ("a shortcut after the menu", { state.startPhoto() }, "2"),
            ("the same one in Text", { state.hotkeyCapture(.photo, \.windowHotkey) }, "4"),
        ] {
            open()
            await wait(0.3)
            await press(key)
            state.hotkeyCapture(.photo, \.windowHotkey)
            await wait(0.3)
            check("\(name) goes to photo", isOn(.photo) && RecordingController.active == nil)
            CaptureModePicker.hide()
            service.dismissSelectionUI()
            await wait(0.3)
        }

        // The shortcut for the whole screen, while the screen stands still and
        // an area is half done: the picture is the still. In this run the
        // still is made up, so the real screen would look different.
        let preferences = state.preferences
        preferences.copyToClipboardAfterCapture = false
        preferences.autoSaveToFolder = false
        preferences.openEditorAfterCapture = false
        CaptureCard.testPointer = .zero
        state.hotkeyCapture(.video, \.recordHotkey)
        await wait(0.3)
        await press("1")
        let before = state.historyService.items.count
        state.hotkeyCapture(.video, \.recordHotkey)
        for _ in 0..<50 where state.historyService.items.count == before { await wait(0.1) }
        check("the video shortcut takes a photo when Photo was chosen", state.historyService.items.count == before + 1 && RecordingController.active == nil)
        CaptureCard.close()
        await wait(0.3)
        for mode in [CaptureMode.photo, .text] {
            mode == .photo ? state.startPhoto() : state.startOCRCapture()
            await wait(0.5)
            let count = state.historyService.items.count
            overlay?.externalDrag(.began, at: NSPoint(x: 100, y: 100), modifiers: [])
            overlay?.externalDrag(.moved, at: NSPoint(x: 300, y: 300), modifiers: [])
            state.fullscreenHotkey()
            for _ in 0..<50 where state.historyService.items.count == count { await wait(0.1) }
            let taken = state.historyService.items.first.flatMap(state.historyService.image)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let isStill = taken.flatMap { taken in FrozenScreens.testStill.map { still in
                taken.width == still.width && zip(rgba(taken), rgba(ImageEncoder.normalized(still))).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
            } } == true
            check("the whole screen shortcut takes the frozen screen, from \(mode)", state.historyService.items.count == count + 1 && isStill)
            check("and the selection is gone, from \(mode)", overlay == nil && !service.isSelectionActive && bar == nil)
            CaptureCard.close()
            await wait(0.3)
        }
        CaptureCard.testPointer = nil

        // What a drag and a click pick. Nothing is captured here.
        var picked: [CaptureTarget?] = []
        func choose(_ act: (SelectionOverlayView) async -> Void) async -> CaptureTarget? {
            picked = []
            service.selectTarget(afterFlash: false) { picked.append($0) }
            await wait(0.2)
            guard let overlay else { return nil }
            overlay.clickableWindows = [
                .init(id: 7, rect: NSRect(x: 300, y: 300, width: 300, height: 200)),
                .init(id: 8, rect: NSRect(x: 200, y: 200, width: 600, height: 400)),
            ]
            await act(overlay)
            service.dismissSelectionUI()
            await wait(0.1)
            return picked.count == 1 ? picked[0] : nil
        }
        func isWindow(_ target: CaptureTarget?, _ id: CGWindowID) -> Bool { if case .window(id) = target { true } else { false } }
        check("a click picks the window in front", isWindow(await choose { await mouse($0.window, NSPoint(x: 400, y: 400)) }, 7))
        check("a click picks the window behind it", isWindow(await choose { await mouse($0.window, NSPoint(x: 700, y: 400)) }, 8))
        check("a click on the desktop does nothing", await choose { await mouse($0.window, NSPoint(x: 100, y: 100)) } == nil)
        check("a very thin drag is not a click", await choose {
            await mouse($0.window, NSPoint(x: 300, y: 400), NSPoint(x: 400, y: 400), NSPoint(x: 500, y: 400))
        } == nil)
        let area = await choose { await mouse($0.window, NSPoint(x: 350, y: 350), NSPoint(x: 400, y: 400), NSPoint(x: 550, y: 450)) }
        if case .region(let region) = area { check("a drag picks an area", region.cocoaRect.size == NSSize(width: 200, height: 100)) } else { check("a drag picks an area", false) }
        let whole = await choose { view in
            guard let message = view.subviews.first else { return }
            await picture("modes-message", around: message.frame.insetBy(dx: -20, dy: -20))
            // From right to left, until the button takes the click.
            for x in stride(from: message.frame.maxX - 125, to: message.frame.midX, by: -20) where picked.isEmpty {
                await mouse(view.window, NSPoint(x: x, y: message.frame.midY))
            }
        }
        if case .screen(let id) = whole { check("the button picks the whole screen", id == NSScreen.main!.displayID) } else { check("the button picks the whole screen", false) }

        let again = await choose { _ in service.pickWholeScreen(); service.pickWholeScreen() }
        if case .screen = again { check("the shortcut again picks the whole screen, once", true) } else { check("the shortcut again picks the whole screen, once", false) }
        check("not in the middle of a drag", await choose { view in
            view.externalDrag(.began, at: NSPoint(x: 100, y: 100), modifiers: [])
            view.externalDrag(.moved, at: NSPoint(x: 200, y: 200), modifiers: [])
            service.pickWholeScreen()
        } == nil)
        _ = await choose { view in
            if let message = view.subviews.first { await mouse(view.window, NSPoint(x: message.frame.maxX - 40, y: message.frame.midY)) }
            check("Cancel cancels", picked.count == 1 && picked[0] == nil)
        }

        // While a recording runs.
        var changed: [CaptureMode] = []
        CaptureModePicker.show(selected: .photo, canRecord: false, onSelect: { changed.append($0) }, onDrag: { _, _, _ in })
        await wait(0.4)
        await mouse(bar, NSPoint(x: 101, y: 26))
        await press("2")
        check("no second recording", changed.isEmpty)
        await press("\t", 48)
        check("tab passes over video", changed == [.scroll])
        if let bar { await picture("modes-recording", around: bar.frame.insetBy(dx: -20, dy: -20)) }
        CaptureModePicker.hide()
    }

    /// How long the app stands still with a picture of a 5K display.
    private static func speed(_ state: AppState) async {
        func time(_ name: String, _ work: () -> Void) {
            let start = CACurrentMediaTime()
            work()
            print("speed: \(name) \(Int((CACurrentMediaTime() - start) * 1000)) ms")
        }
        let large = SamplePicture.draw(NSSize(width: 2560, height: 1440)) { _ in SamplePicture.page.draw(in: NSRect(x: 0, y: 0, width: 2560, height: 1440)) }
        let history = state.historyService
        var item: HistoryItem?
        time("record") { item = history.record(Capture(image: large, source: "Lake")) }
        guard let item else { return }
        await RunningWrites.finish()
        for _ in 0..<2 {
            var editor: EditorWindowController?
            time("open the editor") { editor = EditorWindowController(image: large, ocrService: OCRService(), preferences: state.preferences, documentURL: history.documentURL(for: item), copiesOnOpen: false) }
            guard let editor else { return }
            history.follow(editor, of: item)
            time("show it") { editor.showWindow(nil) }
            await wait(0.5)
            time("one mark") { editor.testCanvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 100, y: 100, width: 900, height: 500), color: .systemRed, strokeWidth: 6)) }
            time("close it") { editor.window?.close() }
            await RunningWrites.finish()
        }
        time("a file to drag") { _ = history.exportURL(for: item) }
        time("keep on top") { state.keepOnTop(item) }
        time("copy") { state.copy(item, to: Clipboard.pasteboard) }
    }

    /// An update must not lose or change what people already have. Give it a
    /// COPY of a real Recents folder: `-oldRecents <folder>`, the one that has
    /// `Captura/History` in it.
    private static func oldRecents(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") old Recents: \(name) \(detail)") }
        guard let path = UserDefaults.captura.string(forKey: "oldRecents"), !path.contains("Application Support") else { return check("a copy is given", false) }
        let folder = URL(fileURLWithPath: path), directory = folder.appendingPathComponent("Captura/History")
        // Marks without a picture are left from older versions; those may go.
        func names() -> Set<String> {
            let all = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            return all.filter { $0.hasSuffix(".png") || $0.hasSuffix(".captura") && all.contains($0.replacingOccurrences(of: ".captura", with: ".png")) }
        }
        func bytes() -> [String: Data] { Dictionary(uniqueKeysWithValues: names().compactMap { name in (try? Data(contentsOf: directory.appendingPathComponent(name))).map { (name, $0) } }) }
        let before = bytes(), started = Date()
        let history = HistoryService(folder: folder)
        history.keepsDays = 365
        for _ in 0..<200 where history.items.isEmpty { await wait(0.02) }
        check("all are listed", history.items.count == before.keys.filter { $0.hasSuffix(".png") }.count, "\(history.items.count) in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        await history.clean()
        check("cleaning takes nothing away", bytes() == before)
        var slowest = 0.0, unreadable: [String] = []
        for item in history.items {
            let start = Date()
            await history.loadThumbnail(of: item)
            slowest = max(slowest, Date().timeIntervalSince(start))
            if history.finished(item) == nil || history.exportURL(for: item) == nil { unreadable.append(item.id) }
        }
        check("all can be opened, copied and dragged", unreadable.isEmpty, "\(unreadable), slowest small picture \(String(format: "%.2f", slowest)) s")
        for item in history.items where FileManager.default.fileExists(atPath: history.documentURL(for: item).path) {
            guard let image = history.image(for: item) else { continue }
            let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, documentURL: history.documentURL(for: item), copiesOnOpen: false)
            let marks = editor.testCanvas.annotations.count
            editor.window?.close()
            check("marks come back", marks > 0 || (try? Data(contentsOf: history.documentURL(for: item)))?.isEmpty == false, "\(item.id): \(marks)")
        }
        check("looking changes nothing", bytes() == before)
    }

    /// The new screenshot in the corner, with a made-up pointer. Nothing is
    /// copied or saved.
    private static func card(looks: Bool) async {
        var done: [String] = []
        let away = NSPoint(x: 100, y: 500)
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") card: \(name)") }
        func show(_ image: NSImage, isCopied: Bool = true, isSaving: Bool = false) -> CaptureCard {
            CaptureCard.testPointer = away
            done = []
            return CaptureCard.show(image, isCopied: isCopied, isSaving: isSaving, folder: "Desktop", actions: .init(
                edit: { done.append("edit") }, copy: { done.append("copy") },
                save: { done.append("save"); return nil }, prepare: { done.append("prepare") }, file: { done.append("file"); return nil }
            ))
        }
        func around(_ card: CaptureCard) -> NSRect { card.testPanel.frame }
        func click(_ card: CaptureCard, _ x: CGFloat, _ y: CGFloat) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: card.testPanel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(card.testPanel.sendEvent)
                await wait(0.05)
            }
            await wait(0.3)
        }

        let page = SamplePicture.page
        var card = show(page)
        guard !looks else { return await cardShapes(show, around) }
        await wait(0.6)
        await picture("card-new", around: around(card))
        await picture("card-screen", around: NSScreen.main!.frame)
        CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
        await wait(0.5)
        check("the file is made early, once", done == ["prepare"])
        await picture("card-hover", around: around(card))
        // The name of a corner button takes the place of the words in the middle.
        func names(_ view: NSView) -> [HintView] { (view as? HintView).map { [$0] } ?? view.subviews.flatMap(names) }
        let corners = names(card.testPanel.contentView!)
        check("every corner has a name", Set(corners.map(\.text)) == ["Close", "Keep on top", "Copy", "Save to Desktop"])
        if let corner = corners.first(where: { $0.text == "Save to Desktop" }), let event = NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: card.testPanel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ) {
            corner.mouseEntered(with: event)
            await wait(0.8)
            check("no label beside the pointer", !HintPanel.shared.isVisible)
            await picture("card-corner", around: around(card))
            corner.mouseExited(with: event)
        }
        await wait(6)
        check("stays under the pointer", CaptureCard.current === card)
        CaptureCard.testPointer = away
        await wait(2)
        check("stays a little after the pointer left", CaptureCard.current === card)
        await wait(1.8)
        check("then goes away", CaptureCard.current == nil && !card.testPanel.isVisible)

        let size = card.testPanel.frame.size
        for (name, x, y) in [("copy", 70, 70), ("edit", size.width / 2, size.height / 2), ("save", size.width - 70, 70), ("close", 70, size.height - 70), ("picture", size.width / 2 + 40, 60)] {
            card = show(page)
            CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
            await wait(0.5)
            done = []
            await click(card, x, y)
            let wanted = name == "close" ? [] : [name == "picture" ? "edit" : name]
            // Saving failed here, so the card stays for another try.
            check("\(name) works", done == wanted && (CaptureCard.current == nil) == (name != "save"))
        }
        let old = show(page)
        card = show(page)
        check("a new one replaces the old one", CaptureCard.current === card && !old.testPanel.isVisible)
        CaptureCard.close()
        check("gone at once for the next screenshot", !card.testPanel.isVisible)
    }

    /// One screenshot all the way through the app. Start it with a temporary
    /// folder and without copying, see scripts/test.sh; the picture leaves
    /// Recents again at the end.
    private static func realCard(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") real card: \(name)") }
        let preferences = state.preferences, history = state.historyService, folder = preferences.saveDirectory
        guard !preferences.copyToClipboardAfterCapture, preferences.autoSaveToFolder, !preferences.openEditorAfterCapture,
              folder.path.contains("captura-card-test") else { return check("started with test settings", false) }
        func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") } }
        await wait(1)
        CaptureCard.testPointer = .zero
        state.handleCapture(Capture(image: SamplePicture.page, source: "Lake"))
        guard let card = CaptureCard.current, let item = history.items.first else { return check("the card is shown", false) }
        let editors = { NSApp.windows.filter { $0.windowController is EditorWindowController && $0.isVisible } }
        check("no editor opens", editors().isEmpty)
        for _ in 0..<40 where card.model.saved == nil { await wait(0.1) }
        check("saved once, and the card knows where", files().count == 1 && card.model.saved?.lastPathComponent == files().first)
        CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
        let exports = TestRun.folder.appendingPathComponent("Captura/History/Exports")
        for _ in 0..<100 where ((try? FileManager.default.contentsOfDirectory(atPath: exports.path)) ?? []).isEmpty { await wait(0.1) }
        let made = Date()
        let file = history.exportURL(for: item)
        check("the file to drag is ready at once", Date().timeIntervalSince(made) < 0.05 && file.map { NSImage(contentsOf: $0) != nil } == true)
        let middle = NSPoint(x: card.testPanel.frame.width / 2, y: card.testPanel.frame.height / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSEvent.mouseEvent(
                with: type, location: middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: card.testPanel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ).map(card.testPanel.sendEvent)
            await wait(0.05)
        }
        await wait(0.8)
        check("Edit opens this picture", editors().count == 1 && EditorWindowController.focus(documentURL: history.documentURL(for: item)) && CaptureCard.current == nil)
        editors().forEach { $0.close() }
        await wait(0.3)
        // Covered from Recents while its card still waits.
        let board = NSPasteboard.general.changeCount
        state.handleCapture(Capture(image: SamplePicture.page, source: "Lake"))
        if let covered = history.items.first {
            let cover = AnnotationStore.makeDocument(annotations: [BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 700, height: 440), blurRadius: 24)], background: .none, padding: 0)
            try? Data("broken".utf8).write(to: history.documentURL(for: covered))
            CaptureCard.current?.testCopy()
            check("Copy never takes the picture without its edits", HUD.message == "The picture could not be made ready" && NSPasteboard.general.changeCount == board)
            try? JSONEncoder().encode(cover).write(to: history.documentURL(for: covered))
            state.handleCapture(Capture(image: SamplePicture.page, source: "Lake"))
            await state.openFromHistory(covered)?.value
            check("the card of another picture stays", CaptureCard.current != nil)
            if let newest = history.items.first { await state.openFromHistory(newest)?.value }
            check("the card leaves when its picture opens", CaptureCard.current == nil)
            editors().forEach { $0.close() }
            await wait(0.3)
            for made in history.items.prefix(2) { history.delete(made) }
            await RunningWrites.finish()
            check("their files are gone too", files().count == 1)
        }
        // The next screenshot of a set: the old card leaves, both are kept.
        state.handleCapture(Capture(image: SamplePicture.page, source: "Lake"))
        let second = history.items.first
        check("both screenshots are in Recents", second != item && history.items.contains(item))
        for _ in 0..<40 where files().count < 2 { await wait(0.1) }
        check("both are saved", files().count == 2)
        CaptureCard.close()
        CaptureCard.testPointer = nil
        // Deleting before the original is written would leave a file behind.
        for made in [item, second].compactMap({ $0 }) {
            for _ in 0..<50 where !FileManager.default.fileExists(atPath: made.url.path) { await wait(0.1) }
            history.delete(made)
        }
        check("Recents is as before", !history.items.contains(item))
    }

    /// The card pushed away with two fingers, and kept on top.
    private static func pinned(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") pinned: \(name) \(detail)") }
        let history = state.historyService, screen = NSScreen.main!
        var kept: [String] = []
        func show(_ image: NSImage? = nil, _ item: HistoryItem? = nil) -> CaptureCard {
            CaptureCard.testPointer = NSPoint(x: 100, y: 500)
            return CaptureCard.show(image ?? SamplePicture.page, isCopied: true, isSaving: false, folder: "Desktop", actions: .init(
                edit: {}, copy: {}, save: { nil }, prepare: {}, file: { nil },
                keepOnTop: { kept.append("keep"); if let item { state.keepOnTop(item, from: $0) } }, delete: { kept.append("delete") }
            ))
        }
        // Only made for this window, never sent to the system.
        func swipe(_ card: CaptureCard, _ x: Double, _ y: Double) async {
            for (phase, part) in [(1, 0.0), (2, 0.5), (2, 0.5), (4, 0)] {
                guard let made = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) else { return }
                made.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                made.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                made.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: y * part)
                made.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: x * part)
                guard let event = NSEvent(cgEvent: made) else { return }
                card.testPanel.sendEvent(event)
                await wait(0.03)
                if phase == 2 { moved = card.testPanel.frame.origin }
            }
        }
        var moved = NSPoint.zero
        for (name, x, y) in [("one side", 90.0, 0.0), ("the other side", -90, 0), ("down", 5, -90), ("down", 5, 90)] {
            let card = show()
            await wait(0.4)
            let home = card.testPanel.frame.origin
            await swipe(card, x, y)
            let isDown = x == 5, followed = isDown ? moved.y < home.y - 50 && moved.x == home.x : abs(moved.x - home.x) > 50 && moved.y == home.y
            if isDown, moved == home {
                // One of the two ways is up.
                check("up does nothing", CaptureCard.current === card)
                CaptureCard.close()
                continue
            }
            check("pushed to \(name)", followed && CaptureCard.current == nil, "\(home) \(moved)")
        }
        var card = show()
        await wait(0.4)
        let home = card.testPanel.frame.origin
        await swipe(card, 24, 0)
        await wait(0.4)
        check("a small push comes back", moved != home && card.testPanel.frame.origin == home && CaptureCard.current === card)
        CaptureCard.testVoiceOver = true
        await wait(7)
        check("the card waits while VoiceOver runs", CaptureCard.current === card)
        CaptureCard.testVoiceOver = false
        CaptureCard.close()

        guard let item = history.record(Capture(image: SamplePicture.page, source: "Lake")),
              let small = history.record(Capture(image: SamplePicture.hills(NSSize(width: 700, height: 4000)), source: "Lake")) else { return }
        func menu(_ panel: NSWindow, _ point: NSPoint) -> NSMenu? {
            guard let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return nil }
            var view = panel.contentView?.hitTest(point)
            while let here = view { if let menu = here.menu(for: event) { return menu }; view = here.superview }
            return nil
        }
        func mouse(_ panel: NSWindow, _ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1) async {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1
            ).map(panel.sendEvent)
            await wait(0.05)
        }
        card = show(SamplePicture.page, item)
        await wait(0.4)
        let center = NSPoint(x: card.testPanel.frame.width / 2, y: 90)
        check("right-click on the card", menu(card.testPanel, center)?.items.map(\.title) == ["Keep on top", "Move to the Trash"])
        CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
        await wait(0.4)
        let place = card.testPanel.frame.insetBy(dx: CaptureCard.room, dy: CaptureCard.room), size = card.testPanel.frame.size
        await picture("pinned-before", around: card.testPanel.frame)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { await mouse(card.testPanel, type, NSPoint(x: size.width - 69, y: size.height - 69)) }
        guard let pin = PinnedPicture.all.first else { return check("the pin keeps it on top", false) }
        await wait(0.08)
        await picture("pinned-growing", around: NSRect(x: screen.frame.maxX - 620, y: screen.frame.minY, width: 620, height: 460))
        await wait(0.6)
        check("the pin keeps it on top", CaptureCard.current == nil && abs(pin.glass.maxX - place.maxX) < 1 && abs(pin.glass.minY - place.minY) < 1 && pin.glass.width <= 480 + 2 * CaptureCardModel.rim, "\(pin.glass)")
        check("it never takes the keyboard", !pin.canBecomeKey && !pin.canBecomeMain && pin.level.rawValue < NSWindow.Level.statusBar.rawValue)
        check("it is in pictures, the card is not", CaptureService.isShown(pin) && !CaptureService.isShown(card.testPanel))
        await picture("pinned", around: pin.frame)

        guard let handle = pin.contentView.flatMap(find) else { return check("it can be moved", false) }
        let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        handle.mouseEntered(with: enter)
        await wait(0.4)
        await picture("pinned-hover", around: pin.frame)
        check("right-click on it", menu(pin, NSPoint(x: 200, y: 100))?.items.map(\.title) == ["Copy", "Edit", "Close"])
        func drag(from: NSPoint, by: CGSize) async {
            let start = pin.convertPoint(toScreen: from)
            PinHandleView.testPointer = start
            await mouse(pin, .leftMouseDown, from)
            for step in 1...4 {
                PinHandleView.testPointer = NSPoint(x: start.x + by.width * CGFloat(step) / 4, y: start.y + by.height * CGFloat(step) / 4)
                await mouse(pin, .leftMouseDragged, from)
            }
            await mouse(pin, .leftMouseUp, from)
        }
        let room = PinnedPicture.room
        var before = pin.glass
        await drag(from: NSPoint(x: 200, y: 100), by: CGSize(width: -300, height: 200))
        check("it moves from anywhere", pin.glass == before.offsetBy(dx: -300, dy: 200))
        before = pin.glass
        await drag(from: NSPoint(x: room + 6, y: room + 6), by: CGSize(width: 160, height: 20))
        let shape = (pin.glass.width - 16) / (pin.glass.height - 16), wanted = (before.width - 16) / (before.height - 16)
        check("a corner makes it smaller, in the same shape", pin.glass.width == before.width - 160 && abs(shape - wanted) < 0.02 && pin.glass.maxX == before.maxX && pin.glass.maxY == before.maxY, "\(shape) \(wanted)")
        await wait(0.2)
        await picture("pinned-small", around: pin.frame)
        await drag(from: NSPoint(x: pin.frame.width - room - 8, y: pin.frame.height - room - 8), by: CGSize(width: -2_000, height: -2_000))
        check("it never gets too small", min(pin.glass.width, pin.glass.height) == 48 + 16, "\(pin.glass.size)")

        // The corner is for resizing, right up to the cross.
        await wait(0.3)
        for step in [8.0, 10, 13, 16, 19] {
            let point = NSPoint(x: room + step, y: pin.frame.height - room - step)
            let isFree = pin.contentView?.hitTest(point) is PinHandleView
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { await mouse(pin, type, point) }
            check("a press in the corner does not close it, \(step)", isFree && PinnedPicture.all.count == 1)
        }
        check("and the cross is next to it", !(pin.contentView?.hitTest(NSPoint(x: room + 24, y: pin.frame.height - room - 24)) is PinHandleView))

        state.keepOnTop(item)
        check("the same picture only once", PinnedPicture.all.count == 1)
        await wait(0.3)
        for clicks in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { await mouse(pin, type, NSPoint(x: pin.frame.width / 2, y: room + 14), clicks: clicks) }
        }
        await wait(0.6)
        let document = history.documentURL(for: item)
        check("double-click opens the editor", EditorWindowController.isOpen(documentURL: document))
        let editor = NSApp.windows.compactMap { $0.windowController as? EditorWindowController }.first
        editor?.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 700, height: 440)))
        editor?.window?.close()
        await wait(0.3)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { await mouse(pin, type, NSPoint(x: room + 29, y: pin.frame.height - room - 29)) }
        await wait(0.4)
        check("the cross closes it", PinnedPicture.all.isEmpty && !pin.isVisible)

        // Covered in the moment before it appears.
        let black = RegressionTests.canvas(1400, 900) { $0.fill(CGRect(x: 0, y: 0, width: 1400, height: 900)) }
        PinnedPicture.show(SamplePicture.hills(NSSize(width: 1400, height: 900)), id: "early", copy: {}, edit: {})
        PinnedPicture.refresh("early", NSImage(cgImage: black, size: NSSize(width: 700, height: 450)))
        await wait(0.8)
        let early = PinnedPicture.all.first { $0.id == "early" }, shown = early?.testPicture?.cgImage(forProposedRect: nil, context: nil, hints: nil).map(rgba) ?? []
        check("an edit just before it appears counts", early?.isVisible == true && !shown.isEmpty && stride(from: 0, to: shown.count, by: 4).allSatisfy { shown[$0] < 3 }, "\(early?.glass.size ?? .zero)")
        check("it holds as many pixels as it shows", abs((early?.testPicture?.size.width ?? 0) - (early?.glass.width ?? 0) + 16) <= 1, "\(early?.testPicture?.size ?? .zero)")
        PinnedPicture.close("early")
        await wait(0.3)

        // From Recents, two at the same place, over a white page.
        let white = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        white.isReleasedWhenClosed = false
        white.backgroundColor = .white
        white.orderFrontRegardless()
        white.level = NSWindow.Level(floor - 1)
        state.keepOnTop(item)
        state.keepOnTop(small)
        await wait(0.6)
        await picture("pinned-two", around: NSRect(x: screen.frame.maxX - 700, y: screen.frame.minY, width: 700, height: 640))
        // Pulled larger than it really is, and then edited.
        if let tiny = history.record(Capture(image: SamplePicture.hills(NSSize(width: 200, height: 100)), source: "Lake")) {
            state.keepOnTop(tiny)
            await wait(0.4)
            if let window = PinnedPicture.all.last {
                let start = window.glass
                window.testZoom(2.5)
                let large = window.glass.size
                history.updateThumbnail(forCaptureAt: tiny.url, from: SamplePicture.hills(NSSize(width: 200, height: 100)))
                check("an edit keeps the size the person chose", large.width > start.width * 2 && window.glass.size == large, "\(start.size) \(large) \(window.glass.size)")
                history.updateThumbnail(forCaptureAt: tiny.url, from: SamplePicture.hills(NSSize(width: 40, height: 40)))
                check("a small crop is not blown up", window.glass.width < large.width / 2, "\(window.glass.size)")
            }
            history.delete(tiny)
        }
        history.delete(item)
        history.delete(small)
        check("a deleted picture leaves", PinnedPicture.all.isEmpty)
        white.orderOut(nil)
        await RunningWrites.finish()

        card = show()
        await wait(0.3)
        let last = menu(card.testPanel, center)
        if let entry = last?.items.last { NSApp.sendAction(entry.action!, to: entry.target, from: entry) }
        await wait(0.5)
        check("Delete on the card", kept.last == "delete" && CaptureCard.current == nil)
        await picture("pinned-deleted", around: bottomStrip(width: 520))
        CaptureCard.testPointer = nil
        PinHandleView.testPointer = nil
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }

        func find(_ view: NSView) -> PinHandleView? { (view as? PinHandleView) ?? view.subviews.lazy.compactMap(find).first }
    }

    /// What the right-click menu of Recents does, with its own clipboard and
    /// folder.
    private static func recents(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") recents: \(name) \(detail)") }
        let history = state.historyService, folder = TestRun.folder.appendingPathComponent("Screens", isDirectory: true)
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        state.preferences.saveDirectory = folder
        func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") } }
        func reads(_ data: Data?) async -> Bool {
            guard let data, let image = NSImage(data: data) else { return true }
            return await OCRService().recognizeText(in: image).map(\.text).joined().contains("8841")
        }
        let page = SamplePicture.draw(NSSize(width: 480, height: 300)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 480, height: 300).fill()
            ("PIN 8841" as NSString).draw(at: NSPoint(x: 80, y: 120), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 60), .foregroundColor: NSColor.black])
        }
        guard let item = history.record(Capture(image: page, source: "Bank")) else { return }
        await RunningWrites.finish()
        state.copy(item, to: board)
        check("the number can be read before", await reads(board.data(forType: .png)))
        let cover = AnnotationStore.makeDocument(annotations: [BlurAnnotation(bounds: CGRect(x: 60, y: 100, width: 360, height: 100), blurRadius: 24)], background: .none, padding: 0)
        try? JSONEncoder().encode(cover).write(to: history.documentURL(for: item))
        state.copy(item, to: board)
        check("Copy gives the covered picture", await !reads(board.data(forType: .png)) && board.data(forType: .png) != nil)
        await state.copyPath(item, to: board)
        let path = board.string(forType: .string) ?? ""
        check("Copy File Path saves first", files().count == 1 && path == folder.appendingPathComponent(files().first ?? "").path)
        check("the saved file is covered", await !reads(try? Data(contentsOf: URL(fileURLWithPath: path))))
        await state.copyPath(item, to: board)
        await state.saveWithMessage(item)
        check("one file is enough", files().count == 1 && board.string(forType: .string) == path)
        try? Data("broken".utf8).write(to: history.documentURL(for: item))
        try? FileManager.default.removeItem(atPath: path)
        let count = board.changeCount
        state.copy(item, to: board)
        await state.copyPath(item, to: board)
        state.keepOnTop(item)
        check("without the edits nothing leaves", board.changeCount == count && files().isEmpty && PinnedPicture.all.isEmpty && history.exportURL(for: item) == nil)
        await wait(0.4)
        await picture("recents-message", around: bottomStrip(width: 520))

        // The menu itself, read without opening it.
        try? FileManager.default.removeItem(at: history.documentURL(for: item))
        state.preferences.saveDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
        history.galleryItems([item] + pictures().filter(\.isRecording))
        let window = panel(MenuBarView().environmentObject(state), radius: 14)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        await wait(0.8)
        func titles(_ x: CGFloat, _ y: CGFloat) -> [String] {
            let point = NSPoint(x: x, y: window.frame.height - y)
            guard let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return [] }
            var view = window.contentView?.hitTest(point)
            while let here = view {
                if let menu = here.menu(for: event) {
                    menu.update()
                    return menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isAlternate ? " (Option)" : "") }
                }
                view = here.superview
            }
            return []
        }
        for y in stride(from: 200, to: 320, by: 20) { print("recents menu at \(y): \(titles(60, CGFloat(y))) | \(titles(180, CGFloat(y)))") }
        await picture("recents-menu", around: window.frame.insetBy(dx: -36, dy: -36))
        window.orderOut(nil)
        await self.window("recents-settings", settings(state, tab: 0))
    }

    /// What people read while text is copied, with made-up readers.
    private static func text(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") text: \(name) \(detail)") }
        struct Broken: Error {}
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)")), real = state.ocrService.reader, image = SamplePicture.page
        defer { board.releaseGlobally(); state.ocrService.reader = real }
        @Sendable func line(_ text: String) -> RecognizedTextBlock { RecognizedTextBlock(text: text, bounds: CGRect(x: 0, y: 0, width: 300, height: 30), confidence: 1) }
        func reader(codes: [String] = [], slow: Double = 0, _ accurate: @escaping @Sendable () throws -> [RecognizedTextBlock]) {
            state.ocrService.reader = TextReader(codes: { _ in codes }, fast: nil, accurate: { _ in
                try await Task.sleep(for: .seconds(slow))
                return try accurate()
            }, isHealthy: { true }, repair: { _ in true })
        }

        reader { [] }
        await state.copyText(in: image, to: board)
        check("nothing there", HUD.message == "No text found" && board.string(forType: .string) == nil, HUD.message)
        reader { throw Broken() }
        await state.copyText(in: image, to: board)
        check("a failure says so", HUD.message == "Could not read the text", HUD.message)
        await wait(0.4)
        await picture("text-failed", around: bottomStrip(width: 520))
        reader(slow: 2.2) { [line("Hello")] }
        let slow = Task { await state.copyText(in: image, to: board) }
        await wait(0.6)
        check("quiet for the first second", HUD.message == "Could not read the text")
        await wait(1)
        check("then it says what it does", HUD.message == "Reading text\u{2026}", HUD.message)
        await picture("text-reading", around: bottomStrip(width: 520))
        _ = await slow.value
        check("and the text comes", HUD.message == "Copied 5 characters" && board.string(forType: .string) == "Hello", HUD.message)
        reader(codes: ["https://example.com/menu"]) { [line("Scan me")] }
        await state.copyText(in: image, to: board)
        check("a link", HUD.message == "Link copied" && board.string(forType: .string) == "https://example.com/menu", HUD.message)
        await wait(0.4)
        await picture("text-link", around: bottomStrip(width: 520))
        // The answer arrives just before the second is over, and the app is busy.
        reader(slow: 0.95) { [line("Hello")] }
        let close = Task { await state.copyText(in: image, to: board) }
        await wait(0.9)
        Thread.sleep(forTimeInterval: 0.25)
        _ = await close.value
        await wait(0.5)
        check("Reading text never covers the answer", HUD.message == "Copied 5 characters", HUD.message)
        reader(codes: ["WIFI:S:Lake;T:WPA;P:boat;;"]) { [] }
        await state.copyText(in: image, to: board)
        check("another code", HUD.message == "Code copied", HUD.message)
        await wait(1.2)
        check("Reading text does not come late", HUD.message == "Code copied", HUD.message)
        reader(slow: 1.4) { [line("Old")] }
        let first = Task { await state.copyText(in: image, to: board) }
        await wait(0.3)
        reader { [line("New")] }
        await state.copyText(in: image, to: board)
        _ = await first.value
        check("the newest one counts", board.string(forType: .string) == "New", board.string(forType: .string) ?? "")
        reader(slow: 0.8) { [line("Late")] }
        let late = Task { await state.copyText(in: image, to: board) }
        await wait(0.3)
        board.clearContents()
        board.setString("an address", forType: .string)
        _ = await late.value
        check("never over something that was copied meanwhile", board.string(forType: .string) == "an address" && HUD.message.hasPrefix("The text was not copied"), HUD.message)
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
    }

    /// Files from Finder, sent to this app the way macOS does it, and a copied
    /// picture on a clipboard of its own.
    private static func open(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") open: \(name) \(detail)") }
        func editors() -> [NSWindow] { NSApp.windows.filter { $0.windowController is EditorWindowController && $0.isVisible } }
        let history = state.historyService, files = TestRun.folder.appendingPathComponent("Finder", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func file(_ name: String, _ image: NSImage) -> URL {
            let url = files.appendingPathComponent(name)
            try? ImageEncoder.data(for: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: image.size, options: .init(format: .jpg))?.write(to: url)
            return url
        }
        func send(_ urls: [URL]) async {
            let list = NSAppleEventDescriptor.list()
            for (index, url) in urls.enumerated() { list.insert(NSAppleEventDescriptor(fileURL: url), at: index + 1) }
            let event = NSAppleEventDescriptor.appleEvent(
                withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments), targetDescriptor: .currentProcess(),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(list, forKeyword: keyDirectObject)
            _ = try? event.sendEvent(options: .noReply, timeout: 5)
            await wait(1.5)
        }
        // Opened together with the app, before there was anybody to ask.
        if let launch = ProcessInfo.processInfo.environment["CAPTURA_TEST_FILE"].map(URL.init(fileURLWithPath:)) {
            await wait(1)
            check("the file that started Captura opens", editors().count == 1 && history.items.first?.id == launch.deletingPathExtension().lastPathComponent + ".png", "\(history.items.map(\.id))")
            return
        }

        history.clear()
        await RunningWrites.finish()
        let lake = file("The lake.jpg", SamplePicture.hills(NSSize(width: 900, height: 600))), before = try? Data(contentsOf: lake)
        await send([lake])
        check("Open With opens the editor", editors().count == 1, "\(editors().count)")
        check("it is in Recents under its own name", history.items.map(\.id) == ["The lake.png"], "\(history.items.map(\.id))")
        await send([lake])
        check("the same file again is the same picture", editors().count == 1 && history.items.count == 1)
        await send([file("One.jpg", SamplePicture.page), file("Two.jpg", SamplePicture.page)])
        let places = Set(editors().map { "\($0.frame.origin)" })
        check("several files, next to each other", editors().count == 3 && places.count == 3 && history.items.count == 3, "\(places)")
        await picture("open-several", around: editors().reduce(NSRect.null) { $0.union($1.frame) }.insetBy(dx: -30, dy: -30))
        if let item = history.items.last, let editor = EditorWindowController.window(documentURL: history.documentURL(for: item))?.windowController as? EditorWindowController {
            editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 200, height: 100)))
        }
        EditorWindowController.closeAll()
        await RunningWrites.finish()
        check("the file of the person is not changed", (try? Data(contentsOf: lake)) == before && ((try? FileManager.default.contentsOfDirectory(atPath: files.path)) ?? []).count == 3)

        let broken = files.appendingPathComponent("A very long name of a picture that is not one at all.png")
        try? Data("no".utf8).write(to: broken)
        await send([broken])
        check("a broken file says so", HUD.message.hasSuffix("could not be opened") && HUD.message.count < 60 && editors().isEmpty, HUD.message)
        await picture("open-broken", around: bottomStrip(width: 620))
        await send([broken, files.appendingPathComponent("gone.png")])
        check("two at once are one message", HUD.message == "2 pictures could not be opened", HUD.message)

        // The row in the menu.
        let board = CopiedPicture.board
        defer { board.releaseGlobally() }
        board.clearContents()
        history.galleryItems(pictures())
        await window("open-menu-without", panel(MenuBarView().environmentObject(state), radius: 14))
        board.setData(try! Data(contentsOf: lake), forType: .init("public.jpeg"))
        await window("open-menu", panel(MenuBarView().environmentObject(state), radius: 14))
        history.galleryItems([])
        await state.editCopiedPicture()
        await wait(0.6)
        check("the copied picture opens", editors().count == 1 && history.items.first?.id.hasPrefix("Picture 20") == true && history.items.first?.isScreenshot == false, "\(history.items.map(\.id))")
        EditorWindowController.closeAll()
        board.clearContents()
        await state.editCopiedPicture()
        check("nothing there any more", HUD.message == "The copied picture could not be opened", HUD.message)
        await RunningWrites.finish()
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
    }

    /// The actions of the Shortcuts app, with a person who chooses and one
    /// who changes their mind. Takes a small picture of the real screen.
    private static func shortcuts(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") shortcuts: \(name) \(detail)") }
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        state.preferences.copyToClipboardAfterCapture = false
        var overlay: SelectionOverlayView? {
            NSApp.windows.filter { $0.isVisible && !$0.ignoresMouseEvents }.compactMap { $0.contentView as? SelectionOverlayView }.first
        }
        func drag() async {
            for _ in 0..<200 where overlay == nil { await wait(0.1) }
            await wait(0.3)
            guard let window = overlay?.window else { return }
            for (type, point) in [(NSEvent.EventType.leftMouseDown, NSPoint(x: 300, y: 300)), (.leftMouseDragged, NSPoint(x: 350, y: 340)), (.leftMouseDragged, NSPoint(x: 420, y: 380)), (.leftMouseUp, NSPoint(x: 420, y: 380))] {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ).map(window.sendEvent)
                await wait(0.05)
            }
        }
        func problem(_ work: () async throws -> Void) async -> ShortcutProblem? {
            do { try await work(); return nil } catch { return error as? ShortcutProblem }
        }

        state.historyService.clear()
        await RunningWrites.finish()
        state.captureService.lastRegion = nil
        check("no earlier area", await problem { _ = try await state.screenshot(of: .same) } == .noArea)
        check("nothing to stop", await problem { _ = try await state.endRecording() } == .notRecording)

        let area = Task { try await state.screenshot(of: .area) }
        for _ in 0..<200 where overlay == nil { await wait(0.1) }
        check("it asks the person", overlay != nil && CaptureModePicker.selectedMode == .photo)
        check("a second one hears that Captura is busy", await problem { _ = try await state.screenshot(of: .screen) } == .busy)
        await wait(1.5)
        await drag()
        let file = try? await area.value
        let size = file.flatMap { NSImage(contentsOf: $0)?.size }
        check("the picture comes back as a file", size.map { abs($0.width - 120) < 2 && abs($0.height - 80) < 2 } == true && file.map(ScreenshotMark.isOn) == true, "\(file?.lastPathComponent ?? "none") \(String(describing: size))")
        check("and it is a normal screenshot", state.historyService.items.count == 1)
        CaptureCard.close()
        let again = try? await state.screenshot(of: .same)
        check("the same area again needs no choice", again != nil && again != file && state.historyService.items.count == 2)
        CaptureCard.close()

        // The bar offers the other kinds too. As a click there does it, but
        // with this clipboard.
        state.ocrService.reader = TextReader(codes: { _ in [] }, fast: nil, accurate: { _ in
            [RecognizedTextBlock(text: "Hello", bounds: CGRect(x: 0, y: 0, width: 90, height: 30), confidence: 1)]
        })
        let changed = Task { await problem { _ = try await state.screenshot(of: .area) } }
        for _ in 0..<200 where overlay == nil { await wait(0.1) }
        state.captureService.dismissSelectionUI()
        state.startOCRCapture(to: board)
        await wait(0.3)
        await drag()
        check("choosing Text instead is not a failure", await changed.value == .other, String(localized: ShortcutProblem.other.localizedStringResource))
        let filmed = Task { await problem { try await state.beginRecording() } }
        for _ in 0..<200 where overlay == nil { await wait(0.1) }
        state.captureService.dismissSelectionUI()
        state.startPhoto()
        await wait(0.3)
        await drag()
        check("a photo is not a recording", await filmed.value == .other)
        CaptureCard.close()

        let canceled = Task { await problem { _ = try await state.screenshot(of: .window) } }
        for _ in 0..<200 where overlay == nil { await wait(0.1) }
        overlay?.onCancel?()
        let start = Date(), answer = await canceled.value
        check("a cancel comes back quickly, in plain words", answer == .canceled && Date().timeIntervalSince(start) < 2, String(localized: ShortcutProblem.canceled.localizedStringResource))

        state.ocrService.reader = TextReader(codes: { _ in [] }, fast: nil, accurate: { _ in
            try await Task.sleep(for: .seconds(2))
            return [RecognizedTextBlock(text: "Hello", bounds: CGRect(x: 0, y: 0, width: 90, height: 30), confidence: 1)]
        })
        let words = Task { try await state.screenText(to: board) }
        await drag()
        check("the text comes back, also when it takes long", (try? await words.value) == "Hello" && board.string(forType: .string) == "Hello")
        state.ocrService.reader = TextReader(codes: { _ in [] }, fast: nil, accurate: { _ in [] })
        let none = Task { await problem { _ = try await state.screenText(to: board) } }
        await drag()
        check("no text is said", await none.value == .noText)

        let video = Task { await problem { try await state.beginRecording() } }
        for _ in 0..<200 where overlay == nil { await wait(0.1) }
        check("recording asks what to record", CaptureModePicker.selectedMode == .video)
        overlay?.onCancel?()
        check("and can be canceled", await video.value == .canceled)
        check("nothing is left waiting", state.request == nil && !state.captureUIBusy)
        await RunningWrites.finish()
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
    }

    /// To look at: a crop, a price with an arrow and a word, and a hidden code.
    private static func videoEditDemo(_ state: AppState) async {
        let file = folder.appendingPathComponent("Notes 2026-12-24 at 10.30.12.mp4"), store = ZoomStore.shared
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file), let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced) else { return }
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (editor, window) = await RecordingWindowController.testOpened(file) else { return }
        await wait(1)
        let canvas = editor.canvas
        canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 398, y: 200, width: 150, height: 36)))
        editor.go(to: 11)
        canvas.addAnnotation(TextAnnotation(origin: CGPoint(x: 905, y: 128), text: "For three nights", color: .systemRed, fontSize: 30))
        canvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 895, y: 160), end: CGPoint(x: 800, y: 290), color: .systemRed, strokeWidth: 5, headLength: 26))
        await wait(6.5)
        await picture("video-edit-demo", around: window.frame.insetBy(dx: -40, dy: -40))
        window.close()
        await store.finish(id)
    }

    /// Somebody quits with a cover drawn a moment ago, the window still open and
    /// the record bar on the screen: first the video, then the quit.
    private static func quitVideo(_ state: AppState) async {
        let file = folder.appendingPathComponent("quit.mp4"), store = ZoomStore.shared
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file) else { return print("FAIL quit video: a film") }
        let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced)
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let id, let (editor, _) = await RecordingWindowController.testOpened(file) else { return print("FAIL quit video: an editor") }
        editor.canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 300, y: 200, width: 300, height: 200), color: .black))
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                let entry = store.entry(id)
                print("\(entry?.isReady == true && entry?.look.edits.marks.count == 1 && entry?.file.fits(file) == true ? "PASS" : "FAIL") quit video: the cover is in the file before Captura quits")
            }
        }
        RunLoop.main.add(Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }, forMode: .common)
        await wait(0.4)
        print("\(store.jobs[id] != nil ? "PASS" : "FAIL") quit video: it waits for the video")
        RecordingController.begin(target: .screen(NSScreen.main!.displayID), preferences: state.preferences) { _, _, _ in }
        await wait(60)
        print("FAIL quit video: it quits by itself")
        exit(1)
    }

    /// Quits for real, right after a large screenshot and with marks that are
    /// not stored yet. With "quit-stuck" from a task, the hard case, and with
    /// a write that never ends.
    private static func quit(_ state: AppState) async {
        let history = state.historyService, isStuck = only.contains("quit-stuck")
        guard let item = history.record(Capture(image: SamplePicture.page, source: "Lake")) else { return }
        await RunningWrites.finish()
        await state.openFromHistory(item)?.value
        let editor = NSApp.windows.compactMap { $0.windowController as? EditorWindowController }.first
        editor?.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 200, height: 100)))
        // Saved in the editor just before.
        let file = TestRun.folder.appendingPathComponent("Saved.png")
        editor?.write(to: file, options: .init(format: .png))
        let large = history.record(Capture(image: SamplePicture.hills(NSSize(width: 1_500, height: 1_000)), source: "Lake"))
        let start = Date()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                func isThere(_ url: URL?) -> Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
                print("\(isThere(large?.url) ? "PASS" : "FAIL") quit: the last picture is kept")
                print("\(isThere(file) ? "PASS" : "FAIL") quit: what was saved in the editor is kept")
                print("\(isThere(history.documentURL(for: item)) ? "PASS" : "FAIL") quit: the marks are kept")
                let seconds = Date().timeIntervalSince(start)
                print("\(seconds < (isStuck ? 9 : 4) ? "PASS" : "FAIL") quit: \(isStuck ? "never waits for ever" : "at once when all is written") (\(seconds) s)")
            }
        }
        if !isStuck {
            // In the middle of a scrolling capture, with two pictures joined.
            ScrollCaptureController.start(
                region: SelectedRegion(localRect: NSRect(x: 100, y: 100, width: 300, height: 300), on: NSScreen.main!), uiOnly: true,
                onStopped: { history.record(Capture(image: $0, source: "Scrolled")) }
            ) { _ in }
            if let page = SamplePicture.hills(NSSize(width: 300, height: 600)).cgImage(forProposedRect: nil, context: nil, hints: nil) {
                for y in [0, 120] {
                    if let frame = page.cropping(to: CGRect(x: 0, y: y, width: 600, height: 600)) { await ScrollCaptureController.active?.testAdd(frame) }
                }
            }
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { print("\(history.items.contains { $0.id.hasPrefix("Scrolled") } ? "PASS" : "FAIL") quit: the scrolled page is kept") }
            }
        }
        if isStuck {
            RunningWrites.count += 1
            NSApp.terminate(nil)
        }
        // As a click does it.
        RunLoop.main.add(Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }, forMode: .common)
        await wait(10)
        print("FAIL quit: it quits")
    }

    private static func cardShapes(_ show: (NSImage, Bool, Bool) -> CaptureCard, _ around: (CaptureCard) -> NSRect) async {
        // The hardest place: over a white page.
        let white = NSWindow(contentRect: NSScreen.main!.frame, styleMask: .borderless, backing: .buffered, defer: false)
        white.isReleasedWhenClosed = false
        white.backgroundColor = .white
        white.orderFrontRegardless()
        white.level = NSWindow.Level(floor - 1)
        let onWhite = show(SamplePicture.page, true, false)
        await wait(0.6)
        await picture("card-white", around: around(onWhite))
        CaptureCard.testPointer = NSPoint(x: onWhite.testPanel.frame.midX, y: onWhite.testPanel.frame.midY)
        await wait(0.4)
        await picture("card-white-hover", around: around(onWhite))
        white.orderOut(nil)
        for (name, image) in [
            ("tall", SamplePicture.hills(NSSize(width: 420, height: 700))), ("long", SamplePicture.hills(NSSize(width: 700, height: 4000))),
            ("wide", SamplePicture.hills(NSSize(width: 1400, height: 200))), ("tiny", SamplePicture.hills(NSSize(width: 90, height: 40))),
        ] {
            let card = show(image, name != "long", name != "tall")
            await wait(0.2)
            if name == "wide" || name == "long" { card.model.saved = folder; card.model.isSaving = false }
            await wait(0.5)
            await picture("card-\(name)", around: around(card))
            CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
            await wait(0.4)
            await picture("card-\(name)-hover", around: around(card))
        }
        CaptureCard.close()
    }

    private static func record(_ state: AppState) async {
        let screen = NSScreen.main!
        let around = NSRect(x: screen.frame.minX + 250, y: screen.frame.minY + 250, width: 860, height: 580)
        // The hardest place to read the bar: over a white page.
        RecordingController.begin(target: .region(SelectedRegion(localRect: NSRect(x: 330, y: 580, width: 700, height: 200), on: screen)), preferences: state.preferences) { _, _, _ in }
        await wait(0.8)
        await picture("record-white", around: around)
        RecordingController.testDiscard()
        await wait(0.5)
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        state.preferences.recordMicrophone = true
        RecordingController.begin(target: .region(region), preferences: state.preferences) { _, _, _ in }
        await wait(0.8)
        await picture("record-ready", around: around)
        if let bar = NSApp.windows.first(where: { $0 is KeyableOverlayWindow && $0.isVisible }) { await hints(bar, "record") }
        RecordingController.testLevel(0.55)
        await wait(0.3)
        await picture("record-ready-voice", around: around)
        RecordingController.galleryRunning()
        await wait(0.8)
        await picture("record-running", around: around)
        for (name, line) in [("silent", MicrophoneModel.silent), ("switched", MicrophoneModel.switched), ("gone", MicrophoneModel.gone)] {
            RecordingController.galleryRunning(line: line)
            await wait(0.4)
            await picture("record-\(name)", around: around)
        }
        RecordingController.testPause()
        await wait(0.4)
        await picture("record-paused", around: around)
        RecordingController.testClose()
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
        await wait(0.3)
        state.preferences.recordMicrophone = false
        for (index, reason) in [StopReason.windowClosed, .displayGone, .sleep, .diskFull, .unknown].enumerated() {
            guard let message = reason.message(saved: 760) else { continue }
            HUD.show(icon: "stop.circle", .plain(message), duration: 20)
            await wait(0.5)
            await picture("record-stopped-\(index + 1)", around: bottomStrip(width: 720))
        }
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
    }

    /// The countdown and a real recording of a window of our own, without
    /// mouse and keyboard. Nothing is seen or heard at this Mac.
    private static func recordingUse(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") recording: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: NSScreen.main!)
        let preferences = state.preferences, folder = TestRun.folder.appendingPathComponent("captura-record-use", isDirectory: true)
        preferences.saveDirectory = folder
        for (name, cancel) in [("Escape", { EscapeKey.pressed() }), ("the shortcut", { RecordingController.shortcutPressed() })] {
            RecordingController.begin(target: .region(region), preferences: preferences) { _, _, _ in }
            let before = EscapeKey.isTaken
            RecordingController.testRecord()
            for _ in 0..<100 where !RecordingController.testIsCounting { await wait(0.01) }
            let during = EscapeKey.isTaken
            cancel()
            check("\(name) cancels the countdown", !before && during && RecordingController.active == nil && !EscapeKey.isTaken)
        }
        preferences.recordCountdown = false
        RecordingController.begin(target: .window(.max), preferences: preferences) { _, _, _ in }
        RecordingController.testRecord()
        for _ in 0..<100 where RecordingController.active != nil { await wait(0.05) }
        check("Escape is given back when it cannot start", RecordingController.active == nil && !EscapeKey.isTaken)

        let stage = RecordingTests.stage(NSSize(width: 500, height: 320))
        await wait(0.5)
        var saved: (url: URL, endedByItself: Bool)?
        RecordingController.begin(target: .window(CGWindowID(stage.window.windowNumber)), preferences: preferences) { url, _, byItself in saved = (url, byItself) }
        RecordingController.testRecord()
        for _ in 0..<100 where !RecordingController.isRecording { await wait(0.05) }
        check("Escape is given back when recording begins", RecordingController.isRecording && !EscapeKey.isTaken)
        await wait(2)
        stage.timer.invalidate()
        stage.window.close()
        for _ in 0..<100 where RecordingController.active != nil { await wait(0.1) }
        check("a closed window ends the recording, and it is saved", saved?.endedByItself == true && saved.map { FileManager.default.fileExists(atPath: $0.url.path) } == true)
        check("it is called after the app", saved?.url.lastPathComponent.hasPrefix("Captura 2") == true, saved?.url.lastPathComponent ?? "-")
        await wait(0.4)
        await picture("record-use-closed", around: bottomStrip(width: 720))
        guard let url = saved?.url else { return }
        // As CapturaApp does it: the window must not take the keyboard.
        var keyCalls = 0
        let watch = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { _ in keyCalls += 1 }
        state.openRecording(url, takesKeyboard: false)
        let window = await RecordingWindowController.testOpened(url)?.window
        await wait(0.5)
        check("the editor opens without the keyboard", window?.isVisible == true && keyCalls == 0)
        NotificationCenter.default.removeObserver(watch)
        window?.close()
        await wait(0.3)
        await recordingZoom(state)
    }

    /// A real recording with the zoom: clicks in a window that moves meanwhile,
    /// changes its size and has a pause.
    private static func recordingZoom(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") recording: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let preferences = state.preferences, stage = RecordingTests.stage(NSSize(width: 1000, height: 640)), window = stage.window
        preferences.recordZoom = true
        preferences.recordQuality = .small
        await wait(0.5)
        var saved: (url: URL, zoom: String?)?
        let top = NSScreen.screens[0].frame.maxY
        // A hand that goes from the click to the right, and not the real one.
        func point(_ x: Double, _ y: Double) { ScreenRecorder.testPointer = CGPoint(x: window.frame.minX + window.frame.width * x, y: top - window.frame.maxY + window.frame.height * y) }
        defer { ScreenRecorder.testPointer = nil }
        point(0.25, 0.5)
        RecordingController.begin(target: .window(CGWindowID(window.windowNumber)), preferences: preferences) { url, zoom, _ in saved = (url, zoom) }
        RecordingController.testRecord()
        for _ in 0..<100 where !RecordingController.isRecording { await wait(0.05) }
        func click(_ x: Double, _ y: Double) {
            RecordingController.testClick(at: CGPoint(x: window.frame.minX + window.frame.width * x, y: top - window.frame.maxY + window.frame.height * y))
        }
        await wait(1.5)
        click(0.25, 0.5)
        for step in 0...20 { point(0.25 + 0.02 * Double(step), 0.5); await wait(0.025) }
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 180, y: window.frame.minY + 90))
        await wait(1.5)
        click(0.25, 0.5)
        RecordingController.testPause()
        await wait(1)
        click(0.9, 0.9)
        RecordingController.testPause()
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 800, height: 640)), display: true)
        await wait(1)
        click(1, 0.5)
        await wait(1.5)
        RecordingController.shortcutPressed()
        for _ in 0..<200 where RecordingController.active != nil { await wait(0.05) }
        stage.timer.invalidate()
        window.close()
        preferences.recordZoom = false
        preferences.recordQuality = .balanced
        // Once as it ends, once when the zoom is saved: it is listed one time.
        if let saved { await state.historyService.addRecording(saved.url, zoom: saved.zoom) }
        guard let saved, let id = saved.zoom else { return check("it knows its clicks", false) }
        await ZoomStore.shared.finish(id)
        guard let entry = ZoomStore.shared.entry(id) else { return check("it knows its clicks", false) }
        let places = entry.activity.items.map { String(format: "%.1f s: %.3f %.3f", $0.start, $0.box.midX, $0.box.midY) }.joined(separator: ", ")
        let way = entry.activity.path.map(\.place)
        check("the way of the pointer is known", way.count > 8 && way.first.map { abs($0.x - 0.25) < 0.01 && abs($0.y - 0.5) < 0.01 } == true && way.contains { abs($0.x - 0.65) < 0.02 }, "\(way.count) places, \(way.first.map { "\($0)" } ?? "-")")
        // 800 wide in a picture that was 1000 wide: the right edge is at 0.8.
        let wanted = [0.25, 0.25, 0.8]
        check("clicks stay on their place in a window that moves", entry.activity.items.count == 3 && zip(entry.activity.items, wanted).allSatisfy { abs($0.box.midX - $1) < 0.01 && abs($0.box.midY - 0.5) < 0.01 }, places)
        let times = entry.activity.items.map(\.start)
        check("a pause is not counted", times.count == 3 && abs(times[1] - times[0] - 2) < 0.4 && abs(times[2] - times[1] - 1) < 0.5, times.map { String(format: "%.2f", $0) }.joined(separator: ", "))
        let size = (try? await AVURLAsset(url: saved.url).loadTracks(withMediaType: .video).first?.load(.naturalSize)) ?? .zero
        check("filmed sharper, saved as chosen", entry.film.width > entry.size.width * 1.5 && size == entry.size && entry.isOn, "\(entry.film) to \(size)")
        await wait(0.5)
        check("it is in Recents once", state.historyService.items.filter { $0.url == saved.url }.count == 1)
        ZoomStore.shared.set(false, id, file: saved.url)
        state.historyService.clear()
        await ZoomStore.shared.finish(id)
        await wait(0.5)
        check("cleared, it does not come back, and nothing is kept", state.historyService.items.isEmpty && ZoomStore.shared.entry(id) == nil && FileManager.default.fileExists(atPath: saved.url.path))
    }

    private static func scroll() async {
        let screen = NSScreen.main!
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        let around = NSRect(x: screen.frame.minX + 250, y: screen.frame.minY + 250, width: 1060, height: 580)
        func check(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") scrolling: \(name)") }
        var done: [NSImage?] = [], stopped: [NSImage] = []
        func start() -> ScrollCaptureController? {
            done = []
            stopped = []
            ScrollCaptureController.start(region: region, uiOnly: true, onStopped: { stopped.append($0) }) { done.append($0) }
            return ScrollCaptureController.active
        }
        guard let first = start() else { return check("it starts", false) }
        await wait(0.8)
        await picture("scroll", around: around)
        var index = 0
        while let name = first.testLine(index) {
            await wait(0.35)
            await picture("scroll-\(name)", around: around)
            index += 1
        }
        first.testEscape()
        EscapeKey.pressed()
        await wait(0.2)
        check("Escape with nothing captured just ends", done.count == 1 && done[0] == nil && stopped.isEmpty && !EscapeKey.isTaken)

        guard let page = SamplePicture.hills(NSSize(width: 350, height: 700)).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        func frame(_ y: Int) -> CGImage { ScrollStitcher.copyBand(of: page, fromRow: y, rows: 420)! }
        guard let second = start() else { return check("it starts again", false) }
        await second.testAdd(frame(0))
        await second.testAdd(frame(120))
        await wait(0.3)
        await picture("scroll-preview", around: around)
        second.testEscape()
        EscapeKey.pressed()
        check("Escape is given back", !EscapeKey.isTaken)
        await wait(0.6)
        check("Escape keeps what is there", done.isEmpty && stopped.count == 1 && ScrollCaptureController.active == nil)
        await picture("scroll-stopped-message", around: bottomStrip(width: 720))

        guard let third = start() else { return check("it starts a third time", false) }
        await third.testAdd(frame(0))
        await third.testAdd(frame(120))
        // The end comes while one more frame is being joined.
        Task { await third.testAdd(frame(200)) }
        await Task.yield()
        third.finish(saying: ScrollCaptureController.endMessage)
        await wait(0.6)
        check("the end of the page gives the picture", done.count == 1 && done[0] != nil && stopped.isEmpty)
        await picture("scroll-end-message", around: bottomStrip(width: 720))
        HUD.show(icon: "arrow.up.and.down.text.horizontal", ScrollCaptureController.fullMessage, duration: 20)
        await wait(0.5)
        await picture("scroll-full-message", around: bottomStrip(width: 720))
        for window in NSApp.windows where window !== backdrop { window.orderOut(nil) }
    }

    /// The card after a recording, at rest and under the pointer.
    private static func videoCard(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") video card: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let file = folder.appendingPathComponent("Safari 2026-12-24 at 11.01.10.mp4")
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file, isShort: true) else { return check("there is a film", false) }
        let id = await ZoomStore.shared.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced)
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        await state.recordingEnded(file, id, takesKeyboard: false)
        await wait(1)
        guard let card = CaptureCard.current else { return check("a recording waits in the corner", false) }
        check("a recording waits in the corner", state.historyService.items.first?.url == file && RecordingWindowController.testEditor(file) == nil)
        await picture("card-video", around: card.testPanel.frame)
        CaptureCard.testPointer = NSPoint(x: card.testPanel.frame.midX, y: card.testPanel.frame.midY)
        await wait(0.6)
        await picture("card-video-hover", around: card.testPanel.frame)
        card.testCopy()
        await wait(0.3)
        check("Copy takes the file", (Clipboard.pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent == file.lastPathComponent)
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        await state.recordingEnded(file, id, takesKeyboard: false)
        await wait(0.6)
        CaptureCard.current?.testEdit()
        let opened = await RecordingWindowController.testOpened(file)
        check("Edit opens the one screen for it", opened != nil && CaptureCard.current == nil)
        opened?.editor.setZoom(true)
        opened?.window.close()
        for _ in 0..<60 where CaptureCard.current?.testPanel.isVisible != true { await wait(0.05) }
        let back = CaptureCard.current
        check("closed with a change, it waits in the corner again and says how far it is", back?.model.working?.hasPrefix("Saving") == true && id.map { ZoomStore.shared.handOut(file, $0) == nil } == true, back?.model.working ?? "-")
        await wait(0.3)
        if let back { await picture("card-video-saving", around: back.testPanel.frame) }
        if let id { await ZoomStore.shared.finish(id) }
        await wait(0.3)
        check("and then that it is saved", back != nil && back === CaptureCard.current && back?.model.working == nil && id.map { ZoomStore.shared.handOut(file, $0) == file } == true)
        if let back { await picture("card-video-saved", around: back.testPanel.frame) }
        state.preferences.openEditorAfterRecording = true
        await state.recordingEnded(file, id, takesKeyboard: false)
        let atOnce = await RecordingWindowController.testOpened(file)
        check("or at once, for who wants that", atOnce != nil && CaptureCard.current == nil)
        atOnce?.window.close()
        state.preferences.openEditorAfterRecording = false

        // Copied without being asked, for who wants that.
        let board = Clipboard.pasteboard
        func copied() -> String? { (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent }
        Clipboard.copy("before")
        await state.recordingEnded(file, id, takesKeyboard: false)
        check("nothing is copied unless somebody wants it", copied() != file.lastPathComponent && CaptureCard.current?.model.isCopied == false)
        state.preferences.copyAfterRecording = true
        await state.recordingEnded(file, id, takesKeyboard: false)
        check("a new recording is copied, and the card says so", copied() == file.lastPathComponent && CaptureCard.current?.model.isCopied == true && CaptureCard.current?.model.isCopying == false)
        await wait(0.6)
        if let card = CaptureCard.current { await picture("card-video-copied", around: card.testPanel.frame) }
        Clipboard.copy("before")
        let ending = Task { await state.recordingEnded(file, id, takesKeyboard: false) }
        await Task.yield()
        Clipboard.copy("meanwhile")
        await ending.value
        check("never over something copied meanwhile", board.string(forType: .string) == "meanwhile" && CaptureCard.current?.model.isCopied == false)
        // Its file is still being made.
        if let id {
            ZoomStore.shared.set(true, closer: 2.4, id, file: file)
            await state.recordingEnded(file, id, takesKeyboard: false)
            check("a file that is not ready is not on the clipboard yet", copied() == nil && board.string(forType: .string) == nil && CaptureCard.current?.model.working?.hasPrefix("Copying") == true, CaptureCard.current?.model.working ?? "-")
            await ZoomStore.shared.finish(id)
            await wait(0.5)
            check("and is there when it is ready", copied() == file.lastPathComponent && CaptureCard.current?.model.isCopied == true)
            // The same, with the editor right away.
            state.preferences.openEditorAfterRecording = true
            ZoomStore.shared.set(true, closer: ZoomCamera.usual, id, file: file)
            await state.recordingEnded(file, id, takesKeyboard: false)
            let editor = await RecordingWindowController.testOpened(file)
            await wait(1)
            check("the editor opens, and no card over it", editor != nil && CaptureCard.current == nil, HUD.message)
            editor?.window.close()
            await ZoomStore.shared.finish(id)
            await wait(0.5)
            check("closed, the copy is there", copied() == file.lastPathComponent)
            state.preferences.openEditorAfterRecording = false
        }
        state.preferences.copyAfterRecording = false
        CaptureCard.close()
        CaptureCard.testPointer = nil
    }

    /// The switch in the player, with a film of somebody at work. The film with
    /// and without the zoom stays in the folder, to look at.
    private static func zoom(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") zoom: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        for isClose in [false, true] {
            let view = NSHostingView(rootView: RecordingStage(preferences: state.preferences, showsZoom: isClose).environment(\.stageBleed, 0).frame(width: 574))
            let stage = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 574, height: 212), styleMask: .borderless, backing: .buffered, defer: false)
            stage.contentView = view
            await self.window("zoom-stage-\(isClose ? "on" : "off")", stage, settle: 1.2)
        }
        let file = folder.appendingPathComponent("Notes 2026-12-24 at 10.30.12.mp4"), plain = folder.appendingPathComponent("plain.mp4"), store = ZoomStore.shared
        for old in [file, plain] { try? FileManager.default.removeItem(at: old) }
        guard let activity = try? await ZoomTests.demo(file) else { return check("there is a film", false) }
        try? FileManager.default.copyItem(at: file, to: plain)
        let size = CGSize(width: 2520, height: 1636)
        guard let id = await store.add(file, activity: activity, size: size, quality: .balanced) else { return check("its clicks are known", false) }
        await state.historyService.addRecording(file, zoom: id)
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (editor, window) = await RecordingWindowController.testOpened(file) else { return check("the editor opens", false) }
        await wait(1)
        func look(_ name: String) async { await picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        await look("zoom-off")
        await hints(window, "zoom")
        editor.setZoom(true)
        await wait(2.4)
        check("switching it on plays the first zoom", editor.isPlaying && editor.now > 2 && editor.canvas.close.width < 0.99, String(format: "at %.1f s", editor.now))
        editor.stop()
        let began = Date()
        var isReady = false
        RecordingWindowController.testFile(file) { isReady = true }
        await wait(0.3)
        await look("zoom-saving")
        await store.finish(id)
        await wait(0.1)
        check("who wants the file gets it when it is made", isReady, String(format: "%.1f s", Date().timeIntervalSince(began)))
        editor.go(to: 6.5)
        await wait(0.8)
        await look("zoom-on")
        let usual = editor.canvas.close.width
        editor.setCloser(2.2)
        await wait(0.3)
        check("the slider shows at once how close", editor.canvas.close.width < usual - 0.05 && editor.now == 6.5, "\(usual) to \(editor.canvas.close.width)")
        await look("zoom-closer")
        let popover = panel(ZoomPopover(editor: editor), radius: 14)
        await self.window("zoom-popover", popover, settle: 0.5)
        editor.setCloser(ZoomCamera.usual)
        window.setContentSize(NSSize(width: 100, height: 100))
        await wait(0.6)
        if let scroll = editor.canvas.enclosingScrollView {
            // The part that the video shows is as large as the film was, in the middle
            // of what the toolbar and the tools leave.
            let close = editor.canvas.close, all = editor.canvas.imageRect, insets = scroll.safeAreaInsets
            let part = editor.canvas.convert(CGRect(x: all.minX + close.minX * all.width, y: all.maxY - close.maxY * all.height, width: close.width * all.width, height: close.height * all.height), to: scroll)
            let room = CGRect(x: 0, y: scroll.isFlipped ? insets.top : insets.bottom, width: scroll.bounds.width, height: scroll.bounds.height - insets.top - insets.bottom)
            check("in the smallest window the film is where it belongs", close.width < 0.99 && room.insetBy(dx: 10, dy: 10).contains(part) && abs(part.midX - room.midX) < 1 && abs(part.midY - room.midY) < 1, "\(part) in \(room)")
        }
        await look("zoom-smallest")
        editor.setZoom(false)
        RecordingWindowController.testFile(file)
        await store.finish(id)
        await wait(0.8)
        check("switched off, the file is the old one", (try? Data(contentsOf: file)) == (try? Data(contentsOf: plain)))
        editor.setZoom(true)
        RecordingWindowController.testFile(file)
        await store.finish(id)
        check("the film for the eyes is there", store.entry(id)?.isOn == true)
        try? FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("zoomed.mp4"))

        // Cut in the middle of a zoom, on the same line. The film stays whole.
        func length() async -> Double { (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0 }
        editor.beginCut()
        for (end, time) in [(RecordingEditor.End.start, 4.0), (.end, 20)] { editor.pull(end, to: time); editor.endPull() }
        await wait(0.9)
        await look("zoom-trim")
        editor.applyCut()
        check("the line is as long as the cut", editor.span == 4...20 && editor.cutting == nil)
        RecordingWindowController.testFile(file)
        await store.finish(id)
        await wait(0.6)
        let film = store.film(id, of: file), cut = await length()
        check("cut, it still has the zoom", store.entry(id)?.isOn == true && store.isReady(id) && abs(cut - 16) < 0.1, String(format: "%.2f s", cut))
        let fileIsZoomed = (try? await ZoomTests.difference(file, at: 2.5, plain, at: 6.5)) ?? 0
        check("the whole film stays in the app, without a zoom", film != file && (try? Data(contentsOf: film)) == (try? Data(contentsOf: plain)) && fileIsZoomed > 10, String(format: "the file is %.1f away from it", fileIsZoomed))
        try? await ZoomTests.same(file, film: film, store.entry(id))
        await look("zoom-trimmed")
        editor.canvas.performUndo()
        RecordingWindowController.testFile(file)
        await store.finish(id)
        let whole = await length()
        window.close()
        // As a Captura before this one wrote it down.
        store.want(VideoLook(zooms: true), id, file: file)
        await store.finish(id)
        state.openRecording(file, zoom: id, takesKeyboard: false)
        let older = await RecordingWindowController.testOpened(file)
        await wait(0.6)
        let isLit = older?.editor.zooms == true && older?.editor.closer == ZoomCamera.usual
        older?.window.close()
        check("looking at an older zoom changes nothing", isLit && store.jobs[id] == nil && store.entry(id)?.wanted == VideoLook(zooms: true))
        check("a cut can be undone", editor.cut == nil && editor.span == 0...editor.length && abs(whole - editor.length) < 0.1, String(format: "%.2f s", whole))
        window.close()
        await wait(0.3)

        // A recording in which nobody clicked.
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.copyItem(at: plain, to: file)
        let none = await store.add(file, activity: RecordingActivity(points: activity.points), size: size, quality: .balanced)
        state.openRecording(file, zoom: none, takesKeyboard: false)
        if let (_, window) = await RecordingWindowController.testOpened(file) {
            await wait(1)
            await picture("zoom-none", around: window.frame.insetBy(dx: -40, dy: -40))
            window.close()
        }
    }

    /// Cut out the middle of a video, and make a part of it faster, with a made-up mouse
    /// on the line.
    private static func videoTime(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") video time: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let file = folder.appendingPathComponent("Safari 2026-12-28 at 10.12.05.mp4"), store = ZoomStore.shared
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file) else { return check("there is a film", false) }
        let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced)
        await state.historyService.addRecording(file, zoom: id)
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let id, let (editor, window) = await RecordingWindowController.testOpened(file) else { return check("the editor opens", false) }
        func look(_ name: String) async { await picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        await wait(0.8)
        /// `from` and `to`: seconds on the line as it is now, and points beside them.
        func pull(_ from: Double, _ side: Double = 0, to: Double) async {
            let scale = editor.span, frame = TimeBar.testFrame, height = window.frame.height
            func event(_ type: NSEvent.EventType, _ time: Double, _ side: Double) -> NSEvent {
                let x = frame.minX + 10 + (time - scale.lowerBound) / (scale.upperBound - scale.lowerBound) * (frame.width - 20) + side
                let place = NSPoint(x: x, y: height - frame.midY)
                return NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            window.sendEvent(event(.leftMouseDown, from, side))
            for step in 1...8 { window.sendEvent(event(.leftMouseDragged, from + (to - from) * Double(step) / 8, side)); await wait(0.02) }
            if isHeld { return }
            window.sendEvent(event(.leftMouseUp, to, side))
            await wait(0.4)
        }
        var isHeld = false
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            RecordingWindowController.testKey(file, NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
        }
        // The first click only wakes a window up.
        await pull(3, to: 4)
        await pull(3, to: 9)
        check("the line goes to where it is pulled", abs(editor.now - 9) < 0.05, "\(editor.now)")
        editor.go(to: 9)
        _ = key(17, "t", .command)
        await wait(0.6)
        await look("time-open")
        await hints(window, "video-time")
        _ = key(51, "\u{7F}")
        await wait(0.5)
        check("Delete cuts out a part from here on", editor.cutting?.paces == [Pace(range: 9...12, speed: 0)] && editor.speed == 0 && abs(editor.videoLength - 27) < 1e-6 && editor.canvas.alphaValue < 0.5, "\(editor.cutting?.paces ?? [])")
        await look("time-cut")
        await pull(12, -6, to: 14)
        check("its end can be pulled", editor.cutting?.paces.first?.range == 9...14 && editor.now == 9, "\(editor.cutting?.paces ?? []), at \(editor.now)")
        editor.go(to: 20)
        _ = key(21, "4")
        await pull(23, 0, to: 27)
        check("4 makes a part four times as fast", editor.cutting?.paces == [Pace(range: 9...14, speed: 0), Pace(range: 20...27, speed: 4)] && editor.speed == 4, "\(editor.cutting?.paces ?? [])")
        await wait(0.3)
        await look("time-both")
        isHeld = true
        await pull(27, 0, to: 25)
        await wait(0.2)
        await look("time-pull")
        isHeld = false
        await pull(25, 0, to: 27)
        editor.go(to: 11)
        await wait(0.3)
        let before = editor.canvas.film?.isReady
        _ = key(49, " ")
        var isBlack = false, seen: [Double] = []
        for _ in 0..<130 { await wait(0.02); seen.append(editor.now); isBlack = isBlack || editor.canvas.film?.isCovered != true }
        editor.stop()
        check("it plays a little before the cut, and over it", seen.contains { $0 > 7.4 && $0 < 9 } && seen.contains { $0 >= 14 && $0 < 16 } && !seen.dropFirst(20).contains { $0 > 9.05 && $0 < 13.95 }, "\(seen.first ?? 0) to \(seen.last ?? 0)")
        check("and is never black", before == true && !isBlack)
        _ = key(6, "z", .command)
        _ = key(6, "z", .command)
        _ = key(6, "z", .command)
        let back = editor.cutting?.paces
        _ = key(6, "z", [.command, .shift])
        _ = key(6, "z", [.command, .shift])
        _ = key(6, "z", [.command, .shift])
        check("steps go back and forth", back == [Pace(range: 9...12, speed: 0)] && editor.cutting?.paces == [Pace(range: 9...14, speed: 0), Pace(range: 20...27, speed: 4)], "\(back ?? [])")
        _ = key(36, "\r")
        await wait(0.6)
        check("the video is shorter now", editor.cutting == nil && abs(editor.videoLength - (30 - 5 - 5.25)) < 0.02 && editor.canvas.undoActions.count == 1, String(format: "%.2f s", editor.videoLength))
        editor.go(to: 8)
        await wait(0.3)
        await look("time-done")
        // Over the cut with the arrows, and never into it.
        editor.go(to: 9 - 1.0 / 60)
        _ = key(124, "")
        let after = editor.now
        _ = key(123, "")
        check("the arrows go over a cut", after > 13.99 && after < 14.1 && editor.now < 9, "\(after), \(editor.now)")
        editor.go(to: 8)
        _ = key(49, " ")
        seen = []
        isBlack = false
        for _ in 0..<100 { await wait(0.02); seen.append(editor.now); isBlack = isBlack || editor.canvas.film?.isCovered != true }
        editor.stop()
        check("it plays without what is cut out", (seen.last ?? 0) > 14.3 && !seen.contains { $0 > 9.05 && $0 < 13.95 } && !isBlack, "\(seen.last ?? 0)")
        // A mark for four seconds of the video.
        editor.go(to: 7)
        let box = RectangleAnnotation(bounds: CGRect(x: 300, y: 300, width: 300, height: 160), color: .systemRed, strokeWidth: 6)
        editor.canvas.addAnnotation(box)
        check("a new mark is there for four seconds of the video", box.time.map { abs($0.lowerBound - 7) < 1e-6 && abs($0.upperBound - 16) < 1e-6 } == true, "\(String(describing: box.time))")
        await wait(0.3)
        await look("time-mark")
        RecordingWindowController.testFile(file)
        await store.finish(id)
        await wait(0.3)
        let seconds = (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0
        check("the file is as long as the line", abs(seconds - editor.videoLength) < 0.05 && store.isReady(id), "\(seconds) s")
        // Played in Trim with another cut, and then not taken.
        editor.go(to: 2)
        editor.beginCut()
        editor.set(speed: 0)
        editor.go(to: 1)
        editor.playOrStop()
        await wait(0.6)
        _ = key(53, "\u{1B}")
        await wait(0.4)
        editor.go(to: 3)
        await wait(0.4)
        check("Escape goes back to the cuts from before, and stops", editor.cutting == nil && !editor.isPlaying && editor.testShown.map { abs($0 - 3) < 0.03 } == true, "\(editor.testShown ?? -1)")
        editor.go(to: 8.5)
        editor.playOrStop()
        await wait(0.4)
        editor.undo()
        editor.undo()
        await wait(0.3)
        editor.go(to: 11)
        await wait(0.4)
        check("undone while it plays, the cut part is there again", !editor.isPlaying && editor.testShown.map { abs($0 - 11) < 0.03 } == true, "\(editor.testShown ?? -1)")
        check("one step takes it all back", editor.timing == .init(ends: 0...editor.length, paces: []) && abs(editor.videoLength - editor.length) < 1e-6)
        editor.redo()
        window.close()
        await store.finish(id)
        await wait(0.3)
        state.openRecording(file, zoom: id, takesKeyboard: false)
        if let (again, second) = await RecordingWindowController.testOpened(file) {
            check("the next time it is as it was left", again.timing.paces == [Pace(range: 9...14, speed: 0), Pace(range: 20...27, speed: 4)])
            second.setContentSize(NSSize(width: 100, height: 100))
            again.beginCut()
            await wait(0.6)
            await picture("time-smallest", around: second.frame.insetBy(dx: -40, dy: -40))
            again.cancelCut()
            second.close()
        }
        await wait(0.3)
    }

    /// The person and the shortcuts: in Settings, before a recording, and in the editor.
    /// The spotlight and the magnifier in the editor.
    private static func lights(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") lights: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let editor = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        guard let window = editor.window else { return }
        window.setContentSize(NSSize(width: 1080, height: 700))
        editor.showWindow(nil)
        await wait(0.8)
        let canvas = editor.testCanvas
        func look(_ name: String) async {
            await picture(name, around: window.frame.insetBy(dx: -40, dy: -40))
            // While the Mac is locked, macOS gives only a black window.
            if let drawn = canvas.testShown()?.shown { try? ImageEncoder.losslessPNG(for: drawn, pointSize: canvas.visibleRect.size)?.write(to: folder.appendingPathComponent("\(name)-canvas.png")) }
        }
        func drag(_ points: CGPoint..., keepsHolding name: String? = nil) async {
            func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            canvas.mouseDown(with: event(.leftMouseDown, points[0]))
            for point in points.dropFirst() { canvas.mouseDragged(with: event(.leftMouseDragged, point)); await wait(0.03) }
            if let name { await look(name) }
            canvas.mouseUp(with: event(.leftMouseUp, points.last!))
            await wait(0.3)
        }
        editor.testState.tool = .annotate(.spotlight)
        await drag(CGPoint(x: 40, y: 140), CGPoint(x: 150, y: 170), CGPoint(x: 300, y: 215))
        await look("lights-spot")
        await hints(window, "lights")
        await drag(CGPoint(x: 350, y: 120), CGPoint(x: 400, y: 170), CGPoint(x: 480, y: 215))
        canvas.deselectAll()
        await look("lights-two")
        for _ in 0..<2 { canvas.performUndo() }
        editor.testState.tool = .annotate(.magnifier)
        await drag(CGPoint(x: 50, y: 262), CGPoint(x: 150, y: 270), CGPoint(x: 262, y: 298), keepsHolding: "lights-glass-frame")
        await look("lights-glass")
        guard let glass = canvas.annotations.last as? MagnifierAnnotation else { return check("a glass opens", false) }
        await drag(CGPoint(x: glass.bounds.midX, y: glass.bounds.midY), CGPoint(x: glass.bounds.midX + 100, y: glass.bounds.midY - 80), CGPoint(x: glass.bounds.midX + 220, y: glass.bounds.midY - 160))
        await look("lights-glass-apart")
        let first = glass.color
        glass.color = .white
        canvas.needsDisplay = true
        await wait(0.2)
        await look("lights-glass-white")
        glass.color = first
        canvas.deselectAll()
        editor.testState.background = CaptureBackground.presets[1]
        canvas.addAnnotation(SpotlightAnnotation(bounds: CGRect(x: 350, y: 300, width: 160, height: 90), radius: 8))
        await wait(0.4)
        await look("lights-background")
        editor.testState.background = .none
        for _ in 0..<2 { canvas.performUndo() }
        window.setContentSize(NSSize(width: 200, height: 200))
        await wait(0.6)
        await look("lights-smallest")
        let room = window.contentLayoutRect.width
        for isForVideo in [false, true] {
            let bar = ToolPalette(state: editor.testState, isForVideo: isForVideo), width = NSHostingView(rootView: bar).fittingSize.width
            check("all tools fit in the smallest window\(isForVideo ? " of a video" : "")", width > 300 && width <= (isForVideo ? 820 : room) - 24, "\(width) of \(isForVideo ? 820 : room)")
            let renderer = ImageRenderer(content: bar.padding(12).background(Color(white: 0.14)).environment(\.colorScheme, .dark))
            renderer.scale = 2
            if let drawn = renderer.cgImage { try? ImageEncoder.losslessPNG(for: drawn, pointSize: CGSize(width: drawn.width / 2, height: drawn.height / 2))?.write(to: folder.appendingPathComponent("lights-bar\(isForVideo ? "-video" : "").png")) }
        }
        window.close()
    }

    /// The pointer as it comes, in pictures from one button to a large screen. The phone is
    /// as `PictureFile` opens it: two pixels for a point, and it had three.
    private static func pointerSizes(_ state: AppState) async {
        let page = SamplePicture.page
        func drawn(_ width: CGFloat, _ height: CGFloat, _ draw: @escaping () -> Void) -> NSImage {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = NSSize(width: width, height: height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.black.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            draw()
            NSGraphicsContext.restoreGraphicsState()
            return NSImage(cgImage: bitmap.cgImage!, size: bitmap.size)
        }
        // The button of the page is 140 by 40 points, from (600, 142).
        func shown(_ width: CGFloat, _ height: CGFloat, by zoom: CGFloat = 1, at start: CGPoint) -> (NSImage, CGPoint) {
            (drawn(width, height) { page.draw(in: NSRect(x: start.x, y: start.y, width: 800 * zoom, height: 500 * zoom)) }, CGPoint(x: start.x + 715 * zoom, y: start.y + 156 * zoom))
        }
        let pictures: [(String, (NSImage, CGPoint))] = [
            ("button", shown(180, 70, at: CGPoint(x: -580, y: -127))), ("part", shown(380, 260, at: CGPoint(x: -400, y: -80))), ("window", shown(800, 500, at: .zero)),
            ("screen", shown(1512, 982, at: CGPoint(x: 356, y: 241))), ("large", shown(2560, 1440, at: CGPoint(x: 900, y: 500))),
            ("phone", shown(585, 1266, by: 1.5, at: CGPoint(x: -640, y: 300))), ("tall", shown(800, 4000, at: CGPoint(x: 0, y: 3300))), ("strip", shown(1500, 90, at: CGPoint(x: 300, y: -117))),
        ]
        for (name, (image, tip)) in pictures {
            let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
            guard let window = editor.window else { continue }
            editor.showWindow(nil)
            await wait(0.7)
            editor.testState.tool = .annotate(.pointer)
            for (index, shape) in PointerAnnotation.Shape.allCases.enumerated() {
                editor.testCanvas.addAnnotations([PointerAnnotation(tip: CGPoint(x: tip.x - CGFloat(index) * 75 * (name == "phone" ? 1.5 : 1), y: tip.y), shape: shape, size: PointerAnnotation.usual)])
            }
            editor.testCanvas.annotations.last?.isSelected = true
            if name == "large" {
                let marks: [Annotation] = [ArrowAnnotation(start: CGPoint(x: 300, y: 900), end: CGPoint(x: 700, y: 1100), color: .systemRed, strokeWidth: 4), RectangleAnnotation(bounds: CGRect(x: 300, y: 400, width: 420, height: 260), color: .systemRed, strokeWidth: 4)]
                editor.testCanvas.addAnnotations(marks)
                marks.forEach { $0.isSelected = true }
            }
            if name == "screen" || name == "large" {
                editor.testCanvas.addAnnotations([PointerAnnotation(tip: CGPoint(x: tip.x + 180, y: tip.y), shape: .arrow, size: PointerAnnotation.usual)])
                editor.testCanvas.annotations.last?.isSelected = true
            }
            editor.testCanvas.onSelectionChanged?()
            editor.testCanvas.needsDisplay = true
            await wait(0.3)
            await picture("pointer-in-\(name)", around: window.frame)
            window.close()
        }
    }

    /// "Click here", in the editor.
    private static func pointer(_ state: AppState) async {
        let editor = EditorWindowController(image: SamplePicture.page, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        guard let window = editor.window else { return }
        window.setContentSize(NSSize(width: 1080, height: 700))
        editor.showWindow(nil)
        await wait(0.8)
        let canvas = editor.testCanvas, size = canvas.image.size
        editor.testState.tool = .annotate(.pointer)
        canvas.addAnnotations([
            PointerAnnotation(tip: CGPoint(x: size.width * 0.3, y: size.height * 0.24), shape: .arrow, size: PointerAnnotation.usual),
            PointerAnnotation(tip: CGPoint(x: size.width * 0.62, y: size.height * 0.5), shape: .hand, size: PointerAnnotation.usual),
            PointerAnnotation(tip: CGPoint(x: size.width - 12, y: size.height * 0.8), shape: .arrow, size: PointerAnnotation.usual),
            PointerAnnotation(tip: CGPoint(x: size.width * 0.8, y: size.height * 0.45), shape: .hand, size: 6 * canvas.markScale),
        ])
        await picture("pointer-editor", around: window.frame.insetBy(dx: -40, dy: -40))
        canvas.annotations.last?.isSelected = true
        canvas.onSelectionChanged?()
        canvas.needsDisplay = true
        await wait(0.4)
        await picture("pointer-selected", around: window.frame.insetBy(dx: -40, dy: -40))
        if let data = ImageEncoder.losslessPNG(for: canvas.renderFinalImage().cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: size) { try? data.write(to: folder.appendingPathComponent("pointer-file.png")) }
        window.close()
        for shape in PointerAnnotation.Shape.allCases { await self.window("pointer-popover-\(shape.rawValue)", panel(PointerPopover(selection: .constant(shape)), radius: 14)) }
    }

    private static func videoPerson(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") person: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let preferences = state.preferences, store = ZoomStore.shared
        for isOn in [false, true] {
            (preferences.recordCamera, preferences.recordKeys) = (isOn, isOn)
            let view = NSHostingView(rootView: RecordingStage(preferences: preferences).environment(\.stageBleed, 0).frame(width: 574))
            let stage = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 574, height: 212), styleMask: .borderless, backing: .buffered, defer: false)
            stage.contentView = view
            await self.window("person-stage-\(isOn ? "on" : "off")", stage, settle: 1.2)
        }

        // The bar, and the round window on the screen.
        let screen = NSScreen.main!, around = NSRect(x: screen.frame.minX + 250, y: screen.frame.minY + 250, width: 860, height: 580)
        let still = FaceTests.drawn(0)
        RecordingController.testPerson = CIContext().createCGImage(CIImage(cvPixelBuffer: still), from: CGRect(x: 0, y: 0, width: 720, height: 720))
        (preferences.recordCamera, preferences.recordKeys, preferences.recordFacePlace, preferences.recordFaceSize) = (false, false, Face.corner, Face.usual)
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        RecordingController.begin(target: .region(region), preferences: preferences) { _, _, _ in }
        await wait(0.6)
        check("nobody is on the screen when it is off", RecordingController.testBubble == nil)
        await picture("person-bar-off", around: around)
        preferences.recordCamera = true
        await wait(0.6)
        let bubble = RecordingController.testBubble
        check("the switch shows the person in the corner", bubble.map { abs($0.frame.maxX - (screen.frame.minX + 1030 - 12.6)) < 1 && abs($0.frame.width - 100.8) < 1 } == true, "\(String(describing: bubble?.frame))")
        await picture("person-bar", around: around)
        if let bubble { bubble.testDrag(to: NSPoint(x: bubble.frame.minX - 560, y: bubble.frame.minY + 12 - 24)) }
        await wait(0.2)
        check("they can be moved before it starts", preferences.recordFacePlace.x < 0.2, "\(preferences.recordFacePlace)")
        await picture("person-bar-moved", around: around)
        preferences.recordCamera = false
        await wait(0.3)
        check("and it goes with the switch", RecordingController.testBubble == nil)
        RecordingController.testDiscard()
        preferences.recordFacePlace = Face.corner
        await wait(0.3)

        // The editor.
        let file = folder.appendingPathComponent("Notes 2026-12-28 at 15.20.11.mp4"), filmed = folder.appendingPathComponent("camera.mov")
        for old in [file, filmed] { try? FileManager.default.removeItem(at: old) }
        let poses = (0..<60).map { FaceTests.drawn(Double($0) / 30) }
        guard var activity = try? await ZoomTests.demo(file), (try? await FaceTests.camera(filmed, seconds: 30, { poses[Int(($0 * 30).rounded()) % 60] })) != nil else { return check("there is a film", false) }
        for (time, keys) in [(4.0, "\u{2318} C"), (4.5, "\u{2318} V"), (12.0, "\u{21E7} \u{2318} Return"), (20.0, "Esc")] { activity.press(keys, time: time) }
        guard let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced, person: (filmed, Face())) else { return check("it is stored", false) }
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: true)
        await store.finish(id)
        await state.historyService.addRecording(file, zoom: id)
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (editor, window) = await RecordingWindowController.testOpened(file), let over = editor.canvas.over as? FilmOverlay else { return check("the editor opens", false) }
        func look(_ name: String) async { await picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        await wait(1)
        let first = over.testPerson
        check("the person is in the editor", first != nil && editor.showsFace && editor.showsKeys, "\(String(describing: first))")
        editor.go(to: 4.6)
        await wait(0.5)
        check("and the shortcuts", over.testSign?.words == ["\u{2318} C", "\u{2318} V"], "\(over.testSign?.words ?? [])")
        await look("person-editor")
        await hints(window, "video-person")

        /// Points of the overlay.
        func drag(_ from: NSPoint, _ to: NSPoint, holds: String? = nil) async {
            func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: over.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            window.sendEvent(event(.leftMouseDown, from))
            for step in 1...8 { let t = Double(step) / 8; window.sendEvent(event(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))); await wait(0.02) }
            if let holds { await look(holds) }
            window.sendEvent(event(.leftMouseUp, to))
            await wait(0.3)
        }
        func middle() -> NSPoint { over.testPerson.map { NSPoint(x: $0.midX, y: $0.midY) } ?? .zero }
        // The first click only wakes a window up.
        await drag(middle(), NSPoint(x: middle().x - 1, y: middle().y))
        if !editor.canvas.undoActions.isEmpty { editor.undo() }
        let start = middle(), film = over.film
        await drag(start, NSPoint(x: film.minX + 60, y: start.y + 6))
        check("the mouse moves them to another corner", over.testPerson.map { abs($0.minX - film.minX - (first!.minY - film.minY)) < 1 && abs($0.minY - first!.minY) < 1 } == true, "\(String(describing: over.testPerson)) in \(film)")
        let small = over.testPerson ?? .zero, handle = NSPoint(x: small.midX + small.width * 0.3536, y: small.midY + small.height * 0.3536)
        await drag(handle, NSPoint(x: handle.x + 70, y: handle.y + 70), holds: "person-larger")
        check("the handle makes them larger, and they stay in the corner", over.testPerson.map { $0.width > small.width + 60 && abs($0.minX - small.minX) < 1 && abs($0.minY - small.minY) < 1 } == true, "\(small) to \(String(describing: over.testPerson))")
        check("the next recording has that size", preferences.recordFaceSize > Face.usual + 0.05, "\(preferences.recordFaceSize)")
        editor.undo()
        editor.undo()
        await wait(0.2)
        check("two steps back", over.testPerson == first, "\(String(describing: over.testPerson))")
        editor.redo()
        editor.redo()

        // While it plays, with the zoom.
        editor.setZoom(true)
        await wait(2.6)
        editor.stop()
        editor.go(to: 2.6)
        _ = await wait(0.4)
        editor.playOrStop()
        var missing = 0, seen = 0
        for _ in 0..<100 { await wait(0.02); seen += 1; if over.testPerson == nil { missing += 1 } }
        editor.stop()
        await wait(0.4)
        check("they stay while it plays", missing == 0 && seen == 100, "\(missing) of \(seen)")
        check("the zoom does not touch them", editor.canvas.close.width < 0.99 && over.testPerson.map { $0.width > small.width + 60 } == true, "\(editor.canvas.close)")
        await look("person-zoom")

        // Without them, cropped, and as a file.
        editor.setFace(false)
        editor.setKeys(false)
        await wait(0.3)
        check("both can be left out", over.testPerson == nil && over.testSign == nil)
        await look("person-without")
        editor.setFace(true)
        editor.setKeys(true)
        editor.setZoom(false)
        editor.beginCut()
        await wait(0.5)
        await look("person-trim")
        let fixed = over.testPerson, steps = editor.canvas.undoActions.count
        await drag(middle(), NSPoint(x: middle().x + 200, y: middle().y + 100))
        check("in Trim nobody moves them", over.testPerson == fixed && editor.canvas.undoActions.count == steps, "\(String(describing: over.testPerson))")
        editor.cancelCut()
        window.setContentSize(NSSize(width: 100, height: 100))
        editor.go(to: 4.6)
        await wait(0.5)
        await look("person-smallest")
        RecordingWindowController.testFile(file)
        await store.finish(id)
        await wait(0.3)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let made = try? await generator.image(at: CMTime(film: 4.6)).image, let data = NSBitmapImageRep(cgImage: made).representation(using: .png, properties: [:]) {
            try? data.write(to: folder.appendingPathComponent("person-file.png"))
        }
        check("the file is made", store.isReady(id))
        window.close()
        (preferences.recordCamera, preferences.recordKeys, preferences.recordFaceSize) = (false, false, Face.usual)
        RecordingController.testPerson = nil
        await wait(0.3)
    }

    /// Crop and marks on a recording, with a made-up mouse.
    private static func videoEdit(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") video edit: \(name)\(detail.isEmpty ? "" : " (\(detail))")") }
        let file = folder.appendingPathComponent("Safari 2026-12-24 at 11.02.40.mp4"), store = ZoomStore.shared
        try? FileManager.default.removeItem(at: file)
        guard let activity = try? await ZoomTests.demo(file) else { return check("there is a film", false) }
        let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced)
        await state.historyService.addRecording(file, zoom: id)
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let id, let (editor, window) = await RecordingWindowController.testOpened(file) else { return check("the editor opens", false) }
        func look(_ name: String) async { await picture(name, around: window.frame.insetBy(dx: -40, dy: -40)) }
        let canvas = editor.canvas
        await wait(0.8)
        check("the film is shown under the marks", canvas.film?.isReady == true)
        await look("video-edit-new")
        await hints(window, "video-edit")

        /// From 0 to 1 over what is shown, from the top left.
        func drag(_ points: (Double, Double)...) async {
            func event(_ type: NSEvent.EventType, _ point: (Double, Double)) -> NSEvent {
                let place = CGPoint(x: canvas.imageRect.minX + point.0 * canvas.imageRect.width, y: canvas.imageRect.maxY - point.1 * canvas.imageRect.height)
                return NSEvent.mouseEvent(with: type, location: canvas.convert(place, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            canvas.mouseDown(with: event(.leftMouseDown, points[0]))
            for point in points.dropFirst() { canvas.mouseDragged(with: event(.leftMouseDragged, point)); await wait(0.03) }
            canvas.mouseUp(with: event(.leftMouseUp, points.last!))
        }
        editor.go(to: 6)
        await wait(0.4)
        await drag((0.62, 0.28), (0.5, 0.35), (0.36, 0.42))
        check("an arrow comes at the moment shown, for four seconds", canvas.annotations.last?.time == 6...10 && editor.lit == 6...10)
        editor.state.tool = .annotate(.blur)
        await drag((0.17, 0.77), (0.3, 0.8), (0.4, 0.83))
        check("a cover is there all the time", canvas.annotations.last.map { $0 is BlurAnnotation && $0.time == nil } == true && editor.lit == 0...editor.length)
        editor.state.tool = .annotate(.highlight)
        editor.go(to: 7)
        await drag((0.17, 0.44), (0.3, 0.46), (0.33, 0.475))
        await wait(0.6)
        await look("video-edit-marks")
        editor.pull(.end, to: 9)
        editor.endPull()
        check("an end can be pulled", canvas.annotations.last?.time == 7...9 && abs(editor.now - 7) < 0.01, "\(String(describing: canvas.annotations.last?.time)), \(editor.now)")
        canvas.performUndo()
        check("and undone", canvas.annotations.last?.time == 7...11)
        editor.go(to: 14)
        await wait(0.4)
        check("later the arrow is gone, the cover is not", canvas.reachable.count == 1 && canvas.reachable.first is BlurAnnotation)
        await look("video-edit-later")
        editor.go(to: 7)
        editor.state.tool = .crop
        await wait(0.3)
        await look("video-edit-crop-new")
        await drag((0.1, 0.12), (0.5, 0.5), (0.72, 0.9))
        await wait(0.3)
        await look("video-edit-crop")
        editor.applyCrop()
        await wait(0.6)
        let crop = canvas.filmCrop
        check("the crop is there", crop.map { abs($0.width / activity.points.width - 0.62) < 0.01 } == true && editor.state.tool != .crop)
        await look("video-edit-cropped")
        editor.state.tool = .crop
        await wait(0.3)
        check("cropping again shows all of the film with the box", canvas.imageRect.width == activity.points.width && canvas.cropRect == crop)
        await look("video-edit-crop-again")
        canvas.cancelCrop()
        check("and Escape goes back to it", canvas.filmCrop == crop && canvas.imageRect.size == crop?.size && editor.state.tool != .crop)
        editor.playOrStop()
        await wait(1)
        check("it plays", editor.isPlaying && editor.now > 7.5)
        editor.stop()

        /// As the keyboard sends them: arrow keys bring flags of their own.
        func key(_ code: UInt16, _ letters: String = "", _ flags: NSEvent.ModifierFlags = []) {
            _ = editor.handle(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags.union((123...126).contains(code) ? [.numericPad, .function] : []), timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code
            )!)
        }
        let marks = canvas.annotations, arrow = marks[0], hidden = marks[1]
        editor.go(to: 8)
        canvas.deselectAll()
        canvas.select(arrow)
        let place = arrow.bounds
        key(124)
        check("an arrow key moves what is selected", abs(arrow.bounds.minX - place.minX - 1) < 0.01 && editor.now == 8)
        canvas.performUndo()
        let filmed = hidden.bounds.offsetBy(dx: canvas.frameOrigin.x, dy: canvas.frameOrigin.y)
        canvas.deselectAll()
        canvas.select(hidden)
        editor.state.tool = .crop
        await wait(0.1)
        key(51)
        key(0, "d", .command)
        check("while cropping no key changes a mark", canvas.annotations.count == 3)
        key(53)
        check("Escape leaves the crop, and every mark is where it was", editor.state.tool != .crop && canvas.filmCrop == crop && hidden.bounds.offsetBy(dx: canvas.frameOrigin.x, dy: canvas.frameOrigin.y).insetBy(dx: -0.01, dy: -0.01).contains(filmed))
        canvas.select(arrow)
        editor.go(to: 20)
        check("a mark that nobody sees is not selected any more, its time still is", !canvas.hasSelection && editor.lit == 6...10)
        editor.go(to: 8)
        canvas.selectAll()
        editor.pull(.end, to: 9)
        editor.endPull()
        check("pulling several marks leaves the cover alone", hidden.time == nil && editor.lit == 0...editor.length, "\(canvas.annotations.map(\.time))")
        check("nor does a second pull find it", editor.focused == nil)
        editor.pull(.end, to: 9)
        editor.endPull()
        check("and it stays hidden", hidden.time == nil)
        canvas.deselectAll()
        canvas.select(arrow)
        let steps = canvas.undoActions.count, from = arrow.bounds.minX
        for _ in 0..<70 { key(124) }
        check("a key that is held is one step", canvas.undoActions.count == steps + 1 && abs(arrow.bounds.minX - from - 70) < 0.01)
        canvas.performUndo()
        check("and undone in one", abs(arrow.bounds.minX - from) < 0.01)
        canvas.deselectAll()
        func down(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: canvas.convert(CGPoint(x: canvas.imageRect.width * x, y: canvas.imageRect.height * y), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // A word: its letters have one time.
        editor.state.tool = .annotate(.pen)
        var pencil = PencilTests.Hand(window: window, canvas: canvas)
        let wide = canvas.imageRect.width, high = canvas.imageRect.height
        for letter in 0..<3 {
            let x = wide * (0.5 + 0.04 * Double(letter))
            pencil.draw([CGPoint(x: x, y: high * 0.3), CGPoint(x: x + wide * 0.01, y: high * 0.4), CGPoint(x: x + wide * 0.02, y: high * 0.3)], later: letter == 0 ? 5 : 0.4)
        }
        let letters = canvas.annotations.suffix(3)
        await look("video-edit-writing")
        editor.pull(.end, to: 13)
        editor.endPull()
        check("a word that is written has one time", canvas.annotations.count == 6 && letters.allSatisfy { $0.time?.upperBound == letters.first?.time?.upperBound && $0.time.map { abs($0.upperBound - 13) < 0.1 } == true }, "\(letters.map { $0.time ?? 0...0 })")
        for _ in 0..<6 where canvas.annotations.count > 3 { canvas.performUndo() }
        editor.state.tool = .annotate(.rectangle)
        canvas.mouseDown(with: down(.leftMouseDown, 0.5, 0.8))
        canvas.mouseDragged(with: down(.leftMouseDragged, 0.7, 0.9))
        key(53)
        canvas.mouseDragged(with: down(.leftMouseDragged, 0.8, 0.9))
        canvas.mouseUp(with: down(.leftMouseUp, 0.8, 0.9))
        check("Escape gives up what is being drawn, and nothing else", canvas.annotations.count == 3 && RecordingWindowController.testEditor(file) != nil)
        editor.state.tool = .annotate(.text)
        canvas.mouseDown(with: down(.leftMouseDown, 0.55, 0.2))
        canvas.mouseUp(with: down(.leftMouseUp, 0.55, 0.2))
        canvas.testTyping?.insertText("Ask first", replacementRange: NSRange(location: NSNotFound, length: 0))
        await wait(0.3)
        await look("video-edit-typing")
        check("the line is about the text while it is typed", editor.lit == 8...12 && editor.focused == nil)
        canvas.commitTextEditing()
        let words = canvas.annotations.last
        check("a text has its time, also after a second edit", words?.time == 8...12)
        if let words = words as? TextAnnotation {
            let click = NSEvent.mouseEvent(with: .leftMouseDown, location: canvas.convert(CGPoint(x: words.bounds.midX, y: words.bounds.midY), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1)!
            editor.go(to: 9)
            canvas.mouseDown(with: click)
            canvas.testTyping?.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
            canvas.commitTextEditing()
        }
        check("and is still one text", canvas.annotations.count == 4 && canvas.annotations.last?.time == 8...12 && (canvas.annotations.last as? TextAnnotation)?.text == "Ask first!", "\(canvas.annotations.last?.time as Any)")
        for _ in 0..<2 { canvas.performUndo() }
        check("undo takes the text away again", canvas.annotations.count == 3)
        RecordingWindowController.testFile(file)
        await wait(0.2)
        await look("video-edit-saving")
        await store.finish(id)
        await wait(0.8)
        await look("video-edit-done")
        try? await ZoomTests.same(file, film: store.film(id, of: file), store.entry(id))
        check("the file has it all", store.entry(id).map { $0.isReady && $0.look.edits.marks.count == 3 && $0.look.edits.crop != nil } == true)
        // Close up: the tools work in the view that comes closer.
        editor.setZoom(true)
        editor.stop()
        editor.go(to: 6)
        await wait(0.9)
        let close = canvas.close, many = canvas.annotations.count
        editor.state.tool = .annotate(.rectangle)
        let middle = CGPoint(x: canvas.imageRect.minX + close.midX * canvas.imageRect.width, y: canvas.imageRect.maxY - close.midY * canvas.imageRect.height), seen = canvas.convert(middle, to: nil)
        let fit = canvas.enclosingScrollView.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) } ?? .zero
        canvas.mouseDown(with: down(.leftMouseDown, close.midX - 0.05, 1 - close.midY - 0.05))
        canvas.mouseDragged(with: down(.leftMouseDragged, close.midX + 0.05, 1 - close.midY + 0.05))
        canvas.mouseUp(with: down(.leftMouseUp, close.midX + 0.05, 1 - close.midY + 0.05))
        check("close up, the middle of the view is in the middle of the film", close.width < 0.99 && abs(seen.x - fit.x) < 2, "\(close), \(seen) \(fit)")
        check("and drawing works there", canvas.annotations.count == many + 1)
        await look("video-edit-close")
        if let scroll = canvas.enclosingScrollView as? FittingScrollView {
            let beside = scroll.hitTest(scroll.superview?.convert(NSPoint(x: 6, y: scroll.bounds.midY), from: scroll) ?? .zero)
            check("beside the film nothing can be drawn", beside.map { $0 !== canvas && !$0.isDescendant(of: canvas) } == true)
            canvas.zoomIn()
            await wait(0.5)
            let held = scroll.magnification
            editor.go(to: 6.4)
            check("closer by hand, the view stays in the hand", scroll.isByHand && scroll.magnification == held && held > 0)
            editor.playOrStop()
            editor.stop()
            check("until it is played", !scroll.isByHand && scroll.magnification != held, "\(scroll.isByHand), \(held) to \(scroll.magnification), \(canvas.close)")
        }
        canvas.performUndo()
        editor.setZoom(false)
        editor.go(to: 6)
        editor.state.tool = .annotate(.spotlight)
        await drag((0.3, 0.3), (0.4, 0.4), (0.6, 0.6))
        check("a spotlight comes for four seconds, like an arrow", canvas.annotations.last.map { $0 is SpotlightAnnotation && $0.time == 6...10 } == true)
        editor.go(to: 7)
        await wait(0.6)
        await look("video-edit-spotlight")
        canvas.performUndo()
        editor.setZoom(true)
        editor.stop()
        window.close()
        await store.finish(id)
        await wait(0.6)
        check("closing makes the file with the zoom", store.entry(id)?.isOn == true && store.jobs[id] == nil)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("edited.mp4"))
        try? FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("edited.mp4"))
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (_, window) = await RecordingWindowController.testOpened(file) else { return check("it opens again", false) }
        await wait(0.8)
        check("everything can be changed again", RecordingWindowController.testEditor(file)?.canvas.annotations.count == 3 && RecordingWindowController.testEditor(file)?.canvas.filmCrop != nil)
        await look("video-edit-again")
        let board = Clipboard.pasteboard.changeCount
        window.close()
        await wait(0.4)
        check("closing changes nothing", store.jobs[id] == nil && store.entry(id)?.isReady == true && Clipboard.pasteboard.changeCount == board)

        // Cut: a file that is only cut is never in the folder, not for a moment.
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (trimmer, player) = await RecordingWindowController.testOpened(file) else { return check("it opens for a cut", false) }
        await wait(0.8)
        trimmer.beginCut()
        trimmer.pull(.start, to: 5)
        trimmer.endPull()
        trimmer.pull(.end, to: 25)
        trimmer.endPull()
        await wait(0.9)
        await picture("video-trim", around: player.frame.insetBy(dx: -40, dy: -40))
        var bare = 0, looks = 0, before = ZoomStore.FileStamp(file)
        // Not confirmed: who wants the file wants it as the window shows it.
        RecordingWindowController.testFile(file)
        await wait(0.02)
        while store.jobs[id] != nil {
            await wait(0.02)
            // Every file that shows up there must be a finished one.
            if let now = ZoomStore.FileStamp(file), now != before {
                before = now
                looks += 1
                if let size = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first?.load(.naturalSize), size.width > 1_600 { bare += 1 }
            }
        }
        let entry = store.entry(id), seconds = (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0
        check("trimmed, it is still cropped and covered", entry.map { $0.isReady && $0.file.fits(file) && $0.look.edits.cut == 5...25 && $0.look.edits.crop != nil && $0.look.edits.marks.contains { $0.mark.kind == .blur } } == true && bare == 0 && abs(seconds - 20) < 0.1, "\(looks) files, \(seconds) s")
        check("and the marks stay where they were", entry?.look.edits.marks.map(\.time) == [6...10, nil, 7...11], "\(String(describing: entry?.look.edits.marks.map(\.time)))")
        try? await ZoomTests.same(file, film: store.film(id, of: file), entry)
        await wait(0.6)
        await picture("video-edit-trimmed", around: player.frame.insetBy(dx: -40, dy: -40))

        // Copy goes on without the window.
        trimmer.canvas.addAnnotation(TextAnnotation(origin: CGPoint(x: 200, y: 200), text: "Ask for the boat", color: .systemRed, fontSize: 32))
        await wait(0.2)
        let clipboard = Clipboard.pasteboard
        RecordingWindowController.testCopy(file)
        await wait(0.3)
        let isEmptyMeanwhile = clipboard.pasteboardItems?.isEmpty != false
        check("Copy closes the window", !player.isVisible)
        for _ in 0..<40 where CaptureCard.current?.model.working?.hasPrefix("Copying") != true && store.jobs[id] != nil { await wait(0.05) }
        check("a card in the corner says how far it is", CaptureCard.current?.model.working?.hasPrefix("Copying") == true)
        if let card = CaptureCard.current {
            await wait(0.35)
            await picture("video-edit-copying", around: card.testPanel.frame)
        }
        await store.finish(id)
        await wait(0.2)
        check("and then that it is copied", CaptureCard.current?.model.isCopied == true && CaptureCard.current?.model.working == nil)
        check("and the video comes when it is ready", isEmptyMeanwhile && (clipboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent == file.lastPathComponent && store.entry(id)?.look.edits.marks.count == 4)
        // It is made while somebody edits: Copy finds it ready.
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (ahead, aheadWindow) = await RecordingWindowController.testOpened(file) else { return check("it opens before a quick copy", false) }
        ahead.canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 300, y: 300, width: 200, height: 100), color: .black))
        await wait(1.6)
        await store.finish(id)
        check("the file is made while the window is open", aheadWindow.isVisible && store.entry(id).map { $0.look == $0.wanted && $0.look.edits.marks.count == 5 } == true)
        ahead.go(to: ahead.span.lowerBound + 3)
        await wait(0.5)
        check("the editor still plays its own film", ahead.player.currentItem?.status == .readyToPlay && ahead.player.currentItem?.error == nil)
        RecordingWindowController.testCopy(file)
        check("then Copy is there at once", store.jobs[id] == nil && (clipboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent == file.lastPathComponent)
        CaptureCard.close()
        // An older recording, small and ten minutes long.
        let long = folder.appendingPathComponent("Long 2025-01-01 at 09.00.00.mp4")
        try? FileManager.default.removeItem(at: long)
        guard (try? await VideoEditTests.stripes(long, size: CGSize(width: 1_280, height: 400), pictures: 300, each: 2)) != nil else { return check("a long film", false) }
        await state.historyService.addRecording(long)
        state.openRecording(long, takesKeyboard: false)
        guard let (longEditor, longWindow) = await RecordingWindowController.testOpened(long) else { return check("an older recording can be changed", false) }
        for _ in 0..<60 where state.historyService.items.first(where: { $0.url == long })?.zoom == nil { await wait(0.05) }
        check("an older recording is known in Recents", state.historyService.items.first { $0.url == long }?.zoom != nil)
        longEditor.go(to: 300)
        longEditor.canvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 300, y: 100), end: CGPoint(x: 600, y: 240), color: .systemRed, strokeWidth: 4))
        await wait(0.6)
        await picture("video-edit-long", around: longWindow.frame.insetBy(dx: -40, dy: -40))
        // An end is pulled with the mouse: the line gets larger for it.
        func hand(_ type: NSEvent.EventType, _ x: Double) {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 90), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: longWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1).map(longWindow.sendEvent)
        }
        let old = longEditor.lit
        var found = false
        for x in stride(from: longWindow.frame.width / 2 + 30, to: longWindow.frame.width / 2 - 10, by: -4) where !found {
            hand(.leftMouseDown, x)
            await wait(0.05)
            hand(.leftMouseDragged, x + 1)
            await wait(0.05)
            let isSame = longEditor.lit == old && longEditor.now == 300
            for step in stride(from: 5.0, through: 60, by: 5) { hand(.leftMouseDragged, x + step); await wait(0.02) }
            await wait(0.3)
            found = longEditor.lit != old
            if found {
                await picture("video-edit-pull", around: longWindow.frame.insetBy(dx: -40, dy: -40))
                check("a press alone changes no time", isSame)
            }
            hand(.leftMouseUp, x + 60)
            await wait(0.05)
            if !found { longEditor.go(to: 300) }
        }
        let pulled = longEditor.lit.map { $0.upperBound - $0.lowerBound } ?? 0
        check("in ten minutes an end can be set to a tenth", found && longEditor.lit?.lowerBound == 300 && pulled > 4.5 && pulled < 7, String(format: "%.2f s", pulled))
        longEditor.go(to: 1_000)
        longEditor.canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 300, y: 100, width: 200, height: 100), color: .systemRed, strokeWidth: 4))
        check("at the end a new mark still gets its time", longEditor.canvas.annotations.last?.time == 596...600)
        longWindow.close()
        await wait(0.3)
        if let id = state.historyService.items.first(where: { $0.url == long })?.zoom { await store.cancel(id) }
    }

    private static func player(_ state: AppState) async {
        let url = folder.appendingPathComponent("Safari 2026-12-24 at 10.30.12.mp4")
        try? FileManager.default.removeItem(at: url)
        guard await GalleryVideo.write(SamplePicture.page, to: url) else { return }
        RecordingWindowController.show(url, preferences: state.preferences) { _, _ in }
        if let (_, window) = await RecordingWindowController.testOpened(url) {
            await wait(0.8)
            await picture("player", around: window.frame.insetBy(dx: -40, dy: -40))
            await hints(window, "player")
            window.close()
        }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Photographing

    private static func bottomStrip(width: CGFloat) -> NSRect {
        let visible = NSScreen.main!.visibleFrame
        return NSRect(x: visible.midX - width / 2, y: visible.minY + 60, width: width, height: 140)
    }

    /// The menu bar panel and popovers have no window of their own here.
    private static func panel(_ view: some View, radius: CGFloat) -> NSWindow {
        let hosting = NSHostingView(rootView: view
            .environment(\.controlActiveState, .key)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(.white.opacity(0.12))))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hosting
        return window
    }

    private static func window(_ name: String, _ window: NSWindow, settle: Double = 0.9) async {
        window.isReleasedWhenClosed = false
        window.center()
        window.orderFrontRegardless()
        await wait(settle)
        await picture(name, around: window.frame.insetBy(dx: -36, dy: -36))
        window.orderOut(nil)
    }

    private static func picture(_ name: String, around rect: NSRect) async {
        let screen = NSScreen.main!
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            drawnByHand(name, around: rect)
            return
        }
        let mine = content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier && $0.windowLayer < 0
        }
        let area = rect.intersection(screen.frame)
        let config = CaptureService.screenshotConfiguration()
        config.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY, width: area.width, height: area.height)
        config.width = Int(area.width * 2)
        config.height = Int(area.height * 2)
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, including: mine), configuration: config
        ) else { print("no picture: \(name)"); return }
        try? ImageEncoder.losslessPNG(for: image, pointSize: area.size)?
            .write(to: folder.appendingPathComponent("\(name).png"))
    }

    /// With the Mac locked, macOS gives no pictures of the screen. The windows
    /// can still draw themselves, only without glass and shadows.
    private static func drawnByHand(_ name: String, around rect: NSRect) {
        guard let picture = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(rect.width * 2), pixelsHigh: Int(rect.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }
        picture.size = rect.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
        for window in NSApp.windows.filter({ $0.isVisible && $0.frame.intersects(rect) && $0.level.rawValue < 0 }).sorted(by: { $0.level.rawValue < $1.level.rawValue }) {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: drawn)
            let frame = window.frame.offsetBy(dx: -rect.minX, dy: -rect.minY)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if window.styleMask.contains(.titled) {
                let shape = NSBezierPath(roundedRect: frame, xRadius: 16, yRadius: 16)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 50
                shadow.shadowOffset = NSSize(width: 0, height: -24)
                shadow.shadowColor = .black.withAlphaComponent(0.4)
                shadow.set()
                NSColor.black.setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
                shape.addClip()
            }
            drawn.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        try? picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }

    private static func showBackdrop(hasPage: Bool = true) {
        let screen = NSScreen.main!
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let top = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
        top.image = hasPage ? wallpaper(screen.frame.size) : SamplePicture.hills(screen.frame.size)
        top.imageScaling = .scaleAxesIndependently
        window.contentView = top
        backdrop = window
        window.orderFrontRegardless()
        window.level = NSWindow.Level(floor - 2)
    }

    // MARK: - Staying out of the way

    static func keepWindowsBehindTheDesktop() {
        func swap(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
            guard let a = class_getInstanceMethod(type, original), let b = class_getInstanceMethod(type, replacement) else {
                print("cannot replace \(original)"); return
            }
            method_exchangeImplementations(a, b)
        }
        swap(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.gallery_orderFrontRegardless))
        swap(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.gallery_makeKeyAndOrderFront(_:)))
        swap(NSWindow.self, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.gallery_makeKeyAndOrderFront(_:)))
        swap(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), #selector(NSWindow.gallery_yes))
        swap(NSWindow.self, #selector(getter: NSWindow.isMainWindow), #selector(NSWindow.gallery_yes2))
        // The bars really float over someone else's active app.
        if ProcessInfo.processInfo.arguments.contains("--inactive") { return }
        for name in ["_hasActiveAppearance", "_hasKeyAppearance", "_hasMainAppearance"] {
            if let method = class_getInstanceMethod(NSWindow.self, Selector((name))) {
                let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
                method_setImplementation(method, imp_implementationWithBlock(yes))
            }
        }
        if let method = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive)) {
            let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
            method_setImplementation(method, imp_implementationWithBlock(yes))
        }
        for name in ["activateIgnoringOtherApps:", "activate"] {
            if let method = class_getInstanceMethod(NSApplication.self, Selector((name))) {
                let nothing: @convention(block) (AnyObject) -> Void = { _ in }
                method_setImplementation(method, imp_implementationWithBlock(nothing))
            }
        }
    }

    // MARK: - Made-up content

    private static func wallpaper(_ size: NSSize) -> NSImage {
        let sky = SamplePicture.hills(size), window = SamplePicture.page
        return SamplePicture.draw(size) { context in
            sky.draw(in: NSRect(origin: .zero, size: size))
            let frame = NSRect(x: 300, y: size.height - 200 - window.size.height, width: window.size.width, height: window.size.height)
            context.setShadow(offset: CGSize(width: 0, height: -14), blur: 40, color: CGColor(gray: 0, alpha: 0.35))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            NSBezierPath(roundedRect: frame, xRadius: 14, yRadius: 14).addClip()
            window.draw(in: frame)
            context.endTransparencyLayer()
        }
    }

    private static func loupeSample() -> NSImage {
        SamplePicture.draw(NSSize(width: 11, height: 11)) { _ in
            for x in 0..<11 {
                for y in 0..<11 {
                    Design.hex(y > 6 + x / 5 ? 0x9CC2C9 : y > 3 - x / 4 ? 0x2F6670 : 0x15404F).setFill()
                    NSRect(x: x, y: y, width: 1, height: 1).fill()
                }
            }
        }
    }

    /// Recents with everything in it, and finding something there.
    private static func search(_ state: AppState) async {
        let history = state.historyService, folder = TestRun.folder.appendingPathComponent("search", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = NSSize(width: 320, height: 200), looks = pictures().compactMap(\.thumbnail)
        let made: [(app: String, days: Double, words: String?, look: Int)] = [
            ("Safari", 0, "Lake cabin\nThree nights in March, two guests\nBooking code LK-4471-09\n$640 for the whole stay", 0),
            ("Zoom", 0.1, nil, 1), ("Mail", 0.12, "Your booking for the lake cabin in March is confirmed. We look forward to seeing you at the end of the road", 2), ("Notes", 0.2, "Shopping", 3),
            ("Safari", 1, "Weather for the weekend", 1), ("Messages", 1.1, "Did you book the cabin?", 2), ("Figma", 6, "Logo ideas", 3), ("Safari", 6.1, "Trains to the lake", 1),
            ("Photos", 6.2, "", 2), ("Preview", 6.3, "Rent a car", 0), ("Calendar", 400, "Cabin weekend with Ana", 3),
        ]
        // From noon, or soon after midnight "today" would be yesterday.
        let noon = Calendar.current.startOfDay(for: Date()).addingTimeInterval(43_200)
        history.galleryItems(made.enumerated().map { index, one in
            let date = noon.addingTimeInterval(-one.days * 86_400), url = folder.appendingPathComponent("\(CaptureName.make(one.app, date: date)).png")
            try? ImageEncoder.losslessPNG(for: SamplePicture.hills(size).cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: size)?.write(to: url)
            if let words = one.words { OriginalFile(url)?.keep(words: words, marks: nil) }
            return HistoryItem(id: url.lastPathComponent, url: url, date: date, thumbnail: looks[one.look], duration: one.app == "Zoom" ? 74 : nil)
        })
        let words = history.words
        words.reader = { _, _ in }
        for (name, text) in [("all", ""), ("words", "cabin"), ("day", "safari"), ("nothing", "zebra")] {
            let search = RecentSearch()
            search.start(with: text)
            await window("search-\(name)", panel(MenuBarView(search: search).environmentObject(state), radius: 14), settle: 1.2)
        }
        await searchKeys(state)
        // Many that nobody has read yet.
        words.reader = { _, _ in try? await Task.sleep(for: .seconds(5)) }
        for item in history.items.dropFirst(4) { OriginalFile.dropTraces(of: item.url) }
        let search = RecentSearch()
        search.start(with: "cabin")
        await window("search-reading", panel(MenuBarView(search: search).environmentObject(state), radius: 14), settle: 1.2)
    }

    /// Typing in the open menu, and going through what was found.
    private static func searchKeys(_ state: AppState) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") search: \(name) \(detail)") }
        let search = RecentSearch(), window = panel(MenuBarView(search: search).environmentObject(state), radius: 14), items = state.historyService.items
        window.orderFrontRegardless()
        await wait(0.5)
        func press(_ code: Int, _ letters: String, _ flags: NSEvent.ModifierFlags = []) async {
            // The app hands keys only to the window in front, which this is not.
            let isOpen = search.isOpen
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: UInt16(code)
                ) else { continue }
                isOpen ? window.sendEvent(event) : NSApp.sendEvent(event)
            }
            await wait(0.3)
        }
        func arrow(_ code: Int, _ key: Int) async { await press(code, String(UnicodeScalar(UInt32(key))!), [.function, .numericPad]) }
        await click(NSPoint(x: window.frame.width - 22, y: window.frame.height - searchSign), in: window)
        await wait(0.3)
        await press(kVK_ANSI_B, "b")
        check("after a click on the sign, letters go in the field", search.words == "b", search.words)
        await press(kVK_Escape, "\u{1B}")
        await press(kVK_Escape, "\u{1B}")
        await press(kVK_ANSI_C, "c")
        check("a letter in the open menu begins", search.isOpen && search.words == "c", search.words)
        for (code, letter) in [(kVK_ANSI_A, "a"), (kVK_ANSI_B, "b")] { await press(code, letter) }
        let cabins = items.indices.filter { [0, 2, 5, 10].contains($0) }.map { items[$0].id }
        check("the next letters go behind it", search.words == "cab" && search.found?.map(\.id) == cabins, search.words)
        check("the first is chosen", search.chosen == cabins[0])
        await arrow(kVK_DownArrow, NSDownArrowFunctionKey)
        await arrow(kVK_DownArrow, NSDownArrowFunctionKey)
        await arrow(kVK_UpArrow, NSUpArrowFunctionKey)
        check("the arrows go up and down", search.chosen == cabins[1], search.chosen ?? "none")
        await press(kVK_Escape, "\u{1B}")
        check("Escape takes the words away", search.isOpen && search.words.isEmpty && search.found == nil)
        await arrow(kVK_DownArrow, NSDownArrowFunctionKey)
        await arrow(kVK_RightArrow, NSRightArrowFunctionKey)
        await arrow(kVK_DownArrow, NSDownArrowFunctionKey)
        check("the arrows go through the days", search.chosen == items[3].id, search.chosen ?? "none")
        await arrow(kVK_DownArrow, NSDownArrowFunctionKey)
        await arrow(kVK_RightArrow, NSRightArrowFunctionKey)
        check("also into the next one", search.chosen == items[5].id, search.chosen ?? "none")
        await picture("search-chosen", around: window.frame.insetBy(dx: -40, dy: -40))
        await press(kVK_Escape, "\u{1B}")
        check("Escape again brings the menu back", !search.isOpen)
        await press(kVK_ANSI_F, "f", .command)
        check("so does \u{2318}F the search", search.isOpen && search.words.isEmpty)
        await press(kVK_Escape, "\u{1B}")
        // With Japanese or Chinese typing the letters belong to the field from the first one on.
        func watch(_ view: NSView?) -> PanelWatch.Watch? { view as? PanelWatch.Watch ?? view?.subviews.lazy.compactMap(watch).first }
        watch(window.contentView)?.makesWords = { true }
        await press(kVK_ANSI_C, "c")
        await press(kVK_ANSI_A, "a")
        check("the first letter is typed in the field, too", watch(window.contentView) != nil && search.words == "ca", search.words)
        window.orderOut(nil)
        await wait(0.2)
        check("it is closed with the menu", !search.isOpen)
    }

    private static func pictures() -> [HistoryItem] {
        let size = NSSize(width: 320, height: 200)
        let images = [
            SamplePicture.page, SamplePicture.hills(size), SamplePicture.hills(size, sky: [0xF6B7A0, 0xD7748A, 0x5C4B7D], land: [0x7B5A7E, 0x4B3D64, 0x2A2647]),
            SamplePicture.hills(size, sky: [0xE9F0D2, 0xA9CDB0, 0x5F9E97], land: [0x7DAA72, 0x4B7F55, 0x24523E]),
        ]
        return images.enumerated().map { index, image in
            HistoryItem(id: "\(index)", url: URL(fileURLWithPath: "/tmp/\(index).png"), date: Date(), thumbnail: image, duration: index == 1 ? 12 : nil)
        }
    }
}

extension NSWindow {
    private func gallery_place() {
        guard level.rawValue >= 0 else { return }
        // The frozen screen belongs under its overlay.
        level = NSWindow.Level(Gallery.floor + (level.rawValue >= NSWindow.Level.statusBar.rawValue && !(self is StillWindow) ? 1 : 0))
    }
    @objc func gallery_orderFrontRegardless() { gallery_place(); gallery_orderFrontRegardless() }
    @objc func gallery_makeKeyAndOrderFront(_ sender: Any?) { orderFrontRegardless() }
    @objc func gallery_yes() -> Bool { true }
    @objc func gallery_yes2() -> Bool { true }
}

/// A few seconds of still picture, for the player window.
enum GalleryVideo {
    static func write(_ image: NSImage, to url: URL) async -> Bool {
        guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: picture.width, AVVideoHeightKey: picture.height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: picture.width, kCVPixelBufferHeightKey as String: picture.height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<60 {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: picture.width, height: picture.height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )?.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 5))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}
#endif
