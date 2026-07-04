import AppKit

enum ResizeHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case topCenter, bottomCenter, leftCenter, rightCenter
    // Point handles for line-based annotations
    case lineStart, lineEnd, curveMid
    // Drag up/down to change stroke width
    case strokeControl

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
        }
    }
}

enum AnnotationTool: String, CaseIterable, Identifiable {
    case arrow, line, rectangle, ellipse, text, blur, highlight, number

    var id: String { rawValue }

    var displayName: String {
        rawValue.capitalized
    }

    var icon: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .text: return "textformat"
        case .blur: return "aqi.medium"
        case .highlight: return "highlighter"
        case .number: return "number"
        }
    }
}

protocol Annotation: AnyObject {
    var id: UUID { get }
    var bounds: CGRect { get set }
    var color: NSColor { get set }
    var strokeWidth: CGFloat { get set }
    var isSelected: Bool { get set }
    /// Stroked annotations expose a drag-dot that adjusts their width.
    var supportsStrokeControl: Bool { get }

    func draw(in ctx: CGContext, imageSize: CGSize)
    func hitTest(_ point: CGPoint) -> Bool
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle?
    func drawHandles(in ctx: CGContext)
    func move(by delta: CGSize)
    func applyResize(handle: ResizeHandle, delta: CGSize)
    /// Snapshot of the geometry; invoking the returned closure restores it.
    func captureGeometry() -> () -> Void
    /// A fresh copy of this annotation (same style and geometry, new id).
    func duplicated() -> Annotation
}

extension Annotation {
    var supportsStrokeControl: Bool { false }

    /// The accent dot that adjusts stroke width, shown while selected.
    var strokeControlPoint: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.minY - 24)
    }

    func strokeControlHit(_ point: CGPoint) -> Bool {
        guard isSelected, supportsStrokeControl else { return false }
        let dot = strokeControlPoint
        return hypot(point.x - dot.x, point.y - dot.y) <= 9
    }

    /// Shared by every stroke-dot drag: up = thicker, down = thinner.
    func adjustStrokeWidth(by delta: CGSize) {
        strokeWidth = min(12, max(1, strokeWidth + delta.height / 4))
    }

    func drawStrokeControlDot(in ctx: CGContext) {
        guard isSelected, supportsStrokeControl else { return }
        let dot = strokeControlPoint
        let rect = CGRect(x: dot.x - 4, y: dot.y - 4, width: 8, height: 8)
        ctx.setFillColor(NSColor.controlAccentColor.cgColor)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.fillEllipse(in: rect)
        ctx.strokeEllipse(in: rect)
    }

    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        guard isSelected else { return nil }
        if strokeControlHit(point) { return .strokeControl }
        let handleSize: CGFloat = 8
        let handles = handleRects(handleSize: handleSize)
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

    func drawHandles(in ctx: CGContext) {
        guard isSelected else { return }
        let handleSize: CGFloat = 8
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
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
        case .lineStart, .lineEnd, .curveMid:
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
    var supportsStrokeControl: Bool { true }
    var startPoint: CGPoint
    var endPoint: CGPoint
    /// On-curve midpoint the arrow bends through; nil = straight.
    var midPoint: CGPoint?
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
        let offset = headLength * 0.75 + 10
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
    private func shaftSamples() -> [CGPoint] {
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
        let grabRadius: CGFloat = 9
        let handles: [(ResizeHandle, CGPoint)] = [
            (.lineStart, startPoint), (.lineEnd, endHandlePoint), (.curveMid, midHandlePoint),
        ]
        for (handle, p) in handles where hypot(point.x - p.x, point.y - p.y) <= grabRadius {
            return handle
        }
        return nil
    }

    func drawHandles(in ctx: CGContext) {
        drawStrokeControlDot(in: ctx)
        ctx.setLineWidth(1.5)
        for (handle, p) in [(ResizeHandle.lineStart, startPoint), (.lineEnd, endHandlePoint), (.curveMid, midHandlePoint)] {
            let rect = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
            // The curve handle reads as secondary: accent fill, white ring.
            if handle == .curveMid {
                ctx.setFillColor(NSColor.controlAccentColor.cgColor)
                ctx.setStrokeColor(NSColor.white.cgColor)
            } else {
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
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

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setFillColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)

            // The shaft stops short of the tip so its end cap tucks under the
            // head instead of poking out past it. On short arrows the head
            // scales down proportionally, so they read as small complete
            // arrows instead of floating heads.
            let shaftLength: CGFloat
            if controlPoint != nil {
                let samples = shaftSamples()
                var total: CGFloat = 0
                for i in 1..<samples.count {
                    total += hypot(samples[i].x - samples[i - 1].x, samples[i].y - samples[i - 1].y)
                }
                shaftLength = total
            } else {
                shaftLength = hypot(endPoint.x - startPoint.x, endPoint.y - startPoint.y)
            }
            let length = min(max(headLength, strokeWidth * 2.5), max(shaftLength * 0.55, 6))
            let trim = length * 0.75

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

            // Head follows the tangent at the tip.
            let tangentFrom = controlPoint ?? startPoint
            let angle = atan2(endPoint.y - tangentFrom.y, endPoint.x - tangentFrom.x)
            let headAngle: CGFloat = .pi / 6

            let p1 = CGPoint(
                x: endPoint.x - length * cos(angle - headAngle),
                y: endPoint.y - length * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: endPoint.x - length * cos(angle + headAngle),
                y: endPoint.y - length * sin(angle + headAngle)
            )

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
        let grabRadius: CGFloat = 9
        if hypot(point.x - startPoint.x, point.y - startPoint.y) <= grabRadius { return .lineStart }
        if hypot(point.x - endPoint.x, point.y - endPoint.y) <= grabRadius { return .lineEnd }
        return nil
    }

    func drawHandles(in ctx: CGContext) {
        drawStrokeControlDot(in: ctx)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
        for p in [startPoint, endPoint] {
            let rect = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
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
    var supportsStrokeControl: Bool { true }

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
    }

    func duplicated() -> Annotation {
        EllipseAnnotation(bounds: bounds, color: color, strokeWidth: strokeWidth)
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
    var text: String
    var fontSize: CGFloat

    init(origin: CGPoint, text: String, color: NSColor, fontSize: CGFloat = 16) {
        self.text = text
        self.color = color
        self.fontSize = fontSize
        self.strokeWidth = 0
        let attrs = Self.attributes(color: color, fontSize: fontSize)
        let size = (text as NSString).size(withAttributes: attrs)
        self.bounds = CGRect(origin: origin, size: CGSize(width: max(size.width, 20), height: max(size.height, 20)))
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs = Self.attributes(color: color, fontSize: fontSize)
        ctx.withAnnotationShadow {
            (text as NSString).draw(at: bounds.origin, withAttributes: attrs)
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
        case .lineStart, .lineEnd, .curveMid, .strokeControl:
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
        let attrs = Self.attributes(color: color, fontSize: fontSize)
        let size = (text as NSString).size(withAttributes: attrs)
        bounds.size = CGSize(width: max(size.width, 20), height: max(size.height, 20))
    }

    private static func attributes(color: NSColor, fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: color,
        ]
    }
}

// MARK: - Blur

final class BlurAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor = .clear
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var blurRadius: CGFloat

    init(bounds: CGRect, blurRadius: CGFloat = 10) {
        self.bounds = bounds
        self.blurRadius = blurRadius
    }

    func duplicated() -> Annotation {
        BlurAnnotation(bounds: bounds, blurRadius: blurRadius)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        // Blur is applied by the canvas view separately, we just draw a subtle indicator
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
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat = 20) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
    }

    func duplicated() -> Annotation {
        HighlightAnnotation(bounds: bounds, color: color, strokeWidth: strokeWidth)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.saveGState()
        ctx.setBlendMode(.multiply)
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
    var bounds: CGRect
    var color: NSColor          // text color
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var text: String
    var backgroundColor: NSColor
    /// The original text's point size and estimated weight: the translation
    /// mimics them instead of ballooning to fill the box.
    var preferredPointSize: CGFloat
    var weight: NSFont.Weight

    init(bounds: CGRect, text: String, textColor: NSColor, backgroundColor: NSColor,
         preferredPointSize: CGFloat = 14, weight: NSFont.Weight = .regular) {
        self.bounds = bounds
        self.text = text
        self.color = textColor
        self.backgroundColor = backgroundColor
        self.preferredPointSize = preferredPointSize
        self.weight = weight
    }

    func duplicated() -> Annotation {
        TranslationPatchAnnotation(
            bounds: bounds, text: text, textColor: color, backgroundColor: backgroundColor,
            preferredPointSize: preferredPointSize, weight: weight
        )
    }

    /// The original size when it fits; shrinks only on overflow.
    private func fittedAttributes() -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        func attributes(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            [
                .font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
        }
        func fits(_ size: CGFloat) -> Bool {
            let measured = (text as NSString).boundingRect(
                with: NSSize(width: bounds.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin],
                attributes: attributes(size)
            )
            return measured.height <= bounds.height + 2 && measured.width <= bounds.width + 1
        }

        if fits(preferredPointSize) {
            return attributes(preferredPointSize)
        }
        var low: CGFloat = 6
        var high = preferredPointSize
        while high - low > 0.5 {
            let mid = (low + high) / 2
            if fits(mid) { low = mid } else { high = mid }
        }
        return attributes(low)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.setFillColor(backgroundColor.cgColor)
        ctx.fill(bounds.insetBy(dx: -3, dy: -2))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs = fittedAttributes()
        let measured = (text as NSString).boundingRect(
            with: NSSize(width: bounds.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            attributes: attrs
        )
        let target = NSRect(
            x: bounds.minX,
            y: bounds.minY + max(0, (bounds.height - measured.height) / 2),
            width: bounds.width,
            height: min(bounds.height, measured.height)
        )
        (text as NSString).draw(in: target, withAttributes: attrs)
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
    init(target: CGPoint, badgeCenter: CGPoint, number: Int, color: NSColor) {
        self.number = number
        self.color = color
        let size: CGFloat = 28
        self.badgeBounds = CGRect(x: badgeCenter.x - size / 2, y: badgeCenter.y - size / 2, width: size, height: size)
        self.tailPoint = target
    }

    /// The badge circle in canvas coordinates (for placement collision checks).
    var badgeRect: CGRect { badgeBounds }

    func duplicated() -> Annotation {
        let copy = NumberAnnotation(
            target: tailPoint ?? CGPoint(x: badgeBounds.midX, y: badgeBounds.midY - 32),
            badgeCenter: CGPoint(x: badgeBounds.midX, y: badgeBounds.midY),
            number: number,
            color: color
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
        if let tail = tailPoint, hypot(point.x - tail.x, point.y - tail.y) <= 9 {
            return .lineEnd
        }
        return nil
    }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        guard handle == .lineEnd, let tail = tailPoint else { return }
        setTail(CGPoint(x: tail.x + delta.width, y: tail.y + delta.height))
    }

    func drawHandles(in ctx: CGContext) {
        guard let tail = tailPoint else { return }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
        let rect = CGRect(x: tail.x - 4, y: tail.y - 4, width: 8, height: 8)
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
                    let halfWidth: CGFloat = 5.5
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
            .font: NSFont.systemFont(ofSize: 16, weight: .bold),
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

extension CGContext {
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

private func distanceFromPointToLine(point: CGPoint, lineStart: CGPoint, lineEnd: CGPoint) -> CGFloat {
    let dx = lineEnd.x - lineStart.x
    let dy = lineEnd.y - lineStart.y
    let lengthSq = dx * dx + dy * dy
    guard lengthSq > 0 else { return hypot(point.x - lineStart.x, point.y - lineStart.y) }
    let t = max(0, min(1, ((point.x - lineStart.x) * dx + (point.y - lineStart.y) * dy) / lengthSq))
    let projX = lineStart.x + t * dx
    let projY = lineStart.y + t * dy
    return hypot(point.x - projX, point.y - projY)
}
