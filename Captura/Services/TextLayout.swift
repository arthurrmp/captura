import Foundation

extension OCRService {
    /// The lines of a picture as text to paste. Lines of one paragraph become
    /// one line; lists, tables, code and columns stay as they are. When it is
    /// not clear, the break stays: a command joined with the next one is worse
    /// than a break too many.
    ///
    /// Not Apple's `RecognizeDocumentsRequest`: it puts two commands on one
    /// line and breaks paragraphs after a full stop.
    static func text(from blocks: [RecognizedTextBlock]) -> String { TextLayout.text(blocks) }
}

enum TextLayout {
    fileprivate struct Line {
        var text: String
        /// Top left is zero.
        var box: CGRect
        /// Vision already reads columns one after the other.
        var order: Int

        var letterWidth: CGFloat { box.width / CGFloat(max(text.count, 1)) }
        /// How the first word begins. Many scripts have no capitals.
        enum Start { case small, big, other }
        var start: Start {
            guard let letter = text.first(where: { $0.isLetter || $0.isNumber }) else { return .big }
            return letter.isLowercase ? .small : letter.isUppercase || letter.isNumber ? .big : .other
        }
        var isEnd: Bool { text.last.map { ".!?:;\u{3002}\u{FF01}\u{FF1F}\u{2026}".contains($0) } == true }
        var isWide: Bool { text.last.map(TextLayout.isWithoutSpaces) == true || text.first.map(TextLayout.isWithoutSpaces) == true }
    }

    /// One line of the result.
    private struct Piece { var text: String; var lines: [Line] }

    static func text(_ blocks: [RecognizedTextBlock]) -> String {
        table(pieces(blocks)).sorted { $0.lines[0].order < $1.lines[0].order }.map(\.text).joined(separator: "\n")
    }

    /// Every paragraph, with the places of its lines in `blocks`.
    static func paragraphs(_ blocks: [RecognizedTextBlock]) -> [(text: String, lines: [Int])] {
        pieces(blocks).sorted { $0.lines[0].order < $1.lines[0].order }.map { ($0.text, $0.lines.map(\.order)) }
    }

    private static func pieces(_ blocks: [RecognizedTextBlock]) -> [Piece] {
        var lines = blocks.enumerated().compactMap { index, block -> Line? in
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Line(text: text, box: block.bounds, order: index)
        }
        // Arabic and Hebrew start on the right: the same rules in a mirror.
        if lines.filter({ isRightToLeft($0.text) }).count * 2 > lines.count {
            lines = lines.map { line in
                var line = line
                line.box.origin.x = -line.box.maxX
                return line
            }
        }
        return runs(lines).flatMap(joined)
    }

    // MARK: - Paragraphs

    /// Lines right under each other, with the same start, size and distance.
    private static func runs(_ lines: [Line]) -> [[Line]] {
        var left = lines.sorted { $0.box.midY < $1.box.midY }
        var runs: [[Line]] = []
        while !left.isEmpty {
            var run = [left.removeFirst()], step: CGFloat?, hanging: CGFloat?
            while let last = run.last {
                // The nearest line below, in the same column.
                guard let index = left.firstIndex(where: { line in
                    line.box.midY - last.box.midY > min(line.box.height, last.box.height) * 0.5
                        && min(line.box.maxX, last.box.maxX) - max(line.box.minX, last.box.minX) > min(line.box.width, last.box.width) * 0.3
                }) else { break }
                let next = left[index], height = (next.box.height + last.box.height) / 2, down = next.box.midY - last.box.midY
                let near = height * 0.7, indent = next.box.minX - run[0].box.minX
                // The second line of "1. Open the settings" can start under "Open".
                if hanging == nil, isItem(last.text), indent > near, indent < height * 4 { hanging = indent }
                guard max(next.box.height, last.box.height) < min(next.box.height, last.box.height) * 1.6,
                      down < height * 1.9, step.map({ abs(down - $0) < height * 0.35 }) ?? true,
                      abs(indent) < near || hanging.map({ abs(indent - $0) < near }) == true else { break }
                step = min(step ?? down, down)
                run.append(left.remove(at: index))
            }
            runs.append(run)
        }
        return runs
    }

    private static func joined(_ run: [Line]) -> [Piece] {
        guard !isTyped(run) else { return run.map { Piece(text: $0.text, lines: [$0]) } }
        // Lines that could be one paragraph, as far as their places tell.
        var parts = [[run[0]]]
        for index in run.indices.dropFirst() {
            if isFull(run, index) { parts[parts.count - 1].append(run[index]) } else { parts.append([run[index]]) }
        }
        return parts.flatMap { part -> [Piece] in
            let isProven = isParagraph(part)
            var pieces = [Piece(text: part[0].text, lines: [part[0]])]
            for index in part.indices.dropFirst() {
                if isHyphenated(part[index - 1].text, part[index].text) || isProven && continues(part, index) {
                    pieces[pieces.count - 1].text = glued(pieces[pieces.count - 1].text, part[index].text)
                    pieces[pieces.count - 1].lines.append(part[index])
                } else {
                    pieces.append(Piece(text: part[index].text, lines: [part[index]]))
                }
            }
            return pieces
        }
    }

    /// Every letter is as wide as the next one: a terminal, or code.
    private static func isTyped(_ run: [Line]) -> Bool {
        let widths = run.filter { $0.text.count >= 12 && !$0.isWide }.map(\.letterWidth)
        guard widths.count > 1, let widest = widths.max(), let narrowest = widths.min() else { return false }
        return widest - narrowest < widest * 0.01
    }

    /// Whether the line before the one at `index` ended because the next word
    /// had no room any more. Otherwise somebody ended it on purpose.
    private static func isFull(_ run: [Line], _ index: Int) -> Bool {
        let line = run[index - 1], next = run[index]
        guard !isExact(line.text), !isExact(next.text), !isItem(next.text) else { return false }
        let edge = run.map(\.box.maxX).max()!
        let word = next.isWide ? 2.2 : CGFloat(next.text.prefix { !$0.isWhitespace }.count) + 1.5
        guard line.box.maxX + word * next.letterWidth > edge else { return false }
        let least = line.isWide ? 10 : isHyphenated(line.text, next.text) ? 6 : line.text.hasSuffix(",") ? 12 : 20
        // "Are you coming? / not today" is two people.
        let isAnswered = line.isEnd && !line.isWide && next.start == .small && !run.contains { hasSentences($0.text) }
        return line.text.count >= least && !isAnswered
    }

    /// Short lines of a list or a chat are often about as long as each other,
    /// so the places alone prove nothing: the words have to show it too.
    private static func isParagraph(_ part: [Line]) -> Bool {
        if part.count < 2 { return false }
        if part.contains(where: { hasSentences($0.text) }) || part.indices.dropFirst().contains(where: { isHyphenated(part[$0 - 1].text, part[$0].text) }) { return true }
        // No capitals to go by, but nobody puts a comma in every short line.
        if part.contains(where: { $0.start == .other }) { return part.contains { hasBreak($0.text) } }
        // One sentence: it starts big, goes on small, and ends, or is long.
        return (part[0].start != .small || isItem(part[0].text)) && part.dropFirst().contains { $0.start == .small }
            && (part.last!.isEnd || part.map(\.text.count).max()! >= 40)
    }

    /// Whether the line at `index` of a paragraph goes on with the line before.
    private static func continues(_ part: [Line], _ index: Int) -> Bool {
        let line = part[index - 1], next = part[index]
        if next.start == .small || next.start == .other && !line.isEnd { return true }
        // After a full stop or with a capital it can also be a list of
        // sentences, so other lines have to show that this is a paragraph:
        // one as long as this, and one that starts small.
        let edge = part.map(\.box.maxX).max()!, width = edge - part.map(\.box.minX).min()!
        let hasTwin = part.indices.contains { $0 != index - 1 && part[$0].box.maxX > edge - width * 0.12 }
        return hasTwin && (next.isWide || next.start == .other || !line.text.hasSuffix(":") && part.contains { $0.start == .small })
    }

    /// A sentence ends in the middle of the line, and the next one starts.
    private static func hasSentences(_ text: String) -> Bool {
        text.range(of: #"[\p{Ll}\d]{3,}[.!?…]["'”’»)]*\s+["'“‘«¿¡(]*\p{Lu}"#, options: .regularExpression) != nil
    }

    private static func hasBreak(_ text: String) -> Bool {
        text.range(of: #"[，。、！？；]|[,.!?;،؟؛।]\s"#, options: .regularExpression) != nil
    }

    private static func glued(_ text: String, _ next: String) -> String {
        if isHyphenated(text, next) { return text.dropLast() + next }
        let isTight = text.last.map(isWithoutSpaces) == true || next.first.map(isWithoutSpaces) == true
        return text + (isTight ? "" : " ") + next
    }

    private static func isHyphenated(_ text: String, _ next: String) -> Bool {
        text.last.map { "-\u{2010}\u{00AD}".contains($0) } == true && text.dropLast().last?.isLetter == true && next.first?.isLowercase == true
    }

    // MARK: - Tables

    /// Short pieces side by side in at least two rows: one row a line, with a
    /// tab between the cells, so that Numbers and Excel take them apart again.
    private static func table(_ pieces: [Piece]) -> [Piece] {
        // "1. Lisbon" and "- 1200" with something else beside them are cells.
        func isCell(_ piece: Piece) -> Bool {
            guard piece.text.range(of: #"^(\d{1,3}[.)]\s|[\-\u2013+]\s*\d)"#, options: .regularExpression) != nil else { return false }
            let box = piece.lines[0].box
            let beside = pieces.filter { other in
                let place = other.lines[0].box
                return other.lines.count == 1 && !isItem(other.text) && abs(place.midY - box.midY) < min(place.height, box.height) * 0.5
            }
            // One word beside a numbered line can also be a menu next to a list.
            return beside.count > 1 || beside.count == 1 && (beside[0].text.contains(where: \.isNumber) || !piece.text.contains(where: \.isLetter))
        }
        let lists = pieces.map { $0.lines.count > 1 || isItem($0.text) && !isCell($0) }
        var result = zip(pieces, lists).filter(\.1).map(\.0)
        var rows: [[Piece]] = []
        for piece in zip(pieces, lists).filter({ !$0.1 }).map(\.0).sorted(by: { $0.lines[0].box.midY < $1.lines[0].box.midY }) {
            let box = piece.lines[0].box
            if let first = rows.last?.first?.lines[0].box, abs(box.midY - first.midY) < min(box.height, first.height) * 0.5 {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        var index = 0
        while index < rows.count {
            var end = index
            while end < rows.count, rows[end].count > 1,
                  end == index || rows[end][0].lines[0].box.midY - rows[end - 1][0].lines[0].box.midY < rows[end][0].lines[0].box.height * 4 { end += 1 }
            if end - index > 1, let made = cells(Array(rows[index..<end])) {
                result += made
                index = end
            } else {
                result += rows[index]
                index += 1
            }
        }
        return result
    }

    private static func cells(_ rows: [[Piece]]) -> [Piece]? {
        // Everything that overlaps from top to bottom is one column.
        var columns: [ClosedRange<CGFloat>] = []
        for box in rows.joined().map({ $0.lines[0].box }).sorted(by: { $0.minX < $1.minX }) {
            if let last = columns.last, box.minX < last.upperBound {
                columns[columns.count - 1] = last.lowerBound...max(last.upperBound, box.maxX)
            } else {
                columns.append(box.minX...box.maxX)
            }
        }
        // All rows stand where the table starts, one after the other.
        let order = rows.joined().map { $0.lines[0].order }.min()!
        var made: [Piece] = []
        for row in rows {
            var texts = [String](repeating: "", count: columns.count)
            for piece in row {
                guard let place = columns.firstIndex(where: { $0.contains(piece.lines[0].box.midX) }), texts[place].isEmpty else { return nil }
                texts[place] = piece.text
            }
            var line = row[0].lines[0]
            line.order = order
            made.append(Piece(text: texts.joined(separator: "\t"), lines: [line]))
        }
        return [Piece(text: made.map(\.text).joined(separator: "\n"), lines: made[0].lines)]
    }

    // MARK: - Kinds of lines

    /// "• Milk", "- Milk", "1. Milk", "a) Milk".
    static func isItem(_ text: String) -> Bool {
        text.range(of: #"^([•◦▪●○■□☐☑✓✔·∙*\-\u2013\u2014]\s+\S|[•◦▪●·∙]\S|(\d{1,3}|[A-Za-z])[.)]\s+\S|\d{1,3}[、．])"#, options: .regularExpression) != nil
    }

    /// Code, commands, links and serial numbers: every character counts.
    static func isExact(_ text: String) -> Bool {
        if text.range(of: exact, options: .regularExpression) != nil { return true }
        let words = text.split(separator: " ")
        // One word alone, with a slash, or with capitals and digits.
        if words.count == 1, text.contains("/") || text.contains("@") || text.contains("_") { return true }
        return words.count <= 4 && words.contains { word in
            word.count >= 6 && word.contains(where: \.isNumber) && word.contains { $0.isLetter && $0.isASCII }
                && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }
    }

    private static let exact = [
        #"^(\$|%|>|>>>|#|//|/\*|\*/|<)\s?\S"#,
        // A program people type at the start of a line.
        #"^(sudo|git|npm|npx|yarn|pnpm|brew|docker|kubectl|curl|wget|pip3?|python3?|ssh|scp|cd|ls|mkdir|chmod|cargo|apt|apt-get|xcodebuild|xcrun)\s+[a-z.~/\-]"#,
        #"^\S*(https?://|www\.)\S*$"#,
        #"\s--?[a-z][\w-]*(\s|=|$)|&&|\|\||->|=>|==|!=|<=|>=|::|\(\)|\);|</"#,
        #"[{}]\s*;?$|^[)\]}]"#,
        #"^[\w.\[\]"' ]+\s*[+\-*/]?=\s*\S"#,
    ].joined(separator: "|")

    // MARK: - Letters

    /// Chinese, Japanese and Thai are written without spaces.
    private static func isWithoutSpaces(_ letter: Character) -> Bool {
        guard let value = letter.unicodeScalars.first?.value else { return false }
        return switch value {
        case 0x0E00...0x0E7F, 0x3000...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x3FFFF: true
        default: false
        }
    }

    private static func isRightToLeft(_ text: String) -> Bool {
        text.unicodeScalars.first { $0.properties.isAlphabetic }.map { (0x0590...0x08FF).contains($0.value) || (0xFB1D...0xFEFC).contains($0.value) } == true
    }

    /// The fast reading turns letters it does not know into a guess: a Russian
    /// page comes out as "3aMeTMll llOAKy". It says it is sure about that too.
    static func isReal(_ lines: [String]) -> Bool {
        let words = lines.flatMap { $0.split(separator: " ") }.map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { $0.count > 1 }
        let odd = words.filter { word in
            word.unicodeScalars.contains { $0.value > 0x24F && !(0x2000...0x20CF).contains($0.value) || "*%$".unicodeScalars.contains($0) }
                || zip(word, word.dropFirst()).contains { $0.isLowercase && $1.isUppercase || $0.isNumber && $1.isLetter }
        }
        return !words.isEmpty && odd.count * 5 <= words.count
    }

    /// Vision sometimes writes "Type" or "MacBook" with Russian letters that
    /// look the same. Nobody could search or run that.
    static func untangled(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) else { return text }
        let letters = text.unicodeScalars.filter(\.properties.isAlphabetic)
        let isLatin = letters.filter { $0.value < 0x0250 }.count * 2 > letters.count
        return text.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            let twins = word.map { twin[$0] ?? $0 }
            guard twins.allSatisfy({ $0.unicodeScalars.allSatisfy { !(0x0400...0x04FF).contains($0.value) } }) else { return String(word) }
            // A capital in the middle is how names of products look.
            let isName = zip(word, word.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
            return isLatin || isName ? String(twins) : String(word)
        }.joined(separator: " ")
    }

    private static let twin: [Character: Character] = Dictionary(uniqueKeysWithValues: zip("АВЕЅІЈКМНОРСТХУаеѕіјкорсху", "ABESIJKMHOPCTXYaesijkopcxy"))
}
