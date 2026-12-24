import AppKit

/// Puts captures on the clipboard as PNG.
///
/// Handing an NSImage to the pasteboard stores an uncompressed TIFF: 32 MB
/// for one full screen, which is what chat apps then uploaded. Compressing
/// takes a moment, so the clipboard gets a promise right away and the data
/// is made in the background; pasting very quickly just waits for it.
@MainActor
enum Clipboard {
    private static var current: Promise?
    /// The last one in an earlier run counts too.
    private static var changeCount = UserDefaults.captura.object(forKey: "ownClipboard") as? Int ?? -1

    /// Whether what is copied is a picture from Captura.
    static func isOurs(_ pasteboard: NSPasteboard) -> Bool { pasteboard.changeCount == changeCount }

    static func copy(_ image: NSImage, options: ImageEncoder.Options, to pasteboard: NSPasteboard = .general) {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let promise = Promise(source, pointSize: image.size, options: options)
        let item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.png])
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        guard pasteboard == .general else { return }
        current = promise
        changeCount = pasteboard.changeCount
    }

    /// A promise dies with the app; before quitting it becomes real data.
    static func settle() {
        let pasteboard = NSPasteboard.general
        guard let current, pasteboard.changeCount == changeCount, let data = current.wait() else { return }
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .png)
        UserDefaults.captura.set(pasteboard.changeCount, forKey: "ownClipboard")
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
