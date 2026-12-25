import Accelerate
import CoreGraphics

/// Smooths a small picture until only blocks of color are left, and smooths
/// those again. Core Image could do it too, but it takes 85 MB for that and
/// keeps them, and the graphics chip needs longer to start than this takes.
///
/// All of it is adding up neighbours, first along the rows and then along the
/// columns, so it is four multiplications of tables.
enum CoverBlur {
    /// `side` of a block in pixels. The outermost pixels go on outside of the
    /// picture: a blur that fades there would let the original show through.
    static func blocks(_ image: CGImage, side: CGFloat, isOpaque: Bool) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

        let across = Blocks(size: width, side: Float(side), fromEnd: false), down = Blocks(size: height, side: Float(side), fromEnd: true)
        /// Mixes light, not numbers of colors: that is how eyes and lenses do it.
        func smooth(_ plane: [Float]) -> [Float] {
            let rows = plane.times(across.gather.turned(across.count, width), height, width, across.count)
            let blocks = down.gather.times(rows, down.count, height, across.count)
            let columns = down.spread.times(blocks, height, down.count, across.count)
            return columns.times(across.spread.turned(width, across.count), height, across.count, width)
        }
        let count = width * height
        var alpha = [Float](repeating: 1, count: count)
        if !isOpaque { alpha = smooth((0..<count).map { Float(bytes[$0 * 4 + 3]) / 255 }).map { min(1, max(0, $0)) } }
        let colors = (0..<3).map { part in
            smooth((0..<count).map { pixel in
                let value = bytes[pixel * 4 + part], own = isOpaque ? 255 : bytes[pixel * 4 + 3]
                // The colors in memory are darker where it is see-through.
                return own == 255 ? light[Int(value)] : own == 0 ? 0 : light[min(255, Int(value) * 255 / Int(own))] * Float(own) / 255
            })
        }
        // Finer than 8 bits: it is drawn many times as large, and the steps
        // between two colors would be seen.
        guard let fine = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: width * 8,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        ), let result = fine.data?.assumingMemoryBound(to: UInt16.self) else { return nil }
        for pixel in 0..<count {
            let own = alpha[pixel]
            // Exactly the highest: anything less would be a trace of the original.
            result[pixel * 4 + 3] = UInt16((own * 65535).rounded())
            for part in 0..<3 {
                result[pixel * 4 + part] = own <= 0 ? 0 : UInt16((Float(numbers[Int(min(1, max(0, colors[part][pixel] / own)) * 65535)]) * own).rounded())
            }
        }
        return fine.makeImage()
    }

    /// How much light each number of a color stands for, and back.
    private static let light: [Float] = (0..<256).map { number in
        let value = Float(number) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    private static let numbers: [UInt16] = (0...65535).map { step in
        let value = Float(step) / 65535
        return UInt16(((value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055) * 65535).rounded())
    }

    /// One direction: how much of each pixel goes into a block (`gather`, a row
    /// for each block) and how much of each block into a pixel (`spread`, a row
    /// for each pixel). The blocks start in the middle of the picture.
    private struct Blocks {
        let count: Int
        private(set) var gather: [Float], spread: [Float]

        init(size: Int, side: Float, fromEnd: Bool) {
            let first = Self.bell(side * 0.5), last = Self.bell(side * 0.6), middle = Float(size) / 2
            let reach = first.count / 2, room = last.count / 2
            func block(_ pixel: Int) -> Int { Int(((Float(pixel) + 0.5 - middle) / side).rounded(.down)) }
            func row(_ pixel: Int) -> Int {
                let inside = min(max(pixel, 0), size - 1)
                return fromEnd ? size - 1 - inside : inside
            }
            let start = block(-room), count = block(size - 1 + room) - start + 1
            self.count = count
            gather = [Float](repeating: 0, count: count * size)
            spread = [Float](repeating: 0, count: size * count)
            for index in 0..<count {
                // The color in the middle of a block, which is mostly between two pixels.
                let place = (Float(start + index) + 0.5) * side + middle - 0.5, low = place.rounded(.down), part = place - low
                for (pixel, weight) in [(Int(low), 1 - part), (Int(low) + 1, part)] where weight > 0 {
                    for step in -reach...reach { gather[index * size + row(pixel + step)] += first[step + reach] * weight }
                }
            }
            for pixel in 0..<size {
                for step in -room...room { spread[row(pixel) * count + block(pixel + step) - start] += last[step + room] }
            }
        }

        private static func bell(_ width: Float) -> [Float] {
            let reach = Int((width * 3).rounded(.up)), all = (-reach...reach).map { exp(-Float($0 * $0) / (2 * width * width)) }, sum = all.reduce(0, +)
            return all.map { $0 / sum }
        }
    }
}

private extension [Float] {
    /// This table, `rows` by `inner`, times another one, `inner` by `columns`.
    func times(_ other: [Float], _ rows: Int, _ inner: Int, _ columns: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: rows * columns) { result, count in
            vDSP_mmul(self, 1, other, 1, result.baseAddress!, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(inner))
            count = rows * columns
        }
    }

    /// `rows` by `columns`, with its rows as columns.
    func turned(_ rows: Int, _ columns: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: rows * columns) { result, count in
            vDSP_mtrans(self, 1, result.baseAddress!, 1, vDSP_Length(columns), vDSP_Length(rows))
            count = rows * columns
        }
    }
}
