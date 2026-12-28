import AppKit

/// A line drawn by hand, or a dot. The points stay as they were drawn and
/// `bounds` says where and how large they are shown: a drawing that was made
/// very flat gets its shape back.
final class PenAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var supportsStrokeControl: Bool { true }

    /// How wide it is at each point, as a part of the thickness, when it was
    /// drawn with a pen that feels how hard it is pressed.
    let widths: [CGFloat]?
    private let widest: CGFloat
    private let drawn: [CGPoint]
    private let line: CGPath
    private let lineBounds: CGRect
    /// The pieces of `line`, each with the two points that bend it.
    private let pieces: [[CGPoint]]

    init(points: [CGPoint], color: NSColor, strokeWidth: CGFloat, widths: [CGFloat]? = nil) {
        drawn = points
        self.widths = widths.flatMap { $0.count == points.count ? $0 : nil }
        widest = self.widths?.max() ?? 1
        pieces = Self.curve(through: points)
        line = Self.path(from: points.first, pieces)
        lineBounds = points.count > 1 ? line.boundingBoxOfPath : CGRect(origin: points.first ?? .zero, size: .zero)
        bounds = lineBounds
        self.color = color
        self.strokeWidth = strokeWidth
    }

    var isDot: Bool { drawn.count < 2 }

    /// The points where they are shown.
    var points: [CGPoint] { drawn.map { $0.applying(placement) } }

    private var placement: CGAffineTransform {
        // A straight line has no width or no height to stretch.
        let x = lineBounds.width > 0.5 ? bounds.width / lineBounds.width : 1, y = lineBounds.height > 0.5 ? bounds.height / lineBounds.height : 1
        return CGAffineTransform(a: x, b: 0, c: 0, d: y, tx: bounds.midX - lineBounds.midX * x, ty: bounds.midY - lineBounds.midY * y)
    }

    /// The one a person makes on an i, a little wider than the line.
    private var dotRect: CGRect {
        let radius = strokeWidth * widest * 0.75
        return CGRect(x: bounds.midX - radius, y: bounds.midY - radius, width: radius * 2, height: radius * 2)
    }

    var inkBounds: CGRect { isDot ? dotRect : bounds.insetBy(dx: -reach, dy: -reach) }
    /// From the middle of the line to its edge, where it is widest.
    private var reach: CGFloat { strokeWidth * widest / 2 }

    /// Only the pieces near `rect` count: a line that gets longer stays the
    /// same everywhere else.
    func look(in rect: CGRect) -> Int? {
        guard inkBounds.intersects(rect) else { return nil }
        guard !isDot else { return Self.number(bounds, strokeWidth, color) }
        let placement = placement, near = rect.insetBy(dx: -reach, dy: -reach)
        var hasher = Hasher(), isThere = false
        for (index, piece) in pieces.enumerated() {
            let shown = piece.map { $0.applying(placement) }
            guard CGRect(around: shown).intersects(near) else { continue }
            isThere = true
            hasher.combine(shown)
            if let widths { hasher.combine(widths[index...index + 1]) }
        }
        return isThere ? Self.number(hasher.finalize(), strokeWidth, color) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            guard !isDot else {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: dotRect)
                return
            }
            if let widths {
                ctx.addPath(shape(widths, near: ctx.boundingBoxOfClipPath.insetBy(dx: -8 - reach, dy: -8 - reach)))
                ctx.setFillColor(color.cgColor)
                ctx.fillPath()
                return
            }
            var placement = placement
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(line.copy(using: &placement) ?? line)
            ctx.strokePath()
        }
    }

    /// The outline of a line that is not equally wide everywhere: a round spot
    /// every little way, and what lies between two of them. All of it turns the
    /// same way, or it would have holes where it crosses itself. Only what is
    /// near is made: this happens for every step of the pen.
    private func shape(_ widths: [CGFloat], near: CGRect) -> CGPath {
        let path = CGMutablePath(), placement = placement
        func spot(_ center: CGPoint, _ radius: CGFloat) {
            path.move(to: CGPoint(x: center.x + radius, y: center.y))
            path.addArc(center: center, radius: radius, startAngle: 0, endAngle: -2 * .pi, clockwise: true)
            path.closeSubpath()
        }
        for (index, piece) in pieces.enumerated() {
            let p = piece.map { $0.applying(placement) }
            guard CGRect(around: p).intersects(near) else { continue }
            let from = widths[index] * strokeWidth / 2, to = widths[index + 1] * strokeWidth / 2
            let steps = min(12, max(2, Int((hypot(p[3].x - p[0].x, p[3].y - p[0].y) / 2).rounded(.up))))
            var last = p[0], lastRadius = from
            spot(last, lastRadius)
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps), u = 1 - t
                let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                let next = CGPoint(x: a * p[0].x + b * p[1].x + c * p[2].x + d * p[3].x, y: a * p[0].y + b * p[1].y + c * p[2].y + d * p[3].y)
                let radius = from + (to - from) * t, length = hypot(next.x - last.x, next.y - last.y)
                if length > 0.001 {
                    let x = -(next.y - last.y) / length, y = (next.x - last.x) / length
                    path.addLines(between: [
                        CGPoint(x: last.x + x * lastRadius, y: last.y + y * lastRadius), CGPoint(x: next.x + x * radius, y: next.y + y * radius),
                        CGPoint(x: next.x - x * radius, y: next.y - y * radius), CGPoint(x: last.x - x * lastRadius, y: last.y - y * lastRadius),
                    ])
                    path.closeSubpath()
                }
                spot(next, radius)
                (last, lastRadius) = (next, radius)
            }
        }
        return path
    }

    // MARK: - Pointer

    func hitTest(_ point: CGPoint) -> Bool { distance(to: point) < max(8, strokeWidth * 2) }

    /// For somebody who is writing: the dot of an i must not pick up the i.
    func isOnInk(_ point: CGPoint) -> Bool { distance(to: point) < strokeWidth / 2 + 2 }

    func isRubbed(_ point: CGPoint, _ reach: CGFloat) -> Bool { distance(to: point) < self.reach + reach }

    private func distance(to point: CGPoint) -> CGFloat {
        let points = points
        guard points.count > 1 else { return hypot(point.x - bounds.midX, point.y - bounds.midY) }
        return zip(points, points.dropFirst()).map { distanceFromPointToLine(point: point, lineStart: $0, lineEnd: $1) }.min() ?? .infinity
    }

    /// Four corners around the ink. Something small has none, or there would
    /// be no place left to move it by.
    private var corners: [(ResizeHandle, CGPoint)] {
        guard max(bounds.width, bounds.height) >= 24 else { return [] }
        let frame = inkBounds.insetBy(dx: -6, dy: -6)
        return [
            (.topLeft, CGPoint(x: frame.minX, y: frame.minY)), (.topRight, CGPoint(x: frame.maxX, y: frame.minY)),
            (.bottomLeft, CGPoint(x: frame.minX, y: frame.maxY)), (.bottomRight, CGPoint(x: frame.maxX, y: frame.maxY)),
        ]
    }

    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        guard isSelected else { return nil }
        if strokeControlHit(point) { return .strokeControl }
        return corners.first { abs($0.1.x - point.x) <= 5 * ResizeHandle.unit * ResizeHandle.reach && abs($0.1.y - point.y) <= 5 * ResizeHandle.unit * ResizeHandle.reach }?.0
    }

    var handleSpots: [CGRect] {
        guard isSelected else { return [] }
        let frame = inkBounds.insetBy(dx: -6, dy: -6)
        return frame.edges(2 * ResizeHandle.unit) + corners.map { ResizeHandle.spot($0.1) } + strokeControlSpot
    }

    func drawHandles(in ctx: CGContext) {
        guard isSelected else { return }
        // Its corners are empty, so a thin line shows what they belong to.
        ctx.strokeThinFrame(inkBounds.insetBy(dx: -6, dy: -6), radius: 4, alpha: 0.45, unit: ResizeHandle.unit)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        for (_, corner) in corners {
            let rect = ResizeHandle.spot(corner)
            ctx.fillEllipse(in: rect)
            ctx.strokeEllipse(in: rect)
        }
        drawStrokeControlDot(in: ctx)
    }

    func duplicated() -> Annotation { PenAnnotation(points: points, color: color, strokeWidth: strokeWidth, widths: widths) }

    // MARK: - Smooth lines

    /// Takes the shaking out of a hand (and the steps out of whole pixels),
    /// but moves no point further than `reach`: a sharp turn stays one.
    static func steadied(_ points: [CGPoint], reach: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var result = points
        for _ in 0..<3 {
            let before = result
            for i in 1..<points.count - 1 {
                let x = (before[i - 1].x + before[i].x * 2 + before[i + 1].x) / 4 - points[i].x
                let y = (before[i - 1].y + before[i].y * 2 + before[i + 1].y) / 4 - points[i].y
                let part = min(1, reach / max(hypot(x, y), 0.001))
                result[i] = CGPoint(x: points[i].x + x * part, y: points[i].y + y * part)
            }
        }
        return result
    }

    /// A line through all points without corners (Catmull-Rom). The roots are
    /// for points that are not evenly far apart: without them the line makes
    /// loops where a hand slows down.
    private static func curve(through points: [CGPoint]) -> [[CGPoint]] {
        func root(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y).squareRoot() }
        return (1..<max(1, points.count)).map { i in
            let start = points[i - 1], end = points[i]
            let before = i > 1 ? points[i - 2] : start, after = i + 1 < points.count ? points[i + 1] : end
            let a = root(before, start), b = root(start, end), c = root(end, after)
            func control(_ from: CGPoint, _ outer: CGPoint, _ inner: CGPoint, _ d: CGFloat) -> CGPoint {
                guard d > 0.001, b > 0.001 else { return from }
                let own = 2 * d * d + 3 * d * b + b * b, all = 3 * d * (d + b)
                return CGPoint(x: (d * d * inner.x - b * b * outer.x + own * from.x) / all, y: (d * d * inner.y - b * b * outer.y + own * from.y) / all)
            }
            return [start, control(start, before, end, a), control(end, after, start, c), end]
        }
    }

    private static func path(from first: CGPoint?, _ pieces: [[CGPoint]]) -> CGPath {
        let path = CGMutablePath()
        guard let first else { return path }
        path.move(to: first)
        for piece in pieces { path.addCurve(to: piece[3], control1: piece[1], control2: piece[2]) }
        return path
    }
}
