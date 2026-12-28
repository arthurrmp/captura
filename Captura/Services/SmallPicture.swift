import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The small picture of an item in the menu. A thing of its own: when it
/// comes, its tile is drawn again and not the whole menu.
final class SmallPicture: ObservableObject, @unchecked Sendable {
    /// Nil until the menu shows it: a month of pictures must not slow the start.
    @Published private(set) var image: NSImage?
    /// In front of the person right now.
    @MainActor var isShown = false
    /// It is being made from a picture in memory.
    @MainActor private(set) var isComing = false
    /// Goes up with every edit: what was on its way then shows the old picture.
    @MainActor private(set) var version = 0

    init(_ image: NSImage? = nil) { self.image = image }

    /// The picture is this one now. The old small one goes at once, because it
    /// may show what was just covered.
    @MainActor @discardableResult
    func make(from picture: CGImage) -> Task<CGImage?, Never> {
        version += 1
        image = nil
        isComing = true
        let made = Task.detached(priority: .userInitiated) { Self.tile(of: picture) }
        Task { [version] in
            let small = await made.value
            guard version == self.version else { return }
            isComing = false
            if let small { show(small, version) }
        }
        return made
    }

    @MainActor func show(_ small: CGImage, _ version: Int) {
        guard version == self.version, image == nil else { return }
        image = NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
    }

    /// It can be made again when somebody looks.
    @MainActor func forget() { if image != nil { image = nil } }

    // MARK: - Making it

    /// The size of a tile in the menu, in points.
    static let size = CGSize(width: 104, height: 66)

    /// The middle of the picture, as much as fills the tile, in the pixels of
    /// a Retina display. Never blown up.
    static func tile(of picture: CGImage) -> CGImage? {
        let width = CGFloat(picture.width), height = CGFloat(picture.height), scale = scale(width, height), factor = min(1, scale)
        let tile = CGSize(width: min(width, 2 * size.width / scale) * factor, height: min(height, 2 * size.height / scale) * factor)
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo)
        guard let context = CGContext(
            data: nil, width: max(1, Int(tile.width.rounded())), height: max(1, Int(tile.height.rounded())), bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: (isOpaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(picture, in: CGRect(
            x: (CGFloat(context.width) - width * factor) / 2, y: (CGFloat(context.height) - height * factor) / 2, width: width * factor, height: height * factor
        ))
        return context.makeImage()
    }

    /// From the pixels of the picture to those of the tile.
    private static func scale(_ width: CGFloat, _ height: CGFloat) -> CGFloat { max(2 * size.width / width, 2 * size.height / height) }

    /// Unpacks a file row by row, never all of it at once.
    static func tile(of file: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(file as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? CGFloat, let height = facts[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0,
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: (max(width, height) * min(1, scale(width, height))).rounded(.up),
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        return tile(of: small)
    }

    // MARK: - Two at a time

    @MainActor private static var working = 0
    @MainActor private static var waiting: [CheckedContinuation<Void, Never>] = []

    /// Unpacking a whole screenshot for a tile takes a tenth of a second. Two
    /// at a time, and first the one that somebody looks at now: what was only
    /// scrolled past is out of sight when its turn comes.
    @MainActor static func inTurn(_ work: () async -> Void) async {
        if working < 2 { working += 1 } else { await withCheckedContinuation { waiting.append($0) } }
        if !Task.isCancelled { await work() }
        if let next = waiting.popLast() { next.resume() } else { working -= 1 }
    }
}

/// An original in Recents that is open, and the small copy that it carries.
///
/// The small copy lives in the file itself, as one of its attributes, and is
/// written through the open file it was made from. So it can never belong to
/// another version of the picture, and it is gone when the file is. It is only
/// for a picture without edits, like the original itself, and it does not
/// leave the app: the file loses it on its way to the Trash.
final class OriginalFile: @unchecked Sendable {
    private static let key = "dev.arthurmachado.Captura.small"
    private let file: Int32

    init?(_ url: URL) {
        file = open(url.path, O_RDONLY)
        guard file >= 0 else { return nil }
    }

    deinit { close(file) }

    /// Which file this is, and when it was written. A copy or a changed file
    /// has another one.
    private var stamp: [Int64]? {
        var facts = stat()
        guard fstat(file, &facts) == 0 else { return nil }
        return [Int64(bitPattern: UInt64(facts.st_ino)), Int64(facts.st_size), Int64(facts.st_mtimespec.tv_sec), Int64(facts.st_mtimespec.tv_nsec)]
    }
    private static let stampSize = 4 * MemoryLayout<Int64>.size

    /// The small copy, when there is one of this version.
    var small: CGImage? {
        let size = fgetxattr(file, Self.key, nil, 0, 0, 0)
        guard size > Self.stampSize else { return nil }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ fgetxattr(file, Self.key, $0.baseAddress, size, 0, 0) }) == size,
              data.prefix(Self.stampSize).withUnsafeBytes({ Array($0.bindMemory(to: Int64.self)) }) == stamp,
              let source = CGImageSourceCreateWithData(data.dropFirst(Self.stampSize) as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func keep(_ small: CGImage) {
        let picture = NSMutableData()
        guard let stamp, let destination = CGImageDestinationCreateWithData(picture, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, small, nil)
        guard CGImageDestinationFinalize(destination) else { return }
        let data = stamp.withUnsafeBytes { Data($0) } + (picture as Data)
        _ = data.withUnsafeBytes { fsetxattr(file, Self.key, $0.baseAddress, data.count, 0, 0) }
    }

    func makeSmall() -> CGImage? {
        (try? FileHandle(fileDescriptor: file, closeOnDealloc: false).readToEnd()).flatMap(SmallPicture.tile(of:))
    }

    /// What was made from the original may show or say what is covered now.
    static func dropTraces(of url: URL) { for key in [key, wordsKey] { removexattr(url.path, key, 0) } }
    static func hasSmall(_ url: URL) -> Bool { getxattr(url.path, key, nil, 0, 0, 0) > 0 }

    // MARK: - Its words

    /// The number goes up when pictures are to be read again, in a better way.
    private static let wordsKey = "dev.arthurmachado.Captura.words1"

    /// What was read in this picture, with the edits of that moment. Nil when
    /// nobody has read this version: it could say what was covered since.
    func words(marks: Date?) -> String? {
        let size = fgetxattr(file, Self.wordsKey, nil, 0, 0, 0), start = Self.stampSize + MemoryLayout<Double>.size
        guard size >= start else { return nil }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ fgetxattr(file, Self.wordsKey, $0.baseAddress, size, 0, 0) }) == size,
              data.prefix(Self.stampSize).withUnsafeBytes({ Array($0.bindMemory(to: Int64.self)) }) == stamp,
              data.dropFirst(Self.stampSize).withUnsafeBytes({ $0.loadUnaligned(as: Double.self) }) == Self.number(marks) else { return nil }
        return String(decoding: data.dropFirst(start), as: UTF8.self)
    }

    func keep(words: String, marks: Date?) {
        guard let stamp else { return }
        let data = stamp.withUnsafeBytes { Data($0) } + withUnsafeBytes(of: Self.number(marks)) { Data($0) } + Data(words.utf8)
        _ = data.withUnsafeBytes { fsetxattr(file, Self.wordsKey, $0.baseAddress, data.count, 0, 0) }
    }

    private static func number(_ marks: Date?) -> Double { marks?.timeIntervalSinceReferenceDate ?? 0 }

    static func hasWords(_ url: URL) -> Bool { getxattr(url.path, wordsKey, nil, 0, 0, 0) > 0 }
}
