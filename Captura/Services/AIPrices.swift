import Foundation

/// What one change with AI costs. Google and OpenAI say that only on their
/// websites, so the prices come from a public list that developers keep up to
/// date (LiteLLM, at GitHub). Nothing is sent there. A model that is not in the
/// list has no price here.
@MainActor
final class AIPrices: ObservableObject {
    static let shared = AIPrices()
    nonisolated static let list = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!

    /// In dollars, for one token.
    struct Rate: Codable, Equatable, Sendable {
        var picture: Double, words: Double, pictureIn: Double, wordsIn: Double
        /// For one picture in the usual size.
        var usual: Double?
    }

    /// What a change took, as the service counted it: the pictures and the words
    /// that it made, and those that it got.
    struct Use: Codable, Equatable, Sendable {
        var picture = 0, words = 0, pictureIn = 0, wordsIn = 0

        /// Of OpenAI, before anybody has changed a picture there: one of 1920 by 1248, in
        /// `Model.quality`. What comes out is as OpenAI counts it: 48 by 31 parts, a little
        /// more for a large one. What goes in is a guess, because OpenAI does not say it.
        static let usual = Use(picture: 1_636, pictureIn: 2_340, wordsIn: 100)
    }

    private struct Kept: Codable {
        var rates: [String: Rate] = [:], day = Date.distantPast
        /// The last change with each model, and the last one of each service.
        var uses: [String: Use] = [:]
        /// What it costs when one of OpenAI looks at a picture. Nil: from an
        /// older Captura.
        var looks: [String: Double]?
    }

    @Published private var kept: Kept {
        didSet { UserDefaults.captura.set(try? JSONEncoder().encode(kept), forKey: "aiPrices") }
    }

    private init() { kept = UserDefaults.captura.data(forKey: "aiPrices").flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept() }

    /// Gets the list again, once a day at most, when somebody is about to see it.
    func look() async {
        guard Date().timeIntervalSince(kept.day) > 86_400 || kept.looks == nil, let (rates, looks) = try? await Self.rates(in: PictureAI.answer(to: URLRequest(url: Self.list))), !rates.isEmpty else { return }
        (kept.rates, kept.looks, kept.day) = (rates, looks, Date())
    }

    /// The newest that looks at a picture for less than a cent. Of two that are
    /// as new, the better one costs more.
    func reader(among all: [PictureAI.Model]) -> PictureAI.Model? {
        let looks = kept.looks ?? [:]
        return all.filter { looks[$0.id].map { $0 < 0.01 } == true }.max { one, other in
            one.idVersion == other.idVersion ? looks[one.id]! < looks[other.id]! : one.idVersion.lexicographicallyPrecedes(other.idVersion)
        }
    }

    func learn(_ use: Use?, _ model: PictureAI.Model, _ service: PictureAI.Service) {
        guard let use, use.picture > 0 else { return }
        for name in [model.id, service.rawValue] { kept.uses[name] = use }
    }

    /// In dollars. The last change says it best.
    func cost(of model: PictureAI.Model, _ service: PictureAI.Service) -> Double? {
        guard let rate = kept.rates[model.id] else { return nil }
        guard let use = kept.uses[model.id] ?? (service == .openAI ? kept.uses[service.rawValue] ?? .usual : nil) else {
            return model.hasOneSize ? rate.usual : rate.picture * 1680 // the 2K that Captura asks for
        }
        return rate.picture * Double(use.picture) + rate.words * Double(use.words) + rate.pictureIn * Double(use.pictureIn) + rate.wordsIn * Double(use.wordsIn)
    }

    /// "$0.05"
    func price(of model: PictureAI.Model, _ service: PictureAI.Service) -> String? {
        cost(of: model, service).map { max($0, 0.01).formatted(.currency(code: "USD").precision(.fractionLength(2))) }
    }

    /// Those that make pictures, by the name that their service has for them.
    nonisolated private static func rates(in data: Data) async throws -> (pictures: [String: Rate], looks: [String: Double]) {
        struct Entry: Decodable {
            var numbers: [String: Double] = [:], maker = "", looks = false
            init(from decoder: Decoder) throws {
                // The list has hundreds of makers, and not all write it the same way.
                guard let all = try? decoder.container(keyedBy: Name.self) else { return }
                maker = (try? all.decode(String.self, forKey: Name("litellm_provider"))) ?? ""
                guard maker == "gemini" || maker == "openai" else { return }
                for key in ["output_cost_per_image_token", "output_cost_per_token", "input_cost_per_image_token", "input_cost_per_token", "output_cost_per_image"] {
                    numbers[key] = try? all.decode(Double.self, forKey: Name(key))
                }
                looks = maker == "openai" && (try? all.decode(Bool.self, forKey: Name("supports_vision"))) == true && (try? all.decode(Bool.self, forKey: Name("supports_response_schema"))) == true
            }
        }
        struct Name: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(_ name: String) { stringValue = name }
            init?(stringValue: String) { self.init(stringValue) }
            init?(intValue: Int) { nil }
        }
        var rates: [String: Rate] = [:], looks: [String: Double] = [:]
        for (name, entry) in try JSONDecoder().decode([String: Entry].self, from: data) {
            // A picture and a page of text, and a short answer.
            if entry.looks, let got = entry.numbers["input_cost_per_token"], let made = entry.numbers["output_cost_per_token"] { looks[name] = got * 4_500 + made * 600 }
            guard let picture = entry.numbers["output_cost_per_image_token"], picture > 0 else { continue }
            let words = entry.numbers["input_cost_per_token"] ?? 0
            rates[name.replacingOccurrences(of: "gemini/", with: "")] = Rate(
                picture: picture, words: entry.numbers["output_cost_per_token"] ?? 0,
                pictureIn: entry.numbers["input_cost_per_image_token"] ?? words, wordsIn: words, usual: entry.numbers["output_cost_per_image"]
            )
        }
        return (rates, looks)
    }
}

private extension PictureAI.Model {
    /// These cost the same for every size that Captura asks for, or make only
    /// one. A guess by the name, until the first change says it.
    var hasOneSize: Bool {
        let words = title.lowercased().split { !$0.isLetter }
        return version.isEmpty || words.contains("pro") || words.contains("lite")
    }
}
