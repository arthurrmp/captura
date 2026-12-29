import AppKit

/// Makes the marks that somebody asked for with words: in the look that each
/// tool had last, and where there is room (`MarkPlaces`).
@MainActor
struct MarkMaker {
    private let pixels: CGSize, size: CGSize, scale: CGFloat, tools: EditorTools
    private var places: MarkPlaces
    private var number: Int
    private(set) var marks: [Annotation] = []
    /// How many things of each kind, for the message.
    private(set) var added: [(kind: MarkWords.Kind, count: Int)] = []

    init(_ picture: CGImage, canvas: EditorCanvasView, tools: EditorTools) {
        (pixels, size, scale, number, self.tools) = (CGSize(width: picture.width, height: picture.height), canvas.image.size, canvas.markScale, canvas.nextNumber, tools)
        places = MarkPlaces(picture, size: size, scale: scale, taken: Self.taken(canvas.annotations))
    }

    private static func taken(_ marks: [Annotation]) -> [CGRect] {
        marks.filter { !($0.isInPaper || $0 is HighlightAnnotation) }.map(\.inkBounds)
    }

    private var whole: CGRect { CGRect(origin: .zero, size: size) }

    /// The picture counts its pixels from the top, the canvas from the bottom.
    private func points(_ area: CGRect) -> CGRect {
        let x = size.width / pixels.width, y = size.height / pixels.height
        return CGRect(x: area.minX * x, y: size.height - area.maxY * y, width: area.width * x, height: area.height * y)
    }

    private func texts(_ targets: [MarkWords.Target]) -> [[CGRect]] {
        targets.map { target in
            target.lines.map { line in line.part.map { places.words(points($0), of: points(line.whole)) } ?? points(line.whole) }
        }
    }

    private static func union(_ areas: [CGRect]) -> CGRect { areas.reduce(.null) { $0.union($1) } }

    /// The part that stays, with some air. Nil when nothing would go.
    func crop(to targets: [MarkWords.Target]) -> CGRect? {
        let wanted = Self.union(texts(targets).flatMap { $0 }).insetBy(dx: -8 * scale, dy: -8 * scale).intersection(whole)
        let part = wanted.isNull ? wanted : places.clean(wanted)
        return part.isNull || part.width < 4 || part.height < 4 || part.width * part.height > 0.98 * size.width * size.height ? nil : part
    }

    /// "From the price to the button" is from the edge of one to the edge of the
    /// other, not across their words.
    private func edge(of line: CGRect?, from point: CGPoint, toward other: CGPoint) -> CGPoint {
        guard let area = line.map({ places.things(at: [points($0)])[0].area.insetBy(dx: -6 * scale, dy: -6 * scale) }) else { return point }
        let length = hypot(other.x - point.x, other.y - point.y), step = scale / max(length, 1)
        var way: CGFloat = 0
        while way < 1, area.contains(CGPoint(x: point.x + (other.x - point.x) * way, y: point.y + (other.y - point.y) * way)) { way += step }
        // They are too close to each other.
        guard (1 - way) * length > 16 * scale else { return point }
        return CGPoint(x: point.x + (other.x - point.x) * way, y: point.y + (other.y - point.y) * way)
    }

    /// False when there was nothing to put it on.
    mutating func add(_ job: MarkWords.Job) -> Bool {
        let step = job.step, path = step.path.map { CGPoint(x: $0.x * size.width, y: size.height - $0.y * size.height) }, new: [Annotation]
        var targets = job.targets, count = 1
        if targets.isEmpty, [.arrow, .line, .cross].contains(step.kind), let first = path.first, let last = path.last, hypot(last.x - first.x, last.y - first.y) > 4 * scale {
            let start = edge(of: job.start, from: first, toward: last), end = edge(of: job.end, from: last, toward: start)
            new = [line(step, from: start, to: EditorCanvasView.straightened(from: start, to: end))]
        } else if step.kind == .pen {
            guard path.count > 1 else { return false }
            let look = look(step, .pen, at: path.map { CGRect(origin: $0, size: .zero).insetBy(dx: -2 * scale, dy: -2 * scale) })
            new = [PenAnnotation(points: path, color: look.color, strokeWidth: look.width)]
        } else if step.kind == .text, targets.isEmpty, let middle = path.first {
            new = text(step, around: middle)
        } else if [.pointer, .hand].contains(step.kind), targets.isEmpty, let tip = path.first {
            new = [pointer(step, at: tip)]
        } else {
            // It said where in another way.
            if targets.isEmpty, path.count > 1 {
                let area = CGRect(around: path), x = pixels.width / size.width, y = pixels.height / size.height
                targets = [.init(lines: [.init(whole: CGRect(x: area.minX * x, y: (size.height - area.maxY) * y, width: area.width * x, height: area.height * y))], isText: false)]
            }
            guard !targets.isEmpty else { return false }
            new = made(step, on: targets)
            count = targets.count
        }
        guard !new.isEmpty else { return false }
        marks += new
        places.taken += Self.taken(new)
        added.append((step.kind, count))
        return true
    }

    /// As the tool was used last, or as somebody said. A color that somebody
    /// said stays, also when it is hard to see.
    private func look(_ step: MarkWords.Step, _ tool: AnnotationTool, at areas: [CGRect]) -> (color: NSColor, width: CGFloat) {
        let look = tools.look(of: tool)
        return (step.shade.color ?? (tool == .highlight ? look.color : places.seen(look.color, at: areas)), min(12 * scale, max(scale, look.width * step.size.factor)))
    }

    private func line(_ step: MarkWords.Step, from start: CGPoint, to end: CGPoint) -> Annotation {
        let look = look(step, step.kind == .arrow ? .arrow : .line, at: [CGRect(around: [start, end]).insetBy(dx: -2 * scale, dy: -2 * scale)])
        guard step.kind == .arrow else { return LineAnnotation(start: start, end: end, color: look.color, strokeWidth: look.width) }
        return ArrowAnnotation(start: start, end: end, color: look.color, strokeWidth: look.width, headLength: head(step))
    }

    private func pointer(_ step: MarkWords.Step, at tip: CGPoint, by factor: CGFloat = 1) -> PointerAnnotation {
        PointerAnnotation(tip: tip, shape: step.kind == .hand ? .hand : .arrow, size: PointerAnnotation.first(in: size) * factor * (step.size == .large ? 1.8 : step.size == .small ? 0.6 : 1))
    }

    private func head(_ step: MarkWords.Step) -> CGFloat { 18 * scale * (step.size == .large ? 1.5 : step.size == .small ? 0.75 : 1) }

    /// Beside each of `areas`, or around `middle`.
    private func text(_ step: MarkWords.Step, beside areas: [CGRect] = [], around middle: CGPoint = .zero) -> [Annotation] {
        guard !step.say.isEmpty else { return [] }
        let words = Self.wrapped(step.say), usual = 16 * scale * (step.size == .large ? 1.8 : step.size == .small ? 0.75 : 1)
        var font = usual, places = [CGRect](), least = CGFloat.infinity
        if areas.isEmpty {
            let own = TextAnnotation.size(of: words, fontSize: font)
            places = [CGRect(x: middle.x - own.width / 2, y: middle.y - own.height / 2, width: own.width, height: own.height)]
        }
        // Between the columns of a table there is little room.
        for (gap, factor) in [(8, 1), (4, 1), (4, 0.8), (2, 0.7)] as [(CGFloat, CGFloat)] where !areas.isEmpty && least > 0.15 {
            let found = self.places.notes(TextAnnotation.size(of: words, fontSize: usual * factor), gap: gap, beside: areas)
            if found.cost < least { (font, places, least) = (usual * factor, found.places, found.cost) }
        }
        let color = look(step, .text, at: places).color
        return places.map { area in
            // All of it in the picture, or the canvas would grow.
            let x = max(0, min(area.minX, size.width - max(20, area.width))), y = max(0, min(area.minY, size.height - max(20, area.height)))
            return TextAnnotation(origin: CGPoint(x: x, y: y), text: words, color: color, fontSize: font)
        }
    }

    /// One very long line would be wider than the picture.
    static func wrapped(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            line.split(separator: " ").reduce(into: [String]()) { rows, word in
                if let last = rows.last, last.count + word.count < 40 { rows[rows.count - 1] += " " + word } else { rows.append(String(word)) }
            }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private func room(_ area: CGRect, _ side: CGFloat, _ top: CGFloat) -> CGRect { area.insetBy(dx: -side * scale, dy: -top * scale).intersection(whole) }

    private mutating func made(_ step: MarkWords.Step, on targets: [MarkWords.Target]) -> [Annotation] {
        let texts = texts(targets), lines = places.evened(texts.flatMap { $0 })
        // Numbers go the way people read: row after row.
        let things = places.things(at: texts.map(Self.union).sorted { one, other in
            let isSameRow = abs(one.midY - other.midY) <= min(one.height, other.height) / 2
            return isSameRow ? one.minX < other.minX : one.midY > other.midY
        })
        func around(_ box: CGRect) -> [CGRect] { [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge].map { box.divided(atDistance: 2 * scale, from: $0).slice } }
        func flat(_ y: (CGRect, CGFloat) -> CGFloat) -> [Annotation] {
            // Not thicker than the letters are.
            let most = step.size == .usual ? max(scale, 0.14 * (lines.map(\.height).min() ?? .infinity)) : .infinity
            let width = min(most, look(step, .line, at: []).width), rows = lines.map { CGRect(x: $0.minX, y: max(0, y($0, width)), width: $0.width, height: width) }
            let color = look(step, .line, at: rows).color
            return rows.map { LineAnnotation(start: CGPoint(x: $0.minX, y: $0.midY), end: CGPoint(x: $0.maxX, y: $0.midY), color: color, strokeWidth: width) }
        }
        switch step.kind {
        case .arrow:
            let arrows = places.arrows(to: things.map(\.area)), look = look(step, .arrow, at: arrows.map { CGRect(around: [$0.start, $0.end]).insetBy(dx: -2 * scale, dy: -2 * scale) })
            return arrows.map { ArrowAnnotation(start: $0.start, end: $0.end, color: look.color, strokeWidth: look.width, headLength: head(step)) }
        case .line, .underline:
            return flat { line, width in places.foot(of: line).map { $0 - 0.1 * line.height - width } ?? line.minY - width }
        case .cross:
            guard targets.allSatisfy(\.isText) else {
                // What has no text gets two lines, from corner to corner.
                let look = look(step, .line, at: [])
                return things.map(\.area).flatMap { area in
                    [(CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.maxY)), (CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.minY))]
                        .map { LineAnnotation(start: $0.0, end: $0.1, color: look.color, strokeWidth: look.width) }
                }
            }
            return flat { $0.midY - $1 / 2 }
        case .box:
            let boxes = things.map { $0.isButton ? room($0.area, 4, 4) : room($0.area, 7, 5) }
            // What is behind the lines, not what is in the box.
            let look = look(step, .rectangle, at: boxes.flatMap(around))
            return boxes.map { RectangleAnnotation(bounds: $0, color: look.color, strokeWidth: look.width) }
        case .circle:
            let circles = things.map { places.circle(around: $0.area) }
            // Only where the line is: the corners are empty.
            let look = look(step, .ellipse, at: circles.flatMap(around).map { $0.width < $0.height ? $0.insetBy(dx: 0, dy: $0.height / 3) : $0.insetBy(dx: $0.width / 3, dy: 0) })
            return circles.map { EllipseAnnotation(bounds: $0, color: look.color, strokeWidth: look.width) }
        case .text:
            return text(step, beside: things.map(\.area))
        case .highlight:
            let look = look(step, .highlight, at: [])
            return lines.map { HighlightAnnotation(bounds: room($0, 3, 1), color: look.color) }
        case .blur:
            let cover = step.shade.color.map { ($0.usingColorSpace(.sRGB) ?? $0).withAlphaComponent(1) } ?? EditorTools.cover(tools.chosenCover)
            return lines.map { BlurAnnotation(bounds: room($0, 3, 2), color: cover) }
        case .spotlight:
            return things.map { SpotlightAnnotation(bounds: room($0.area, 8, 6), radius: 8 * scale) }
        case .magnifier:
            let look = look(step, .magnifier, at: []), details = things.map { room($0.area, 6, 5) }
            return details.map { detail in
                let glass = MagnifierAnnotation(detail: detail, color: step.shade.color ?? look.color, strokeWidth: 3 * scale)
                glass.open(in: whole, scale: scale)
                if step.size != .usual { glass.grow(by: step.size == .large ? 1.4 : 0.8) }
                // Beside it, when there is room: then people see both.
                let beside = places.notes(glass.bounds.size, gap: 14, beside: [detail])
                if beside.cost < 0.15, let place = beside.places.first { glass.place(at: place) }
                places.taken.append(glass.inkBounds)
                return glass
            }
        case .number:
            let first = number, badges = places.badges(on: things.map(\.area)), larger: CGFloat = step.size == .large ? 1.4 : step.size == .small ? 0.8 : 1
            let look = look(step, .number, at: badges.map { CGRect(origin: $0.center, size: .zero).insetBy(dx: -$0.size / 2, dy: -$0.size / 2) })
            number += badges.count
            return badges.enumerated().map { NumberAnnotation(target: $1.target, badgeCenter: $1.center, number: first + $0, color: look.color, size: $1.size * larger) }
        case .pointer, .hand:
            let areas = things.map(\.area), usual = pointer(step, at: .zero).bounds.height
            // In a tight list it would lie on the next row too.
            let rows = areas.map(\.midY).sorted(), gap = zip(rows, rows.dropFirst()).map { $1 - $0 }.filter { $0 > scale }.min() ?? .infinity
            return things.map { area, isButton -> Annotation in
                // Beside the words, but on the button, and in the middle of a picture.
                let isLarge = min(area.width, area.height) > 60 * scale, aside = min(area.width / 2, area.height * (isButton ? 0.5 : 0.15))
                let tip = isLarge ? CGPoint(x: area.midX, y: area.midY) : CGPoint(x: area.maxX - aside, y: area.minY + area.height * (isButton ? 0.4 : 0.25))
                return pointer(step, at: tip, by: min(1, max(0.6, 1.2 * gap / usual)))
            }
        case .pen, .crop, .background, .cutout, .hide, .translate, .copy, .restyle, .delete, .picture:
            return []
        }
    }
}
