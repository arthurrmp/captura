import AppKit
import ImageIO
import UniformTypeIdentifiers
import zlib

/// The one place captures become bytes: history, auto-save, Save, Share and
/// the clipboard all go through here.
///
/// ScreenCaptureKit can hand back 16-bit Display P3 images (it does while HDR
/// content is on screen) and always includes an alpha channel, so encoding
/// its output as is made PNGs up to four times bigger than they had to be.
/// Everything is therefore normalized to 8-bit sRGB, without alpha when the
/// image is opaque, and "compact" PNGs are additionally reduced to a 256
/// color palette when, and only when, the result is visually the same.
enum ImageEncoder {

    struct Options: Equatable {
        var format: Preferences.ImageFormat = .png
        /// Palette PNGs, and a lighter JPEG/HEIC quality.
        var compact = true
        /// Export at one pixel per point instead of the display's density.
        var standardResolution = false
    }

    // MARK: - Normalizing

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// An 8-bit sRGB copy of `image`. Opaque images lose their alpha channel.
    /// Returns the original when it already is in that form.
    static func normalized(_ image: CGImage) -> CGImage {
        let hasAlpha = hasTransparency(image)
        let alphaIsRight = hasAlpha || [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if image.bitsPerComponent == 8, alphaIsRight, image.colorSpace?.name == CGColorSpace.sRGB {
            return image
        }
        return redraw(image, width: image.width, height: image.height, alpha: hasAlpha) ?? image
    }

    /// `alpha`: whether it is see-through somewhere, when that is known already.
    static func scaled(_ image: CGImage, width: Int, height: Int, alpha: Bool? = nil) -> CGImage {
        redraw(image, width: max(1, width), height: max(1, height), alpha: alpha ?? hasTransparency(image)) ?? image
    }

    /// A few pixels of a large picture. In the format of the picture itself: for
    /// another one macOS would copy all of it first.
    static func tiny(_ image: CGImage, width: Int, height: Int, quality: CGInterpolationQuality) -> CGImage {
        guard let context = CGContext(
            data: nil, width: max(1, width), height: max(1, height), bitsPerComponent: image.bitsPerComponent, bytesPerRow: 0,
            space: image.colorSpace ?? sRGB, bitmapInfo: image.bitmapInfo.rawValue
        ) else { return scaled(image, width: width, height: height, alpha: true) }
        context.interpolationQuality = quality
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage() ?? image
    }

    /// True when any pixel is see-through. Exact: a sampled check would miss
    /// the few transparent pixels of a rounded corner and turn them black.
    static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        // Read back as RGBA: drawing a 16-bit image into an alpha-only
        // context returns wrong values.
        var isSeeThrough = false
        let isRead = PixelRows.read(image) { _, pixels in
            // 254 is rounding, not transparency.
            isSeeThrough = pixels.contains { $0 >> 24 < 254 }
            return !isSeeThrough
        }
        return isSeeThrough || !isRead
    }

    private static func redraw(_ image: CGImage, width: Int, height: Int, alpha: Bool) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    // MARK: - Encoding

    /// `pointSize` is the on-screen size; it becomes the DPI, so a Retina
    /// capture opens at its real size instead of doubled.
    static func data(for source: CGImage, pointSize: CGSize, options: Options) -> Data? {
        var image = normalized(source)
        if options.standardResolution, CGFloat(image.width) > pointSize.width + 1, pointSize.width >= 1 {
            image = scaled(image, width: Int(pointSize.width.rounded()), height: Int(pointSize.height.rounded()))
        }
        let dpi = dpi(of: image, pointSize)
        var properties = density(dpi)

        switch options.format {
        case .png:
            guard options.compact, let small = PaletteReducer.png(from: image, dpi: dpi) else {
                return write(image, as: .png, properties: properties)
            }
            // Tiny flat images can be smaller as plain PNGs; keep the winner.
            if image.width * image.height < 200_000,
               let plain = write(image, as: .png, properties: properties), plain.count <= small.count {
                return plain
            }
            return small
        case .jpg:
            properties[kCGImageDestinationLossyCompressionQuality] = options.compact ? 0.8 : 0.92
            return write(flattened(image), as: .jpeg, properties: properties)
        case .heic:
            properties[kCGImageDestinationLossyCompressionQuality] = options.compact ? 0.75 : 0.9
            return write(image, as: .heic, properties: properties)
        }
    }

    /// Full quality PNG for the history folder, where edits start from.
    ///
    /// Always the same row filter: trying all of them on every row takes most
    /// of the time, and the file is hardly smaller for it. Until it is written
    /// the picture can be lost.
    static func losslessPNG(for source: CGImage, pointSize: CGSize) -> Data? {
        let image = normalized(source)
        var properties = density(dpi(of: image, pointSize))
        properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_SUB]
        return write(image, as: .png, properties: properties)
    }

    private static func dpi(of image: CGImage, _ pointSize: CGSize) -> CGFloat {
        pointSize.width > 0 ? 72 * CGFloat(image.width) / pointSize.width : 72
    }

    private static func density(_ dpi: CGFloat) -> [CFString: Any] { [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] }

    private static func write(_ image: CGImage, as type: UTType, properties: [CFString: Any]) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// JPEG has no alpha: see-through areas become white, not black.
    private static func flattened(_ image: CGImage) -> CGImage {
        guard hasTransparency(image), let context = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage() ?? image
    }
}

/// A picture as a file, made once in the background for everybody who wants
/// that file: the clipboard, the person's folder and a drag. The pixels are
/// let go as soon as it is ready.
final class EncodedPicture: @unchecked Sendable {
    let options: ImageEncoder.Options
    private let ready = DispatchGroup()
    private var data: Data?

    init(_ picture: CGImage, pointSize: CGSize, options: ImageEncoder.Options) {
        self.options = options
        DispatchQueue.global(qos: .userInitiated).async(group: ready) { [self] in
            data = ImageEncoder.data(for: picture, pointSize: pointSize, options: options)
        }
    }

    func wait() -> Data? {
        ready.wait()
        return data
    }

    /// For who must not stand still meanwhile.
    var file: Data? {
        get async {
            await withCheckedContinuation { done in ready.notify(queue: .global(qos: .userInitiated)) { done.resume() } }
            return data
        }
    }
}

// MARK: - Reading in pieces

/// A picture, a few rows at a time. The whole screen is more than 30 MB, and
/// nothing here has to see it in one piece.
private enum PixelRows {
    /// Whole blocks of `PaletteReducer`.
    static let atOnce = 64

    /// Hands `work` one piece after the other, from the top: RGBA with 8 bits,
    /// premultiplied, sRGB, red in the lowest byte. `work` says whether it
    /// wants more. False when the picture could not be read.
    static func read(_ image: CGImage, _ work: (_ rows: Range<Int>, _ pixels: UnsafeBufferPointer<UInt32>) -> Bool) -> Bool {
        let width = image.width, height = image.height, atOnce = min(atOnce, height)
        // Most pictures have no alpha: then this is a plain copy, and setting
        // the fourth byte here is much quicker than having it converted.
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        guard let context = CGContext(
            data: nil, width: width, height: atOnce,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
            bitmapInfo: (isOpaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        ), let data = context.data else { return false }
        let pixels = data.bindMemory(to: UInt32.self, capacity: width * atOnce)
        // Every piece takes the place of the one before.
        context.setBlendMode(.copy)
        for top in stride(from: 0, to: height, by: atOnce) {
            context.draw(image, in: CGRect(x: 0, y: atOnce - height + top, width: width, height: height))
            let rows = top..<min(top + atOnce, height)
            if isOpaque { for i in 0..<rows.count * width { pixels[i] |= 0xFF00_0000 } }
            guard work(rows, UnsafeBufferPointer(start: pixels, count: rows.count * width)) else { break }
        }
        return true
    }
}

/// Large and only for a moment, filled with zeros. It comes straight from
/// macOS and goes straight back: `malloc` would keep it for the next time.
private final class Scratch<Element> {
    let items: UnsafeMutableBufferPointer<Element>
    private let bytes: Int

    init?(_ count: Int) {
        bytes = count * MemoryLayout<Element>.stride
        guard let start = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), start != MAP_FAILED else { return nil }
        items = UnsafeMutableBufferPointer(start: start.bindMemory(to: Element.self, capacity: count), count: count)
    }

    deinit { munmap(items.baseAddress, bytes) }
}

// MARK: - Palette reduction

/// Writes a 256 color PNG, or declines when the difference would show.
///
/// Screens are mostly flat interface colors, which a palette reproduces
/// almost exactly at about a third of the size. Photos are where it fails, so
/// the result is measured, overall and in its worst blocks, and thrown away
/// unless it looks the same. Transparency (window shadows, rounded corners)
/// is part of the palette. ImageIO cannot write that kind of PNG, hence the
/// small writer at the end.
///
/// The picture is read three times in small pieces, which is quicker than
/// having it in memory once more.
enum PaletteReducer {
    /// Mean squared error per channel allowed over the whole image (about 40 dB).
    static let maxMeanError = 7.0
    /// The same for the worst 1% of 16 px blocks: catches one bad photo
    /// thumbnail in an otherwise clean window.
    static let maxBlockError = 45.0
    /// Blocks above this get dithered, so soft gradients don't turn into bands.
    private static let ditherAbove: Int32 = 1 * 16 * 16 * 3
    private static let side = 16

    struct Entry {
        var color: SIMD4<Float>   // premultiplied RGBA
        var count: Float
        var key: Int
    }

    static func png(from image: CGImage, dpi: CGFloat) -> Data? {
        guard image.width > 0, image.height > 0, let entries = histogram(image) else { return nil }
        let palette = palette(for: entries, colors: 256)
        guard !palette.isEmpty, let map = ColorMap(palette, entries), let errors = errors(image, map) else { return nil }
        return write(image, map, errors, dpi: dpi)
    }

    // MARK: Colors

    fileprivate static let binCount = (1 << 18) + (1 << 18)

    /// Opaque colors are grouped at 6 bits per channel; see-through ones at
    /// 6 bits of alpha and 4 per channel.
    @inline(__always)
    fileprivate static func bin(_ r: UInt32, _ g: UInt32, _ b: UInt32, _ a: UInt32) -> Int {
        a == 255
            ? Int((r >> 2) << 12 | (g >> 2) << 6 | (b >> 2))
            : (1 << 18) | Int((a >> 2) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4))
    }

    @inline(__always)
    fileprivate static func bin(_ pixel: UInt32) -> Int { bin(pixel & 255, pixel >> 8 & 255, pixel >> 16 & 255, pixel >> 24) }

    @inline(__always)
    fileprivate static func channels(_ pixel: UInt32) -> SIMD4<UInt32> { SIMD4(pixel & 255, pixel >> 8 & 255, pixel >> 16 & 255, pixel >> 24) }

    /// Whether the next `side` pixels all have this color. Most of a screen
    /// is like that.
    @inline(__always)
    private static func isFlat(_ pixels: UnsafePointer<UInt32>, _ color: UInt32) -> Bool {
        var difference: UInt32 = 0
        for i in 0..<side { difference |= pixels[i] ^ color }
        return difference == 0
    }

    private static func histogram(_ image: CGImage) -> [Entry]? {
        guard let sums = Scratch<SIMD4<UInt32>>(binCount), let counts = Scratch<UInt32>(binCount) else { return nil }
        let isRead = PixelRows.read(image) { _, pixels in
            let p = pixels.baseAddress!, end = pixels.count
            var last = p[0], run: UInt32 = 0, i = 0
            func add() {
                let key = bin(last)
                sums.items[key] &+= channels(last) &* run
                counts.items[key] &+= run
            }
            while i < end {
                if i + side <= end, isFlat(p + i, last) {
                    run &+= UInt32(side)
                    i += side
                    continue
                }
                for _ in 0..<min(side, end - i) {
                    if p[i] != last {
                        add()
                        (last, run) = (p[i], 0)
                    }
                    run &+= 1
                    i += 1
                }
            }
            add()
            return true
        }
        guard isRead else { return nil }
        return (0..<binCount).compactMap { key in
            let count = counts.items[key]
            guard count > 0 else { return nil }
            let n = Float(count), sum = sums.items[key]
            return Entry(color: SIMD4(Float(sum.x), Float(sum.y), Float(sum.z), Float(sum.w)) / n, count: n, key: key)
        }
    }

    static func palette(for entries: [Entry], colors: Int) -> [SIMD4<Float>] {
        refine(medianCut(entries, colors: colors), with: entries)
    }

    private static func medianCut(_ source: [Entry], colors: Int) -> [SIMD4<Float>] {
        var entries = source
        struct Box { var range: Range<Int>; var axis: Int; var spread: Float }

        func measure(_ range: Range<Int>) -> Box {
            var sum = SIMD4<Float>.zero, square = SIMD4<Float>.zero, weight: Float = 0
            for i in range {
                // Square root: a big flat background must not eat the palette.
                let w = entries[i].count.squareRoot(), c = entries[i].color
                sum += c * w; square += c * c * w; weight += w
            }
            let mean = sum / weight
            let variance = square - mean * mean * weight
            let axis = (0..<4).max { variance[$0] < variance[$1] } ?? 0
            return Box(range: range, axis: axis, spread: range.count > 1 ? variance[axis] : -1)
        }

        guard !entries.isEmpty else { return [] }
        var boxes = [measure(0..<entries.count)]
        while boxes.count < colors,
              let index = boxes.indices.max(by: { boxes[$0].spread < boxes[$1].spread }),
              boxes[index].spread > 0 {
            let box = boxes[index]
            let axis = box.axis
            entries[box.range].sort { $0.color[axis] < $1.color[axis] }
            let total = box.range.reduce(Float(0)) { $0 + entries[$1].count.squareRoot() }
            var running: Float = 0
            var cut = box.range.lowerBound + 1
            for i in box.range.dropLast() {
                running += entries[i].count.squareRoot()
                cut = i + 1
                if running >= total / 2 { break }
            }
            boxes[index] = measure(box.range.lowerBound..<cut)
            boxes.append(measure(cut..<box.range.upperBound))
        }
        return boxes.map { box in
            var sum = SIMD4<Float>.zero, weight: Float = 0
            for i in box.range { sum += entries[i].color * entries[i].count; weight += entries[i].count }
            return sum / weight
        }
    }

    /// A few k-means passes: moves each color to the middle of what uses it.
    private static func refine(_ start: [SIMD4<Float>], with entries: [Entry]) -> [SIMD4<Float>] {
        var palette = start
        for _ in 0..<(entries.count > 40_000 ? 1 : 3) {
            var sums = [SIMD4<Float>](repeating: .zero, count: palette.count)
            var weights = [Float](repeating: 0, count: palette.count)
            let nearest = NearestColor(palette)
            for entry in entries {
                let i = nearest.index(of: entry.color)
                sums[i] += entry.color * entry.count
                weights[i] += entry.count
            }
            for i in palette.indices where weights[i] > 0 { palette[i] = sums[i] / weights[i] }
        }
        // Whole numbers, so the error is measured against what gets written.
        return palette.map { $0.rounded(.toNearestOrAwayFromZero) }
    }

    static func nearest(_ color: SIMD4<Float>, in palette: [SIMD4<Float>]) -> Int {
        palette.withUnsafeBufferPointer { p in
            var best = 0
            var bestDistance = Float.greatestFiniteMagnitude
            for i in 0..<p.count {
                let d = p[i] - color
                let distance = (d * d).sum()
                if distance < bestDistance { bestDistance = distance; best = i }
            }
            return best
        }
    }

    // MARK: Mapping

    /// How far every block is from the picture. Nil when it would show.
    private static func errors(_ image: CGImage, _ map: ColorMap) -> [Int32]? {
        let width = image.width, height = image.height
        let columns = (width + side - 1) / side, rows = (height + side - 1) / side
        var errors = [Int32](repeating: 0, count: columns * rows)
        let isRead = PixelRows.read(image) { piece, pixels in
            var last = pixels[0], distance = map.distance(last)
            for y in piece {
                let row = pixels.baseAddress! + (y - piece.lowerBound) * width, blockRow = (y / side) * columns
                for column in 0..<columns {
                    let start = column * side, end = min(start + side, width)
                    if end - start == side, isFlat(row + start, last) {
                        errors[blockRow + column] &+= distance &* Int32(side)
                        continue
                    }
                    var sum: Int32 = 0
                    for x in start..<end {
                        if row[x] != last { (last, distance) = (row[x], map.distance(row[x])) }
                        sum &+= distance
                    }
                    errors[blockRow + column] &+= sum
                }
            }
            return true
        }
        guard isRead else { return nil }
        let mean = errors.reduce(0.0) { $0 + Double($1) } / Double(width * height * 3)
        let worst = Double(errors.sorted()[Int(Double(errors.count - 1) * 0.99)]) / Double(side * side * 3)
        return mean <= maxMeanError && worst <= maxBlockError ? errors : nil
    }

    private static func write(_ image: CGImage, _ map: ColorMap, _ errors: [Int32], dpi: CGFloat) -> Data? {
        let width = image.width, columns = (width + side - 1) / side
        guard let file = PalettePNG(width: width, height: image.height, palette: map.palette, dpi: dpi) else { return nil }
        // Every row starts with its filter: none, the right choice for palettes.
        var rows = [UInt8](repeating: 0, count: (width + 1) * PixelRows.atOnce)
        // What the dithering carries over to this row and to the next one.
        var current = [SIMD4<Int32>](repeating: .zero, count: width + 2), next = current
        var isPacked = true
        let isRead = PixelRows.read(image) { piece, pixels in
            rows.withUnsafeMutableBufferPointer { out in
                var last = pixels[0], entry = file.position[map.index(last)]
                for y in piece {
                    let source = pixels.baseAddress! + (y - piece.lowerBound) * width
                    let row = out.baseAddress! + (y - piece.lowerBound) * (width + 1) + 1
                    let blocks = (y / side) * columns..<(y / side + 1) * columns
                    for column in 0..<columns {
                        let start = column * side, end = min(start + side, width)
                        if end - start == side, isFlat(source + start, last) {
                            (row + start).update(repeating: entry, count: side)
                            continue
                        }
                        for x in start..<end {
                            if source[x] != last { (last, entry) = (source[x], file.position[map.index(source[x])]) }
                            row[x] = entry
                        }
                    }
                    // Diffuses the error inside blocks that need it. Clean blocks
                    // stay untouched, which keeps text crisp and the file small.
                    for column in 0..<columns where errors[blocks.lowerBound + column] > ditherAbove {
                        for x in column * side..<min((column + 1) * side, width) where source[x] >> 24 == 255 {
                            let pixel = SIMD4<Int32>(truncatingIfNeeded: channels(source[x]))
                            let carried = current[x + 1] / 16
                            var wanted = (pixel &+ carried).clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 255))
                            wanted.w = 255
                            let index = map.indexMakingOne(for: wanted)
                            row[x] = file.position[index]
                            // Three quarters of the error: full strength is grainy.
                            let left = (wanted &- map.colors[index]) &* 3 / 4
                            current[x + 2] = current[x + 2] &+ left &* 7
                            next[x] = next[x] &+ left &* 3
                            next[x + 1] = next[x + 1] &+ left &* 5
                            next[x + 2] = next[x + 2] &+ left
                        }
                    }
                    swap(&current, &next)
                    for x in next.indices { next[x] = .zero }
                }
                isPacked = file.add(UnsafeBufferPointer(rebasing: out[0..<piece.count * (width + 1)]), isLast: piece.upperBound == image.height)
            }
            return isPacked
        }
        return isRead && isPacked ? file.finished() : nil
    }
}

/// Finds the closest color, eight at a time. The same answer as
/// `PaletteReducer.nearest`: of two that are equally close, the first.
private struct NearestColor {
    private typealias Eight = SIMD8<Float>
    private var channels: [(Eight, Eight, Eight, Eight)]

    init(_ palette: [SIMD4<Float>]) {
        // Nothing is ever close to what fills up the last eight.
        let far = Eight(repeating: .infinity)
        channels = Array(repeating: (far, far, far, far), count: (palette.count + 7) / 8)
        for (i, color) in palette.enumerated() {
            channels[i / 8].0[i % 8] = color.x
            channels[i / 8].1[i % 8] = color.y
            channels[i / 8].2[i % 8] = color.z
            channels[i / 8].3[i % 8] = color.w
        }
    }

    func index(of color: SIMD4<Float>) -> Int {
        var distances = Eight(repeating: .greatestFiniteMagnitude), indexes = SIMD8<Int32>(repeating: 0)
        var here = SIMD8<Int32>(0, 1, 2, 3, 4, 5, 6, 7)
        channels.withUnsafeBufferPointer { channels in
            for i in 0..<channels.count {
                let r = channels[i].0 - color.x, g = channels[i].1 - color.y, b = channels[i].2 - color.z, a = channels[i].3 - color.w
                let distance = r * r + g * g + b * b + a * a
                let isCloser = distance .< distances
                distances.replace(with: distance, where: isCloser)
                indexes.replace(with: here, where: isCloser)
                here &+= 8
            }
        }
        var best = 0
        for i in 1..<8 where distances[i] < distances[best] || (distances[i] == distances[best] && indexes[i] < indexes[best]) { best = i }
        return Int(indexes[best])
    }
}

/// Which color of the palette stands for which color of the picture.
private final class ColorMap {
    let palette: [SIMD4<Float>]
    let colors: [SIMD4<Int32>]
    private let nearest: NearestColor
    /// One more than the index; 0 is a color nobody asked for yet.
    private let known: Scratch<UInt16>

    init?(_ palette: [SIMD4<Float>], _ entries: [PaletteReducer.Entry]) {
        guard let known = Scratch<UInt16>(PaletteReducer.binCount) else { return nil }
        (self.palette, self.known, nearest) = (palette, known, NearestColor(palette))
        colors = palette.map { SIMD4<Int32>(Int32($0.x), Int32($0.y), Int32($0.z), Int32($0.w)) }
        for entry in entries { known.items[entry.key] = UInt16(nearest.index(of: entry.color) + 1) }
    }

    /// For a color of the picture.
    @inline(__always)
    func index(_ pixel: UInt32) -> Int { Int(known.items[PaletteReducer.bin(pixel)]) - 1 }

    /// For a color that dithering made up.
    @inline(__always)
    func indexMakingOne(for color: SIMD4<Int32>) -> Int {
        let key = PaletteReducer.bin(UInt32(color.x), UInt32(color.y), UInt32(color.z), 255)
        if known.items[key] == 0 {
            known.items[key] = UInt16(nearest.index(of: SIMD4(Float(color.x), Float(color.y), Float(color.z), 255)) + 1)
        }
        return Int(known.items[key]) - 1
    }

    @inline(__always)
    func distance(_ pixel: UInt32) -> Int32 {
        let d = colors[index(pixel)] &- SIMD4<Int32>(truncatingIfNeeded: PaletteReducer.channels(pixel))
        return (d &* d).wrappedSum()
    }
}

// MARK: - Palette PNG writer

/// Just enough PNG for one job: 8-bit palette images with transparency. Takes
/// the rows as they come and packs them right away.
private final class PalettePNG {
    /// Where each color of the palette is in the file.
    let position: [UInt8]
    private var file = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    private var packed = Data()
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var room = [UInt8](repeating: 0, count: 1 << 16)

    /// `palette` is premultiplied RGBA, 0...255.
    init?(width: Int, height: Int, palette: [SIMD4<Float>], dpi: CGFloat) {
        // See-through entries first, so the transparency table stays short.
        let order = palette.indices.sorted { palette[$0].w < palette[$1].w }
        var position = [UInt8](repeating: 0, count: 256)
        for (new, old) in order.enumerated() { position[old] = UInt8(new) }
        self.position = position

        var colors = Data(), alphas = Data()
        for index in order {
            let c = palette[index]
            let a = max(c.w, 1)
            for channel in [c.x, c.y, c.z] {
                colors.append(UInt8(min(255, max(0, (channel * 255 / a).rounded()))))
            }
            if c.w < 255 { alphas.append(UInt8(max(0, c.w))) }
        }
        stream.initialize(to: z_stream())
        guard deflateInit_(stream, 7, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }

        append("IHDR", Self.bigEndian(UInt32(width)) + Self.bigEndian(UInt32(height)) + Data([8, 3, 0, 0, 0]))
        append("sRGB", Data([0]))
        let perMeter = Self.bigEndian(UInt32((dpi / 0.0254).rounded()))
        append("pHYs", perMeter + perMeter + Data([1]))
        append("PLTE", colors)
        if !alphas.isEmpty { append("tRNS", alphas) }
    }

    deinit {
        deflateEnd(stream)
        stream.deallocate()
    }

    /// Whole rows, each with its filter in front.
    func add(_ rows: UnsafeBufferPointer<UInt8>, isLast: Bool) -> Bool {
        stream.pointee.next_in = UnsafeMutablePointer(mutating: rows.baseAddress)
        stream.pointee.avail_in = uInt(rows.count)
        return room.withUnsafeMutableBufferPointer { room in
            repeat {
                stream.pointee.next_out = room.baseAddress
                stream.pointee.avail_out = uInt(room.count)
                guard deflate(stream, isLast ? Z_FINISH : Z_NO_FLUSH) != Z_STREAM_ERROR else { return false }
                packed.append(room.baseAddress!, count: room.count - Int(stream.pointee.avail_out))
            } while stream.pointee.avail_out == 0
            return true
        }
    }

    func finished() -> Data {
        append("IDAT", packed)
        append("IEND", Data())
        return file
    }

    private func append(_ name: String, _ body: Data) {
        file.append(Self.bigEndian(UInt32(body.count)))
        let start = file.count
        file.append(Data(name.utf8))
        file.append(body)
        let sum = file.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress! + start, uInt(file.count - start)) }
        file.append(Self.bigEndian(UInt32(sum)))
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
