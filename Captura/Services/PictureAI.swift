import AppKit
import ImageIO

/// Changes a picture with words, or says where the marks go that somebody wants
/// on it. A service on the internet does it, and the person pays that service
/// with a key of their own (`AIKey`).
///
/// Nothing else in Captura sends a picture anywhere. This one goes out only
/// when somebody writes what should change and presses the button, and what is
/// covered goes out covered.
enum PictureAI {
    enum Service: String, Codable, CaseIterable, Sendable {
        case google, openAI

        var name: String { self == .google ? "Google" : "OpenAI" }
        var keyPage: URL { URL(string: self == .google ? "https://aistudio.google.com/api-keys" : "https://platform.openai.com/settings/organization/api-keys")! }
        /// Where people pay.
        var accountPage: URL { URL(string: self == .google ? "https://aistudio.google.com/billing" : "https://platform.openai.com/settings/organization/billing/overview")! }
        /// Where people say who they are.
        var verifyPage: URL { self == .google ? keyPage : URL(string: "https://platform.openai.com/settings/organization/general")! }

        /// Whose key this is. Nil when it does not say.
        init?(key: String) {
            if key.hasPrefix("sk-") { self = .openAI } else if key.hasPrefix("AIza") || key.hasPrefix("AQ.") { self = .google } else { return nil }
        }

        fileprivate var address: URL { URL(string: self == .google ? "https://generativelanguage.googleapis.com/v1beta/" : "https://api.openai.com/v1/")! }
    }

    struct Model: Codable, Hashable, Sendable {
        let id: String, title: String

        /// "Nano Banana 2" of "Gemini 3.1 Flash Image (Nano Banana 2)", for
        /// where there is little room.
        var shortTitle: String {
            let name = title.firstMatch(of: /\((.+)\)$/).map { String($0.output.1) } ?? title
            return name.count > 24 ? name.prefix(23) + "\u{2026}" : name
        }

        /// The last number in "Gemini 3.1 Flash Image (Nano Banana 2)".
        var version: [Int] {
            title.matches(of: /\d+(\.\d+)*/).last.map { $0.output.0.split(separator: ".").compactMap { Int($0) } } ?? []
        }
        var idVersion: [Int] { id.firstMatch(of: /\d+(\.\d+)*/).map { $0.output.0.split(separator: ".").compactMap { Int($0) } } ?? [] }
        /// "flare" is the quick one of OpenAI. The other costs the same and is better at
        /// changing a picture, so it is also what OpenAI takes when nobody says a name.
        var isSpecial: Bool {
            let words = (id + " " + title).lowercased().split { !$0.isLetter }
            return ["lite", "mini", "flare", "pro", "ultra", "max", "preview", "experimental", "exp"].contains { words.contains($0) }
        }
        /// How much work a picture is, at OpenAI. When nobody says it, the service decides
        /// that each time, and nobody knows the price before. What is "high" since 2.5 was
        /// "medium" until then: the same work, and `AIPrices.Use.usual` is for that.
        var quality: String { idVersion.lexicographicallyPrecedes([2, 5]) ? "medium" : "high" }
    }

    enum Problem: Error, Equatable {
        case offline, slow, busy, wrongKey, noKey, noCredit, refused, notVerified, modelGone, noModel, noList, tooLong, noPicture
        /// It did not take the request, so it made nothing and costs nothing.
        case unfit(String)
        /// What the service says about it.
        case other(String)
    }

    // MARK: - Asking

    /// The models that can change pictures, the newest first. No name of one is
    /// in this app: they come and go every few months. Costs nothing, so it is
    /// also how a key is checked.
    static func models(of service: Service, key: String) async throws -> (pictures: [Model], readers: [Model]) {
        let data: Data
        do {
            data = try await answer(to: request(service, service == .google ? "models?pageSize=1000" : "models", key: key))
        } catch Problem.unfit(let words) where words.contains("api.model.read") {
            throw Problem.noList
        }
        let list = try? JSONDecoder().decode(ModelList.self, from: data), today = Date().formatted(.iso8601.year().month().day())
        let found: [Model] = service == .google
            ? (list?.models ?? []).filter(\.makesPictures).map { model in
                let id = model.name.replacingOccurrences(of: "models/", with: "")
                return Model(id: id, title: model.displayName ?? title(id))
            }
            : (list?.data ?? []).sorted { ($0.created ?? 0) > ($1.created ?? 0) }
                .filter { $0.id.contains("image") && ($0.shutdown_date ?? "9999") > today }.map { Model(id: $0.id, title: title($0.id)) }
                // The same ones are there again with a date.
                .filter { $0.id.range(of: "-\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) == nil }
        // Some are there under two names. The one that stays is not a trial.
        var titles = Set<String>()
        let all = (found.filter { !$0.id.contains("preview") } + found.filter { $0.id.contains("preview") }).filter { titles.insert($0.title).inserted }
        guard !all.isEmpty else { throw Problem.noModel }
        let pictures = all.enumerated().sorted { one, other in
            let (a, b) = (one.element.version, other.element.version)
            return a == b ? one.offset < other.offset : b.lexicographicallyPrecedes(a)
        }.map(\.element)
        return (pictures, readers(service == .google ? (list?.models ?? []).map { ($0.name.replacingOccurrences(of: "models/", with: ""), $0.displayName) } : (list?.data ?? []).map { ($0.id, nil) }, service))
    }

    /// Those that look at a picture and answer with words, the newest first. At
    /// Google the quick one is good at it, and less than a cent. OpenAI calls
    /// them all in another way, so there the price decides (`AIPrices.reader`).
    private static func readers(_ all: [(id: String, title: String?)], _ service: Service) -> [Model] {
        all.filter { $0.id.wholeMatch(of: service == .google ? /gemini-\d+(?:\.\d+)*-flash/ : /gpt-\d+(?:\.\d+)*(?:-[a-z]+)?/) != nil }
            .map { Model(id: $0.id, title: $0.title ?? title($0.id)) }.sorted { $1.idVersion.lexicographicallyPrecedes($0.idVersion) }
    }

    /// The newest of the usual kind. The small ones do worse and the large ones
    /// cost much more, so nobody gets one of those without choosing it.
    static func newest(_ models: [Model]) -> Model? { models.first { !$0.isSpecial } ?? models.first }

    /// "gpt-image-2.6-flare" is "GPT Image 2.6 Flare" for people.
    static func title(_ id: String) -> String {
        id.split(separator: "-").map { $0 == "gpt" ? "GPT" : $0 == "chatgpt" ? "ChatGPT" : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// The picture as the service changed it, on the same canvas as `sent`, and
    /// what it took.
    static func change(_ sent: Sent, words: String, service: Service, model: String, key: String) async throws -> (picture: CGImage, use: AIPrices.Use?) {
        let ask = "Edit this image: \(words)\n\nChange only what is asked for. Keep everything else exactly as it is, in the same place and in the same size, with the same framing, and keep all other text letter for letter."
        var request = request(service, service == .google ? "interactions" : "images/edits", key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let picture = sent.file.base64EncodedString()
        let body: [String: Any] = service == .google ? [
            "model": model, "store": false,
            "input": [["type": "image", "mime_type": sent.kind, "data": picture], ["type": "text", "text": ask]],
            "response_format": ["type": "image", "mime_type": "image/png", "aspect_ratio": sent.frame.ratio ?? "1:1"].merging(sent.frame.isPlain ? [:] : ["image_size": "2K"]) { $1 },
        ] : [
            "model": model, "store": false, "prompt": ask, "images": [["image_url": "data:\(sent.kind);base64,\(picture)"]],
            "size": "\(sent.frame.width)x\(sent.frame.height)", "output_format": "png",
        ].merging(sent.frame.isPlain ? [:] : ["quality": Model(id: model, title: "").quality]) { $1 }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await answer(to: request), made: String?, use: AIPrices.Use?
        if service == .google {
            let answer = try? JSONDecoder().decode(Interaction.self, from: data)
            use = answer?.usage?.use
            made = answer?.steps?.filter { $0.type == "model_output" }.flatMap { $0.content ?? [] }.last { $0.type == "image" }?.data
            if made == nil, let error = answer?.errors?.first { throw problem(200, code: error.code ?? "", message: error.message ?? "") }
        } else {
            let answer = try? JSONDecoder().decode(Pictures.self, from: data)
            use = answer?.usage?.use
            made = answer?.data.first?.b64_json
        }
        // It answered with words, or not at all.
        guard let made else { throw Problem.noPicture }
        guard let bytes = Data(base64Encoded: made), let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { throw Problem.noPicture }
        return (image, use)
    }

    // MARK: - Which tools, and where

    /// `marks` are the ones that are there already, in words of `mark(...)`.
    static func question(for words: String, _ lines: [RecognizedTextBlock], _ size: CGSize, marks: [String] = []) -> String {
        let list = lines.enumerated().map { "\($0) (\(Int($1.bounds.midX / size.width * 1000)), \(Int($1.bounds.midY / size.height * 1000))): \($1.text.prefix(200))" }.joined(separator: "\n")
        return """
            Somebody edits this screenshot and says in their own words what they want: "\(words)"

            Answer with steps, in the order of their wish. One step for each tool: ten arrows are one step, an arrow and a circle are two. The tools:

            arrow: points at something. Or it goes from one place to another, with path.
            line: a straight line from one place to another, with path.
            underline: a line under text.
            cross: a line through something, to cross it out.
            box: a frame around something.
            circle: a round line around something.
            pen: a free drawing, with path. One step for each stroke: a face is a circle, two eyes and a mouth, so four steps.
            text: writes on the screenshot. say is what it writes and nothing else, also a sign like \u{2713} or \u{2605}. It goes beside what texts and things name. Or its middle is the one point of path, where nothing else is.
            highlight: a marker pen over text.
            blur: covers something that they name, so that nobody can read it. With a color the cover is solid.
            spotlight: makes everything darker, only what they name stays bright.
            magnifier: a glass on the screenshot that shows something small larger.
            number: puts 1, 2, 3 on things.
            pointer: the arrow of a mouse with its tip on something, to show where to click. Or its tip is the one point of path.
            hand: the same as a hand with a finger. Only when they say hand or finger.
            crop: keeps one part of the screenshot and cuts off the rest. things is one box around all that stays.
            background: a border of color behind the whole screenshot, to show it to others. say is Twilight (violet), Sunset (orange and pink), Ocean (blue), Forest (green), Dusk (dark violet), Graphite (dark gray), Paper (light gray), none (takes it away), or empty when they do not say which.
            cutout: removes the background, so that only the people or things in front of it stay.
            hide: finds and covers everything private by itself. Only when they do not say what.
            translate: all text in another language. say is its code, like en, pt-BR or zh-Hans, or empty when they do not say which.
            copy: copies text of the screenshot, to paste it somewhere. No texts means all of it.
            restyle: another color or size for marks that are there already.
            delete: takes away marks that are there already.
            picture: something in the screenshot itself should go, come or look different, and no other tool here can do that. say is that part of their wish, in their words.

            When they name a tool, take that one, and never another in its place.

            These are the lines of text in the screenshot, each with its number and the place of its middle (from the left, from the top, 0 to 1000):
            \(list)

            These marks are there already, but you do not see them:
            \(marks.isEmpty ? "none" : marks.enumerated().map { "\($0) \($1)" }.joined(separator: "\n"))

            Every step has all of these. What a tool does not need is empty, or usual:
            texts: one line for each thing that is meant. Take the words as people mean them, not letter for letter. In a list or a table each row is one thing, and its mark goes on its name, not on its kind, size, date or state, unless they ask for those. The whole row is all of its texts. In a list of files, "each file" is every row, folders too. "Each", "every" and "all" mean all of them: look at the picture, go through every row to the last, and leave none out. Leave out what is around it, like titles, menus and sidebars. words is empty, or only that part of the line that is meant, letter for letter.
            things: what they mean that has no line of text, like each face, photo, picture, icon or empty place. box is [top, left, bottom, right], 0 to 1000, close around it. When they mean the photos beside the names, only the photos are here, and texts is empty. When they mean the names, only texts.
            path: points, x from the left and y from the top, 0 to 1000. Two for a line or an arrow from one place to another, one for a text or a pointer in a free place, and as many as a drawing needs. Otherwise none.
            marks: only for restyle and delete, their numbers.
            color: usual, unless they say one.
            size: usual, unless they want it thin or small, or thick or large.
            say: only for text, background, translate and picture.
            When nothing in the screenshot fits, texts and things are empty.
            """
    }

    /// "arrow, red, at (450, 210), selected". Not what a text on it says: that
    /// stays on this Mac.
    static func mark(_ kind: String, _ shade: MarkWords.Shade?, at place: CGPoint, isSelected: Bool) -> String {
        kind + (shade.map { ", \($0.rawValue)" } ?? "") + ", at (\(Int((place.x * 1000).rounded())), \(Int((place.y * 1000).rounded())))" + (isSelected ? ", selected" : "")
    }

    /// Looks at the picture, for "an arrow on each file". `picture` must have its
    /// covers on it. The lines are what Captura has read in it, with their
    /// places: so the service only chooses, and the marks are exact.
    static func steps(for words: String, on picture: CGImage, lines: [RecognizedTextBlock], marks: [String] = [], service: Service, model: String, key: String) async throws -> [MarkWords.Step] {
        let size = CGSize(width: picture.width, height: picture.height), zoom = min(1, 2_048 / max(size.width, size.height))
        let width = max(1, Int(size.width * zoom)), height = max(1, Int(size.height * zoom))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Problem.other("") }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage(), let file = NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw Problem.other("") }
        let number: [String: Any] = ["type": "integer"], isGoogle = service == .google
        func object(_ fields: [String: Any]) -> [String: Any] {
            // OpenAI wants to hear that there is nothing else.
            ["type": "object", "properties": fields, "required": fields.keys.sorted()].merging(isGoogle ? [:] : ["additionalProperties": false]) { $1 }
        }
        func many(_ one: [String: Any]) -> [String: Any] { ["type": "array", "items": one] }
        func one(of names: [String]) -> [String: Any] { ["type": "string", "enum": names] }
        let form = object(["steps": many(object([
            "tool": one(of: MarkWords.Kind.allCases.map(\.rawValue)),
            "texts": many(object(["line": number, "words": ["type": "string"]])), "things": many(object(["box": many(number)])),
            "path": many(object(["x": number, "y": number])), "marks": many(number),
            "color": one(of: MarkWords.Shade.allCases.map(\.rawValue)), "size": one(of: MarkWords.Size.allCases.map(\.rawValue)), "say": ["type": "string"],
        ]))])
        let ask = question(for: words, lines, size, marks: marks), bytes = file.base64EncodedString()
        var body: [String: Any] = isGoogle ? [
            "model": model, "store": false, "generation_config": ["thinking_level": "low"],
            "input": [["type": "image", "mime_type": "image/jpeg", "data": bytes], ["type": "text", "text": ask]],
            "response_format": ["type": "text", "mime_type": "application/json", "schema": form],
        ] : [
            "model": model, "store": false, "reasoning": ["effort": "low"],
            "input": [["role": "user", "content": [["type": "input_image", "image_url": "data:image/jpeg;base64,\(bytes)", "detail": "high"], ["type": "input_text", "text": ask]]]],
            "text": ["format": ["type": "json_schema", "name": "marks", "strict": true, "schema": form]],
        ]
        var request = request(service, isGoogle ? "interactions" : "responses", key: key)
        request.httpMethod = "POST"
        request.timeoutInterval = 40
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        do { data = try await answer(to: request) } catch Problem.unfit {
            // A new model may think in another way.
            body[isGoogle ? "generation_config" : "reasoning"] = nil
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            data = try await answer(to: request)
        }
        let said: String
        if isGoogle {
            let answer = try? JSONDecoder().decode(Interaction.self, from: data)
            said = answer?.steps?.filter { $0.type == "model_output" }.flatMap { $0.content ?? [] }.compactMap(\.text).joined() ?? ""
            if said.isEmpty, let error = answer?.errors?.first { throw problem(200, code: error.code ?? "", message: error.message ?? "") }
        } else {
            let parts = (try? JSONDecoder().decode(Response.self, from: data))?.output.filter { $0.type == "message" }.flatMap { $0.content ?? [] } ?? []
            if parts.contains(where: { $0.type == "refusal" }) { throw Problem.refused }
            said = parts.compactMap(\.text).joined()
        }
        guard let found = try? JSONDecoder().decode(Found.self, from: Data(said.utf8)) else { throw Problem.other("") }
        func share(_ value: Int) -> CGFloat { CGFloat(min(1000, max(0, value))) / 1000 }
        return found.steps.compactMap { one in
            guard let kind = MarkWords.Kind(rawValue: one.tool) else { return nil }
            var step = MarkWords.Step(kind: kind), seen = Set<MarkWords.Step.Text>()
            step.texts = (one.texts ?? []).map { .init(line: $0.line, words: $0.words) }.filter { lines.indices.contains($0.line) && seen.insert($0).inserted }
            step.things = (one.things ?? []).map(\.box).filter { $0.count == 4 }.map { box in
                CGRect(x: share(box[1]), y: share(box[0]), width: share(box[3]) - share(box[1]), height: share(box[2]) - share(box[0]))
            }.filter { $0.width > 0 && $0.height > 0 }
            step.path = (one.path ?? []).prefix(400).map { CGPoint(x: share($0.x), y: share($0.y)) }
            step.marks = one.marks ?? []
            step.shade = one.color.flatMap(MarkWords.Shade.init) ?? .usual
            step.size = one.size.flatMap(MarkWords.Size.init) ?? .usual
            step.say = (one.say ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return step
        }
    }

    private struct Found: Decodable {
        struct Text: Decodable { let line: Int, words: String }
        struct Thing: Decodable { let box: [Int] }
        struct Point: Decodable { let x: Int, y: Int }
        struct Step: Decodable {
            let tool: String, texts: [Text]?, things: [Thing]?, path: [Point]?, marks: [Int]?, color: String?, size: String?, say: String?
        }
        let steps: [Step]
    }

    private struct ModelList: Decodable {
        struct Google: Decodable {
            let name: String, displayName: String?, description: String?, supportedGenerationMethods: [String]?

            /// Google does not say it in a field, only in its words.
            var makesPictures: Bool {
                // Another way of asking, for films and for finding things.
                if let methods = supportedGenerationMethods, !methods.isEmpty, methods.allSatisfy({ $0.hasPrefix("predict") || $0.contains("embed") }) { return false }
                let names = "\(name) \(displayName ?? "")".lowercased(), words = (description ?? "").lowercased()
                return names.contains("image") || names.contains("banana") || ["image generation", "image editing", "generate and edit images"].contains(where: words.contains)
            }
        }
        struct OpenAI: Decodable { let id: String, created: Double?, shutdown_date: String? }
        let models: [Google]?, data: [OpenAI]?
    }
    private struct Interaction: Decodable {
        struct Step: Decodable { let type: String?, content: [Part]? }
        struct Part: Decodable { let type: String?, data: String?, text: String? }
        struct Failure: Decodable { let code: String?, message: String? }
        struct Usage: Decodable {
            struct Part: Decodable { let modality: String?, tokens: Int? }
            let total_input_tokens: Int?, total_output_tokens: Int?, total_thought_tokens: Int?, output_tokens_by_modality: [Part]?

            var use: AIPrices.Use {
                let all = total_output_tokens ?? 0, picture = output_tokens_by_modality?.first { $0.modality == "image" }?.tokens ?? all
                // A picture that it gets costs the same there as words.
                return .init(picture: picture, words: max(0, all - picture) + (total_thought_tokens ?? 0), wordsIn: total_input_tokens ?? 0)
            }
        }
        let steps: [Step]?, errors: [Failure]?, usage: Usage?
    }
    private struct Response: Decodable {
        struct Item: Decodable { let type: String?, content: [Part]? }
        struct Part: Decodable { let type: String?, text: String? }
        let output: [Item]
    }
    private struct Pictures: Decodable {
        struct One: Decodable { let b64_json: String? }
        struct Usage: Decodable {
            struct Parts: Decodable { let image_tokens: Int?, text_tokens: Int? }
            let input_tokens: Int?, output_tokens: Int?, input_tokens_details: Parts?, output_tokens_details: Parts?

            var use: AIPrices.Use {
                let words = output_tokens_details?.text_tokens ?? 0, pictureIn = input_tokens_details?.image_tokens ?? 0
                return .init(picture: max(0, (output_tokens ?? 0) - words), words: words, pictureIn: pictureIn, wordsIn: max(0, (input_tokens ?? 0) - pictureIn))
            }
        }
        let data: [One], usage: Usage?
    }

    // MARK: - The line to the service

    /// Keeps nothing on the disk: no cookies, no answers.
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 300
        settings.timeoutIntervalForResource = 330
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        #if DEBUG
        // A test never costs anybody money.
        if TestRun.isActive { settings.protocolClasses = [AITests.Line.self] }
        #endif
        return URLSession(configuration: settings, delegate: StaysThere(), delegateQueue: nil)
    }()

    /// The key and the picture are for this address only.
    private final class StaysThere: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static func request(_ service: Service, _ path: String, key: String) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: service.address)!)
        request.setValue(service == .google ? key : "Bearer \(key)", forHTTPHeaderField: service == .google ? "x-goog-api-key" : "Authorization")
        if service == .google { request.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision") }
        return request
    }

    static func answer(to request: URLRequest) async throws -> Data {
        var request = request
        // Without this macOS says which app, which Mac and which language it is.
        request.setValue("Captura", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw problem(status, data) }
            return data
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw Problem.slow
            default: throw Problem.offline
            }
        }
    }

    /// Google sends the reason as an object, or as a list with one object in it.
    static func problem(_ status: Int, _ data: Data) -> Problem {
        let all = try? JSONSerialization.jsonObject(with: data), first = (all as? [Any])?.first ?? all
        let error = (first as? [String: Any])?["error"] as? [String: Any] ?? [:]
        let reasons = (error["details"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        let code = ([error["code"], error["status"], error["type"]].compactMap { $0 as? String } + reasons).joined(separator: " ")
        return problem(status, code: code, message: error["message"] as? String ?? "")
    }

    private static func problem(_ status: Int, code: String, message: String) -> Problem {
        let code = code.lowercased(), words = message.lowercased()
        func says(_ parts: String...) -> Bool { parts.contains(where: code.contains) }
        if says("api_key_invalid", "invalid_api_key", "api_key_expired", "unauthenticated") || status == 401 { return .wrongKey }
        // Google has no free pictures: it says that the free amount is 0.
        if says("payment_required", "insufficient_quota", "credit_balance", "billing") || status == 402 || (status == 429 && words.contains("free_tier")) { return .noCredit }
        if says("safety", "prohibited", "moderation", "content_policy", "blocked_by") { return .refused }
        if status == 403, words.contains("verif") { return .notVerified }
        if status == 404 || says("model_not_found") { return .modelGone }
        if says("rate_limit", "quota_exceeded", "resource_exhausted", "unavailable", "overloaded") || [429, 500, 502, 503, 529].contains(status) { return .busy }
        if status == 408 || status == 504 { return .slow }
        return (400..<500).contains(status) ? .unfit(message) : .other(message)
    }
}

// MARK: - The picture that goes out

extension PictureAI {
    /// The canvas that a service works on. Each takes only some shapes and
    /// sizes, so the picture gets a margin.
    struct Frame: Equatable, Sendable {
        let width: Int, height: Int
        /// Where the picture is on it, in pixels.
        let place: CGRect
        /// How Google calls the shape.
        var ratio: String?

        /// Only what every model takes.
        let isPlain: Bool

        /// Nil when the picture is so long that most of it would be margin.
        ///
        /// Which shapes and sizes a model takes is not said anywhere either. So
        /// the first try has the best one, and `isPlain` is for the second, when
        /// the model did not take that.
        init?(for picture: CGSize, _ service: Service, isPlain: Bool = false) {
            guard picture.width >= 1, picture.height >= 1 else { return nil }
            self.isPlain = isPlain
            let shape = picture.width / picture.height
            var ratio: String?, wanted = min(max(shape, 1 / 2.95), 2.95)
            /// The one with the smallest margin.
            func best(_ all: [(Int, Int)]) -> (Int, Int) { all.min { abs(log(CGFloat($0.0) / CGFloat($0.1) / shape)) < abs(log(CGFloat($1.0) / CGFloat($1.1) / shape)) }! }
            if service == .google {
                let usual = [(1, 1), (2, 3), (3, 2), (3, 4), (4, 3), (4, 5), (5, 4), (9, 16), (16, 9), (21, 9)], one = best(isPlain ? usual : usual + [(1, 4), (4, 1), (1, 8), (8, 1)])
                (ratio, wanted) = ("\(one.0):\(one.1)", CGFloat(one.0) / CGFloat(one.1))
            } else if isPlain {
                let one = best([(1024, 1024), (1536, 1024), (1024, 1536)])
                wanted = CGFloat(one.0) / CGFloat(one.1)
            }
            guard max(wanted / shape, shape / wanted) < (isPlain ? 2.4 : 1.6) else { return nil }
            let whole = wanted > shape ? CGSize(width: picture.height * wanted, height: picture.height) : CGSize(width: picture.width, height: picture.width / wanted)
            // Small ones are blown up: with few pixels the services do badly.
            let area = whole.width * whole.height, most: CGFloat = isPlain ? 1_572_864 : service == .google ? 4_194_304 : 2_400_000
            // The plain sizes of OpenAI are exactly these: 1024 on the short side.
            let scale = service == .openAI && isPlain ? 1024 / min(whole.width, whole.height) : (min(max(area, 1_048_576), most) / area).squareRoot()
            func side(_ length: CGFloat) -> Int { service == .google ? max(1, Int((length * scale).rounded())) : Int((length * scale / 16 - 0.001).rounded(.up)) * 16 }
            (width, height) = (side(whole.width), side(whole.height))
            let size = CGSize(width: picture.width * scale, height: picture.height * scale)
            place = CGRect(x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2, width: size.width, height: size.height)
            self.ratio = ratio
        }
    }

    struct Sent: Sendable {
        let frame: Frame, picture: CGImage
        let file: Data, kind: String

        /// `picture` must have its covers on it. `edge` is the color for the margin.
        init(_ picture: CGImage, frame: Frame, edge: CGColor) throws {
            guard let context = CGContext(
                data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { throw Problem.noPicture }
            context.interpolationQuality = .high
            context.setFillColor(edge)
            context.fill(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
            // Behind what is see-through.
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(frame.place)
            context.draw(picture, in: frame.place)
            guard let image = context.makeImage(), var file = ImageEncoder.losslessPNG(for: image, pointSize: CGSize(width: frame.width, height: frame.height)) else { throw Problem.noPicture }
            var kind = "image/png"
            // Photos are large this way, and the services take only so much.
            if file.count > 8_000_000, let small = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.94]) { (file, kind) = (small, "image/jpeg") }
            (self.frame, self.picture, self.file, self.kind) = (frame, image, file, kind)
        }
    }
}
