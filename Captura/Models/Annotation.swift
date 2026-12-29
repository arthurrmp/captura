import AppKit

enum ResizeHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case topCenter, bottomCenter, leftCenter, rightCenter
    // Point handles for line-based annotations
    case lineStart, lineEnd, curveMid
    // Drag up/down to change stroke width
    case strokeControl
    /// What a magnifier shows. Drag it to show something else.
    case detail

    /// One point of a handle on the canvas. Pictures and films are shown smaller than they
    /// are, and what people take hold of must not shrink with them. The canvas sets it
    /// before it draws or asks.
    nonisolated(unsafe) static var unit: CGFloat = 1
    /// How much further than it looks it can be taken hold of. For a pen.
    nonisolated(unsafe) static var reach: CGFloat = 1
    /// Where it can be taken hold of. There is nothing beside a film.
    nonisolated(unsafe) static var room = CGRect.infinite
    /// How large one is.
    static let dot: CGFloat = 10
    static func spot(_ center: CGPoint) -> CGRect { CGRect(x: center.x - dot / 2 * unit, y: center.y - dot / 2 * unit, width: dot * unit, height: dot * unit) }

    /// Case names describe rect coordinates (minY = "top"), but the canvas is
    /// unflipped, so minY is visually the BOTTOM, cursors map to what the
    /// user sees.
    var cursor: NSCursor {
        switch self {
        case .topLeft: return .frameResize(position: .bottomLeft, directions: .all)
        case .topRight: return .frameResize(position: .bottomRight, directions: .all)
        case .bottomLeft: return .frameResize(position: .topLeft, directions: .all)
        case .bottomRight: return .frameResize(position: .topRight, directions: .all)
        case .topCenter: return .frameResize(position: .bottom, directions: .all)
        case .bottomCenter: return .frameResize(position: .top, directions: .all)
        case .leftCenter: return .frameResize(position: .left, directions: .all)
        case .rightCenter: return .frameResize(position: .right, directions: .all)
        case .lineStart, .lineEnd, .curveMid: return .crosshair
        case .strokeControl: return .resizeUpDown
        case .detail: return .openHand
        }
    }
}

enum AnnotationTool: String, CaseIterable, Identifiable {
    case arrow, line, rectangle, ellipse, pen, text, blur, highlight, spotlight, magnifier, number, pointer

    /// A video has the zoom for details.
    static let forVideo = allCases.filter { $0 != .magnifier }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .arrow: String(localized: "Arrow")
        case .line: String(localized: "Line")
        case .rectangle: String(localized: "Rectangle")
        case .ellipse: String(localized: "Ellipse")
        case .pen: String(localized: "Pen")
        case .text: String(localized: "Text")
        case .blur: String(localized: "Blur")
        case .highlight: String(localized: "Highlight")
        case .spotlight: String(localized: "Spotlight")
        case .magnifier: String(localized: "Magnifier")
        case .number: String(localized: "Number")
        case .pointer: String(localized: "Pointer")
        }
    }

    var icon: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .pen: return "scribble"
        case .text: return "textformat"
        case .blur: return "aqi.medium"
        case .highlight: return "highlighter"
        case .spotlight: return "circle.square.fill"
        case .magnifier: return "plus.magnifyingglass"
        case .number: return "1.circle"
        case .pointer: return "cursorarrow.click"
        }
    }
}

protocol Annotation: AnyObject {
    var id: UUID { get }
    var bounds: CGRect { get set }
    var color: NSColor { get set }
    var strokeWidth: CGFloat { get set }
    var isSelected: Bool { get set }
    /// Only in a video: from when to when it is there, in seconds. Nil: always.
    var time: ClosedRange<Double>? { get set }
    /// Stroked annotations expose a drag-dot that adjusts their width.
    var supportsStrokeControl: Bool { get }
    /// Everything that is painted, without the soft shadow.
    var inkBounds: CGRect { get }

    func draw(in ctx: CGContext, imageSize: CGSize)
    /// A number for how it looks inside `rect`: another one whenever `draw`
    /// would paint something else there. Nil where it paints nothing. The canvas
    /// only repaints where this changes.
    func look(in rect: CGRect) -> Int?
    func hitTest(_ point: CGPoint) -> Bool
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle?
    func drawHandles(in ctx: CGContext)
    /// Where `drawHandles` paints.
    var handleSpots: [CGRect] { get }
    func move(by delta: CGSize)
    /// The same with the hand. Only a magnifier makes a difference.
    func carry(by delta: CGSize)
    func applyResize(handle: ResizeHandle, delta: CGSize)
    /// Snapshot of the geometry; invoking the returned closure restores it.
    func captureGeometry() -> () -> Void
    /// A fresh copy of this annotation (same style and geometry, new id).
    func duplicated() -> Annotation
}

extension Annotation {
    var supportsStrokeControl: Bool { false }
    var inkBounds: CGRect { bounds.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2) }

    /// For `look`.
    static func number<each Part: Hashable>(_ parts: repeat each Part) -> Int {
        var hasher = Hasher()
        repeat hasher.combine(each parts)
        return hasher.finalize()
    }

    /// The same mark once more, with its time.
    func copied() -> Annotation {
        let copy = duplicated()
        copy.time = time
        return copy
    }

    /// The tool that makes this kind of mark.
    var tool: AnnotationTool? {
        switch self {
        case is ArrowAnnotation: .arrow
        case is LineAnnotation: .line
        case is RectangleAnnotation: .rectangle
        case is EllipseAnnotation: .ellipse
        case is PenAnnotation: .pen
        case is TextAnnotation: .text
        case is BlurAnnotation: .blur
        case is HighlightAnnotation: .highlight
        case is SpotlightAnnotation: .spotlight
        case is MagnifierAnnotation: .magnifier
        case is NumberAnnotation: .number
        case is PointerAnnotation: .pointer
        default: nil
        }
    }

    /// Covers, highlights and lights belong to what is in the picture: they end at
    /// its edge and never make it larger.
    var staysInPicture: Bool { self is BlurAnnotation || self is HighlightAnnotation || self is SpotlightAnnotation || self is MagnifierAnnotation }

    /// The edge of the picture cuts it off, and it never makes the picture larger. A
    /// pointer too, as on a screen.
    var endsAtEdge: Bool { staysInPicture || self is PointerAnnotation }

    /// Covers have a choice of their own, a light and a pointer have none.
    var takesColor: Bool { !(self is BlurAnnotation || self is SpotlightAnnotation || self is PointerAnnotation) }

    /// Painted as a part of the picture, and not on it.
    var isInPaper: Bool { self is BlurAnnotation || self is TranslationPatchAnnotation || self is SpotlightAnnotation }

    /// The accent dot that adjusts stroke width, shown while selected.
    var strokeControlPoint: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.minY - 24 * ResizeHandle.unit)
    }

    func strokeControlHit(_ point: CGPoint) -> Bool {
        guard isSelected, supportsStrokeControl else { return false }
        let dot = strokeControlPoint
        return hypot(point.x - dot.x, point.y - dot.y) <= 9 * ResizeHandle.unit * ResizeHandle.reach
    }

    /// Shared by every stroke-dot drag: up = thicker, down = thinner. The
    /// canvas knows the thickest one, which depends on the picture.
    func adjustStrokeWidth(by delta: CGSize) {
        strokeWidth = max(1, strokeWidth + delta.height / 4)
    }

    func drawStrokeControlDot(in ctx: CGContext) {
        guard isSelected, supportsStrokeControl else { return }
        let dot = strokeControlPoint
        let rect = ResizeHandle.spot(dot)
        ctx.setFillColor(Design.handle)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        ctx.fillEllipse(in: rect)
        ctx.strokeEllipse(in: rect)
    }

    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        guard isSelected else { return nil }
        if strokeControlHit(point) { return .strokeControl }
        let handles = handleRects(handleSize: ResizeHandle.dot * ResizeHandle.unit * ResizeHandle.reach)
        for (handle, rect) in handles {
            if rect.contains(point) { return handle }
        }
        return nil
    }

    func handleRects(handleSize: CGFloat = 8) -> [(ResizeHandle, CGRect)] {
        let half = handleSize / 2
        let b = bounds
        return [
            (.topLeft, CGRect(x: b.minX - half, y: b.minY - half, width: handleSize, height: handleSize)),
            (.topRight, CGRect(x: b.maxX - half, y: b.minY - half, width: handleSize, height: handleSize)),
            (.bottomLeft, CGRect(x: b.minX - half, y: b.maxY - half, width: handleSize, height: handleSize)),
            (.bottomRight, CGRect(x: b.maxX - half, y: b.maxY - half, width: handleSize, height: handleSize)),
            (.topCenter, CGRect(x: b.midX - half, y: b.minY - half, width: handleSize, height: handleSize)),
            (.bottomCenter, CGRect(x: b.midX - half, y: b.maxY - half, width: handleSize, height: handleSize)),
            (.leftCenter, CGRect(x: b.minX - half, y: b.midY - half, width: handleSize, height: handleSize)),
            (.rightCenter, CGRect(x: b.maxX - half, y: b.midY - half, width: handleSize, height: handleSize)),
        ]
    }

    var handleSpots: [CGRect] { isSelected ? handleRects(handleSize: ResizeHandle.dot * ResizeHandle.unit).map(\.1) + strokeControlSpot : [] }

    /// The dot for the width, when it is there.
    var strokeControlSpot: [CGRect] { isSelected && supportsStrokeControl ? [ResizeHandle.spot(strokeControlPoint)] : [] }

    func drawHandles(in ctx: CGContext) {
        guard isSelected else { return }
        let handleSize = ResizeHandle.dot * ResizeHandle.unit
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        for (_, rect) in handleRects(handleSize: handleSize) {
            ctx.fillEllipse(in: rect)
            ctx.strokeEllipse(in: rect)
        }
        drawStrokeControlDot(in: ctx)
    }

    func move(by delta: CGSize) {
        bounds.origin.x += delta.width
        bounds.origin.y += delta.height
    }

    func carry(by delta: CGSize) { move(by: delta) }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        var b = bounds
        switch handle {
        case .topLeft:
            b.origin.x += delta.width; b.origin.y += delta.height
            b.size.width -= delta.width; b.size.height -= delta.height
        case .topRight:
            b.origin.y += delta.height
            b.size.width += delta.width; b.size.height -= delta.height
        case .bottomLeft:
            b.origin.x += delta.width
            b.size.width -= delta.width; b.size.height += delta.height
        case .bottomRight:
            b.size.width += delta.width; b.size.height += delta.height
        case .topCenter:
            b.origin.y += delta.height; b.size.height -= delta.height
        case .bottomCenter:
            b.size.height += delta.height
        case .leftCenter:
            b.origin.x += delta.width; b.size.width -= delta.width
        case .rightCenter:
            b.size.width += delta.width
        case .strokeControl:
            adjustStrokeWidth(by: delta)
            return
        case .lineStart, .lineEnd, .curveMid, .detail:
            break
        }
        // Keep size positive when a handle is dragged past the opposite edge.
        bounds = b.standardized
    }

    func captureGeometry() -> () -> Void {
        let saved = bounds
        let savedStroke = strokeWidth
        return { [weak self] in
            self?.bounds = saved
            self?.strokeWidth = savedStroke
        }
    }
}

// MARK: - Arrow

final class ArrowAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var supportsStrokeControl: Bool { true }
    var startPoint: CGPoint
    var endPoint: CGPoint
    /// On-curve midpoint the arrow bends through; nil = straight.
    var midPoint: CGPoint? { didSet { updateBounds() } }
    var headLength: CGFloat

    init(start: CGPoint, end: CGPoint, color: NSColor, strokeWidth: CGFloat, headLength: CGFloat = 18) {
        self.startPoint = start
        self.endPoint = end
        self.color = color
        self.strokeWidth = strokeWidth
        self.headLength = headLength
        self.bounds = .zero
        updateBounds()
    }

    private var midHandlePoint: CGPoint {
        midPoint ?? CGPoint(x: (startPoint.x + endPoint.x) / 2, y: (startPoint.y + endPoint.y) / 2)
    }

    /// The end handle sits past the tip along the tangent so it never covers
    /// the arrowhead.
    private var endHandlePoint: CGPoint {
        let from = controlPoint ?? startPoint
        let dx = endPoint.x - from.x
        let dy = endPoint.y - from.y
        let length = max(hypot(dx, dy), 0.001)
        let offset = headLength * 0.75 + 10 * ResizeHandle.unit
        return CGPoint(x: endPoint.x + dx / length * offset, y: endPoint.y + dy / length * offset)
    }

    /// Quadratic Bézier control point that makes the curve pass through midPoint.
    private var controlPoint: CGPoint? {
        guard let mid = midPoint else { return nil }
        return CGPoint(
            x: 2 * mid.x - (startPoint.x + endPoint.x) / 2,
            y: 2 * mid.y - (startPoint.y + endPoint.y) / 2
        )
    }

    /// Points along the (possibly curved) shaft, used for hit testing and bounds.
    func shaftSamples() -> [CGPoint] {
        guard let control = controlPoint else { return [startPoint, endPoint] }
        return stride(from: 0.0, through: 1.0, by: 1.0 / 24).map { t in
            let u = 1 - t
            return CGPoint(
                x: u * u * startPoint.x + 2 * u * t * control.x + t * t * endPoint.x,
                y: u * u * startPoint.y + 2 * u * t * control.y + t * t * endPoint.y
            )
        }
    }

    private func updateBounds() {
        let points = shaftSamples()
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let minX = xs.min() ?? 0
        let maxX = xs.max() ?? 0
        let minY = ys.min() ?? 0
        let maxY = ys.max() ?? 0
        bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    func move(by delta: CGSize) {
        startPoint.x += delta.width; startPoint.y += delta.height
        endPoint.x += delta.width; endPoint.y += delta.height
        if let mid = midPoint {
            midPoint = CGPoint(x: mid.x + delta.width, y: mid.y + delta.height)
        }
        updateBounds()
    }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        switch handle {
        case .strokeControl:
            adjustStrokeWidth(by: delta)
            return
        case .lineStart:
            startPoint.x += delta.width; startPoint.y += delta.height
        case .lineEnd:
            endPoint.x += delta.width; endPoint.y += delta.height
        case .curveMid:
            let current = midHandlePoint
            let proposed = CGPoint(x: current.x + delta.width, y: current.y + delta.height)
            // Snap back to a straight arrow when dragged onto the line.
            if distanceFromPointToLine(point: proposed, lineStart: startPoint, lineEnd: endPoint) < 3 {
                midPoint = nil
            } else {
                midPoint = proposed
            }
        default:
            break
        }
        updateBounds()
    }

    // Arrow handles are always live (no selection required).
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        if strokeControlHit(point) { return .strokeControl }
        let grabRadius = 9 * ResizeHandle.unit * ResizeHandle.reach
        let handles: [(ResizeHandle, CGPoint)] = [
            (.lineStart, startPoint), (.lineEnd, endHandlePoint), (.curveMid, midHandlePoint),
        ]
        for (handle, p) in handles where hypot(point.x - p.x, point.y - p.y) <= grabRadius {
            return handle
        }
        return nil
    }

    var handleSpots: [CGRect] { [startPoint, endHandlePoint, midHandlePoint].map(ResizeHandle.spot) + strokeControlSpot }

    func drawHandles(in ctx: CGContext) {
        drawStrokeControlDot(in: ctx)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        for (handle, p) in [(ResizeHandle.lineStart, startPoint), (.lineEnd, endHandlePoint), (.curveMid, midHandlePoint)] {
            let rect = ResizeHandle.spot(p)
            // The curve handle reads as secondary: accent fill, white ring.
            if handle == .curveMid {
                ctx.setFillColor(Design.handle)
                ctx.setStrokeColor(NSColor.white.cgColor)
            } else {
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.setStrokeColor(Design.handle)
            }
            ctx.fillEllipse(in: rect)
            ctx.strokeEllipse(in: rect)
        }
    }

    func duplicated() -> Annotation {
        let copy = ArrowAnnotation(start: startPoint, end: endPoint, color: color, strokeWidth: strokeWidth, headLength: headLength)
        copy.midPoint = midPoint
        return copy
    }

    func captureGeometry() -> () -> Void {
        let start = startPoint, end = endPoint, mid = midPoint, head = headLength, stroke = strokeWidth
        return { [weak self] in
            guard let self else { return }
            startPoint = start
            endPoint = end
            midPoint = mid
            headLength = head
            strokeWidth = stroke
            updateBounds()
        }
    }

    private var shaftLength: CGFloat {
        let samples = shaftSamples()
        return zip(samples, samples.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// On short arrows the head scales down proportionally, so they read as
    /// small complete arrows instead of floating heads.
    private var drawnHeadLength: CGFloat {
        min(max(headLength, strokeWidth * 2.5), max(shaftLength * 0.55, 6))
    }

    /// The two back corners of the head, which follows the tangent at the tip.
    private var headCorners: (CGPoint, CGPoint) {
        let from = controlPoint ?? startPoint, length = drawnHeadLength
        let angle = atan2(endPoint.y - from.y, endPoint.x - from.x), headAngle: CGFloat = .pi / 6
        func corner(_ angle: CGFloat) -> CGPoint {
            CGPoint(x: endPoint.x - length * cos(angle), y: endPoint.y - length * sin(angle))
        }
        return (corner(angle - headAngle), corner(angle + headAngle))
    }

    var inkBounds: CGRect {
        let corners = headCorners
        return [corners.0, corners.1, endPoint].reduce(bounds.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
    }

    func look(in rect: CGRect) -> Int? {
        let samples = shaftSamples(), corners = headCorners
        // The steps along a curve cut its bends a little.
        let near = rect.insetBy(dx: -strokeWidth / 2 - shaftSlack, dy: -strokeWidth / 2 - shaftSlack)
        guard zip(samples, samples.dropFirst()).contains(where: { near.isCrossed(from: $0, to: $1) })
            || CGRect(around: [corners.0, corners.1, endPoint]).intersects(rect) else { return nil }
        return Self.number(startPoint, endPoint, midPoint, headLength, strokeWidth, color)
    }

    private var shaftSlack: CGFloat { midPoint == nil ? 0 : 1 + max(bounds.width, bounds.height) / 500 }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setFillColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)

            // The shaft stops short of the tip so its end cap tucks under the
            // head instead of poking out past it.
            let trim = drawnHeadLength * 0.75

            ctx.move(to: startPoint)
            if let control = controlPoint {
                // Trim the quad curve by arc length: split at t where the
                // remaining tail is about `trim` long.
                let samples = shaftSamples()
                var total: CGFloat = 0
                var lengths: [CGFloat] = [0]
                for i in 1..<samples.count {
                    total += hypot(samples[i].x - samples[i - 1].x, samples[i].y - samples[i - 1].y)
                    lengths.append(total)
                }
                let target = max(total - trim, total * 0.15)
                var t: CGFloat = 1
                for i in 1..<lengths.count where lengths[i] >= target {
                    let segment = lengths[i] - lengths[i - 1]
                    let within = segment > 0 ? (target - lengths[i - 1]) / segment : 0
                    t = (CGFloat(i - 1) + within) / CGFloat(samples.count - 1)
                    break
                }
                // De Casteljau split of the quad curve at t: keep [0, t].
                let c1 = CGPoint(
                    x: startPoint.x + t * (control.x - startPoint.x),
                    y: startPoint.y + t * (control.y - startPoint.y)
                )
                let c2 = CGPoint(
                    x: control.x + t * (endPoint.x - control.x),
                    y: control.y + t * (endPoint.y - control.y)
                )
                let trimmedEnd = CGPoint(
                    x: c1.x + t * (c2.x - c1.x),
                    y: c1.y + t * (c2.y - c1.y)
                )
                ctx.addQuadCurve(to: trimmedEnd, control: c1)
            } else {
                let dx = endPoint.x - startPoint.x
                let dy = endPoint.y - startPoint.y
                let safeLength = max(shaftLength, 0.001)
                let effectiveTrim = min(trim, safeLength * 0.85)
                ctx.addLine(to: CGPoint(
                    x: endPoint.x - dx / safeLength * effectiveTrim,
                    y: endPoint.y - dy / safeLength * effectiveTrim
                ))
            }
            ctx.strokePath()

            let (p1, p2) = headCorners
            ctx.move(to: endPoint)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()
        }
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let threshold: CGFloat = max(8, strokeWidth * 2)
        let samples = shaftSamples()
        for i in 0..<(samples.count - 1) {
            if distanceFromPointToLine(point: point, lineStart: samples[i], lineEnd: samples[i + 1]) < threshold {
                return true
            }
        }
        return false
    }
}

// MARK: - Line

final class LineAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var supportsStrokeControl: Bool { true }
    var startPoint: CGPoint
    var endPoint: CGPoint

    init(start: CGPoint, end: CGPoint, color: NSColor, strokeWidth: CGFloat) {
        self.startPoint = start
        self.endPoint = end
        self.color = color
        self.strokeWidth = strokeWidth
        self.bounds = .zero
        updateBounds()
    }

    private func updateBounds() {
        bounds = CGRect(
            x: min(startPoint.x, endPoint.x), y: min(startPoint.y, endPoint.y),
            width: abs(endPoint.x - startPoint.x), height: abs(endPoint.y - startPoint.y)
        )
    }

    func move(by delta: CGSize) {
        startPoint.x += delta.width; startPoint.y += delta.height
        endPoint.x += delta.width; endPoint.y += delta.height
        updateBounds()
    }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        switch handle {
        case .strokeControl:
            adjustStrokeWidth(by: delta)
            return
        case .lineStart:
            startPoint.x += delta.width; startPoint.y += delta.height
        case .lineEnd:
            endPoint.x += delta.width; endPoint.y += delta.height
        default:
            break
        }
        updateBounds()
    }

    // Line handles are always live (no selection required).
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        if strokeControlHit(point) { return .strokeControl }
        let grabRadius = 9 * ResizeHandle.unit * ResizeHandle.reach
        if hypot(point.x - startPoint.x, point.y - startPoint.y) <= grabRadius { return .lineStart }
        if hypot(point.x - endPoint.x, point.y - endPoint.y) <= grabRadius { return .lineEnd }
        return nil
    }

    var handleSpots: [CGRect] { [startPoint, endPoint].map(ResizeHandle.spot) + strokeControlSpot }

    func drawHandles(in ctx: CGContext) {
        drawStrokeControlDot(in: ctx)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        for p in [startPoint, endPoint] {
            let rect = ResizeHandle.spot(p)
            ctx.fillEllipse(in: rect)
            ctx.strokeEllipse(in: rect)
        }
    }

    func duplicated() -> Annotation {
        LineAnnotation(start: startPoint, end: endPoint, color: color, strokeWidth: strokeWidth)
    }

    func captureGeometry() -> () -> Void {
        let start = startPoint, end = endPoint, stroke = strokeWidth
        return { [weak self] in
            guard let self else { return }
            startPoint = start
            endPoint = end
            strokeWidth = stroke
            updateBounds()
        }
    }

    func look(in rect: CGRect) -> Int? {
        rect.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2).isCrossed(from: startPoint, to: endPoint) ? Self.number(startPoint, endPoint, strokeWidth, color) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.move(to: startPoint)
            ctx.addLine(to: endPoint)
            ctx.strokePath()
        }
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let lineThreshold: CGFloat = max(8, strokeWidth * 2)
        return distanceFromPointToLine(point: point, lineStart: startPoint, lineEnd: endPoint) < lineThreshold
    }
}

// MARK: - Rectangle

final class RectangleAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var supportsStrokeControl: Bool { true }
    var filled: Bool

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat, filled: Bool = false) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
        self.filled = filled
    }

    func duplicated() -> Annotation {
        RectangleAnnotation(bounds: bounds, color: color, strokeWidth: strokeWidth, filled: filled)
    }

    func look(in rect: CGRect) -> Int? {
        let near = rect.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2)
        guard bounds.intersects(near), filled || !bounds.contains(near) else { return nil }
        // Sides that are further away do not matter here.
        return Self.number(bounds.intersection(near), strokeWidth, color, filled)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        if filled {
            ctx.setFillColor(color.withAlphaComponent(0.3).cgColor)
            ctx.fill(bounds)
        }
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.stroke(bounds)
        }
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let expanded = bounds.insetBy(dx: -max(8, strokeWidth), dy: -max(8, strokeWidth))
        let inner = bounds.insetBy(dx: max(8, strokeWidth), dy: max(8, strokeWidth))
        return expanded.contains(point) && (filled || !inner.contains(point))
    }
}

// MARK: - Ellipse

final class EllipseAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var supportsStrokeControl: Bool { true }

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
    }

    func duplicated() -> Annotation {
        EllipseAnnotation(bounds: bounds, color: color, strokeWidth: strokeWidth)
    }

    func look(in rect: CGRect) -> Int? {
        let near = rect.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2)
        guard bounds.intersects(near) else { return nil }
        // Inside of the line there is nothing.
        let isInside = [near.minX, near.maxX].allSatisfy { x in [near.minY, near.maxY].allSatisfy { y in
            hypot((x - bounds.midX) / max(bounds.width / 2, 0.001), (y - bounds.midY) / max(bounds.height / 2, 0.001)) < 1
        } }
        return isInside ? nil : Self.number(bounds, strokeWidth, color)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.strokeEllipse(in: bounds)
        }
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let expanded = bounds.insetBy(dx: -max(8, strokeWidth), dy: -max(8, strokeWidth))
        return expanded.contains(point)
    }
}

// MARK: - Text

final class TextAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    var text: String
    var fontSize: CGFloat

    init(origin: CGPoint, text: String, color: NSColor, fontSize: CGFloat = 16) {
        self.text = text
        self.color = color
        self.fontSize = fontSize
        self.strokeWidth = 0
        let size = Self.size(of: text, fontSize: fontSize)
        self.bounds = CGRect(origin: origin, size: CGSize(width: max(size.width, 20), height: max(size.height, 20)))
    }

    func look(in rect: CGRect) -> Int? {
        // Some letters reach over the edge of their line.
        bounds.insetBy(dx: -fontSize / 2, dy: -fontSize / 2).intersects(rect) ? Self.number(bounds, text, fontSize, color) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs = Self.attributes(color: color, fontSize: fontSize)
        ctx.withAnnotationShadow {
            // The top line stays where it is when more lines are typed.
            (text as NSString).draw(with: CGRect(origin: bounds.origin, size: Self.size(of: text, fontSize: fontSize)), options: .usesLineFragmentOrigin, attributes: attrs)
        }
    }

    func hitTest(_ point: CGPoint) -> Bool {
        bounds.insetBy(dx: -4, dy: -4).contains(point)
    }

    func duplicated() -> Annotation {
        TextAnnotation(origin: bounds.origin, text: text, color: color, fontSize: fontSize)
    }

    /// Resizing text scales the font (the box always hugs the text), keeping
    /// the corner opposite the dragged handle anchored.
    func applyResize(handle: ResizeHandle, delta: CGSize) {
        let old = bounds
        var target = old
        switch handle {
        case .topLeft:
            target.origin.x += delta.width; target.origin.y += delta.height
            target.size.width -= delta.width; target.size.height -= delta.height
        case .topRight:
            target.origin.y += delta.height
            target.size.width += delta.width; target.size.height -= delta.height
        case .bottomLeft:
            target.origin.x += delta.width
            target.size.width -= delta.width; target.size.height += delta.height
        case .bottomRight:
            target.size.width += delta.width; target.size.height += delta.height
        case .topCenter:
            target.origin.y += delta.height; target.size.height -= delta.height
        case .bottomCenter:
            target.size.height += delta.height
        case .leftCenter:
            target.origin.x += delta.width; target.size.width -= delta.width
        case .rightCenter:
            target.size.width += delta.width
        case .lineStart, .lineEnd, .curveMid, .strokeControl, .detail:
            return
        }
        target = target.standardized

        let usesWidth = handle == .leftCenter || handle == .rightCenter
        let ratio = usesWidth
            ? target.width / max(old.width, 1)
            : target.height / max(old.height, 1)
        fontSize = min(max(fontSize * ratio, 8), 288)
        updateSize()

        // Anchor the corner opposite the dragged handle.
        var origin = old.origin
        switch handle {
        case .topLeft, .leftCenter, .topCenter:
            origin = CGPoint(x: old.maxX - bounds.width, y: old.maxY - bounds.height)
        case .topRight:
            origin = CGPoint(x: old.minX, y: old.maxY - bounds.height)
        case .bottomLeft:
            origin = CGPoint(x: old.maxX - bounds.width, y: old.minY)
        default:
            origin = old.origin
        }
        bounds.origin = origin
    }

    func captureGeometry() -> () -> Void {
        let savedBounds = bounds
        let savedFontSize = fontSize
        return { [weak self] in
            guard let self else { return }
            bounds = savedBounds
            fontSize = savedFontSize
        }
    }

    func updateSize() {
        let size = Self.size(of: text, fontSize: fontSize)
        bounds.size = CGSize(width: max(size.width, 20), height: max(size.height, 20))
    }

    /// The room for `text`. The empty line after a line break counts.
    static func size(of text: String, fontSize: CGFloat) -> CGSize {
        let whole = text.isEmpty || text.hasSuffix("\n") ? text + " " : text
        let size = (whole as NSString).size(withAttributes: attributes(color: .black, fontSize: fontSize))
        // Rounded up, or the last word can move to a line of its own.
        return CGSize(width: size.width.rounded(.up) + 1, height: size.height)
    }

    static func font(ofSize size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .medium) }

    private static func attributes(color: NSColor, fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        [
            .font: font(ofSize: fontSize),
            .foregroundColor: color,
        ]
    }
}

// MARK: - Blur

/// A cover: blurred, or solid when it has a color. A solid one has nothing of
/// the picture in it, so that is the one for secrets.
final class BlurAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    /// `.clear` for a blur.
    var color: NSColor
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var time: ClosedRange<Double>?
    var blurRadius: CGFloat

    init(bounds: CGRect, blurRadius: CGFloat = 10, color: NSColor = .clear) {
        self.bounds = bounds
        self.blurRadius = blurRadius
        self.color = color
    }

    var isSolid: Bool { color.alphaComponent > 0 }

    /// Side of the blurred blocks, in points. Large areas cover large letters,
    /// and those stay readable in small blocks. Never less than what was saved:
    /// opening an old picture must not make its covers weaker.
    var blockSize: CGFloat {
        max(10, blurRadius, min(bounds.width, bounds.height) * 0.4)
    }

    func duplicated() -> Annotation {
        BlurAnnotation(bounds: bounds, blurRadius: blurRadius, color: color)
    }

    /// Of the cover itself.
    func look(in rect: CGRect) -> Int? {
        guard bounds.insetBy(dx: -1, dy: -1).intersects(rect) else { return nil }
        // The blocks go with the whole area.
        return isSolid ? Self.number(bounds.intersection(rect), color) : Self.number(bounds, blurRadius)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        // The canvas draws the cover itself; this only marks its edge while drawing it.
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.4).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.stroke(bounds)
        ctx.setLineDash(phase: 0, lengths: [])
    }

    func hitTest(_ point: CGPoint) -> Bool {
        bounds.contains(point)
    }

}

// MARK: - Highlight

final class HighlightAnnotation: Annotation {
    /// Darker than this, from 0 to 1, a page counts as dark.
    static let dark = 0.4

    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat = 20) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
    }

    func duplicated() -> Annotation {
        HighlightAnnotation(bounds: bounds, color: color, strokeWidth: strokeWidth)
    }

    func look(in rect: CGRect) -> Int? {
        bounds.intersects(rect) ? Self.number(bounds.intersection(rect), color) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) { draw(in: ctx, isOnDark: false) }

    /// On paper a marker takes light away, so black letters stay black. On a dark
    /// page nothing would be left of it: there it gives light, and white letters
    /// stay white.
    func draw(in ctx: CGContext, isOnDark: Bool) {
        ctx.saveGState()
        ctx.setBlendMode(isOnDark ? .screen : .multiply)
        ctx.setFillColor(color.withAlphaComponent(0.4).cgColor)
        ctx.fill(bounds)
        ctx.restoreGState()
    }

    func hitTest(_ point: CGPoint) -> Bool {
        bounds.contains(point)
    }
}

// MARK: - Translation patch

/// A translated paragraph painted over the original text: background fill in
/// the sampled surrounding color, translated text auto-fitted to the region.
final class TranslationPatchAnnotation: Annotation {
    let id = UUID()
    var color: NSColor          // ink color
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var time: ClosedRange<Double>?
    var text: String
    /// The original's measured face and layout: the translation is typeset
    /// in the matched design (sans/serif/mono), size, weight and slant, on
    /// the same line grid, with the same alignment, instead of ballooning to
    /// fill the box.
    var pointSize: CGFloat
    var weight: NSFont.Weight
    var design: NSFontDescriptor.SystemDesign
    var isItalic: Bool
    var alignment: NSTextAlignment
    var linePitch: CGFloat
    /// Measured baseline of the top line (canvas y); nil = box-center.
    var firstBaselineY: CGFloat?
    /// Original line boxes (top first). Preferred erase: the reconstructed
    /// background patch (transparent off-ink, so untouched pixels survive
    /// byte-identical); fallback: the sampled gradient fill.
    private(set) var eraseStrips: [EraseStrip]

    private var paragraphRect: CGRect

    /// Moving/resizing the patch carries the strips and the type scale along.
    var bounds: CGRect {
        get { paragraphRect }
        set {
            let old = paragraphRect
            paragraphRect = newValue
            guard old.width > 0.01, old.height > 0.01 else { return }
            let sx = newValue.width / old.width
            let sy = newValue.height / old.height
            eraseStrips = eraseStrips.map { strip in
                var moved = strip
                func scale(_ r: CGRect) -> CGRect {
                    CGRect(
                        x: newValue.minX + (r.minX - old.minX) * sx,
                        y: newValue.minY + (r.minY - old.minY) * sy,
                        width: r.width * sx,
                        height: r.height * sy
                    )
                }
                moved.rect = scale(strip.rect)
                moved.patchRect = scale(strip.patchRect)
                return moved
            }
            linePitch *= sy
            pointSize *= sy
            if let baseline = firstBaselineY {
                firstBaselineY = newValue.minY + (baseline - old.minY) * sy
            }
        }
    }

    init(bounds: CGRect, text: String, typography: ParagraphTypography) {
        self.paragraphRect = bounds
        self.text = text
        self.color = typography.textColor
        self.pointSize = typography.pointSize
        self.weight = typography.weight
        self.design = typography.design
        self.isItalic = typography.isItalic
        self.alignment = typography.alignment
        self.linePitch = max(typography.linePitch, 4)
        self.firstBaselineY = typography.firstBaselineY
        self.eraseStrips = typography.eraseStrips
    }

    func duplicated() -> Annotation {
        let typography = ParagraphTypography(
            pointSize: pointSize, weight: weight, design: design, isItalic: isItalic,
            textColor: color, alignment: alignment, linePitch: linePitch,
            firstBaselineY: firstBaselineY, eraseStrips: eraseStrips
        )
        return TranslationPatchAnnotation(bounds: bounds, text: text, typography: typography)
    }

    private func font(ofSize size: CGFloat) -> NSFont {
        TranslationTypography.resolveFont(size: size, weight: weight, design: design, italic: isItalic)
    }

    /// Finding the size takes a while, so it is kept until something changes.
    /// The canvas asks for it before it paints on several threads.
    func fit() {
        if fitted?.look != own { fitted = (own, fittedLayout()) }
    }
    private var fitted: (look: Int, layout: (attributes: [NSAttributedString.Key: Any], target: NSRect))?
    private var own: Int { Self.number(id, paragraphRect, text, color, pointSize, linePitch) }

    /// Text layout in three preference tiers: the original size on the
    /// original line grid; a slightly smaller size still on the grid; and
    /// only for extreme overflow, tighter ungridded lines.
    private func fittedLayout() -> (attributes: [NSAttributedString.Key: Any], target: NSRect) {
        let topLine = eraseStrips.first?.rect ?? paragraphRect

        func attributes(size: CGFloat, gridLocked: Bool) -> [NSAttributedString.Key: Any] {
            let style = NSMutableParagraphStyle()
            style.alignment = alignment
            style.lineBreakMode = .byWordWrapping
            if gridLocked {
                style.minimumLineHeight = linePitch
                style.maximumLineHeight = linePitch
            }
            return [
                .font: font(ofSize: size),
                .foregroundColor: color,
                .paragraphStyle: style,
            ]
        }

        /// Anchored so the first rendered baseline lands on the measured
        /// baseline when we have one (baseline sits `|descender|` above the
        /// fragment bottom); otherwise the first line's glyphs center on the
        /// original first line box.
        func target(size: CGFloat, gridLocked: Bool) -> NSRect {
            let font = font(ofSize: size)
            let fragment = gridLocked ? linePitch : font.ascender - font.descender + font.leading
            let top: CGFloat
            if let baseline = firstBaselineY {
                top = baseline + fragment + font.descender
            } else {
                top = topLine.midY + fragment + font.descender - font.capHeight / 2
            }
            let bottom = paragraphRect.minY - max(4, linePitch * 0.4)
            return NSRect(
                x: paragraphRect.minX,
                y: bottom,
                width: paragraphRect.width,
                height: max(fragment, top - bottom)
            )
        }

        func fits(size: CGFloat, gridLocked: Bool) -> Bool {
            let rect = target(size: size, gridLocked: gridLocked)
            let measured = (text as NSString).boundingRect(
                with: NSSize(width: rect.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin],
                attributes: attributes(size: size, gridLocked: gridLocked)
            )
            return measured.height <= rect.height + 0.5 && measured.width <= rect.width + 1.5
        }

        func layout(size: CGFloat, gridLocked: Bool) -> (attributes: [NSAttributedString.Key: Any], target: NSRect) {
            (attributes(size: size, gridLocked: gridLocked), target(size: size, gridLocked: gridLocked))
        }
        func search(low: CGFloat, high: CGFloat, gridLocked: Bool) -> CGFloat {
            var low = low, high = high
            while high - low > 0.4 {
                let mid = (low + high) / 2
                if fits(size: mid, gridLocked: gridLocked) { low = mid } else { high = mid }
            }
            return low
        }

        if fits(size: pointSize, gridLocked: true) {
            return layout(size: pointSize, gridLocked: true)
        }
        let floorSize = pointSize * 0.72
        if fits(size: floorSize, gridLocked: true) {
            return layout(size: search(low: floorSize, high: pointSize, gridLocked: true), gridLocked: true)
        }
        return layout(size: search(low: 6, high: pointSize, gridLocked: false), gridLocked: false)
    }

    func look(in rect: CGRect) -> Int? {
        // Its text can go on a little below the original.
        let area = eraseStrips.reduce(paragraphRect) { $0.union($1.rect.insetBy(dx: -$1.rect.height, dy: -$1.rect.height)).union($1.patchRect) }
        guard area.insetBy(dx: -max(8, linePitch), dy: -max(8, linePitch)).intersects(rect) else { return nil }
        return own
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        for strip in eraseStrips {
            // Mask-keyed reconstruction: only the glyph ink is repainted,
            // every other pixel of the neighborhood shows through untouched.
            if let patch = strip.patch {
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(patch, in: strip.patchRect)
                ctx.restoreGState()
                continue
            }
            let pad = strip.rect.insetBy(
                dx: -max(2, strip.rect.height * 0.16),
                dy: -max(2, strip.rect.height * 0.12)
            )
            let path = CGPath(
                roundedRect: pad,
                cornerWidth: min(3, pad.height * 0.15),
                cornerHeight: min(3, pad.height * 0.15),
                transform: nil
            )
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            if let gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: [strip.top.cgColor, strip.bottom.cgColor] as CFArray,
                locations: [0, 1]
            ) {
                // Strip padding sits outside the sampled band; extend the end
                // colors across it.
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: pad.midX, y: strip.rect.maxY),
                    end: CGPoint(x: pad.midX, y: strip.rect.minY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            } else {
                ctx.setFillColor(strip.top.cgColor)
                ctx.fill(pad)
            }
            ctx.restoreGState()
        }
        guard !text.isEmpty else { return }

        let layout = fitted.flatMap { $0.look == own ? $0.layout : nil } ?? fittedLayout()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = nsCtx
        (text as NSString).draw(in: layout.target, withAttributes: layout.attributes)
        NSGraphicsContext.current = previous
    }

    func hitTest(_ point: CGPoint) -> Bool {
        bounds.insetBy(dx: -4, dy: -4).contains(point)
    }
}

// MARK: - Number

final class NumberAnnotation: Annotation {
    let id = UUID()
    var color: NSColor
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var time: ClosedRange<Double>?
    var number: Int
    /// Optional leader line pointing from the badge to a target (created by
    /// dragging while placing; drag the end back onto the badge to remove).
    private(set) var tailPoint: CGPoint?

    private var badgeBounds: CGRect

    /// Badge plus tail, so clamping and export growth account for both.
    /// Setting shifts everything (resizing a badge is not a thing).
    var bounds: CGRect {
        get {
            guard let tail = tailPoint else { return badgeBounds }
            return badgeBounds.union(CGRect(x: tail.x - 2, y: tail.y - 2, width: 4, height: 4))
        }
        set {
            let delta = CGSize(
                width: newValue.origin.x - bounds.origin.x,
                height: newValue.origin.y - bounds.origin.y
            )
            move(by: delta)
        }
    }

    private var badgeCenter: CGPoint {
        CGPoint(x: badgeBounds.midX, y: badgeBounds.midY)
    }

    private var radius: CGFloat { badgeBounds.width / 2 }

    /// The click point is the TARGET: the balloon's pointer anchors there
    /// and the badge floats at `badgeCenter` (auto-placed by the canvas).
    init(target: CGPoint, badgeCenter: CGPoint, number: Int, color: NSColor, size: CGFloat = 28) {
        self.number = number
        self.color = color
        self.badgeBounds = CGRect(x: badgeCenter.x - size / 2, y: badgeCenter.y - size / 2, width: size, height: size)
        self.tailPoint = target
    }

    var inkBounds: CGRect {
        tailPoint.map { badgeBounds.union(CGRect(origin: $0, size: .zero)) } ?? badgeBounds
    }

    func grow(by factor: CGFloat) {
        let more = badgeBounds.width * (factor - 1) / 2
        badgeBounds = badgeBounds.insetBy(dx: -more, dy: -more)
    }

    /// The badge circle in canvas coordinates (for placement collision checks).
    var badgeRect: CGRect { badgeBounds }

    func duplicated() -> Annotation {
        let copy = NumberAnnotation(
            target: tailPoint ?? CGPoint(x: badgeBounds.midX, y: badgeBounds.midY - 32),
            badgeCenter: CGPoint(x: badgeBounds.midX, y: badgeBounds.midY),
            number: number,
            color: color,
            size: badgeBounds.width
        )
        return copy
    }

    /// Repositions the badge while the tail stays anchored on the target.
    func moveBadge(to center: CGPoint) {
        badgeBounds.origin = CGPoint(x: center.x - radius, y: center.y - radius)
    }

    func move(by delta: CGSize) {
        badgeBounds.origin.x += delta.width
        badgeBounds.origin.y += delta.height
        if let tail = tailPoint {
            tailPoint = CGPoint(x: tail.x + delta.width, y: tail.y + delta.height)
        }
    }

    /// Re-aims the tail. Numbers always keep their target indicator.
    func setTail(_ point: CGPoint) {
        tailPoint = point
    }

    // The tail end is a live handle, like arrow endpoints.
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        if let tail = tailPoint, hypot(point.x - tail.x, point.y - tail.y) <= 9 * ResizeHandle.unit * ResizeHandle.reach {
            return .lineEnd
        }
        return nil
    }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        guard handle == .lineEnd, let tail = tailPoint else { return }
        setTail(CGPoint(x: tail.x + delta.width, y: tail.y + delta.height))
    }

    var handleSpots: [CGRect] { tailPoint.map { [ResizeHandle.spot($0)] } ?? [] }

    func drawHandles(in ctx: CGContext) {
        guard let tail = tailPoint else { return }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        let rect = ResizeHandle.spot(tail)
        ctx.fillEllipse(in: rect)
        ctx.strokeEllipse(in: rect)
    }

    func captureGeometry() -> () -> Void {
        let badge = badgeBounds
        let tail = tailPoint
        return { [weak self] in
            guard let self else { return }
            badgeBounds = badge
            tailPoint = tail
        }
    }

    func look(in rect: CGRect) -> Int? {
        bounds.intersects(rect) ? Self.number(badgeBounds, tailPoint, number, color) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            if let tail = tailPoint {
                let dx = tail.x - badgeCenter.x
                let dy = tail.y - badgeCenter.y
                let distance = max(hypot(dx, dy), 0.001)
                // Balloon pointer: a tapered triangle from the badge edge
                // to the exact target point.
                if distance > radius + 2 {
                    let ux = dx / distance, uy = dy / distance
                    let px = -uy, py = ux
                    let base = CGPoint(
                        x: badgeCenter.x + ux * (radius - 2),
                        y: badgeCenter.y + uy * (radius - 2)
                    )
                    let halfWidth = radius * 5.5 / 14
                    ctx.setFillColor(color.cgColor)
                    ctx.move(to: CGPoint(x: base.x + px * halfWidth, y: base.y + py * halfWidth))
                    ctx.addLine(to: tail)
                    ctx.addLine(to: CGPoint(x: base.x - px * halfWidth, y: base.y - py * halfWidth))
                    ctx.closePath()
                    ctx.fillPath()
                }
            }
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: badgeBounds)
        }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let text = "\(number)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: badgeBounds.width * 16 / 28, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let textPoint = CGPoint(
            x: badgeBounds.midX - size.width / 2,
            y: badgeBounds.midY - size.height / 2
        )
        (text as NSString).draw(at: textPoint, withAttributes: attrs)
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let dx = point.x - badgeCenter.x
        let dy = point.y - badgeCenter.y
        if dx * dx + dy * dy <= radius * radius { return true }
        if let tail = tailPoint {
            return distanceFromPointToLine(point: point, lineStart: badgeCenter, lineEnd: tail) < 8
        }
        return false
    }
}

// MARK: - Utilities

extension CGRect {
    init(around points: [CGPoint]) {
        self = points.dropFirst().reduce(CGRect(origin: points.first ?? .zero, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Its four sides, `width` wide in both directions.
    func edges(_ width: CGFloat) -> [CGRect] {
        [
            CGRect(x: minX - width, y: minY - width, width: self.width + 2 * width, height: 2 * width),
            CGRect(x: minX - width, y: maxY - width, width: self.width + 2 * width, height: 2 * width),
            CGRect(x: minX - width, y: minY - width, width: 2 * width, height: height + 2 * width),
            CGRect(x: maxX - width, y: minY - width, width: 2 * width, height: height + 2 * width),
        ]
    }

    /// True when some of the line between two points is in here.
    func isCrossed(from start: CGPoint, to end: CGPoint) -> Bool {
        var first: CGFloat = 0, last: CGFloat = 1
        for (from, way, low, high) in [(start.x, end.x - start.x, minX, maxX), (start.y, end.y - start.y, minY, maxY)] {
            if way == 0 {
                if from < low || from > high { return false }
                continue
            }
            let a = (low - from) / way, b = (high - from) / way
            first = max(first, min(a, b))
            last = min(last, max(a, b))
        }
        return first <= last
    }
}

extension CGContext {
    /// A dark line with a light one beside it: one of them can be seen on any
    /// picture, and the other one does not get in the way.
    func strokeThinFrame(_ rect: CGRect, radius: CGFloat, alpha: CGFloat, unit: CGFloat = 1) {
        for (color, outset) in [(Design.hex(0x17181B, alpha), 0), (NSColor.white.withAlphaComponent(alpha + 0.2), 1)] as [(NSColor, CGFloat)] {
            let line = rect.insetBy(dx: -outset * unit, dy: -outset * unit), radius = min(radius * unit, line.width / 2, line.height / 2)
            addPath(CGPath(roundedRect: line, cornerWidth: radius, cornerHeight: radius, transform: nil))
            setStrokeColor(color.cgColor)
            setLineWidth(unit)
            strokePath()
        }
    }

    /// Draws with a soft drop shadow so annotations read on any background.
    func withAnnotationShadow(_ body: () -> Void) {
        saveGState()
        setShadow(
            offset: CGSize(width: 0, height: -1.5),
            blur: 4,
            color: NSColor.black.withAlphaComponent(0.35).cgColor
        )
        body()
        restoreGState()
    }
}

func distanceFromPointToLine(point: CGPoint, lineStart: CGPoint, lineEnd: CGPoint) -> CGFloat {
    let dx = lineEnd.x - lineStart.x
    let dy = lineEnd.y - lineStart.y
    let lengthSq = dx * dx + dy * dy
    guard lengthSq > 0 else { return hypot(point.x - lineStart.x, point.y - lineStart.y) }
    let t = max(0, min(1, ((point.x - lineStart.x) * dx + (point.y - lineStart.y) * dy) / lengthSq))
    let projX = lineStart.x + t * dx
    let projY = lineStart.y + t * dy
    return hypot(point.x - projX, point.y - projY)
}
