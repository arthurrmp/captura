import Vision

/// Finds what people usually hide before they share a picture: faces, emails,
/// phone numbers, card numbers and long keys. All of it on the Mac. It cannot
/// find everything, so the app always asks to check the rest.
enum PrivateDetails {
    /// In parts of the picture, with the origin at the bottom left like the
    /// canvas. `lines` is every line that was read, private or not.
    struct Found: Codable, Sendable {
        var areas: [CGRect] = []
        var lines: [CGRect] = []
    }

    static func text(in page: TextPage, level: VNRequestTextRecognitionLevel) throws -> Found {
        var found = Found()
        guard page.picture.width > 2, page.picture.height > 2 else { return found }
        for (place, zoom) in page.bands(splitsAcross: true) {
            guard let picture = page.cut(place, zoom) else { throw CocoaError(.fileReadCorruptFile) }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            // It would turn keys and names into words.
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: picture, options: [:]).perform([request])
            let lines = (request.results ?? []).compactMap { line in line.topCandidates(1).first.map { (line, $0) } }
            func whole(_ box: CGRect) -> CGRect { Self.whole(box, of: place, in: page.picture) }
            found.lines += lines.filter { $0.1.string.filter(\.isLetter).count >= 5 }.map { whole($0.0.boundingBox) }
            let areas = zip(lines, ranges(in: lines.map(\.1.string))).flatMap { line, ranges in
                ranges.map { whole((try? line.1.boundingBox(for: $0))?.boundingBox ?? line.0.boundingBox) }
            }
            found.areas = joined(found.areas, areas)
        }
        return found
    }

    /// In a large picture small faces are too small for Vision, so it looks at
    /// all of it for the large ones, and then at one piece after the other.
    static func faces(in picture: CGImage) throws -> [CGRect] {
        guard picture.width > 2, picture.height > 2 else { return [] }
        let whole = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        var pieces = [whole]
        for row in TextPage.steps(picture.height, most: 1_024, overlap: 300) {
            for column in TextPage.steps(picture.width, most: 1_024, overlap: 300) {
                pieces.append(CGRect(x: column.lowerBound, y: row.lowerBound, width: column.count, height: row.count))
            }
        }
        if pieces.count == 2 { pieces.removeLast() }
        return try pieces.reduce(into: []) { faces, place in
            guard let piece = place == whole ? picture : picture.cropping(to: place) else { return }
            let request = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: piece, options: [:]).perform([request])
            // Generous, so hair and chin are covered.
            faces = joined(faces, (request.results ?? []).map(\.boundingBox).map { Self.whole($0.insetBy(dx: -$0.width * 0.22, dy: -$0.height * 0.28), of: place, in: picture) })
        }
    }

    /// From parts of a piece, which counts from the top, to parts of the picture.
    private static func whole(_ box: CGRect, of place: CGRect, in picture: CGImage) -> CGRect {
        let (width, height) = (CGFloat(picture.width), CGFloat(picture.height))
        return CGRect(
            x: (place.minX + box.minX * place.width) / width, y: (height - place.maxY + box.minY * place.height) / height,
            width: box.width * place.width / width, height: box.height * place.height / height
        )
    }

    /// The same thing in two pieces is one, as large as both.
    static func joined(_ some: [CGRect], _ more: [CGRect]) -> [CGRect] {
        more.reduce(into: some) { all, area in
            if let same = all.firstIndex(where: { isSame($0, area) }) { all[same] = all[same].union(area) } else { all.append(area) }
        }
    }

    /// The cover of a text, in points of a picture that is `size` large.
    static func cover(_ part: CGRect, size: CGSize) -> CGRect {
        let area = CGRect(x: part.minX * size.width, y: part.minY * size.height, width: part.width * size.width, height: part.height * size.height)
        return area.insetBy(dx: -max(2, area.height * 0.1), dy: -max(2, area.height * 0.12)).intersection(CGRect(origin: .zero, size: size))
    }

    /// The same text, read twice.
    static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        let both = a.intersection(b)
        return !both.isNull && both.width * both.height > min(a.width * a.height, b.width * b.height) * 0.4
    }

    /// The private parts of each line, in reading order and without overlaps.
    static func ranges(in lines: [String]) -> [[Range<String.Index>]] {
        let ends = wrapped(lines)
        return zip(lines, ends).map { line, ends in
            var found = ends + matches(email, in: line) + matches(cutEmail, in: line)
            found += matches(iban, in: line).compactMap { isIBAN($0, in: line) }
            found += matches(digits, in: line).filter { isCard(line[$0]) }
            found += phones(in: line)
            found += matches(knownKey, in: line)
            found += matches(uuid, in: line)
            found += keys(in: line)
            return merged(found)
        }
    }

    static func emails(in line: String) -> [Range<String.Index>] { merged(matches(email, in: line) + matches(cutEmail, in: line)) }
    static func phoneNumbers(in line: String) -> [Range<String.Index>] { merged(phones(in: line)) }

    private static func merged(_ found: [Range<String.Index>]) -> [Range<String.Index>] {
        found.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { all, next in
            if let last = all.last, next.lowerBound < last.upperBound {
                all[all.count - 1] = last.lowerBound..<max(last.upperBound, next.upperBound)
            } else {
                all.append(next)
            }
        }
    }

    /// An address or a key that goes on in the next line: its two parts.
    private static func wrapped(_ lines: [String]) -> [[Range<String.Index>]] {
        var found = lines.map { _ in [Range<String.Index>]() }
        for index in lines.indices.dropLast() {
            let line = lines[index], next = lines[index + 1], seam = line.utf16.count
            guard let word = next.split(separator: " ").first else { continue }
            let isKeyPart = word.count >= 8 && word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
            // Not one that is complete, with a word of the next line behind it.
            let isWhole = matches(email, in: line).last?.upperBound == line.endIndex
            let both = line + word, whole = NSRange(location: 0, length: both.utf16.count)
            for pattern in (isWhole ? [] : [email]) + (isKeyPart ? [knownKey] : []) {
                guard let match = pattern.matches(in: both, range: whole).map(\.range).first(where: { $0.location < seam && NSMaxRange($0) > seam }),
                      let first = Range(NSRange(location: match.location, length: seam - match.location), in: line),
                      // "24.12.2026" is not the start of the address below it.
                      pattern !== email || line[first].contains("@") || line[first].contains("%40"),
                      let second = Range(NSRange(location: word.startIndex.utf16Offset(in: next), length: NSMaxRange(match) - seam), in: next) else { continue }
                found[index].append(first)
                found[index + 1].append(second)
            }
        }
        return found
    }

    // MARK: - Patterns

    private static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text, options: .caseInsensitive)
    }

    /// With room for the spaces that text recognition puts around the signs. In
    /// a link the @ is a %40.
    private static let email = pattern(#"[\p{L}\p{N}._%+'\x{2019}\-]+ ?(?:@|%40) ?[\p{L}\p{N}\-]+(?: ?\. ?[\p{L}\p{N}\-]{2,})+"#)
    /// Cut off in a narrow list. Only with its dots, or right after the @:
    /// react@latest and checkout@v4 are no addresses.
    private static let cutEmail = pattern(#"[\p{L}\p{N}._%+'\x{2019}\-]+\x{2026}?@(?:(?:\p{L}[\p{L}\p{N}.\-]*?)?(?:\.{2,}|\x{2026})|$)"#)
    /// The number of a bank account, in groups or not.
    private static let iban = pattern(#"(?<![\p{L}\p{N}])[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?(?![\p{L}\p{N}])"#)
    /// Digits in groups: a card, or not.
    private static let digits = pattern(#"(?<![\p{L}\p{N}])\d(?:[ \-]?\d){12,18}(?![\p{L}\p{N}])"#)
    /// Keys that say what they are, also when they are read in two parts.
    private static let knownKey = pattern(
        #"(?<![\p{L}\p{N}])(?:[srp]k[-_](?:live|test|proj|ant)?[-_]?|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|AKIA|ASIA|AIza|ya29\.|eyJ|GOCSPX-|shpat_|npm_|hf_|whsec_)(?:[\w\-.=+/]{10,}|[\w\-.=+/]{1,9} (?=\S*\d)[\w\-.=+/]{8,})(?: (?=\S*\d)[\w\-.=+/]{3,})*"#
    )
    private static let uuid = pattern(#"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)
    /// Long, without the signs that names, paths and links are made of.
    private static let run = pattern(#"[a-z0-9]{16,}"#)
    /// What stands between spaces and quotes: a key can have these signs too.
    private static let piece = pattern(#"[\w/+=\-.:~]+"#)
    /// KEY=value and token:value.
    private static let assigned = pattern(#"^[a-z_][\w.\-]*=(?=[^=])"#)
    private static let named = pattern(#"^[\w.\-]*(?:key|token|secret|password|passwd|bearer|auth):(?=.)"#)
    /// The parts of a link or a path.
    private static let step = pattern(#"[^/=:]+"#)
    private static let keyName = pattern(#"(?:key|token|secret|password|passwd|bearer|auth)\b"#)

    private static func matches(_ pattern: NSRegularExpression, in line: String, _ part: Range<String.Index>? = nil) -> [Range<String.Index>] {
        pattern.matches(in: line, range: NSRange(part ?? line.startIndex..<line.endIndex, in: line)).compactMap { Range($0.range, in: line) }
    }

    // MARK: - Is it one?

    /// The last digit of every card number is made from the others.
    private static func isCard(_ text: Substring) -> Bool {
        let digits = text.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { sum, next in
            let value = next.offset % 2 == 1 ? next.element * 2 : next.element
            return sum + (value > 9 ? value - 9 : value)
        }
        return sum % 10 == 0
    }

    /// The two digits after the country are made from the rest.
    private static func isIBAN(_ range: Range<String.Index>, in line: String) -> Range<String.Index>? {
        var range = range
        while !isIBAN(line[range]) {
            // The next word can look like a part of it.
            guard let space = line[range].lastIndex(of: " ") else { return nil }
            range = range.lowerBound..<space
        }
        return range
    }

    private static func isIBAN(_ text: Substring) -> Bool {
        let signs = text.uppercased().filter { $0 != " " }
        guard (15...34).contains(signs.count) else { return false }
        let rest = (signs.dropFirst(4) + signs.prefix(4)).reduce(0) { sum, sign in
            guard let value = sign.wholeNumberValue ?? sign.asciiValue.map({ Int($0) - 55 }) else { return sum }
            return (sum * (value > 9 ? 100 : 10) + value) % 97
        }
        return rest == 1
    }

    /// Keys are covered from end to end: a piece in the middle hides nothing.
    private static func keys(in line: String) -> [Range<String.Index>] {
        let name = matches(keyName, in: line).first
        return matches(piece, in: line).flatMap { piece -> [Range<String.Index>] in
            let text = line[piece]
            // Of a link or a path only the part that is a key.
            let isPath = text.contains("://") || text.hasPrefix("~/") || text.hasPrefix("/") && name == nil
            return isPath ? matches(step, in: line, piece) : [value(of: piece, in: line)]
        }.filter { part in
            matches(run, in: line, part).contains { isKey(line[$0], isNamed: name != nil) }
                || isRandom(line[part], isNamed: name.map { part.lowerBound >= $0.upperBound } ?? false)
        }
    }

    /// Without the name in front: KEY=..., token:...
    private static func value(of piece: Range<String.Index>, in line: String) -> Range<String.Index> {
        let name = matches(assigned, in: line, piece).first ?? matches(named, in: line, piece).first
        return (name?.upperBound ?? piece.lowerBound)..<piece.upperBound
    }

    /// Letters and digits all mixed up. Names have their digits in one place,
    /// and a time like 20261224T101530Z has almost no letters.
    private static func isKey(_ text: Substring, isNamed: Bool) -> Bool {
        let letters = text.filter(\.isLetter).count, groups = text.split { !$0.isNumber }.count
        guard letters >= 4 else { return false }
        return groups >= (isNamed ? 1 : 2)
    }

    /// Small letters, capitals and digits take turns all the time. In names,
    /// paths and versions they come in groups.
    private static func isRandom(_ text: Substring, isNamed: Bool) -> Bool {
        let kinds = text.filter { $0.isLetter || $0.isNumber }.map { $0.isNumber ? 0 : $0.isUppercase ? 1 : 2 }
        guard text.count >= (isNamed ? 16 : 20), kinds.contains(0), kinds.filter({ $0 > 0 }).count >= 4 else { return false }
        guard isNamed || Set(kinds).count == 3 else { return false }
        let changes = zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count
        return Double(changes) >= Double(kinds.count) * (isNamed ? 0.3 : 0.55)
    }

    private static let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue)
    private static let foreign = pattern(#"(?<![\p{L}\p{N}+])\+ ?\d[\d ().\-]{6,}\d(?!\d)"#)
    /// 07700 900123 and 030 12345678, or in shorter groups.
    private static let grouped = pattern(
        #"(?<![\p{L}\p{N}.,:/+\-])(?:0\d{5}[ \-]\d{3,4}|\(?0\d{1,4}\)?[ \-]\d{6,8}(?:-\d{1,4})?|\(?0?\d{1,4}\)?(?:[ .\-]\(?\d{2,5}\)?){1,4})(?![\p{L}\p{N}/:]|[.,\-]\d)"#
    )
    /// How numbers without a 0 or a + in front are written, and the digits
    /// they start with. Only these: figures in a table are groups of digits too,
    /// and the detector of the system takes all of them for phones.
    private static let shapes: [[Int]: ClosedRange<Character>] = [
        [3, 4]: "2"..."9", [3, 3, 4]: "1"..."9", [1, 3, 3, 4]: "1"..."1", // 555-123-4567
        [2, 5, 4]: "1"..."9", [2, 4, 4]: "1"..."9", [5, 4]: "9"..."9", // 11 98765-4321
        [3, 4, 4]: "1"..."1", [5, 5]: "6"..."9", [1, 3, 3, 2, 2]: "7"..."8", // China, India, Russia
        [3, 3, 3]: "5"..."9", [3, 2, 2, 2]: "6"..."9", [2, 3, 2, 2]: "1"..."9", [3, 7]: "3"..."3", // Spain, Poland, Italy
    ]

    private static let logWord = pattern(#"\b(?:HTTPS?|GET|POST|PUT|HEAD|PATCH|DELETE|PID|error|status|exit|code)\b|\d ?(?:ms|kb|b|s)\b"#)

    private static func phones(in line: String) -> [Range<String.Index>] {
        matches(foreign, in: line) + (matches(detector, in: line) + matches(grouped, in: line)).compactMap { range in
            // The next number in the row may have been taken for a part of it.
            var range = range
            while !isPhone(range, in: line) {
                guard let end = line[range].lastIndex(where: { !$0.isNumber }), line[range.lowerBound..<end].split(whereSeparator: { !$0.isNumber }).count > 2 else { return nil }
                range = range.lowerBound..<end
            }
            return range
        }
    }

    /// Dates, prices, versions and addresses of computers are digits in groups
    /// too, and must stay.
    private static func isPhone(_ range: Range<String.Index>, in line: String) -> Bool {
        let text = line[range].trimmingCharacters(in: .whitespaces)
        let groups = text.split { !$0.isNumber }.map(String.init)
        let count = groups.joined().count, sizes = groups.map(\.count)
        guard (7...15).contains(count), !text.contains(","), !text.contains("/"), !text.contains(":") else { return false }
        // 1 299 000, $1299 000, 640 000 kr
        let before = line[..<range.lowerBound].last { $0 != " " }, after = line[range.upperBound...].drop { $0 == " " }
        let isMoney = { (sign: Character?) in sign.map { $0.isCurrencySymbol || $0 == "%" } ?? false }
        if isMoney(before) || isMoney(after.first) || ["kr", "usd", "eur", "gbp", "brl", "nzd"].contains(where: after.lowercased().hasPrefix) { return false }
        func isYear(_ group: String) -> Bool { group.count == 4 && (group.hasPrefix("19") || group.hasPrefix("20")) }
        if text.hasPrefix("+") { return true }
        if text.contains("(") { return !isYear(groups[0]) }
        guard groups.count > 1 else { return count >= 10 && text.first != "1" || count == 9 && text.first == "0" }

        if text.first == "0" {
            // 04 12 2026 10 15, 01 20261224, 0.12.345.678
            if sizes.count > 2, sizes[0] == 2, sizes[1] == 2, isYear(groups[2]) { return false }
            if sizes == [2, 8], groups[1].hasPrefix("20") || groups[1].hasPrefix("19") { return false }
            if text.contains("."), sizes[0] == 1 { return false }
            // The numbers along a chart: 0 10 20 30 40.
            if sizes[0] == 1, groups.allSatisfy({ $0.hasSuffix("0") || $0.hasSuffix("5") }) { return false }
            // 021 884 6024, read without its first space.
            if sizes == [6, 4] || sizes == [6, 3] { return true }
            return count >= 9 && groups.count <= 5 && (sizes.allSatisfy { $0 <= 5 } || (6...8).contains(sizes[1]) && count <= 12)
        }
        guard shapes[sizes]?.contains(text.first!) == true else { return false }
        // 142.0.7444.176 is a version, 555.123.4567 is not.
        if text.contains(".") { return sizes == [3, 3, 4] }
        // 250 300 450 and 640 2026 are figures and years, 555-2026 is not.
        let isSpaced = !text.contains("-")
        // 200 1534 in a log.
        if isSpaced, sizes == [3, 4], !matches(logWord, in: line).isEmpty { return false }
        if isSpaced, groups.allSatisfy({ $0.hasSuffix("0") }) { return false }
        return !groups.contains(where: isYear) || sizes.suffix(3) == [3, 3, 4] || sizes == [3, 4] && !isSpaced
    }
}

private extension Character {
    var isCurrencySymbol: Bool { unicodeScalars.first?.properties.generalCategory == .currencySymbol }
}
