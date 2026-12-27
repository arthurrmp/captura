#if DEBUG
import AppKit
import AVKit
import IOKit
import SwiftUI

/// How fast Captura feels and how much memory it takes: `--test-speed
/// [name,name]`. Plays what a hand does at 120 pictures a second and says how
/// long each picture took on the main thread. Nothing can be smooth when that
/// is more than 8 ms.
///
/// Build it with optimization, or the numbers say little. Like the gallery, it
/// keeps its windows behind the desktop picture.
@MainActor
enum SpeedTests {
    private static var only: Set<String> = []

    static func run(_ state: AppState, only names: String?) async {
        only = Set((names ?? "").split(separator: ",").map(String.init))
        NSApp.appearance = NSAppearance(named: .darkAqua)
        Gallery.keepWindowsBehindTheDesktop()
        SystemShortcuts.test = [:]
        await wait(1)
        if wants("rest") { await rest() }
        if wants("picker") { await picker() }
        if wants("loupe") { await loupe() }
        if wants("editor") { await editor(state) }
        if wants("lift") { await lift(state) }
        if wants("tall") { await tall(state) }
        if wants("menu") { await menu(state) }
        if wants("capture") { await capture(state) }
        if wants("stitch") { await stitch() }
        if wants("again") { await again(state) }
        if wants("choose") { await choose() }
        if wants("color") { await color() }
        if wants("canvas") { await canvas() }
        if wants("recents") { await recents(state) }
        if wants("card") { await card(state) }
        if wants("kept") { await kept(state) }
        if wants("record") { await record(state) }
        if wants("recorder") { await recorder() }
        if wants("player") { await player(state) }
        if wants("video-file") { await videoFile() }
        if wants("video-edit") { await videoEdit(state) }
        if wants("window") { await window(state) }
        await quiet(state)
    }

    static func wants(_ name: String) -> Bool { only.isEmpty || only.contains(name) }
    static func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    // MARK: - What is measured

    static func say(_ scene: String, _ what: String, _ value: Double, _ unit: String) {
        print("speed: \(scene) | \(what) | \(String(format: value < 10 ? "%.2f" : "%.0f", value)) \(unit)")
        fflush(stdout)
    }

    /// The number that Activity Monitor shows as "Memory", in MB.
    nonisolated static func memory() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Processor time of everything in the app, in seconds.
    nonisolated static func processorTime() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9 }
    nonisolated static func threadTime() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    /// Seconds of work of the graphics chip so far, for this app and for the
    /// part of macOS that puts all windows together.
    nonisolated static func graphicsTime() -> (own: Double, windows: Double) {
        var result = (own: 0.0, windows: 0.0), iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return result }
        defer { IOObjectRelease(iterator) }
        let own = "pid \(ProcessInfo.processInfo.processIdentifier),"
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard IOObjectConformsTo(entry, "AGXDeviceUserClient") != 0,
                  let creator = IORegistryEntryCreateCFProperty(entry, "IOUserClientCreator" as CFString, nil, 0)?.takeRetainedValue() as? String,
                  let usage = IORegistryEntryCreateCFProperty(entry, "AppUsage" as CFString, nil, 0)?.takeRetainedValue() as? [[String: Any]] else { continue }
            let time = usage.reduce(0.0) { $0 + ((($1["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0) / 1e9) }
            if creator.hasPrefix(own) { result.own += time }
            if creator.hasSuffix(", WindowServer") { result.windows += time }
        }
        return result
    }

    /// The highest memory between `start` and `stop`.
    final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var isRunning = true, highest = 0.0
        init() {
            Thread.detachNewThread { [self] in
                while true {
                    let now = SpeedTests.memory()
                    lock.lock()
                    highest = max(highest, now)
                    let goesOn = isRunning
                    lock.unlock()
                    guard goesOn else { return }
                    usleep(1000)
                }
            }
        }
        func stop() -> Double { lock.lock(); defer { lock.unlock() }; isRunning = false; return highest }
    }

    /// How long the main thread was busy at a time: while it is, nothing moves.
    final class Stalls {
        private var observer: CFRunLoopObserver?
        private var woke = CACurrentMediaTime()
        private(set) var longest = 0.0, total = 0.0
        init() {
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max) { [weak self] _, activity in
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting { woke = now }
                if activity == .beforeWaiting { longest = max(longest, now - woke); total += now - woke; woke = now }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        func stop() { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    /// Plays `count` steps at 120 a second, each one shown before the next.
    static func frames(_ scene: String, _ count: Int = 120, in window: NSWindow, _ step: (Int) -> Void) async {
        var main: [Double] = []
        let peak = Peak(), graphics = graphicsTime(), before = processorTime()
        for index in 0..<count {
            let started = CACurrentMediaTime(), used = threadTime()
            autoreleasepool {
                step(index)
                window.displayIfNeeded()
                CATransaction.flush()
            }
            main.append((threadTime() - used) * 1000)
            let rest = 1 / 120 - (CACurrentMediaTime() - started)
            await wait(max(0.0005, rest))
        }
        let all = (processorTime() - before) * 1000 / Double(count), sorted = main.sorted()
        say(scene, "one picture, usual", sorted[count / 2], "ms")
        say(scene, "one picture, slowest of 20", sorted[count * 19 / 20], "ms")
        say(scene, "processor for one picture", all, "ms")
        await wait(0.05)
        let drawn = graphicsTime()
        say(scene, "graphics chip for one picture", (drawn.own - graphics.own) * 1000 / Double(count), "ms")
        say(scene, "graphics chip, all windows", (drawn.windows - graphics.windows) * 1000 / Double(count), "ms")
        say(scene, "memory while moving", peak.stop(), "MB")
    }

    static func event(_ type: NSEvent.EventType, _ point: NSPoint, in window: NSWindow, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    /// Made-up content as large as the screen, in the way a capture has it.
    static func screenshot(_ points: NSSize = NSScreen.main!.frame.size, scale: CGFloat = 2) -> NSImage {
        let width = Int(points.width * scale), height = Int(points.height * scale)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: points).fill()
        let page = SamplePicture.page, side = page.size
        var row = 0, y = points.height
        while y > 0 {
            y -= side.height
            for x in stride(from: 0, to: points.width, by: side.width) { page.draw(in: NSRect(x: x, y: y, width: side.width, height: side.height)) }
            ("Row \(row) of the page" as NSString).draw(at: NSPoint(x: 40, y: y + 40), withAttributes: [.font: NSFont.systemFont(ofSize: 30)])
            row += 1
        }
        NSGraphicsContext.restoreGraphicsState()
        return NSImage(cgImage: context.makeImage()!, size: points)
    }

    // MARK: - Scenes

    private static func rest() async {
        await wait(3)
        let used = processorTime()
        await wait(5)
        say("at rest", "memory", memory(), "MB")
        say("at rest", "processor in 5 seconds", (processorTime() - used) * 1000, "ms")
    }

    private static func picker() async {
        let screen = NSScreen.main!, size = screen.frame.size
        FrozenScreens.testStill = await realStill()
        await wait(0.5)
        let before = memory(), peak = Peak(), started = CACurrentMediaTime()
        let overlay = SelectionOverlayWindow(areaOnly: false, frozen: FrozenScreens(hidesDesktopFiles: false)) { _ in }
        overlay.beginSelection()
        guard let window = NSApp.windows.first(where: { $0.contentView is SelectionOverlayView }), let view = window.contentView as? SelectionOverlayView else { return }
        window.displayIfNeeded()
        CATransaction.flush()
        say("choose an area", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
        await wait(0.6)
        view.clickableWindows = (0..<12).map { .init(id: CGWindowID($0), rect: NSRect(x: 60 + 90 * $0, y: 40 + 40 * $0, width: 420, height: 300)) }
        await frames("choose: moving the pointer", 240, in: window) { index in
            let t = Double(index) / 240
            view.mouseMoved(with: event(.mouseMoved, NSPoint(x: 30 + t * (size.width - 60), y: size.height * (0.5 + 0.4 * sin(t * 9))), in: window))
        }
        view.mouseDown(with: event(.leftMouseDown, NSPoint(x: 120, y: size.height - 120), in: window))
        await frames("choose: dragging an area", 240, in: window) { index in
            let t = Double(index) / 240
            view.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: 130 + t * (size.width - 260), y: size.height - 130 - t * (size.height - 260)), in: window))
        }
        say("choose an area", "memory it adds", peak.stop() - before, "MB")
        let stalls = Stalls()
        view.mouseUp(with: event(.leftMouseUp, NSPoint(x: size.width - 130, y: 130), in: window))
        overlay.close(afterFlash: true)
        await wait(0.6)
        stalls.stop()
        say("choose: the flash", "main thread busy in all", stalls.total * 1000, "ms")
        FrozenScreens.testStill = nil
        await wait(1.5)
        say("choose an area", "memory it leaves", memory() - before, "MB")
    }

    private static func loupe() async {
        let view = LoupeView(frame: NSRect(x: 0, y: 0, width: LoupeView.side, height: LoupeView.height))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = view
        window.orderFront(nil)
        guard let still = screenshot().cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        await frames("pick a color", 120, in: window) { index in
            view.capturedImage = still.cropping(to: CGRect(x: 100 + index * 9, y: 300 + index, width: 22, height: 22)).map { NSImage(cgImage: $0, size: NSSize(width: 11, height: 11)) }
            view.currentColor = ColorPickerOverlay.color(in: still, x: 111 + index * 9, y: 311 + index) ?? .clear
            view.needsDisplay = true
        }
        window.orderOut(nil)
    }

    static func open(_ image: NSImage, _ state: AppState) async -> EditorWindowController {
        let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
        editor.showWindow(nil)
        editor.window?.displayIfNeeded()
        CATransaction.flush()
        return editor
    }

    /// Draws with a tool from one place of the picture to another.
    static func draw(_ scene: String, _ tool: AnnotationTool, _ editor: EditorWindowController, from: CGPoint, to: CGPoint, count: Int = 90) async {
        guard let window = editor.window else { return }
        let canvas = editor.testCanvas
        canvas.mode = .tool(tool)
        func place(_ point: CGPoint) -> NSPoint { canvas.convert(point, to: nil) }
        canvas.mouseDown(with: event(.leftMouseDown, place(from), in: window))
        await frames(scene, count, in: window) { index in
            let t = CGFloat(index + 1) / CGFloat(count)
            canvas.mouseDragged(with: event(.leftMouseDragged, place(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t + 20 * sin(t * 12))), in: window))
        }
        canvas.mouseUp(with: event(.leftMouseUp, place(to), in: window))
    }

    private static func editor(_ state: AppState) async {
        let image = screenshot(), size = image.size
        await wait(0.5)
        let before = memory(), peak = Peak(), stalls = Stalls(), started = CACurrentMediaTime()
        var editor: EditorWindowController? = await open(image, state)
        guard let window = editor?.window, let canvas = editor?.testCanvas else { return }
        say("the editor", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
        await wait(1.5)
        stalls.stop()
        say("the editor", "longest stall after that", stalls.longest * 1000, "ms")
        say("the editor", "memory when open", memory() - before, "MB")
        await draw("editor: an arrow", .arrow, editor!, from: CGPoint(x: 200, y: 200), to: CGPoint(x: size.width - 300, y: size.height - 200))
        await draw("editor: the pen", .pen, editor!, from: CGPoint(x: 100, y: 500), to: CGPoint(x: size.width - 100, y: 300))
        await draw("editor: a blur", .blur, editor!, from: CGPoint(x: 300, y: 200), to: CGPoint(x: 1000, y: 600))
        for index in 0..<8 {
            canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 60 + 150 * index, y: 80, width: 120, height: 300), color: .systemRed, strokeWidth: 6))
        }
        await draw("editor: an arrow over many marks", .arrow, editor!, from: CGPoint(x: 200, y: 200), to: CGPoint(x: size.width - 300, y: size.height - 200))
        if let scroll = canvas.enclosingScrollView {
            let fit = scroll.magnification
            await frames("editor: zooming", 90, in: window) { index in
                scroll.setMagnification(fit * (1 + 1.5 * CGFloat(index) / 90), centeredAt: CGPoint(x: size.width / 2, y: size.height / 2))
            }
            await frames("editor: moving around", 90, in: window) { index in
                scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX + 4, y: scroll.contentView.bounds.minY + (index < 45 ? 3 : -3)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            scroll.magnification = fit
        }
        editor?.testState.background = CaptureBackground.presets[3]
        await wait(0.5)
        await draw("editor: an arrow with a background", .arrow, editor!, from: CGPoint(x: 200, y: 200), to: CGPoint(x: size.width - 300, y: size.height - 200))
        await frames("editor: the border slider", 60, in: window) { index in editor?.testState.backgroundPadding = 20 + Double(index) }
        say("the editor", "highest memory", peak.stop() - before, "MB")
        window.close()
        editor = nil
        await RunningWrites.finish()
        await wait(2)
        say("the editor", "memory it leaves", memory() - before, "MB")
    }

    /// Removing the background: from the press until it is gone. The animals
    /// are the pictures for accounts that every Mac has.
    private static func lift(_ state: AppState) async {
        for names in [["Parrot"], ["Owl", "Penguin", "Zebra"]] {
            let image = animals(names), before = memory(), scene = "background, \(names.count) in the picture"
            await wait(0.5)
            guard names.isEmpty || image != nil, let image else { return print("no pictures of animals on this Mac") }
            var editor: EditorWindowController? = await open(image, state)
            guard let window = editor?.window, let look = editor?.testState else { return }
            let opened = CACurrentMediaTime()
            while !look.canLift, CACurrentMediaTime() - opened < 20 { await wait(0.005) }
            say(scene, "until the button is there", (CACurrentMediaTime() - opened) * 1000, "ms")
            await wait(1)
            say(scene, "memory when open", memory() - before, "MB")
            for time in ["first press", "second press, back", "third press"] {
                let peak = Peak(), stalls = Stalls(), started = CACurrentMediaTime(), wasLifted = look.isSubjectLifted
                editor?.liftSubject()
                while look.isSubjectLifted == wasLifted, CACurrentMediaTime() - started < 20 {
                    await wait(0.001)
                }
                say(scene, time, (CACurrentMediaTime() - started) * 1000, "ms")
                await wait(0.6)
                stalls.stop()
                say(scene, "\(time): longest stall", stalls.longest * 1000, "ms")
                say(scene, "\(time): highest memory", peak.stop() - before, "MB")
            }
            window.close()
            editor = nil
            await RunningWrites.finish()
            await wait(2.5)
            say(scene, "memory it leaves", memory() - before, "MB")
        }
    }

    static func animals(_ names: [String], _ size: NSSize = NSSize(width: 1728, height: 1117)) -> NSImage? {
        let pictures = names.compactMap { NSImage(contentsOfFile: "/Library/User Pictures/Animals/\($0).heic") }
        guard pictures.count == names.count, let context = CGContext(
            data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor(white: 0.96, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        let side = min(size.height * 0.7, size.width / CGFloat(max(names.count, 1)) - 40)
        for (index, picture) in pictures.enumerated() { picture.draw(in: NSRect(x: 20 + CGFloat(index) * (side + 40), y: size.height * 0.15, width: side, height: side)) }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { NSImage(cgImage: $0, size: size) }
    }

    /// A long scrolling picture.
    private static func tall(_ state: AppState) async {
        let image = screenshot(NSSize(width: 1000, height: 12_000)), size = image.size
        await wait(0.5)
        let before = memory(), peak = Peak(), started = CACurrentMediaTime()
        var editor: EditorWindowController? = await open(image, state)
        guard let window = editor?.window, let canvas = editor?.testCanvas else { return }
        say("a long picture", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
        await wait(1.5)
        say("a long picture", "memory when open", memory() - before, "MB")
        await draw("a long picture: an arrow", .arrow, editor!, from: CGPoint(x: 200, y: 5_000), to: CGPoint(x: size.width - 300, y: 7_000), count: 60)
        if let scroll = canvas.enclosingScrollView {
            scroll.setMagnification(1, centeredAt: CGPoint(x: size.width / 2, y: size.height / 2))
            window.displayIfNeeded()
            CATransaction.flush()
            await wait(0.3)
            await frames("a long picture: scrolling", 90, in: window) { index in
                scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: scroll.contentView.bounds.minY + 30))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            await draw("a long picture: an arrow, close up", .arrow, editor!, from: CGPoint(x: 200, y: 6_100), to: CGPoint(x: size.width - 300, y: 6_300), count: 60)
        }
        say("a long picture", "highest memory", peak.stop() - before, "MB")
        window.close()
        editor = nil
        await RunningWrites.finish()
        await wait(2)
        say("a long picture", "memory it leaves", memory() - before, "MB")
    }

    private static func menu(_ state: AppState) async {
        // As in real life: full-size files, most of them seen for the first time.
        let folder = TestRun.folder.appendingPathComponent("many"), image = screenshot()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = ImageEncoder.losslessPNG(for: source, pointSize: image.size) else { return }
        let made = (0..<60).map { index -> HistoryItem in
            let url = folder.appendingPathComponent("\(index).png")
            try? data.write(to: url)
            return HistoryItem(id: "\(index).png", url: url, date: Date())
        }
        state.historyService.galleryItems(made)
        await wait(0.5)
        let before = memory(), peak = Peak(), started = CACurrentMediaTime()
        let hosting = NSHostingView(rootView: MenuBarView().environmentObject(state).background(.regularMaterial))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
        say("the menu", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
        await wait(0.001)
        // From here on: opening it is not a second stall.
        let stalls = Stalls()
        await wait(2)
        stalls.stop()
        say("the menu", "longest stall after that", stalls.longest * 1000, "ms")
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        if let scroll = find(hosting) {
            await frames("the menu: moving through Recents", 180, in: window) { index in
                scroll.contentView.scroll(to: NSPoint(x: CGFloat(index) * 30, y: 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        await wait(1)
        say("the menu", "highest memory", peak.stop() - before, "MB")
        window.orderOut(nil)
        window.contentView = nil
        await wait(1)
        say("the menu", "memory it leaves", memory() - before, "MB")
        state.historyService.galleryItems([])
        try? FileManager.default.removeItem(at: folder)
    }

    private static func capture(_ state: AppState) async {
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        let image = screenshot()
        // Read once before the start, and kept until the end: this one does
        // not count.
        _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil).map(ImageEncoder.copy)
        await wait(0.5)
        let before = memory()
        for (name, count) in [("a new screenshot", 1), ("ten screenshots", 10)] {
            let peak = Peak(), stalls = Stalls(), used = processorTime()
            var slowest = 0.0
            for _ in 0..<count {
                let started = CACurrentMediaTime()
                // Every capture is a picture of its own.
                autoreleasepool {
                    let own = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
                    let copy = ImageEncoder.copy(own)
                    let ready = CACurrentMediaTime()
                    state.handleCapture(Capture(image: NSImage(cgImage: copy, size: image.size), source: "Lake"))
                    CATransaction.flush()
                    slowest = max(slowest, CACurrentMediaTime() - ready)
                    _ = started
                }
                await wait(0.5)
            }
            await RunningWrites.finish()
            await wait(0.5)
            stalls.stop()
            say(name, "main thread busy until the card is there", slowest * 1000, "ms")
            say(name, "processor for each", (processorTime() - used) * 1000 / Double(count), "ms")
            say(name, "highest memory", peak.stop() - before, "MB")
        }
        CaptureCard.close()
        await wait(3)
        withExtendedLifetime(image) { say("ten screenshots", "memory it leaves", memory() - before, "MB") }
        CaptureCard.testPointer = nil
    }

    /// The same things over and over: does the memory come back?
    private static func again(_ state: AppState) async {
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        let image = screenshot()
        FrozenScreens.testStill = await realStill()
        await wait(1)
        say("again and again", "memory at the start", memory(), "MB")
        for round in 1...5 {
            let overlay = SelectionOverlayWindow(areaOnly: false, frozen: FrozenScreens(hidesDesktopFiles: false)) { _ in }
            overlay.beginSelection()
            if let window = NSApp.windows.first(where: { $0.contentView is SelectionOverlayView && $0.isVisible }), let view = window.contentView as? SelectionOverlayView {
                for index in 0..<30 {
                    view.mouseMoved(with: event(.mouseMoved, NSPoint(x: 30 + index * 9, y: 400), in: window))
                    window.displayIfNeeded()
                    CATransaction.flush()
                    await wait(0.008)
                }
            }
            overlay.close()
            await wait(1)
            say("again and again", "after choosing \(round) times", memory(), "MB")
        }
        for round in 1...5 {
            let editor = await open(image, state)
            await wait(0.4)
            await drawQuietly(editor)
            editor.window?.close()
            await RunningWrites.finish()
            await wait(1)
            say("again and again", "after the editor \(round) times", memory(), "MB")
        }
        FrozenScreens.testStill = nil
        await wait(8)
        say("again and again", "memory at the end", memory(), "MB")
        let started = threadTime()
        SpareMemory.giveBack()
        say("again and again", "giving it back takes", (threadTime() - started) * 1000, "ms")
        await wait(1)
        say("again and again", "memory after giving it back", memory(), "MB")
        if ProcessInfo.processInfo.environment["CAPTURA_STAYS"] != nil { await wait(60) }
        CaptureCard.testPointer = nil
    }

    static func drawQuietly(_ editor: EditorWindowController) async {
        guard let window = editor.window else { return }
        let canvas = editor.testCanvas
        canvas.mode = .tool(.arrow)
        canvas.mouseDown(with: event(.leftMouseDown, canvas.convert(CGPoint(x: 100, y: 100), to: nil), in: window))
        for index in 0..<30 {
            canvas.mouseDragged(with: event(.leftMouseDragged, canvas.convert(CGPoint(x: 110 + index * 20, y: 110 + index * 10), to: nil), in: window))
            window.displayIfNeeded()
            CATransaction.flush()
            await wait(0.008)
        }
        canvas.mouseUp(with: event(.leftMouseUp, canvas.convert(CGPoint(x: 700, y: 400), to: nil), in: window))
    }

    /// A page of 14,000 pixels, joined from pieces.
    private static func stitch() async {
        let width = 1600, height = 1600, step = 500
        guard let page = screenshot(NSSize(width: 800, height: 7_000)).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        // Read once: a new picture only counts when somebody looks at it.
        _ = ImageEncoder.scaled(page, width: 16, height: 140)
        await wait(0.5)
        let before = memory(), peak = Peak()
        var stitcher: ScrollStitcher? = ScrollStitcher(width: width, height: height), times: [Double] = [], y = 0
        while y + height <= page.height {
            autoreleasepool {
                let frame = ImageEncoder.scaled(page.cropping(to: CGRect(x: 0, y: y, width: width, height: height))!, width: width, height: height, alpha: false)
                let started = CACurrentMediaTime()
                _ = stitcher?.add(frame)
                _ = stitcher?.composePreview(maxWidth: 240, maxHeight: 1200)
                times.append((CACurrentMediaTime() - started) * 1000)
            }
            await wait(0.01)
            y += step
        }
        let started = CACurrentMediaTime()
        let whole = stitcher?.finish()
        say("a scrolling picture", "joining it at the end", (CACurrentMediaTime() - started) * 1000, "ms")
        stitcher = nil
        say("a scrolling picture", "each piece", times.sorted()[times.count / 2], "ms")
        say("a scrolling picture", "highest memory", peak.stop() - before, "MB")
        say("a scrolling picture", "the picture itself", Double((whole?.bytesPerRow ?? 0) * (whole?.height ?? 0)) / 1_048_576, "MB")
    }
}

/// The canvas of the editor alone, without its window: so the numbers are its own.
extension SpeedTests {
    static func canvas() async {
        await canvas("canvas", screenshot())
        await canvas("canvas, a long picture", screenshot(NSSize(width: 1000, height: 12_000)))
        await wait(0.5)
        // A window that was cut out, on a background.
        let page = screenshot(NSSize(width: 1200, height: 800))
        await canvas("canvas, see-through", SamplePicture.draw(NSSize(width: 1280, height: 880)) { context in
            context.addPath(CGPath(roundedRect: CGRect(x: 40, y: 40, width: 1200, height: 800), cornerWidth: 20, cornerHeight: 20, transform: nil))
            context.clip()
            page.draw(in: CGRect(x: 40, y: 40, width: 1200, height: 800))
        })
    }

    private static func canvas(_ name: String, _ image: NSImage) async {
        let size = image.size
        await wait(0.5)
        let before = memory(), peak = Peak(), started = threadTime()
        var canvas: EditorCanvasView! = EditorCanvasView(image: image)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1285, height: 835), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = Design.hex(0x17181B)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: CanvasHost(canvasView: canvas).ignoresSafeArea())
        window.orderFront(nil)
        window.displayIfNeeded()
        CATransaction.flush()
        say(name, "main thread until it is there", (threadTime() - started) * 1000, "ms")
        await wait(1)
        say(name, "memory when open", memory() - before, "MB")
        var scroll: NSScrollView! = canvas.enclosingScrollView
        // In the part that is seen first, or in the middle of a long page.
        let seen = scroll.contentView.documentVisibleRect.intersection(CGRect(x: 0, y: 0, width: size.width + 400, height: size.height + 400))
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: size.width * x, y: min(max(seen.midY - 200, 0), size.height) + (min(size.height, 900) - 50) * (y - 0.5))
        }
        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            let event = event(type, canvas.convert(point, to: nil), in: window)
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseUp: canvas.mouseUp(with: event)
            default: canvas.mouseDragged(with: event)
            }
        }
        func drag(_ what: String, from: CGPoint, to: CGPoint, count: Int = 90) async {
            send(.leftMouseDown, from)
            await frames("\(name): \(what)", count, in: window) { index in
                let t = CGFloat(index + 1) / CGFloat(count)
                send(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t + 20 * sin(t * 12)))
            }
            send(.leftMouseUp, to)
        }
        canvas.mode = .tool(.arrow)
        await drag("an arrow", from: at(0.1, 0.1), to: at(0.9, 0.9))
        canvas.mode = .tool(.blur)
        await drag("a cover", from: at(0.2, 0.2), to: at(0.7, 0.7))
        canvas.currentCoverColor = .black
        await drag("a black cover", from: at(0.3, 0.1), to: at(0.9, 0.4))
        canvas.mode = .tool(.highlight)
        await drag("a highlight", from: at(0.1, 0.6), to: at(0.6, 0.95))
        canvas.mode = .select
        await drag("moving a cover", from: at(0.25, 0.65), to: at(0.5, 0.75))
        canvas.deselectAll()
        for index in 0..<60 {
            canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(origin: at(0.1 + 0.08 * CGFloat(index % 10), 0.1 + 0.12 * CGFloat(index / 10)), size: CGSize(width: 90, height: 60)), color: .systemRed, strokeWidth: 4))
        }
        canvas.mode = .tool(.arrow)
        await drag("an arrow over 60 marks", from: at(0.1, 0.1), to: at(0.9, 0.9))
        let fit = scroll.magnification
        await frames("\(name): zooming", 90, in: window) { index in
            scroll.setMagnification(fit * (1 + 1.5 * CGFloat(index) / 90), centeredAt: canvas.convert(at(0.5, 0.5), to: canvas))
        }
        await frames("\(name): moving around", 90, in: window) { index in
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX + 4, y: scroll.contentView.bounds.minY + (index < 45 ? 3 : -3)))
        }
        scroll.magnification = fit
        canvas.mode = .crop
        canvas.setCropSelection(CGRect(origin: at(0.1, 0.1), size: CGSize(width: size.width * 0.5, height: 300)))
        await drag("the crop box", from: at(0.3, 0.3), to: at(0.6, 0.5))
        canvas.cancelCrop()
        canvas.mode = .select
        say(name, "highest memory", peak.stop() - before, "MB")
        await wait(1.5)
        say(name, "memory with all of it", memory() - before, "MB")
        window.orderOut(nil)
        window.contentView = nil
        (canvas, scroll) = (nil, nil)
        await wait(1.5)
        say(name, "memory it leaves", memory() - before, "MB")
    }
}

/// Choosing on the real screen, as the shortcut does it. Nothing of it is
/// saved.
extension SpeedTests {
    /// The way macOS gives it: the overlay shows it without a copy. A made-up
    /// picture would be copied twice, and that is not what is measured.
    static func realStill() async -> CGImage? {
        let frozen = FrozenScreens(hidesDesktopFiles: false)
        for _ in 0..<50 where frozen.stills.isEmpty { await wait(0.02) }
        return frozen.stills[NSScreen.main!.displayID] ?? screenshot().cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    static func choose() async {
        let service = CaptureService(), scene = "a real choice"
        await wait(0.5)
        let before = memory()
        for name in ["the first time", "again"] {
            let peak = Peak(), stalls = Stalls(), used = processorTime(), started = threadTime()
            var choice: CaptureChoice?
            service.selectPicture(freezes: true) { choice = $0 }
            say(scene, "main thread until it is there, \(name)", (threadTime() - started) * 1000, "ms")
            CaptureModePicker.show(selected: .photo, onSelect: { _ in }, onDrag: { _, _, _ in })
            CATransaction.flush()
            say(scene, "main thread until the bar is there, \(name)", (threadTime() - started) * 1000, "ms")
            await wait(0.6)
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView is SelectionOverlayView }), let view = window.contentView as? SelectionOverlayView else { return }
            func play(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) { window.sendEvent(event(type, NSPoint(x: x, y: y), in: window)) }
            for index in 0..<60 { play(.mouseMoved, 60 + 20 * CGFloat(index), 200 + 9 * CGFloat(index)); await wait(0.008) }
            view.clickableWindows = []
            play(.leftMouseDown, 100, 100)
            for index in 0..<60 { play(.leftMouseDragged, 110 + 20 * CGFloat(index), 110 + 9 * CGFloat(index)); await wait(0.008) }
            say(scene, "memory it adds, \(name)", peak.stop() - before, "MB")
            let released = CACurrentMediaTime()
            play(.leftMouseUp, 1290, 641)
            CaptureModePicker.hide()
            guard choice != nil else { return }
            let capturing = Peak(), whole = CaptureChoice(target: .screen(NSScreen.main!.displayID), still: choice?.still)
            var picture = await service.capture(whole)
            say(scene, "from the choice to a picture of the whole screen, \(name)", (CACurrentMediaTime() - released) * 1000, "ms")
            choice = nil
            say(scene, "highest memory while it is made, \(name)", capturing.stop() - before, "MB")
            guard picture != nil else { return }
            picture = nil
            await wait(1)
            stalls.stop()
            say(scene, "longest stall, \(name)", stalls.longest * 1000, "ms")
            say(scene, "processor in all, \(name)", (processorTime() - used) * 1000, "ms")
            say(scene, "memory it leaves after a second, \(name)", memory() - before, "MB")
        }
    }

    /// The color picker, while the pointer rests and while it moves.
    static func color() async {
        let scene = "the color picker"
        await wait(0.5)
        let before = memory(), peak = Peak(), stalls = Stalls()
        ColorPickerOverlay.testPointer = NSPoint(x: 400, y: 400)
        ColorPickerOverlay.start()
        await wait(1.5)
        stalls.stop()
        say(scene, "longest stall", stalls.longest * 1000, "ms")
        let used = processorTime()
        await wait(3)
        say(scene, "processor in a second, at rest", (processorTime() - used) * 1000 / 3, "ms")
        let moving = processorTime()
        for index in 0..<240 {
            ColorPickerOverlay.testPointer = NSPoint(x: 400 + index * 3, y: 400 + index)
            await wait(1 / 120)
        }
        say(scene, "processor in a second, moving", (processorTime() - moving) * 1000 / 2, "ms")
        ColorPickerOverlay.testPointer = nil
        say(scene, "memory when open", memory() - before, "MB")
        say(scene, "highest memory", peak.stop() - before, "MB")
        // As with Escape.
        for window in NSApp.windows where window.isVisible {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53
            ).map { window.contentView?.keyDown(with: $0) }
        }
        await wait(1)
        say(scene, "memory it leaves", memory() - before, "MB")
        if ColorPickerOverlay.isActive { print("speed: the color picker is still open") }
    }
}

// MARK: - After a picture is taken

extension SpeedTests {
    /// Processor time of the main thread for one thing that it does.
    private static func own(_ work: () -> Void) -> Double {
        let started = threadTime()
        autoreleasepool {
            work()
            CATransaction.flush()
        }
        return (threadTime() - started) * 1000
    }

    /// The menu as people use it: opened, moved through, closed, and opened
    /// again. The panel stays in memory between two looks, as in real life.
    static func recents(_ state: AppState) async {
        let folder = TestRun.folder.appendingPathComponent("recents"), image = screenshot()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = ImageEncoder.losslessPNG(for: source, pointSize: image.size) else { return }
        state.historyService.galleryItems((0..<60).map { index -> HistoryItem in
            let url = folder.appendingPathComponent("\(index).png")
            try? data.write(to: url)
            return HistoryItem(id: "\(index).png", url: url, date: Date())
        })
        await wait(1)
        let before = memory(), peak = Peak()
        var hosting: NSHostingView<AnyView>!, window: NSWindow!
        say("Recents", "opening it, main thread", own {
            hosting = NSHostingView(rootView: AnyView(MenuBarView().environmentObject(state).background(.regularMaterial)))
            window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderFrontRegardless()
            window.displayIfNeeded()
        }, "ms")
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        // At the second one some were only scrolled past before.
        for look in ["first look", "second look", "third look"] {
            let stalls = Stalls()
            await wait(1)
            stalls.stop()
            say("Recents, \(look)", "longest stall once it is open", stalls.longest * 1000, "ms")
            say("Recents, \(look)", "memory when open", memory() - before, "MB")
            guard let scroll = find(hosting) else { return }
            await frames("Recents, \(look)", 180, in: window) { index in
                scroll.contentView.scroll(to: NSPoint(x: CGFloat(index) * 30, y: 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            await wait(0.5)
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            window.orderOut(nil)
            await wait(4)
            say("Recents, \(look)", "memory after it closed", memory() - before, "MB")
            say("Recents, \(look)", "small pictures it keeps", Double(state.historyService.items.filter { $0.thumbnail != nil }.count), "")
            if look == "first look" {
                say("Recents", "opening it again, main thread", own { window.orderFrontRegardless(); window.displayIfNeeded() }, "ms")
            }
        }
        say("Recents", "highest memory", peak.stop() - before, "MB")
        await stay()
        window.contentView = nil
        state.historyService.galleryItems([])
        try? FileManager.default.removeItem(at: folder)
    }

    /// One screenshot after another, each with the settings of a new person.
    static func card(_ state: AppState) async {
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        let image = screenshot(), own = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!, points = image.size
        // Read once before the start, and kept until the end: this one does
        // not count.
        _ = ImageEncoder.copy(own)
        await wait(1)
        let before = memory()
        for round in 1...4 {
            var picture: Capture? = autoreleasepool {
                Capture(image: NSImage(cgImage: ImageEncoder.copy(own), size: points), source: "Lake")
            }
            // The app was busy with the choice until now, not cold.
            await wait(0.3)
            let peak = Peak(), stalls = Stalls(), started = CACurrentMediaTime(), used = processorTime(), wall = threadTime()
            autoreleasepool {
                state.handleCapture(picture!)
                picture = nil
                CATransaction.flush()
            }
            say("screenshot \(round)", "main thread until the card is there", (threadTime() - wall) * 1000, "ms")
            while !isThere(state.historyService.items.first) { await wait(0.002) }
            say("screenshot \(round)", "until it is on the disk", (CACurrentMediaTime() - started) * 1000, "ms")
            await RunningWrites.finish()
            await wait(0.6)
            stalls.stop()
            say("screenshot \(round)", "main thread, longest at a time", stalls.longest * 1000, "ms")
            say("screenshot \(round)", "processor in all", (processorTime() - used) * 1000, "ms")
            say("screenshot \(round)", "highest memory", peak.stop() - before, "MB")
            say("screenshot \(round)", "memory with the card", memory() - before, "MB")
        }
        CaptureCard.close()
        await wait(4)
        withExtendedLifetime(image) { say("screenshots", "memory it leaves", memory() - before, "MB") }
        await stay()
        CaptureCard.testPointer = nil
    }

    /// A screenshot kept on top while somebody works in another app.
    static func kept(_ state: AppState) async {
        let image = screenshot()
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        guard let item = state.historyService.record(Capture(image: image, source: "Lake")) else { return }
        await RunningWrites.finish()
        await wait(1)
        let before = memory(), peak = Peak(), stalls = Stalls()
        state.keepOnTop(item)
        await wait(1.5)
        stalls.stop()
        say("a picture on top", "main thread, longest at a time", stalls.longest * 1000, "ms")
        say("a picture on top", "highest memory", peak.stop() - before, "MB")
        say("a picture on top", "memory while it is there", memory() - before, "MB")
        await stay()
        PinnedPicture.close(item.id)
        await wait(2)
        withExtendedLifetime(image) { say("a picture on top", "memory it leaves", memory() - before, "MB") }
        CaptureCard.testPointer = nil
    }

    private static func isThere(_ item: HistoryItem?) -> Bool { item.map { FileManager.default.fileExists(atPath: $0.url.path) } ?? true }

    /// Time to look inside with heap and vmmap.
    private static func stay() async {
        if ProcessInfo.processInfo.environment["CAPTURA_STAYS"] != nil { await wait(60) }
    }
}

private extension ImageEncoder {
    /// A picture of its own, like every capture.
    static func copy(_ image: CGImage) -> CGImage { scaled(image, width: image.width, height: image.height, alpha: false) }
}

// MARK: - Recordings

extension SpeedTests {
    /// The longest time in which the main thread could not do anything else, such
    /// as follow the pointer. `work` is its own time: what other programs take
    /// meanwhile does not count.
    @MainActor
    final class Freeze {
        private var beat: Timer?, since = CACurrentMediaTime(), used = SpeedTests.threadTime()
        private(set) var longest = 0.0, work = 0.0
        init() {
            let beat = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
            RunLoop.main.add(beat, forMode: .common)
            self.beat = beat
        }
        private func look() {
            let now = CACurrentMediaTime(), time = SpeedTests.threadTime()
            longest = max(longest, (now - since) * 1000)
            work = max(work, (time - used) * 1000)
            (since, used) = (now, time)
        }
        func stop() { look(); beat?.invalidate() }
    }

    /// Processor and graphics chip while something goes on for some seconds.
    private static func spend(_ scene: String, _ seconds: Double, above before: Double, _ step: ((Int) -> Void)? = nil) async {
        let peak = Peak(), used = processorTime(), drawn = graphicsTime(), main = threadTime(), started = CACurrentMediaTime()
        var index = 0
        while CACurrentMediaTime() - started < seconds {
            step?(index)
            index += 1
            await wait(step == nil ? 0.25 : 0.05)
        }
        let length = CACurrentMediaTime() - started, now = graphicsTime()
        say(scene, "main thread for one second", (threadTime() - main) * 1000 / length, "ms")
        say(scene, "processor for one second", (processorTime() - used) * 1000 / length, "ms")
        say(scene, "graphics chip for one second", (now.own - drawn.own) * 1000 / length, "ms")
        say(scene, "graphics chip, all windows", (now.windows - drawn.windows) * 1000 / length, "ms")
        say(scene, "highest memory", peak.stop() - before, "MB")
    }

    /// Pictures stored in a film.
    private static func pictures(in file: URL) async -> Int {
        guard let cursor = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first?.makeSampleCursorAtFirstSampleInDecodeOrder() else { return 0 }
        var count = 1
        while cursor.stepInDecodeOrder(byCount: 1) == 1 { count += 1 }
        return count
    }

    /// A window as large as the screen, filmed at 60 pictures a second. It is
    /// behind the desktop picture, so macOS leaves some of them out: `recorder`
    /// tells whether one is lost.
    private static func record(_ state: AppState) async {
        let preferences = state.preferences, stage = RecordingTests.stage(NSScreen.main!.frame.size)
        // macOS looks at a hidden window more often when the window itself changes.
        nonisolated(unsafe) let window = stage.window
        let shake = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated { window.alphaValue = window.alphaValue == 1 ? 0.996 : 1 } }
        RunLoop.main.add(shake, forMode: .common)
        preferences.recordCountdown = false
        preferences.recordFPS = 60
        preferences.saveDirectory = TestRun.folder.appendingPathComponent("speed-recordings", isDirectory: true)
        await wait(2)
        await spend("record: the filmed window alone", 3, above: memory())
        // The usual one, and one that is filmed sharper for the zoom.
        for (scene, zooms) in [("record", false), ("record for the zoom", true)] {
            let before = memory(), peak = Peak(), freeze = Freeze()
            preferences.recordZoom = zooms
            var saved: (file: URL, zoom: String?)?
            RecordingController.begin(target: .window(CGWindowID(window.windowNumber)), preferences: preferences) { url, zoom, _ in saved = (url, zoom) }
            RecordingController.testRecord()
            for _ in 0..<200 where !RecordingController.isRecording { await wait(0.05) }
            await wait(1.5)
            freeze.stop()
            say(scene, "main thread at a time, at the start", freeze.work, "ms")
            await spend(scene, 6, above: before)
            say(scene, "memory it adds", peak.stop() - before, "MB")
            RecordingController.shortcutPressed()
            for _ in 0..<600 where RecordingController.active != nil { await wait(0.05) }
            guard let saved else { print("speed: \(scene) | not saved"); continue }
            if let zoom = saved.zoom { await ZoomStore.shared.finish(zoom) }
            await wait(2)
            say(scene, "memory it leaves", memory() - before, "MB")
            let length = (try? await AVURLAsset(url: saved.file).load(.duration).seconds) ?? 1
            say(scene, "pictures a second", Double(await pictures(in: saved.file)) / length, "")
            try? FileManager.default.removeItem(at: saved.file)
        }
        shake.invalidate()
        stage.timer.invalidate()
        window.close()
        // The bar with a voice that goes up and down, as the recorder tells it.
        let region = SelectedRegion(localRect: NSRect(x: 330, y: 360, width: 700, height: 420), on: NSScreen.main!)
        preferences.recordZoom = false
        preferences.recordMicrophone = true
        await wait(1)
        let before = memory()
        RecordingController.begin(target: .region(region), preferences: preferences) { _, _, _ in }
        RecordingController.galleryRunning()
        RecordingController.testLevel(0)
        await wait(1)
        await spend("the bar, quiet", 4, above: before) { _ in RecordingController.testLevel(0) }
        await spend("the bar with a voice", 4, above: before) { RecordingController.testLevel(0.5 + 0.45 * sin(Double($0) * 1.3)) }
        RecordingController.testClose()
        preferences.recordMicrophone = false
    }

    /// Exactly 60 made-up pictures a second, as macOS hands them over.
    private static func recorder() async {
        let screen = NSScreen.main!, points = screen.frame.size
        for (scene, quality) in [("the recorder", RecordingQuality.balanced), ("the recorder for the zoom", .high)] {
            let size = quality.pixelSize(points: points, scale: screen.backingScaleFactor), width = Int(size.width), height = Int(size.height)
            guard let page = screenshot().cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            nonisolated(unsafe) let ring = (0..<8).compactMap { index -> CVPixelBuffer? in
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                guard let buffer else { return nil }
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )
                context?.draw(page, in: CGRect(origin: .zero, size: size))
                context?.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1))
                context?.fill(CGRect(x: 100 + index * 90, y: 300, width: 400, height: 300))
                return buffer
            }
            var settings = RecordingSettings()
            (settings.quality, settings.fps) = (quality, 60)
            let recorder = ScreenRecorder(rawURL: TestRun.folder.appendingPathComponent("recorder.mov"), settings: settings)
            defer { withExtendedLifetime(ring) {} }
            await wait(1)
            let before = memory(), peak = Peak(), used = processorTime(), drawn = graphicsTime().own, count = 480
            do { try recorder.testStart(size: size) } catch { return print("speed: no recorder, \(error)") }
            // Not on the main thread, and always at the same distance.
            await Task.detached(priority: .userInitiated) {
                let started = CACurrentMediaTime()
                for index in 0..<count {
                    recorder.testFrame(ring[index % ring.count])
                    let rest = started + Double(index + 1) / 60 - CACurrentMediaTime()
                    if rest > 0 { usleep(UInt32(rest * 1_000_000)) }
                }
            }.value
            say(scene, "processor for one second", (processorTime() - used) * 1000 / 8, "ms")
            say(scene, "graphics chip for one second", (graphicsTime().own - drawn) * 1000 / 8, "ms")
            say(scene, "memory it adds", peak.stop() - before, "MB")
            _ = try? await recorder.stop()
            // The last one is written twice, for the length.
            say(scene, "pictures lost of 480", Double(max(0, count + 1 - (await pictures(in: recorder.rawURL)))), "")
            await wait(2)
            say(scene, "memory it leaves", memory() - before, "MB")
            try? FileManager.default.removeItem(at: recorder.rawURL)
        }
    }

    /// Something new in every picture, 60 a second.
    static func film(_ url: URL, seconds: Int, _ points: NSSize = NSSize(width: 1280, height: 800)) async throws {
        try? FileManager.default.removeItem(at: url)
        let page = screenshot(points).cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4), size = CGSize(width: page.width, height: page.height)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: page.width, AVVideoHeightKey: page.height, AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: ScreenRecorder.compression(size: size, quality: .balanced, fps: 60),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: page.width, kCVPixelBufferHeightKey as String: page.height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<seconds * 60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                guard let buffer else { throw RecordingError.noFrames }
                CVPixelBufferLockBaseAddress(buffer, [])
                let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer), width: page.width, height: page.height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )
                context?.draw(page, in: CGRect(origin: .zero, size: size))
                context?.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1))
                context?.fill(CGRect(x: frame * 7 % (page.width - 200), y: 300 + frame % 600, width: 200, height: 120))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 60))
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    private static func recordingWindow(_ file: URL) -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.delegate is RecordingWindowController && $0.title == file.deletingPathExtension().lastPathComponent }
    }

    /// Milliseconds until the first picture is there.
    private static func openPlayer(_ file: URL, zoom: String? = nil, _ state: AppState) async -> Double {
        let started = CACurrentMediaTime()
        state.openRecording(file, zoom: zoom, takesKeyboard: false)
        for _ in 0..<4_000 {
            if let film = RecordingWindowController.testEditor(file)?.canvas.film ?? nil, film.window?.isVisible == true, film.isReady { break }
            await wait(0.002)
        }
        return (CACurrentMediaTime() - started) * 1000
    }

    /// Counts the pictures that really come out of a player.
    private final class Shown {
        private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        private weak var item: AVPlayerItem?
        private(set) var times: [Double] = []
        init(_ item: AVPlayerItem?) { self.item = item; item?.add(output) }
        /// The moment of the newest picture.
        func look() -> Double? {
            guard let item else { return times.last }
            let now = item.currentTime()
            var shown = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: now), output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &shown) != nil, shown.isNumeric { times.append(shown.seconds) }
            return times.last
        }
        func stop() { item?.remove(output) }
    }

    private static func player(_ state: AppState) async {
        let file = TestRun.folder.appendingPathComponent("Page 2026-12-24 at 10.00.00.mp4")
        do { try await film(file, seconds: 20) } catch { return print("speed: no film, \(error)") }
        await wait(2)
        let before = memory(), peak = Peak()
        say("the player", "memory before", before, "MB")
        var freezes: [Freeze] = [], times: [Double] = []
        if ProcessInfo.processInfo.environment["CAPTURA_STAYS"] != nil { await wait(3) }
        for round in 0..<10 {
            let freeze = Freeze()
            times.append(await openPlayer(file, state))
            await wait(0.7)
            freeze.stop()
            freezes.append(freeze)
            if round == 0 {
                say("the player", "memory when open", memory() - before, "MB")
                RecordingWindowController.testEditor(file)?.playOrStop()
                await wait(0.5)
                await spend("the player: playing", 4, above: before)
                RecordingWindowController.testEditor(file)?.stop()
                await wait(0.5)
            }
            recordingWindow(file)?.close()
            await wait(0.5)
            if round == 0 {
                await wait(2.5)
                say("the player", "memory it leaves, once", memory() - before, "MB")
            }
        }
        let works = freezes.map(\.work), stalls = freezes.map(\.longest)
        say("the player", "until its picture is there, first", times[0], "ms")
        say("the player", "until its picture is there, usual", times.sorted()[5], "ms")
        say("the player", "main thread at a time, first", works[0], "ms")
        say("the player", "main thread at a time, usual", works.sorted()[5], "ms")
        say("the player", "longest freeze, first", stalls[0], "ms")
        say("the player", "longest freeze, usual", stalls.sorted()[5], "ms")
        say("the player", "longest freeze, best of ten", stalls.min() ?? 0, "ms")
        say("the player", "highest memory", peak.stop() - before, "MB")
        await wait(2.5)
        say("the player", "memory after ten times", memory() - before, "MB")
        await wait(8)
        say("the player", "and some seconds later", memory() - before, "MB")
        try? FileManager.default.removeItem(at: file)
    }

    /// A film with two clicks, and what is known about it.
    private static func clickedFilm(_ name: String, seconds: Int) async -> (file: URL, id: String, entry: ZoomStore.Entry)? {
        let file = TestRun.folder.appendingPathComponent("\(name).mp4"), store = ZoomStore.shared
        let clicks = [(2.0, 0.3, 0.3), (6.0, 0.7, 0.6)].map { RecordingActivity.Item(start: $0.0, end: $0.0, box: CGRect(x: $0.1, y: $0.2, width: 0, height: 0)) }
        guard (try? await film(file, seconds: seconds)) != nil,
              let id = await store.add(file, activity: RecordingActivity(items: clicks, points: CGSize(width: 1280, height: 800)), size: CGSize(width: 2560, height: 1600), quality: .balanced),
              let entry = store.entry(id) else { print("speed: no film"); return nil }
        await wait(1)
        return (file, id, entry)
    }

    /// The finished film alone, without a window.
    private static func videoFile() async {
        let seconds = 12
        guard let (file, id, entry) = await clickedFilm("Page 2026-12-24 at 11.00.00", seconds: seconds) else { return }
        func marks(_ list: [Annotation]) -> [VideoEdits.Mark] { list.compactMap { AnnotationStore.encode($0).map { VideoEdits.Mark(mark: $0, time: nil) } } }
        let covered = marks([BlurAnnotation(bounds: CGRect(x: 200, y: 200, width: 300, height: 120)), ArrowAnnotation(start: CGPoint(x: 600, y: 200), end: CGPoint(x: 900, y: 500), color: .systemRed, strokeWidth: 6)])
        for (scene, look) in [("a film with the zoom", VideoLook(zooms: true)), ("a film with zoom and marks", VideoLook(zooms: true, edits: VideoEdits(marks: covered)))] {
            let made = TestRun.folder.appendingPathComponent("made.mp4"), before = memory(), peak = Peak(), used = processorTime(), drawn = graphicsTime().own
            guard let painter = ZoomPainter.shared, let plan = try? VideoPlan(entry, look) else { return print("speed: no plan") }
            var best = Double.infinity
            for _ in 0..<3 {
                try? FileManager.default.removeItem(at: made)
                let started = CACurrentMediaTime()
                do {
                    try await Task.detached { try await VideoTrimmer.zoom(AVURLAsset(url: file), .init(plan: plan, bitRate: 12_000_000, painter: painter), into: made) }.value
                } catch { return print("speed: no result, \(error)") }
                best = min(best, CACurrentMediaTime() - started)
            }
            say(scene, "making one second of it", best * 1000 / Double(seconds), "ms")
            say(scene, "processor for one second of it", (processorTime() - used) * 1000 / Double(seconds * 3), "ms")
            say(scene, "graphics chip for one second of it", (graphicsTime().own - drawn) * 1000 / Double(seconds * 3), "ms")
            say(scene, "highest memory", peak.stop() - before, "MB")
            say(scene, "pictures", Double(await pictures(in: made)), "")
            try? FileManager.default.removeItem(at: made)
            painter.rest()
            await wait(2)
            say(scene, "memory it leaves", memory() - before, "MB")
        }
        let before = memory(), peak = Peak(), used = processorTime(), started = CACurrentMediaTime()
        guard let made = try? await GIFExporter.export(AVURLAsset(url: file), named: "Page", in: TestRun.folder, progress: { _ in }) else { return print("speed: no GIF") }
        say("a GIF", "making one second of it", (CACurrentMediaTime() - started) * 1000 / Double(seconds), "ms")
        say("a GIF", "processor for one second of it", (processorTime() - used) * 1000 / Double(seconds), "ms")
        say("a GIF", "highest memory", peak.stop() - before, "MB")
        say("a GIF", "its size", Double((try? Data(contentsOf: made).count) ?? 0) / 1000, "KB")
        await wait(2)
        say("a GIF", "memory it leaves", memory() - before, "MB")
        try? FileManager.default.removeItem(at: made)
        ZoomStore.shared.forget(id)
        try? FileManager.default.removeItem(at: file)
    }

    private static func videoEdit(_ state: AppState) async {
        guard let (file, id, _) = await clickedFilm("Page 2026-12-24 at 12.00.00", seconds: 12) else { return }
        let store = ZoomStore.shared
        UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
        let before = memory(), peak = Peak()
        await useEditor(file, id, state, above: before)
        say("drawing on a video", "highest memory", peak.stop() - before, "MB")
        await store.finish(id)
        await wait(3)
        say("drawing on a video", "memory it leaves", memory() - before, "MB")
        if ProcessInfo.processInfo.environment["CAPTURA_STAYS"] != nil { await wait(60) }
        await wait(8)
        say("drawing on a video", "and some seconds later", memory() - before, "MB")
        store.forget(id)
        try? FileManager.default.removeItem(at: file)
    }

    /// Apart from the scene, so that nothing of it is held afterwards.
    private static func useEditor(_ file: URL, _ id: String, _ state: AppState, above before: Double) async {
        let store = ZoomStore.shared
        let freeze = Freeze()
        state.openRecording(file, zoom: id, takesKeyboard: false)
        guard let (editor, window) = await RecordingWindowController.testOpened(file) else { return print("speed: no editor") }
        await wait(1)
        freeze.stop()
        editor.setZoom(true)
        editor.stop()
        editor.go(to: 0)
        editor.playOrStop()
        await wait(0.5)
        await spend("drawing on a video: playing with the zoom", 4, above: before)
        editor.stop()
        editor.setZoom(false)
        await wait(0.8)
        say("drawing on a video", "main thread at a time, opening", freeze.work, "ms")
        say("drawing on a video", "memory when open", memory() - before, "MB")
        // The hand goes along the line in two seconds, there and back.
        func moment(_ index: Int) -> Double { let t = Double(index % 240) / 120; return 1 + 9 * (t < 1 ? t : 2 - t) }
        func moving(_ scene: String) async {
            await frames(scene, 240, in: window) { editor.go(to: moment($0)) }
            await wait(0.5)
            let shown = Shown(editor.player.currentItem)
            var late: [Double] = []
            editor.go(to: 1)
            await wait(0.6)
            let first = CACurrentMediaTime()
            for index in 0..<240 {
                editor.go(to: moment(index))
                await wait(max(0.001, first + Double(index + 1) / 120 - CACurrentMediaTime()))
                if let now = shown.look() { late.append(abs(editor.now - now)) }
            }
            let count = shown.times.count
            editor.go(to: 5.55)
            await wait(0.7)
            _ = shown.look()
            shown.stop()
            say(scene, "new pictures in two seconds", Double(count), "")
            // Eighteen seconds of the film in two seconds of the hand.
            say(scene, "behind the hand, usual", late.sorted()[late.count / 2] * 1000 / 9, "ms")
            say(scene, "behind the hand, worst of 20", late.sorted()[late.count * 19 / 20] * 1000 / 9, "ms")
            say(scene, "away from the wish at the end", abs((shown.times.last ?? -9) - editor.now) * 1000, "ms")
        }
        await moving("video: moving along the line")

        // A cover grows under the pointer.
        let canvas = editor.canvas
        editor.state.tool = .annotate(.blur)
        await wait(0.1)
        func place(_ x: Double, _ y: Double) -> NSPoint { canvas.convert(CGPoint(x: canvas.imageRect.minX + x * canvas.imageRect.width, y: canvas.imageRect.maxY - y * canvas.imageRect.height), to: nil) }
        canvas.mouseDown(with: event(.leftMouseDown, place(0.2, 0.2), in: window))
        await frames("video: a blur", 120, in: window) { canvas.mouseDragged(with: event(.leftMouseDragged, place(0.21 + 0.5 * Double($0) / 120, 0.21 + 0.4 * Double($0) / 120), in: window)) }
        canvas.mouseUp(with: event(.leftMouseUp, place(0.71, 0.61), in: window))
        await wait(0.5)
        await moving("video: along the line with a blur")
        editor.go(to: 1)
        await wait(0.3)
        editor.playOrStop()
        await wait(0.3)
        await spend("drawing on a video: playing", 3, above: before)
        editor.stop()
        window.close()
    }
}

// MARK: - Everything around the pictures

/// The start as it is on a real Mac, the windows without a picture, the text
/// reader, and a long page.
extension SpeedTests {
    static func quiet(_ state: AppState) async {
        if only.contains("make-recents") { makeRecents() }
        if wants("start") { await start(state) }
        if wants("windows") { await windows(state) }
        if wants("messages") { await messages() }
        if wants("read") { await read() }
        if wants("page") { await page() }
    }

    /// How often the app woke the processor, and how much of it from its sleep.
    nonisolated static func wakeups() -> (all: Double, fromSleep: Double) {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return (Double(info.ri_interrupt_wkups), Double(info.ri_pkg_idle_wkups))
    }

    private static func sayRest(_ scene: String, _ seconds: Double = 10) async {
        let used = processorTime(), woken = wakeups()
        await wait(seconds)
        let now = wakeups()
        say(scene, "processor in a second", (processorTime() - used) * 1000 / seconds, "ms")
        say(scene, "wakeups in a second", (now.all - woken.all) / seconds, "times")
        say(scene, "wakeups of a sleeping processor in a second", (now.fromSleep - woken.fromSleep) / seconds, "times")
    }

    /// `CAPTURA_STOPS=1`: waits here, so that heap, vmmap and leaks can look.
    private static func stop(_ name: String) async {
        guard ProcessInfo.processInfo.environment["CAPTURA_STOPS"] != nil else { return }
        print("stop: \(name) \(ProcessInfo.processInfo.processIdentifier)")
        fflush(stdout)
        for _ in 0..<600 where FileManager.default.fileExists(atPath: "/tmp/captura-goes-on") == false { await wait(0.1) }
        try? FileManager.default.removeItem(atPath: "/tmp/captura-goes-on")
    }

    // MARK: The start

    /// Sixty screenshots of the whole screen, some with marks and covers. Another
    /// process makes them, so that their memory is not counted here.
    private static func makeRecents() {
        guard let path = ProcessInfo.processInfo.environment["CAPTURA_RECENTS"] else { return }
        let folder = URL(fileURLWithPath: path).appendingPathComponent("Captura/History"), image = screenshot()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = ImageEncoder.losslessPNG(for: source, pointSize: image.size) else { return }
        for index in 0..<60 {
            let picture = folder.appendingPathComponent("Lake \(index).png")
            try? data.write(to: picture)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(-3_600 * index))], ofItemAtPath: picture.path)
            guard index % 4 == 1 else { continue }
            let marks = AnnotationStore.makeDocument(annotations: [
                BlurAnnotation(bounds: CGRect(x: 100, y: 100, width: 300, height: 80), blurRadius: 12, color: .black),
                RectangleAnnotation(bounds: CGRect(x: 500, y: 300, width: 200, height: 100), color: .systemRed, strokeWidth: 4),
            ], background: .none, padding: 0)
            try? JSONEncoder().encode(marks).write(to: folder.appendingPathComponent("Lake \(index).captura"))
        }
    }

    private static func start(_ state: AppState) async {
        let folder = TestRun.folder.appendingPathComponent("start"), maker = Process()
        maker.executableURL = Bundle.main.executableURL
        maker.arguments = ["--test-speed", "make-recents"]
        maker.environment = ProcessInfo.processInfo.environment.merging(["CAPTURA_RECENTS": folder.path]) { $1 }
        try? maker.run()
        while maker.isRunning { await wait(0.1) }
        await wait(2)
        let before = memory(), peak = Peak(), stalls = Stalls(), used = processorTime()
        let history = HistoryService(folder: folder)
        while history.items.isEmpty { await wait(0.02) }
        await history.checkRecordings()
        await history.clean()
        _ = SystemShortcuts.conflicts(with: state.preferences.allHotkeys)
        stalls.stop()
        say("the start", "pictures found", Double(history.items.count), "pictures")
        say("the start", "processor", (processorTime() - used) * 1000, "ms")
        say("the start", "longest stall", stalls.longest * 1000, "ms")
        say("the start", "highest memory it adds", peak.stop() - before, "MB")
        await wait(3)
        say("the start", "memory after that", memory(), "MB")
        await sayRest("the start")
        await stop("start")

        // The menu once, the way macOS keeps it: closed, not thrown away.
        state.historyService.galleryItems(history.items)
        let highest = Peak()
        let hosting = NSHostingView(rootView: MenuBarView().environmentObject(state).background(.regularMaterial))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        await wait(4)
        say("the menu once", "highest memory", highest.stop(), "MB")
        window.orderOut(nil)
        await wait(5)
        say("the menu once", "memory after 5 seconds", memory(), "MB")
        await sayRest("the menu once")
        await wait(45)
        say("the menu once", "memory after a minute", memory(), "MB")
        await stop("menu")
        window.contentView = nil
        state.historyService.galleryItems([])
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Windows without a picture

    /// Opens, draws and closes it. The first time and once more.
    private static func openAndClose(_ scene: String, _ make: () -> NSWindow) async {
        for round in ["", ", again"] {
            await wait(0.5)
            let before = memory(), peak = Peak(), stalls = Stalls(), used = threadTime()
            var window: NSWindow? = make()
            window?.orderFrontRegardless()
            window?.displayIfNeeded()
            CATransaction.flush()
            say(scene + round, "main thread until it is there", (threadTime() - used) * 1000, "ms")
            await wait(2.5)
            stalls.stop()
            say(scene + round, "longest stall after that", stalls.longest * 1000, "ms")
            say(scene + round, "highest memory it adds", peak.stop() - before, "MB")
            // As in the app: the window is closed, and somebody still has it.
            window?.close()
            await wait(6)
            say(scene + round, "memory it leaves, still held", memory() - before, "MB")
            window = nil
            SpareMemory.giveBackSoon()
            await wait(3)
            say(scene + round, "memory it leaves", memory() - before, "MB")
            await stop(scene + round)
        }
    }

    private static func windows(_ state: AppState) async {
        await wait(2)
        let before = memory()
        for page in SettingsPage.allCases { await openAndClose("settings, \(page.title)") { PreferencesView.window(state, page: page) } }
        for step in 0..<3 {
            await openAndClose("welcome \(step + 1)") { OnboardingWindow.window(model: OnboardingModel(step: step), preferences: state.preferences) {} }
        }
        say("all windows", "memory they leave", memory() - before, "MB")
        await sayRest("all windows")
        await stop("windows")
    }

    private static func messages() async {
        await wait(1)
        let before = memory()
        for round in 1...4 {
            let used = threadTime(), stalls = Stalls()
            HUD.show(icon: "keyboard", "Message number \(round) of a few", duration: 0.5)
            CATransaction.flush()
            say("a message, \(round)", "main thread until it is there", (threadTime() - used) * 1000, "ms")
            await wait(1.5)
            stalls.stop()
            say("a message, \(round)", "longest stall after that", stalls.longest * 1000, "ms")
        }
        await wait(5)
        say("messages", "memory they leave", memory() - before, "MB")
        await sayRest("messages")
        await stop("messages")
    }

    // MARK: Reading text

    private static func read() async {
        let image = screenshot(NSSize(width: 1000, height: 700)), service = OCRService()
        // As on a Mac where Captura has read something before.
        service.reader.isBuilt = { true }
        // Read once: a new picture only counts when somebody looks at it.
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { _ = ImageEncoder.scaled($0, width: 20, height: 14) }
        await wait(1)
        let before = memory()
        for round in 1...3 {
            let peak = Peak(), stalls = Stalls(), started = CACurrentMediaTime(), used = processorTime()
            let found = try? await service.find(in: image)
            stalls.stop()
            if case .text(let text) = found { say("reading \(round)", "letters found", Double(text.count), "letters") }
            say("reading \(round)", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
            say("reading \(round)", "processor in Captura", (processorTime() - used) * 1000, "ms")
            say("reading \(round)", "longest stall", stalls.longest * 1000, "ms")
            say("reading \(round)", "highest memory it adds", peak.stop() - before, "MB")
            await wait(5)
            say("reading \(round)", "memory it leaves", memory() - before, "MB")
        }
        await sayRest("reading")
        await stop("read")
    }

    // MARK: A long page

    /// Rows of a page that is never in memory as a whole: text, and now and then a
    /// photo with grain, which does not get small when it is packed.
    private static func frame(at top: Int, width: Int, height: Int, grain: CGImage) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for row in (top / 60)...((top + height) / 60) {
            let y = CGFloat(top + height - row * 60 - 60)
            if row % 40 >= 32 {
                context.draw(grain.cropping(to: CGRect(x: 0, y: (row % 40 - 32) * 60, width: 900, height: 60))!, in: CGRect(x: 100, y: y, width: 900, height: 60))
            } else {
                let words = (0..<(4 + row * 7 % 9)).map { ["harbour", "lantern", "morning", "quiet", "window", "paper", "seven"][(row * 31 + $0 * 17) % 7] }
                ("\(row)  " + words.joined(separator: " ") as NSString).draw(at: NSPoint(x: 100, y: y + 14), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    /// 30,000 pixels, as long as a picture can be, a step at a time.
    private static func page() async {
        let width = 1600, height = 1400, step = 460
        var seed: UInt64 = 7
        let noise = Data((0..<(900 * 480 * 4)).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: 90 + (seed >> 60) * 6) })
        let grain = CGImage(
            width: 900, height: 480, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 3600, space: ImageEncoder.sRGB,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: noise as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        _ = autoreleasepool { frame(at: 0, width: width, height: height, grain: grain) }
        await wait(1)
        let before = memory(), peak = Peak()
        var stitcher: ScrollStitcher? = ScrollStitcher(width: width, height: height), y = 0, joins: [Double] = [], previews: [Double] = [], all: [Double] = []
        while stitcher?.isFull == false {
            autoreleasepool {
                let next = frame(at: y, width: width, height: height, grain: grain)
                var used = threadTime()
                let started = processorTime()
                _ = stitcher?.add(next)
                joins.append((threadTime() - used) * 1000)
                used = threadTime()
                _ = stitcher?.composePreview(maxWidth: 340, maxHeight: 1400)
                previews.append((threadTime() - used) * 1000)
                all.append((processorTime() - started) * 1000)
            }
            await wait(0.01)
            y += step
        }
        say("a long page", "matching and joining a piece, usual", joins.sorted()[joins.count / 2], "ms")
        say("a long page", "the preview, usual", previews.sorted()[previews.count / 2], "ms")
        say("a long page", "the preview, at the end", previews.suffix(5).sorted()[2], "ms")
        say("a long page", "processor for a piece", all.sorted()[all.count / 2], "ms")
        say("a long page", "memory while it grows", memory() - before, "MB")
        say("a long page", "highest memory while it grows", peak.stop() - before, "MB")
        await stop("page")
        let end = Peak(), used = threadTime()
        var whole = stitcher?.finish().map(ImageEncoder.normalized)
        say("a long page", "joining it at the end", (threadTime() - used) * 1000, "ms")
        stitcher = nil
        say("a long page", "rows", Double(whole?.height ?? 0), "rows")
        say("a long page", "highest memory at the end", end.stop() - before, "MB")
        await wait(1)
        withExtendedLifetime(whole) { say("a long page", "memory with the picture", memory() - before, "MB") }
        whole = nil
        await wait(1)
        say("a long page", "memory it leaves", memory() - before, "MB")
    }
}

// MARK: - The editor window

extension SpeedTests {
    /// Like `Stalls`, but it counts the time that the main thread worked and
    /// not the time that passed: other programs do not change that.
    final class Work {
        private var observer: CFRunLoopObserver?
        private var woke = SpeedTests.threadTime()
        private(set) var pieces: [Double] = []
        init() {
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max) { [weak self] _, activity in
                guard let self else { return }
                let now = SpeedTests.threadTime()
                if activity == .afterWaiting { woke = now }
                if activity == .beforeWaiting { pieces.append((now - woke) * 1000); woke = now }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        func stop() -> [Double] {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            return pieces.sorted(by: >)
        }
    }

    /// What is still there of a window that was closed.
    private final class Left {
        weak var window: NSWindow?
        weak var canvas: EditorCanvasView?
        /// How long the main thread worked until the window was there.
        var work = 0.0
    }

    /// Every capture is a picture of its own, and goes with its window: one that
    /// the test holds would count as memory that the editor leaves.
    private static func ownPicture() -> NSImage {
        autoreleasepool {
            let source = screenshot(), whole = source.cgImage(forProposedRect: nil, context: nil, hints: nil)!
            return NSImage(cgImage: ImageEncoder.scaled(whole, width: whole.width, height: whole.height, alpha: false), size: source.size)
        }
    }

    private static func openNow(_ image: NSImage, _ state: AppState) -> EditorWindowController {
        autoreleasepool {
            let editor = EditorWindowController(image: image, ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false)
            editor.showWindow(nil)
            editor.window?.displayIfNeeded()
            CATransaction.flush()
            return editor
        }
    }

    /// The same picture as Recents has it, in a file that nobody read yet.
    private static func filePicture() -> NSImage {
        let url = TestRun.folder.appendingPathComponent("\(UUID().uuidString).png")
        autoreleasepool {
            let own = ownPicture()
            try? ImageEncoder.losslessPNG(for: own.cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: own.size)?.write(to: url)
        }
        return NSImage(contentsOf: url)!
    }

    @discardableResult
    private static func openAndClose(
        _ name: String?, _ state: AppState, stays: Double, over before: Double, isUsed: Bool = false, isFile: Bool = false
    ) async -> Left {
        let left = Left()
        var image: NSImage? = isFile ? filePicture() : ownPicture()
        await wait(isFile ? 0.5 : 0.2)
        if isFile { image = await image?.unpacked() }
        let peak = Peak(), started = CACurrentMediaTime(), used = threadTime()
        var editor: EditorWindowController? = openNow(image!, state)
        let took = threadTime() - used, passed = CACurrentMediaTime() - started, after = Work()
        image = nil
        left.window = editor?.window
        left.canvas = editor?.testCanvas
        left.work = took * 1000
        await wait(stays)
        let pieces = after.stop(), open = memory()
        if isUsed, let editor {
            await drawQuietly(editor)
            editor.testState.tool = .annotate(.blur)
            editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 300, y: 200, width: 400, height: 200)))
            await wait(0.3)
            editor.testState.background = CaptureBackground.presets[3]
            await wait(0.5)
        }
        let highest = peak.stop(), closing = threadTime()
        autoreleasepool {
            editor?.window?.close()
            editor = nil
        }
        guard let name else { return left }
        say(name, "until it is there", passed * 1000, "ms")
        say(name, "until it is there, only work", took * 1000, "ms")
        say(name, "longest work after that", pieces.first ?? 0, "ms")
        say(name, "all work after that", pieces.reduce(0, +), "ms")
        say(name, "memory when open", open - before, "MB")
        say(name, "highest memory", highest - before, "MB")
        say(name, "closing it", (threadTime() - closing) * 1000, "ms")
        return left
    }

    /// Opening and closing the editor: the first time, then ten times, and at
    /// last once with some work in it.
    static func window(_ state: AppState) async {
        _ = ownPicture()
        await wait(2)
        let before = memory()
        var name = "window, the first time"
        await openAndClose(name, state, stays: 1.5, over: before)
        for (seconds, more) in [(1, 1.0), (3, 2), (9, 6)] {
            await wait(more)
            say(name, "memory \(seconds) s after closing", memory() - before, "MB")
        }
        var works = [await openAndClose("window, the second time", state, stays: 1.5, over: before).work]
        for _ in 0..<8 { await wait(0.5); works.append(await openAndClose(nil, state, stays: 0.5, over: before).work) }
        name = "window, ten times"
        say(name, "until it is there, the quickest", works.min() ?? 0, "ms")
        for (seconds, more) in [(1, 1.0), (5, 4)] {
            await wait(more)
            say(name, "memory \(seconds) s after closing", memory() - before, "MB")
        }
        await openAndClose("window, from Recents", state, stays: 1, over: before, isFile: true)
        await wait(1)
        name = "window, with some work"
        let left = await openAndClose(name, state, stays: 1, over: before, isUsed: true)
        for (seconds, more) in [(1, 1.0), (5, 4)] {
            await wait(more)
            say(name, "memory \(seconds) s after closing", memory() - before, "MB")
        }
        say(name, "windows and canvases still there", (left.window == nil ? 0 : 1) + (left.canvas == nil ? 0 : 1), "")
        if ProcessInfo.processInfo.environment["CAPTURA_STAYS"] != nil { await wait(60) }
    }
}
#endif
