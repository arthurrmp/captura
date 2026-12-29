import AppKit

/// "Click here": the pointer of a Mac, with its tip exactly on a place. Drawn by Captura,
/// because the ones of macOS are small pictures and this one can be large.
final class PointerAnnotation: Annotation {
    enum Shape: String, Codable, CaseIterable {
        case arrow, hand

        var name: LocalizedStringResource { self == .arrow ? "Arrow" : "Hand" }
    }

    let id = UUID()
    /// Where it points, and what stays when its size changes.
    private(set) var tip: CGPoint
    /// How many times as large as on a screen.
    private(set) var size: CGFloat
    var shape: Shape
    /// It has none: people know it in black and white.
    var color = NSColor.clear
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var time: ClosedRange<Double>?

    /// At first. A small picture shows a button or two, and there it is as large as on
    /// the screen. A large one is seen from further away, and nobody would find it.
    static func first(in picture: CGSize) -> CGFloat { 1 + min(picture.width, picture.height) / 450 }
    private static let sizes: ClosedRange<CGFloat> = 0.8...40

    init(tip: CGPoint, shape: Shape, size: CGFloat) {
        (self.tip, self.shape) = (tip, shape)
        self.size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, size))
    }

    func duplicated() -> Annotation { PointerAnnotation(tip: tip, shape: shape, size: size) }

    // MARK: Its place

    /// Setting it moves the pointer: only `grow` changes its size.
    var bounds: CGRect {
        get { Self.box(of: shape, size: size).offsetBy(dx: tip.x, dy: tip.y) }
        set { move(by: CGSize(width: newValue.minX - bounds.minX, height: newValue.minY - bounds.minY)) }
    }

    /// With the tip at zero, and up as in the canvas.
    static func box(of shape: Shape, size: CGFloat) -> CGRect {
        let own = PointerShape.of(shape).box
        return CGRect(x: own.minX * size, y: -own.maxY * size, width: own.width * size, height: own.height * size)
    }

    func move(by delta: CGSize) { tip = CGPoint(x: tip.x + delta.width, y: tip.y + delta.height) }
    func point(at place: CGPoint) { tip = place }
    func grow(by factor: CGFloat) { size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, size * factor)) }

    func hitTest(_ point: CGPoint) -> Bool { bounds.insetBy(dx: -3 * ResizeHandle.unit, dy: -3 * ResizeHandle.unit).contains(point) }

    func captureGeometry() -> () -> Void {
        let saved = (tip, size)
        return { [weak self] in
            guard let self else { return }
            (tip, size) = saved
        }
    }

    // MARK: Handles

    /// One, on the end away from the tip: more of them would hide it.
    private var end: CGPoint {
        let own = PointerShape.of(shape).end, way = CGSize(width: own.x * size, height: -own.y * size), room = ResizeHandle.room
        guard !room.isInfinite else { return CGPoint(x: tip.x + way.width, y: tip.y + way.height) }
        // Where the edge cuts the pointer off, it is on the part that is left.
        let edge = 6 * ResizeHandle.unit, share = min(1, max(0, (room.maxX - edge - tip.x) / way.width), max(0, (tip.y - room.minY - edge) / -way.height))
        let least = min(1, 16 * ResizeHandle.unit / hypot(way.width, way.height))
        return CGPoint(x: tip.x + way.width * max(least, share), y: tip.y + way.height * max(least, share))
    }

    var handleSpots: [CGRect] { isSelected ? [ResizeHandle.spot(end)] : [] }

    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        // `minY` is what people see below.
        isSelected && hypot(point.x - end.x, point.y - end.y) <= 9 * ResizeHandle.unit * ResizeHandle.reach ? .topRight : nil
    }

    func drawHandles(in ctx: CGContext) {
        guard let spot = handleSpots.first else { return }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        ctx.fillEllipse(in: spot)
        ctx.strokeEllipse(in: spot)
    }

    /// `pull` does it.
    func applyResize(handle: ResizeHandle, delta: CGSize) {}

    /// As far as the hand is from the tip now, and was when it took hold. Step by step the
    /// two would come apart at the smallest and the largest size.
    func pull(from start: CGPoint, to point: CGPoint, before: CGFloat) {
        let own = PointerShape.of(shape).end, length = hypot(own.x, own.y)
        func far(_ point: CGPoint) -> CGFloat { ((point.x - tip.x) * own.x - (point.y - tip.y) * own.y) / length }
        size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, before * far(point) / max(1, far(start))))
    }

    // MARK: Drawing

    func look(in rect: CGRect) -> Int? { bounds.insetBy(dx: -8, dy: -8).intersects(rect) ? Self.number(tip, size, shape) : nil }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        let own = PointerShape.of(shape)
        ctx.withAnnotationShadow {
            ctx.translateBy(x: tip.x, y: tip.y)
            ctx.scaleBy(x: size, y: -size)
            // One shadow for all of it.
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            own.draw(in: ctx)
            ctx.endTransparencyLayer()
        }
    }
}

/// The two pointers as lines, in points of a screen and down from the tip.
struct PointerShape: @unchecked Sendable {
    /// Everything that is painted.
    let box: CGRect
    /// On its edge, away from the tip.
    let end: CGPoint
    private let body: CGPath
    /// Lines on the hand, and the round ends of the spaces between its fingers.
    private let lines: CGPath?, spaces: CGPath?
    private let isDark: Bool
    private static let edge: CGFloat = 1

    static func of(_ shape: PointerAnnotation.Shape) -> PointerShape { shape == .arrow ? arrow : hand }

    private init(_ body: CGPath, end: CGPoint, lines: CGPath? = nil, spaces: CGPath? = nil, isDark: Bool) {
        (self.body, self.end, self.lines, self.spaces, self.isDark) = (body, end, lines, spaces, isDark)
        box = body.boundingBoxOfPath.insetBy(dx: -Self.edge, dy: -Self.edge)
    }

    /// `ctx` counts down here.
    func draw(in ctx: CGContext) {
        let light = CGColor(gray: 1, alpha: 1), dark = CGColor(gray: 0, alpha: 1)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(2 * Self.edge)
        ctx.setStrokeColor(isDark ? light : dark)
        ctx.addPath(body)
        ctx.strokePath()
        ctx.setFillColor(isDark ? dark : light)
        ctx.addPath(body)
        ctx.fillPath()
        guard let lines, let spaces else { return }
        ctx.setLineCap(.round)
        ctx.setLineWidth(0.7)
        ctx.setStrokeColor(CGColor(gray: 0.62, alpha: 1))
        ctx.addPath(lines)
        ctx.strokePath()
        ctx.setFillColor(dark)
        ctx.addPath(spaces)
        ctx.fillPath()
    }

    private static let arrow: PointerShape = {
        let corners: [(CGFloat, CGFloat, CGFloat)] = [
            (0, 0, 0.3), (0, 12.1, 0.6), (2.95, 9.45, 0.05), (5.05, 14.95, 1.18), (7.3, 14.05, 1.18), (5.1, 8.85, 0.05), (9.15, 8.85, 0.6),
        ]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 4))
        for index in 1...corners.count {
            let (x, y, radius) = corners[index % corners.count], next = corners[(index + 1) % corners.count]
            path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: next.0, y: next.1), radius: radius)
        }
        path.closeSubpath()
        return PointerShape(path, end: CGPoint(x: 7, y: 15.4), isDark: true)
    }()

    private static let hand: PointerShape = {
        func finger(_ from: (CGFloat, CGFloat), _ to: (CGFloat, CGFloat), _ width: CGFloat) -> CGPath {
            let line = CGMutablePath()
            line.move(to: CGPoint(x: from.0, y: from.1))
            line.addLine(to: CGPoint(x: to.0, y: to.1))
            return line.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1)
        }
        let palm = CGMutablePath()
        palm.move(to: CGPoint(x: 1.6, y: 8.3))
        palm.addLine(to: CGPoint(x: 10.65, y: 8.3))
        palm.addLine(to: CGPoint(x: 10.65, y: 11.4))
        palm.addCurve(to: CGPoint(x: 5.0, y: 17.6), control1: CGPoint(x: 10.65, y: 15.2), control2: CGPoint(x: 8.4, y: 17.6))
        palm.addCurve(to: CGPoint(x: -1.0, y: 14.2), control1: CGPoint(x: 2.3, y: 17.6), control2: CGPoint(x: 0.6, y: 16.2))
        palm.addLine(to: CGPoint(x: -4.12, y: 9.94))
        palm.addLine(to: CGPoint(x: -3.3, y: 9.3))
        palm.addLine(to: CGPoint(x: 1.6, y: 13))
        palm.closeSubpath()
        let fingers = [
            finger((0.1, 0.95), (1.62, 12), 2.1), finger((4.0, 6.3), (4.0, 11), 2.1), finger((6.95, 6.8), (6.95, 11), 2.1),
            finger((9.65, 7.9), (9.65, 11), 2.0), finger((-3.3, 9.3), (1.0, 13.2), 2.08),
        ]
        let lines = CGMutablePath()
        for x in [3.7, 5.75, 7.8] as [CGFloat] {
            lines.move(to: CGPoint(x: x, y: 10.8))
            lines.addLine(to: CGPoint(x: x, y: 14.1))
        }
        let spaces = CGMutablePath()
        for (x, width) in [(2.57, 0.8), (5.475, 0.85), (8.32, 0.66)] as [(CGFloat, CGFloat)] {
            spaces.addEllipse(in: CGRect(x: x - width / 2, y: 8.3 - width / 2, width: width, height: width))
        }
        return PointerShape(fingers.reduce(palm) { $0.union($1) }, end: CGPoint(x: 9.8, y: 16.6), lines: lines, spaces: spaces, isDark: false)
    }()
}
