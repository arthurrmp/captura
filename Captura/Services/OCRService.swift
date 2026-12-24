import AppKit
import Vision

struct RecognizedTextBlock {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

/// What does the reading. Tests put their own in.
struct TextReader: Sendable {
    /// What square codes say, like a QR code.
    var codes: @Sendable (CGImage) -> [String] = { OCRService.codes(in: $0) }
    /// Answers at once, but makes more mistakes and knows few languages. Nil
    /// when it does not know the languages of this Mac.
    var fast: (@Sendable (CGImage) throws -> [RecognizedTextBlock])? = {
        guard OCRService.fastKnowsTheLanguages else { return nil }
        return { try OCRService.recognize($0, level: .fast) }
    }()
    var accurate: @Sendable (CGImage) throws -> [RecognizedTextBlock] = { try OCRService.recognize($0, level: .accurate) }
    /// Runs before the first accurate reading, which can take a minute.
    var prepare: @Sendable () async -> Void = { await TextPreparation.run() }
}

final class OCRService {
    enum Found: Equatable {
        case text(String)
        case codes([String])
        case nothing
    }

    var reader = TextReader()

    /// Every line with its place, nothing when it fails.
    func recognizeText(in image: NSImage) async -> [RecognizedTextBlock] { (try? await lines(in: image)) ?? [] }

    /// The same for the editor, which says so when it fails.
    func lines(in image: NSImage) async throws -> [RecognizedTextBlock] {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw CocoaError(.fileReadCorruptFile) }
        let reader = reader
        // Vision works on the calling thread; keep that off the main actor.
        return try await Task.detached(priority: .userInitiated) { try reader.accurate(cgImage) }.value
    }

    /// The text or the code in a picture. Throws when it could not be read,
    /// which is not the same as finding nothing.
    ///
    /// The accurate reading can take a minute the first time. After
    /// `patience` the fast one answers for it, when that one can.
    func find(in image: NSImage, patience: Duration = .seconds(2)) async throws -> Found {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw CocoaError(.fileReadCorruptFile) }
        let reader = reader
        // Before the accurate one: while that one is loading, everything else
        // in Vision waits for it too.
        let (codes, quick) = await Task.detached(priority: .userInitiated) {
            (reader.codes(cgImage), (try? reader.fast?(cgImage)) ?? [])
        }.value
        let isSure = !quick.isEmpty && TextLayout.isReal(quick.map(\.text))
        if !codes.isEmpty, reader.fast != nil, quick.isEmpty || isSure, Self.isLittle(quick) { return .codes(codes) }

        let careful = Task.detached(priority: .userInitiated) {
            await reader.prepare()
            return try reader.accurate(cgImage)
        }
        do {
            let lines = try await Self.answer(of: careful, within: isSure ? patience : nil) ?? quick
            if !codes.isEmpty, Self.isLittle(lines) { return .codes(codes) }
            return lines.isEmpty ? .nothing : .text(Self.text(from: lines))
        } catch {
            if !codes.isEmpty { return .codes(codes) }
            guard isSure else { throw error }
            return .text(Self.text(from: quick))
        }
    }

    /// "Scan me", and not a page that also has a code on it.
    private static func isLittle(_ lines: [RecognizedTextBlock]) -> Bool {
        lines.count <= 4 && lines.map(\.text.count).reduce(0, +) <= 100
    }

    /// Nil when it takes longer. The task goes on: the next time is quick.
    private static func answer<Value>(of task: Task<Value, Error>, within limit: Duration?) async throws -> Value? {
        guard let limit else { return try await task.value }
        let first = AsyncStream<Result<Value, Error>?> { stream in
            Task { stream.yield(await task.result) }
            Task { try? await Task.sleep(for: limit); stream.yield(nil) }
        }
        for await answer in first { return try answer?.get() }
        return nil
    }

    // MARK: - Vision

    static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> [RecognizedTextBlock] {
        // Vision refuses images this small (a stray click-size selection).
        guard image.width > 2, image.height > 2 else { return [] }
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
    static func codes(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .microQR, .aztec, .dataMatrix]
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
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
