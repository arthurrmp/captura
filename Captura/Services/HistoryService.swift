import AppKit
import AVFoundation
import Combine
import ImageIO
import SensitiveContentAnalysis
import UniformTypeIdentifiers

struct HistoryItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let date: Date
    var thumbnail: NSImage
    /// Flagged by SensitiveContentAnalysis (the iMessage "Sensitive Content
    /// Warning" model), thumbnails render blurred.
    var isSensitive = false
    /// Bumped when the thumbnail is re-rendered after edits, so views that diff
    /// on equality refresh even though id/url are unchanged.
    var revision = 0
    /// Length in seconds; set for screen recordings, nil for captures.
    var duration: TimeInterval?
    var isRecording: Bool { duration != nil }

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.isSensitive == rhs.isSensitive && lhs.revision == rhs.revision
    }
}

/// Keeps every capture on disk (Application Support/Captura/History) so
/// nothing is lost even when a capture was only copied to the clipboard.
@MainActor
final class HistoryService: ObservableObject {
    @Published private(set) var items: [HistoryItem] = []

    /// Mirrors the "Blur sensitive captures" preference; when off, new
    /// captures skip the sensitivity analysis entirely.
    var censorEnabled = true

    private let maxItems = 30
    private let directory: URL
    /// Ready-to-share versions (small, with the edits) for dragging out.
    private let exportDirectory: URL
    /// Captures whose file is still being written.
    private var unsaved: [String: NSImage] = [:]

    /// What dragging out of Recents produces. Changing it drops the cache.
    var exportOptions = ImageEncoder.Options() {
        didSet {
            // Remembered across launches: the cache is only stale when the
            // settings really changed.
            let key = "\(exportOptions.format.rawValue)-\(exportOptions.compact)-\(exportOptions.standardResolution)"
            guard UserDefaults.standard.string(forKey: "exportCacheOptions") != key else { return }
            UserDefaults.standard.set(key, forKey: "exportCacheOptions")
            try? FileManager.default.removeItem(at: exportDirectory)
        }
    }

    #if DEBUG
    func galleryItems(_ made: [HistoryItem]) { items = made }
    #endif

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = base.appendingPathComponent("Captura/History", isDirectory: true)
        exportDirectory = directory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    /// Saves a capture into history. The published list updates IMMEDIATELY
    /// (thumbnail comes from the in-memory image); the expensive PNG encode,
    /// disk write, and sensitivity analysis run in the background.
    @discardableResult
    func record(_ image: NSImage) -> HistoryItem? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        let name = "Capture-\(Self.timestamp()).png"
        let url = directory.appendingPathComponent(name)

        guard let thumbnail = Self.makeThumbnail(from: cgImage) else { return nil }
        let item = HistoryItem(id: name, url: url, date: Date(), thumbnail: thumbnail)
        items.insert(item, at: 0)
        unsaved[name] = image
        prune()

        let analyze = censorEnabled
        let pointSize = image.size
        Task.detached(priority: .utility) { [weak self] in
            // Full quality here: edits always start from the original.
            let saved = ImageEncoder.losslessPNG(for: cgImage, pointSize: pointSize)
                .map { (try? $0.write(to: url, options: .atomic)) != nil } ?? false
            await MainActor.run { [weak self] in
                self?.unsaved[name] = nil
                guard saved else {
                    self?.items.removeAll { $0.id == name }
                    HUD.show(icon: "externaldrive.badge.exclamationmark", "The capture could not be kept in Recents. Is the disk full?", duration: 4)
                    return
                }
            }
            guard saved else { return }
            if analyze, await Self.analyzeSensitivity(of: url) {
                await MainActor.run { [weak self] in
                    self?.markSensitive(id: name)
                }
            }
        }
        return item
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

    // MARK: - Sensitive content

    /// Runs Apple's on-device sensitivity model. Returns false when the user
    /// hasn't enabled Sensitive Content Warning (the analyzer is disabled) or
    /// the entitlement isn't honored, censoring is best-effort.
    nonisolated static func analyzeSensitivity(of url: URL) async -> Bool {
        let analyzer = SCSensitivityAnalyzer()
        guard analyzer.analysisPolicy != .disabled else { return false }
        do {
            let response = try await analyzer.analyzeImage(at: url)
            return response.isSensitive
        } catch {
            return false
        }
    }

    private func markSensitive(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isSensitive = true
        var flagged = Set(UserDefaults.standard.stringArray(forKey: "sensitiveCaptures") ?? [])
        flagged.insert(id)
        // Only remember flags for files that still exist.
        flagged.formIntersection(items.map(\.id))
        UserDefaults.standard.set(Array(flagged), forKey: "sensitiveCaptures")
    }

    func image(for item: HistoryItem) -> NSImage? {
        unsaved[item.id] ?? NSImage(contentsOf: item.url)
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
        guard let edited = AnnotationStore.render(original, documentURL: document) else { return nil }
        return writeExport(edited, to: url) ? url : nil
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
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: "recordings")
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

        let recordings = UserDefaults.standard.data(forKey: "recordings")
            .flatMap { try? JSONDecoder().decode([SavedRecording].self, from: $0) } ?? []
        let flagged = Set(UserDefaults.standard.stringArray(forKey: "sensitiveCaptures") ?? [])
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
                    thumbnail: thumbnail,
                    isSensitive: flagged.contains(url.lastPathComponent)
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

    nonisolated private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        return f
    }()

    nonisolated private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}
