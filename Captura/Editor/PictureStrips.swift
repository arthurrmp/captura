import CoreGraphics
import Dispatch

/// Reads a large picture a few rows at a time, on all processors. A page that
/// was scrolled takes 200 MB, and there is no reason to have it twice, not even
/// for a moment.
struct PictureStrips {
    private let image: CGImage, space: CGColorSpace
    /// In whole pixels, from the top like in a CGImage.
    private let part: CGRect

    /// Only `part` of the picture, if there is one. A cropped CGImage would do
    /// the same, but macOS copies all of that for each strip.
    init(_ image: CGImage, part: CGRect? = nil, space: CGColorSpace = ImageEncoder.sRGB) {
        self.image = image
        self.part = part ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        self.space = space
    }

    private var width: Int { Int(part.width) }
    private var height: Int { Int(part.height) }

    private static let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// `body` gets the pixels of each strip, the lowest row last, in blue, green,
    /// red, alpha. It has at least the size of the picture, and is as wide and as
    /// high as `step` can divide: what is outside is like the pixels at the edge.
    /// The strips are counted from the lower edge of the picture.
    private func each(step: Int, _ body: (_ strip: Int, _ pixels: UnsafeMutablePointer<UInt32>, _ width: Int, _ height: Int) -> Void) {
        let wide = (width + step - 1) / step * step, high = max(step, 64)
        DispatchQueue.concurrentPerform(iterations: (height + high - 1) / high) { strip in
            guard let context = CGContext(
                data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: space, bitmapInfo: Self.format
            ), let pixels = context.data?.bindMemory(to: UInt32.self, capacity: wide * high) else { return }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(
                x: -part.minX, y: part.maxY - CGFloat(image.height + strip * high), width: CGFloat(image.width), height: CGFloat(image.height)
            ))
            // Above the picture and to the right of it.
            let empty = max(0, (strip + 1) * high - height)
            for row in stride(from: empty - 1, through: 0, by: -1) { (pixels + row * wide).update(from: pixels + (row + 1) * wide, count: wide) }
            for row in 0..<high where wide > width { (pixels + row * wide + width).update(repeating: pixels[row * wide + width - 1], count: wide - width) }
            body(strip, pixels, wide, high)
        }
    }

    /// True when any pixel is see-through. 254 is rounding, not transparency.
    var hasTransparency: Bool {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) { return false }
        let count = height, found = UnsafeMutablePointer<Bool>.allocate(capacity: count)
        found.initialize(repeating: false, count: count)
        defer { found.deallocate() }
        each(step: 1) { strip, pixels, width, height in
            var least = UInt32.max
            for index in 0..<width * height { least = min(least, pixels[index]) }
            found[strip] = least < 0xFE00_0000
        }
        return (0..<count).contains { found[$0] }
    }

    /// Half as large, `times` times. Every pixel is the average of the ones it
    /// stands for, so thin lines and small letters stay visible.
    func halved(_ times: Int) -> CGImage? {
        let step = 1 << times, width = (width + step - 1) / step, height = (height + step - 1) / step
        guard times > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: Self.format
        ), let result = context.data?.bindMemory(to: UInt32.self, capacity: width * height) else { return nil }
        each(step: step) { strip, pixels, wide, high in
            let other = UnsafeMutablePointer<UInt32>.allocate(capacity: wide * high / 4)
            defer { other.deallocate() }
            var from = pixels, to = other, wide = wide, high = high
            for _ in 0..<times {
                Self.halve(from, wide, high, into: to)
                (wide, high) = (wide / 2, high / 2)
                (from, to) = (to, from)
            }
            for row in 0..<high {
                let place = height - (strip + 1) * high + row
                if place >= 0 { (result + place * width).update(from: from + row * wide, count: width) }
            }
        }
        return context.makeImage()
    }

    /// Two colors of a pixel at a time, each with room for the sum of four.
    private static func halve(_ from: UnsafePointer<UInt32>, _ width: Int, _ height: Int, into to: UnsafeMutablePointer<UInt32>) {
        let mask: UInt32 = 0x00FF_00FF, half: UInt32 = 0x0002_0002
        for y in 0..<height / 2 {
            let upper = from + y * 2 * width, lower = upper + width, out = to + y * (width / 2)
            for x in 0..<width / 2 {
                let a = upper[x * 2], b = upper[x * 2 + 1], c = lower[x * 2], d = lower[x * 2 + 1]
                let even = (a & mask) &+ (b & mask) &+ (c & mask) &+ (d & mask) &+ half
                let odd = ((a >> 8) & mask) &+ ((b >> 8) & mask) &+ ((c >> 8) & mask) &+ ((d >> 8) & mask) &+ half
                out[x] = ((even >> 2) & mask) | (((odd >> 2) & mask) << 8)
            }
        }
    }
}
