import AppKit
import IOSurface

/// What a square piece of the canvas shows of one thing.
enum Look: Hashable {
    case nothing
    /// All of the piece in one color: that needs no pixels.
    case plain(CGColor)
    /// Changes whenever something else would be painted into the piece.
    case painted(Int)
}

/// One thing on the canvas, for `TileSheet`.
struct Ink {
    /// Nothing is painted outside of it.
    let area: CGRect
    /// In a piece of the canvas, with a little room for soft shadows.
    let look: (CGRect) -> Look
    /// Pictures of macOS are only drawn on the main thread.
    var hasSymbols = false
    let draw: (CGContext) -> Void

    init(area: CGRect, look: @escaping (CGRect) -> Look, draw: @escaping (CGContext) -> Void) {
        self.area = area
        self.look = look
        self.draw = draw
    }

    /// Something small that is always painted as a whole.
    init(_ area: CGRect, _ look: Int, hasSymbols: Bool = false, draw: @escaping (CGContext) -> Void) {
        self.init(area: area, look: { _ in .painted(look) }, draw: draw)
        self.hasSymbols = hasSymbols
    }
}

/// Shows a part of the canvas in small squares. macOS keeps several copies of
/// everything a view draws, as large as the whole view. Here only the squares
/// exist that can be seen and have something on them, and only those are painted
/// again that look different now.
///
/// They are all ready when `show` returns, and appear together: there is never a
/// moment in which a square is missing.
@MainActor
final class TileSheet {
    /// In points of the canvas, with the origin of the picture as its own.
    let layer = CALayer()
    /// Pixels per point.
    private(set) var scale: CGFloat = 0

    /// Pixels of a square. Smaller ones would cost more time than they save.
    private let side = 256
    private(set) var space = ImageEncoder.sRGB
    private var tiles: [Place: Tile] = [:]
    private struct Place: Hashable { var x: Int, y: Int }
    private final class Tile {
        let layer = CALayer()
        var look = 0
        var surface: IOSurface?
    }
    /// The soft shadow of a mark goes this far, in pixels.
    private static let shadow: CGFloat = 8

    init() { layer.anchorPoint = .zero }

    /// Paints what is new or different in `area`, and lets go of the rest.
    func show(_ inks: [Ink], in area: CGRect, scale: CGFloat, space: CGColorSpace, appearance: NSAppearance) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if scale != self.scale || space != self.space {
            let isOther = space != self.space
            self.scale = scale
            self.space = space
            layer.setAffineTransform(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            for tile in tiles.values {
                tile.look = 0
                // Each surface says which colors it is in.
                if isOther { tile.surface = nil }
            }
            if isOther { spare = [] }
        }
        var left = tiles, changed: [(place: Place, look: Int, inks: [Ink])] = []
        if !area.isEmpty, scale > 0 {
            let size = CGFloat(side) / scale, room = Self.shadow / scale
            for y in Int((area.minY / size).rounded(.down))..<Int((area.maxY / size).rounded(.up)) {
                for x in Int((area.minX / size).rounded(.down))..<Int((area.maxX / size).rounded(.up)) {
                    let rect = CGRect(x: CGFloat(x) * size, y: CGFloat(y) * size, width: size, height: size).insetBy(dx: -room, dy: -room)
                    var here: [Ink] = [], looks = Hasher(), plain: CGColor?
                    for ink in inks where ink.area.intersects(rect) {
                        let look = ink.look(rect)
                        if look == .nothing { continue }
                        if case .plain(let color) = look { plain = color }
                        looks.combine(look)
                        here.append(ink)
                    }
                    guard !here.isEmpty else { continue }
                    let place = Place(x: x, y: y), look = looks.finalize()
                    left[place] = nil
                    guard tiles[place]?.look != look else { continue }
                    if here.count == 1, let plain {
                        show(nil, plain, look, at: place)
                    } else {
                        changed.append((place, look, here))
                    }
                }
            }
        }
        for (place, tile) in left {
            tile.layer.removeFromSuperlayer()
            keep(tile.surface)
            tiles[place] = nil
        }
        paint(changed, appearance)
        if !left.isEmpty || !changed.isEmpty { tidyUpLater(changed.count) }
    }

    private func show(_ surface: IOSurface?, _ color: CGColor?, _ look: Int, at place: Place) {
        let tile = tiles[place] ?? {
            let tile = Tile()
            tile.layer.anchorPoint = .zero
            tile.layer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            tile.layer.position = CGPoint(x: place.x * side, y: place.y * side)
            // Soft edges would let the ground shine through between two squares.
            tile.layer.edgeAntialiasingMask = []
            layer.addSublayer(tile.layer)
            tiles[place] = tile
            return tile
        }()
        keep(tile.surface)
        tile.look = look
        tile.surface = surface
        tile.layer.contents = surface
        tile.layer.backgroundColor = color
    }

    /// Several at a time, on all processors. The marks do not change meanwhile:
    /// this waits for the last square.
    private func paint(_ changed: [(place: Place, look: Int, inks: [Ink])], _ appearance: NSAppearance) {
        guard !changed.isEmpty else { return }
        var free = takeSpare(changed.count)
        let scale = scale, space = space, side = side
        let painted = UnsafeMutableBufferPointer<IOSurface?>.allocate(capacity: changed.count)
        painted.initialize(repeating: nil)
        defer { painted.deinitialize(); painted.deallocate() }
        for index in changed.indices { painted[index] = free.popLast() }
        func work(_ index: Int) {
            let old = painted[index]
            guard let surface = old ?? Self.surface(side, space) else { return }
            surface.lock(options: [], seed: nil)
            defer { surface.unlock(options: [], seed: nil) }
            guard let context = CGContext(
                data: surface.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return }
            if old != nil { context.clear(CGRect(x: 0, y: 0, width: side, height: side)) }
            context.interpolationQuality = .high
            context.translateBy(x: CGFloat(-changed[index].place.x * side), y: CGFloat(-changed[index].place.y * side))
            context.scaleBy(x: scale, y: scale)
            let before = NSGraphicsContext.current
            appearance.performAsCurrentDrawingAppearance {
                for ink in changed[index].inks {
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    context.saveGState()
                    ink.draw(context)
                    context.restoreGState()
                }
            }
            NSGraphicsContext.current = before
            painted[index] = surface
        }
        let own = changed.indices.filter { changed[$0].inks.contains(where: \.hasSymbols) }, others = changed.indices.filter { !own.contains($0) }
        DispatchQueue.concurrentPerform(iterations: others.count) { index in autoreleasepool { work(others[index]) } }
        for index in own { autoreleasepool { work(index) } }
        // One that could not be made is tried again the next time.
        for (index, change) in changed.enumerated() { show(painted[index], nil, painted[index] == nil ? 0 : change.look, at: change.place) }
    }

    // MARK: - Memory

    /// Squares that were just taken away. The next picture needs as many.
    private var spare: [IOSurface] = []
    private var tidying: DispatchWorkItem?

    private static func surface(_ side: Int, _ space: CGColorSpace) -> IOSurface? {
        let surface = IOSurface(properties: [.width: side, .height: side, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA, .name: "Captura canvas"])
        if let list = space.copyPropertyList() { surface?.setAttachment(list, forKey: kIOSurfaceColorSpace as String) }
        return surface
    }

    private func keep(_ surface: IOSurface?) {
        guard let surface else { return }
        spare.append(surface)
    }

    /// Not those that macOS still shows.
    private func takeSpare(_ count: Int) -> [IOSurface] {
        var taken: [IOSurface] = []
        spare.removeAll { surface in
            guard taken.count < count, !surface.isInUse else { return false }
            taken.append(surface)
            return true
        }
        return taken
    }

    /// While something moves the same squares go round: macOS lets go of one
    /// about three pictures later. After that they go.
    private func tidyUpLater(_ count: Int) {
        tidying?.cancel()
        spare = spare.suffix(count * 3)
        let work = DispatchWorkItem { [weak self] in self?.spare = [] }
        tidying = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The canvas left its window.
    func clear() {
        tidying?.cancel()
        for tile in tiles.values { tile.layer.removeFromSuperlayer() }
        tiles = [:]
        spare = []
    }

    #if DEBUG
    /// The squares as they are shown, side by side.
    func testPicture(_ area: CGRect, scale: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: Int((area.width * scale).rounded()), height: Int((area.height * scale).rounded()), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -area.minX, y: -area.minY)
        let size = CGFloat(side) / self.scale
        for (place, tile) in tiles {
            let rect = CGRect(x: CGFloat(place.x) * size, y: CGFloat(place.y) * size, width: size, height: size)
            if let color = tile.layer.backgroundColor {
                context.setFillColor(color)
                context.fill(rect)
            }
            guard let surface = tile.surface, let image = CGContext(
                data: surface.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )?.makeImage() else { continue }
            context.draw(image, in: rect)
        }
        return context.makeImage()
    }
    var testCount: Int { tiles.count }
    #endif
}
