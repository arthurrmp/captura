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
        if wants("popovers") {
            let editorState = EditorState()
            editorState.backdropImage = SamplePicture.page
            editorState.background = CaptureBackground.presets[3]
            await window("popover-color", panel(ColorSwatchPopover(selection: .constant(Color(nsColor: .systemRed))), radius: 14))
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
        if wants("record") { await record(state) }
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
        overlay.contentView = view
        overlay.orderFrontRegardless()
        CaptureModePicker.show(selected: .area, onSelect: { _ in }, onDrag: { _, _, _ in })
        await wait(0.6)
        await picture("choose-start", around: screen.frame)
        let top = screen.frame.height
        view.externalDrag(.began, at: NSPoint(x: 330, y: top - 230), modifiers: [])
        view.externalDrag(.moved, at: NSPoint(x: 900, y: top - 600), modifiers: [])
        await wait(0.4)
        await picture("choose-drag", around: screen.frame)
        CaptureModePicker.hide()
        overlay.orderOut(nil)
        await wait(0.3)
    }

    private static func record(_ state: AppState) async {
        let screen = NSScreen.main!
        let around = NSRect(x: screen.frame.minX + 250, y: screen.frame.minY + 250, width: 860, height: 580)
        // The hardest place to read the bar: over a white page.
        RecordingController.begin(target: .region(SelectedRegion(localRect: NSRect(x: 330, y: 580, width: 700, height: 200), on: screen)), preferences: state.preferences) { _ in }
        await wait(0.8)
        await picture("record-white", around: around)
        RecordingController.testDiscard()
        await wait(0.5)
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        RecordingController.begin(target: .region(region), preferences: state.preferences) { _ in }
        await wait(0.8)
        await picture("record-ready", around: around)
        RecordingController.galleryRunning()
        await wait(0.8)
        await picture("record-running", around: around)
        RecordingController.testDiscard()
        for window in NSApp.windows where window !== backdrop && window is NSPanel { window.orderOut(nil) }
        await wait(0.3)
    }

    private static func scroll() async {
        let screen = NSScreen.main!
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: screen)
        ScrollCaptureController.start(region: region, uiOnly: true) { _ in }
        await wait(0.8)
        await picture("scroll", around: NSRect(x: screen.frame.minX + 250, y: screen.frame.minY + 250, width: 1060, height: 580))
        for window in NSApp.windows where window !== backdrop { window.orderOut(nil) }
    }

    private static func player() async {
        let url = folder.appendingPathComponent("Captura 2026-12-24 at 10.30.12.mp4")
        try? FileManager.default.removeItem(at: url)
        guard await GalleryVideo.write(SamplePicture.page, to: url) else { return }
        RecordingWindowController.show(url) { _ in }
        await wait(1.8)
        if let window = NSApp.windows.first(where: { $0.representedURL == url }) {
            await picture("player", around: window.frame.insetBy(dx: -40, dy: -40))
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
        level = NSWindow.Level(Gallery.floor + (level.rawValue >= NSWindow.Level.statusBar.rawValue ? 1 : 0))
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
