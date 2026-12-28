import AppKit

// MARK: - Spotlight

/// The rest of the picture gets darker. Several of them share one darkness: each is one
/// more place in the light (`darken`).
final class SpotlightAnnotation: Annotation {
    let id = UUID()
    var bounds: CGRect
    /// It has none.
    var color = NSColor.clear
    var strokeWidth: CGFloat = 0
    var isSelected = false
    var time: ClosedRange<Double>?
    /// Of its corners, in points.
    var radius: CGFloat

    /// How dark the rest gets.
    static let darkness = 0.6

    init(bounds: CGRect, radius: CGFloat) {
        self.bounds = bounds
        self.radius = radius
    }

    func duplicated() -> Annotation { SpotlightAnnotation(bounds: bounds, radius: radius) }

    private var path: CGPath {
        let round = min(radius, bounds.width / 2, bounds.height / 2)
        return CGPath(roundedRect: bounds, cornerWidth: round, cornerHeight: round, transform: nil)
    }

    /// Never nil: where it is not, it is dark.
    func look(in rect: CGRect) -> Int? {
        if !bounds.insetBy(dx: -1, dy: -1).intersects(rect) { return 1 }
        return bounds.insetBy(dx: radius, dy: radius).contains(rect) ? 2 : Self.number(bounds, radius)
    }

    /// Alone. The canvas draws all of them at once.
    func draw(in ctx: CGContext, imageSize: CGSize) { Self.darken(CGRect(origin: .zero, size: imageSize), except: [self], in: ctx) }

    /// `onlyInk`: nothing where the picture is see-through.
    static func darken(_ area: CGRect, except spots: [SpotlightAnnotation], onlyInk: Bool = false, in ctx: CGContext) {
        guard !spots.isEmpty else { return }
        ctx.saveGState()
        // One after the other, because they can lie over each other.
        for spot in spots where !spot.bounds.isEmpty {
            ctx.addRect(area.union(spot.bounds).insetBy(dx: -1, dy: -1))
            ctx.addPath(spot.path)
            ctx.clip(using: .evenOdd)
        }
        if onlyInk { ctx.setBlendMode(.sourceAtop) }
        ctx.setFillColor(CGColor(gray: 0, alpha: darkness))
        ctx.fill(area)
        ctx.restoreGState()
    }

    func hitTest(_ point: CGPoint) -> Bool { bounds.contains(point) }
}

extension CGRect {
    /// A crop left nothing of it, or only a line.
    func isGone(in part: CGRect) -> Bool {
        let left = intersection(part)
        return left.isNull || left.width < min(3, width) || left.height < min(3, height) || left.isEmpty
    }
}

// MARK: - Magnifier

/// A glass that shows a small detail larger. It opens over the detail and can be pulled
/// aside: then a frame stays around the detail, and two lines lead to the glass.
final class MagnifierAnnotation: Annotation {
    let id = UUID()
    /// The glass. It has the shape of the detail.
    var bounds: CGRect
    /// What it shows.
    private(set) var detail: CGRect
    /// Of its edge.
    var color: NSColor
    var strokeWidth: CGFloat
    var isSelected = false
    var time: ClosedRange<Double>?
    /// Somebody still draws around the detail.
    private(set) var isOpen: Bool
    /// Neither of the two leaves it.
    var room = CGRect.infinite

    /// How many times larger, at first and for something tiny.
    private static let usual = 2.0, most = 4.0

    init(detail: CGRect, bounds: CGRect? = nil, color: NSColor, strokeWidth: CGFloat) {
        (self.detail, self.color, self.strokeWidth) = (detail, color, strokeWidth)
        self.bounds = bounds ?? detail
        isOpen = bounds != nil
    }

    func duplicated() -> Annotation {
        let copy = MagnifierAnnotation(detail: detail, bounds: isOpen ? bounds : nil, color: color, strokeWidth: strokeWidth)
        copy.room = room
        return copy
    }

    /// The glass for this detail, over it. `scale`: how large marks are in this picture.
    private static func glass(for detail: CGRect, in room: CGRect, scale: CGFloat) -> CGRect {
        guard detail.width > 0, detail.height > 0 else { return detail }
        // Something tiny needs more than twice its size, and nothing covers all of the picture.
        let wanted = min(most, max(usual, 72 * scale / min(detail.width, detail.height)))
        let factor = max(1.2, min(wanted, 0.7 * room.width / detail.width, 0.7 * room.height / detail.height))
        let size = CGSize(width: detail.width * factor, height: detail.height * factor)
        return inside(CGRect(x: detail.midX - size.width / 2, y: detail.midY - size.height / 2, width: size.width, height: size.height), room)
    }

    private static func inside(_ rect: CGRect, _ room: CGRect) -> CGRect {
        guard !room.isInfinite else { return rect }
        return CGRect(x: max(room.minX, min(rect.minX, room.maxX - rect.width)), y: max(room.minY, min(rect.minY, room.maxY - rect.height)), width: rect.width, height: rect.height)
    }

    func open(in room: CGRect, scale: CGFloat) {
        self.room = room
        bounds = Self.glass(for: detail, in: free, scale: scale)
        isOpen = true
    }

    func place(at glass: CGRect) { bounds = Self.inside(glass, free) }

    /// The glass with its edge.
    var outline: CGRect { bounds.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2) }

    /// Where the glass can be: nothing cuts off a part of its edge.
    private var free: CGRect { Self.free(room, strokeWidth) }
    private static func free(_ room: CGRect, _ edge: CGFloat) -> CGRect {
        guard !room.isInfinite, min(room.width, room.height) > 2 * edge else { return room }
        return room.insetBy(dx: edge / 2, dy: edge / 2)
    }

    /// The same with only what is left of the detail in this part of the picture. Nil when
    /// nothing is cut off.
    func cut(to part: CGRect) -> MagnifierAnnotation? {
        guard isOpen, detail.width > 0, !(part.contains(detail) && part.contains(bounds)), !detail.isGone(in: part) else { return nil }
        let left = detail.intersection(part), factor = bounds.width / detail.width
        let glass = CGRect(
            x: bounds.minX + (left.minX - detail.minX) * factor, y: bounds.minY + (left.minY - detail.minY) * factor, width: left.width * factor, height: left.height * factor
        )
        let copy = MagnifierAnnotation(detail: left, bounds: Self.inside(glass, Self.free(part, strokeWidth)), color: color, strokeWidth: strokeWidth)
        copy.room = part
        return copy
    }

    // MARK: Its place

    /// The glass is not over the detail any more.
    var isApart: Bool { isOpen && !bounds.insetBy(dx: -1, dy: -1).contains(detail) }

    var inkBounds: CGRect { (isApart ? bounds.union(detail) : bounds).insetBy(dx: -strokeWidth, dy: -strokeWidth) }

    /// The picture got another corner: both go along.
    func move(by delta: CGSize) {
        bounds = bounds.offsetBy(dx: delta.width, dy: delta.height)
        detail = detail.offsetBy(dx: delta.width, dy: delta.height)
        if !room.isInfinite { room = room.offsetBy(dx: delta.width, dy: delta.height) }
    }

    /// In the hand only the glass moves, and goes on showing the same.
    func carry(by delta: CGSize) { bounds = bounds.offsetBy(dx: delta.width, dy: delta.height) }

    func hitTest(_ point: CGPoint) -> Bool { bounds.contains(point) || isApart && detail.contains(point) }

    func captureGeometry() -> () -> Void {
        let saved = (bounds, detail, strokeWidth, isOpen)
        return { [weak self] in
            guard let self else { return }
            (bounds, detail, strokeWidth, isOpen) = saved
        }
    }

    // MARK: Handles

    private static let corners: [ResizeHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
    private var dots: [(ResizeHandle, CGPoint)] {
        guard isOpen else { return [] }
        let inset = Self.radius(bounds) * (1 - 0.7071)
        let low = CGPoint(x: bounds.minX + inset, y: bounds.minY + inset), high = CGPoint(x: bounds.maxX - inset, y: bounds.maxY - inset)
        return zip(Self.corners, [low, CGPoint(x: high.x, y: low.y), CGPoint(x: low.x, y: high.y), high]).map { ($0, $1) }
    }

    var handleSpots: [CGRect] { isSelected ? dots.map { ResizeHandle.spot($0.1) } : [] }

    func handleAtPoint(_ point: CGPoint) -> ResizeHandle? {
        guard isSelected else { return nil }
        let reach = 9 * ResizeHandle.unit * ResizeHandle.reach
        if let dot = dots.first(where: { hypot($0.1.x - point.x, $0.1.y - point.y) <= reach }) { return dot.0 }
        return isApart && !bounds.contains(point) && detail.insetBy(dx: -reach / 2, dy: -reach / 2).contains(point) ? .detail : nil
    }

    func drawHandles(in ctx: CGContext) {
        guard isSelected else { return }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(Design.handle)
        ctx.setLineWidth(1.5 * ResizeHandle.unit)
        for spot in handleSpots {
            ctx.fillEllipse(in: spot)
            ctx.strokeEllipse(in: spot)
        }
    }

    func applyResize(handle: ResizeHandle, delta: CGSize) {
        if handle == .detail {
            detail = Self.inside(detail.offsetBy(dx: delta.width, dy: delta.height), room)
            return
        }
        guard Self.corners.contains(handle) else { return }
        // The other corner stays, and so does the shape.
        let isLeft = handle == .topLeft || handle == .bottomLeft, isLow = handle == .topLeft || handle == .topRight
        let width = bounds.width + (isLeft ? -delta.width : delta.width), height = bounds.height + (isLow ? -delta.height : delta.height)
        resize(by: max(width / bounds.width, height / bounds.height), from: CGPoint(x: isLeft ? 1 : 0, y: isLow ? 1 : 0))
    }

    func grow(by factor: CGFloat) { resize(by: factor, from: CGPoint(x: 0.5, y: 0.5)) }

    /// `anchor` stays where it is, from 0 to 1.
    private func resize(by factor: CGFloat, from anchor: CGPoint) {
        guard bounds.width > 0, bounds.height > 0, detail.width > 0 else { return }
        let fixed = CGPoint(x: bounds.minX + anchor.x * bounds.width, y: bounds.minY + anchor.y * bounds.height)
        var most = CGFloat.infinity
        let free = free
        if !free.isInfinite {
            for (share, at, low, high, side) in [(anchor.x, fixed.x, free.minX, free.maxX, bounds.width), (anchor.y, fixed.y, free.minY, free.maxY, bounds.height)] {
                if share > 0 { most = min(most, (at - low) / (share * side)) }
                if share < 1 { most = min(most, (high - at) / ((1 - share) * side)) }
            }
        }
        // Never smaller than what it shows.
        let factor = max(1.1 * detail.width / bounds.width, min(factor, most))
        let size = CGSize(width: bounds.width * factor, height: bounds.height * factor)
        bounds = CGRect(x: fixed.x - anchor.x * size.width, y: fixed.y - anchor.y * size.height, width: size.width, height: size.height)
    }

    // MARK: Drawing

    private static func radius(_ rect: CGRect) -> CGFloat { min(rect.width, rect.height) * 0.16 }
    private static func path(_ rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius(rect), cornerHeight: radius(rect), transform: nil)
    }

    /// How far the soft shadow goes, in points.
    private var shade: CGFloat { strokeWidth * 5 }

    func look(in rect: CGRect) -> Int? {
        inkBounds.insetBy(dx: -shade * 2, dy: -shade * 2).intersects(rect) ? Self.number(bounds, detail, color, strokeWidth, isOpen) : nil
    }

    func draw(in ctx: CGContext, imageSize: CGSize) { draw(in: ctx, nil, at: .zero) }

    /// `picture`: what is seen of the detail, and `place` where that is. The canvas makes
    /// it with everything that hides a part of the picture.
    func draw(in ctx: CGContext, _ picture: CGImage?, at place: CGRect) {
        let pixel = abs(ctx.ctm.a)
        // Thin and dark around it, or a white edge is lost on a white page.
        let parts = AnnotationStore.rgba(color), isBright = 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2] > 0.8
        let inks: [(CGColor, CGFloat)] = (isBright ? [(CGColor(gray: 0, alpha: 0.4), strokeWidth * 0.5)] : []) + [(color.cgColor, 0)]
        func edge(_ rect: CGRect, _ width: CGFloat) {
            for (ink, more) in inks {
                ctx.addPath(Self.path(rect))
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(width + more)
                ctx.strokePath()
            }
        }
        guard isOpen else { return edge(detail, strokeWidth * 0.7) }
        if isApart {
            for (ink, more) in inks {
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(strokeWidth * 0.5 + more)
                for line in lines {
                    ctx.move(to: line.0)
                    ctx.addLine(to: line.1)
                }
                ctx.strokePath()
            }
            edge(detail, strokeWidth * 0.7)
        }
        // The shadow, and white where the picture has nothing.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -strokeWidth * pixel), blur: shade * pixel, color: CGColor(gray: 0, alpha: 0.45))
        ctx.addPath(Self.path(bounds))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()
        if let picture, detail.width > 0 {
            ctx.saveGState()
            ctx.addPath(Self.path(bounds))
            ctx.clip()
            let factor = bounds.width / detail.width
            ctx.interpolationQuality = .high
            ctx.draw(picture, in: CGRect(
                x: bounds.minX + (place.minX - detail.minX) * factor, y: bounds.minY + (place.minY - detail.minY) * factor, width: place.width * factor, height: place.height * factor
            ))
            ctx.restoreGState()
        }
        edge(bounds, strokeWidth)
    }

    /// From the detail to the glass, around both of them.
    var lines: [(CGPoint, CGPoint)] {
        func corners(_ rect: CGRect) -> [CGPoint] {
            let inset = Self.radius(rect) * (1 - 0.7071), own = rect.insetBy(dx: inset, dy: inset)
            return [CGPoint(x: own.minX, y: own.minY), CGPoint(x: own.maxX, y: own.minY), CGPoint(x: own.maxX, y: own.maxY), CGPoint(x: own.minX, y: own.maxY)]
        }
        let all = corners(detail).map { ($0, true) } + corners(bounds).map { ($0, false) }
        // A line with everything on one side of it.
        var found: [(CGPoint, CGPoint)] = []
        for (from, _) in all.prefix(4) {
            for (to, _) in all.suffix(4) {
                let sides = all.map { point, _ in (to.x - from.x) * (point.y - from.y) - (to.y - from.y) * (point.x - from.x) }
                if sides.allSatisfy({ $0 <= 1e-6 }) || sides.allSatisfy({ $0 >= -1e-6 }) { found.append((from, to)) }
            }
        }
        return Array(found.prefix(2))
    }
}
