import AppKit
import Vision

struct RecognizedTextBlock: Codable {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

/// A picture to read. Text of a normal display is small for Vision.
struct TextPage: @unchecked Sendable {
    let picture: CGImage
    var isSmall = false

    init(_ picture: CGImage, isSmall: Bool = false) { (self.picture, self.isSmall) = (picture, isSmall) }

    init?(_ image: NSImage) {
        guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        self.init(picture, isSmall: CGFloat(picture.width) < image.size.width * 1.5)
    }

    /// Vision looks at every picture in about the same size. On a large screen
    /// or a long page most text is then too small for it, and it finds nothing
    /// there without a word. So it gets one band after the other. Each has the
    /// end of the one before, so that no line is cut in both.
    func bands(splitsAcross: Bool = false) -> [(place: CGRect, zoom: CGFloat)] {
        let zoom: CGFloat = isSmall && (splitsAcross || picture.width <= 2_600) ? 2 : 1
        // Bands of another height work less well: in thin ones it finds less, too.
        let rows = Self.steps(picture.height, most: Int(940 / zoom), overlap: Int(160 / zoom))
        let columns = splitsAcross ? Self.steps(picture.width, most: Int(5_200 / zoom), overlap: Int(1_000 / zoom)) : [0..<picture.width]
        return rows.flatMap { row in columns.map { (CGRect(x: $0.lowerBound, y: row.lowerBound, width: $0.count, height: row.count), zoom) } }
    }

    static func steps(_ length: Int, most: Int, overlap: Int) -> [Range<Int>] {
        guard length > most else { return [0..<length] }
        let count = Int((Double(length - overlap) / Double(most - overlap)).rounded(.up))
        return (0..<count).map { index in
            let start = index * (length - most) / (count - 1)
            return start..<start + most
        }
    }

    func cut(_ place: CGRect, _ zoom: CGFloat) -> CGImage? {
        guard place.size != CGSize(width: picture.width, height: picture.height) || zoom != 1 else { return picture }
        return picture.cropping(to: place).map { zoom == 1 ? $0 : ImageEncoder.scaled($0, width: Int(place.width * zoom), height: Int(place.height * zoom)) }
    }
}

/// What does the reading. Tests put their own in.
struct TextReader: Sendable {
    /// What square codes say, like a QR code.
    var codes: @Sendable (TextPage) throws -> [String] = { try OCRService.codes(in: $0.picture) }
    /// Answers at once, but makes more mistakes and knows few languages. Nil
    /// when it does not know the languages of this Mac.
    var fast: (@Sendable (TextPage) throws -> [RecognizedTextBlock])? = {
        guard OCRService.fastKnowsTheLanguages else { return nil }
        return { try OCRService.recognize($0, level: .fast) }
    }()
    var accurate: @Sendable (TextPage) async throws -> [RecognizedTextBlock] = { try await TextHelper.lines(in: $0) }
    var quickDetails: @Sendable (TextPage) throws -> PrivateDetails.Found = { try PrivateDetails.text(in: $0, level: .fast) }
    var details: @Sendable (TextPage) async throws -> PrivateDetails.Found = { try await TextHelper.details(in: $0) }
    var faces: @Sendable (TextPage) throws -> [CGRect] = { try PrivateDetails.faces(in: $0.picture) }
    /// Whether it can read a page that is known.
    var isHealthy: @Sendable () async -> Bool = { await TextHelper.isHealthy() }
    /// Throws the reader of macOS away, so that it is built again. Not when
    /// that happened since the reading began. False when it did not help before.
    var repair: @Sendable (Date) async -> Bool = { await TextHelper.repair(since: $0) }

    /// For everything accurate. macOS throws the files of the reader away when
    /// the disk is nearly full, also while it is building it. Then it fails, or
    /// worse: it leaves out lines and says nothing. What the quick reading saw
    /// (`quick`) shows that, and when it does not, a page that is known. The
    /// second try is with a new reader.
    func carefully<Value>(_ quick: [CGRect]?, _ read: @Sendable () async throws -> Value, lines: @Sendable (Value) -> [CGRect]) async throws -> (value: Value, isWhole: Bool) {
        let start = Date(), first: Value?
        do { first = try await read() } catch {
            // Stopped, or the helper did not start: a new reader is no help.
            guard !(error is TextHelper.Stopped), await repair(start) else { throw error }
            first = nil
        }
        if let first {
            if OCRService.isConfirmed(lines(first), by: quick) { return (first, true) }
            // A photo can look like text to the quick one.
            if await isHealthy() { return (first, true) }
            guard await repair(start) else { return (first, false) }
        }
        try Task.checkCancellation()
        let value = try await read()
        return (value, !OCRService.isMuchMissing(from: lines(value), quick ?? []))
    }
}

final class OCRService {
    enum Found: Equatable {
        case text(String)
        case codes([String])
        case nothing
    }

    var reader = TextReader()

    /// Every line with its place. Throws when it could not be read, which is
    /// not the same as finding nothing.
    func lines(in image: NSImage, patience: Duration = .seconds(3)) async throws -> [RecognizedTextBlock] {
        guard let page = TextPage(image) else { throw CocoaError(.fileReadCorruptFile) }
        let reader = reader
        // Vision works on the calling thread; keep that off the main actor.
        let quick = await Task.detached(priority: .userInitiated) { (try? reader.fast?(page)) ?? [] }.value
        return try await lines(in: page, quick: quick, patience: patience)
    }

    /// The accurate reading can take a minute the first time. After `patience`
    /// the quick one answers for it, when that one can, and also when the
    /// accurate one fails.
    private func lines(in page: TextPage, quick: [RecognizedTextBlock], patience: Duration) async throws -> [RecognizedTextBlock] {
        // The places are right also when the words are a guess.
        let reader = reader, isSure = Self.isSure(quick), seen = reader.fast == nil ? nil : Self.boxes(quick)
        let careful = Task.detached(priority: .userInitiated) { () -> [RecognizedTextBlock] in
            let (lines, isWhole) = try await reader.carefully(seen, { try await reader.accurate(page) }, lines: Self.boxes)
            return isWhole || !isSure ? lines : Self.joined([lines, quick])
        }
        do {
            return try await withTaskCancellationHandler { try await Self.answer(of: careful, within: isSure ? patience : nil) ?? quick } onCancel: { careful.cancel() }
        } catch {
            guard isSure else { throw error }
            return quick
        }
    }

    private static func isSure(_ quick: [RecognizedTextBlock]) -> Bool { !quick.isEmpty && TextLayout.isReal(quick.map(\.text)) }

    /// Where words are. Icons and lines in a photo can look like a letter or two.
    static func boxes(_ lines: [RecognizedTextBlock]) -> [CGRect] { lines.filter { $0.text.filter(\.isLetter).count >= 5 }.map(\.bounds) }

    static func isMuchMissing(from lines: [CGRect], _ quick: [CGRect]) -> Bool { missing(from: lines, quick) > max(2, quick.count / 5) }

    /// Of one or two lines every one counts. Nil: there was no quick reading.
    static func isConfirmed(_ lines: [CGRect], by quick: [CGRect]?) -> Bool {
        guard let quick else { return false }
        return missing(from: lines, quick) <= (quick.count < 10 ? 0 : quick.count / 5)
    }

    private static func missing(from lines: [CGRect], _ quick: [CGRect]) -> Int {
        quick.filter { box in !lines.contains { $0.contains(CGPoint(x: box.midX, y: box.midY)) } }.count
    }

    /// The text or the code in a picture.
    func find(in image: NSImage, patience: Duration = .seconds(3)) async throws -> Found {
        guard let page = TextPage(image) else { throw CocoaError(.fileReadCorruptFile) }
        let reader = reader
        let quick = await Task.detached(priority: .userInitiated) { (try? reader.fast?(page)) ?? [] }.value
        // This has a part that macOS builds and throws away too.
        let search = Task.detached(priority: .userInitiated) { try reader.codes(page) }
        let answer = try? await Self.answer(of: search, within: patience), codes = answer ?? []
        if !codes.isEmpty, reader.fast != nil, quick.isEmpty || Self.isSure(quick), Self.isLittle(quick) { return .codes(codes) }
        do {
            let lines = try await lines(in: page, quick: quick, patience: patience)
            if !codes.isEmpty, Self.isLittle(lines) { return .codes(codes) }
            // Not when it was not able to look for codes, or when there are
            // words that it cannot read.
            if lines.isEmpty, answer == nil || Self.boxes(quick).count > 2 { throw CocoaError(.featureUnsupported) }
            return lines.isEmpty ? .nothing : .text(Self.text(from: lines))
        } catch {
            guard !codes.isEmpty else { throw error }
            return .codes(codes)
        }
    }

    /// "Scan me", and not a page that also has a code on it.
    private static func isLittle(_ lines: [RecognizedTextBlock]) -> Bool {
        lines.count <= 4 && lines.map(\.text.count).reduce(0, +) <= 100
    }

    /// Nil when it takes longer. The task goes on: the next time is quick.
    static func answer<Value>(of task: Task<Value, Error>, within limit: Duration?) async throws -> Value? {
        guard let limit else { return try await task.value }
        let first = AsyncStream<Result<Value, Error>?> { stream in
            Task { stream.yield(await task.result) }
            Task { try? await Task.sleep(for: limit); stream.yield(nil) }
        }
        for await answer in first { return try answer?.get() }
        return nil
    }

    // MARK: - Vision

    static func recognize(_ page: TextPage, level: VNRequestTextRecognitionLevel) throws -> [RecognizedTextBlock] {
        // Vision refuses images this small (a stray click-size selection).
        guard page.picture.width > 2, page.picture.height > 2 else { return [] }
        let bands = page.bands()
        return joined(try bands.enumerated().map { index, band in
            guard let picture = page.cut(band.place, band.zoom) else { throw CocoaError(.fileReadCorruptFile) }
            return try recognize(picture, level: level).compactMap { line in
                // In the part that two bands share, each has its half. The other
                // half of a line at the very edge is in the other one.
                let middle = line.bounds.midY / band.zoom + band.place.minY
                if index > 0, middle < (band.place.minY + bands[index - 1].place.maxY) / 2 - 4 { return nil }
                if index + 1 < bands.count, middle > (band.place.maxY + bands[index + 1].place.minY) / 2 + 4 { return nil }
                let bounds = line.bounds.applying(CGAffineTransform(scaleX: 1 / band.zoom, y: 1 / band.zoom)).offsetBy(dx: band.place.minX, dy: band.place.minY)
                return RecognizedTextBlock(text: line.text, bounds: bounds, confidence: line.confidence)
            }
        })
    }

    /// Lines of several readings, each once. Vision reads a column to its end
    /// before the next one, and its order says which lines belong together, so a
    /// line goes behind the one above it.
    static func joined(_ parts: [[RecognizedTextBlock]]) -> [RecognizedTextBlock] {
        var all = parts.first ?? []
        for part in parts.dropFirst() {
            for line in part where !all.contains(where: { PrivateDetails.isSame($0.bounds, line.bounds) }) {
                let above = all.indices.filter { index in
                    let box = all[index].bounds
                    return box.midY < line.bounds.midY && line.bounds.midY - box.midY < line.bounds.height * 5
                        && min(box.maxX, line.bounds.maxX) - max(box.minX, line.bounds.minX) > min(box.width, line.bounds.width) * 0.3
                }
                all.insert(line, at: above.max { all[$0].bounds.midY < all[$1].bounds.midY }.map { $0 + 1 } ?? all.count)
            }
        }
        return all
    }

    private static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> [RecognizedTextBlock] {
        let lines = try read(image, level: level, corrects: true)
        guard level == .accurate, lines.contains(where: { TextLayout.isExact($0.text) }) else { return lines }
        // Spelling help changes commands and codes. It can only be off for a
        // whole reading, so those lines come from a second one.
        guard let plain = try? read(image, level: level, corrects: false) else { return lines }
        return lines.map { line in
            guard TextLayout.isExact(line.text) else { return line }
            func shared(_ other: RecognizedTextBlock) -> CGFloat {
                let both = line.bounds.intersection(other.bounds), all = line.bounds.union(other.bounds)
                return both.isNull ? 0 : both.width * both.height / max(all.width * all.height, 1)
            }
            return plain.max { shared($0) < shared($1) }.flatMap { shared($0) > 0.7 ? $0 : nil } ?? line
        }
    }

    private static func read(_ image: CGImage, level: VNRequestTextRecognitionLevel, corrects: Bool) throws -> [RecognizedTextBlock] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = corrects
        request.recognitionLanguages = level == .accurate ? languages : languages.filter(fastLanguages.contains)
        // The list is a hint: with only the list, a Chinese page on an English
        // Mac would come out empty.
        request.automaticallyDetectsLanguage = true

        // Results are read after `perform` instead of in a completion handler:
        // on failure Vision both calls that handler and throws, and resuming a
        // continuation twice crashed the app.
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let size = CGSize(width: image.width, height: image.height)
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let rect = CGRect(
                x: box.origin.x * size.width,
                y: (1 - box.origin.y - box.height) * size.height,
                width: box.width * size.width,
                height: box.height * size.height
            )
            return RecognizedTextBlock(text: TextLayout.untangled(candidate.string), bounds: rect, confidence: candidate.confidence)
        }
    }

    /// Only square codes. Stripes are found in too many things that are none.
    static func codes(in image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .microQR, .aztec, .dataMatrix]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue).filter { !$0.isEmpty }
    }

    // MARK: - Languages

    static let languages = languages(for: Locale.preferredLanguages, known: known(.accurate))
    private static let fastLanguages = known(.fast)
    static let fastKnowsTheLanguages = languages.allSatisfy(fastLanguages.contains)
        && Locale.preferredLanguages.allSatisfy { !languages(for: [$0], known: fastLanguages, english: false).isEmpty }

    private static func known(_ level: VNRequestTextRecognitionLevel) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        return (try? request.supportedRecognitionLanguages()) ?? []
    }

    /// The languages of the Mac in the words of Vision, English last: letters
    /// of other languages next to English are read better that way.
    static func languages(for preferred: [String], known: [String], english: Bool = true) -> [String] {
        func parts(_ name: String) -> (Locale.LanguageCode?, Locale.Script?) {
            let full = Locale.Language(identifier: Locale.Language(identifier: name).maximalIdentifier)
            return (full.languageCode, full.script)
        }
        var found: [String] = []
        for name in preferred where parts(name).0 != "en" {
            let wanted = parts(name)
            if let match = known.first(where: { parts($0) == wanted }), !found.contains(match) { found.append(match) }
        }
        let isEnglish = preferred.contains { parts($0).0 == "en" }
        return english || isEnglish ? found + known.filter { $0 == "en-US" } : found
    }
}
