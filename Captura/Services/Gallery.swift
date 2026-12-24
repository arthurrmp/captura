#if DEBUG
import AppKit
import AVFoundation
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
    fileprivate static let floor = Int(CGWindowLevelForKey(.minimumWindow)) + 10

    static func run(_ state: AppState, folder: URL) async {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let arguments = ProcessInfo.processInfo.arguments
        NSApp.appearance = NSAppearance(named: arguments.contains("--light") ? .aqua : .darkAqua)
        if let index = arguments.firstIndex(of: "--only"), index + 1 < arguments.count {
            only = Set(arguments[index + 1].split(separator: ",").map(String.init))
        }
        keepWindowsBehindTheDesktop()
        showBackdrop()
        // The overlay must not bring the real screen into the pictures.
        if let screen = NSScreen.main { FrozenScreens.testStill = wallpaper(screen.frame.size).cgImage(forProposedRect: nil, context: nil, hints: nil) }
        if only.contains("updates") {
            Updates.shared.gallery()
            only = ["settings-general", "menu"]
        }

        for (index, name) in settingsTabs.enumerated() where wants("settings-\(name)") {
            await window("settings-\(name)", settings(state, tab: index), settle: name == "screenshots" ? 4 : 0.9)
        }
        if only.contains("clicks") { await clicks(state) }
        if wants("menu") {
            state.historyService.galleryItems(pictures())
            await window("menu", panel(MenuBarView().environmentObject(state), radius: 14))
        }
        for step in 0..<3 where wants("welcome-\(step + 1)") {
            await window("welcome-\(step + 1)", welcome(state, step: step), settle: 2.2)
        }
        if wants("editor") { await editor(state) }
        if wants("covers") { await covers(state) }
        if wants("marks") { await marks(state) }
        if wants("popovers") {
            let editorState = EditorState()
            editorState.backdropImage = SamplePicture.page
            editorState.background = CaptureBackground.presets[3]
            await window("popover-color", panel(ColorSwatchPopover(selection: .constant(Color(nsColor: .systemRed))), radius: 14))
            await window("popover-cover", panel(CoverSwatchPopover(selection: .constant(nil)), radius: 14))
            await window("popover-background", panel(BackgroundPopover(state: editorState), radius: 14))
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
        if only.contains("freeze") { await freeze(state) }
        // Two halves that can run side by side.
        if wants("stage") {
            for (name, hint) in [("rest", nil), ("file", .file), ("window", .window), ("area", .area), ("desktop", .desktop), ("copy", .copy), ("save", .save), ("editor", .editor)] as [(String, ScreenshotsHint?)] {
                let view = NSHostingView(rootView: ScreenshotsStage(preferences: state.preferences, lit: hint).environment(\.stageBleed, 0).frame(width: 574))
                let stage = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 574, height: 212), styleMask: .borderless, backing: .buffered, defer: false)
                stage.contentView = view
                await window("stage-\(name)", stage, settle: 1.3)
            }
        }
        if wants("card-use") { await card(looks: false) }
        if wants("card-look") { await card(looks: true) }
        if only.contains("card-real") { await realCard(state) }
        if wants("record") { await record(state) }
        if only.contains("record-use") { await recordingUse(state) }
        if wants("scroll") { await scroll() }
        if wants("player") { await player() }
        print("gallery: \(folder.path)")
    }

    private static func wants(_ name: String) -> Bool { only.isEmpty || only.contains { name.hasPrefix($0) } }
    private static func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    // MARK: - Windows

    private static let settingsTabs = SettingsPage.allCases.map(\.title).map { $0.lowercased() }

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
        view.showMessage(repeatKeys: state.preferences.areaHotkey?.displayString)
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
        await wait(0.2)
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

        // The shortcut for the whole screen, while the screen stands still and
        // an area is half done: the picture is the still. In this run the
        // still is made up, so the real screen would look different.
        let preferences = state.preferences
        preferences.copyToClipboardAfterCapture = false
        preferences.autoSaveToFolder = false
        preferences.openEditorAfterCapture = false
        CaptureCard.testPointer = .zero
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
        await hints(card.testPanel, "card")
        await wait(6)
        check("stays under the pointer", CaptureCard.current === card)
        CaptureCard.testPointer = away
        await wait(2)
        check("stays a little after the pointer left", CaptureCard.current === card)
        await wait(1.8)
        check("then goes away", CaptureCard.current == nil && !card.testPanel.isVisible)

        let size = card.testPanel.frame.size
        for (name, x, y) in [("copy", size.width / 2 - 62, size.height / 2), ("edit", size.width / 2, size.height / 2), ("save", size.width / 2 + 62, size.height / 2), ("close", 69, size.height - 69), ("picture", size.width - 68, 68)] {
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
        RecordingController.begin(target: .region(SelectedRegion(localRect: NSRect(x: 330, y: 580, width: 700, height: 200), on: screen)), preferences: state.preferences) { _, _ in }
        await wait(0.8)
        await picture("record-white", around: around)
        RecordingController.testDiscard()
        await wait(0.5)
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        state.preferences.recordMicrophone = true
        RecordingController.begin(target: .region(region), preferences: state.preferences) { _, _ in }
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
            HUD.show(icon: "stop.circle", message, duration: 20)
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
            RecordingController.begin(target: .region(region), preferences: preferences) { _, _ in }
            let before = EscapeKey.isTaken
            RecordingController.testRecord()
            for _ in 0..<100 where !RecordingController.testIsCounting { await wait(0.01) }
            let during = EscapeKey.isTaken
            cancel()
            check("\(name) cancels the countdown", !before && during && RecordingController.active == nil && !EscapeKey.isTaken)
        }
        preferences.recordCountdown = false
        RecordingController.begin(target: .window(.max), preferences: preferences) { _, _ in }
        RecordingController.testRecord()
        for _ in 0..<100 where RecordingController.active != nil { await wait(0.05) }
        check("Escape is given back when it cannot start", RecordingController.active == nil && !EscapeKey.isTaken)

        let stage = RecordingTests.stage(NSSize(width: 500, height: 320))
        await wait(0.5)
        var saved: (url: URL, endedByItself: Bool)?
        RecordingController.begin(target: .window(CGWindowID(stage.window.windowNumber)), preferences: preferences) { saved = ($0, $1) }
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
        // As CapturaApp does it: the player must not take the keyboard.
        var keyCalls = 0
        let watch = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { _ in keyCalls += 1 }
        state.openRecording(url, takesKeyboard: false)
        await wait(1)
        let window = NSApp.windows.first { $0.representedURL == url }
        check("the player opens without the keyboard", window?.isVisible == true && keyCalls == 0)
        NotificationCenter.default.removeObserver(watch)
        window?.close()
        await wait(0.3)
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

    private static func player() async {
        let url = folder.appendingPathComponent("Safari 2026-12-24 at 10.30.12.mp4")
        try? FileManager.default.removeItem(at: url)
        guard await GalleryVideo.write(SamplePicture.page, to: url) else { return }
        RecordingWindowController.show(url) { _ in }
        await wait(1.8)
        if let window = NSApp.windows.first(where: { $0.representedURL == url }) {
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

    private static func showBackdrop() {
        let screen = NSScreen.main!
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let top = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
        top.image = wallpaper(screen.frame.size)
        top.imageScaling = .scaleAxesIndependently
        window.contentView = top
        backdrop = window
        window.orderFrontRegardless()
        window.level = NSWindow.Level(floor - 2)
    }

    // MARK: - Staying out of the way

    private static func keepWindowsBehindTheDesktop() {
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
