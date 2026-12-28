#if DEBUG
import Accelerate
import AppKit
import AVFoundation
import SwiftUI

/// The canvas shows its picture and marks on small squares, and paints only
/// those again that look different. Here every kind of change is made, and what
/// is on the squares is compared with everything painted anew.
extension RegressionTests {
    static func canvasSquares() async {
        let page = SamplePicture.page, window = SamplePicture.draw(NSSize(width: 720, height: 480)) { context in
            context.setShadow(offset: CGSize(width: 0, height: -24), blur: 60, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            SamplePicture.draw(NSSize(width: 640, height: 400)) { context in
                context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 640, height: 400), cornerWidth: 18, cornerHeight: 18, transform: nil))
                context.clip()
                page.draw(in: CGRect(x: 0, y: 0, width: 640, height: 400))
            }.draw(in: CGRect(x: 40, y: 40, width: 640, height: 400))
        }
        for (name, image, margin) in [("a page", page, 0), ("a window", window, 40)] as [(String, NSImage, CGFloat)] {
            let canvas = EditorCanvasView(image: image)
            canvas.shadowMargin = margin
            let host = show(canvas)
            defer { host.orderOut(nil) }
            for step in steps(canvas) {
                step.change()
                let worst = difference(canvas)
                // The soft edge of a line depends a little on where its square begins.
                check("\(name), \(step.name): the canvas is up to date", worst <= 50, "\(worst)")
            }
        }
        coversFromTheStart(page)
        highlightOnDark()
        overFilm()
        await zoom(page)
    }

    /// At 100%, where each pixel of the picture is one of the screen.
    private static func show(_ canvas: EditorCanvasView, _ size: NSSize = NSSize(width: 1100, height: 900), zoom: CGFloat? = 1) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = CanvasHost.scrollView(for: canvas, bars: 0)
        window.contentView?.wantsLayer = true
        window.orderFront(nil)
        window.displayIfNeeded()
        if let zoom { canvas.enclosingScrollView?.magnification = zoom }
        return window
    }

    private static func difference(_ canvas: EditorCanvasView) -> Int {
        guard let (shown, right, _) = canvas.testShown() else { return 999 }
        let parts = [shown, right].map { picture in
            // Eight million numbers: one by one that takes seconds in a debug build.
            let bytes = pixels(picture)
            return [Float](unsafeUninitializedCapacity: bytes.count) { result, count in
                vDSP_vfltu8(bytes, 1, result.baseAddress!, 1, vDSP_Length(bytes.count))
                count = bytes.count
            }
        }
        guard parts[0].count == parts[1].count else { return 999 }
        var worst: Float = 0
        vDSP_maxmgv(vDSP.subtract(parts[0], parts[1]), 1, &worst, vDSP_Length(parts[0].count))
        return Int(worst)
    }

    private static func steps(_ canvas: EditorCanvasView) -> [(name: String, change: () -> Void)] {
        func send(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )!
        }
        func pull(_ points: (CGFloat, CGFloat)...) {
            let points = points.map { CGPoint(x: $0.0, y: $0.1) }
            canvas.mouseDown(with: send(.leftMouseDown, points[0]))
            for point in points.dropFirst() { canvas.mouseDragged(with: send(.leftMouseDragged, point)) }
        }
        func drag(_ points: (CGFloat, CGFloat)...) {
            let last = CGPoint(x: points.last!.0, y: points.last!.1)
            canvas.mouseDown(with: send(.leftMouseDown, CGPoint(x: points[0].0, y: points[0].1)))
            for point in points.dropFirst() {
                canvas.mouseDragged(with: send(.leftMouseDragged, CGPoint(x: point.0, y: point.1)))
                canvas.window?.displayIfNeeded()
            }
            canvas.mouseUp(with: send(.leftMouseUp, last))
        }
        func tool(_ tool: AnnotationTool) { canvas.mode = .tool(tool) }
        return [
            ("the picture alone", {}),
            ("an arrow", { tool(.arrow); drag((100, 100), (300, 240), (420, 300)) }),
            ("while one is drawn", { pull((500, 100), (300, 240), (560, 330)) }),
            ("a line", { canvas.mouseUp(with: send(.leftMouseUp, CGPoint(x: 560, y: 330))); tool(.line); drag((80, 400), (380, 420)) }),
            ("a box", { tool(.rectangle); drag((60, 60), (200, 160), (340, 260)) }),
            ("a circle", { tool(.ellipse); drag((360, 60), (640, 300)) }),
            ("the pen", { tool(.pen); drag((100, 300), (140, 330), (200, 280), (260, 340), (330, 290), (420, 350), (500, 300)) }),
            ("a number", { tool(.number); drag((250, 200), (300, 260)) }),
            ("a blur", { tool(.blur); drag((50, 340), (200, 400), (300, 440)) }),
            ("a black cover", { canvas.currentCoverColor = .black; drag((380, 100), (560, 180)) }),
            ("a highlight", { tool(.highlight); drag((40, 40), (420, 200)) }),
            ("a mark over the edge", { tool(.arrow); drag((600, 200), (-60, -50)) }),
            ("typing", {
                tool(.text)
                canvas.mouseDown(with: send(.leftMouseDown, CGPoint(x: 120, y: 210)))
                canvas.mouseUp(with: send(.leftMouseUp, CGPoint(x: 120, y: 210)))
                canvas.testTyping?.insertText("Ask for the boat\nand gjpqy", replacementRange: NSRange(location: 0, length: 0))
            }),
            ("a text", { canvas.commitTextEditing() }),
            ("everything chosen", { canvas.mode = .select; canvas.selectAll(); canvas.needsDisplay = true }),
            ("another width", { canvas.applyStrokeWidthToSelection(9) }),
            ("another color", { canvas.applyColorToSelection(.systemGreen) }),
            ("larger heads", { canvas.applyArrowHeadLengthToSelection(40) }),
            ("moved by the keys", { canvas.nudgeSelection(dx: 10, dy: 0) }),
            ("covers of another kind", { canvas.applyCoverToSelection(.systemBlue) }),
            ("nothing chosen", { canvas.deselectAll(); canvas.needsDisplay = true }),
            ("a mark that is moved", { drag((200, 100), (230, 140), (260, 160)) }),
            ("a translation", {
                canvas.addAnnotation(TranslationPatchAnnotation(bounds: CGRect(x: 60, y: 380, width: 260, height: 40), text: "Une cabane au bord du lac", typography: ParagraphTypography(
                    pointSize: 22, weight: .regular, design: .default, isItalic: false, textColor: .black, alignment: .left, linePitch: 26, firstBaselineY: nil,
                    eraseStrips: []
                )))
            }),
            ("one step back", { canvas.performUndo() }),
            ("five steps back", { for _ in 0..<5 { canvas.performUndo() } }),
            ("and forward", { for _ in 0..<5 { canvas.performRedo() } }),
            ("a crop box", { canvas.mode = .crop; canvas.setCropSelection(CGRect(x: 100, y: 60, width: 400, height: 300)) }),
            ("a crop box that is pulled", { drag((300, 200), (320, 230), (350, 240)) }),
            ("a crop", { _ = canvas.applyCrop(); canvas.mode = .select }),
            ("the crop taken back", { canvas.performUndo() }),
            ("words to choose", { canvas.enterTextSelection(pixelBlocks: [
                RecognizedTextBlock(text: "One", bounds: CGRect(x: 100, y: 100, width: 300, height: 60), confidence: 1), RecognizedTextBlock(text: "Two", bounds: CGRect(x: 100, y: 300, width: 500, height: 60), confidence: 1),
            ]) }),
            ("a box over words", { pull((30, 420), (200, 300), (340, 260)) }),
            ("things to pick", {
                canvas.exitTextSelection()
                canvas.enterPicking([.init(rect: CGRect(x: 60, y: 60, width: 200, height: 160), mask: nil, label: "Code"), .init(rect: CGRect(x: 330, y: 200, width: 200, height: 160), mask: nil, label: "Another")], allowsMultiple: true) { _ in }
                canvas.mouseDown(with: send(.leftMouseDown, CGPoint(x: 100, y: 100)))
            }),
            ("a picture that is held over it", { canvas.exitPicking(); canvas.landing = (CGSize(width: 300, height: 200), .right) }),
            ("a background", { canvas.landing = nil; canvas.background = CaptureBackground.presets[3]; canvas.enclosingScrollView?.magnification = 1 }),
            ("more border", { canvas.backgroundPadding = 70; canvas.enclosingScrollView?.magnification = 1 }),
            ("a mark over the edge of the card", { tool(.arrow); drag((400, 200), (-40, -30)) }),
            ("a highlight on the card", { tool(.highlight); drag((20, 20), (300, 130)) }),
            ("no background", { canvas.background = .none; canvas.enclosingScrollView?.magnification = 1 }),
            ("another picture beside it", { _ = canvas.join(SamplePicture.lake(.evening), at: .bottom); canvas.enclosingScrollView?.magnification = 1 }),
            ("without it again", { canvas.performUndo(); canvas.enclosingScrollView?.magnification = 1 }),
        ]
    }

    /// Whatever happens to the picture, what is covered must not be seen, not
    /// even in the first moment.
    /// Over a video a crop cuts the marks, and going back shows all of them.
    private static func overFilm() {
        let canvas = EditorCanvasView(film: CGSize(width: 700, height: 400), player: AVPlayer())
        canvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 60, y: 60), end: CGPoint(x: 660, y: 300), color: .systemRed, strokeWidth: 6))
        canvas.deselectAll()
        let window = show(canvas)
        defer { window.orderOut(nil) }
        func shown() -> [UInt8]? { canvas.testShown().map { pixels($0.shown) } }
        let whole = shown()
        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 0, y: 0, width: 420, height: 400))
        canvas.applyCrop()
        canvas.mode = .select
        let part = shown()
        canvas.performUndo()
        check("a mark on a video is whole again after a crop is undone", whole != nil && part != whole && shown() == whole)
        canvas.performRedo()
        check("and cut again after redo", shown() == part)
    }

    /// A marker has to be seen on a dark page too, and letters stay as they are.
    private static func highlightOnDark() {
        // Paper with black bars for letters, and beside it a dark page with white ones.
        let image = SamplePicture.draw(NSSize(width: 800, height: 400)) { context in
            for (x, page, letters) in [(0.0, 1.0, 0.0), (400.0, 0.12, 1.0)] {
                context.setFillColor(CGColor(srgbRed: page, green: page, blue: page, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 400, height: 400))
                context.setFillColor(CGColor(srgbRed: letters, green: letters, blue: letters, alpha: 1))
                for bar in 0..<20 { context.fill(CGRect(x: x + Double(bar) * 20, y: 0, width: 6, height: 400)) }
            }
        }
        let canvas = EditorCanvasView(image: image), mark = HighlightAnnotation(bounds: CGRect(x: 40, y: 100, width: 200, height: 100), color: NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1))
        canvas.addAnnotation(mark)
        canvas.addAnnotation(MagnifierAnnotation(detail: CGRect(x: 420, y: 100, width: 60, height: 60), bounds: CGRect(x: 560, y: 220, width: 160, height: 160), color: .white, strokeWidth: 3))
        canvas.deselectAll()
        let window = show(canvas)
        defer { window.orderOut(nil) }
        /// Between two letters, and on one, as red, green and blue in the finished picture.
        func colors(_ x: Double) -> (page: [Int], letter: [Int]) {
            let result = canvas.renderFinalImage().cgImage(forProposedRect: nil, context: nil, hints: nil)!
            func parts(_ x: Double) -> [Int] {
                let color = ZoomTests.color(result, x / 800, 150 / 400.0)
                return [16, 8, 0].map { color >> $0 & 255 }
            }
            return (parts(x + 13), parts(x + 3))
        }
        func isNear(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 3 } }
        let paper = colors(100)
        check("on paper a highlight takes light away", isNear(paper.page, [255, 235, 153]) && isNear(paper.letter, [0, 0, 0]), "\(paper)")
        var worst = 0
        // Slowly from one page to the other: on its way it becomes the other kind.
        for _ in 0..<12 {
            mark.move(by: CGSize(width: 30, height: 0))
            canvas.needsDisplay = true
            worst = max(worst, difference(canvas))
        }
        let dark = colors(500)
        check("on a dark page it gives light, and white letters stay white", isNear(dark.page, [120, 103, 31]) && isNear(dark.letter, [255, 255, 255]), "\(dark)")
        check("the canvas shows the same on the way there, also in a magnifier", worst <= 50, "\(worst)")
        // The same place of another picture.
        let light = SamplePicture.draw(NSSize(width: 800, height: 400)) { _ in
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 800, height: 400).fill()
        }
        canvas.replace(with: light, hasShadow: false)
        check("another picture under it counts at once", isNear(colors(500).page, [255, 235, 153]), "\(colors(500))")
    }

    private static func coversFromTheStart(_ page: NSImage) {
        let area = CGRect(x: 60, y: 60, width: 250, height: 60), canvas = EditorCanvasView(image: page)
        canvas.loadAnnotations([BlurAnnotation(bounds: area, color: .black)])
        func isHidden() -> Bool {
            guard let (shown, _, seen) = canvas.testShown(), let cover = canvas.annotations.first?.bounds.intersection(seen), !cover.isEmpty else { return false }
            let scale = CGFloat(shown.width) / seen.width, part = cover.insetBy(dx: 2, dy: 2).offsetBy(dx: -seen.minX, dy: -seen.minY)
            guard let cut = shown.cropping(to: CGRect(x: part.minX * scale, y: (seen.height - part.maxY) * scale, width: part.width * scale, height: part.height * scale).integral) else { return false }
            let data = pixels(cut)
            return stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] == 0 && data[$0 + 1] == 0 && data[$0 + 2] == 0 && data[$0 + 3] == 255 }
        }
        let window = show(canvas, zoom: nil)
        defer { window.orderOut(nil) }
        check("a stored cover is there in the first picture", isHidden())
        canvas.restoreCrop(CGRect(x: 40, y: 40, width: 400, height: 300))
        check("and right after a crop", isHidden())
        canvas.performUndo()
        check("after going back", isHidden())
        _ = canvas.join(SamplePicture.lake(.evening), at: .left)
        check("after another picture came", isHidden())
        canvas.performUndo()
        for zoom in [0.31, 0.12, 2.7] as [CGFloat] {
            let middle = canvas.annotations[0].bounds
            canvas.enclosingScrollView?.setMagnification(zoom, centeredAt: canvas.convert(CGPoint(x: middle.midX, y: middle.midY), to: canvas))
            check("at \(Int(zoom * 100))%", isHidden())
        }
        canvas.enclosingScrollView?.magnification = 1
        canvas.applyImageEdit(SamplePicture.hills(page.size))
        check("with another picture under it", isHidden())
    }

    /// Marks are only stretched while it zooms, and sharp again after it.
    private static func zoom(_ page: NSImage) async {
        let canvas = EditorCanvasView(image: page), window = show(canvas)
        defer { window.orderOut(nil) }
        canvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 500, y: 300), color: .systemRed, strokeWidth: 6))
        _ = canvas.testShown()
        for step in 1...6 {
            canvas.enclosingScrollView?.magnification = 1 + CGFloat(step) * 0.02
            _ = canvas.testShown()
        }
        let during = canvas.testInkScale
        try? await Task.sleep(for: .seconds(0.4))
        _ = canvas.testShown()
        let density = window.backingScaleFactor
        check("marks are sharp again after zooming", during == density && abs(canvas.testInkScale - 1.12 * density) < 0.001, "\(during) \(canvas.testInkScale)")
        canvas.enclosingScrollView?.magnification = 0.2
        _ = canvas.testShown()
        let few = canvas.testTiles.paper
        check("a small picture needs few squares", few <= 4, "\(few)")
    }
}
#endif
