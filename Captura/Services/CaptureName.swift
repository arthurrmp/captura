import Foundation

/// What a new picture or video is called: "Safari 2026-12-24 at 14.05.12".
/// The app first, because that is what people remember, and a date that sorts
/// the same on every Mac, whatever its calendar or language.
enum CaptureName {
    /// `source` is the app it shows most of; nil when that is not clear.
    static func make(_ source: String?, fallback: String = String(localized: "Screenshot"), date: Date = Date()) -> String {
        let words = source.flatMap(clean) ?? fallback, parts = timestamp(date).split(separator: " ").map(String.init)
        return String(localized: "\(words) \(parts[0]) at \(parts[1])", comment: "The name of a new file: Safari 2026-12-24 at 14.05.12")
    }

    static func timestamp(_ date: Date) -> String { formatter.string(from: date) }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()

    /// No characters that break links, other systems or uploads.
    private static func clean(_ name: String) -> String? {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|#%&{}$!'@+`=").union(.controlCharacters).union(.illegalCharacters).union(.newlines)
        let words = name.unicodeScalars.filter { !bad.contains($0) && !(0x200B...0x200F).contains($0.value) && !(0x202A...0x202E).contains($0.value) }
        let result = String(String.UnicodeScalarView(words)).split(separator: " ").joined(separator: " ").prefix(40)
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `name.ext`, or `name 2.ext` when that one is taken.
    static func unused(_ name: String, _ ext: String, in folder: URL) -> URL {
        var url = folder.appendingPathComponent("\(name).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(counter).\(ext)")
            counter += 1
        }
        return url
    }
}
