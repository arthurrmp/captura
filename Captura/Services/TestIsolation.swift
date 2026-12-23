import Foundation

/// Test and gallery runs are the same app as the installed one, with the same
/// settings and the same Recents. They get their own, which end with the run:
/// a test must never change or delete anything that belongs to a person.
enum TestRun {
    static let isActive: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains {
            $0.hasPrefix("--preview") || $0.hasPrefix("--test-") || $0.hasPrefix("--dump-") || $0 == "--capture-menubar"
        }
        #else
        false
        #endif
    }()

    /// Only in a test run.
    static let folder: URL = {
        let all = FileManager.default.temporaryDirectory, manager = FileManager.default
        // What earlier runs left behind.
        for name in (try? manager.contentsOfDirectory(atPath: all.path)) ?? [] where name.hasPrefix("captura-test-") {
            if let process = pid_t(name.dropFirst(13)), kill(process, 0) != 0 { try? manager.removeItem(at: all.appendingPathComponent(name)) }
        }
        let folder = all.appendingPathComponent("captura-test-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()
}

extension UserDefaults {
    /// Where Captura keeps its settings. Use this, never `.standard`.
    static let captura: UserDefaults = TestRun.isActive ? ScratchDefaults() : .standard
}

/// Settings that live in memory. Values from the command line still count
/// (`-imageFormat jpg`, `-autoSaveToFolder '<true/>'`).
private final class ScratchDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)

    override func object(forKey key: String) -> Any? { values[key] ?? arguments[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }

    override func string(forKey key: String) -> String? { object(forKey: key) as? String ?? (object(forKey: key) as? NSNumber)?.stringValue }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? (object(forKey: key) as? NSString)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? (object(forKey: key) as? NSString)?.integerValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? (object(forKey: key) as? NSString)?.doubleValue ?? 0 }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func set(_ value: Float, forKey key: String) { values[key] = value }
    override func set(_ url: URL?, forKey key: String) { values[key] = url }
}
