import AppKit
import AVFoundation
import Combine
import ImageIO
import UniformTypeIdentifiers

struct HistoryItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let date: Date
    var thumbnail: NSImage
    /// Bumped when the thumbnail is re-rendered after edits, so views that diff
    /// on equality refresh even though id/url are unchanged.
    var revision = 0
    /// Length in seconds; set for screen recordings, nil for captures.
    var duration: TimeInterval?
    var isRecording: Bool { duration != nil }

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision
    }
}

/// Keeps every capture on disk (Application Support/Captura/History) so
/// nothing is lost even when a capture was only copied to the clipboard.
@MainActor
final class HistoryService: ObservableObject {
    @Published private(set) var items: [HistoryItem] = []

    private let maxItems = 30
    private let directory: URL
    /// Ready-to-share versions (small, with the edits) for dragging out.
    private let exportDirectory: URL
    /// Captures whose file is still being written, with their shadow margin.
    private var unsaved: [String: (image: NSImage, shadowMargin: CGFloat)] = [:]

    /// What dragging out of Recents produces. Changing it drops the cache.
    var exportOptions = ImageEncoder.Options() {
        didSet {
            // Remembered across launches: the cache is only stale when the
            // settings really changed, or the way edits are drawn (the end).
            let key = "\(exportOptions.format.rawValue)-\(exportOptions.compact)-\(exportOptions.standardResolution)-covers2"
            guard UserDefaults.captura.string(forKey: "exportCacheOptions") != key else { return }
            UserDefaults.captura.set(key, forKey: "exportCacheOptions")
            try? FileManager.default.removeItem(at: exportDirectory)
        }
    }

    #if DEBUG
    func galleryItems(_ made: [HistoryItem]) { items = made }
    #endif

    init() {
        let base = TestRun.isActive ? TestRun.folder : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = base.appendingPathComponent("Captura/History", isDirectory: true)
        exportDirectory = directory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    /// Saves a capture into history. The published list updates IMMEDIATELY
    /// (thumbnail comes from the in-memory image); the expensive PNG encode,
    /// and disk write run in the background.
    @discardableResult
    func record(_ capture: Capture) -> HistoryItem? {
        let image = capture.image, margin = capture.shadowMargin
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        // Two in one second: the first may not be on the disk yet.
        var name = "\(capture.name).png", counter = 2
        while items.contains(where: { $0.id == name }) || FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "\(capture.name) \(counter).png"
            counter += 1
        }
        let url = directory.appendingPathComponent(name)

        guard let thumbnail = Self.makeThumbnail(from: cgImage) else { return nil }
        let item = HistoryItem(id: name, url: url, date: Date(), thumbnail: thumbnail)
        items.insert(item, at: 0)
        unsaved[name] = (image, margin)
        prune()

        let pointSize = image.size
        Task.detached(priority: .utility) { [weak self] in
            // Full quality here: edits always start from the original.
            let isNew = ImageEncoder.losslessPNG(for: cgImage, pointSize: pointSize).map { Self.writeNew($0, to: url) } ?? false
            if isNew { Self.rememberShadowMargin(margin, of: url) }
            let saved = isNew || FileManager.default.fileExists(atPath: url.path)
            await MainActor.run { [weak self] in
                self?.unsaved[name] = nil
                guard saved else {
                    self?.items.removeAll { $0.id == name }
                    HUD.show(icon: "externaldrive.badge.exclamationmark", "The capture could not be kept in Recents. Is the disk full?", duration: 4)
                    return
                }
                // Thrown away before its file was there.
                if self?.items.contains(where: { $0.id == name }) == false { try? FileManager.default.removeItem(at: url) }
            }
        }
        return item
    }

    /// Never over a picture that the editor made meanwhile (`replacePicture`).
    nonisolated private static func writeNew(_ data: Data, to url: URL) -> Bool {
        let draft = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: draft) }
        return (try? data.write(to: draft)) != nil && (try? FileManager.default.moveItem(at: draft, to: url)) != nil
    }

    /// In the editor another picture was joined to this one: `data` is the
    /// capture now. It keeps its place in Recents, which goes by the date.
    func replacePicture(of item: HistoryItem, with data: Data, shadowMargin: CGFloat) -> Bool {
        // Thrown away meanwhile: writing it would bring it back.
        guard items.contains(where: { $0.id == item.id }) else { return false }
        let date = (try? FileManager.default.attributesOfItem(atPath: item.url.path))?[.modificationDate] as? Date ?? item.date
        guard (try? data.write(to: item.url, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.url.path)
        removexattr(item.url.path, Self.marginKey, 0)
        Self.rememberShadowMargin(shadowMargin, of: item.url)
        unsaved[item.id] = nil
        try? FileManager.default.removeItem(at: exportFile(for: item))
        return true
    }

    /// Sidecar path holding a capture's editable annotations (see
    /// `AnnotationStore`). Sits beside the PNG with a `.captura` extension, so
    /// `load()`'s PNG filter never mistakes it for a capture.
    func documentURL(for item: HistoryItem) -> URL {
        item.url.deletingPathExtension().appendingPathExtension("captura")
    }

    /// Fast downscale straight from the capture, no encode/decode round trip.
    nonisolated private static func makeThumbnail(from cgImage: CGImage, maxSide: CGFloat = 320) -> NSImage? {
        let scale = min(1, maxSide / CGFloat(max(cgImage.width, cgImage.height)))
        let width = max(1, Int(CGFloat(cgImage.width) * scale))
        let height = max(1, Int(CGFloat(cgImage.height) * scale))
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: width, height: height))
    }

    func image(for item: HistoryItem) -> NSImage? {
        unsaved[item.id]?.image ?? NSImage(contentsOf: item.url)
    }

    // MARK: - Sharing

    /// The file to drag out: compressed like every other export, and with the
    /// annotations when the capture was edited. Made on first use.
    ///
    /// Never falls back to the original file: that one has no blur on it, and
    /// people drag captures out after hiding something. Nil means no drag.
    func exportURL(for item: HistoryItem) -> URL? {
        guard !item.isRecording else { return item.url }
        let url = exportFile(for: item)
        let document = documentURL(for: item)
        func changed(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        if let made = changed(url), made >= changed(document) ?? .distantPast { return url }
        try? FileManager.default.removeItem(at: url)
        guard let original = image(for: item) else { return nil }
        guard changed(document) != nil else { return writeExport(original, to: url) ? url : nil }
        guard let edited = AnnotationStore.render(original, documentURL: document, shadowMargin: shadowMargin(of: item)) else { return nil }
        return writeExport(edited, to: url) ? url : nil
    }

    /// Makes the file to drag out early, so a drag starts without a wait. Only
    /// for a picture nobody edited: a slow one must never replace the version
    /// with the blur on it.
    func prepareExport(_ item: HistoryItem) {
        let url = exportFile(for: item), document = documentURL(for: item), options = exportOptions
        func isNeeded() -> Bool {
            !FileManager.default.fileExists(atPath: url.path) && !FileManager.default.fileExists(atPath: document.path)
                && options == exportOptions && items.contains { $0.id == item.id }
        }
        guard !item.isRecording, isNeeded(), let image = image(for: item),
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let points = image.size
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                ImageEncoder.data(for: source, pointSize: points, options: options)
            }.value
            guard let data, isNeeded() else { return }
            try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func exportFile(for item: HistoryItem) -> URL {
        exportDirectory.appendingPathComponent(item.url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(exportOptions.format.rawValue)
    }

    private func writeExport(_ image: NSImage, to url: URL) -> Bool {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = ImageEncoder.data(for: source, pointSize: image.size, options: exportOptions) else { return false }
        try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    // MARK: - Recordings

    private struct SavedRecording: Codable { var path: String; var date: Date; var duration: TimeInterval }

    /// Adds a recording. The file belongs to the user and stays where it is:
    /// falling off the end of Recents never deletes a video.
    func addRecording(_ url: URL) async {
        guard let item = await Self.recordingItem(url, date: Date()) else { return }
        items.removeAll { $0.url == url }
        items.insert(item, at: 0)
        prune()
        saveRecordings()
    }

    /// The file at `url` was trimmed, moved or deleted.
    func refreshRecording(_ url: URL) async {
        let candidates = [url, url.deletingPathExtension().appendingPathExtension("mp4")]
        let index = items.firstIndex { $0.url == url }
        let date = index.map { items[$0].date } ?? Date()
        items.removeAll { $0.url == url }
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
           let item = await Self.recordingItem(found, date: date) {
            items.append(item)
            items.sort { $0.date > $1.date }
        }
        saveRecordings()
    }

    private func saveRecordings() {
        let list = items.compactMap { item in item.duration.map { SavedRecording(path: item.url.path, date: item.date, duration: $0) } }
        UserDefaults.captura.set(try? JSONEncoder().encode(list), forKey: "recordings")
    }

    nonisolated private static func recordingItem(_ url: URL, date: Date) async -> HistoryItem? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let frame = try? await generator.image(at: CMTime(seconds: min(1, duration.seconds / 2), preferredTimescale: 600)).image else { return nil }
        return HistoryItem(
            id: url.path, url: url, date: date,
            thumbnail: NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height)),
            duration: duration.seconds
        )
    }

    /// Refreshes a capture's Recents thumbnail from an edited render (annotations
    /// + framing), so the menu reflects the tools the user applied. The capture
    /// file on disk stays the untouched original; only the in-memory thumbnail
    /// changes.
    func updateThumbnail(forCaptureAt url: URL, from image: NSImage) {
        guard let index = items.firstIndex(where: { $0.url == url }),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let thumbnail = Self.makeThumbnail(from: cgImage)
        else { return }
        items[index].thumbnail = thumbnail
        items[index].revision += 1
        // Dragging it out must give the edited version from now on.
        let file = exportFile(for: items[index])
        try? FileManager.default.removeItem(at: file)
        _ = writeExport(image, to: file)
    }

    func delete(_ item: HistoryItem) {
        if item.isRecording {
            NSWorkspace.shared.recycle([item.url])
            items.removeAll { $0.id == item.id }
            saveRecordings()
            return
        }
        try? FileManager.default.removeItem(at: exportFile(for: item))
        try? FileManager.default.removeItem(at: item.url)
        try? FileManager.default.removeItem(at: documentURL(for: item))
        items.removeAll { $0.id == item.id }
    }

    func clear() {
        for item in items where !item.isRecording {
            try? FileManager.default.removeItem(at: item.url)
            try? FileManager.default.removeItem(at: documentURL(for: item))
        }
        try? FileManager.default.removeItem(at: exportDirectory)
        items.removeAll()
        saveRecordings()
    }

    // MARK: - Internals

    private func load() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        let sorted = urls
            .filter { $0.pathExtension.lowercased() == "png" }
            .compactMap { url -> (URL, Date)? in
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return date.map { (url, $0) }
            }
            .sorted { $0.1 > $1.1 }
        let dated = sorted.prefix(maxItems)
        // Files beyond the cap would otherwise be invisible AND immortal:
        // prune() only deletes what made it into `items`.
        let orphans = sorted.dropFirst(maxItems).map(\.0)

        let recordings = UserDefaults.captura.data(forKey: "recordings")
            .flatMap { try? JSONDecoder().decode([SavedRecording].self, from: $0) } ?? []
        Task.detached(priority: .utility) { [weak self] in
            for url in orphans {
                try? FileManager.default.removeItem(at: url)
            }
            var loaded: [HistoryItem] = []
            for (url, date) in dated {
                guard let thumbnail = Self.thumbnail(for: url) else { continue }
                loaded.append(HistoryItem(
                    id: url.lastPathComponent,
                    url: url,
                    date: date,
                    thumbnail: thumbnail
                ))
            }
            for recording in recordings where FileManager.default.fileExists(atPath: recording.path) {
                if let item = await Self.recordingItem(URL(fileURLWithPath: recording.path), date: recording.date) {
                    loaded.append(item)
                }
            }
            let result = loaded
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Captures taken while this was loading are already listed.
                let known = Set(items.map(\.id))
                items = (items + result.filter { !known.contains($0.id) }).sorted { $0.date > $1.date }
                prune()
                // A recording added meanwhile saved a list without these.
                if !recordings.isEmpty { saveRecordings() }
            }
        }
    }

    private func prune() {
        while items.count > maxItems {
            let removed = items.removeLast()
            guard !removed.isRecording else { continue }
            try? FileManager.default.removeItem(at: exportFile(for: removed))
            try? FileManager.default.removeItem(at: removed.url)
            try? FileManager.default.removeItem(at: documentURL(for: removed))
        }
    }

    /// Fast downscaled decode via ImageIO, never loads the full bitmap.
    nonisolated private static func thumbnail(for url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 320,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: - Window shots

    /// The see-through room around the picture of a window, kept with its
    /// file: a background replaces it.
    func shadowMargin(of item: HistoryItem) -> CGFloat {
        if let unsaved = unsaved[item.id] { return unsaved.shadowMargin }
        var value: Double = 0
        let read = getxattr(item.url.path, Self.marginKey, &value, MemoryLayout<Double>.size, 0, 0)
        return read == MemoryLayout<Double>.size ? CGFloat(value) : 0
    }

    nonisolated private static let marginKey = "dev.arthurmachado.Captura.shadowMargin"

    nonisolated private static func rememberShadowMargin(_ margin: CGFloat, of url: URL) {
        guard margin > 0 else { return }
        var value = Double(margin)
        setxattr(url.path, marginKey, &value, MemoryLayout<Double>.size, 0, 0)
    }
}
