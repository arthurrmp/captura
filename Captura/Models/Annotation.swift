import AppKit

enum ResizeHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case topCenter, bottomCenter, leftCenter, rightCenter
    // Point handles for line-based annotations
    case lineStart, lineEnd, curveMid

    var cursor: NSCursor {
        switch self {
        case .topLeft, .bottomRight: return .crosshair
        case .topRight, .bottomLeft: return .crosshair
        case .topCenter, .bottomCenter: return .resizeUpDown
        case .leftCenter, .rightCenter: return .resizeLeftRight
        case .lineStart, .lineEnd, .curveMid: return .crosshair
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

    func draw(in ctx: CGContext, imageSize: CGSize)
    func hitTest(_ point: CGPoint) -> Bool
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle?
    func drawHandles(in ctx: CGContext)
    func move(by delta: CGSize)
    func applyResize(handle: ResizeHandle, delta: CGSize)
    /// Snapshot of the geometry; invoking the returned closure restores it.
    func captureGeometry() -> () -> Void
}

extension Annotation {
    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        guard isSelected else { return nil }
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
        case .lineStart, .lineEnd, .curveMid:
            break
        }
        // Keep size positive when a handle is dragged past the opposite edge.
        bounds = b.standardized
    }

    func captureGeometry() -> () -> Void {
        let saved = bounds
        return { [weak self] in self?.bounds = saved }
    }
}

// MARK: - Arrow

final class ArrowAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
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

    func captureGeometry() -> () -> Void {
        let start = startPoint, end = endPoint, mid = midPoint, head = headLength
        return { [weak self] in
            guard let self else { return }
            startPoint = start
            endPoint = end
            midPoint = mid
            headLength = head
            updateBounds()
        }
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setStrokeColor(color.cgColor)
            ctx.setFillColor(color.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)

            ctx.move(to: startPoint)
            if let control = controlPoint {
                ctx.addQuadCurve(to: endPoint, control: control)
            } else {
                ctx.addLine(to: endPoint)
            }
            ctx.strokePath()

            // Head follows the tangent at the tip.
            let tangentFrom = controlPoint ?? startPoint
            let angle = atan2(endPoint.y - tangentFrom.y, endPoint.x - tangentFrom.x)
            let length = max(headLength, strokeWidth * 2.5)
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
        let grabRadius: CGFloat = 9
        if hypot(point.x - startPoint.x, point.y - startPoint.y) <= grabRadius { return .lineStart }
        if hypot(point.x - endPoint.x, point.y - endPoint.y) <= grabRadius { return .lineEnd }
        return nil
    }

    func drawHandles(in ctx: CGContext) {
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
        for p in [startPoint, endPoint] {
            let rect = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
            ctx.fillEllipse(in: rect)
            ctx.strokeEllipse(in: rect)
        }
    }

    func captureGeometry() -> () -> Void {
        let start = startPoint, end = endPoint
        return { [weak self] in
            guard let self else { return }
            startPoint = start
            endPoint = end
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
    var filled: Bool

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat, filled: Bool = false) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
        self.filled = filled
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

    init(bounds: CGRect, color: NSColor, strokeWidth: CGFloat) {
        self.bounds = bounds
        self.color = color
        self.strokeWidth = strokeWidth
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

    func draw(in ctx: CGContext, imageSize: CGSize) {
        // Blur is applied by the canvas view separately — we just draw a subtle indicator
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

// MARK: - Number

final class NumberAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    var color: NSColor
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var number: Int

    init(center: CGPoint, number: Int, color: NSColor) {
        self.number = number
        self.color = color
        let size: CGFloat = 28
        self.bounds = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.withAnnotationShadow {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: bounds)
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
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        )
        (text as NSString).draw(at: textPoint, withAttributes: attrs)
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        let radius = bounds.width / 2
        return dx * dx + dy * dy <= radius * radius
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
