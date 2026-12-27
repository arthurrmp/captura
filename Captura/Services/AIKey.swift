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
        var models: [PictureAI.Model]
        var model: String
    }

    /// Nil without a key.
    @Published private(set) var kept: Kept? {
        didSet { UserDefaults.captura.set(kept.flatMap { try? JSONEncoder().encode($0) }, forKey: "aiKey") }
    }

    var model: String {
        get { kept?.model ?? "" }
        set { kept?.model = newValue }
    }

    private init() { kept = UserDefaults.captura.data(forKey: "aiKey").flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } }

    enum Refusal: Error { case notKept }

    static func clean(_ typed: String) -> String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Asks the service if the key is good, then keeps it. The one from before
    /// stays when it is not.
    func use(_ typed: String, of service: PictureAI.Service) async throws {
        let key = Self.clean(typed), models = try await PictureAI.models(of: service, key: key)
        guard await Task.detached(operation: { KeyBox.keep(key) }).value else { throw Refusal.notKept }
        let model = kept.flatMap { old in models.contains { $0.id == old.model } ? old.model : nil } ?? service.usual.first { id in models.contains { $0.id == id } } ?? models.first?.id ?? ""
        kept = Kept(service: service, ending: String(key.suffix(4)), models: models, model: model)
    }

    func remove() {
        kept = nil
        if TestRun.isActive { KeyBox.remove() } else { Task.detached { KeyBox.remove() } }
    }

    /// macOS can ask the person first, so nobody waits for it on the main thread.
    func read() async throws -> String {
        guard let key = await Task.detached(operation: { KeyBox.read() }).value, !key.isEmpty else { throw PictureAI.Problem.wrongKey }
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
