#if DEBUG
import AppKit
import SwiftUI

/// An Apple Pencil as Sidecar sends it: a mouse that says how hard it presses.
/// Run with `--test-regressions pencil`.
@MainActor
enum PencilTests {
    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") { RegressionTests.check(name, passed, detail) }

    /// What a hand does on one canvas. The time goes on as fast as it says.
    struct Hand {
        let window: NSWindow
        let canvas: EditorCanvasView
        var time = ProcessInfo.processInfo.systemUptime

        func event(_ type: CGEventType, _ point: CGPoint, _ force: Double? = 0.33) -> NSEvent? {
            let place = window.convertPoint(toScreen: canvas.convert(point, to: nil)), height = NSScreen.screens.first?.frame.height ?? 0
            guard let made = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: place.x, y: height - place.y), mouseButton: .left) else { return nil }
            made.timestamp = CGEventTimestamp(time * 1_000_000_000)
            made.setIntegerValueField(.mouseEventClickState, value: 1)
            if let force {
                made.setIntegerValueField(.mouseEventSubtype, value: 1)
                made.setDoubleValueField(.mouseEventPressure, value: force)
                made.setDoubleValueField(.tabletEventPointPressure, value: force)
            }
            // Its window is the one below that place, and here none is on the screen.
            guard let event = NSEvent(cgEvent: made) else { return nil }
            return Placed(event, window.convertPoint(fromScreen: event.window == nil ? event.locationInWindow : place))
        }

        func down(_ point: CGPoint, _ force: Double? = 0.33) { event(.leftMouseDown, point, force).map(canvas.mouseDown) }
        func move(_ point: CGPoint, _ force: Double? = 0.33) { event(.leftMouseDragged, point, force).map(canvas.mouseDragged) }
        func up(_ point: CGPoint, _ force: Double? = 0) { event(.leftMouseUp, point, force).map(canvas.mouseUp) }
        func hover(_ point: CGPoint, _ force: Double? = 0) { event(.mouseMoved, point, force).map(canvas.mouseMoved) }

        /// One line. `later` is how long after the one before.
        mutating func draw(_ points: [CGPoint], _ force: (Int) -> Double = { _ in 0.33 }, later: TimeInterval = 5) {
            time += later
            down(points[0], force(0))
            for (index, point) in points.enumerated().dropFirst() { move(point, force(index)) }
            up(points.last!)
        }
    }

    /// The same event at a place in the window.
    private final class Placed: NSEvent {
        private let real: NSEvent, place: NSPoint
        init(_ real: NSEvent, _ place: NSPoint) {
            (self.real, self.place) = (real, place)
            super.init()
        }
        required init?(coder: NSCoder) { nil }
        override var type: NSEvent.EventType { real.type }
        override var subtype: NSEvent.EventSubtype { real.subtype }
        override var pressure: Float { real.pressure }
        override var timestamp: TimeInterval { real.timestamp }
        override var locationInWindow: NSPoint { place }
        override var clickCount: Int { real.clickCount }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
    }

    static func run(_ preferences: Preferences) async {
        preferences.toolStyles = [:]
        shapes()
        func open(_ document: URL? = nil) -> (EditorWindowController, Hand) {
            let picture = SamplePicture.draw(CGSize(width: 800, height: 500)) { _ in
                NSColor.white.setFill()
                NSRect(x: 0, y: 0, width: 800, height: 500).fill()
            }
            let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: document, copiesOnOpen: false)
            editor.window?.layoutIfNeeded()
            return (editor, Hand(window: editor.window!, canvas: editor.testCanvas))
        }
        let file = TestRun.folder.appendingPathComponent("pencil-\(UUID().uuidString).captura")
        var (editor, hand) = open(file)
        let canvas = editor.testCanvas, state = editor.testState
        func line(_ from: CGPoint, _ to: CGPoint, _ steps: Int = 20) -> [CGPoint] {
            (0...steps).map { CGPoint(x: from.x + (to.x - from.x) * CGFloat($0) / CGFloat(steps), y: from.y + (to.y - from.y) * CGFloat($0) / CGFloat(steps)) }
        }
        func last() -> PenAnnotation? { canvas.annotations.last as? PenAnnotation }

        // The first touch.
        check("a pretend pen is one", hand.event(.leftMouseDown, .zero, 0.5)?.isFromPen == true && abs(Double(hand.event(.leftMouseDown, .zero, 0.5)?.pressure ?? 0) - 0.5) < 0.02 && hand.event(.leftMouseDown, .zero, nil)?.isFromPen == false)
        check("a window starts with the arrow, and without an eraser", state.tool == .annotate(.arrow) && !state.hasPen && !editor.testKey(key("e", 14)))
        hand.draw(line(CGPoint(x: 100, y: 400), CGPoint(x: 300, y: 380))) { 0.1 + 0.8 * Double($0) / 20 }
        check("the first touch of a pen draws", state.tool == .annotate(.pen) && canvas.annotations.count == 1 && last() != nil && state.hasPen)
        let widths = last()?.widths ?? []
        check("a line gets wider where it is pressed", widths.count == last()?.points.count && widths.first ?? 9 < 0.65 && widths.last ?? 0 > 1.3 && zip(widths, widths.dropFirst()).allSatisfy { $0 <= $1 + 0.001 }, "\(widths.first ?? 0) to \(widths.last ?? 0)")
        check("and as chosen where a hand writes", abs(Pen.width(for: 0.33) - 1) < 0.1, "\(Pen.width(for: 0.33))")
        check("its ink is inside its frame", last().map { $0.inkBounds.width >= $0.bounds.width + $0.strokeWidth * 1.3 } == true)
        ink(last())

        // Writing: small strokes, dots, and close together.
        let before = canvas.annotations.count
        hand.draw([CGPoint(x: 500, y: 300), CGPoint(x: 500, y: 296), CGPoint(x: 500, y: 290)])
        hand.draw([CGPoint(x: 500, y: 304)], later: 0.3)
        hand.draw([CGPoint(x: 499, y: 295), CGPoint(x: 501, y: 295)], later: 0.3)
        hand.draw([CGPoint(x: 500, y: 293)], later: 0.3)
        check("writing makes a mark with every touch, also on other ink", canvas.annotations.count == before + 4 && !canvas.hasSelection, "\(canvas.annotations.count - before)")
        check("a dot is a dot, and a small line a line", canvas.annotations.suffix(3).map { ($0 as? PenAnnotation)?.isDot } == [true, false, true])
        hand.draw([CGPoint(x: 500, y: 292)], later: 4)
        check("a tap later selects what is there", canvas.hasSelection && canvas.annotations.count == before + 4)
        canvas.deselectAll()

        // The hand on the glass.
        hand.time += 5
        hand.down(CGPoint(x: 100, y: 100))
        hand.down(CGPoint(x: 700, y: 50), nil)
        hand.move(CGPoint(x: 150, y: 100))
        hand.move(CGPoint(x: 710, y: 60), nil)
        hand.up(CGPoint(x: 710, y: 60), nil)
        hand.move(CGPoint(x: 200, y: 100))
        hand.up(CGPoint(x: 200, y: 100))
        hand.time += 0.1
        hand.down(CGPoint(x: 700, y: 50), nil)
        hand.up(CGPoint(x: 700, y: 50), nil)
        check("a hand on the glass changes nothing", canvas.annotations.count == before + 5 && last()?.bounds.width == 100 && last()?.bounds.minX == 100, "\(last()?.bounds ?? .zero)")
        hand.time += 1
        hand.down(CGPoint(x: 600, y: 60), nil)
        hand.move(CGPoint(x: 650, y: 60), nil)
        hand.up(CGPoint(x: 650, y: 60), nil)
        check("a moment later the mouse draws again, equally wide", canvas.annotations.count == before + 6 && last()?.widths == nil)
        // The hand is there first.
        hand.time += 5
        let there = canvas.annotations.count
        hand.down(CGPoint(x: 700, y: 30), nil)
        hand.move(CGPoint(x: 690, y: 30), nil)
        hand.down(CGPoint(x: 100, y: 60))
        for x in stride(from: CGFloat(105), through: 160, by: 5) {
            hand.move(CGPoint(x: x, y: 60))
            hand.move(CGPoint(x: 690, y: 31), nil)
        }
        hand.up(CGPoint(x: 690, y: 31), nil)
        hand.move(CGPoint(x: 200, y: 60))
        hand.up(CGPoint(x: 200, y: 60))
        check("a hand that comes before the pen leaves nothing", canvas.annotations.count == there + 1 && last()?.bounds.minX == 100 && last()?.bounds.width == 100 && last()?.bounds.height ?? 9 < 0.01, "\(canvas.annotations.count - there), \(last()?.bounds ?? .zero)")
        canvas.performUndo()
        // A finger that turns out to scroll.
        state.tool = .annotate(.number)
        hand.time += 5
        hand.down(CGPoint(x: 600, y: 200), nil)
        let isThere = canvas.annotations.count == there + 1
        if let event = hand.event(.leftMouseUp, CGPoint(x: 600, y: 200), nil) { canvas.mouseCancelled(with: event) }
        state.tool = .annotate(.text)
        hand.down(CGPoint(x: 600, y: 200), nil)
        let isTyping = canvas.isEditingText
        if let event = hand.event(.leftMouseUp, CGPoint(x: 600, y: 200), nil) { canvas.mouseCancelled(with: event) }
        check("a finger that scrolls leaves nothing", isThere && isTyping && canvas.annotations.count == there && !canvas.isEditingText)
        state.tool = .annotate(.pen)
        // Two taps in the middle of a line.
        hand.time += 5
        hand.down(CGPoint(x: 100, y: 60))
        hand.move(CGPoint(x: 150, y: 60))
        canvas.onPenTap?()
        hand.move(CGPoint(x: 200, y: 60))
        hand.up(CGPoint(x: 200, y: 60))
        check("a tighter grip does not lose the line", state.tool == .annotate(.pen) && canvas.annotations.count == there + 1)
        // What is small to take hold of is larger for a pen, and in its place.
        let held = canvas.annotations.last!
        hand.time += 5
        hand.draw([CGPoint(x: 150, y: 60)])
        ResizeHandle.unit = 1
        let knob = held.strokeControlPoint
        check("a tap on ink selects it", held.isSelected && canvas.annotations.count == there + 1)
        ResizeHandle.reach = 1.6
        let isEasy = held.handleAtPoint(CGPoint(x: knob.x, y: knob.y + 13)) == .strokeControl && held.handleAtPoint(CGPoint(x: knob.x, y: knob.y - 13)) == .strokeControl
        ResizeHandle.reach = 1
        check("the dot for the thickness is easy to take", isEasy && held.handleAtPoint(CGPoint(x: knob.x, y: knob.y + 13)) == nil)
        canvas.deselectAll()
        canvas.performUndo()
        // A pen whose end was never told.
        hand.time += 5
        hand.down(CGPoint(x: 600, y: 90))
        hand.time += 1
        hand.hover(CGPoint(x: 600, y: 60), nil)
        hand.time += 1
        hand.down(CGPoint(x: 600, y: 60), nil)
        hand.move(CGPoint(x: 660, y: 40), nil)
        hand.up(CGPoint(x: 660, y: 40), nil)
        check("a lost pen does not lock the mouse out", canvas.annotations.count == before + 7, "\(canvas.annotations.count - before)")

        // A shape.
        let count = canvas.annotations.count
        hand.time += 5
        let round = (0...60).map { step -> CGPoint in
            let angle = CGFloat(step) / 60 * 2 * .pi
            return CGPoint(x: 400 + cos(angle) * (60 + CGFloat(step % 3)), y: 200 + sin(angle) * (58 + CGFloat(step % 2)))
        }
        hand.down(round[0])
        round.dropFirst().forEach { hand.move($0) }
        try? await Task.sleep(for: .milliseconds(300))
        hand.move(CGPoint(x: round.last!.x + 1, y: round.last!.y))
        check("not yet a shape", canvas.annotations.count == count && canvas.typed == nil)
        try? await Task.sleep(for: .milliseconds(500))
        hand.up(round.last!)
        let circle = canvas.annotations.last as? EllipseAnnotation
        check("a pen that rests makes a circle of it", canvas.annotations.count == count + 1 && circle.map { abs($0.bounds.width - $0.bounds.height) < 0.01 && abs($0.bounds.midX - 401) < 3 } == true, "\(circle?.bounds ?? .zero)")
        canvas.performUndo()
        check("one undo takes it back", canvas.annotations.count == count)
        hand.time += 5
        hand.down(CGPoint(x: 300, y: 60))
        line(CGPoint(x: 300, y: 60), CGPoint(x: 400, y: 63)).forEach { hand.move($0) }
        try? await Task.sleep(for: .milliseconds(750))
        hand.move(CGPoint(x: 420, y: 90))
        hand.move(CGPoint(x: 460, y: 140))
        hand.up(CGPoint(x: 460, y: 140))
        let straight = canvas.annotations.last as? LineAnnotation
        check("a line can still be pulled", straight?.startPoint == CGPoint(x: 300, y: 60) && straight.map { hypot($0.endPoint.x - 460, $0.endPoint.y - 140) < 3 } == true, "\(straight?.endPoint ?? .zero)")
        hand.draw(line(CGPoint(x: 300, y: 60), CGPoint(x: 400, y: 63)))
        check("without a rest it stays as it was drawn", last() != nil)

        // The eraser.
        canvas.loadAnnotations([])
        let secret = BlurAnnotation(bounds: CGRect(x: 300, y: 200, width: 120, height: 60), color: .black)
        let box = EllipseAnnotation(bounds: CGRect(x: 100, y: 100, width: 600, height: 300), color: .systemRed, strokeWidth: 3)
        let arrow = ArrowAnnotation(start: CGPoint(x: 200, y: 150), end: CGPoint(x: 500, y: 150), color: .systemRed, strokeWidth: 3)
        let word = PenAnnotation(points: line(CGPoint(x: 350, y: 300), CGPoint(x: 360, y: 340)), color: .systemRed, strokeWidth: 3)
        canvas.loadAnnotations([secret, box, arrow, word])
        canvas.onPenTap?()
        check("two taps take the eraser", state.tool == .erase)
        hand.time += 5
        hand.down(CGPoint(x: 355, y: 370))
        // So fast that no point is on the arrow.
        hand.move(CGPoint(x: 355, y: 180))
        hand.move(CGPoint(x: 355, y: 120))
        check("nothing is gone before it is lifted", canvas.annotations.count == 4)
        hand.up(CGPoint(x: 355, y: 120))
        check("rubbing takes the ink, and leaves what hides something", canvas.annotations.map(\.id) == [secret.id, box.id], "\(canvas.annotations.count)")
        canvas.performUndo()
        check("one undo brings all of it back", canvas.annotations.count == 4)
        hand.draw([CGPoint(x: 320, y: 220)])
        check("a tap on a cover takes it, and not the circle around it", canvas.annotations.count == 3 && !canvas.annotations.contains { $0 === secret })
        canvas.performUndo()
        hand.draw([CGPoint(x: 356, y: 320)])
        check("a tap on a word takes the word", canvas.annotations.count == 3 && !canvas.annotations.contains { $0 === word })
        canvas.performUndo()
        // Back to where it began, over the cover.
        hand.draw(line(CGPoint(x: 355, y: 240), CGPoint(x: 355, y: 340)) + line(CGPoint(x: 355, y: 340), CGPoint(x: 356, y: 241)))
        check("rubbing back and forth never opens a cover", canvas.annotations.count == 3 && canvas.annotations.contains { $0 === secret } && !canvas.annotations.contains { $0 === word })
        canvas.performUndo()
        // As far as its ring, also close up.
        func takes(_ x: CGFloat) -> Bool { word.isRubbed(at: CGPoint(x: x, y: 320), reach: 8) }
        let near = takes(363) && takes(347), far = takes(366) || takes(344)
        check("the eraser reaches as far as its ring", near && !far)
        hand.time += 5
        hand.down(CGPoint(x: 355, y: 320))
        check("Escape leaves everything", canvas.cancelDrag())
        hand.up(CGPoint(x: 355, y: 320))
        check("and it does", canvas.annotations.count == 4)
        try? await Task.sleep(for: .milliseconds(350))
        canvas.onPenTap?()
        check("two more give the pen back", state.tool == .annotate(.pen))
        check("E is the eraser now", editor.testKey(key("e", 14)) && state.tool == .erase && editor.testKey(key("p", 35)))

        // Kept, and the same when it is opened again.
        canvas.loadAnnotations([])
        hand.draw(line(CGPoint(x: 100, y: 400), CGPoint(x: 300, y: 380))) { 0.1 + 0.8 * Double($0) / 20 }
        let kept = last()
        let copy = kept?.duplicated() as? PenAnnotation
        check("a copy is as wide", copy?.widths == kept?.widths && kept?.widths != nil)
        editor.window?.close()
        (editor, hand) = open(file)
        let again = editor.testCanvas.annotations.first as? PenAnnotation
        check("the widths are kept", again?.widths?.count == kept?.points.count && zip(again?.widths ?? [], kept?.widths ?? [9]).allSatisfy { abs($0 - $1) < 0.006 })

        // A crop is not a choice of what to draw with.
        _ = editor.testKey(key("c", 8))
        editor.testCanvas.setCropSelection(CGRect(x: 0, y: 0, width: 700, height: 400))
        _ = editor.testKey(key("\r", 36))
        let isArrow = editor.testState.tool == .annotate(.arrow)
        hand.draw(line(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)))
        check("a pen draws after a crop, too", isArrow && editor.testState.tool == .annotate(.pen) && editor.testCanvas.annotations.last is PenAnnotation)

        // Who chose a tool keeps it.
        editor.testCanvas.loadAnnotations([])
        check("the eraser is there from now on", editor.testState.hasPen)
        _ = editor.testKey(key("b", 11))
        hand.draw(line(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)))
        check("a chosen tool stays, also for a pen", editor.testState.tool == .annotate(.blur) && editor.testCanvas.annotations.first is BlurAnnotation)
        editor.window?.close()
        preferences.toolStyles = [:]
    }

    private static func key(_ letter: String, _ code: UInt16) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code
        )!
    }

    /// The outline has no holes, also where the line crosses itself.
    private static func ink(_ drawn: PenAnnotation?) {
        let loop = (0...80).map { step -> CGPoint in
            let angle = CGFloat(step) / 80 * 4 * .pi
            return CGPoint(x: 100 + sin(angle) * 40, y: 100 + sin(angle * 2) * 25)
        }
        let line = PenAnnotation(points: loop, color: .systemRed, strokeWidth: 10, widths: loop.indices.map { 0.6 + CGFloat($0 % 40) / 40 })
        let size = CGSize(width: 200, height: 200)
        let picture = SamplePicture.draw(size) { line.draw(in: $0, imageSize: size) }
        guard let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = image.dataProvider?.data as Data? else { return check("a picture of a line", false) }
        let scale = CGFloat(image.width) / size.width
        let holes = line.points.filter { point in
            let x = Int(point.x * scale), y = image.height - 1 - Int(point.y * scale)
            return data[y * image.bytesPerRow + x * image.bitsPerPixel / 8 + 3] < 250
        }
        check("a line that crosses itself has no holes", holes.isEmpty, "\(holes.count)")
    }

    private static func shapes() {
        /// A hand shakes, always in the same way here.
        func shaken(_ points: [CGPoint], _ much: CGFloat = 2) -> [CGPoint] {
            points.enumerated().map { CGPoint(x: $1.x + sin(CGFloat($0) * 1.7) * much, y: $1.y + cos(CGFloat($0) * 2.3) * much) }
        }
        func path(_ corners: [CGPoint]) -> [CGPoint] {
            var all: [CGPoint] = []
            for (a, b) in zip(corners, corners.dropFirst()) {
                for step in 0..<20 {
                    let part = CGFloat(step) / 20
                    all.append(CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part))
                }
            }
            return all + [corners.last!]
        }
        func arc(_ a: CGFloat, _ b: CGFloat, _ from: CGFloat, _ to: CGFloat) -> [CGPoint] {
            (0...60).map { let angle = from + (to - from) * CGFloat($0) / 60; return CGPoint(x: 200 + cos(angle) * a, y: 200 + sin(angle) * b) }
        }
        func name(_ points: [CGPoint]) -> String {
            switch DrawnShape(points) {
            case .line: "line"
            case .arrow: "arrow"
            case .rectangle(let area): area.width == area.height ? "square" : "rectangle"
            case .ellipse(let area): area.width == area.height ? "circle" : "ellipse"
            case nil: "none"
            }
        }
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func test(_ what: String, _ wanted: String, _ points: [CGPoint]) { check("\(what) becomes \(wanted)", name(points) == wanted, name(points)) }
        test("a line", "line", shaken(path([p(100, 100), p(300, 180)])))
        test("an arrow", "arrow", shaken(path([p(100, 100), p(300, 100), p(270, 125), p(300, 100), p(270, 75)])))
        test("an arrow with half a head", "arrow", shaken(path([p(100, 100), p(300, 160), p(262, 170)])))
        test("an arrow with a closed head", "arrow", shaken(path([p(100, 100), p(300, 100), p(270, 125), p(270, 75), p(300, 100)])))
        test("a box", "rectangle", shaken(path([p(100, 100), p(300, 104), p(298, 200), p(103, 198), p(100, 103)])))
        test("a box from the other side", "rectangle", shaken(path([p(300, 200), p(300, 100), p(100, 100), p(100, 200), p(292, 200)])))
        test("a square", "square", shaken(path([p(100, 100), p(200, 102), p(198, 200), p(102, 198), p(100, 104)])))
        test("a circle", "circle", shaken(arc(70, 72, 0, 2 * .pi)))
        test("a circle that goes on over its start", "circle", shaken(arc(70, 70, 1, 1 + 2.25 * .pi)))
        test("an ellipse", "ellipse", shaken(arc(120, 50, 2, 2 - 2 * .pi)))
        test("an open ellipse", "ellipse", shaken(arc(120, 60, 0.4, 0.4 + 1.9 * .pi)))
        // What stays writing.
        test("an L", "none", shaken(path([p(100, 300), p(100, 100), p(220, 100)])))
        test("a V", "none", shaken(path([p(100, 200), p(150, 100), p(200, 200)])))
        test("a zigzag", "none", shaken(path([p(100, 100), p(150, 200), p(200, 100), p(250, 200), p(300, 100)])))
        test("a C", "none", shaken(arc(70, 70, 0.7, 5.6)))
        test("a triangle", "none", shaken(path([p(100, 100), p(200, 250), p(300, 100), p(100, 100)])))
        test("an 8", "none", shaken((0...60).map { let angle = CGFloat($0) / 60 * 2 * .pi; return p(200 + sin(angle * 2) * 40, 200 + sin(angle) * 80) }))
        test("a wave", "none", shaken((0...60).map { p(100 + CGFloat($0) * 4, 200 + sin(CGFloat($0) / 6) * 30) }))
        guard case .rectangle(let pulled)? = DrawnShape.rectangle(CGRect(x: 100, y: 100, width: 200, height: 100)).pulled(from: p(300, 200), to: p(340, 260)) as DrawnShape? else { return check("a box is pulled", false) }
        check("a box is pulled at the nearest corner", pulled == CGRect(x: 100, y: 100, width: 240, height: 160), "\(pulled)")
    }
}
#endif
