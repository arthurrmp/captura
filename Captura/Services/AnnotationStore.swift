import AppKit

/// On-disk, editable representation of an editor session: the hand-drawn
/// annotations plus the export framing. Saved as a sidecar next to each
/// capture so reopening a screenshot from history restores the tools the user
/// applied as movable/deletable objects, instead of a flat image.
///
/// Generated annotations (translation patches) are intentionally not persisted;
/// they are a re-runnable transform, not something the user hand-places. The
/// document only says that they are missing.
struct AnnotationDocument: Codable {
    var backgroundID: String
    var backgroundPadding: Double
    var annotations: [CodableAnnotation]
    /// x, y, w, h of the crop inside the original capture (points, origin at
    /// the bottom left). The file on disk is never cropped, and the
    /// annotations are relative to the crop, so both are needed to reopen.
    var crop: [Double]?
    /// Which annotations the crop cut off. Nil in files of older versions.
    var cut: [Int]?
    /// The person also sees a translation or a removed background, which this
    /// document cannot bring back.
    var isIncomplete: Bool?

    var isEmpty: Bool { isIncomplete != true && annotations.isEmpty && crop == nil && backgroundID == CaptureBackground.none.id }

    var cropRect: CGRect? {
        guard let crop, crop.count == 4 else { return nil }
        return CGRect(x: crop[0], y: crop[1], width: crop[2], height: crop[3])
    }
}

/// A single annotation flattened to a codable form. Fields are optional and
/// interpreted per `kind`; unknown kinds are skipped on load.
struct CodableAnnotation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case arrow, line, rectangle, ellipse, pen, text, blur, highlight, spotlight, magnifier, number, pointer
    }

    var kind: Kind
    var color: [Double]?
    var strokeWidth: Double?
    var bounds: [Double]?      // x, y, w, h
    var start: [Double]?       // x, y
    var end: [Double]?
    var mid: [Double]?
    var target: [Double]?
    var badgeCenter: [Double]?
    var headLength: Double?
    var fontSize: Double?
    var blurRadius: Double?
    var text: String?
    var filled: Bool?
    var number: Int?
    /// Width of the circle of a number. Nil in files of older versions. For a spotlight
    /// how round it is, and for a pointer how many times as large as on a screen.
    var size: Double?
    /// Of a pointer.
    var shape: String?
    /// What a magnifier shows.
    var detail: [Double]?
    /// Of a line drawn by hand: x, y, x, y, ...
    var points: [Double]?
    /// How wide a line of a pen is at each of them.
    var widths: [Double]?
}

enum AnnotationStore {

    static func isIncomplete(_ documentURL: URL) -> Bool {
        (try? Data(contentsOf: documentURL)).flatMap { try? JSONDecoder().decode(AnnotationDocument.self, from: $0) }?.isIncomplete == true
    }

    /// The capture with its saved edits, without opening an editor. Nil when
    /// the document cannot be read, or does not have every edit.
    /// `anyway` gives it without the edits that are missing.
    @MainActor
    static func render(_ original: NSImage, documentURL: URL, shadowMargin: CGFloat = 0, anyway: Bool = false) -> NSImage? {
        guard let data = try? Data(contentsOf: documentURL),
              let document = try? JSONDecoder().decode(AnnotationDocument.self, from: data), anyway || document.isIncomplete != true else { return nil }
        let canvas = EditorCanvasView(image: original)
        canvas.shadowMargin = shadowMargin
        canvas.background = background(for: document.backgroundID)
        canvas.backgroundPadding = CGFloat(document.backgroundPadding)
        canvas.loadAnnotations(document.annotations.compactMap(decode))
        if let crop = document.cropRect { canvas.restoreCrop(crop, cut: document.cut) } else if let cut = document.cut { canvas.restoreCut(cut) }
        return canvas.renderFinalImage()
    }

    // MARK: - Encode

    static func makeDocument(
        annotations: [Annotation],
        background: CaptureBackground,
        padding: Double,
        crop: CGRect? = nil
    ) -> AnnotationDocument {
        AnnotationDocument(
            backgroundID: background.id,
            backgroundPadding: padding,
            annotations: annotations.compactMap(encode),
            crop: crop.map(rect)
        )
    }

    static func encode(_ annotation: Annotation) -> CodableAnnotation? {
        switch annotation {
        case let a as ArrowAnnotation:
            return CodableAnnotation(
                kind: .arrow, color: rgba(a.color), strokeWidth: Double(a.strokeWidth),
                start: point(a.startPoint), end: point(a.endPoint),
                mid: a.midPoint.map(point), headLength: Double(a.headLength)
            )
        case let l as LineAnnotation:
            return CodableAnnotation(
                kind: .line, color: rgba(l.color), strokeWidth: Double(l.strokeWidth),
                start: point(l.startPoint), end: point(l.endPoint)
            )
        case let r as RectangleAnnotation:
            return CodableAnnotation(
                kind: .rectangle, color: rgba(r.color), strokeWidth: Double(r.strokeWidth),
                bounds: rect(r.bounds), filled: r.filled
            )
        case let e as EllipseAnnotation:
            return CodableAnnotation(
                kind: .ellipse, color: rgba(e.color), strokeWidth: Double(e.strokeWidth),
                bounds: rect(e.bounds)
            )
        case let p as PenAnnotation:
            // A hundredth of a point is enough, and keeps the file small.
            return CodableAnnotation(
                kind: .pen, color: rgba(p.color), strokeWidth: Double(p.strokeWidth),
                points: p.points.flatMap { point($0).map { ($0 * 100).rounded() / 100 } },
                widths: p.widths?.map { (Double($0) * 100).rounded() / 100 }
            )
        case let t as TextAnnotation:
            return CodableAnnotation(
                kind: .text, color: rgba(t.color),
                bounds: rect(t.bounds), fontSize: Double(t.fontSize), text: t.text
            )
        case let b as BlurAnnotation:
            return CodableAnnotation(
                kind: .blur, color: b.isSolid ? rgba(b.color) : nil, bounds: rect(b.bounds), blurRadius: Double(b.blurRadius)
            )
        case let h as HighlightAnnotation:
            return CodableAnnotation(
                kind: .highlight, color: rgba(h.color), strokeWidth: Double(h.strokeWidth),
                bounds: rect(h.bounds)
            )
        case let s as SpotlightAnnotation:
            return CodableAnnotation(kind: .spotlight, bounds: rect(s.bounds), size: Double(s.radius))
        case let m as MagnifierAnnotation:
            return CodableAnnotation(kind: .magnifier, color: rgba(m.color), strokeWidth: Double(m.strokeWidth), bounds: rect(m.bounds), detail: rect(m.detail))
        case let n as NumberAnnotation:
            return CodableAnnotation(
                kind: .number, color: rgba(n.color),
                target: n.tailPoint.map(point),
                badgeCenter: point(CGPoint(x: n.badgeRect.midX, y: n.badgeRect.midY)),
                number: n.number, size: Double(n.badgeRect.width)
            )
        case let p as PointerAnnotation:
            return CodableAnnotation(kind: .pointer, target: point(p.tip), size: Double(p.size), shape: p.shape.rawValue)
        default:
            return nil // translation patches and any future generated types
        }
    }

    // MARK: - Decode

    static func decode(_ item: CodableAnnotation) -> Annotation? {
        switch item.kind {
        case .arrow:
            guard let s = cgPoint(item.start), let e = cgPoint(item.end) else { return nil }
            let arrow = ArrowAnnotation(
                start: s, end: e, color: color(item.color),
                strokeWidth: stroke(item.strokeWidth),
                headLength: item.headLength.map { CGFloat($0) } ?? 18
            )
            arrow.midPoint = cgPoint(item.mid)
            return arrow
        case .line:
            guard let s = cgPoint(item.start), let e = cgPoint(item.end) else { return nil }
            return LineAnnotation(start: s, end: e, color: color(item.color), strokeWidth: stroke(item.strokeWidth))
        case .rectangle:
            guard let b = cgRect(item.bounds) else { return nil }
            return RectangleAnnotation(bounds: b, color: color(item.color), strokeWidth: stroke(item.strokeWidth), filled: item.filled ?? false)
        case .ellipse:
            guard let b = cgRect(item.bounds) else { return nil }
            return EllipseAnnotation(bounds: b, color: color(item.color), strokeWidth: stroke(item.strokeWidth))
        case .pen:
            guard let all = item.points, all.count >= 2 else { return nil }
            let points = stride(from: 0, to: all.count - 1, by: 2).map { CGPoint(x: all[$0], y: all[$0 + 1]) }
            // The file could say anything.
            let widths = item.widths.map { $0.map { CGFloat($0.isFinite ? min(2, max(0.2, $0)) : 1) } }
            return PenAnnotation(points: points, color: color(item.color), strokeWidth: stroke(item.strokeWidth), widths: widths)
        case .text:
            guard let b = cgRect(item.bounds), let text = item.text else { return nil }
            return TextAnnotation(origin: b.origin, text: text, color: color(item.color), fontSize: item.fontSize.map { CGFloat($0) } ?? 16)
        case .blur:
            guard let b = cgRect(item.bounds) else { return nil }
            return BlurAnnotation(bounds: b, blurRadius: item.blurRadius.map { CGFloat($0) } ?? 10, color: item.color.map(color) ?? .clear)
        case .highlight:
            guard let b = cgRect(item.bounds) else { return nil }
            return HighlightAnnotation(bounds: b, color: color(item.color), strokeWidth: stroke(item.strokeWidth) == 0 ? 20 : stroke(item.strokeWidth))
        case .spotlight:
            guard let b = cgRect(item.bounds) else { return nil }
            return SpotlightAnnotation(bounds: b, radius: item.size.map { CGFloat($0) } ?? 8)
        case .magnifier:
            guard let b = cgRect(item.bounds), let d = cgRect(item.detail) else { return nil }
            return MagnifierAnnotation(detail: d, bounds: b, color: color(item.color), strokeWidth: stroke(item.strokeWidth))
        case .number:
            let badge = cgPoint(item.badgeCenter) ?? CGPoint(x: 100, y: 100)
            let target = cgPoint(item.target) ?? CGPoint(x: badge.x, y: badge.y - 32)
            return NumberAnnotation(target: target, badgeCenter: badge, number: item.number ?? 1, color: color(item.color), size: item.size.map { CGFloat($0) } ?? 28)
        case .pointer:
            guard let tip = cgPoint(item.target) else { return nil }
            return PointerAnnotation(tip: tip, shape: item.shape.flatMap(PointerAnnotation.Shape.init) ?? .arrow, size: item.size.map { CGFloat($0) } ?? PointerAnnotation.usual)
        }
    }

    static func background(for id: String) -> CaptureBackground {
        CaptureBackground.presets.first { $0.id == id } ?? .none
    }

    // MARK: - Primitive conversions

    static func rgba(_ c: NSColor) -> [Double] {
        let s = c.usingColorSpace(.sRGB) ?? c
        return [s.redComponent, s.greenComponent, s.blueComponent, s.alphaComponent].map(Double.init)
    }
    static func color(_ a: [Double]?) -> NSColor {
        guard let a, a.count == 4 else { return .systemRed }
        return NSColor(srgbRed: CGFloat(a[0]), green: CGFloat(a[1]), blue: CGFloat(a[2]), alpha: CGFloat(a[3]))
    }
    private static func stroke(_ v: Double?) -> CGFloat { v.map { CGFloat($0) } ?? 3 }

    private static func point(_ p: CGPoint) -> [Double] { [Double(p.x), Double(p.y)] }
    private static func cgPoint(_ a: [Double]?) -> CGPoint? {
        guard let a, a.count == 2 else { return nil }
        return CGPoint(x: a[0], y: a[1])
    }
    private static func rect(_ r: CGRect) -> [Double] {
        [Double(r.origin.x), Double(r.origin.y), Double(r.width), Double(r.height)]
    }
    private static func cgRect(_ a: [Double]?) -> CGRect? {
        guard let a, a.count == 4 else { return nil }
        return CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
    }
}
