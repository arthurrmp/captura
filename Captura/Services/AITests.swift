#if DEBUG
import AppKit
import Carbon

/// Changing a picture with words, with services that only exist in here.
@MainActor
enum AITests {
    /// Takes the place of the internet in every test run.
    final class Line: URLProtocol, @unchecked Sendable {
        struct Answer { var status = 200, body = Data(), seconds = 0.0 }
        /// Nil: there is no internet.
        nonisolated(unsafe) static var service: ((URLRequest, [String: Any]) -> Answer)?
        nonisolated(unsafe) static var asked = 0
        nonisolated(unsafe) static var priceRequest: URLRequest?
        private var isStopped = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() { isStopped = true }
        override func startLoading() {
            if request.url == AIPrices.list {
                Self.priceRequest = request
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: AITests.priceList)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            guard let service = Self.service else { return client!.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
            Self.asked += 1
            var body = Data(), piece = [UInt8](repeating: 0, count: 65_536)
            if let stream = request.httpBodyStream {
                stream.open()
                while case let count = stream.read(&piece, maxLength: piece.count), count > 0 { body.append(contentsOf: piece[..<count]) }
                stream.close()
            }
            let answer = service(request, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:])
            let started = Date()
            while !isStopped, Date().timeIntervalSince(started) < answer.seconds { usleep(10_000) }
            guard !isStopped else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") { RegressionTests.check(name, passed, detail) }
    nonisolated private static func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
    private static func wait(_ seconds: Double = 10, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }
    private static func cgImage(_ image: NSImage) -> CGImage { image.cgImage(forProposedRect: nil, context: nil, hints: nil)! }

    /// In parts that can run side by side.
    static func run(_ part: Part, _ preferences: Preferences) async {
        switch part {
        case .merging:
            frames()
            problems()
            await keys()
            merging()
            await words()
        case .google: await editing(.google, preferences)
        case .openAI: await editing(.openAI, preferences)
        case .between:
            await form(preferences)
            await inTheWay(preferences)
        case .marks: await marks(preferences)
        case .tools: await tools(preferences)
        }
        Line.service = nil
        AIKey.shared.remove()
    }
    enum Part { case merging, google, openAI, between, marks, tools }

    /// Reads no text, which takes a while. `words` is about that.
    private static var blind: OCRService {
        let service = OCRService()
        var reader = TextReader.usual
        reader.accurate = { _ in [] }
        service.reader = reader
        return service
    }

    // MARK: - What goes out

    private static func frames() {
        for service in PictureAI.Service.allCases {
            for (width, height) in [(3456, 2234), (1600, 1000), (240, 160), (900, 2000), (1179, 2556), (6016, 3384), (500, 500), (2400, 900), (90, 60)] {
                guard let frame = PictureAI.Frame(for: CGSize(width: width, height: height), service) else { check("\(service) takes \(width) x \(height)", false); continue }
                let canvas = CGRect(x: 0, y: 0, width: frame.width, height: frame.height), area = frame.width * frame.height
                var isRight = canvas.insetBy(dx: -0.6, dy: -0.6).contains(frame.place) && abs(frame.place.width / frame.place.height - CGFloat(width) / CGFloat(height)) < 0.01
                    && (frame.place.width > canvas.width - 17 || frame.place.height > canvas.height - 17) && area >= 1_000_000 && area <= 4_300_000
                if service == .openAI {
                    isRight = isRight && frame.width % 16 == 0 && frame.height % 16 == 0 && max(frame.width, frame.height) <= 3840 && max(canvas.width / canvas.height, canvas.height / canvas.width) <= 3
                } else {
                    let parts = (frame.ratio ?? "").split(separator: ":").compactMap { Double($0) }
                    isRight = isRight && parts.count == 2 && abs(parts[0] / parts[1] - canvas.width / canvas.height) < 0.01
                }
                check("\(service) takes \(width) x \(height)", isRight, "\(frame)")
            }
        }
        for (width, height) in [(3456, 2234), (1600, 1000), (900, 1900), (90, 60)] {
            let plain = PictureAI.Frame(for: CGSize(width: width, height: height), .openAI, isPlain: true)
            check("the second try has a size that every model makes: \(width) x \(height)", plain.map { ["1024x1024", "1536x1024", "1024x1536"].contains("\($0.width)x\($0.height)") && CGRect(x: 0, y: 0, width: $0.width, height: $0.height).insetBy(dx: -0.6, dy: -0.6).contains($0.place) } == true, "\(String(describing: plain))")
        }
        check("a very long page is too long", PictureAI.Frame(for: CGSize(width: 1000, height: 14_000), .google) == nil && PictureAI.Frame(for: CGSize(width: 1000, height: 6_000), .openAI) == nil)
    }

    private static func problems() {
        let google = json([["error": ["code": 400, "message": "API key not valid. Please pass a valid API key.", "status": "INVALID_ARGUMENT", "details": [["reason": "API_KEY_INVALID"]]]]])
        let all: [(String, Int, Data, PictureAI.Problem)] = [
            ("a wrong key at Google", 400, google, .wrongKey),
            ("a wrong key at OpenAI", 401, json(["error": ["message": "Incorrect API key provided", "code": "invalid_api_key"]]), .wrongKey),
            ("no credit at OpenAI", 429, json(["error": ["message": "You exceeded your current quota", "type": "insufficient_quota", "code": "insufficient_quota"]]), .noCredit),
            ("no credit at Google", 429, json(["error": ["message": "Quota exceeded for metric: generate_content_free_tier_requests, limit: 0", "status": "RESOURCE_EXHAUSTED"]]), .noCredit),
            ("too many at once", 429, json(["error": ["message": "Rate limit reached", "code": "rate_limit_exceeded"]]), .busy),
            ("a refusal", 400, json(["error": ["message": "Rejected by the safety system", "code": "moderation_blocked"]]), .refused),
            ("an account to verify", 403, json(["error": ["message": "Your organization must be verified to use the model"]]), .notVerified),
            ("a model that is gone", 404, json(["error": ["message": "Model not found", "status": "NOT_FOUND"]]), .modelGone),
            ("a page that is no answer", 502, Data("<html>".utf8), .busy),
            ("something new", 400, json(["error": ["message": "Size must be smaller"]]), .unfit("Size must be smaller")),
            ("a mistake over there", 505, json(["error": ["message": "Strange"]]), .other("Strange")),
        ]
        for (name, status, body, problem) in all { check("\(name) is understood", PictureAI.problem(status, body) == problem, "\(PictureAI.problem(status, body))") }
    }

    private static let googleKey = "AIzaTestTestTestTestTestTestTestTest1a2B", openAIKey = "sk-test-0123456789abcdefXyZ9"

    /// As they answer: also with models that cannot change pictures.
    private static func models(_ service: PictureAI.Service, adding more: [[String: Any]] = [], without gone: String? = nil) -> Data {
        service == .google
            ? json(["models": ([
                ["name": "models/gemini-3-flash", "displayName": "Gemini 3 Flash", "description": "Reads text and images", "supportedGenerationMethods": ["generateContent"]],
                ["name": "models/imagen-9", "displayName": "Imagen 9", "supportedGenerationMethods": ["predict"]],
                ["name": "models/gemini-2.5-flash-image", "displayName": "Nano Banana"],
                ["name": "models/gemini-3-pro-image-preview", "displayName": "Nano Banana Pro"], ["name": "models/gemini-3-pro-image", "displayName": "Nano Banana Pro"],
                ["name": "models/gemini-3.1-flash-image", "displayName": "Gemini 3.1 Flash Image (Nano Banana 2)"],
                ["name": "models/gemini-nano-banana-3", "displayName": "Nano Banana 3"],
            ] + more).filter { $0["name"] as? String != gone }])
            : json(["data": ([
                ["id": "gpt-6", "created": 9], ["id": "gpt-image-1", "created": 0, "shutdown_date": "2026-10-23"], ["id": "gpt-image-2.5-flare", "created": 1],
                ["id": "gpt-image-2.6-sunburst", "created": 3], ["id": "gpt-image-2.6-sunburst-2026-10-01", "created": 3], ["id": "gpt-image-2.6-mini", "created": 4], ["id": "gpt-image-2.6-flare", "created": 5],
                ["id": "gpt-6-luna", "created": 9], ["id": "gpt-6.1-luna", "created": 9], ["id": "gpt-6.1-terra", "created": 9], ["id": "gpt-6.1-terra-healthcare", "created": 9], ["id": "gpt-6.2-sol", "created": 9], ["id": "gpt-6.3-nobody-knows", "created": 9], ["id": "gpt-6.4-new", "created": 9],
            ] + more).filter { $0["id"] as? String != gone }])
    }

    private static func keys() async {
        let key = AIKey.shared
        check("without a key nothing is set up", key.kept == nil)
        check("a key says whose it is", PictureAI.Service(key: googleKey) == .google && PictureAI.Service(key: openAIKey) == .openAI && PictureAI.Service(key: "my password 12345678") == nil)
        Line.service = nil
        var problem: PictureAI.Problem?
        do { try await key.use(googleKey, of: .google) } catch { problem = error as? PictureAI.Problem }
        check("no internet is not a wrong key", problem == .offline && key.kept == nil)
        nonisolated(unsafe) var seen: URLRequest?
        Line.service = { request, _ in seen = request; return .init(body: models(.google)) }
        try? await key.use("  \(googleKey)\n", of: .google)
        let read = try? await key.read()
        check("a good key is kept", read == googleKey && key.kept?.ending == "1a2B" && key.kept?.models.map(\.id) == ["gemini-nano-banana-3", "gemini-3.1-flash-image", "gemini-2.5-flash-image", "gemini-3-pro-image"] && key.kept?.model.id == "gemini-nano-banana-3" && key.choice == nil, "\(String(describing: key.kept))")
        check("the key is in a header, and never in the address", seen?.value(forHTTPHeaderField: "x-goog-api-key") == googleKey && seen?.url?.absoluteString.contains("AIza") == false)
        check("the settings do not have the key", UserDefaults.captura.data(forKey: "aiKey").map { !String(decoding: $0, as: UTF8.self).contains("AIzaTest") } == true)
        key.choice = "gemini-3-pro-image"
        Line.service = { _, _ in .init(status: 400, body: json([["error": ["details": [["reason": "API_KEY_INVALID"]]]]])) }
        problem = nil
        do { try await key.use("AIzaWrongWrongWrongWrongWrongWrongWrong", of: .google) } catch { problem = error as? PictureAI.Problem }
        let still = try? await key.read()
        check("a wrong key does not replace a good one", problem == .wrongKey && still == googleKey && key.kept?.model.id == "gemini-3-pro-image")
        Line.service = { _, _ in .init(body: models(.openAI)) }
        try? await key.use(openAIKey, of: .openAI)
        check("a key from the other service takes its place", key.kept?.service == .openAI && key.kept?.models.map(\.id) == ["gpt-image-2.6-flare", "gpt-image-2.6-mini", "gpt-image-2.6-sunburst", "gpt-image-2.5-flare"] && key.kept?.model.id == "gpt-image-2.6-sunburst" && key.choice == nil, "\(String(describing: key.kept))")
        await newModels()
        await prices()
        key.remove()
        let gone = try? await key.read()
        check("a removed key is gone", key.kept == nil && gone == nil)
    }

    /// As the public list has them, with what else is in there.
    nonisolated fileprivate static let priceList: Data = {
        func one(_ maker: String, _ picture: Double, _ usual: Double? = nil, words: Double = 0, got: Double = 0, gotPicture: Double? = nil) -> [String: Any] {
            var all: [String: Any] = ["litellm_provider": maker, "output_cost_per_image_token": picture, "output_cost_per_token": words, "input_cost_per_token": got]
            all["output_cost_per_image"] = usual
            all["input_cost_per_image_token"] = gotPicture
            return all
        }
        func looks(_ got: Double, _ made: Double, _ sees: Bool = true) -> [String: Any] { ["litellm_provider": "openai", "input_cost_per_token": got, "output_cost_per_token": made, "supports_vision": sees, "supports_response_schema": true] }
        return json([
            "gpt-6-luna": looks(1e-7, 5e-7), "gpt-6.1-luna": looks(1e-7, 5e-7), "gpt-6.1-terra": looks(1e-6, 5e-6), "gpt-6.1-terra-healthcare": looks(1e-6, 5e-6), "gpt-6.2-sol": looks(2e-6, 1e-5), "gpt-6": looks(1e-7, 1e-7, false),
            "sample_spec": ["litellm_provider": "one of many", "output_cost_per_image_token": "a number"], "strange": 3, "gemini/gemini-3-flash": ["litellm_provider": "gemini", "output_cost_per_token": 3e-6, "input_cost_per_token": 5e-7],
            "gemini/gemini-nano-banana-3": one("gemini", 3e-5, 0.0336, words: 7.5e-6, got: 1.5e-6), "gemini-nano-banana-3": one("vertex_ai-language-models", 9),
            "gemini/gemini-3-pro-image": one("gemini", 1.2e-4, 0.134), "gemini/gemini-2.5-flash-image": one("gemini", 3e-5, 0.039), "gpt-image-2.6-sunburst": one("openai", 3e-5, got: 5e-6, gotPicture: 8e-6),
        ])
    }()

    private static func prices() async {
        let key = AIKey.shared, prices = AIPrices.shared
        Line.service = { _, _ in .init(body: models(.google)) }
        try? await key.use(googleKey, of: .google)
        await wait { prices.price(of: .init(id: "gemini-nano-banana-3", title: "Nano Banana 3"), .google) != nil }
        func cents(_ id: String, _ title: String, _ service: PictureAI.Service = .google) -> Double { ((prices.cost(of: .init(id: id, title: title), service) ?? 0) * 1000).rounded() / 10 }
        check("each model has its price", cents("gemini-nano-banana-3", "Nano Banana 3") == 5 && cents("gemini-3-pro-image", "Nano Banana Pro") == 13.4 && cents("gemini-2.5-flash-image", "Nano Banana") == 3.9)
        check("and it is in the menu", key.options.contains { $0.title.hasPrefix("Nano Banana 3, ") && $0.title.contains("0.05") }, "\(key.options.map(\.title))")
        check("one that is not in the list has none", key.options.contains { $0.title == "Gemini 3.1 Flash Image (Nano Banana 2)" })
        check("the key does not go to the list", Line.priceRequest.map { !"\($0.allHTTPHeaderFields ?? [:])\($0.url!)".contains("AIza") && $0.value(forHTTPHeaderField: "Authorization") == nil } == true)
        let sunburst = PictureAI.Model(id: "gpt-image-2.6-sunburst", title: "GPT Image 2.6 Sunburst")
        check("OpenAI has one before the first change, too", cents(sunburst.id, sunburst.title, .openAI) == 6.8, "\(cents(sunburst.id, sunburst.title, .openAI))")
        check("the same work has another name in older models", sunburst.quality == "high" && PictureAI.Model(id: "gpt-image-2", title: "").quality == "medium" && PictureAI.Model(id: "gpt-image-3", title: "").quality == "high")
        prices.learn(.init(picture: 1756, pictureIn: 1000, wordsIn: 100), sunburst, .openAI)
        check("and after it what that did cost", cents(sunburst.id, sunburst.title, .openAI) == 6.1, "\(cents(sunburst.id, sunburst.title, .openAI))")
    }

    /// They come and go, and Captura knows none of them by name.
    private static func newModels() async {
        let key = AIKey.shared
        let next: [String: Any] = ["name": "models/gemini-9-mango", "displayName": "Mango 9", "description": "Our newest model for image generation and editing."]
        Line.service = { _, _ in .init(body: models(.google)) }
        try? await key.use(googleKey, of: .google)
        Line.service = { _, _ in .init(body: models(.google, adding: [next])) }
        let asked = Line.asked
        await key.look()
        check("the list was just there, so it is not asked for again", Line.asked == asked && key.kept?.model.title == "Nano Banana 3")
        await key.look(again: true)
        check("a long name fits beside the button", PictureAI.Model(id: "", title: "Gemini 3.1 Flash Image (Nano Banana 2)").shortTitle == "Nano Banana 2" && PictureAI.Model(id: "", title: "A name that goes on and on and on").shortTitle.count == 24)
        check("a new model is used by itself", key.kept?.model.id == "gemini-9-mango" && key.options.first?.title == "Automatic (Mango 9)", "\(key.options.map(\.title))")
        key.choice = "gemini-3-pro-image"
        await key.look(again: true)
        check("a chosen one stays the chosen one", key.kept?.model.id == "gemini-3-pro-image")
        Line.service = nil
        await key.look(again: true)
        check("without internet the last list is there", key.kept?.models.count == 5 && key.kept?.model.id == "gemini-3-pro-image")
        Line.service = { _, _ in .init(body: models(.google, adding: [next], without: "models/gemini-3-pro-image")) }
        await key.look(again: true)
        check("when the chosen one is gone, the newest takes its place", key.choice == nil && key.kept?.model.id == "gemini-9-mango", "\(String(describing: key.kept?.model))")
        key.choose(named: " models/gemini-secret-1 ")
        await key.look(again: true)
        check("a name can be typed, too", key.kept?.model.id == "gemini-secret-1" && key.options.last?.title == "Gemini Secret 1", "\(key.options.map(\.title))")
        key.choice = nil
        check("and back to the newest", key.kept?.model.id == "gemini-9-mango" && key.options.count == 6, "\(key.options.map(\.title))")
        Line.service = { _, _ in .init(status: 403, body: json(["error": ["message": "Missing scopes: api.model.read"]])) }
        var problem: PictureAI.Problem?
        do { try await key.use(openAIKey, of: .openAI) } catch { problem = error as? PictureAI.Problem }
        check("a key that may not see the list is told so", problem == .noList && key.kept?.service == .google)
        Line.service = { _, _ in .init(body: json(["data": [["id": "gpt-6"]]])) }
        do { try await key.use(openAIKey, of: .openAI) } catch { problem = error as? PictureAI.Problem }
        check("and one without any for pictures, too", problem == .noModel)
    }

    // MARK: - What comes back

    /// As a service does it: everything painted again, a little smaller and a
    /// little warmer, and something new at `place` (from 0 to 1, from the top).
    nonisolated private static func painted(_ image: CGImage, _ place: CGRect?) -> CGImage {
        let width = Int(Double(image.width) * 0.82), height = Int(Double(image.height) * 0.82)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 1, green: 0.8, blue: 0.5, alpha: 0.02))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let place {
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.6, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: place.minX * CGFloat(width), y: (1 - place.maxY) * CGFloat(height), width: place.width * CGFloat(width), height: place.height * CGFloat(height)))
        }
        return context.makeImage()!
    }

    /// The color in the middle of `place`, from 0 to 1 and from the top.
    private static func color(_ image: CGImage, _ x: CGFloat, _ y: CGFloat) -> [UInt8] {
        let bytes = RegressionTests.pixels(image), at = (Int(y * CGFloat(image.height)) * image.width + Int(x * CGFloat(image.width))) * 4
        return Array(bytes[at..<(at + 4)])
    }
    private static func isGreen(_ color: [UInt8]) -> Bool { color[1] > 120 && color[0] < 70 && color[2] < 90 && color[3] == 255 }

    private static func same(_ one: CGImage, _ other: CGImage) -> Double {
        let a = RegressionTests.pixels(one), b = RegressionTests.pixels(other)
        guard a.count == b.count else { return 0 }
        return Double(stride(from: 0, to: a.count, by: 4).reduce(0) { $0 + (a[$1] == b[$1] && a[$1 + 1] == b[$1 + 1] && a[$1 + 2] == b[$1 + 2] && a[$1 + 3] == b[$1 + 3] ? 1 : 0) }) / Double(a.count / 4)
    }

    private static func merged(_ answer: CGImage, over picture: CGImage, seen: CGImage, place: CGRect, keepsShape: Bool = false, words: [CGRect] = []) -> CGImage? {
        PictureMerge(answer, over: picture, seen: seen, place: place, keepsShape: keepsShape)?.merged(words: words)
    }

    private static func merging() {
        let page = cgImage(SamplePicture.page), whole = CGRect(x: 0, y: 0, width: 1, height: 1), place = CGRect(x: 0.1, y: 0.7, width: 0.12, height: 0.1)
        let result = merged(painted(page, place), over: page, seen: page, place: whole)
        check("what changed is new", result.map { isGreen(color($0, 0.16, 0.75)) } == true)
        check("the rest keeps its own pixels", result.map { same($0, page) > 0.96 } == true, "\(result.map { same($0, page) } ?? 0)")
        check("a picture that was only painted again is no change", merged(painted(page, nil), over: page, seen: page, place: whole) == nil)
        // The same answer, but with a little cut off on all sides, and more at the left.
        let service = painted(page, place), cut = service.cropping(to: CGRect(x: 14, y: 5, width: service.width - 20, height: service.height - 9))!
        let moved = merged(cut, over: page, seen: page, place: whole)
        check("an answer that is shifted is laid in its place", moved.map { isGreen(color($0, 0.16, 0.75)) && same($0, page) > 0.95 } == true, "\(moved.map { same($0, page) } ?? 0)")
        let pale = RegressionTests.canvas(1600, 1000) { context in
            context.draw(page, in: CGRect(x: 0, y: 0, width: 1600, height: 1000))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 100, y: 710, width: 500, height: 40))
        }
        let words = merged(painted(pale, nil), over: page, seen: page, place: whole)
        check("grey words can go away", words.map { same($0, page) < 0.999 && same($0, page) > 0.97 } == true, "\(words.map { same($0, page) } ?? -1)")
        let most = merged(painted(page, CGRect(x: 0, y: 0, width: 1, height: 0.8)), over: page, seen: page, place: whole)
        check("a new picture is taken as a whole", most.map { same($0, page) < 0.3 && isGreen(color($0, 0.5, 0.4)) } == true)
        // A window with its shadow: round corners, and nothing around them.
        let shot = RegressionTests.canvas(800, 600, alpha: true) { context in
            context.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: CGColor(gray: 0, alpha: 0.5))
            context.setFillColor(CGColor(gray: 0.9, alpha: 1))
            context.addPath(CGPath(roundedRect: CGRect(x: 80, y: 80, width: 640, height: 440), cornerWidth: 20, cornerHeight: 20, transform: nil))
            context.fillPath()
        }
        let all = merged(painted(shot, whole), over: shot, seen: shot, place: whole, keepsShape: true)
        check("a window keeps its shape and its shadow", all.map { isGreen(color($0, 0.5, 0.5)) && color($0, 0.02, 0.02) == color(shot, 0.02, 0.02) && color($0, 0.5, 0.88) == color(shot, 0.5, 0.88) } == true)
        let open = merged(painted(shot, whole), over: shot, seen: shot, place: whole)
        check("a cut-out can get a new background", open.map { isGreen(color($0, 0.02, 0.02)) } == true)

        // A logo without a background: blue becomes green, and one more is added.
        let logo = RegressionTests.canvas(1000, 800, alpha: true) { context in
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.3, blue: 0.9, alpha: 1))
            context.fillEllipse(in: CGRect(x: 100, y: 250, width: 300, height: 300))
        }
        func onWhite(_ picture: CGImage) -> CGImage {
            RegressionTests.canvas(picture.width, picture.height) { context in
                let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(all)
                context.draw(picture, in: all)
            }
        }
        let green = RegressionTests.canvas(1000, 800, alpha: true) { context in
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.6, blue: 0.2, alpha: 1))
            context.fillEllipse(in: CGRect(x: 100, y: 250, width: 300, height: 300))
            context.fill(CGRect(x: 700, y: 350, width: 100, height: 100))
        }
        let recolored = merged(painted(onWhite(green), nil), over: logo, seen: onWhite(logo), place: whole)
        let fringe = recolored.map { image -> Int in
            let bytes = RegressionTests.pixels(image)
            // Without what is added: it has an edge of its own.
            return stride(from: 0, to: bytes.count, by: 4).filter { $0 / 4 % 1000 < 500 }.reduce(0) { $0 + (bytes[$1 + 3] > 40 && Int(bytes[$1]) * 255 / max(1, Int(bytes[$1 + 3])) > 170 ? 1 : 0) }
        }
        check("a logo gets its color without a white edge", recolored.map { isGreen(color($0, 0.25, 0.5)) && color($0, 0.09, 0.5)[3] == 0 && color($0, 0.5, 0.1)[3] == 0 } == true && (fringe ?? 9999) < 20, "\(fringe ?? -1)")
        check("and what is added beside it is there", recolored.map { isGreen(color($0, 0.75, 0.5)) } == true)
        check("a see-through answer is taken as it is", merged(green, over: page, seen: page, place: whole).map { color($0, 0.5, 0.1)[3] == 0 && isGreen(color($0, 0.25, 0.5)) } == true)
    }

    /// Small letters on a large screen: one other digit is hardly a difference.
    private static func words() async {
        func line(_ text: String, _ x: CGFloat, _ width: CGFloat, y: CGFloat = 100) -> RecognizedTextBlock { .init(text: text, bounds: CGRect(x: x, y: y, width: width, height: 20), confidence: 1) }
        func found(_ before: [RecognizedTextBlock], _ after: [RecognizedTextBlock]) -> Int { PictureMerge.otherWords(before, after).count }
        check("one other digit is a change", found([line("Total $16.00", 50, 120)], [line("Total $15.00", 50, 120)]) == 1)
        check("a digit less, too", found([line("$16.00", 50, 60)], [line("$6.00", 50, 52)]) == 1)
        check("a letter that looks the same is not", found([line("Walnut loaf", 50, 100)], [line("Walnut Ioaf", 50, 101)]) == 0)
        check("nor two columns that are read as one", found([line("Lemon cake", 50, 100), line("Ana Prado", 250, 90)], [line("Lemon cake Ana Prado", 50, 290)]) == 0)
        check("nor what is on another line", found([line("Monday", 50, 60)], [line("Friday", 50, 55, y: 130)]) == 0)

        func screen(_ price: String) -> CGImage {
            RegressionTests.canvas(3456, 2234) { context in
                context.setFillColor(CGColor(gray: 0.98, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 3456, height: 2234))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                for row in 0..<30 {
                    for (column, text) in ["Order \(4100 + row * 7)", "Lemon cake for Ana", row == 12 ? "Total \(price) for all" : "Total $\(row + 20).50 for all", "Pick up at \(row % 8 + 9):30"].enumerated() {
                        (text as NSString).draw(at: NSPoint(x: 200 + column * 700, y: 2100 - row * 68), withAttributes: [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black])
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let old = screen("$16.00"), new = screen("$15.00"), whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let merge = PictureMerge(painted(new, nil), over: old, seen: old, place: whole, keepsShape: false), let before = try? await TextReader.usual.accurate(TextPage(merge.before)), let after = try? await TextReader.usual.accurate(TextPage(merge.after)) else { return check("small text can be read", false) }
        let places = PictureMerge.otherWords(before, after), result = merge.merged(words: places)
        // The line with the price, against the one that was asked for.
        func distance(_ one: CGImage, _ other: CGImage) -> Int {
            let area = CGRect(x: 1600, y: 2234 - 1284 - 32, width: 300, height: 34), a = one.cropping(to: area).map(RegressionTests.pixels) ?? [], b = other.cropping(to: area).map(RegressionTests.pixels) ?? []
            return zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        }
        check("one digit on a large screen is found",
            // A speck that is read as a letter costs only that line its own pixels.
            places.contains { $0.minY / CGFloat(merge.before.height) > 0.38 && $0.minY / CGFloat(merge.before.height) < 0.44 } && result.map { distance($0, new) < distance($0, old) && same($0, old) > 0.98 } == true, "\(places) \(result.map { "\(distance($0, new)) \(distance($0, old)) \(same($0, old))" } ?? "nothing")")
    }

    // MARK: - In the editor

    nonisolated private static func picture(in body: [String: Any]) -> CGImage? {
        let words = (body["input"] as? [[String: Any]])?.first?["data"] as? String
            ?? ((body["images"] as? [[String: Any]])?.first?["image_url"] as? String)?.components(separatedBy: "base64,").last
        return words.flatMap { Data(base64Encoded: $0) }.flatMap { NSBitmapImageRep(data: $0)?.cgImage }
    }

    nonisolated private static func answer(_ image: CGImage) -> Data {
        let file = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.base64EncodedString()
        return json([
            "status": "completed", "steps": [["type": "thought", "content": []], ["type": "model_output", "content": [["type": "text", "text": "Here"], ["type": "image", "mime_type": "image/png", "data": file]]]],
            "data": [["b64_json": file]],
            "usage": [
                "total_input_tokens": 1000, "total_output_tokens": 1700, "total_thought_tokens": 80, "output_tokens_by_modality": [["modality": "text", "tokens": 20], ["modality": "image", "tokens": 1680]],
                "input_tokens": 1000, "output_tokens": 2000, "input_tokens_details": ["image_tokens": 900, "text_tokens": 100],
            ],
        ])
    }

    private static func toolKey(_ letter: String, _ code: Int, _ modifiers: NSEvent.ModifierFlags = .command) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: UInt16(code))!
    }

    /// For the gallery: the button of the sample page gets another color.
    static func paintsButton() {
        Line.service = { _, body in .init(body: picture(in: body).map { answer(painted($0, CGRect(x: 0.75, y: 0.635, width: 0.175, height: 0.08))) } ?? Data(), seconds: 2) }
    }

    static func setUp(_ service: PictureAI.Service) async {
        Line.service = { _, _ in .init(body: models(service)) }
        try? await AIKey.shared.use(service == .google ? googleKey : openAIKey, of: service)
    }

    private static func editing(_ service: PictureAI.Service, _ preferences: Preferences) async {
        await setUp(service)
        // Black and white stripes in the left half are the secret.
        let secret = NSImage(cgImage: RegressionTests.canvas(800, 500) { context in
            context.setFillColor(CGColor(gray: 0.85, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
            for x in stride(from: 40, to: 200, by: 8) {
                context.setFillColor(CGColor(gray: x % 16 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 200, width: 8, height: 100))
            }
        }, size: NSSize(width: 400, height: 250))
        /// The most that two neighbors differ where the secret is.
        func readable(_ image: CGImage?, _ area: CGRect) -> Int {
            guard let image else { return 255 }
            let bytes = RegressionTests.pixels(image), row = Int(area.midY * CGFloat(image.height)) * image.width
            let values = (Int(area.minX * CGFloat(image.width))..<Int(area.maxX * CGFloat(image.width))).map { Int(bytes[(row + $0) * 4]) }
            return zip(values, values.dropFirst(4)).map { abs($0 - $1) }.max() ?? 255
        }
        let area = CGRect(x: 0.07, y: 0.45, width: 0.16, height: 0.1)

        let box = RegressionTests.RecentsBox(), history = box.history, item = history.record(Capture(image: secret, source: "Bank"))!
        func open(_ item: HistoryItem) -> EditorWindowController {
            let editor = EditorWindowController(image: history.image(for: item)!, ocrService: blind, preferences: preferences, documentURL: history.documentURL(for: item), shadowMargin: history.shadowMargin(of: item), copiesOnOpen: false)
            history.follow(editor, of: item)
            editor.window?.layoutIfNeeded()
            return editor
        }
        let editor = open(item), canvas = editor.testCanvas, state = editor.testState
        canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 10, y: 90, width: 100, height: 70), color: .black))
        let arrow = ArrowAnnotation(start: CGPoint(x: 200, y: 40), end: CGPoint(x: 260, y: 60), color: .systemRed, strokeWidth: 4)
        canvas.addAnnotation(arrow)

        nonisolated(unsafe) var sent: (request: URLRequest, body: [String: Any], picture: CGImage?)?
        // Something new at the right, on the canvas of the service.
        Line.service = { request, body in
            let picture = picture(in: body)
            sent = (request, body, picture)
            return .init(body: picture.map { answer(painted($0, CGRect(x: 0.7, y: 0.4, width: 0.15, height: 0.2))) } ?? Data(), seconds: 0.4)
        }
        _ = editor.testKey(toolKey("e", kVK_ANSI_E))
        check("\(service): \u{2318}E asks what should change", state.askShown && !state.asksForKey)
        state.askShown = false
        let before = canvas.image, count = canvas.annotations.count
        editor.change("Add a green box")
        check("\(service): people see that it goes on, and can cancel", state.toast?.message.hasPrefix("\(AIKey.shared.kept?.model.shortTitle ?? "?") is changing the picture") == true && state.toast?.action?.title == "Cancel", "\(state.toast?.message ?? "")")
        state.showToast(icon: "checkmark", "Something else", seconds: 0.05)
        await wait(1) { state.toast?.message != "Something else" }
        check("\(service): also after another message", state.toast?.action?.title == "Cancel")
        await wait { canvas.image !== before }
        check("\(service): the changed picture is there", canvas.image !== before && canvas.image.size == before.size && cgImage(canvas.image).width == 800 && isGreen(color(cgImage(canvas.image), 0.775, 0.5)), "\(state.toast?.message ?? "")")
        let kept = same(cgImage(canvas.image), cgImage(before))
        check("\(service): the rest is as it was", kept > 0.9, "\(kept)")
        check("\(service): the marks are still marks", canvas.annotations.count == count && arrow.startPoint == CGPoint(x: 200, y: 40) && state.standing == nil)
        await wait { AIKey.shared.kept.flatMap { AIPrices.shared.cost(of: $0.model, service) } != nil }
        let cost = AIKey.shared.kept.flatMap { AIPrices.shared.cost(of: $0.model, service) } ?? 0
        check("\(service): the price is what the change did cost", abs(cost - (service == .google ? 0.05265 : 0.0677)) < 0.00001, "\(cost)")
        // What went out.
        let words = service == .google ? ((sent?.body["input"] as? [[String: Any]])?.last?["text"] as? String) : sent?.body["prompt"] as? String
        check("\(service): the words are asked", words?.contains("Add a green box") == true)
        check("\(service): what is covered goes out covered", readable(cgImage(secret), area) > 200 && readable(sent?.picture, area) < 12, "\(readable(sent?.picture, area))")
        check("\(service): the arrow stays here", sent?.picture.map { image in
            let bytes = RegressionTests.pixels(image)
            return !stride(from: 0, to: bytes.count, by: 4).contains { Int(bytes[$0]) - Int(bytes[$0 + 1]) > 60 }
        } == true)
        check("\(service): it is asked not to store the picture", sent?.body["store"] as? Bool == false)
        if service == .google {
            check("google gets the picture at the right address", sent?.request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions" && sent?.request.value(forHTTPHeaderField: "x-goog-api-key") == googleKey)
        } else {
            check("openAI gets a size that it can make", sent?.body["size"] as? String == sent?.picture.map { "\($0.width)x\($0.height)" } && sent?.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(openAIKey)")
        }

        // Recents: the changed one, and the one from before beside it.
        await wait { history.items.count == 2 && NSImage(contentsOf: item.url).map { isGreen(color(cgImage($0), 0.775, 0.5)) } == true }
        let original = history.items.last
        check("\(service): the original stays in Recents", history.items.first?.id == item.id && original?.id == item.id.replacingOccurrences(of: ".png", with: " original.png"), "\(history.items.map(\.id))")
        check("\(service): with its covers", original.flatMap(history.finished).map { readable(cgImage($0), area) < 12 && !isGreen(color(cgImage($0), 0.775, 0.5)) } == true)
        canvas.performUndo()
        check("\(service): undo brings the old one back", canvas.image === before && canvas.annotations.count == count)
        await wait { history.items.count == 1 && NSImage(contentsOf: item.url).map { !isGreen(color(cgImage($0), 0.775, 0.5)) } == true }
        await RunningWrites.finish()
        check("\(service): and then there is only one again", history.items.count == 1 && box.names(box.directory).filter { $0.contains("original") }.isEmpty, "\(box.left)")
        // Back to the first picture, then quickly forward to the changed one.
        canvas.performUndo()
        canvas.performUndo()
        await wait { !FileManager.default.fileExists(atPath: history.documentURL(for: item).path) }
        for _ in 0..<3 { canvas.performRedo() }
        await wait { history.items.count == 2 }
        await RunningWrites.finish()
        check("\(service): the original has its covers, however fast it goes", history.items.count == 2 && history.items.last.flatMap(history.finished).map { readable(cgImage($0), area) < 12 } == true, "\(history.items.map(\.id))")
        canvas.performUndo()
        await wait { history.items.count == 1 }
        await RunningWrites.finish()
        canvas.performRedo()
        // Closed before anything was written.
        editor.window?.close()
        await RunningWrites.finish()
        await wait { history.items.count == 2 }
        check("\(service): redo and close: both are there", history.items.count == 2 && history.finished(item).map { isGreen(color(cgImage($0), 0.775, 0.5)) && readable(cgImage($0), area) < 12 } == true, "\(history.items.map(\.id))")
        let again = open(item)
        check("\(service): the marks can still be moved the next time", again.testCanvas.annotations.count == count && isGreen(color(cgImage(again.testCanvas.image), 0.775, 0.5)))
        again.window?.close()
        await RunningWrites.finish()

        // Somebody goes on with the original: then it is theirs.
        let other = history.record(Capture(image: secret, source: "Bank"))!, second = open(other), first = second.testCanvas.image
        second.change("Add a green box")
        await wait { second.testCanvas.image !== first }
        await wait { history.items.contains { $0.id == other.id.replacingOccurrences(of: ".png", with: " original.png") } }
        await RunningWrites.finish()
        if let copy = history.items.first(where: { $0.id == other.id.replacingOccurrences(of: ".png", with: " original.png") }) {
            let copied = open(copy)
            copied.testCanvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 90, y: 60), color: .systemRed, strokeWidth: 4))
            copied.window?.close()
            await RunningWrites.finish()
            second.testCanvas.performUndo()
            await wait { NSImage(contentsOf: other.url).map { !isGreen(color(cgImage($0), 0.775, 0.5)) } == true }
            await RunningWrites.finish()
            check("\(service): undo does not delete an original with new marks", history.items.contains { $0.id == copy.id } && FileManager.default.fileExists(atPath: copy.url.path))
        } else { check("\(service): there is an original", false) }
        second.window?.close()
        await RunningWrites.finish()

        // The disk is full: no copies of the original pile up.
        let full = EditorWindowController(image: secret, ocrService: blind, preferences: preferences, documentURL: box.directory.appendingPathComponent("full.json"), copiesOnOpen: false), start = full.testCanvas.image
        var copies = 0
        full.onRemade = { copies += $0 ? 1 : -1; return true }
        full.onCaptureChanged = { _, _ in false }
        full.change("Add a green box")
        await wait { full.testCanvas.image !== start }
        for x in 1...3 {
            full.testCanvas.addAnnotation(ArrowAnnotation(start: CGPoint(x: 20 * x, y: 20), end: CGPoint(x: 90, y: 60), color: .systemRed, strokeWidth: 4))
            try? await Task.sleep(for: .seconds(0.7))
        }
        check("\(service): a full disk leaves no copies behind", copies == 0, "\(copies)")
        full.window?.close()
        await RunningWrites.finish()
        AIKey.shared.remove()
    }

    /// "Put an arrow on each name": the service says where, and Captura draws.
    private static func marks(_ preferences: Preferences) async {
        func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> RecognizedTextBlock { .init(text: text, bounds: CGRect(x: x, y: y, width: width, height: height), confidence: 1) }
        let whole = OCRService.completed(
            [line("Team", 50, 20, 80, 24), line("O romania", 60, 100, 180, 220), line("john@example.com", 340, 170, 140, 16)],
            with: [line("Tearn", 51, 21, 78, 22), line("Maria", 110, 100, 90, 14), line("John", 110, 170, 80, 14), line("john@exarnple.com", 341, 171, 138, 14), line("Aiko", 110, 240, 80, 14)]
        ).map(\.text)
        check("a list that was read as one word is read again", whole.sorted() == ["Aiko", "John", "Maria", "Team", "john@example.com"], "\(whole)")

        let cost = line("Monthly cost $640.00", 100, 40, 200, 20), price = cost.place(of: cost.text.range(of: "$640.00")!)
        check("a part of a line has its own place", abs(price.maxX - 300) < 0.5 && price.minX > 205 && price.minX < 235 && price.height == 20, "\(price)")

        // Black on white: "one  two" with a wide space, and some room before it.
        let cells = RegressionTests.canvas(400, 60) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 400, height: 60))
            context.setFillColor(CGColor(gray: 0, alpha: 1)); context.fill(CGRect(x: 40, y: 20, width: 80, height: 20)); context.fill(CGRect(x: 200, y: 20, width: 80, height: 20))
        }
        let halves = MarkPlaces.apart([line("one1 two2", 20, 18, 280, 24)], in: cells)
        check("two cells that were read as one are two again", halves.map(\.text) == ["one1", "two2"] && abs(halves[0].bounds.minX - 40) <= 2 && abs(halves[0].bounds.maxX - 120) <= 2 && abs(halves[1].bounds.minX - 200) <= 2 && abs(halves[1].bounds.maxX - 280) <= 2, "\(halves)")
        let sentence = [line("Your payment could not be processed because the card", 100, 100, 400, 20), line("was declined by your bank. Please check the number and", 100, 122, 405, 20), line("the date, or use another card.", 100, 144, 230, 20), line("Pay now", 100, 200, 60, 20)]
        let things = MarkWords.things(in: sentence), all = MarkWords.targets(of: .init(kind: .box, texts: [.init(line: 0, words: ""), .init(line: 0, words: "bank"), .init(line: 1, words: "Pay now")]), in: things, size: .zero)
        check("a long sentence is one thing", things.count == 2 && all.map(\.lines.count) == [3, 1, 1] && all[1].lines[0].whole.minY == 122 && all[1].lines[0].part != nil && all[2].lines[0].part == nil, "\(all)")

        // Three names on a page of 800 x 500 pixels, each with something at its right.
        let page = NSImage(cgImage: RegressionTests.canvas(800, 500) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            for y in [80, 230, 380] {
                context.fill(CGRect(x: 300, y: y, width: 120, height: 30))
                context.fill(CGRect(x: 440, y: y - 10, width: 200, height: 50))
            }
        }, size: NSSize(width: 800, height: 500))
        let names = [90, 240, 390].map { CGRect(x: 300, y: $0, width: 120, height: 30) }
        let service = OCRService()
        var reader = TextReader.usual
        reader.accurate = { _ in names.map { RecognizedTextBlock(text: "Name", bounds: $0, confidence: 1) } + [RecognizedTextBlock(text: "Else", bounds: CGRect(x: 440, y: 80, width: 200, height: 50), confidence: 1)] }
        reader.fast = nil
        service.reader = reader
        let editor = EditorWindowController(image: page, ocrService: service, preferences: preferences, copiesOnOpen: false), state = editor.testState, canvas = editor.testCanvas
        editor.window?.layoutIfNeeded()
        await setUp(.google)
        nonisolated(unsafe) var said: [String: Any] = [:], sent: [String: Any] = [:], refuses = false
        func looks() {
            Line.asked = 0
            Line.service = { _, body in
                sent = body
                if refuses, body["generation_config"] != nil { return .init(status: 400, body: json(["error": ["message": "Unknown thinking level"]])) }
                return .init(body: json(["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": String(decoding: json(said), as: UTF8.self)]]]]]))
            }
        }
        func plan(_ kind: MarkWords.Kind, _ lines: [Int]) { said = ["steps": [step(kind, lines)]] }
        looks()

        // Twice the same, and one that is not there.
        plan(.arrow, [0, 1, 2, 1, 77])
        _ = editor.testKey(toolKey("e", kVK_ANSI_E))
        let quick = try? await AIKey.shared.reader()
        check("the box is at its button, also when that is new", editor.window?.toolbar?.items.contains { ($0.view as? EditorToolButton)?.name == "Edit with AI" && $0.view?.window != nil } == true)
        check("the box names no model before somebody has looked", state.askShown && state.pictureWords == nil && quick?.id == "gemini-3-flash")
        state.askShown = false
        state.askWords = "put an arrow on each name"
        editor.ask(state.askWords)
        check("people see that it works on it", state.toast?.message == "Google is looking at the picture\u{2026}" && state.toast?.action?.title == "Cancel" && state.isChanging)
        await wait { !canvas.annotations.isEmpty }
        // From the bottom, as the canvas counts.
        let places = names.map { CGRect(x: $0.minX, y: 500 - $0.maxY, width: $0.width, height: $0.height) }, arrows = canvas.annotations.compactMap { $0 as? ArrowAnnotation }
        check("one arrow for each name", arrows.count == 3 && canvas.annotations.count == 3 && zip(arrows, places).allSatisfy { arrow, place in
            place.insetBy(dx: -8, dy: -8).contains(arrow.endPoint) && !place.contains(arrow.endPoint) && hypot(arrow.endPoint.x - arrow.startPoint.x, arrow.endPoint.y - arrow.startPoint.y) >= 40
        }, "\(arrows.map { ($0.startPoint, $0.endPoint) })")
        check("they come from the free side, all from the same", arrows.allSatisfy { $0.startPoint.x < $0.endPoint.x && $0.startPoint.y == $0.endPoint.y })
        check("and it is said", state.toast?.message == "3 arrows added" && state.toast?.action?.title == "Undo" && !state.isChanging && state.askWords.isEmpty, state.toast?.message ?? "")
        state.toast?.action?.run()
        check("one undo takes all of them away, and the words are back", canvas.annotations.isEmpty && canvas.undoActions.isEmpty && state.askWords == "put an arrow on each name", state.askWords)

        let ask = (sent["input"] as? [[String: Any]])?.last?["text"] as? String ?? ""
        check("the service gets the words and what can be read", Line.asked == 1 && ask.contains("put an arrow on each name") && ask.contains("0 (450, 210): Name") && sent["model"] as? String == "gemini-3-flash" && sent["store"] as? Bool == false, String(ask.prefix(700)))

        for (kind, message) in [(MarkWords.Kind.box, "2 boxes added"), (.circle, "2 circles added"), (.underline, "2 underlines added"), (.highlight, "2 highlights added"), (.blur, "2 covered. Please check the rest."), (.spotlight, "2 spotlights added"), (.magnifier, "2 magnifiers added"), (.pointer, "2 pointers added"), (.hand, "2 pointers added"), (.number, "2 numbers added")] {
            plan(kind, [0, 2])
            editor.ask("something")
            await wait { canvas.annotations.count == 2 }
            let marks = canvas.annotations, wanted = [places[0], places[2]]
            let isRight = zip(marks, wanted).allSatisfy { mark, place in
                switch kind {
                case .box: mark is RectangleAnnotation && mark.bounds.contains(place)
                case .circle: mark is EllipseAnnotation && mark.bounds.contains(place)
                case .underline: (mark as? LineAnnotation).map { line in
                    line.startPoint == CGPoint(x: place.minX, y: line.endPoint.y) && line.endPoint.x == place.maxX && (place.minY - 6...place.minY).contains(line.endPoint.y)
                } == true
                case .highlight: mark is HighlightAnnotation && mark.bounds.contains(place)
                case .blur: mark is BlurAnnotation && mark.bounds.contains(place)
                case .spotlight: mark is SpotlightAnnotation && mark.bounds.contains(place)
                case .magnifier: (mark as? MagnifierAnnotation).map { glass in
                    // Beside it, larger, and not over the other name.
                    glass.detail.contains(place) && glass.bounds.width > place.width * 1.2 && CGRect(origin: .zero, size: canvas.image.size).contains(glass.bounds)
                        && !wanted.contains { glass.bounds.intersects($0) }
                } == true
                // On the name, and beside its letters.
                case .pointer, .hand: (mark as? PointerAnnotation).map { place.contains($0.tip) && $0.tip.x > place.midX && $0.tip.y < place.midY && $0.shape == (kind == .hand ? .hand : .arrow) } == true
                default: (mark as? NumberAnnotation).map { !$0.badgeRect.intersects(place) && $0.bounds.insetBy(dx: -4, dy: -4).intersects(place) } == true
                }
            }
            check("\(kind.rawValue) on the two that are meant", marks.count == 2 && isRight && state.toast?.message == message, "\(marks.map(\.bounds)) \(state.toast?.message ?? "")")
            if kind == .number { check("numbers count from one", marks.compactMap { ($0 as? NumberAnnotation)?.number } == [1, 2]) } else { canvas.performUndo() }
        }
        editor.ask("something")
        await wait { canvas.annotations.count == 4 }
        check("and go on after the ones that are there", canvas.annotations.compactMap { ($0 as? NumberAnnotation)?.number } == [1, 2, 3, 4])

        plan(.arrow, [])
        editor.ask("an arrow on the dog")
        await wait { state.toast?.icon != EditorState.Toast.busy }
        check("when nothing fits, it is said", state.toast?.message == "Found nothing like this" && canvas.annotations.count == 4, state.toast?.message ?? "")
        for (kind, tool) in [(MarkWords.Kind.arrow, AnnotationTool.arrow), (.box, .rectangle), (.circle, .ellipse), (.underline, .line), (.number, .number)] {
            plan(kind, [0, 2])
            for (shade, isSeen) in [(1.0, false), (0, true)] {
                let style = ToolStyle(color: [shade, shade, shade, 1], strokeWidth: 3), count = canvas.annotations.count
                preferences.toolStyles[tool.rawValue] = style
                editor.ask("something")
                await wait { canvas.annotations.count == count + 2 }
                let colors = canvas.annotations.suffix(2).compactMap { $0.color.usingColorSpace(.sRGB) }
                check("\(kind.rawValue): \(isSeen ? "a black one stays black" : "a white one is red") on a white page", colors.count == 2 && colors.allSatisfy { isSeen ? $0.redComponent < 0.01 : $0.redComponent > 0.9 && $0.greenComponent < 0.4 }, "\(colors)")
                check("and the choice of the person stays", preferences.toolStyles[tool.rawValue] == style)
                canvas.performUndo()
            }
        }
        preferences.toolStyles = [:]
        func clear() { while !canvas.undoActions.isEmpty { canvas.performUndo() } }
        clear()

        let cover = BlurAnnotation(bounds: CGRect(x: 440, y: 70, width: 200, height: 50), color: .white)
        canvas.addAnnotation(cover)
        refuses = true
        looks()
        said = ["steps": [step(.box, ["texts": [["line": 0, "words": "am"]], "things": [["box": [100, 100, 300, 200]], ["box": [5, 5]]]])]]
        editor.ask("a box around some things")
        await wait { canvas.annotations.count > 1 }
        let framed: [CGRect] = canvas.annotations.compactMap { ($0 as? RectangleAnnotation)?.bounds }
        let hasPart = framed.contains { $0.width < 110 && $0.minX > 300 }, hasThing = framed.contains { abs($0.midX - 120) < 3 && abs($0.midY - 400) < 3 }
        check("it can be a part of a line, and what has no text", framed.count == 2 && hasPart && hasThing, "\(framed)")
        check("a model that thinks in another way is asked once more", Line.asked == 2 && sent["generation_config"] == nil, "\(Line.asked)")
        let seen = picture(in: sent)
        check("covered goes out covered", seen.map { color($0, 0.675, 0.81)[0] > 240 && color($0, 0.45, 0.21)[0] < 20 } == true, "\(seen.map { color($0, 0.675, 0.81) } ?? [])")
        refuses = false
        clear()

        // Not about marks: it goes on with one press, and says who does it.
        plan(.picture, [])
        let plans = json(["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": String(decoding: json(said), as: UTF8.self)]]]]])
        nonisolated(unsafe) var asked: [String] = [], isBroke = true
        Line.service = { _, body in
            asked.append(body["model"] as? String ?? "")
            guard asked.last?.contains("banana") == true else { return .init(body: plans) }
            guard !isBroke else { return .init(status: 429, body: json(["error": ["message": "Rate limit reached", "code": "rate_limit_exceeded"]])) }
            return .init(body: Self.picture(in: body).map { answer(painted($0, CGRect(x: 0.1, y: 0.7, width: 0.1, height: 0.1))) } ?? Data(), seconds: 0.4)
        }
        state.hideToast()
        state.askWords = "remove the car"
        editor.ask(state.askWords)
        await wait { state.toast?.action?.title == "Try again" }
        check("one press is enough for a new picture", asked == ["gemini-3-flash", "gemini-nano-banana-3"] && !state.askShown && !state.isChanging, "\(asked)")
        check("when that fails the words are still there", state.toast?.message == "Google is busy" && state.askWords == "remove the car", state.toast?.message ?? "")
        isBroke = false
        let old = canvas.image
        editor.ask(state.askWords)
        let waiting = state.toast
        check("the message says who does it and for how much", waiting?.message.hasPrefix("Nano Banana 3 is changing the picture for about ") == true && waiting?.message.contains("$0.") == true && waiting?.action?.title == "Cancel", waiting?.message ?? "")
        await wait { !state.isChanging }
        check("trying again needs no second look, and then it is changed", asked.count == 3 && asked.last == "gemini-nano-banana-3" && canvas.image !== old && state.askWords.isEmpty && state.toast?.message == "Changed", "\(asked) \(state.toast?.message ?? "")")
        state.toast?.action?.run()
        check("one undo brings the old picture back", canvas.image === old)
        clear()
        looks()
        plan(.arrow, [0])
        editor.ask("an arrow on the car")
        await wait { !canvas.annotations.isEmpty }
        check("other words are looked at again", canvas.annotations.count == 1 && Line.asked == 1)
        clear()

        Line.service = { _, _ in .init(status: 429, body: json(["error": ["message": "Rate limit reached", "code": "rate_limit_exceeded"]])) }
        editor.ask("arrow on each")
        await wait { state.toast?.action?.title == "Try again" }
        check("what is wrong at the service is said", state.toast?.message == "Google is busy" && canvas.annotations.isEmpty, state.toast?.message ?? "")
        looks()
        said = ["steps": 3]
        editor.ask("arrow on each")
        await wait { state.toast?.message == "This did not work" }
        check("an answer that makes no sense is no mark", state.toast?.message == "This did not work" && !state.isChanging && canvas.annotations.isEmpty, state.toast?.message ?? "")
        Line.service = { _, _ in .init(seconds: 30) }
        editor.ask("something")
        state.toast?.action?.run()
        await wait(0.5) { false }
        check("Cancel stops it", state.toast == nil && !state.isChanging && canvas.annotations.isEmpty)
        AIKey.shared.remove()
        editor.ask("something")
        check("without a key it asks for one", state.asksForKey && !state.isChanging)
        state.asksForKey = false

        // The same at OpenAI, which has other names for everything.
        await setUp(.openAI)
        nonisolated(unsafe) var path = "", part: [String: Any] = [:]
        Line.asked = 0
        Line.service = { request, body in
            guard request.httpMethod == "POST" else { return .init(body: models(.openAI)) }
            (path, sent) = (request.url!.path, body)
            return .init(body: json(["status": "completed", "output": [["type": "reasoning", "content": []], ["type": "message", "content": [part]]]]), seconds: path == "/v1/images/edits" ? 0.5 : 0)
        }
        func says(_ what: [String: Any]) { part = ["type": "output_text", "text": String(decoding: json(what), as: UTF8.self)] }
        says(["steps": [step(.arrow, [0, 1, 2])]])
        canvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 440, y: 70, width: 200, height: 50), color: .white))
        editor.ask("arrow on each")
        check("OpenAI looks, too", state.toast?.message == "OpenAI is looking at the picture\u{2026}", state.toast?.message ?? "")
        await wait { canvas.annotations.count > 1 }
        check("and the arrows are the same", canvas.annotations.count == 4 && zip(canvas.annotations.dropFirst().compactMap { $0 as? ArrowAnnotation }, places).allSatisfy { $1.insetBy(dx: -8, dy: -8).contains($0.endPoint) } && state.toast?.message == "3 arrows added", state.toast?.message ?? "")
        check("the newest that costs less than a cent does it", path == "/v1/responses" && sent["model"] as? String == "gpt-6.1-terra" && sent["store"] as? Bool == false, "\(path) \(sent["model"] ?? "")")
        let given = ((sent["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]) ?? []
        let shown = (given.first?["image_url"] as? String)?.components(separatedBy: "base64,").last.flatMap { Data(base64Encoded: $0) }.flatMap { NSBitmapImageRep(data: $0)?.cgImage }
        check("with the words, and covered", (given.last?["text"] as? String)?.contains("0 (450, 210): Name") == true && shown.map { color($0, 0.675, 0.81)[0] > 240 && color($0, 0.45, 0.21)[0] < 20 } == true)
        let form = ((sent["text"] as? [String: Any])?["format"] as? [String: Any]) ?? [:]
        check("it may answer in one form only", form["strict"] as? Bool == true && (form["schema"] as? [String: Any])?["additionalProperties"] as? Bool == false)
        clear()
        part = ["type": "refusal", "refusal": "No"]
        editor.ask("arrow on each")
        await wait { state.toast?.action?.title == "Try again" }
        check("a refusal is said", state.toast?.message == "OpenAI refused this change", state.toast?.message ?? "")
        says(["steps": [step(.picture)]])
        state.hideToast()
        state.askWords = "make it blue"
        editor.ask(state.askWords)
        await wait { path != "/v1/responses" }
        check("and a new picture is asked for with the same press", path == "/v1/images/edits" && !state.askShown, path)
        check("from the better one of the newest, which says its price", sent["model"] as? String == "gpt-image-2.6-sunburst" && sent["quality"] as? String == "high" && state.toast?.message.hasPrefix("GPT Image 2.6 Sunburst is changing the picture for about ") == true, "\(sent["model"] ?? "") \(state.toast?.message ?? "")")
        await wait { !state.isChanging }
        // Those that could read the words have no price, so nobody asks them.
        Line.service = { request, _ in
            if request.httpMethod == "POST" { path = "sent" }
            return .init(body: json(["data": [["id": "gpt-6.4-new", "created": 9], ["id": "gpt-image-2.6-sunburst", "created": 3]]]))
        }
        try? await AIKey.shared.use(openAIKey, of: .openAI)
        path = ""
        state.hideToast()
        editor.ask("arrow on each name")
        await wait { state.askShown }
        check("words that nobody has read cost nothing without a question", state.askShown && state.pictureWords == "arrow on each name" && !state.isChanging && path.isEmpty, path)
        state.askShown = false
        AIKey.shared.remove()
        editor.window?.close()
    }

    /// What a service answers for one tool, with all that it does not need.
    nonisolated static func step(_ kind: MarkWords.Kind, _ lines: [Int] = [], _ more: [String: Any] = [:]) -> [String: Any] {
        let all: [String: Any] = ["tool": kind.rawValue, "texts": lines.map { ["line": $0, "words": ""] }, "things": [], "path": [], "marks": [], "color": "usual", "size": "usual", "say": ""]
        return all.merging(more) { $1 }
    }
    nonisolated static func step(_ kind: MarkWords.Kind, _ more: [String: Any]) -> [String: Any] { step(kind, [], more) }

    /// Every tool that people have can be asked for with words.
    private static func tools(_ preferences: Preferences) async {
        preferences.toolStyles = [:]
        // The bars and the words must not drift apart.
        let known: [AnnotationTool: MarkWords.Kind] = [.arrow: .arrow, .line: .line, .rectangle: .box, .ellipse: .circle, .pen: .pen, .text: .text, .blur: .blur, .highlight: .highlight, .spotlight: .spotlight, .magnifier: .magnifier, .number: .number, .pointer: .pointer]
        check("every tool of the bar has a word", AnnotationTool.allCases.allSatisfy { known[$0] != nil })
        check("and is explained to the service", MarkWords.Kind.allCases.allSatisfy { PictureAI.question(for: "", [], .zero).contains("\n\($0.rawValue): ") })

        let names = [90, 240, 390].map { CGRect(x: 300, y: $0, width: 120, height: 30) }
        let page = NSImage(cgImage: RegressionTests.canvas(800, 500) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            for y in [80, 230, 380] { context.fill(CGRect(x: 300, y: y, width: 120, height: 30)) }
        }, size: NSSize(width: 800, height: 500))
        let service = OCRService()
        var reader = TextReader.usual
        reader.accurate = { _ in names.enumerated().map { RecognizedTextBlock(text: "Name \($0)", bounds: $1, confidence: 1) } }
        reader.fast = nil
        service.reader = reader
        let editor = EditorWindowController(image: page, ocrService: service, preferences: preferences, copiesOnOpen: false), state = editor.testState, canvas = editor.testCanvas
        editor.window?.layoutIfNeeded()
        await setUp(.google)
        nonisolated(unsafe) var sent: [String: Any] = [:]
        /// From the bottom, as the canvas counts.
        let places = names.map { CGRect(x: $0.minX, y: 500 - $0.maxY, width: $0.width, height: $0.height) }
        func run(_ steps: [String: Any]...) async -> [Annotation] {
            let before = Set(canvas.annotations.map(\.id)), answer = json(["steps": [["type": "model_output", "content": [["type": "text", "text": String(decoding: json(["steps": steps]), as: UTF8.self)]]]]])
            Line.service = { _, body in
                sent = body
                return .init(body: answer)
            }
            state.askWords = "do it"
            editor.ask("do it")
            await wait { state.toast?.icon != EditorState.Toast.busy && !state.isChanging }
            return canvas.annotations.filter { !before.contains($0.id) }
        }
        func undo() { state.toast?.action?.run() }
        func points(_ all: (Int, Int)...) -> [String: Any] { ["path": all.map { ["x": $0.0, "y": $0.1] }] }
        func isRed(_ color: NSColor) -> Bool { AnnotationStore.rgba(color) == AnnotationStore.rgba(.systemRed) }
        var said: String { state.toast?.message ?? "" }

        var new = await run(step(.line, points((100, 200), (900, 200))))
        let line = new.first as? LineAnnotation
        check("a line from one place to another", new.count == 1 && line?.startPoint == CGPoint(x: 80, y: 400) && line?.endPoint == CGPoint(x: 720, y: 400) && said == "1 line added", said)
        new = await run(step(.arrow, points((100, 500), (300, 800)).merging(["color": "blue", "size": "large"]) { $1 }))
        let arrow = new.first as? ArrowAnnotation
        check("an arrow, too, in the color and size that somebody said", arrow?.startPoint == CGPoint(x: 80, y: 250) && arrow.map { AnnotationStore.rgba($0.color) == AnnotationStore.rgba(.systemBlue) && $0.strokeWidth > 5 && $0.headLength > 20 } == true, "\(String(describing: arrow?.startPoint))")
        new = await run(step(.arrow, points((450, 210), (450, 810))))
        let between = new.first as? ArrowAnnotation
        check("from one name to another it stays out of both", between.map { $0.startPoint.y < places[0].minY && $0.endPoint.y > places[2].maxY && $0.startPoint.x == 360 } == true, "\(String(describing: between.map { ($0.startPoint, $0.endPoint) }))")
        undo()
        check("and the tool keeps its own", preferences.toolStyles["arrow"] == nil)
        new = await run(step(.cross, [1]))
        check("cross out goes through the text", (new.first as? LineAnnotation).map { places[1].insetBy(dx: -1, dy: 8).contains(CGPoint(x: $0.bounds.midX, y: $0.startPoint.y)) && $0.bounds.width == 120 } == true && said == "1 line added", said)
        undo()
        new = await run(step(.cross, ["things": [["box": [0, 0, 100, 100]]]]))
        check("without text it is two lines", new.count == 2 && new.allSatisfy { $0 is LineAnnotation }, said)
        undo()
        new = await run(step(.cross, points((100, 100), (900, 300))), step(.cross, points((900, 100), (100, 300))))
        check("and two strokes are only two", new.count == 2 && said == "2 lines added", said)
        undo()
        new = await run(step(.pen, points((100, 100), (150, 200), (250, 50))))
        check("a free drawing", (new.first as? PenAnnotation)?.points.count == 3 && said == "1 drawing added", said)
        undo()
        new = await run(step(.pen, points((100, 100), (150, 200))), step(.pen, points((200, 100), (250, 200))))
        check("with several strokes it is still one", new.count == 2 && said == "1 drawing added", said)
        undo()
        new = await run(step(.text, [0, 1], ["say": "Look here"]))
        let texts = new.compactMap { $0 as? TextAnnotation }
        check("words beside what is meant", texts.count == 2 && zip(texts, places).allSatisfy { text, place in text.text == "Look here" && !text.bounds.intersects(place) && text.bounds.insetBy(dx: -14, dy: -14).intersects(place) } && said == "2 texts added", "\(texts.map(\.bounds)) \(said)")
        undo()
        new = await run(step(.text, points((980, 20)).merging(["say": "Draft"]) { $1 }))
        check("or in a free place, but not over the edge", (new.first as? TextAnnotation).map { CGRect(x: 0, y: 0, width: 800, height: 500).contains($0.bounds) && $0.bounds.maxX > 750 } == true, "\(new.map(\.bounds))")
        undo()
        new = await run(step(.text, [0]))
        check("a text without words is none", new.isEmpty && said == "Found nothing like this", said)
        new = await run(step(.blur, [2], ["color": "black"]))
        check("a cover can be solid", (new.first as? BlurAnnotation)?.isSolid == true && said == "1 covered. Please check the rest.", said)
        undo()

        let count = canvas.annotations.count
        new = await run(step(.arrow, [0, 1, 2]), step(.circle, [1], ["color": "green"]), step(.highlight, [2]))
        check("several tools at once", new.count == 5 && new.filter { $0 is ArrowAnnotation }.count == 3 && new.contains { $0 is EllipseAnnotation } && ["1 circle, 3 arrows and 1 highlight added", "1 circle, 3 arrows, and 1 highlight added"].contains(said), said)
        let circle = new.first { $0 is EllipseAnnotation }, ends = new.compactMap { ($0 as? ArrowAnnotation)?.endPoint }
        check("the arrow ends at the circle, not in it", circle.map { circle in !ends.contains(where: circle.bounds.contains) } == true, "\(ends)")
        undo()
        check("and one undo for all of them", canvas.annotations.count == count && state.askWords == "do it")

        // The line and the blue arrow are still there.
        let told = ((sent["input"] as? [[String: Any]])?.last?["text"] as? String) ?? ""
        check("it hears which marks are there", told.contains("0 line, red, at (500, 200)") && told.contains("1 arrow, blue, at ("), told.components(separatedBy: "you do not see them:").last.map { String($0.prefix(200)) } ?? "")
        _ = await run(step(.restyle, ["marks": [0, 1, 9], "color": "green", "size": "large"]))
        let green = AnnotationStore.rgba(.systemGreen)
        check("marks get another color and size", canvas.annotations.allSatisfy { AnnotationStore.rgba($0.color) == green } && canvas.annotations[0].strokeWidth > 5 && said == "2 marks changed", said)
        undo()
        check("undo knows the old ones", isRed(canvas.annotations[0].color) && canvas.annotations[0].strokeWidth == 3 && canvas.annotations.count == 2)
        new = await run(step(.delete, ["marks": [0]]), step(.box, [0]))
        check("one is taken away, another one comes", canvas.annotations.count == 2 && new.first is RectangleAnnotation && said == "1 mark removed. 1 box added", said)
        undo()
        check("and both are undone", canvas.annotations.count == 2 && canvas.annotations.contains { $0 is LineAnnotation })

        _ = await run(step(.crop, ["things": [["box": [100, 250, 700, 750]]]]))
        check("a crop", canvas.image.size == NSSize(width: 416, height: 316) && said == "Cropped" && state.tool != .crop, "\(canvas.image.size) \(said)")
        undo()
        check("comes back with undo", canvas.image.size == NSSize(width: 800, height: 500))
        _ = await run(step(.crop, ["things": [["box": [0, 0, 1000, 1000]]]]))
        check("a crop to everything is none", canvas.image.size == NSSize(width: 800, height: 500) && said == "Found nothing like this", said)
        // Its upper side would go through the first name. All of that is closer than none of it.
        _ = await run(step(.crop, ["things": [["box": [220, 250, 700, 750]]]]))
        check("a crop cuts through nothing", (268...270).contains(canvas.image.size.height), "\(canvas.image.size)")
        undo()
        let border = state.backgroundPadding, liked = preferences.backgroundPadding
        _ = await run(step(.background, ["say": "ocean", "size": "large"]))
        check("a background", state.background.id == "Ocean" && state.backgroundPadding == 96 && said == "Background changed", said)
        undo()
        try? await Task.sleep(for: .seconds(0.7))
        check("goes away with undo, and the usual border stays", state.background == .none && state.backgroundPadding == border && preferences.backgroundPadding == liked)
        state.background = CaptureBackground.presets[1]
        _ = await run(step(.cutout))
        check("without anything to cut out it is the border that goes", state.background == .none && said == "Background removed", said)
        _ = await run(step(.copy, [1]))
        check("copies what is written there", Clipboard.pasteboard.string(forType: .string) == "Name 1" && said == "Copied 6 characters" && state.toast?.action == nil, said)
        _ = await run(step(.copy))
        check("or all of it", Clipboard.pasteboard.string(forType: .string) == "Name 0\nName 1\nName 2")

        // Several things, and one of them is a new picture. The answer here has none in it.
        new = await run(step(.arrow, [0]), step(.picture, ["say": "remove the car"]))
        check("only the rest is for a new picture, with the same press", new.count == 1 && !state.askShown && state.askWords == "remove the car" && (sent["model"] as? String)?.contains("banana") == true && said.hasPrefix("Google sent no picture back"), "\(sent["model"] ?? "") \(said)")
        _ = await run(step(.hide), step(.picture, ["say": "remove the car"]))
        await wait { said.contains("Please check") }
        check("what was hidden can be checked before a picture goes out", state.askShown && state.askWords == "remove the car" && !state.isChanging && (sent["model"] as? String)?.contains("banana") == false, "\(sent["model"] ?? "") \(said)")
        state.askShown = false
        _ = await run(step(.arrow, [1]), step(.box))
        check("what is not found is said", said == "1 arrow added. Not everything was found", said)

        // These work on this Mac, with messages of their own.
        _ = await run(step(.hide))
        await wait { state.toast?.message.contains("Please check") == true }
        check("private details are looked for here", said.hasPrefix("Nothing"), said)
        _ = await run(step(.background, ["say": "none"]))
        await wait(20) { state.toast?.message.hasPrefix("Looking") == false && state.toast != nil }
        check("the background is taken away here", said == "No person or thing to cut out" || state.isSubjectLifted, said)
        if state.isSubjectLifted {
            _ = await run(step(.cutout))
            check("asking twice does not bring it back", state.isSubjectLifted && said == "The background is gone already", said)
        }
        _ = await run(step(.translate, ["say": "pt-BR"]))
        await wait { !state.translationTexts.isEmpty }
        check("and a translation starts in the right language", state.translationConfig?.target?.languageCode == "pt", "\(String(describing: state.translationConfig?.target))")
        check("many kinds are only counted", MarkWords.said([(.arrow, 2), (.box, 1), (.line, 1), (.text, 3)]) == ["7 marks added"])
        check("a long text gets rows", MarkMaker.wrapped("This is a rather long sentence that would not fit into one row of a picture").split(separator: "\n").count == 2)
        AIKey.shared.remove()
        editor.window?.close()
    }

    /// The key: it is typed, and then the question is there.
    private static func form(_ preferences: Preferences) async {
        // SwiftUI puts its own menu there soon after the start.
        let edit = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        for (name, action, key) in [("paste", #selector(NSText.paste), "v"), ("copy", #selector(NSText.copy(_:)), "c"), ("select all", #selector(NSText.selectAll), "a"), ("undo", Selector(("undo:")), "z")] {
            check("\u{2318}\(key.uppercased()) can \(name) where people type", edit.filter { $0.action == action && $0.keyEquivalent == key }.count == 1)
        }
        let editor = EditorWindowController(image: SamplePicture.page, ocrService: blind, preferences: preferences, copiesOnOpen: false), state = editor.testState
        editor.window?.orderFrontRegardless()
        editor.askForChange()
        await wait { editor.window?.attachedSheet != nil }
        // Nothing beside a sheet closes it, so it is there after the browser.
        guard let sheet = editor.window?.attachedSheet else { return check("the key has a sheet", false) }
        func find(_ view: NSView) -> NSSecureTextField? { view as? NSSecureTextField ?? view.subviews.lazy.compactMap(find).first }
        await wait { sheet.contentView.flatMap(find) != nil }
        guard let field = sheet.contentView.flatMap(find) else { return check("the key has a place", false) }
        Line.service = { _, _ in .init(body: models(.google)) }
        sheet.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.insertText(googleKey, replacementRange: NSRange(location: 0, length: 0))
        await wait(1) { false }
        func press(_ code: Int, _ letter: String, in window: NSWindow) {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: UInt16(code)).map(window.sendEvent)
        }
        press(kVK_Return, "\r", in: sheet)
        await wait { state.askShown }
        check("after the key comes the question", state.askShown && !state.asksForKey && AIKey.shared.kept?.service == .google && editor.window?.attachedSheet == nil)
        guard let window = editor.window else { return }
        /// Comes in the way of a real one, so that the popover sees it.
        func post(_ event: NSEvent?) async {
            event.map { NSApp.postEvent($0, atStart: false) }
            await wait(0.8) { false }
        }
        func click() async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                await post(.mouseEvent(with: type, location: NSPoint(x: 60, y: 200), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
        }
        await wait(0.5) { false }
        state.askWords = "Remove the car"
        await click()
        check("a click on the picture leaves the question open", state.askShown)
        if let question = window.childWindows?.first(where: { $0.firstResponder is NSTextView }) { press(kVK_Escape, "\u{1B}", in: question) }
        await wait { !state.askShown }
        check("Escape closes it, and the words stay", !state.askShown && state.askWords == "Remove the car")
        state.askWords = ""
        window.close()
        AIKey.shared.remove()
    }

    /// Everything that can come between.
    private static func inTheWay(_ preferences: Preferences) async {
        func open() -> EditorWindowController {
            let editor = EditorWindowController(image: SamplePicture.page, ocrService: blind, preferences: preferences, copiesOnOpen: false)
            editor.window?.layoutIfNeeded()
            return editor
        }
        let editor = open(), state = editor.testState, image = editor.testCanvas.image
        _ = editor.testKey(toolKey("e", kVK_ANSI_E))
        check("without a key it asks for one", !state.askShown && state.asksForKey)
        state.asksForKey = false
        editor.change("Something")
        check("and nothing is sent", state.toast == nil)

        await setUp(.google)
        func ask(_ status: Int, _ body: Data, seconds: Double = 0) async -> String {
            Line.service = { _, _ in .init(status: status, body: body, seconds: seconds) }
            state.hideToast()
            editor.change("Something")
            await wait { state.toast?.icon != EditorState.Toast.busy }
            return state.toast?.message ?? ""
        }
        var said = await ask(400, json([["error": ["details": [["reason": "API_KEY_INVALID"]]]]]))
        check("a key that stopped working can be changed at once", said == "Google does not accept the key" && state.toast?.action?.title == "New key", said)
        state.toast?.action?.run()
        check("with the form for it", !state.askShown && state.asksForKey)
        state.asksForKey = false
        said = await ask(402, json(["error": ["status": "payment_required"]]))
        check("no credit is said", said == "Google needs a payment method" && state.toast?.action?.title == "Set up payment", said)
        said = await ask(200, json(["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": "I cannot"]]]]]))
        check("an answer without a picture is said", said.hasPrefix("Google sent no picture back"), said)
        said = await ask(200, json(["status": "failed", "errors": [["code": "image_safety", "message": "No"]]]))
        check("a refusal is said", said.hasPrefix("Google refused"), said)

        // The model is gone since the list was asked for.
        nonisolated(unsafe) var tried: [String] = []
        Line.service = { request, body in
            guard request.httpMethod == "POST" else { return .init(body: models(.google)) }
            tried.append(body["model"] as? String ?? "")
            return .init(status: 404, body: json(["error": ["message": "Not found", "status": "NOT_FOUND"]]))
        }
        state.hideToast()
        editor.change("Something")
        await wait { state.toast?.action?.title == "Try again" }
        check("a model that is gone is replaced", tried == ["gemini-nano-banana-3"] && AIKey.shared.kept?.model.id == "gemini-3.1-flash-image" && state.toast?.message == "Google does not have Nano Banana 3 any more. Now it is Nano Banana 2", "\(tried) \(state.toast?.message ?? "")")
        await setUp(.google)

        // A model that does not take everything gets what all of them take.
        for service in PictureAI.Service.allCases {
            await setUp(service)
            nonisolated(unsafe) var sizes: [String] = []
            Line.service = { _, body in
                let format = body["response_format"] as? [String: Any]
                sizes.append(format?["image_size"] as? String ?? body["size"] as? String ?? "none")
                guard sizes.count > 1 else { return .init(status: 400, body: json(["error": ["message": "This size is not supported", "status": "INVALID_ARGUMENT"]])) }
                return .init(body: picture(in: body).map { answer(painted($0, CGRect(x: 0.1, y: 0.7, width: 0.1, height: 0.1))) } ?? Data())
            }
            let before = editor.testCanvas.image
            editor.change("Something")
            await wait { state.toast?.icon != EditorState.Toast.busy }
            check("\(service): what a model does not take is asked again in a plain size", sizes.count == 2 && sizes.last == (service == .google ? "none" : "1536x1024") && editor.testCanvas.image !== before, "\(sizes) \(state.toast?.message ?? "")")
            editor.testCanvas.performUndo()
            sizes = []
            Line.service = { _, _ in sizes.append(""); return .init(status: 400, body: json(["error": ["message": "Never"]])) }
            editor.change("Something")
            await wait { state.toast?.icon != EditorState.Toast.busy }
            check("\(service): but only once", sizes.count == 2 && state.toast?.message == "\(service.name) says: Never", "\(sizes.count) \(state.toast?.message ?? "")")
        }
        await setUp(.google)

        Line.service = nil
        state.hideToast()
        editor.change("Something")
        await wait { state.toast?.icon != EditorState.Toast.busy }
        check("no internet is said", state.toast?.message == "Could not reach Google", state.toast?.message ?? "")
        check("after all this the picture is the same", editor.testCanvas.image === image && state.standing == nil)

        Line.service = { _, body in .init(body: picture(in: body).map { answer(painted($0, CGRect(x: 0.1, y: 0.7, width: 0.1, height: 0.1))) } ?? Data(), seconds: 1) }
        editor.change("Something")
        try? await Task.sleep(for: .milliseconds(300))
        state.toast?.action?.run()
        check("cancel says so", state.toast?.message.hasPrefix("Canceled") == true)
        try? await Task.sleep(for: .seconds(1.2))
        check("and nothing comes afterwards", editor.testCanvas.image === image && state.standing == nil)
        editor.change("Something")
        editor.testCanvas.mode = .crop
        editor.testCanvas.setCropSelection(CGRect(x: 40, y: 40, width: 300, height: 200))
        editor.testCanvas.applyCrop()
        let cropped = editor.testCanvas.image
        check("a crop meanwhile stops it, and it says why", state.toast?.message.contains("AI was stopped") == true && state.standing == nil, state.toast?.message ?? "")
        try? await Task.sleep(for: .seconds(1.4))
        check("the crop stays", editor.testCanvas.image === cropped)
        // The crop counts: only what is shown goes out, and is what comes back.
        editor.change("Something")
        await wait { editor.testCanvas.image !== cropped }
        check("a cropped picture can be changed", editor.testCanvas.image !== cropped && editor.testCanvas.image.size == cropped.size && editor.testCanvas.capture === editor.testCanvas.image)
        editor.testCanvas.performUndo()
        editor.testCanvas.performUndo()
        check("and undo goes back through all of it", editor.testCanvas.image === image && editor.testCanvas.capture === image)

        // A crop box that nobody confirmed counts, as when copying.
        nonisolated(unsafe) var sent: CGSize?
        Line.service = { _, body in
            let picture = picture(in: body)
            sent = picture.map { CGSize(width: $0.width, height: $0.height) }
            return .init(body: picture.map { answer(painted($0, CGRect(x: 0.1, y: 0.7, width: 0.1, height: 0.1))) } ?? Data(), seconds: 0.6)
        }
        state.tool = .crop
        editor.testCanvas.setCropSelection(CGRect(x: 40, y: 40, width: 200, height: 200))
        editor.change("Something")
        check("what is outside an open crop box is not sent", editor.testCanvas.image.size == CGSize(width: 200, height: 200) && state.toast?.icon == EditorState.Toast.busy)
        await wait { state.toast?.icon != EditorState.Toast.busy }
        check("only what is in it", sent.map { abs($0.width / $0.height - 1) < 0.01 } == true, "\(String(describing: sent))")
        check("the message has a button to undo it", state.toast?.action?.title == "Undo", state.toast?.message ?? "")
        state.toast?.action?.run()
        check("which does", editor.testCanvas.image.size == CGSize(width: 200, height: 200) && editor.testCanvas.capture === image)
        editor.testCanvas.performUndo()

        // Cropping as people do it: both messages arrive.
        editor.change("Something")
        check("the button waits, too", state.isChanging)
        state.tool = .crop
        editor.testCanvas.setCropSelection(CGRect(x: 40, y: 40, width: 200, height: 200))
        _ = editor.testKey(toolKey("\r", kVK_Return, []))
        check("a crop says that it stopped the change", state.toast?.message.hasPrefix("Cropped to 200") == true && state.toast?.message.hasSuffix("AI was stopped") == true && !state.isChanging, state.toast?.message ?? "")
        try? await Task.sleep(for: .milliseconds(50))
        state.showToast(icon: "checkmark", "Later")
        check("but only once", state.toast?.message == "Later")
        editor.testCanvas.performUndo()

        // Nothing goes out while the covers are still coming.
        let asked = Line.asked
        editor.hideDetails()
        editor.change("Something")
        check("nothing is sent while private details are looked for", Line.asked == asked && !state.isChanging && state.toast?.message.hasPrefix("Private details") == true, state.toast?.message ?? "")
        await wait(60) { state.standing == nil }
        editor.testCanvas.performUndo()

        // Paid, but nothing new to see: the person decides.
        Line.service = { _, body in .init(body: picture(in: body).map { answer(painted($0, nil)) } ?? Data()) }
        let same = editor.testCanvas.image
        editor.change("Something")
        await wait { state.toast?.icon != EditorState.Toast.busy }
        check("an answer that looks the same is not thrown away", editor.testCanvas.image === same && state.toast?.action?.title == "Use it anyway", state.toast?.message ?? "")
        state.toast?.action?.run()
        check("and can be used", editor.testCanvas.image !== same)
        while editor.testCanvas.image !== image, state.canUndo { editor.testCanvas.performUndo() }

        // A window whose background was taken away gets a new one everywhere.
        let shot = RegressionTests.canvas(800, 600, alpha: true) { context in
            context.setFillColor(CGColor(gray: 0.4, alpha: 1))
            context.fill(CGRect(x: 200, y: 150, width: 400, height: 300))
        }
        for isLifted in [false, true] {
            Line.service = { _, body in .init(body: picture(in: body).map { answer(painted($0, CGRect(x: 0, y: 0, width: 1, height: 1))) } ?? Data()) }
            let window = EditorWindowController(image: NSImage(cgImage: shot, size: NSSize(width: 400, height: 300)), ocrService: blind, preferences: preferences, shadowMargin: 40, copiesOnOpen: false), before = window.testCanvas.image
            window.testState.isSubjectLifted = isLifted
            window.change("Put a meadow behind it")
            await wait { window.testCanvas.image !== before }
            check(isLifted ? "without its background it gets a new one" : "a window keeps its shape", isGreen(color(cgImage(window.testCanvas.image), 0.05, 0.05)) == isLifted && (window.testCanvas.shadowMargin == 0) == isLifted)
            window.window?.close()
        }
        Line.service = { _, body in .init(body: picture(in: body).map { answer(painted($0, CGRect(x: 0.1, y: 0.7, width: 0.1, height: 0.1))) } ?? Data(), seconds: 1) }
        editor.change("Something")
        weak var closed = editor
        editor.window?.close()
        try? await Task.sleep(for: .seconds(1.4))
        check("closing the window stops it", closed.map { $0.testCanvas.image === image } ?? true)
        AIKey.shared.remove()
    }
}
#endif
