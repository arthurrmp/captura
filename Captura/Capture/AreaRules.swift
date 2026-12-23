import Foundation

/// The one place that decides what an area can be: whole pixels, on its own
/// screen. Pixels cut in half make thin text soft, and a piece outside the
/// screen comes back as an empty strip.
struct AreaRules {
    /// The whole screen, in the coordinates of the area.
    let bounds: CGRect
    /// Pixels in one point.
    let scale: CGFloat

    /// One pixel, in points.
    var pixel: CGFloat { 1 / scale }

    func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    /// The nearest corner between pixels, on the screen.
    func snapped(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(snapped(point.x), bounds.minX), bounds.maxX),
            y: min(max(snapped(point.y), bounds.minY), bounds.maxY)
        )
    }

    func valid(_ rect: CGRect) -> CGRect {
        let a = snapped(CGPoint(x: rect.minX, y: rect.minY)), b = snapped(CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// The area of a drag. `start` is a corner, or the middle when the area
    /// grows from there. A square stays a square at the edge of the screen:
    /// its side gets shorter, it is not cut.
    func area(from start: CGPoint, to end: CGPoint, isSquare: Bool = false, fromMiddle: Bool = false) -> CGRect {
        let start = snapped(start), end = snapped(end)
        var width = abs(end.x - start.x), height = abs(end.y - start.y)
        if isSquare {
            width = max(width, height)
            height = width
        }
        let left = start.x - bounds.minX, right = bounds.maxX - start.x
        let down = start.y - bounds.minY, up = bounds.maxY - start.y
        // Straight up along the right edge: a square only fits to the left.
        let goesLeft = end.x < start.x || end.x == start.x && right == 0
        let goesDown = end.y < start.y || end.y == start.y && up == 0
        let roomX = fromMiddle ? min(left, right) : goesLeft ? left : right
        let roomY = fromMiddle ? min(down, up) : goesDown ? down : up
        width = min(width, isSquare ? min(roomX, roomY) : roomX)
        height = min(height, isSquare ? min(roomX, roomY) : roomY)
        if fromMiddle {
            return CGRect(x: start.x - width, y: start.y - height, width: width * 2, height: height * 2)
        }
        return CGRect(x: goesLeft ? start.x - width : start.x, y: goesDown ? start.y - height : start.y, width: width, height: height)
    }

    /// How far `rect` can really move: whole pixels, and never off the screen.
    func move(_ rect: CGRect, by distance: CGSize) -> CGSize {
        CGSize(
            width: min(max(snapped(distance.width), bounds.minX - rect.minX), bounds.maxX - rect.maxX),
            height: min(max(snapped(distance.height), bounds.minY - rect.minY), bounds.maxY - rect.maxY)
        )
    }

    /// "640 × 480", in points like everywhere on the Mac, and with the half
    /// point when there is one.
    static func label(_ size: CGSize) -> String {
        func number(_ value: CGFloat) -> String {
            let half = (value * 2).rounded() / 2
            return half == half.rounded() ? "\(Int(half))" : String(format: "%.1f", half)
        }
        return "\(number(size.width)) \u{00D7} \(number(size.height))"
    }
}
