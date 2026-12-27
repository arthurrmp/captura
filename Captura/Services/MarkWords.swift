import CoreGraphics
import Foundation

/// "Put an arrow on each name": a service says which mark, and on what
/// (`PictureAI.places`). It only chooses. Captura draws the marks, and they are
/// like any other.
enum MarkWords {
    enum Kind: String, CaseIterable, Sendable { case arrow, box, circle, underline, highlight, blur, number }

    /// One thing to mark, in pixels of the picture. A long sentence has several
    /// lines.
    struct Target: Equatable, Sendable {
        struct Line: Equatable, Sendable {
            let whole: CGRect
            /// When not all of it is meant.
            var part: CGRect?
        }
        let lines: [Line]
    }

    /// What the service chooses from: a sentence is one thing, also on several
    /// lines.
    static func things(in lines: [RecognizedTextBlock]) -> [(all: RecognizedTextBlock, lines: [RecognizedTextBlock])] {
        TextLayout.paragraphs(lines).map { text in
            let own = text.lines.map { lines[$0] }
            return (RecognizedTextBlock(text: text.text, bounds: own.dropFirst().reduce(own[0].bounds) { $0.union($1.bounds) }, confidence: 1), own)
        }
    }

    static func targets(of places: PictureAI.Places, in things: [(all: RecognizedTextBlock, lines: [RecognizedTextBlock])], size: CGSize) -> [Target] {
        places.texts.map { text in
            let lines = things[text.line].lines, words = text.words.trimmingCharacters(in: .whitespacesAndNewlines)
            for line in lines where !words.isEmpty { if let range = line.text.range(of: words, options: .caseInsensitive) { return target(line, range) } }
            return Target(lines: lines.map { .init(whole: $0.bounds) })
        } + places.things.map { Target(lines: [.init(whole: CGRect(x: $0.minX * size.width, y: $0.minY * size.height, width: $0.width * size.width, height: $0.height * size.height))]) }
    }

    private static func target(_ line: RecognizedTextBlock, _ range: Range<String.Index>) -> Target {
        let isAll = line.text[..<range.lowerBound].allSatisfy(\.isWhitespace) && line.text[range.upperBound...].allSatisfy(\.isWhitespace)
        return Target(lines: [.init(whole: line.bounds, part: isAll ? nil : line.place(of: range))])
    }
}
