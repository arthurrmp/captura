import Vision

/// Finds what people usually hide before they share a picture: faces, emails,
/// phone numbers, card numbers and long keys. All of it on the Mac. It cannot
/// find everything, so the app always asks to check the rest.
enum PrivateDetails {
    struct Found {
        var text: [CGRect] = []
        var faces: [CGRect] = []
    }

    /// Where they are, in points of a picture that is `size` large.
    static func find(in picture: CGImage, size: CGSize) -> Found {
        guard picture.width > 2, picture.height > 2 else { return Found() }
        let text = VNRecognizeTextRequest(), faces = VNDetectFaceRectanglesRequest()
        text.recognitionLevel = .accurate
        // It would turn keys and names into words.
        text.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: picture, options: [:])
        try? handler.perform([faces])
        try? handler.perform([text])

        // Vision boxes are normalized, with the origin at the bottom left like
        // the canvas.
        func rect(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width, height: box.height * size.height)
        }
        var found = Found()
        // Generous, so hair and chin are covered.
        found.faces = (faces.results ?? []).map { rect($0.boundingBox) }.map { $0.insetBy(dx: -$0.width * 0.22, dy: -$0.height * 0.28) }

        let lines = (text.results ?? []).compactMap { line in line.topCandidates(1).first.map { (line, $0) } }
        for ((line, candidate), ranges) in zip(lines, ranges(in: lines.map(\.1.string))) {
            for range in ranges {
                let box = (try? candidate.boundingBox(for: range))?.boundingBox ?? line.boundingBox
                let area = rect(box)
                found.text.append(area.insetBy(dx: -max(3, area.height * 0.2), dy: -max(2, area.height * 0.12)))
            }
        }
        return found
    }

    /// The private parts of each line, in reading order and without overlaps.
    static func ranges(in lines: [String]) -> [[Range<String.Index>]] {
        lines.map { line in
            var found = matches(email, in: line)
            found += matches(digits, in: line).filter { isCard(line[$0]) }
            found += phones(in: line)
            found += matches(knownKey, in: line)
            found += matches(uuid, in: line)
            let hasName = !matches(keyName, in: line).isEmpty
            found += matches(run, in: line).filter { isKey(line[$0], isNamed: hasName) }
            return found.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { all, next in
                if let last = all.last, next.lowerBound < last.upperBound {
                    all[all.count - 1] = last.lowerBound..<max(last.upperBound, next.upperBound)
                } else {
                    all.append(next)
                }
            }
        }
    }

    // MARK: - Patterns

    private static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text, options: .caseInsensitive)
    }

    /// With room for the spaces that text recognition puts around the signs.
    private static let email = pattern(#"[\p{L}\p{N}._%+\-]+ ?@ ?[\p{L}\p{N}\-]+(?: ?\. ?[\p{L}\p{N}\-]{2,})+"#)
    /// Digits in groups: a card, or not.
    private static let digits = pattern(#"(?<![\p{L}\p{N}])\d(?:[ \-]?\d){12,18}(?![\p{L}\p{N}])"#)
    /// Keys that say what they are, also when they are read in two parts.
    private static let knownKey = pattern(
        #"(?<![\p{L}\p{N}])(?:[srp]k[-_](?:live|test|proj|ant)?[-_]?|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|AKIA|ASIA|AIza|ya29\.|eyJ|shpat_|npm_|hf_|whsec_)[\w\-.=+/]{10,}(?: (?=\S*\d)[\w\-.=+/]{6,})*"#
    )
    private static let uuid = pattern(#"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)
    /// Long, without the signs that names, paths and links are made of.
    private static let run = pattern(#"[a-z0-9]{16,}"#)
    private static let keyName = pattern(#"(?:key|token|secret|password|passwd|bearer|auth)\b"#)

    private static func matches(_ pattern: NSRegularExpression, in line: String) -> [Range<String.Index>] {
        pattern.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { Range($0.range, in: line) }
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

    /// Letters and digits all mixed up. Names have their digits in one place,
    /// and a time like 20261224T101530Z has almost no letters.
    private static func isKey(_ text: Substring, isNamed: Bool) -> Bool {
        let letters = text.filter(\.isLetter).count, groups = text.split { !$0.isNumber }.count
        guard letters >= 4 else { return false }
        return groups >= (isNamed ? 1 : 2)
    }

    private static let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue)
    private static let foreign = pattern(#"(?<![\p{L}\p{N}+])\+ ?\d[\d ().\-]{6,}\d(?!\d)"#)
    private static let grouped = pattern(#"(?<![\p{L}\p{N}.,:/+\-])\(?0?\d{1,4}\)?(?:[ .\-]\(?\d{2,5}\)?){1,4}(?![\p{L}\p{N}/:]|[.,\-]\d)"#)

    private static func phones(in line: String) -> [Range<String.Index>] {
        matches(foreign, in: line) + (matches(detector, in: line) + matches(grouped, in: line)).filter { isPhone($0, in: line) }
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
        if text.hasPrefix("+") || text.contains("(") { return true }
        guard groups.count > 1 else { return count >= 10 && text.first != "1" || count == 9 && text.first == "0" }
        if sizes[0] <= 2, sizes.dropFirst().allSatisfy({ $0 == 3 }), groups[0].first != "0" { return false }
        // 2026-12-24, 24.12.2026, 2025 - 2026
        if sizes.contains(4), groups.contains(where: { $0.count == 4 && ($0.hasPrefix("19") || $0.hasPrefix("20")) }),
           groups.count <= 3, count == 8 { return false }
        if text.contains(".") {
            // 142.0.7444.176 is a version, 555.123.4567 and 01.23.45.67.89 are not.
            return sizes == [3, 3, 4] || groups.count >= 4 && sizes.allSatisfy { $0 == 2 }
        }
        // Three digits and four at least somewhere, or pairs: 021 123 4567, 06 12 34 56 78.
        return sizes == [3, 4] || count >= 9 && groups.count <= 5 && sizes.allSatisfy { $0 <= 5 }
    }
}

private extension Character {
    var isCurrencySymbol: Bool { unicodeScalars.first?.properties.generalCategory == .currencySymbol }
}
