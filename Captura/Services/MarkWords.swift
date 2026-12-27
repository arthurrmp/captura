import AppKit
import FoundationModels
import NaturalLanguage

/// Understands "put an arrow on each name": which mark, and on which text. The
/// model that comes with macOS does it. So it costs nothing, needs no key, and
/// nothing leaves this Mac.
///
/// It is a small model, and takes words too literally: for "an arrow on each
/// folder" it finds the word "Folder". So with a key, the service looks where the
/// marks go (`PictureAI.places`), and this only says that they are marks. Covers
/// are always found here: what somebody wants to hide does not go out for that.
///
/// It only chooses. Captura draws the marks, and they are like any other.
struct MarkWords: Sendable {
    enum Kind: String, CaseIterable, Sendable { case arrow, box, highlight, blur, number }
    /// What can be found by its look is not left to the model: it forgets one
    /// email of three, and that one stays readable.
    @Generable enum Thing: String, Sendable { case emails, phones, prices, dates, links, people, other }

    struct Wish: Equatable, Sendable { let kind: Kind, thing: Thing }

    static let usual: MarkWords = {
        #if DEBUG
        // A test is the same on every Mac.
        if TestRun.isActive { return MarkWords(isReady: { false }) }
        #endif
        return MarkWords()
    }()

    /// False without Apple Intelligence, and while macOS is still loading it.
    var isReady: @Sendable () -> Bool = { SystemLanguageModel.default.isAvailable }
    /// Nil when the picture itself should change.
    var wish: @Sendable (_ words: String) async throws -> Wish? = MarkWords.askedWish
    /// Which of these texts are meant.
    var choose: @Sendable (_ words: String, _ texts: [String]) async throws -> [Int] = MarkWords.askedChoice

    // MARK: - Asking the model of macOS

    @Generable enum Action: String { case arrow, box, highlight, blur, number, change }
    @Generable struct Wanted {
        @Guide(description: "What to do") var wish: Action
        @Guide(description: "What to do it with") var thing: Thing
    }
    @Generable struct Chosen {
        @Guide(description: "The numbers of the lines that are meant, and of no other lines") var lines: [Int]
    }

    /// Every word here was tried with 70 wishes. Try them again before changing
    /// one: `--test-regressions ai-wishes`.
    @Sendable private static func askedWish(_ words: String) async throws -> Wish? {
        let session = LanguageModelSession(instructions: """
            A person looks at a screenshot and says what they want, in any language. First say which of these it is.
            arrow: only when they say arrow or point.
            box: draw a frame, a box, a rectangle, a ring or a circle around something.
            highlight: mark or underline something like with a yellow pen.
            blur: hide, cover, censor, black out or blur something that can be read. Not remove.
            number: put the numbers 1, 2, 3 on things.
            change: everything else. The picture itself becomes different: remove, delete or erase something, add something, correct something, other colors, another text, another background, translate, another style.

            Then say with what.
            emails: every email address. phones: every phone number. prices: every price or amount of money. dates: every date. links: every web address. people: the name of every person.
            other: anything else.

            Examples:
            "a ring around the logo": box, other
            "take the tree away": change, other
            "correct the spelling": change, other
            "point at the menu": arrow, other
            "count the photos with numbers": number, other
            """)
        let wanted = try await session.respond(to: words, generating: Wanted.self, options: GenerationOptions(sampling: .greedy)).content
        return Kind(rawValue: wanted.wish.rawValue).map { Wish(kind: $0, thing: wanted.thing) }
    }

    @Sendable private static func askedChoice(_ words: String, _ texts: [String]) async throws -> [Int] {
        var found: [Int] = []
        for part in parts(of: texts) {
            try Task.checkCancellation()
            let session = LanguageModelSession(instructions: "You get the lines of text in a screenshot, each with its number, and what a person wants to do with some of them. Say which lines are meant. Look at every line. Titles, buttons and labels are only meant when the person asks for them. When no line fits, choose none.")
            let page = part.map { "\($0 + 1): \(texts[$0].prefix(longest))" }.joined(separator: "\n")
            let chosen = try await session.respond(to: "\(page)\n\nThe person wants: \(words)", generating: Chosen.self, options: GenerationOptions(sampling: .greedy)).content.lines
            found += part.filter { chosen.contains($0 + 1) }
        }
        return found
    }

    /// The model takes only some pages of text at once.
    private static let longest = 90
    static func parts(of texts: [String]) -> [Range<Int>] {
        var parts: [Range<Int>] = [], start = 0, length = 0
        for (index, text) in texts.enumerated() {
            let more = min(longest, text.count) + 6
            if length + more > 4_000, index > start {
                parts.append(start..<index)
                (start, length) = (index, 0)
            }
            length += more
        }
        return start < texts.count ? parts + [start..<texts.count] : parts
    }

    // MARK: - What is meant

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

    func targets(for words: String, _ wish: Wish, in lines: [RecognizedTextBlock]) async throws -> [Target] {
        let found = lines.flatMap { line in Self.ranges(of: wish.thing, in: line.text).map { (line, $0) } }
        if !found.isEmpty {
            let asked = Self.asked(found.map(\.0), of: lines, for: words, isSafe: wish.kind == .blur)
            return zip(found, asked).filter(\.1).map { Self.target($0.0.0, $0.0.1) }
        }
        // One column after the other: in another order the model gets lost.
        let all = TextLayout.paragraphs(lines), columns = Self.columns(all.map { text in text.lines.dropFirst().reduce(lines[text.lines[0]].bounds) { $0.union(lines[$1].bounds) } }), texts = columns.flatMap { $0.map { all[$0] } }
        // An address beside the name is not a name.
        let chosen = try await choose(words, texts.map(\.text)).filter { texts.indices.contains($0) && (wish.thing != .people || !texts[$0].text.contains { $0.isNumber || $0 == "@" } || Self.name(in: texts[$0].text) != nil) }
        return Self.corrected(chosen, in: columns.map(\.count), wish).map { index in
            let own = texts[index].lines.map { lines[$0] }
            if wish.thing == .people, own.count == 1, let name = Self.name(in: own[0].text) { return Self.target(own[0], name) }
            return Target(lines: own.map { .init(whole: $0.bounds) })
        }
    }

    // MARK: - What a service has found

    /// What it chooses from: a sentence is one thing, also on several lines.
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

    /// What stands under each other with the same start or the same end, in the
    /// order of reading.
    static func columns(_ boxes: [CGRect]) -> [[Int]] {
        var columns: [[Int]] = []
        for index in boxes.indices.sorted(by: { boxes[$0].midY < boxes[$1].midY }) {
            let box = boxes[index]
            let own = columns.indices.filter { column in
                let last = boxes[columns[column].last!], height = min(last.height, box.height)
                return (abs(last.minX - box.minX) < height * 0.6 || abs(last.maxX - box.maxX) < height * 0.3) && max(last.height, box.height) < height * 1.5
                    && box.minY >= last.maxY - height * 0.5 && box.minY - last.maxY < height * 8
            }
            if let nearest = own.min(by: { abs(boxes[columns[$0].last!].minX - box.minX) < abs(boxes[columns[$1].last!].minX - box.minX) }) { columns[nearest].append(index) } else { columns.append([index]) }
        }
        return columns
    }

    /// In a long column the model stops too early, or takes one line of the next
    /// column with it. `counts` is how long each column is.
    static func corrected(_ chosen: [Int], in counts: [Int], _ wish: Wish) -> [Int] {
        var start = 0, parts: [(column: Range<Int>, own: [Int], isMeant: Bool)] = []
        for count in counts {
            let column = start..<start + count, own = column.filter(chosen.contains)
            // Three in a row: in a card with a name, a job and an address the
            // lines between the names are not meant.
            let isList = zip(own, own.dropFirst(2)).contains { $1 - $0 == 2 }
            parts.append((column, own, isList && Double(own.count) >= Double(count) * (wish.thing == .people ? 0.4 : 0.6)))
            start += count
        }
        let hasList = parts.contains(where: \.isMeant)
        return parts.flatMap { column, own, isMeant -> [Int] in
            // The first one can be the name of the column.
            if isMeant { return Array(own[0] == column.lowerBound ? column : column.dropFirst()) }
            return hasList && wish.kind != .blur && column.count > 2 && own.count * 3 <= column.count ? [] : own
        }
    }

    private static func target(_ line: RecognizedTextBlock, _ range: Range<String.Index>) -> Target {
        let isAll = line.text[..<range.lowerBound].allSatisfy(\.isWhitespace) && line.text[range.upperBound...].allSatisfy(\.isWhitespace)
        return Target(lines: [.init(whole: line.bounds, part: isAll ? nil : line.place(of: range))])
    }

    /// "Maria's email" is the one in the row where it says Maria. A cover too
    /// many is better than one too few, so for those it takes a name.
    private static func asked(_ found: [RecognizedTextBlock], of lines: [RecognizedTextBlock], for words: String, isSafe: Bool) -> [Bool] {
        func parts(_ text: String) -> [String] { text.split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        func plain(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let usual: Set = ["the", "all", "and", "each", "every", "with", "for", "put", "one", "number", "numbers", "phone", "phones", "price", "prices", "cost", "costs", "date", "dates", "link", "links", "email", "emails", "mail", "address", "addresses"]
        let clues = Set(parts(words).dropFirst().filter { $0.count >= 3 && (!isSafe || $0.first!.isUppercase) }.map(plain)).subtracting(usual)
        let fits = found.map { one in
            lines.contains { line in
                abs(line.bounds.midY - one.bounds.midY) < min(line.bounds.height, one.bounds.height) / 2 && !clues.isDisjoint(with: parts(line.text).map(plain))
            }
        }
        return fits.contains(true) ? fits : found.map { _ in true }
    }

    static func ranges(of thing: Thing, in text: String) -> [Range<String.Index>] {
        switch thing {
        case .emails: return PrivateDetails.emails(in: text)
        case .phones: return PrivateDetails.phoneNumbers(in: text)
        case .prices: return text.ranges(of: price)
        case .dates:
            let all = detected(.date, in: text)
            guard all.isEmpty, text.contains(where: \.isNumber) else { return all }
            // macOS finds "24 December 2026", but not "Due on 24 December 2026".
            return text.indices.dropFirst().lazy.filter { text[$0].isNumber && !text[text.index(before: $0)].isNumber }.prefix(4).map { detected(.date, in: text, from: $0) }.first { !$0.isEmpty } ?? []
        case .links: return detected(.link, in: text).filter { !text[$0].contains("@") }
        case .people, .other: return []
        }
    }

    nonisolated(unsafe) private static let price = try! Regex(#"(?:(?:[A-Z]{1,3}\$|\p{Sc}|\b(?:USD|EUR|GBP|NZD|AUD|CAD|BRL|CHF|JPY)\b)\s?\d(?:[\d.,'\x{2019}\x{202F}\x{A0}]*\d)?|\b\d(?:[\d.,'\x{2019}\x{202F}\x{A0}]*\d)?\s?(?:\p{Sc}|(?:USD|EUR|GBP|NZD|AUD|CAD|BRL|CHF|JPY|kr|zł|Kč)\b))"#)

    private static func detected(_ kind: NSTextCheckingResult.CheckingType, in text: String, from start: String.Index? = nil) -> [Range<String.Index>] {
        guard let detector = try? NSDataDetector(types: kind.rawValue) else { return [] }
        // On a copy: it looks at what is before the range, too.
        let part = String(text[(start ?? text.startIndex)...]), skipped = text.distance(from: text.startIndex, to: start ?? text.startIndex)
        return detector.matches(in: part, range: NSRange(part.startIndex..., in: part)).compactMap { Range($0.range, in: part) }.map { range in
            func place(_ index: String.Index) -> String.Index { text.index(text.startIndex, offsetBy: skipped + part.distance(from: part.startIndex, to: index)) }
            return place(range.lowerBound)..<place(range.upperBound)
        }
    }

    /// "Priya Nair" in "Signed in as Priya Nair". Not in a short text: of "Ana
    /// Costa" macOS only knows the "Ana".
    static func name(in text: String) -> Range<String.Index>? {
        guard text.split(separator: " ").count > 3 else { return nil }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var names: [Range<String.Index>] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if tag == .personalName { names.append(range) }
            return true
        }
        return names.count == 1 ? names[0] : nil
    }
}
