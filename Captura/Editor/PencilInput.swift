import AppKit
import OSLog
import SwiftUI

/// An Apple Pencil on an iPad beside the Mac (Sidecar), and every drawing
/// tablet: macOS sends both as a mouse that also says how hard it presses.
/// Fingers on the iPad scroll and zoom, macOS does that.
extension NSEvent {
    var isFromPen: Bool {
        switch type {
        case .tabletPoint: true
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved, .rightMouseDown, .rightMouseDragged, .rightMouseUp: subtype == .tabletPoint
        default: false
        }
    }
}

/// What the canvas knows about the pen.
struct Pen {
    /// It was the last thing that moved here.
    var isNear = false
    var isDown = false
    /// It said where it goes in this touch.
    var isDrawn = false
    /// The end that erases points at the glass.
    var isTurned = false
    var touched = -TimeInterval.infinity
    var lifted = -TimeInterval.infinity
    /// When the last line was drawn with it.
    var wrote = -TimeInterval.infinity
    /// How hard it presses, from 0 to 1.
    var force: CGFloat = 0
    /// The hardest of this touch.
    var most: CGFloat = 0
    /// Presses of the hand that rests on the glass and have not ended.
    var strays = 0

    /// To see afterwards what a real pen sent. No place, and nothing that is drawn.
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Captura", category: "pen")

    /// The hand comes down with the pen and leaves a little later.
    static let handLeaves: TimeInterval = 0.4
    func isBusy(at time: TimeInterval) -> Bool { isDown || abs(time - lifted) < Self.handLeaves }
    /// Between two letters.
    static let writes: TimeInterval = 1.5
    func isWriting(at time: TimeInterval) -> Bool { abs(time - wrote) < Self.writes }

    /// How wide the line is, as a part of the chosen thickness. A hand that
    /// writes presses with about a third, and that is the thickness itself.
    static func width(for force: CGFloat) -> CGFloat { 0.4 + 1.3 * pow(min(1, max(0, force)), 0.75) }

    /// Nil when the pen does not say how hard it presses: then it is always the same.
    static func widths(for forces: [CGFloat]) -> [CGFloat]? {
        guard let most = forces.max(), most > 0, forces.min() != 1 else { return nil }
        return forces.map(width)
    }
}

// MARK: - What it asks for without touching

extension Pen {
    enum Wish { case eraser, previous, palette, nothing }
}

extension View {
    /// Two taps on the pen, or a squeeze. What they do is chosen in the
    /// settings of macOS, for all apps.
    func penWishes(_ state: EditorState) -> some View { modifier(PenWishes(state: state)) }
}

private struct PenWishes: ViewModifier {
    let state: EditorState
    @Environment(\.preferredPencilDoubleTapAction) private var tap
    @Environment(\.preferredPencilSqueezeAction) private var squeeze

    func body(content: Content) -> some View {
        content
            .onChange(of: tap, initial: true) { state.tapWish = wish(tap) }
            .onPencilDoubleTap { _ in state.penWish.send(wish(tap)) }
            .onPencilSqueeze { phase in
                if case .ended = phase { state.penWish.send(wish(squeeze)) }
            }
    }

    private func wish(_ action: PencilPreferredAction) -> Pen.Wish {
        switch action {
        case .switchEraser: .eraser
        case .switchPrevious: .previous
        case .showColorPalette, .showInkAttributes, .showContextualPalette: .palette
        default: .nothing
        }
    }
}

/// Everything for the next line, beside the tip of the pen. Large enough to be
/// touched with it.
struct PenPalette: View {
    @ObservedObject var state: EditorState
    /// Marks are larger on a large picture.
    let scale: CGFloat
    let undo: () -> Void
    let close: () -> Void

    private static let widths = [1.5, 3, 6]

    var body: some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 4), count: 5), spacing: 4) {
                ForEach(Array(ColorSwatchPopover.presets.enumerated()), id: \.offset) { _, color in
                    place(isOn: !isErasing && state.color.looksLike(color)) {
                        draw { state.color = color }
                    } label: {
                        Circle().fill(color).overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1)).frame(width: 24, height: 24)
                    }
                }
            }
            Divider()
            HStack(spacing: 4) {
                ForEach(Self.widths, id: \.self) { width in
                    place(isOn: !isErasing && nearest == width) {
                        draw { state.strokeWidth = width * scale }
                    } label: {
                        Circle().fill(Design.ink).frame(width: 3 + width * 2, height: 3 + width * 2)
                    }
                    .accessibilityLabel("Thickness \(Int(width.rounded()))")
                }
                place(isOn: isErasing) {
                    state.pick(.erase)
                    close()
                } label: { sign("eraser") }
                    .accessibilityLabel("Eraser")
                place(isOn: false, action: undo) { sign("arrow.uturn.backward") }
                    .disabled(!state.canUndo).opacity(state.canUndo ? 1 : 0.35)
                    .accessibilityLabel("Undo")
            }
        }
        .padding(12)
        .fixedSize()
    }

    private var isErasing: Bool { state.tool == .erase }
    private var nearest: Double? { Self.widths.min { abs($0 * scale - state.strokeWidth) < abs($1 * scale - state.strokeWidth) } }

    private func sign(_ name: String) -> some View { Image(systemName: name).font(.system(size: 14, weight: .medium)).foregroundStyle(Design.ink) }

    /// A color is for drawing, so it ends what has none.
    private func draw(_ change: () -> Void) {
        if state.showsCover || state.showsPointer || state.hasNoColor { state.pick(.annotate(.pen)) }
        change()
        close()
    }

    private func place(isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label().frame(width: 36, height: 36).overlay { if isOn { Circle().strokeBorder(Design.ink, lineWidth: 2).padding(2) } }.contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - What it looks like before it touches

extension NSCursor {
    /// The line that comes next: its color and its thickness.
    static func ink(_ color: NSColor, width: CGFloat) -> NSCursor {
        round(diameter: min(40, max(5, width))) { area in
            color.setFill()
            NSBezierPath(ovalIn: area).fill()
            // Seen on every picture, whatever the color.
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let edge = NSBezierPath(ovalIn: area.insetBy(dx: -0.75, dy: -0.75))
            edge.lineWidth = 1
            edge.stroke()
        }
    }

    static let eraser = round(diameter: 16) { area in
        NSColor.white.withAlphaComponent(0.35).setFill()
        NSBezierPath(ovalIn: area).fill()
        NSColor.white.setStroke()
        let edge = NSBezierPath(ovalIn: area)
        edge.lineWidth = 1.5
        edge.stroke()
    }

    private static func round(diameter: CGFloat, _ draw: @escaping (NSRect) -> Void) -> NSCursor {
        let side = diameter + 8
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { all in
            NSGraphicsContext.current?.cgContext.setShadow(offset: .zero, blur: 2, color: CGColor(gray: 0, alpha: 0.6))
            draw(all.insetBy(dx: 4, dy: 4))
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: side / 2, y: side / 2))
    }
}

// MARK: - The eraser

extension Annotation {
    /// It lies over a part of the picture. Rubbing over it is about what is
    /// drawn on it, and what is covered must not come to light by accident:
    /// only a tap takes it away.
    var isArea: Bool { staysInPicture || self is TranslationPatchAnnotation }

    /// `reach` is what the ring of the eraser covers, from the edge of the ink.
    func isRubbed(at point: CGPoint, reach: CGFloat) -> Bool {
        let edge = strokeWidth / 2 + reach
        func isNear(_ line: [CGPoint]) -> Bool { zip(line, line.dropFirst()).contains { distanceFromPointToLine(point: point, lineStart: $0, lineEnd: $1) < edge } }
        switch self {
        case let pen as PenAnnotation: return pen.isRubbed(point, reach)
        case let line as LineAnnotation: return isNear([line.startPoint, line.endPoint])
        case let arrow as ArrowAnnotation: return isNear(arrow.shaftSamples()) || hypot(point.x - arrow.endPoint.x, point.y - arrow.endPoint.y) < arrow.headLength / 2 + reach
        case let box as RectangleAnnotation:
            return bounds.insetBy(dx: -edge, dy: -edge).contains(point) && (box.filled || !bounds.insetBy(dx: edge, dy: edge).contains(point))
        case is EllipseAnnotation:
            // Not everything inside it.
            let a = max(bounds.width / 2, 1), b = max(bounds.height / 2, 1)
            return abs(hypot((point.x - bounds.midX) / a, (point.y - bounds.midY) / b) - 1) * min(a, b) < edge
        default: return hitTest(point)
        }
    }
}

// MARK: - A shape, when the pen rests at the end of a line

enum DrawnShape: Equatable {
    case line(CGPoint, CGPoint), arrow(CGPoint, CGPoint), rectangle(CGRect), ellipse(CGRect)

    /// What a hand meant with this line. Nil when it is only a line.
    init?(_ drawn: [CGPoint], unit: CGFloat = 1) {
        guard let start = drawn.first, let last = drawn.last, drawn.count > 2 else { return nil }
        let points = Self.even(drawn), area = CGRect(around: points), size = hypot(area.width, area.height)
        func length(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }
        func isStraight(_ part: ArraySlice<CGPoint>, _ a: CGPoint, _ b: CGPoint) -> Bool {
            part.allSatisfy { distanceFromPointToLine(point: $0, lineStart: a, lineEnd: b) < max(3 * unit, length(a, b) * 0.06) }
        }

        if length(start, last) > size * 0.9, isStraight(points[...], start, last) {
            self = .line(start, last)
            return
        }

        // A line, and at its end a little way back, on one side or on both.
        if let end = points.max(by: { length(start, $0) < length(start, $1) }) {
            // The pen can be at the tip more than once.
            let shaft = length(start, end), tip = points.firstIndex { length(start, $0) > shaft * 0.96 } ?? 0, head = points[tip...]
            let way = zip(head, head.dropFirst()).reduce(0) { $0 + length($1.0, $1.1) }, reach = head.map { length(end, $0) }.max() ?? 0
            if tip > 1, way > shaft * 0.12, reach > shaft * 0.08, reach < shaft * 0.5, isStraight(points[...tip], start, end) {
                self = .arrow(start, end)
                return
            }
        }

        // Something round, or with four corners. A hand does not always meet its own start.
        guard length(start, last) < size * 0.3, min(area.width, area.height) > size * 0.12 else { return nil }
        let a = area.width / 2, b = area.height / 2
        let places = points.map { CGPoint(x: ($0.x - area.midX) / a, y: ($0.y - area.midY) / b) }
        let turned = Set(places.map { Int(((atan2($0.y, $0.x) + .pi) / (2 * .pi) * 12).rounded(.down)) % 12 })
        guard turned.count >= 11 else { return nil }
        let round = places.reduce(0) { $0 + abs(hypot($1.x, $1.y) - 1) } / CGFloat(places.count)
        let square = places.reduce(0) { $0 + abs(max(abs($1.x), abs($1.y)) - 1) } / CGFloat(places.count)
        guard min(round, square) < 0.09 else { return nil }
        // Nearly a circle was meant as one.
        let side = a + b, isEven = abs(a - b) < max(a, b) * 0.12
        let meant = isEven ? CGRect(x: area.midX - side / 2, y: area.midY - side / 2, width: side, height: side) : area
        self = round < square ? .ellipse(meant) : .rectangle(meant)
    }

    /// The pen goes on: the end or the nearest corner goes with it.
    func pulled(from start: CGPoint, to point: CGPoint) -> DrawnShape {
        func pulled(_ area: CGRect) -> CGRect {
            let isRight = start.x > area.midX, isUp = start.y > area.midY
            let fixed = CGPoint(x: isRight ? area.minX : area.maxX, y: isUp ? area.minY : area.maxY)
            let moved = CGPoint(x: (isRight ? area.maxX : area.minX) + point.x - start.x, y: (isUp ? area.maxY : area.minY) + point.y - start.y)
            return CGRect(around: [fixed, moved])
        }
        switch self {
        case .line(let from, _): return .line(from, point)
        // The pen rests at the head, and not always at its tip.
        case .arrow(let from, let tip): return .arrow(from, CGPoint(x: tip.x + point.x - start.x, y: tip.y + point.y - start.y))
        case .rectangle(let area): return .rectangle(pulled(area))
        case .ellipse(let area): return .ellipse(pulled(area))
        }
    }

    /// 64 points, equally far apart: a slow part of a line does not count more.
    private static func even(_ points: [CGPoint]) -> [CGPoint] {
        let steps = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }, all = steps.reduce(0, +)
        guard all > 0 else { return points }
        var result = [points[0]], behind: CGFloat = 0, index = 0
        for number in 1..<63 {
            let wanted = all * CGFloat(number) / 63
            while index < steps.count - 1, behind + steps[index] < wanted {
                behind += steps[index]
                index += 1
            }
            let part = steps[index] > 0 ? (wanted - behind) / steps[index] : 0, a = points[index], b = points[index + 1]
            result.append(CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part))
        }
        return result + [points[points.count - 1]]
    }
}
