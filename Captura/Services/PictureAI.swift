import AppKit
import ImageIO

/// Changes a picture with words. A service on the internet does it, and the
/// person pays that service with a key of their own (`AIKey`).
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
        /// The one to start with, and what to take when it is gone.
        var usual: [String] { self == .google ? ["gemini-nano-banana-3", "gemini-3.1-flash-image"] : ["gpt-image-2.6-sunburst", "gpt-image-2.6-flare"] }

        /// Whose key this is. Nil when it does not say.
        init?(key: String) {
            if key.hasPrefix("sk-") { self = .openAI } else if key.hasPrefix("AIza") || key.hasPrefix("AQ.") { self = .google } else { return nil }
        }

        fileprivate var address: URL { URL(string: self == .google ? "https://generativelanguage.googleapis.com/v1beta/" : "https://api.openai.com/v1/")! }
    }

    struct Model: Codable, Hashable, Sendable { let id: String, title: String }

    enum Problem: Error, Equatable {
        case offline, slow, busy, wrongKey, noKey, noCredit, refused, notVerified, modelGone, tooLong, noPicture
        /// What the service says about it.
        case other(String)
    }

    // MARK: - Asking

    /// The models that can change pictures. Costs nothing, so it is also how a
    /// key is checked.
    static func models(of service: Service, key: String) async throws -> [Model] {
        let data: Data
        do {
            data = try await answer(to: request(service, service == .google ? "models?pageSize=1000" : "models", key: key))
        } catch Problem.other(let words) where service == .openAI && words.contains("api.model.read") {
            // A key that may make pictures, but not look at the list.
            return service.usual.map { Model(id: $0, title: title($0)) }
        }
        let list = try? JSONDecoder().decode(ModelList.self, from: data)
        let found: [Model] = service == .google
            ? (list?.models ?? []).map { model in
                let id = model.name.replacingOccurrences(of: "models/", with: "")
                return Model(id: id, title: model.displayName ?? title(id))
            }.filter { $0.id.contains("nano-banana") || $0.id.hasPrefix("gemini") && $0.id.contains("-image") }
            : (list?.data ?? []).sorted { ($0.created ?? 0) > ($1.created ?? 0) }.map { Model(id: $0.id, title: title($0.id)) }
                // The same ones are there again with a date.
                .filter { $0.id.hasPrefix("gpt-image") && $0.id.range(of: "-\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) == nil }
        guard !found.isEmpty else { return service.usual.map { Model(id: $0, title: title($0)) } }
        return found
    }

    /// "gpt-image-2.6-flare" is "GPT Image 2.6 Flare" for people.
    static func title(_ id: String) -> String {
        id.split(separator: "-").map { $0 == "gpt" ? "GPT" : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// The picture as the service changed it, on the same canvas as `sent`.
    static func change(_ sent: Sent, words: String, service: Service, model: String, key: String) async throws -> CGImage {
        let ask = "Edit this image: \(words)\n\nChange only what is asked for. Keep everything else exactly as it is, in the same place and in the same size, with the same framing, and keep all other text letter for letter."
        var request = request(service, service == .google ? "interactions" : "images/edits", key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let picture = sent.file.base64EncodedString()
        let body: [String: Any] = service == .google ? [
            "model": model, "store": false,
            "input": [["type": "image", "mime_type": sent.kind, "data": picture], ["type": "text", "text": ask]],
            "response_format": ["type": "image", "mime_type": "image/png", "aspect_ratio": sent.frame.ratio ?? "1:1", "image_size": model.contains("lite") ? "1K" : "2K"],
        ] : [
            "model": model, "store": false, "prompt": ask, "images": [["image_url": "data:\(sent.kind);base64,\(picture)"]],
            "size": "\(sent.frame.width)x\(sent.frame.height)", "output_format": "png",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await answer(to: request), made: String?
        if service == .google {
            let answer = try? JSONDecoder().decode(Interaction.self, from: data)
            made = answer?.steps?.filter { $0.type == "model_output" }.flatMap { $0.content ?? [] }.last { $0.type == "image" }?.data
            if made == nil, let error = answer?.errors?.first { throw problem(200, code: error.code ?? "", message: error.message ?? "") }
        } else {
            made = (try? JSONDecoder().decode(Pictures.self, from: data))?.data.first?.b64_json
        }
        // It answered with words, or not at all.
        guard let made else { throw Problem.noPicture }
        guard let bytes = Data(base64Encoded: made), let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { throw Problem.noPicture }
        return image
    }

    private struct ModelList: Decodable {
        struct Google: Decodable { let name: String, displayName: String? }
        struct OpenAI: Decodable { let id: String, created: Double? }
        let models: [Google]?, data: [OpenAI]?
    }
    private struct Interaction: Decodable {
        struct Step: Decodable { let type: String?, content: [Part]? }
        struct Part: Decodable { let type: String?, data: String? }
        struct Failure: Decodable { let code: String?, message: String? }
        let steps: [Step]?, errors: [Failure]?
    }
    private struct Pictures: Decodable {
        struct One: Decodable { let b64_json: String? }
        let data: [One]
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
        // Without this macOS says which app, which Mac and which language it is.
        request.setValue("Captura", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func answer(to request: URLRequest) async throws -> Data {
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
        return .other(message)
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

        /// Nil when the picture is so long that most of it would be margin.
        init?(for picture: CGSize, _ service: Service, model: String) {
            guard picture.width >= 1, picture.height >= 1 else { return nil }
            let shape = picture.width / picture.height
            var ratio: String?, wanted = min(max(shape, 1 / 2.95), 2.95)
            if service == .google {
                var all = [(1, 1), (2, 3), (3, 2), (3, 4), (4, 3), (4, 5), (5, 4), (9, 16), (16, 9), (21, 9)]
                if !model.contains("-pro"), !model.contains("2.5") { all += [(1, 4), (4, 1), (1, 8), (8, 1)] }
                // The one with the smallest margin.
                let best = all.min { abs(log(CGFloat($0.0) / CGFloat($0.1) / shape)) < abs(log(CGFloat($1.0) / CGFloat($1.1) / shape)) }!
                (ratio, wanted) = ("\(best.0):\(best.1)", CGFloat(best.0) / CGFloat(best.1))
            }
            guard max(wanted / shape, shape / wanted) < 1.6 else { return nil }
            let whole = wanted > shape ? CGSize(width: picture.height * wanted, height: picture.height) : CGSize(width: picture.width, height: picture.width / wanted)
            // Small ones are blown up: with few pixels the services do badly.
            let area = whole.width * whole.height, most: CGFloat = service == .google ? 4_194_304 : 2_400_000
            let scale = (min(max(area, 1_048_576), most) / area).squareRoot()
            func side(_ length: CGFloat) -> Int { service == .google ? max(1, Int((length * scale).rounded())) : Int((length * scale / 16).rounded(.up)) * 16 }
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
