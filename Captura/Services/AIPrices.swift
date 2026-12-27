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
    struct Use: Codable, Equatable, Sendable { var picture = 0, words = 0, pictureIn = 0, wordsIn = 0 }

    private struct Kept: Codable {
        var rates: [String: Rate] = [:], day = Date.distantPast
        /// The last change with each model, and the last one of each service.
        var uses: [String: Use] = [:]
    }

    @Published private var kept: Kept {
        didSet { UserDefaults.captura.set(try? JSONEncoder().encode(kept), forKey: "aiPrices") }
    }

    private init() { kept = UserDefaults.captura.data(forKey: "aiPrices").flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept() }

    /// Gets the list again, once a day at most, when somebody is about to see it.
    func look() async {
        // An older Captura kept only those that make pictures.
        guard Date().timeIntervalSince(kept.day) > 86_400 || !kept.rates.values.contains(where: { $0.picture == 0 }), let rates = try? await Self.rates(in: PictureAI.answer(to: URLRequest(url: Self.list))), !rates.isEmpty else { return }
        (kept.rates, kept.day) = (rates, Date())
    }

    func learn(_ use: Use?, _ model: PictureAI.Model, _ service: PictureAI.Service) {
        guard let use else { return }
        guard use.picture > 0 else { return kept.uses[model.id] = use }
        for name in [model.id, service.rawValue] { kept.uses[name] = use }
    }

    /// In dollars. The last change says it best.
    func cost(of model: PictureAI.Model, _ service: PictureAI.Service) -> Double? {
        guard let rate = kept.rates[model.id] else { return nil }
        // OpenAI decides for each picture how much work it is, so without any
        // change there is nothing to say.
        // It only looks: one picture and a page of text.
        let look = rate.picture == 0 ? Use(words: 500, wordsIn: 3_500) : nil
        guard let use = kept.uses[model.id] ?? look ?? (service == .openAI ? kept.uses[service.rawValue] : nil) else {
            return service == .openAI ? nil : model.hasOneSize ? rate.usual : rate.picture * 1680 // the 2K that Captura asks for
        }
        return rate.picture * Double(use.picture) + rate.words * Double(use.words) + rate.pictureIn * Double(use.pictureIn) + rate.wordsIn * Double(use.wordsIn)
    }

    /// "$0.05"
    func price(of model: PictureAI.Model, _ service: PictureAI.Service) -> String? {
        cost(of: model, service).map { max($0, 0.01).formatted(.currency(code: "USD").precision(.fractionLength(2))) }
    }

    /// Those that make pictures or look at them, by the name that their service
    /// has for them.
    nonisolated private static func rates(in data: Data) async throws -> [String: Rate] {
        struct Entry: Decodable {
            var numbers: [String: Double] = [:], maker = ""
            init(from decoder: Decoder) throws {
                // The list has hundreds of makers, and not all write it the same way.
                guard let all = try? decoder.container(keyedBy: Name.self) else { return }
                maker = (try? all.decode(String.self, forKey: Name("litellm_provider"))) ?? ""
                guard maker == "gemini" || maker == "openai" else { return }
                for key in ["output_cost_per_image_token", "output_cost_per_token", "input_cost_per_image_token", "input_cost_per_token", "output_cost_per_image"] {
                    numbers[key] = try? all.decode(Double.self, forKey: Name(key))
                }
            }
        }
        struct Name: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(_ name: String) { stringValue = name }
            init?(stringValue: String) { self.init(stringValue) }
            init?(intValue: Int) { nil }
        }
        var rates: [String: Rate] = [:]
        for (name, entry) in try JSONDecoder().decode([String: Entry].self, from: data) {
            let picture = entry.numbers["output_cost_per_image_token"] ?? 0
            guard picture > 0 || name.wholeMatch(of: /gemini\/gemini-[\d.]+-flash/) != nil else { continue }
            let words = entry.numbers["input_cost_per_token"] ?? 0
            rates[name.replacingOccurrences(of: "gemini/", with: "")] = Rate(
                picture: picture, words: entry.numbers["output_cost_per_token"] ?? 0,
                pictureIn: entry.numbers["input_cost_per_image_token"] ?? words, wordsIn: words, usual: entry.numbers["output_cost_per_image"]
            )
        }
        return rates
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
