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

    /// True when any pixel is see-through. Exact: a sampled check would miss
    /// the few transparent pixels of a rounded corner and turn them black.
    static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        // Read back as RGBA: drawing a 16-bit image into an alpha-only
        // context returns wrong values.
        let width = image.width, height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return true }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return true }
        // 254 is rounding, not transparency.
        for i in stride(from: 3, to: width * height * 4, by: 4) where bytes[i] < 254 { return true }
        return false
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
        let dpi = pointSize.width > 0 ? 72 * CGFloat(image.width) / pointSize.width : 72
        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]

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
    static func losslessPNG(for source: CGImage, pointSize: CGSize) -> Data? {
        data(for: source, pointSize: pointSize, options: Options(format: .png, compact: false))
    }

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

// MARK: - Palette reduction

/// Writes a 256 color PNG, or declines when the difference would show.
///
/// Screens are mostly flat interface colors, which a palette reproduces
/// almost exactly at about a third of the size. Photos are where it fails, so
/// the result is measured, overall and in its worst blocks, and thrown away
/// unless it looks the same. Transparency (window shadows, rounded corners)
/// is part of the palette. ImageIO cannot write that kind of PNG, hence the
/// small writer at the end.
enum PaletteReducer {
    /// Mean squared error per channel allowed over the whole image (about 40 dB).
    static let maxMeanError = 7.0
    /// The same for the worst 1% of 16 px blocks: catches one bad photo
    /// thumbnail in an otherwise clean window.
    static let maxBlockError = 45.0
    /// Blocks above this get dithered, so soft gradients don't turn into bands.
    private static let ditherAbove: Int32 = 1 * 16 * 16 * 3

    struct Entry {
        var color: SIMD4<Float>   // premultiplied RGBA
        var count: Float
        var key: Int
    }

    struct Measurement { var mean: Double; var worst: Double }

    static func png(from image: CGImage, dpi: CGFloat) -> Data? {
        guard let (data, error) = encode(image, dpi: dpi),
              error.mean <= maxMeanError, error.worst <= maxBlockError else { return nil }
        return data
    }

    /// The reduced image plus how far it is from the original.
    static func encode(_ image: CGImage, dpi: CGFloat) -> (Data, Measurement)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * 4 * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let entries = histogram(pixels)
        let palette = palette(for: entries, colors: 256)
        guard !palette.isEmpty else { return nil }
        var lookup = [Int16](repeating: -1, count: binCount)
        for entry in entries { lookup[entry.key] = Int16(nearest(entry.color, in: palette)) }

        let (indexes, error) = map(pixels, width: width, height: height, palette: palette, lookup: &lookup)
        guard let data = PalettePNG.write(indexes: indexes, width: width, height: height, palette: palette, dpi: dpi) else { return nil }
        return (data, error)
    }

    // MARK: Colors

    private static let binCount = (1 << 18) + (1 << 18)

    /// Opaque colors are grouped at 6 bits per channel; see-through ones at
    /// 6 bits of alpha and 4 per channel.
    @inline(__always)
    private static func bin(_ r: Int32, _ g: Int32, _ b: Int32, _ a: Int32) -> Int {
        a == 255
            ? Int((r >> 2) << 12 | (g >> 2) << 6 | (b >> 2))
            : (1 << 18) | Int((a >> 2) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4))
    }

    private static func histogram(_ pixels: [UInt8]) -> [Entry] {
        var sums = [SIMD4<UInt32>](repeating: .zero, count: binCount)
        var counts = [UInt32](repeating: 0, count: binCount)
        pixels.withUnsafeBufferPointer { p in
            sums.withUnsafeMutableBufferPointer { s in
                counts.withUnsafeMutableBufferPointer { n in
                    var i = 0
                    while i < p.count {
                        let key = bin(Int32(p[i]), Int32(p[i + 1]), Int32(p[i + 2]), Int32(p[i + 3]))
                        s[key] &+= SIMD4(UInt32(p[i]), UInt32(p[i + 1]), UInt32(p[i + 2]), UInt32(p[i + 3]))
                        n[key] &+= 1
                        i += 4
                    }
                }
            }
        }
        return counts.indices.compactMap { key in
            guard counts[key] > 0 else { return nil }
            let n = Float(counts[key]), sum = sums[key]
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
            for entry in entries {
                let i = nearest(entry.color, in: palette)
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

    private static func map(
        _ pixels: [UInt8], width: Int, height: Int, palette: [SIMD4<Float>], lookup: inout [Int16]
    ) -> (indexes: [UInt8], error: Measurement) {
        let colors = palette.map { SIMD4<Int32>(Int32($0.x), Int32($0.y), Int32($0.z), Int32($0.w)) }
        var indexes = [UInt8](repeating: 0, count: width * height)
        let side = 16
        let columns = (width + side - 1) / side, rows = (height + side - 1) / side
        var errors = [Int32](repeating: 0, count: columns * rows)

        // First pass: plain nearest color, measured per block.
        pixels.withUnsafeBufferPointer { p in
            indexes.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let blockRow = (y / side) * columns
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        let pixel = SIMD4<Int32>(Int32(p[i]), Int32(p[i + 1]), Int32(p[i + 2]), Int32(p[i + 3]))
                        let index = Int(lookup[bin(pixel.x, pixel.y, pixel.z, pixel.w)])
                        out[y * width + x] = UInt8(index)
                        let d = colors[index] &- pixel
                        errors[blockRow + x / side] &+= (d &* d).wrappedSum()
                    }
                }
            }
        }

        let total = errors.reduce(0.0) { $0 + Double($1) }
        let worst = Double(errors.sorted()[Int(Double(errors.count - 1) * 0.99)]) / Double(side * side * 3)
        let error = Measurement(mean: total / Double(width * height * 3), worst: worst)
        guard error.mean <= maxMeanError, error.worst <= maxBlockError else { return (indexes, error) }

        // Second pass: diffuse the error inside blocks that need it. Clean
        // blocks stay untouched, which keeps text crisp and the file small.
        var current = [SIMD4<Int32>](repeating: .zero, count: width + 2)
        var next = current
        pixels.withUnsafeBufferPointer { p in
            indexes.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let blockRow = (y / side) * columns
                    for x in 0..<width {
                        guard errors[blockRow + x / side] > ditherAbove else { continue }
                        let i = (y * width + x) * 4
                        let pixel = SIMD4<Int32>(Int32(p[i]), Int32(p[i + 1]), Int32(p[i + 2]), Int32(p[i + 3]))
                        guard pixel.w == 255 else { continue }
                        let carried = current[x + 1] / 16
                        var wanted = (pixel &+ carried).clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 255))
                        wanted.w = 255
                        let key = bin(wanted.x, wanted.y, wanted.z, 255)
                        if lookup[key] < 0 {
                            lookup[key] = Int16(nearest(SIMD4(Float(wanted.x), Float(wanted.y), Float(wanted.z), 255), in: palette))
                        }
                        let index = Int(lookup[key])
                        out[y * width + x] = UInt8(index)
                        // Three quarters of the error: full strength is grainy.
                        let left = (wanted &- colors[index]) &* 3 / 4
                        current[x + 2] = current[x + 2] &+ left &* 7
                        next[x] = next[x] &+ left &* 3
                        next[x + 1] = next[x + 1] &+ left &* 5
                        next[x + 2] = next[x + 2] &+ left
                    }
                    swap(&current, &next)
                    for x in next.indices { next[x] = .zero }
                }
            }
        }
        return (indexes, error)
    }
}

// MARK: - Palette PNG writer

/// Just enough PNG for one job: 8-bit palette images with transparency.
enum PalettePNG {
    /// `palette` is premultiplied RGBA, 0...255.
    static func write(indexes: [UInt8], width: Int, height: Int, palette: [SIMD4<Float>], dpi: CGFloat) -> Data? {
        // See-through entries first, so the transparency table stays short.
        let order = palette.indices.sorted { palette[$0].w < palette[$1].w }
        var position = [UInt8](repeating: 0, count: 256)
        for (new, old) in order.enumerated() { position[old] = UInt8(new) }

        var colors = Data(), alphas = Data()
        for index in order {
            let c = palette[index]
            let a = max(c.w, 1)
            for channel in [c.x, c.y, c.z] {
                colors.append(UInt8(min(255, max(0, (channel * 255 / a).rounded()))))
            }
            if c.w < 255 { alphas.append(UInt8(max(0, c.w))) }
        }

        // Filter type 0 on every row: the right choice for palette images.
        var rows = [UInt8](repeating: 0, count: (width + 1) * height)
        rows.withUnsafeMutableBufferPointer { out in
            indexes.withUnsafeBufferPointer { source in
                for y in 0..<height {
                    let row = y * (width + 1) + 1
                    for x in 0..<width { out[row + x] = position[Int(source[y * width + x])] }
                }
            }
        }
        var compressedSize = compressBound(uLong(rows.count))
        var compressed = [UInt8](repeating: 0, count: Int(compressedSize))
        guard compress2(&compressed, &compressedSize, rows, uLong(rows.count), 7) == Z_OK else { return nil }

        var file = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        file.append(chunk("IHDR", bigEndian(UInt32(width)) + bigEndian(UInt32(height)) + Data([8, 3, 0, 0, 0])))
        file.append(chunk("sRGB", Data([0])))
        let perMeter = bigEndian(UInt32((dpi / 0.0254).rounded()))
        file.append(chunk("pHYs", perMeter + perMeter + Data([1])))
        file.append(chunk("PLTE", colors))
        if !alphas.isEmpty { file.append(chunk("tRNS", alphas)) }
        file.append(chunk("IDAT", Data(compressed.prefix(Int(compressedSize)))))
        file.append(chunk("IEND", Data()))
        return file
    }

    private static func chunk(_ name: String, _ body: Data) -> Data {
        let content = Data(name.utf8) + body
        let sum = content.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(content.count)) }
        return bigEndian(UInt32(body.count)) + content + bigEndian(UInt32(sum))
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
