import AppKit

/// Puts captures on the clipboard as PNG.
///
/// Handing an NSImage to the pasteboard stores an uncompressed TIFF: 32 MB
/// for one full screen, which is what chat apps then uploaded. Compressing
/// takes a moment, so the clipboard gets a promise right away and the data
/// is made in the background; pasting very quickly just waits for it.
@MainActor
enum Clipboard {
    /// What Captura put there last. `picture` says which capture it shows.
    private static var last: (promise: Promise, picture: URL?, pasteboard: NSPasteboard, changeCount: Int)?
    /// The last one in an earlier run counts too.
    private static var ownCount = UserDefaults.captura.object(forKey: "ownClipboard") as? Int ?? -1

    /// Whether what is copied is a picture from Captura.
    static func isOurs(_ pasteboard: NSPasteboard) -> Bool { pasteboard.changeCount == ownCount }

    /// Test runs have one of their own: they must not touch what someone copied.
    static var pasteboard: NSPasteboard = TestRun.isActive
        ? NSPasteboard(name: .init("captura-test-\(ProcessInfo.processInfo.processIdentifier)")) : .general

    static func copy(_ image: NSImage, of picture: URL? = nil, options: ImageEncoder.Options, to board: NSPasteboard? = nil) {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        copy(EncodedPicture(source, pointSize: image.size, options: options), of: picture, to: board)
    }

    static func copy(_ file: EncodedPicture, of picture: URL?, to board: NSPasteboard? = nil) {
        let pasteboard = board ?? pasteboard
        let promise = Promise(file)
        let item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.png])
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        last = (promise, picture, pasteboard, pasteboard.changeCount)
        ownCount = pasteboard.changeCount
    }

    static func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// True while nothing else was copied since Captura put `picture` there.
    static func holds(_ picture: URL) -> Bool {
        guard let last else { return false }
        return last.picture == picture && last.pasteboard == pasteboard && last.changeCount == pasteboard.changeCount
    }

    /// A promise dies with the app; before quitting it becomes real data.
    static func settle() {
        guard let last, last.pasteboard.changeCount == last.changeCount else { return }
        // Pasted once, it is real data already.
        if let file = last.promise.file {
            guard let data = file.wait() else { return }
            last.pasteboard.clearContents()
            last.pasteboard.setData(data, forType: .png)
        }
        ownCount = last.pasteboard.changeCount
        UserDefaults.captura.set(ownCount, forKey: "ownClipboard")
    }

    /// Keeps the packed file, not the picture: what was copied stays the same,
    /// whatever happens to the picture in Recents. Only until macOS has it, or
    /// something else is copied.
    private final class Promise: NSObject, NSPasteboardItemDataProvider {
        private(set) var file: EncodedPicture?

        init(_ file: EncodedPicture) { self.file = file }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if let data = file?.wait() { item.setData(data, forType: type) }
        }

        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) { file = nil }
    }
}
