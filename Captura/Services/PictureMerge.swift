import Accelerate
import CoreGraphics
import Foundation

/// Puts what a service changed into the picture, and only that.
///
/// A service paints the whole picture again: a little softer, with letters that
/// are almost the same. So what looks the same as before keeps its own pixels.
struct PictureMerge {
    /// Over this much, the new picture counts as a whole: pieces of the old one
    /// in it would look like holes.
    private static let mostlyNew: Float = 0.5

    private let answer: CGImage, picture: CGImage
    private let place: CGRect, moved: CGRect, keepsShape: Bool
    private let width: Int, height: Int
    /// Before and after, in the same size and with everything at the same
    /// place, for whoever wants to read them.
    let before: CGImage, after: CGImage

    /// `seen` is what was sent, and `answer` came back for it: both show the
    /// same canvas, with the picture at `place` (from 0 to 1). `picture` is the
    /// one to change.
    ///
    /// `keepsShape`: what is see-through stays so, for a window with its shadow.
    init?(_ answer: CGImage, over picture: CGImage, seen: CGImage, place: CGRect, keepsShape: Bool) {
        // As fine as the service saw it, or a digit is too small to be found.
        let wide = place.width * CGFloat(min(seen.width, answer.width)), high = place.height * CGFloat(min(seen.height, answer.height))
        let factor = min(1, (4_300_000 / (wide * high)).squareRoot())
        (width, height) = (max(1, Int(wide * factor)), max(1, Int(high * factor)))
        moved = Self.fit(answer, on: seen, place)
        guard let before = Self.drawn(seen, place, width, height), let after = Self.drawn(answer, moved, width, height) else { return nil }
        (self.answer, self.picture, self.place, self.keepsShape, self.before, self.after) = (answer, picture, place, keepsShape, before, after)
    }

    /// Nil when nothing changed. `words` are places on `before` with other
    /// words than on `after`: from 6 to 5 is less than what painting it again
    /// does to a letter.
    func merged(words: [CGRect] = []) -> CGImage? {
        guard !hasHoles else { return whole() }
        guard let mask = Changes.mask(before, after, words: words) else { return nil }
        let changed = vDSP.mean(vDSP.clip(vDSP.add(-127, vDSP.integerToFloatingPoint(mask, floatingPointType: Float.self)), to: 0...1))
        guard changed > 0 else { return nil }
        return changed > Self.mostlyNew ? whole() : laid(mask, at: moved)
    }

    /// Where a line has other words now. One that is read a little differently
    /// is no change: small letters look alike.
    static func otherWords(_ before: [RecognizedTextBlock], _ after: [RecognizedTextBlock]) -> [CGRect] {
        func plain(_ text: String) -> String {
            String(text.replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "|", with: "1").lowercased().compactMap { letter -> Character? in
                switch letter {
                case "l": "1"
                case "o": "0"
                default: letter.isLetter || letter.isNumber || letter.isCurrencySymbol || "+-%=<>".contains(letter) ? letter : nil
                }
            })
        }
        return before.compactMap { line in
            let there = after.filter { other in
                let shared = min(line.bounds.maxX, other.bounds.maxX) - max(line.bounds.minX, other.bounds.minX)
                return abs(other.bounds.midY - line.bounds.midY) < line.bounds.height * 0.6 && shared > min(line.bounds.width, other.bounds.width) * 0.3
            }.sorted { $0.bounds.minX < $1.bounds.minX }
            guard !there.isEmpty, ([line] + there).allSatisfy({ $0.confidence >= 0.5 }) else { return nil }
            let old = plain(line.text), new = plain(there.map(\.text).joined()), all = there.reduce(line.bounds) { $0.union($1.bounds) }
            // Two columns can be one line now, or the other way round.
            let isCut = all.width - min(line.bounds.width, there.reduce(CGRect.null) { $0.union($1.bounds) }.width) > line.bounds.height * 2
            return old == new || isCut && (old.contains(new) || new.contains(old)) ? nil : all
        }
    }

    /// All of the new picture. There is nothing to lay it on.
    func whole() -> CGImage? { laid(nil, at: place) }

    /// Asked for a see-through picture, and got one.
    private var hasHoles: Bool {
        guard ![.none, .noneSkipLast, .noneSkipFirst].contains(answer.alphaInfo), let all = Self.bytes(answer, CGRect(x: 0, y: 0, width: 1, height: 1), 200, 200) else { return false }
        return stride(from: 3, to: all.count, by: 4).reduce(0) { $0 + (all[$1] < 128 ? 1 : 0) } > 200
    }

    private func laid(_ mask: [UInt8]?, at there: CGRect) -> CGImage? {
        let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        guard let context = CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width * 4, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        if mask != nil || keepsShape { context.draw(picture, in: all) }
        context.saveGState()
        if keepsShape {
            guard let solid = Self.solid(picture) else { return nil }
            context.clip(to: all, mask: solid)
        }
        if let mask {
            guard let shape = Self.grey(mask, width, height) else { return nil }
            context.clip(to: all, mask: shape)
        }
        context.draw(answer, in: Self.canvas(there, for: all.size))
        context.restoreGState()
        if let mask, !keepsShape, ![.none, .noneSkipLast, .noneSkipFirst].contains(picture.alphaInfo) { openAgain(context, mask, at: there) }
        return context.makeImage()
    }

    /// The service saw white behind what is see-through, and gives it back. It
    /// goes away again, except where something new was painted there.
    private func openAgain(_ context: CGContext, _ mask: [UInt8], at there: CGRect) {
        guard let new = Self.bytes(answer, moved, width, height), let old = Self.bytes(before, CGRect(x: 0, y: 0, width: 1, height: 1), width, height),
              let small = Self.bytes(picture, CGRect(x: 0, y: 0, width: 1, height: 1), width, height) else { return }
        var painted = [UInt8](repeating: 0, count: mask.count)
        for pixel in painted.indices where small[pixel * 4 + 3] < 13 && mask[pixel] > 0 {
            let at = pixel * 4
            if max(abs(Int(new[at]) - Int(old[at])), abs(Int(new[at + 1]) - Int(old[at + 1])), abs(Int(new[at + 2]) - Int(old[at + 2]))) > 24 { painted[pixel] = 255 }
        }
        guard Changes.shrink(&painted, width, height, 3), Changes.grow(&painted, width, height, 3) else { return }
        // Up to what was there before, without a gap.
        var wide = painted
        guard Changes.grow(&wide, width, height, 7) else { return }
        for pixel in painted.indices where small[pixel * 4 + 3] >= 13 { painted[pixel] = wide[pixel] }
        guard Changes.blur(&painted, width, height, 3),
              let shape = Self.grey(painted, width, height), let data = context.data,
              let full = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let edge = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let whole = Self.bytes(picture, CGRect(x: 0, y: 0, width: 1, height: 1), picture.width, picture.height), let soft = Self.grey(mask, width, height) else { return }
        let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height), count = picture.width * picture.height
        full.draw(shape, in: all)
        edge.draw(soft, in: all)
        guard let new = Self.bytes(answer, there, picture.width, picture.height), let shapes = full.data, let edges = edge.data else { return }
        // The answer is softer, so the white also reached a little inside. There
        // the color comes from further in.
        var inside = [UInt8](repeating: 0, count: count)
        for pixel in 0..<count where whole[pixel * 4 + 3] == 255 { inside[pixel] = 255 }
        guard Changes.shrink(&inside, picture.width, picture.height, 7) else { return }
        let ones = [Float](repeating: 1 / 13, count: 13), isInside = vDSP.multiply(1 / 255, vDSP.integerToFloatingPoint(inside, floatingPointType: Float.self))
        var near = isInside
        guard Changes.smooth(&near, picture.width, picture.height, ones) else { return }
        var colors: [[Float]] = []
        for part in 0..<3 {
            var plane = [Float](repeating: 0, count: count)
            new.withUnsafeBufferPointer { vDSP_vfltu8($0.baseAddress! + part, 4, &plane, 1, vDSP_Length(count)) }
            plane = vDSP.multiply(plane, isInside)
            guard Changes.smooth(&plane, picture.width, picture.height, ones) else { return }
            colors.append(plane)
        }
        let result = data.bindMemory(to: UInt8.self, capacity: count * 4)
        let opaque = shapes.bindMemory(to: UInt8.self, capacity: count), much = edges.bindMemory(to: UInt8.self, capacity: count)
        for pixel in 0..<count where inside[pixel] == 0 && much[pixel] > 0 {
            let at = pixel * 4, solid = Int(whole[at + 3]), isNew = Int(opaque[pixel]), share = Int(much[pixel])
            for part in 0..<4 {
                // Without the white, as see-through as it was.
                let own = part == 3 ? solid : near[pixel] > 0.02 ? min(solid, Int(colors[part][pixel] / near[pixel]) * solid / 255) : min(solid, max(0, Int(new[at + part]) - (255 - solid)))
                let kept = (Int(whole[at + part]) * (255 - share) + own * share) / 255
                result[at + part] = UInt8((kept * (255 - isNew) + (part == 3 ? 255 : Int(new[at + part])) * isNew) / 255)
            }
        }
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
            guard let old = greens(seen, place, width, height)?.green else { return place }
            /// What really changed counts little, or it would pull the rest along.
            func difference(_ place: CGRect) -> Float {
                guard let new = greens(answer, place, width, height) else { return .infinity }
                // Beside the answer there is nothing to compare: 16.
                let apart = vDSP.clip(vDSP.absolute(vDSP.subtract(old, new.green)), to: 0...40)
                return vDSP.sum(vDSP.add(16, vDSP.multiply(vDSP.add(-16, apart), new.isThere)))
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

    /// Green alone says enough about where things are. `isThere` is 0 or 1.
    private static func greens(_ image: CGImage, _ place: CGRect, _ width: Int, _ height: Int) -> (green: [Float], isThere: [Float])? {
        guard let bytes = bytes(image, place, width, height) else { return nil }
        func plane(_ part: Int) -> [Float] {
            var plane = [Float](repeating: 0, count: width * height)
            bytes.withUnsafeBufferPointer { vDSP_vfltu8($0.baseAddress! + part, 4, &plane, 1, vDSP_Length(plane.count)) }
            return plane
        }
        return (plane(1), vDSP.clip(vDSP.add(-254, plane(3)), to: 0...1))
    }

    // MARK: - Shapes

    private static func drawn(_ image: CGImage, _ place: CGRect, _ width: Int, _ height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: canvas(place, for: CGSize(width: width, height: height)))
        return context.makeImage()
    }

    /// See-through where `image` does not reach.
    fileprivate static func bytes(_ image: CGImage, _ place: CGRect, _ width: Int, _ height: Int) -> [UInt8]? {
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

// MARK: - What is different

/// Finds where two pictures of the same thing are different, when one of them
/// was painted again.
private enum Changes {
    typealias Plane = [Float]

    /// 255 where something changed, with soft edges.
    static func mask(_ before: CGImage, _ after: CGImage, words: [CGRect]) -> [UInt8]? {
        let width = before.width, height = before.height
        guard var old = planes(before), var new = planes(after), old.count == 4, new.count == 4 else { return nil }
        // Cut off at the edge: there is nothing new.
        if vDSP.minimum(new[3]) < 254.5 { for index in new[3].indices where new[3][index] < 254.5 { for part in 0..<3 { new[part][index] = old[part][index] } } }
        (old, new) = (Array(old.prefix(3)), Array(new.prefix(3)))
        // All of it can be a little darker or warmer. That is not a change.
        var tint = [Float](repeating: 0, count: 3), same: Float = 0
        for index in stride(from: 0, to: width * height, by: max(1, width * height / 60_000) | 1) {
            let d = (new[0][index] - old[0][index], new[1][index] - old[1][index], new[2][index] - old[2][index])
            guard max(abs(d.0), abs(d.1), abs(d.2)) < 24 else { continue }
            (tint[0], tint[1], tint[2], same) = (tint[0] + d.0, tint[1] + d.1, tint[2] + d.2, same + 1)
        }
        for part in 0..<3 {
            new[part] = vDSP.add(same > 0 ? -tint[part] / same : 0, new[part])
            // One of them is always sharper.
            guard smooth(&old[part], width, height, [0.054, 0.244, 0.404, 0.244, 0.054]), smooth(&new[part], width, height, [0.054, 0.244, 0.404, 0.244, 0.054]) else { return nil }
        }
        let grey = [old, new].map { vDSP.multiply(1 / 3, vDSP.add($0[0], vDSP.add($0[1], $0[2]))) }
        // Letters move by a part of a pixel, here to the left and there to the
        // right. So each part is laid on its place first.
        guard let shift = shifts(grey[0], grey[1], width, height) else { return nil }
        new = new.map { warped($0, by: shift, width, height) }
        let side = 7
        var most = Plane(repeating: 0, count: width * height), contrast = most
        for part in 0..<3 { most = vDSP.maximum(most, vDSP.absolute(vDSP.subtract(new[part], old[part]))) }
        guard smooth(&most, width, height, [Float](repeating: 1 / Float(side), count: side)) else { return nil }
        // The edges of a letter are never the same, the more the darker it is.
        // So where there is a lot to see, more must be different. And a dark
        // place can get a little lighter as a whole.
        for plane in [grey[0], warped(grey[1], by: shift, width, height)] {
            var high = plane, low = plane
            guard run(&high, width, height, { vImageMax_PlanarF(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }),
                  run(&low, width, height, { vImageMin_PlanarF(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }) else { return nil }
            contrast = vDSP.maximum(contrast, vDSP.subtract(high, low))
        }
        let much = vDSP.add(-0.2, vDSP.divide(most, vDSP.threshold(vDSP.add(12, contrast), to: 40, with: .clampToThreshold)))

        var mask = marked(much, width, height)
        for place in words {
            let area = place.insetBy(dx: -4, dy: -3).intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
            guard !area.isEmpty else { continue }
            for y in Int(area.minY)..<min(height, Int(area.maxY)) { for x in Int(area.minX)..<min(width, Int(area.maxX)) { mask[y * width + x] = 255 } }
        }
        // What is no change was marked with 1 until now.
        mask = vDSP.floatingPointToInteger(vDSP.multiply(255, vDSP.clip(vDSP.add(-1, vDSP.integerToFloatingPoint(mask, floatingPointType: Float.self)), to: 0...1)), integerType: UInt8.self, rounding: .towardZero)
        // Pieces of one thing become one, then it gets some room and a soft edge.
        let unit = max(1, max(width, height) / 340)
        guard grow(&mask, width, height, unit * 6 + 1), shrink(&mask, width, height, unit * 4 + 1), grow(&mask, width, height, unit * 2 + 1), blur(&mask, width, height, unit * 2 + 1) else { return nil }
        return mask
    }

    /// Specks are different everywhere. A change is a larger piece, or one that
    /// is very different.
    private static func marked(_ much: Plane, _ width: Int, _ height: Int) -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: much.count), waiting: [Int] = [], piece: [Int] = []
        much.withUnsafeBufferPointer { much in
            mask.withUnsafeMutableBufferPointer { mask in
                for row in 0..<height where vDSP.maximum(much[(row * width)..<(row * width + width)]) > 0 { for start in (row * width)..<(row * width + width) where much[start] > 0 && mask[start] == 0 {
                    waiting = [start]
                    piece.removeAll(keepingCapacity: true)
                    mask[start] = 1
                    var sum: Float = 0
                    while let pixel = waiting.popLast() {
                        piece.append(pixel)
                        sum += much[pixel]
                        let x = pixel % width
                        for next in [x > 0 ? pixel - 1 : -1, x + 1 < width ? pixel + 1 : -1, pixel - width, pixel + width] where next >= 0 && next < much.count && much[next] > 0 && mask[next] == 0 {
                            mask[next] = 1
                            waiting.append(next)
                        }
                    }
                    if sum > 24 { for pixel in piece { mask[pixel] = 255 } }
                } }
            }
        }
        return mask
    }

    // MARK: Small shifts

    /// How far each part went, in pixels to the right and down.
    private static func shifts(_ old: Plane, _ new: Plane, _ width: Int, _ height: Int) -> (x: Plane, y: Plane)? {
        let cell = 8, reach = 3, side = reach * 2 + 1, across = width / cell, down = height / cell
        let none = Plane(repeating: 0, count: width * height)
        guard across > 4, down > 4 else { return (none, none) }
        // With a margin, so that a shift never leaves it.
        let row = width + reach * 2
        var wide = Plane(repeating: 0, count: row * (height + reach * 2))
        for y in 0..<(height + reach * 2) {
            let from = min(max(y - reach, 0), height - 1) * width
            wide.replaceSubrange((y * row + reach)..<(y * row + reach + width), with: new[from..<(from + width)])
            for x in 0..<reach { (wide[y * row + x], wide[y * row + reach + width + x]) = (new[from], new[from + width - 1]) }
        }
        let costs = Shared([Plane](repeating: [], count: side * side)), source = wide
        DispatchQueue.concurrentPerform(iterations: side * side) { index in
            let (x, y) = (index % side, index / side)
            var line = Plane(repeating: 0, count: width), sum = line, cells = Plane(repeating: 0, count: across * down)
            let ones = Plane(repeating: 1 / Float(cell * cell), count: cell)
            old.withUnsafeBufferPointer { old in source.withUnsafeBufferPointer { new in
                for part in 0..<down {
                    vDSP_vclr(&sum, 1, vDSP_Length(width))
                    for at in (part * cell)..<(part * cell + cell) {
                        var low: Float = 0, high: Float = 1600
                        vDSP_vsub(new.baseAddress! + (at + y) * row + x, 1, old.baseAddress! + at * width, 1, &line, 1, vDSP_Length(width))
                        vDSP_vsq(line, 1, &line, 1, vDSP_Length(width))
                        vDSP_vclip(line, 1, &low, &high, &line, 1, vDSP_Length(width))
                        vDSP_vadd(line, 1, sum, 1, &sum, 1, vDSP_Length(width))
                    }
                    cells.withUnsafeMutableBufferPointer { vDSP_desamp(sum, vDSP_Stride(cell), ones, $0.baseAddress! + part * across, vDSP_Length(across), vDSP_Length(cell)) }
                }
            } }
            // One letter alone could be laid on another one.
            _ = smooth(&cells, across, down, [Float](repeating: 0.2, count: 5))
            let far = Float((x - reach) * (x - reach) + (y - reach) * (y - reach))
            costs.set(index, vDSP.add(2 * far, cells))
        }
        let all = costs.value.flatMap { $0 }, cells = across * down
        var (x, y) = (Plane(repeating: 0, count: cells), Plane(repeating: 0, count: cells))
        all.withUnsafeBufferPointer { all in
            for at in 0..<cells {
                var least: Float = 0, place: vDSP_Length = 0
                vDSP_minvi(all.baseAddress! + at, vDSP_Stride(cells), &least, &place, vDSP_Length(side * side))
                let best = Int(place) / cells
                /// Between two pixels: the lowest point of a curve through three.
                func between(_ step: Int, _ place: Int) -> Float {
                    guard place > 0, place < side - 1 else { return 0 }
                    let one = all[(best - step) * cells + at], other = all[(best + step) * cells + at]
                    return min(0.5, max(-0.5, 0.5 * (one - other) / max(one + other - 2 * least, 0.001)))
                }
                x[at] = Float(best % side - reach) + between(1, best % side)
                y[at] = Float(best / side - reach) + between(side, best / side)
            }
        }
        guard smooth(&x, across, down, [Float](repeating: 0.2, count: 5)), smooth(&y, across, down, [Float](repeating: 0.2, count: 5)),
              let fullX = scaled(x, across, down, width, height), let fullY = scaled(y, across, down, width, height) else { return nil }
        return (fullX, fullY)
    }

    private final class Shared: @unchecked Sendable {
        private var planes: [Plane]
        private let lock = NSLock()
        init(_ planes: [Plane]) { self.planes = planes }
        func set(_ index: Int, _ plane: Plane) { lock.withLock { planes[index] = plane } }
        var value: [Plane] { lock.withLock { planes } }
    }

    private static func warped(_ plane: Plane, by shift: (x: Plane, y: Plane), _ width: Int, _ height: Int) -> Plane {
        guard width > 1, height > 1 else { return plane }
        /// Along the rows only; the other way is the same, turned.
        func along(_ plane: Plane, _ shift: Plane, _ width: Int, _ height: Int) -> Plane {
            var result = plane, places = Plane(repeating: 0, count: width)
            let steps = vDSP.ramp(withInitialValue: Float(0), increment: 1, count: width)
            plane.withUnsafeBufferPointer { plane in shift.withUnsafeBufferPointer { shift in result.withUnsafeMutableBufferPointer { result in
                for y in 0..<height {
                    var low: Float = 0, high = Float(width) - 1.01
                    vDSP_vadd(steps, 1, shift.baseAddress! + y * width, 1, &places, 1, vDSP_Length(width))
                    vDSP_vclip(places, 1, &low, &high, &places, 1, vDSP_Length(width))
                    vDSP_vlint(plane.baseAddress! + y * width, places, 1, result.baseAddress! + y * width, 1, vDSP_Length(width), vDSP_Length(width))
                }
            } } }
            return result
        }
        func turned(_ plane: Plane, _ width: Int, _ height: Int) -> Plane {
            var result = plane
            vDSP_mtrans(plane, 1, &result, 1, vDSP_Length(width), vDSP_Length(height))
            return result
        }
        let across = along(plane, shift.x, width, height)
        return turned(along(turned(across, width, height), turned(shift.y, width, height), height, width), height, width)
    }

    // MARK: Planes

    /// Red, green, blue and how solid it is.
    private static func planes(_ image: CGImage) -> [Plane]? {
        let count = image.width * image.height
        guard let bytes = PictureMerge.bytes(image, CGRect(x: 0, y: 0, width: 1, height: 1), image.width, image.height) else { return nil }
        return (0..<4).map { part in
            var plane = Plane(repeating: 0, count: count)
            bytes.withUnsafeBufferPointer { vDSP_vfltu8($0.baseAddress! + part, 4, &plane, 1, vDSP_Length(count)) }
            return plane
        }
    }

    private static func run(_ plane: inout Plane, _ width: Int, _ height: Int, _ step: (inout vImage_Buffer, inout vImage_Buffer) -> vImage_Error) -> Bool {
        var result = Plane(repeating: 0, count: plane.count)
        let problem = plane.withUnsafeMutableBytes { from in
            result.withUnsafeMutableBytes { to in
                var source = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                var target = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                return step(&source, &target)
            }
        }
        plane = result
        return problem == kvImageNoError
    }

    static func smooth(_ plane: inout Plane, _ width: Int, _ height: Int, _ weights: [Float]) -> Bool {
        run(&plane, width, height) { vImageSepConvolve_PlanarF(&$0, &$1, nil, 0, 0, weights, UInt32(weights.count), weights, UInt32(weights.count), 0, 0, vImage_Flags(kvImageEdgeExtend)) }
    }

    private static func scaled(_ plane: Plane, _ width: Int, _ height: Int, _ newWidth: Int, _ newHeight: Int) -> Plane? {
        var from = plane, result = Plane(repeating: 0, count: newWidth * newHeight)
        let problem = from.withUnsafeMutableBytes { from in
            result.withUnsafeMutableBytes { to in
                var source = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                var target = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(newHeight), width: vImagePixelCount(newWidth), rowBytes: newWidth * 4)
                return vImageScale_PlanarF(&source, &target, nil, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return problem == kvImageNoError ? result : nil
    }

    // MARK: Masks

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
    static func blur(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageBoxConvolve_Planar8(&$0, &$1, nil, 0, 0, UInt32(side), UInt32(side), 0, vImage_Flags(kvImageEdgeExtend)) }
    }
    static func grow(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageMax_Planar8(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }
    }
    static func shrink(_ mask: inout [UInt8], _ width: Int, _ height: Int, _ side: Int) -> Bool {
        work(&mask, width, height) { vImageMin_Planar8(&$0, &$1, nil, 0, 0, vImagePixelCount(side), vImagePixelCount(side), 0) }
    }
}
