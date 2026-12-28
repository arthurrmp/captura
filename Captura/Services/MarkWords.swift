import AppKit

/// "Put an arrow on each name": a service says which tools, and on what
/// (`PictureAI.steps`). It only chooses. Captura does it, with the same tools
/// that people have, so a mark is like any other.
enum MarkWords {
    /// Everything in the two bars of the editor, and what a click on a mark can
    /// do. A tool that is missing here is replaced by the wrong one.
    enum Kind: String, CaseIterable, Sendable {
        case arrow, line, underline, cross, box, circle, pen, text, highlight, blur, spotlight, magnifier, number
        case crop, background, cutout, hide, translate, copy
        case restyle, delete
        /// Only this one needs a new picture.
        case picture
    }

    enum Shade: String, CaseIterable, Sendable {
        case usual, red, orange, yellow, green, blue, purple, pink, white, black, gray

        /// Nil: as the tool was used last.
        var color: NSColor? {
            switch self {
            case .usual: nil
            case .red: .systemRed
            case .orange: .systemOrange
            case .yellow: .systemYellow
            case .green: .systemGreen
            case .blue: .systemBlue
            case .purple: .systemPurple
            case .pink: .systemPink
            case .white: .white
            case .black: .black
            case .gray: .systemGray
            }
        }

        /// How people would call this color.
        init(closestTo color: NSColor) {
            let own = AnnotationStore.rgba(color)
            self = Self.allCases.dropFirst().min { one, other in
                func distance(_ shade: Self) -> Double { zip(own, AnnotationStore.rgba(shade.color!)).prefix(3).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } }
                return distance(one) < distance(other)
            } ?? .red
        }
    }

    enum Size: String, CaseIterable, Sendable {
        case usual, small, large
        var factor: CGFloat { self == .usual ? 1 : self == .small ? 0.6 : 1.8 }
    }

    /// One tool, and what for.
    struct Step: Sendable {
        /// `words` is only a part of the line.
        struct Text: Hashable, Sendable { let line: Int, words: String }
        var kind: Kind
        var texts: [Text] = []
        /// What has no text, from 0 to 1 and from the top.
        var things: [CGRect] = []
        /// The same for points.
        var path: [CGPoint] = []
        /// Which of the marks that were there already.
        var marks: [Int] = []
        var shade = Shade.usual, size = Size.usual
        /// What is written, a language, a background, or a wish for a new picture.
        var say = ""
    }

    /// One thing to mark, in pixels of the picture. A long sentence has several
    /// lines.
    struct Target: Equatable, Sendable {
        struct Line: Equatable, Sendable {
            let whole: CGRect
            /// When not all of it is meant.
            var part: CGRect?
        }
        let lines: [Line]
        var isText = true
    }

    /// A step with its places in this picture.
    struct Job: Sendable {
        let step: Step, targets: [Target]
        /// What is written there.
        let words: String
        /// The lines of text where a path starts and ends.
        var start: CGRect?, end: CGRect?
    }

    typealias Thing = (all: RecognizedTextBlock, lines: [RecognizedTextBlock])

    /// What the service chooses from: a sentence is one thing, also on several
    /// lines.
    static func things(in lines: [RecognizedTextBlock]) -> [Thing] {
        TextLayout.paragraphs(lines).map { text in
            let own = text.lines.map { lines[$0] }
            return (RecognizedTextBlock(text: text.text, bounds: own.dropFirst().reduce(own[0].bounds) { $0.union($1.bounds) }, confidence: 1), own)
        }
    }

    static func job(_ step: Step, in things: [Thing], size: CGSize) -> Job {
        let texts = step.texts.isEmpty ? things.map(\.all.text) : step.texts.map { $0.words.isEmpty ? things[$0.line].all.text : $0.words }
        func line(at point: CGPoint?) -> CGRect? {
            let place = point.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            return place.flatMap { place in things.lazy.flatMap(\.lines).map(\.bounds).first { $0.insetBy(dx: -$0.height / 4, dy: -$0.height / 4).contains(place) } }
        }
        return Job(step: step, targets: targets(of: step, in: things, size: size), words: texts.joined(separator: "\n"), start: line(at: step.path.first), end: line(at: step.path.last))
    }

    static func targets(of step: Step, in things: [Thing], size: CGSize) -> [Target] {
        step.texts.map { text in
            let lines = things[text.line].lines, words = text.words.trimmingCharacters(in: .whitespacesAndNewlines)
            for line in lines where !words.isEmpty { if let range = line.text.range(of: words, options: .caseInsensitive) { return target(line, range) } }
            return Target(lines: lines.map { .init(whole: $0.bounds) })
        } + step.things.map { thing in
            Target(lines: [.init(whole: CGRect(x: thing.minX * size.width, y: thing.minY * size.height, width: thing.width * size.width, height: thing.height * size.height))], isText: false)
        }
    }

    private static func target(_ line: RecognizedTextBlock, _ range: Range<String.Index>) -> Target {
        let isAll = line.text[..<range.lowerBound].allSatisfy(\.isWhitespace) && line.text[range.upperBound...].allSatisfy(\.isWhitespace)
        return Target(lines: [.init(whole: line.bounds, part: isAll ? nil : line.place(of: range))])
    }

    /// "3 arrows and 1 circle added". Covers are said by themselves: nobody
    /// should believe that all of it is hidden.
    static func said(_ added: [(kind: Kind, count: Int)]) -> [String] {
        var names: [(one: String, many: String, count: Int)] = [], covers = 0
        for (kind, count) in added where count > 0 {
            let name: (String, String)
            switch kind {
            case .arrow: name = ("arrow", "arrows")
            case .line, .cross: name = ("line", "lines")
            case .underline: name = ("underline", "underlines")
            case .box: name = ("box", "boxes")
            case .circle: name = ("circle", "circles")
            // Nobody counts the strokes.
            case .pen where names.contains { $0.one == "drawing" }: continue
            case .pen: name = ("drawing", "drawings")
            case .text: name = ("text", "texts")
            case .highlight: name = ("highlight", "highlights")
            case .spotlight: name = ("spotlight", "spotlights")
            case .magnifier: name = ("magnifier", "magnifiers")
            case .number: name = ("number", "numbers")
            default: covers += count; continue
            }
            if let same = names.firstIndex(where: { $0.one == name.0 }) { names[same].count += count } else { names.append((name.0, name.1, count)) }
        }
        let all = names.map { "\($0.count) \($0.count == 1 ? $0.one : $0.many)" }
        // A long list says less than a number.
        let marks = all.count > 3 ? "\(names.reduce(0) { $0 + $1.count }) marks" : all.count < 2 ? all.first : all.dropLast().joined(separator: ", ") + " and " + all.last!
        return (marks.map { ["\($0) added"] } ?? []) + (covers > 0 ? ["\(covers) covered", "Please check the rest."] : [])
    }
}
