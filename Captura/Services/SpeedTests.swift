#if DEBUG
import AppKit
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
        if wants("tall") { await tall(state) }
        if wants("menu") { await menu(state) }
        if wants("capture") { await capture(state) }
        if wants("stitch") { await stitch() }
        if wants("again") { await again(state) }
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
        let side = SamplePicture.page.size
        var row = 0, y = points.height
        while y > 0 {
            y -= side.height
            for x in stride(from: 0, to: points.width, by: side.width) { SamplePicture.page.draw(in: NSRect(x: x, y: y, width: side.width, height: side.height)) }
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
        FrozenScreens.testStill = screenshot().cgImage(forProposedRect: nil, context: nil, hints: nil)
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
        let before = memory(), peak = Peak(), stalls = Stalls(), started = CACurrentMediaTime()
        let hosting = NSHostingView(rootView: MenuBarView().environmentObject(state).background(.regularMaterial))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
        say("the menu", "until it is there", (CACurrentMediaTime() - started) * 1000, "ms")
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
        var image: NSImage? = screenshot()
        await wait(0.5)
        let before = memory()
        for (name, count) in [("a new screenshot", 1), ("ten screenshots", 10)] {
            let peak = Peak(), stalls = Stalls(), used = processorTime()
            var slowest = 0.0
            for _ in 0..<count {
                let started = CACurrentMediaTime()
                // Every capture is a picture of its own.
                autoreleasepool {
                    let own = image!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
                    let copy = ImageEncoder.scaled(own, width: own.width, height: own.height, alpha: false)
                    let ready = CACurrentMediaTime()
                    state.handleCapture(Capture(image: NSImage(cgImage: copy, size: image!.size), source: "Lake"))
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
        image = nil
        await wait(3)
        say("ten screenshots", "memory it leaves", memory() - before, "MB")
        CaptureCard.testPointer = nil
    }

    /// The same things over and over: does the memory come back?
    private static func again(_ state: AppState) async {
        CaptureCard.testPointer = NSPoint(x: 5, y: 5)
        let image = screenshot()
        FrozenScreens.testStill = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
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

    private static func drawQuietly(_ editor: EditorWindowController) async {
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
#endif
