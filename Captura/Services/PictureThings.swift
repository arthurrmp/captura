import Accelerate
import AppKit
import Vision

/// The people and things that stand out in a picture, each with its outline.
///
/// Looked for in another process (`TextHelper`) while the editor opens: what
/// Vision loads for it would stay in memory. Cutting them out needs only the
/// outlines, and takes a few hundredths of a second.
struct PictureThings: Codable, Sendable {
    /// One of them: where it is, in pixels from the top left, and how much of
    /// each pixel belongs to it.
    struct Thing: Codable, Sendable {
        let x: Int, y: Int, width: Int, height: Int
        /// One byte for each pixel, packed: most of them are 0 or 255.
        let outline: Data

        var mask: CGImage? {
            guard let bytes = try? (outline as NSData).decompressed(using: .lz4) as Data, bytes.count == width * height, let provider = CGDataProvider(data: bytes as CFData) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }
    }

    /// The size of the picture in which they were found. A very large one is
    /// looked at a little smaller.
    let width: Int, height: Int
    let all: [Thing]

    /// Where they are on a canvas of `size`, from the bottom left.
    func places(on size: CGSize) -> [CGRect] {
        let x = size.width / CGFloat(max(width, 1)), y = size.height / CGFloat(max(height, 1))
        return all.map { CGRect(x: CGFloat($0.x) * x, y: size.height - CGFloat($0.y + $0.height) * y, width: CGFloat($0.width) * x, height: CGFloat($0.height) * y) }
    }

    /// `picture` with only the `chosen` ones on it, and only its `part`: whole
    /// pixels from the top left.
    func cut(_ chosen: [Int], from picture: CGImage, part: CGRect) -> CGImage? {
        let (columns, rows) = (Int(part.width), Int(part.height)), space = picture.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? ImageEncoder.sRGB
        guard columns > 0, rows > 0,
              let outline = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let context = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let x = CGFloat(picture.width) / CGFloat(max(width, 1)), y = CGFloat(picture.height) / CGFloat(max(height, 1))
        outline.interpolationQuality = .high
        // Where two of them touch, the stronger one counts.
        outline.setBlendMode(.lighten)
        for index in chosen where all.indices.contains(index) {
            guard let mask = all[index].mask else { return nil }
            let thing = all[index]
            outline.draw(mask, in: CGRect(
                x: CGFloat(thing.x) * x - part.minX, y: part.maxY - CGFloat(thing.y + thing.height) * y,
                width: CGFloat(thing.width) * x, height: CGFloat(thing.height) * y
            ))
        }
        guard let mask = outline.makeImage() else { return nil }
        context.clip(to: CGRect(x: 0, y: 0, width: columns, height: rows), mask: mask)
        context.draw(picture, in: CGRect(x: -part.minX, y: part.maxY - CGFloat(picture.height), width: CGFloat(picture.width), height: CGFloat(picture.height)))
        return context.makeImage()
    }

    /// The outline of one as large as the whole picture, but not as sharp: to
    /// show it while somebody chooses.
    func whole(_ index: Int) -> CGImage? {
        let factor = min(1, 1_024 / CGFloat(max(width, height, 1))), thing = all[index]
        guard let mask = thing.mask, let context = CGContext(
            data: nil, width: max(1, Int(CGFloat(width) * factor)), height: max(1, Int(CGFloat(height) * factor)), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.draw(mask, in: CGRect(x: CGFloat(thing.x) * factor, y: CGFloat(height - thing.y - thing.height) * factor, width: CGFloat(thing.width) * factor, height: CGFloat(thing.height) * factor))
        return context.makeImage()
    }

    // MARK: - Looking

    private static let largest = 4_096

    /// Uses Vision. In the other process, or here when that one does not start.
    static func look(at picture: CGImage) throws -> PictureThings {
        let factor = min(1, Double(largest) / Double(max(picture.width, picture.height, 1)))
        let small = factor == 1 ? picture : ImageEncoder.tiny(picture, width: max(1, Int(Double(picture.width) * factor)), height: max(1, Int(Double(picture.height) * factor)), quality: .medium)
        let request = VNGenerateForegroundInstanceMaskRequest(), handler = VNImageRequestHandler(cgImage: small, options: [:])
        // macOS can have thrown away what does this, as with text.
        do { try handler.perform([request]) } catch { try handler.perform([request]) }
        guard let found = request.results?.first, !found.allInstances.isEmpty else { return PictureThings(width: small.width, height: small.height, all: []) }
        let things = try found.allInstances.compactMap { try thing(found.generateScaledMaskForImage(forInstances: [$0], from: handler)) }
        // It saw something and gave no outline: that is not "nothing".
        guard !things.isEmpty else { throw CocoaError(.featureUnsupported) }
        return PictureThings(width: small.width, height: small.height, all: things)
    }

    private static func thing(_ buffer: CVPixelBuffer) throws -> Thing? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float, let start = CVPixelBufferGetBaseAddress(buffer) else { throw CocoaError(.featureUnsupported) }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let problem = bytes.withUnsafeMutableBytes { target in
            var from = vImage_Buffer(data: start, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: row)
            var to = vImage_Buffer(data: target.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
            return vImageConvert_PlanarFtoPlanar8(&from, &to, 1, 0, vImage_Flags(kvImageNoFlags))
        }
        guard problem == kvImageNoError else { throw CocoaError(.featureUnsupported) }
        var (left, right, top, bottom) = (width, -1, height, -1)
        bytes.withUnsafeBufferPointer { all in
            for y in 0..<height {
                let line = all[(y * width)..<((y + 1) * width)]
                // Less than this nobody sees.
                guard let first = line.firstIndex(where: { $0 > 8 }), let last = line.lastIndex(where: { $0 > 8 }) else { continue }
                (left, right) = (min(left, first - y * width), max(right, last - y * width))
                (top, bottom) = (min(top, y), max(bottom, y))
            }
        }
        guard right >= left, bottom >= top else { return nil }
        let (columns, rows) = (right - left + 1, bottom - top + 1)
        var part = Data(capacity: columns * rows)
        for y in top...bottom { part.append(contentsOf: bytes[(y * width + left)...(y * width + right)]) }
        return Thing(x: left, y: top, width: columns, height: rows, outline: try (part as NSData).compressed(using: .lz4) as Data)
    }
}
