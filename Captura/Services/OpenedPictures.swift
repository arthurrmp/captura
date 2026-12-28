import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Files from Finder: Open With, or dropped on the icon of Captura. The first
/// ones come before the app is ready.
@MainActor
enum OpenedFiles {
    private static var waiting: [URL] = []
    static var open: (([URL]) -> Void)? {
        didSet {
            guard let open, !waiting.isEmpty else { return }
            open(waiting)
            waiting = []
        }
    }

    static func add(_ urls: [URL]) {
        if let open { open(urls) } else { waiting += urls }
    }

    /// Pictures that were opened in this run, by file and date. Opening the
    /// same one again goes on where the person was.
    fileprivate static var known: [String: HistoryItem] = [:]
    fileprivate static let mostAtOnce = 10
}

/// Reads any picture as the editor needs it: the right way up and in the
/// colors of a screenshot.
enum PictureFile {
    enum Problem: Error { case broken, tooLarge }
    /// Twice what the largest phones make.
    static let mostPixels = 100_000_000

    static func read(_ url: URL) throws -> NSImage { try read(CGImageSourceCreateWithURL(url as CFURL, nil)) }
    static func read(_ data: Data) throws -> NSImage { try read(CGImageSourceCreateWithData(data as CFData, nil)) }

    private static func read(_ source: CGImageSource?) throws -> NSImage {
        guard let source, let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true else { throw Problem.broken }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let facts = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw Problem.broken }
        // Known before anything is unpacked.
        guard width.multipliedReportingOverflow(by: height).partialValue <= mostPixels, max(width, height) <= mostPixels else { throw Problem.tooLarge }
        // Phones store photos on their side, with a note.
        guard let upright = CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height), kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else { throw Problem.broken }

        // Screenshots of a Retina display say so. A photo gets as many pixels
        // per point as it needs to be about as large as a screen, or arrows
        // and text would be tiny on it.
        let isRetina = (facts[kCGImagePropertyDPIWidth] as? Double).map { abs($0 - 144) < 1 } == true
        let density = CGFloat(isRetina ? 2 : (max(upright.width, upright.height) + 2_399) / 2_400)
        return NSImage(cgImage: ImageEncoder.normalized(upright), size: NSSize(width: CGFloat(upright.width) / density, height: CGFloat(upright.height) / density))
    }
}

/// A picture another app put on the clipboard.
@MainActor
enum CopiedPicture {
    /// Tests have their own.
    static var board = TestRun.isActive ? NSPasteboard(name: .init("captura-test-\(ProcessInfo.processInfo.processIdentifier)")) : .general
    private static let kinds = [UTType.png, .heic, .jpeg, .webP, .gif, .tiff].map { NSPasteboard.PasteboardType($0.identifier) }

    /// Looks only at the kind of content: macOS asks the person when an app
    /// reads what is copied.
    static var isThere: Bool {
        guard !Clipboard.isOurs(board), let types = board.types else { return false }
        // Copied words and cells bring a picture of themselves along, and
        // files bring their icon.
        return types.contains(where: kinds.contains) && !types.contains(.string) && !types.contains(.fileURL)
    }

    static func read() -> Data? { board.availableType(from: kinds).flatMap(board.data) }
}

@MainActor
extension AppState {
    func openPictures(_ files: [URL]) async {
        var problems: [(name: String, problem: PictureFile.Problem)] = [], place: NSPoint?
        for file in files.prefix(OpenedFiles.mostAtOnce) {
            let changed = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            let key = "\(file.standardizedFileURL.path) \(changed?.timeIntervalSince1970 ?? 0)"
            var item = OpenedFiles.known[key].flatMap { known in historyService.items.first { $0.id == known.id && $0.date == known.date } }
            if item == nil {
                switch await Task.detached(priority: .userInitiated, operation: { Result { try PictureFile.read(file) } }).value {
                case .success(let image): item = keep(image, title: file.deletingPathExtension().lastPathComponent)
                case .failure(let error): problems.append((file.lastPathComponent, error as? PictureFile.Problem ?? .broken))
                }
            }
            guard let item else { continue }
            OpenedFiles.known[key] = item
            await openFromHistory(item)?.value
            // Next to each other, not exactly on top.
            if let window = EditorWindowController.window(documentURL: historyService.documentURL(for: item)) {
                place = window.cascadeTopLeft(from: place ?? .zero)
            }
        }
        if let first = problems.first {
            let text: LocalizedStringResource = problems.count > 1 ? "\(problems.count) pictures could not be opened"
                : first.problem == .tooLarge ? "\(Self.short(first.name)) is too large to open" : "\(Self.short(first.name)) could not be opened"
            HUD.show(icon: "exclamationmark.triangle", text, duration: 4)
        } else if files.count > OpenedFiles.mostAtOnce {
            HUD.show(icon: "photo.on.rectangle", "Opened the first \(OpenedFiles.mostAtOnce) pictures", duration: 4)
        }
    }

    func editCopiedPicture() async {
        guard let data = CopiedPicture.read(),
              let image = await Task.detached(priority: .userInitiated, operation: { try? PictureFile.read(data) }).value,
              let item = keep(image, title: CaptureName.make(nil, fallback: String(localized: "Picture"))) else {
            HUD.show(icon: "exclamationmark.triangle", "The copied picture could not be opened", duration: 4)
            return
        }
        openFromHistory(item)
    }

    /// A copy in Recents. The file of the person is only read.
    private func keep(_ image: NSImage, title: String) -> HistoryItem? {
        historyService.record(Capture(image: image, title: title, isScreenshot: false))
    }

    private static func short(_ name: String) -> String {
        name.count > 40 ? "\(name.prefix(24))\u{2026}\(name.suffix(12))" : name
    }
}
