import Foundation
import Security

/// The person's own key for a service that changes pictures. The key is in the
/// keychain of this Mac; the settings only know whose it is and how it ends.
@MainActor
final class AIKey: ObservableObject {
    static let shared = AIKey()

    struct Kept: Codable, Equatable {
        let service: PictureAI.Service
        /// The last four letters, so that people know which one it is.
        let ending: String
        /// What the service had when it was asked last.
        var models: [PictureAI.Model]
        /// Those that can say where marks go. Nil: from an older Captura.
        fileprivate(set) var readers: [PictureAI.Model]?
        /// Nil: always the newest.
        fileprivate(set) var choice: PictureAI.Model?
        /// The person typed the name, so it does not have to be in the list.
        fileprivate(set) var isTyped = false

        var model: PictureAI.Model { choice ?? PictureAI.newest(models) ?? .init(id: "", title: "") }

        fileprivate mutating func choose(_ model: PictureAI.Model?, isTyped: Bool = false) { (choice, self.isTyped) = (model, isTyped) }
    }

    /// Nil without a key.
    @Published private(set) var kept: Kept? {
        didSet { UserDefaults.captura.set(kept.flatMap { try? JSONEncoder().encode($0) }, forKey: "aiKey") }
    }

    /// The id of what somebody chose. Nil: always the newest.
    var choice: String? {
        get { kept?.choice?.id }
        set { kept?.choose(kept?.models.first { $0.id == newValue }) }
    }

    /// For one that is not in the list.
    func choose(named typed: String) {
        let id = Self.clean(typed).replacingOccurrences(of: "models/", with: "")
        guard !id.isEmpty, kept != nil else { return }
        if kept?.models.contains(where: { $0.id == id }) == true { choice = id } else { kept?.choose(.init(id: id, title: PictureAI.title(id)), isTyped: true) }
    }

    // MARK: - Which models there are

    private var lastLook = Date.distantPast
    /// The service still had them in its list, but not any more when asked.
    private var gone = Set<String>()

    /// Asks the service again, whenever somebody is about to see the list. When
    /// that does not work, the last one is still there.
    func look(again: Bool = false) async {
        guard let old = kept, again || Date().timeIntervalSince(lastLook) > 300 else { return }
        lastLook = Date()
        Task { await AIPrices.shared.look() }
        guard let key = try? await read(), let all = try? await PictureAI.models(of: old.service, key: key), case let models = all.pictures.filter({ !gone.contains($0.id) }), !models.isEmpty else { return lastLook = .distantPast }
        // Another key by now.
        guard var now = kept, now.service == old.service, now.ending == old.ending else { return }
        (now.models, now.readers) = (models, all.readers)
        if let choice = now.choice, !now.isTyped { now.choice = models.first { $0.id == choice.id } }
        if now != kept { kept = now }
    }

    /// The service does not have it any more, so the newest takes its place.
    func drop(_ model: PictureAI.Model) async {
        gone.insert(model.id)
        if kept?.choice?.id == model.id { kept?.choose(nil) }
        await look(again: true)
        guard let left = kept?.models.filter({ $0.id != model.id }), !left.isEmpty else { return }
        kept?.models = left
    }

    /// Who says where marks go. Nil: the service has nobody for that.
    func reader() async throws -> PictureAI.Model? {
        guard let kept else { throw PictureAI.Problem.noKey }
        func best(_ all: [PictureAI.Model]) -> PictureAI.Model? {
            let left = all.filter { !gone.contains($0.id) }
            return kept.service == .google ? left.first : AIPrices.shared.reader(among: left)
        }
        if let known = best(kept.readers ?? []) { return known }
        let all = try await PictureAI.models(of: kept.service, key: read()).readers
        if kept.service == .openAI { await AIPrices.shared.look() }
        return best(all)
    }

    private init() { kept = UserDefaults.captura.data(forKey: "aiKey").flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } }

    enum Refusal: Error { case notKept }

    static func clean(_ typed: String) -> String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Asks the service if the key is good, then keeps it. The one from before
    /// stays when it is not.
    func use(_ typed: String, of service: PictureAI.Service) async throws {
        let key = Self.clean(typed), (models, readers) = try await PictureAI.models(of: service, key: key)
        guard await Task.detached(operation: { KeyBox.keep(key) }).value else { throw Refusal.notKept }
        kept = Kept(service: service, ending: String(key.suffix(4)), models: models, readers: readers, choice: models.first { $0.id == kept?.choice?.id })
        (lastLook, gone) = (Date(), [])
        Task { await AIPrices.shared.look() }
    }

    func remove() {
        kept = nil
        if TestRun.isActive { KeyBox.remove() } else { Task.detached { KeyBox.remove() } }
    }

    /// macOS can ask the person first, so nobody waits for it on the main thread.
    func read() async throws -> String {
        guard let key = await Task.detached(operation: { KeyBox.read() }).value, !key.isEmpty else { throw PictureAI.Problem.noKey }
        return key
    }
}

private enum KeyBox {
    private static let place: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "dev.arthurmachado.Captura.ai", kSecAttrAccount: "key",
    ]
    /// Tests never touch the keychain of the person.
    nonisolated(unsafe) private static var test: String?

    static func keep(_ key: String) -> Bool {
        if TestRun.isActive { test = key; return true }
        let data = Data(key.utf8)
        let changed = SecItemUpdate(place as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard changed == errSecItemNotFound else { return changed == errSecSuccess }
        return SecItemAdd(place.merging([kSecValueData: data, kSecAttrLabel: "Captura: key for editing with AI"]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        if TestRun.isActive { return test }
        var found: CFTypeRef?
        guard SecItemCopyMatching(place.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove() {
        if TestRun.isActive { test = nil } else { SecItemDelete(place as CFDictionary) }
    }
}
