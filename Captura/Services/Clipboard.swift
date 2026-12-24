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
        let pasteboard = board ?? pasteboard
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let promise = Promise(source, pointSize: image.size, options: options)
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
        guard let last, last.pasteboard.changeCount == last.changeCount, let data = last.promise.wait() else { return }
        last.pasteboard.clearContents()
        last.pasteboard.setData(data, forType: .png)
        ownCount = last.pasteboard.changeCount
        UserDefaults.captura.set(ownCount, forKey: "ownClipboard")
    }

    private final class Promise: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
        private let ready = DispatchGroup()
        private var data: Data?

        init(_ image: CGImage, pointSize: CGSize, options: ImageEncoder.Options) {
            super.init()
            DispatchQueue.global(qos: .userInitiated).async(group: ready) { [self] in
                data = ImageEncoder.data(for: image, pointSize: pointSize, options: options)
            }
        }

        func wait() -> Data? {
            ready.wait()
            return data
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if let data = wait() { item.setData(data, forType: type) }
        }
    }
}
