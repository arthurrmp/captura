import Accelerate
import CoreGraphics

/// Puts what a service changed into the picture, and only that.
///
/// A service paints the whole picture again: a little softer, with letters that
/// are almost the same. So what looks the same as before keeps its own pixels.
enum PictureMerge {
    /// Over this much, the new picture counts as a whole: pieces of the old one
    /// in it would look like holes.
    private static let mostlyNew = 0.5

    /// `seen` is what was sent, and `answer` came back for it: both show the
    /// same canvas, with the picture at `place` (from 0 to 1). `picture` is the
    /// one to change. Nil when nothing changed.
    ///
    /// `keepsShape`: what is see-through stays so, for a window with its shadow.
    static func put(_ answer: CGImage, over picture: CGImage, seen: CGImage, place: CGRect, keepsShape: Bool) -> CGImage? {
        let factor = min(1, (800_000 / CGFloat(picture.width * picture.height)).squareRoot())
        let width = max(1, Int(CGFloat(picture.width) * factor)), height = max(1, Int(CGFloat(picture.height) * factor))
        let moved = fit(answer, on: seen, place)
        guard let old = bytes(seen, place, width, height), let new = bytes(answer, moved, width, height),
              var mask = changes(old, new, width, height) else { return nil }
        let changed = Double(mask.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }) / Double(mask.count)
        guard changed > 0 else { return nil }
        if changed > mostlyNew { mask = [UInt8](repeating: 255, count: mask.count) }
        // In a new picture there is nothing to lay it on.
        let there = changed > mostlyNew ? place : moved

        let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        guard let shape = grey(mask, width, height), let context = CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(picture, in: all)
        if keepsShape {
            guard let solid = solid(picture) else { return nil }
            context.clip(to: all, mask: solid)
        }
        context.clip(to: all, mask: shape)
        context.draw(answer, in: canvas(there, for: all.size))
        return context.makeImage()
    }

    /// Where the whole canvas goes, so that the picture on it fills `size`.
    private static func canvas(_ place: CGRect, for size: CGSize) -> CGRect {
        let width = size.width / place.width, height = size.height / place.height
        return CGRect(x: -place.minX * width, y: -(1 - place.maxY) * height, width: width, height: height)
    }

    // MARK: - Where it is

    /// Services give the picture back a little larger, smaller or shifted. Finds
    /// where `place` went, by trying: the letters must lie on each other.
    private static func fit(_ answer: CGImage, on seen: CGImage, _ place: CGRect) -> CGRect {
        // Stretched to its shape, or with something cut off or added at the edges.
        let shape = CGFloat(answer.width) / CGFloat(answer.height) / (CGFloat(seen.width) / CGFloat(seen.height))
        func scaled(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: 0.5 + (place.minX - 0.5) * x, y: 0.5 + (place.minY - 0.5) * y, width: place.width * x, height: place.height * y) }
        var best = place, starts = [place, scaled(1 / shape, 1), scaled(1, shape)]
        // First very small: there a letter still touches itself after a shift.
        for area in [24_000, 100_000, 400_000] as [CGFloat] {
            let factor = min(1, (area / (CGFloat(seen.width) * place.width * CGFloat(seen.height) * place.height)).squareRoot())
            let width = max(1, Int(CGFloat(seen.width) * place.width * factor)), height = max(1, Int(CGFloat(seen.height) * place.height * factor))
            guard let old = bytes(seen, place, width, height) else { return place }
            /// What really changed counts little, or it would pull the rest along.
            func difference(_ place: CGRect) -> Int {
                guard let new = bytes(answer, place, width, height) else { return .max }
                var sum = 0
                old.withUnsafeBufferPointer { old in
                    new.withUnsafeBufferPointer { new in
                        for at in stride(from: 1, to: old.count, by: 4) { sum += new[at + 2] < 255 ? 16 : min(40, abs(Int(old[at]) - Int(new[at]))) }
                    }
                }
                return sum
            }
            let x = place.width / CGFloat(width), y = place.height / CGFloat(height)
            let found = starts.map { start in
                var (now, least) = (start, difference(start))
                for step in [2, 1, 0.5, 0.25] as [CGFloat] {
                    let x = x * step, y = y * step
                    // To a side, and larger or smaller from the middle or a side.
                    let moves = [(x, 0, 0, 0), (0, y, 0, 0), (x / 2, 0, -x, 0), (0, y / 2, 0, -y), (x, 0, -x, 0), (0, 0, x, 0), (0, y, 0, -y), (0, 0, 0, y)] as [(CGFloat, CGFloat, CGFloat, CGFloat)]
                    for _ in 0..<4 {
                        let before = least
                        for move in moves + moves.map({ (-$0.0, -$0.1, -$0.2, -$0.3) }) {
                            // More than a little is not a shift any more.
                            guard abs(now.minX + move.0 - place.minX) < 0.06, abs(now.minY + move.1 - place.minY) < 0.06, abs(now.maxX + move.0 + move.2 - place.maxX) < 0.06, abs(now.maxY + move.1 + move.3 - place.maxY) < 0.06 else { continue }
                            let next = CGRect(x: now.minX + move.0, y: now.minY + move.1, width: now.width + move.2, height: now.height + move.3), difference = difference(next)
                            if difference < least { (now, least) = (next, difference) }
                        }
                        guard least < before else { break }
                    }
                }
                return (place: now, difference: least)
            }
            best = found.min { $0.difference < $1.difference }!.place
            starts = [best]
        }
        return best
    }

    // MARK: - What is different

    /// See-through where `image` does not reach.
    private static func bytes(_ image: CGImage, _ place: CGRect, _ width: Int, _ height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { target -> Bool in
            guard let context = CGContext(
                data: target.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: canvas(place, for: CGSize(width: width, height: height)))
            return true
        }
        return isDrawn ? bytes : nil
    }

    /// 255 where the picture changed, with soft edges.
    private static func changes(_ old: [UInt8], _ new: [UInt8], _ width: Int, _ height: Int) -> [UInt8]? {
        // All of it can be a little darker or warmer. That is not a change.
        var tint = [0, 0, 0], same = 0
        for at in stride(from: 0, to: old.count, by: 4) {
            let d = (Int(new[at]) - Int(old[at]), Int(new[at + 1]) - Int(old[at + 1]), Int(new[at + 2]) - Int(old[at + 2]))
            guard max(abs(d.0), abs(d.1), abs(d.2)) < 24 else { continue }
            (tint[0], tint[1], tint[2], same) = (tint[0] + d.0, tint[1] + d.1, tint[2] + d.2, same + 1)
        }
        tint = tint.map { same > 0 ? $0 / same : 0 }
        var mask = [UInt8](repeating: 0, count: width * height), light = [mask, mask]
        for pixel in 0..<mask.count {
            let at = pixel * 4
            // Cut off at the edge: there is nothing new.
            guard new[at + 3] == 255 else { continue }
            let d = max(abs(Int(new[at]) - Int(old[at]) - tint[0]), abs(Int(new[at + 1]) - Int(old[at + 1]) - tint[1]), abs(Int(new[at + 2]) - Int(old[at + 2]) - tint[2]))
            mask[pixel] = UInt8(min(255, d))
            light[0][pixel] = UInt8((Int(old[at]) + 2 * Int(old[at + 1]) + Int(old[at + 2])) / 4)
            light[1][pixel] = UInt8((Int(new[at]) + 2 * Int(new[at + 1]) + Int(new[at + 2])) / 4)
        }
        // Letters that moved by part of a pixel are different at their edges,
        // the more the darker they are. So where there is a lot to see, more
        // must be different: pale letters that went away count, too.
        let unit = max(1, Int(Double(max(width, height)) / 340)), near = unit * 2 + 1
        guard blur(&mask, width, height, near) else { return nil }
        var contrast = [UInt8](repeating: 0, count: mask.count)
        for picture in light {
            var (high, low) = (picture, picture)
            guard grow(&high, width, height, near), shrink(&low, width, height, near) else { return nil }
            for index in contrast.indices { contrast[index] = max(contrast[index], high[index] - low[index]) }
        }
        for index in mask.indices { mask[index] = Double(mask[index]) > 8 + 0.13 * Double(contrast[index]) ? 255 : 0 }
        // Specks go, then what is left gets some room, and a soft edge.
        guard shrink(&mask, width, height, near), grow(&mask, width, height, unit * 12 + 1), blur(&mask, width, height, unit * 6 + 1) else { return nil }
        return mask
    }

    private static func work(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ step: (inout vImage_Buffer, inout vImage_Buffer) -> vImage_Error) -> Bool {
        var result = [UInt8](repeating: 0, count: mask.count)
        let problem = mask.withUnsafeMutableBytes { from in
            result.withUnsafeMutableBytes { to in
                var source = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                var target = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return step(&source, &target)
            }
        }
        mask = result
        return problem == kvImageNoError
    }
    private static func blur(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageBoxConvolve_Planar8(&$0, &$1, nil, 0, 0, UInt32(side), UInt32(side), 0, vImage_Flags(kvImageEdgeExtend)) }
    }
    private static func grow(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageMax_Planar8(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }
    }
    private static func shrink(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageMin_Planar8(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }
    }

    // MARK: - Shapes

    private static func grey(_ bytes: [UInt8], _ width: Int, _ height: Int) -> CGImage? {
        CGDataProvider(data: Data(bytes) as CFData).flatMap {
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }
    }

    /// White where nothing is see-through.
    private static func solid(_ picture: CGImage) -> CGImage? {
        let width = picture.width, height = picture.height
        var bytes = [UInt8](repeating: 0, count: width * height)
        let isDrawn = bytes.withUnsafeMutableBytes { target -> Bool in
            guard let context = CGContext(
                data: target.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        for index in bytes.indices { bytes[index] = bytes[index] > 252 ? 255 : 0 }
        return isDrawn ? grey(bytes, width, height) : nil
    }
}
