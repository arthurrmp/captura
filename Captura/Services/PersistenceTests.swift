import AppKit

/// Round-trip validation for `AnnotationStore`, run via `--test-persist`.
/// Builds one of every hand-drawn annotation plus framing, encodes to JSON,
/// decodes back, and checks the geometry/style survived. Exercises the exact
/// shipping encoder/decoder and exits nonzero on failure.
enum PersistenceTests {

    static func run() -> Bool {
        let arrow = ArrowAnnotation(start: CGPoint(x: 10, y: 20), end: CGPoint(x: 120, y: 90), color: .systemBlue, strokeWidth: 4, headLength: 22)
        arrow.midPoint = CGPoint(x: 70, y: 80)
        let line = LineAnnotation(start: CGPoint(x: 5, y: 5), end: CGPoint(x: 200, y: 60), color: .systemGreen, strokeWidth: 2)
        let rect = RectangleAnnotation(bounds: CGRect(x: 30, y: 40, width: 150, height: 90), color: .systemYellow, strokeWidth: 3, filled: true)
        let ellipse = EllipseAnnotation(bounds: CGRect(x: 12, y: 14, width: 80, height: 60), color: .systemRed, strokeWidth: 5)
        let text = TextAnnotation(origin: CGPoint(x: 44, y: 55), text: "Hello 42", color: .white, fontSize: 24)
        let blur = BlurAnnotation(bounds: CGRect(x: 8, y: 9, width: 60, height: 40), blurRadius: 14)
        let highlight = HighlightAnnotation(bounds: CGRect(x: 15, y: 16, width: 120, height: 22), color: .systemOrange, strokeWidth: 20)
        let number = NumberAnnotation(target: CGPoint(x: 300, y: 200), badgeCenter: CGPoint(x: 260, y: 250), number: 3, color: .systemPink)

        let pen = PenAnnotation(points: [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 30), CGPoint(x: 60, y: 10)], color: .systemRed, strokeWidth: 6, widths: [0.5, 1.25, 0.75])
        let pointer = PointerAnnotation(tip: CGPoint(x: 77, y: 88), shape: .hand, size: 2.5)

        let originals: [Annotation] = [arrow, line, rect, ellipse, text, blur, highlight, number, pen, pointer]
        let background = CaptureBackground.presets.first { $0.id == "Ocean" } ?? .none
        let padding = 72.0

        let document = AnnotationStore.makeDocument(annotations: originals, background: background, padding: padding)

        guard let data = try? JSONEncoder().encode(document),
              let decoded = try? JSONDecoder().decode(AnnotationDocument.self, from: data) else {
            print("FAIL  encode/decode threw")
            return false
        }

        var passed = 0, total = 0
        func check(_ name: String, _ condition: Bool) {
            total += 1
            if condition { passed += 1; print("PASS  \(name)") }
            else { print("FAIL  \(name)") }
        }

        check("framing background", AnnotationStore.background(for: decoded.backgroundID).id == "Ocean")
        check("framing padding", decoded.backgroundPadding == padding)
        check("annotation count", decoded.annotations.count == originals.count)

        let restored = decoded.annotations.compactMap(AnnotationStore.decode)
        check("restored count", restored.count == originals.count)

        if let a = restored[safe: 0] as? ArrowAnnotation {
            check("arrow start", close(a.startPoint, CGPoint(x: 10, y: 20)))
            check("arrow end", close(a.endPoint, CGPoint(x: 120, y: 90)))
            check("arrow mid", a.midPoint.map { close($0, CGPoint(x: 70, y: 80)) } ?? false)
            check("arrow head", abs(a.headLength - 22) < 0.01)
            check("arrow stroke", abs(a.strokeWidth - 4) < 0.01)
            check("arrow color", sameColor(a.color, .systemBlue))
        } else { check("arrow type", false) }

        if let p = restored[safe: 9] as? PointerAnnotation {
            check("pointer", close(p.tip, CGPoint(x: 77, y: 88)) && p.shape == .hand && abs(p.size - 2.5) < 0.01)
        } else { check("pointer type", false) }

        if let r = restored[safe: 2] as? RectangleAnnotation {
            check("rect bounds", close(r.bounds.origin, CGPoint(x: 30, y: 40)) && abs(r.bounds.width - 150) < 0.01)
            check("rect filled", r.filled)
        } else { check("rect type", false) }

        if let t = restored[safe: 4] as? TextAnnotation {
            check("text string", t.text == "Hello 42")
            check("text size", abs(t.fontSize - 24) < 0.01)
        } else { check("text type", false) }

        if let b = restored[safe: 5] as? BlurAnnotation {
            check("blur radius", abs(b.blurRadius - 14) < 0.01)
        } else { check("blur type", false) }

        if let n = restored[safe: 7] as? NumberAnnotation {
            check("number value", n.number == 3)
            check("number badge", close(CGPoint(x: n.badgeRect.midX, y: n.badgeRect.midY), CGPoint(x: 260, y: 250)))
            check("number target", n.tailPoint.map { close($0, CGPoint(x: 300, y: 200)) } ?? false)
        } else { check("number type", false) }

        if let p = restored[safe: 8] as? PenAnnotation {
            check("pen points", p.points.count == 3 && close(p.points[1], CGPoint(x: 40, y: 30)) && p.strokeWidth == 6 && p.widths == [0.5, 1.25, 0.75])
        } else { check("pen type", false) }

        print("persist: \(passed)/\(total) passed")
        return passed == total
    }

    private static func close(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01
    }

    private static func sameColor(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else { return false }
        return abs(ca.redComponent - cb.redComponent) < 0.02
            && abs(ca.greenComponent - cb.greenComponent) < 0.02
            && abs(ca.blueComponent - cb.blueComponent) < 0.02
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
