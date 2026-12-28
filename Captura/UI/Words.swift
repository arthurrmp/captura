import Foundation

// Every text people read is a `LocalizedStringResource`, or made with
// `String(localized:)`. The translations are in Localizable.xcstrings.

extension LocalizedStringResource {
    /// Words that are the same in every language: a name, a price, a size.
    static func plain(_ words: String) -> Self { "\(words)" }
}

extension Locale {
    /// The words of Captura, and dates in the order of this country.
    static let words = Locale(languageCode: .init(Bundle.main.preferredLocalizations.first ?? "en"), languageRegion: current.region)

    /// Chinese and Japanese have no space after a full stop.
    static let betweenSentences = ["ja", "zh"].contains(words.language.languageCode?.identifier) ? "" : " "
}

extension URL {
    private static let ownFolders: [String: String] = {
        let manager = FileManager.default
        let places: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory, .downloadsDirectory, .picturesDirectory, .moviesDirectory]
        return Dictionary(places.compactMap { manager.urls(for: $0, in: .userDomainMask).first }.map { ($0.standardizedFileURL.path, manager.displayName(atPath: $0.path)) }) { first, _ in first }
    }()

    /// The name of a folder as Finder shows it: "Schreibtisch" for Desktop.
    /// Only the folders of macOS have such a name, and a server is not asked.
    var folderName: String { Self.ownFolders[standardizedFileURL.path] ?? lastPathComponent }

    /// The way to a folder from the home folder: "Schreibtisch/Work".
    var folderPath: String {
        let path = standardizedFileURL.path
        if let own = Self.ownFolders.first(where: { path == $0.key || path.hasPrefix($0.key + "/") }) { return own.value + path.dropFirst(own.key.count) }
        let short = (path as NSString).abbreviatingWithTildeInPath
        return short.hasPrefix("~/") ? String(short.dropFirst(2)) : short
    }
}
