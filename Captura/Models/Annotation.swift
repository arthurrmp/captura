import AppKit

enum ResizeHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case topCenter, bottomCenter, leftCenter, rightCenter

    var cursor: NSCursor {
        switch self {
        case .topLeft, .bottomRight: return .crosshair
        case .topRight, .bottomLeft: return .crosshair
        case .topCenter, .bottomCenter: return .resizeUpDown
        case .leftCenter, .rightCenter: return .resizeLeftRight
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
        }
        bounds = b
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

    init(start: CGPoint, end: CGPoint, color: NSColor, strokeWidth: CGFloat) {
        self.startPoint = start
        self.endPoint = end
        self.color = color
        self.strokeWidth = strokeWidth
        self.bounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
    }

    func move(by delta: CGSize) {
        bounds.origin.x += delta.width
        bounds.origin.y += delta.height
        startPoint.x += delta.width; startPoint.y += delta.height
        endPoint.x += delta.width; endPoint.y += delta.height
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)

        ctx.move(to: startPoint)
        ctx.addLine(to: endPoint)
        ctx.strokePath()

        let angle = atan2(endPoint.y - startPoint.y, endPoint.x - startPoint.x)
        let headLength: CGFloat = max(12, strokeWidth * 4)
        let headAngle: CGFloat = .pi / 6

        let p1 = CGPoint(
            x: endPoint.x - headLength * cos(angle - headAngle),
            y: endPoint.y - headLength * sin(angle - headAngle)
        )
        let p2 = CGPoint(
            x: endPoint.x - headLength * cos(angle + headAngle),
            y: endPoint.y - headLength * sin(angle + headAngle)
        )

        ctx.move(to: endPoint)
        ctx.addLine(to: p1)
        ctx.addLine(to: p2)
        ctx.closePath()
        ctx.fillPath()
    }

    func hitTest(_ point: CGPoint) -> Bool {
        let lineThreshold: CGFloat = max(8, strokeWidth * 2)
        return distanceFromPointToLine(point: point, lineStart: startPoint, lineEnd: endPoint) < lineThreshold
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
        self.bounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
    }

    func move(by delta: CGSize) {
        bounds.origin.x += delta.width
        bounds.origin.y += delta.height
        startPoint.x += delta.width; startPoint.y += delta.height
        endPoint.x += delta.width; endPoint.y += delta.height
    }

    func draw(in ctx: CGContext, imageSize: CGSize) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)
        ctx.move(to: startPoint)
        ctx.addLine(to: endPoint)
        ctx.strokePath()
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
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(strokeWidth)
        ctx.stroke(bounds)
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
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(strokeWidth)
        ctx.strokeEllipse(in: bounds)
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
        (text as NSString).draw(at: bounds.origin, withAttributes: attrs)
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
        ctx.setFillColor(color.cgColor)
        ctx.fillEllipse(in: bounds)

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
