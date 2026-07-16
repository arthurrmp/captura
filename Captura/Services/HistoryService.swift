import AppKit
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

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = base.appendingPathComponent("Captura/History", isDirectory: true)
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
        prune()

        let analyze = censorEnabled
        let pointSize = image.size
        Task.detached(priority: .utility) { [weak self] in
            let rep = NSBitmapImageRep(cgImage: cgImage)
            // Carry the point size so exported files open at their on-screen
            // size (144 DPI on retina) instead of pixel-doubled.
            rep.size = pointSize
            guard let data = rep.representation(using: .png, properties: [:]) else {
                await MainActor.run { [weak self] in self?.items.removeAll { $0.id == name } }
                return
            }
            do {
                try data.write(to: url)
            } catch {
                await MainActor.run { [weak self] in self?.items.removeAll { $0.id == name } }
                return
            }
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
            space: CGColorSpaceCreateDeviceRGB(),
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
        NSImage(contentsOf: item.url)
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
    }

    func delete(_ item: HistoryItem) {
        try? FileManager.default.removeItem(at: item.url)
        try? FileManager.default.removeItem(at: documentURL(for: item))
        items.removeAll { $0.id == item.id }
    }

    func clear() {
        for item in items {
            try? FileManager.default.removeItem(at: item.url)
            try? FileManager.default.removeItem(at: documentURL(for: item))
        }
        items.removeAll()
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
            let result = loaded
            await MainActor.run { [weak self] in
                self?.items = result
                self?.prune()
            }
        }
    }

    private func prune() {
        while items.count > maxItems {
            let removed = items.removeLast()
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

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        return f
    }()

    nonisolated private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}
