import AppKit

/// Where a mark goes that belongs to a line of text: an arrow comes from the
/// side where the picture is empty. Marks that are made together come from the
/// same side, as far as there is room.
struct MarkPlaces {
    /// Of the line that a mark points at.
    enum Side: CaseIterable { case right, left, below, above }

    /// Everything in points of the canvas, which counts from the bottom.
    private let room: CGRect, scale: CGFloat, gray: Gray?
    /// Marks that are there already.
    var taken: [CGRect]

    init(_ picture: CGImage, size: CGSize, scale: CGFloat, taken: [CGRect] = []) {
        (room, self.scale, self.taken, gray) = (CGRect(origin: .zero, size: size), scale, taken, Gray(picture, size: size))
    }

    /// The button that the text is on, or only the text.
    func things(at lines: [CGRect]) -> [(area: CGRect, isButton: Bool)] {
        lines.map { line in gray?.button(around: line).map { ($0, true) } ?? (line, false) }
    }

    /// `part` is only measured. Its ends go into the spaces between the words.
    func words(_ part: CGRect, of line: CGRect) -> CGRect {
        let left = part.minX - line.minX < 1 ? line.minX : gray?.space(near: part.minX, in: line)?.upperBound ?? part.minX
        let right = line.maxX - part.maxX < 1 ? line.maxX : gray?.space(near: part.maxX, in: line)?.lowerBound ?? part.maxX
        return right > left ? CGRect(x: left, y: part.minY, width: right - left, height: part.height) : part
    }

    /// Lines of one column get the same start and the same height. Reading them
    /// is a little different for each.
    func evened(_ lines: [CGRect]) -> [CGRect] {
        lines.map { line in
            let column = lines.filter { abs($0.minX - line.minX) < 4 * scale && max($0.height, line.height) < min($0.height, line.height) * 1.5 }
            let start = column.map(\.minX).min()!, height = column.map(\.height).max()!
            return CGRect(x: start, y: line.midY - height / 2, width: line.maxX - start, height: height)
        }
    }

    /// Short words of one column end where the longest does, so that what
    /// stands beside them is one column too. In a tight list also when that is
    /// far: beside a short name an arrow would run into the next row.
    private func columns(_ lines: [CGRect]) -> [CGRect] {
        lines.map { line in
            let column = lines.filter { abs($0.minX - line.minX) < 4 * scale }, ends = column.map(\.maxX), rows = column.map(\.midY).sorted()
            let isTight = rows.count > 2 && zip(rows, rows.dropFirst()).contains { $1 - $0 < 26 * scale }
            guard ends.max()! - ends.min()! <= (isTight ? 160 : 40) * scale else { return line }
            return CGRect(x: line.minX, y: line.minY, width: ends.max()! - line.minX, height: line.height)
        }
    }

    func arrows(to lines: [CGRect]) -> [(start: CGPoint, end: CGPoint)] {
        let gap = 5 * scale, kinds = [76, 56, 40, 26].map { (length: $0 * scale, thickness: 20 * scale) }
        return best(for: lines, Way.all(kinds, [.right, .left, .below, .above])).map { line, way in
            (point(way.side, of: line, gap + way.length), point(way.side, of: line, gap))
        }
    }

    /// Where words go that belong to a line, and how much is in the way there:
    /// from 0 on, for the worst of them.
    func notes(_ size: CGSize, gap: CGFloat, beside lines: [CGRect]) -> (places: [CGRect], cost: CGFloat) {
        let gap = gap * scale
        // `cost` looks a little further than an arrow is long.
        let all = [Side.right, .left, .below, .above].map { side in
            side == .left || side == .right ? Way(side: side, length: size.width + gap - 4 * scale, thickness: size.height) : Way(side: side, length: size.height + gap - 4 * scale, thickness: size.width)
        }
        let chosen = best(for: lines, all, staysTogether: true), places = chosen.map { line, way in
            let near = point(way.side, of: line, gap)
            return switch way.side {
            case .right: CGRect(x: near.x, y: near.y - size.height / 2, width: size.width, height: size.height)
            case .left: CGRect(x: near.x - size.width, y: near.y - size.height / 2, width: size.width, height: size.height)
            // Starts where the line starts, like the next row of it.
            case .below: CGRect(x: line.minX, y: line.minY - gap / 2 - size.height, width: size.width, height: size.height)
            case .above: CGRect(x: line.minX, y: line.maxY + gap / 2, width: size.width, height: size.height)
            }
        }
        return (places, chosen.map(\.1.cost).max() ?? 0)
    }

    /// Wide enough that its line goes past the corners. Around a line of text
    /// more of that is above and below, or it would run far into what is beside.
    func circle(around area: CGRect) -> CGRect {
        let tall: CGFloat = area.width > 3 * area.height ? 1.7 : 1.42, wide = 1 / (1 - 1 / (tall * tall)).squareRoot()
        return area.insetBy(dx: -area.width * (wide - 1) / 2 - scale, dy: -area.height * (tall - 1) / 2 - scale).intersection(room)
    }

    /// The circle, and what it points at. Where there is little room it is
    /// close to the text, or on its corner.
    func badges(on lines: [CGRect]) -> [(center: CGPoint, target: CGPoint, size: CGFloat)] {
        let gap = 3 * scale, kinds: [(length: CGFloat, thickness: CGFloat)] = [(48 * scale, 28 * scale), (28 * scale, 28 * scale), (20 * scale, 20 * scale)]
        let all = best(for: lines, Way.all(kinds, [.left, .right, .above, .below])), isCrowded = all.filter { $0.1.cost >= 0.3 }.count > max(1, lines.count / 5)
        return all.map { line, way in
            guard !isCrowded, way.cost < 0.3 else { return (CGPoint(x: line.minX - gap, y: line.maxY + gap), CGPoint(x: line.minX, y: line.maxY), 20 * scale) }
            return (point(way.side, of: line, gap + way.length - way.thickness / 2), point(way.side, of: line, gap), way.thickness)
        }
    }

    /// Where the letters stand. Reading gives a box that is sometimes lower.
    func foot(of line: CGRect) -> CGFloat? { gray?.foot(of: line) }

    /// Each side goes to the closest place where it cuts through nothing.
    func clean(_ part: CGRect) -> CGRect {
        guard let gray else { return part }
        func best(_ place: CGFloat, _ limit: CGFloat, _ isPlain: (CGFloat) -> Bool) -> CGFloat {
            guard abs(place - limit) > 1 else { return place }
            let steps = stride(from: 0, through: 24 * scale, by: scale / 2)
            return steps.lazy.flatMap { [place - $0, place + $0] }.first(where: isPlain) ?? place
        }
        let low = best(part.minY, room.minY) { gray.isPlain(from: CGPoint(x: part.minX, y: $0), to: CGPoint(x: part.maxX, y: $0)) }
        let high = best(part.maxY, room.maxY) { gray.isPlain(from: CGPoint(x: part.minX, y: $0), to: CGPoint(x: part.maxX, y: $0)) }
        let left = best(part.minX, room.minX) { gray.isPlain(from: CGPoint(x: $0, y: low), to: CGPoint(x: $0, y: high)) }
        let right = best(part.maxX, room.maxX) { gray.isPlain(from: CGPoint(x: $0, y: low), to: CGPoint(x: $0, y: high)) }
        return right - left > 4 && high - low > 4 ? CGRect(x: left, y: low, width: right - left, height: high - low).intersection(room) : part
    }

    /// Red in place of a white, gray or black that is lost on what is behind
    /// one of the marks: a white arrow on a white page.
    func seen(_ color: NSColor, at areas: [CGRect]) -> NSColor {
        guard let gray, let plain = color.usingColorSpace(.sRGB), plain.saturationComponent < 0.3, let own = color.usingColorSpace(.genericGamma22Gray) else { return color }
        return areas.contains { gray.share(of: Int(own.whiteComponent * 255), in: $0) > 0.5 } ? .systemRed : color
    }

    private func point(_ side: Side, of line: CGRect, _ distance: CGFloat) -> CGPoint {
        switch side {
        case .right: CGPoint(x: line.maxX + distance, y: line.midY)
        case .left: CGPoint(x: line.minX - distance, y: line.midY)
        case .above: CGPoint(x: line.midX, y: line.maxY + distance)
        case .below: CGPoint(x: line.midX, y: line.minY - distance)
        }
    }

    // MARK: - Which side

    private struct Way {
        let side: Side, length: CGFloat, thickness: CGFloat
        var cost: CGFloat = 0

        /// The best first.
        static func all(_ kinds: [(length: CGFloat, thickness: CGFloat)], _ sides: [Side]) -> [Way] {
            kinds.flatMap { kind in sides.map { Way(side: $0, length: kind.length, thickness: kind.thickness) } }
        }
    }

    /// In columns if there is room for that.
    private func best(for lines: [CGRect], _ all: [Way], staysTogether: Bool = false) -> [(CGRect, Way)] {
        // What has a circle or a box around it ends where that ends.
        let lines = lines.map { line in taken.filter { $0.contains(line) && $0.width < line.width * 3 && $0.height < line.height * 4 }.reduce(line) { $0.union($1) } }
        let even = columns(lines), own = ways(to: lines, all, staysTogether), inColumns = ways(to: even, all, staysTogether)
        func total(_ ways: [Way]) -> CGFloat { ways.reduce(0) { $0 + $1.cost } }
        return total(inColumns) <= total(own) + 0.1 * CGFloat(lines.count) ? Array(zip(even, inColumns)) : Array(zip(lines, own))
    }

    /// With `staysTogether` all of them are on one side, the one where the worst
    /// of them is best: one sign above and six beside look like a mistake.
    private func ways(to lines: [CGRect], _ all: [Way], _ staysTogether: Bool) -> [Way] {
        /// Lower is better. A longer one is nicer, but not on top of something.
        let costs = lines.map { line in
            all.enumerated().map { index, way in cost(of: way, to: line, among: lines) + 0.01 * CGFloat(index) }
        }
        func price(_ way: Int) -> CGFloat { costs.reduce(0) { $0 + $1[way] } + (staysTogether ? costs.map { $0[way] }.max() ?? 0 : 0) * CGFloat(lines.count) }
        guard let common = all.indices.min(by: { price($0) < price($1) }) else { return [] }
        let owns = costs.map { cost in all.indices.min { cost[$0] < cost[$1] }! }
        // One or two that have no room there go to another side. In a crowded
        // table that would be a mess, so there all of them stay on one side.
        let misfits = zip(costs, owns).filter { $0[common] > $0[$1] + 0.3 }.count, isCrowded = staysTogether || misfits * 3 > lines.count
        return zip(costs, owns).map { cost, own in
            let chosen = !isCrowded && cost[common] > cost[own] + 0.3 ? own : common
            var way = all[chosen]
            way.cost = cost[chosen]
            return way
        }
    }

    private func cost(of way: Way, to line: CGRect, among lines: [CGRect]) -> CGFloat {
        let near = point(way.side, of: line, 2 * scale), far = point(way.side, of: line, 5 * scale + way.length)
        let isFlat = way.side == .left || way.side == .right
        let area = CGRect(x: min(near.x, far.x), y: min(near.y, far.y), width: abs(far.x - near.x), height: abs(far.y - near.y))
            .insetBy(dx: isFlat ? 0 : -way.thickness / 2, dy: isFlat ? -way.thickness / 2 : 0)
        var cost = gray?.share(ofInkIn: area) ?? 0
        if !room.contains(area) { cost += 4 }
        if lines.contains(where: { $0 != line && $0.intersects(area) }) || taken.contains(where: area.intersects) { cost += 1 }
        return cost
    }

    /// Reading sometimes makes one line of two cells of a table. They are taken
    /// apart where the picture has a wide space. And each line starts and ends
    /// with its letters, not a little before. All in pixels, from the top.
    static func apart(_ lines: [RecognizedTextBlock], in picture: CGImage) -> [RecognizedTextBlock] {
        let size = CGSize(width: picture.width, height: picture.height)
        guard let gray = Gray(picture, size: size) else { return lines }
        return lines.flatMap { line -> [RecognizedTextBlock] in
            var box = line.bounds
            let words = line.text.indices.filter { line.text[$0] == " " }, step = size.width / CGFloat(gray.width)
            var spaces = gray.spaces(in: CGRect(x: box.minX, y: size.height - box.maxY, width: box.width, height: box.height))
            // All of it: letters in a color that is nearly the one behind them.
            guard spaces.reduce(0, { $0 + $1.upperBound - $1.lowerBound }) < box.width * 0.9 else { return [line] }
            if let last = spaces.last, last.upperBound > box.maxX - 1.5 * step { box.size.width = last.lowerBound - box.minX; spaces.removeLast() }
            if let first = spaces.first, first.lowerBound < box.minX + 1.5 * step { box = CGRect(x: first.upperBound, y: box.minY, width: box.maxX - first.upperBound, height: box.height); spaces.removeFirst() }
            let line = RecognizedTextBlock(text: line.text, bounds: box, confidence: line.confidence)
            guard !words.isEmpty else { return [line] }
            let wide = spaces.filter { $0.upperBound - $0.lowerBound > box.height * 0.6 }
            var pieces: [RecognizedTextBlock] = [], start = line.text.startIndex, left = box.minX
            func add(to end: String.Index, _ right: CGFloat) {
                let text = line.text[start..<end].trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { pieces.append(.init(text: text, bounds: CGRect(x: left, y: box.minY, width: right - left, height: box.height), confidence: line.confidence)) }
            }
            for space in wide {
                let middle = (space.lowerBound + space.upperBound) / 2
                func distance(_ word: String.Index) -> CGFloat { abs(line.place(of: line.text.startIndex..<word).maxX - middle) }
                guard let cut = words.filter({ $0 > start }).min(by: { distance($0) < distance($1) }), distance(cut) < box.height * 2.5 else { continue }
                add(to: cut, space.lowerBound)
                (start, left) = (cut, space.upperBound)
            }
            guard !pieces.isEmpty else { return [line] }
            add(to: line.text.endIndex, box.maxX)
            return pieces
        }
    }

    /// The picture, small and gray: enough to see where something is.
    private struct Gray {
        private let bytes: [UInt8], height: Int, size: CGSize
        let width: Int

        init?(_ picture: CGImage, size: CGSize) {
            let zoom = min(1, 1_600 / CGFloat(max(picture.width, picture.height)))
            let width = max(1, Int(CGFloat(picture.width) * zoom)), height = max(1, Int(CGFloat(picture.height) * zoom))
            var bytes = [UInt8](repeating: 255, count: width * height)
            let isDrawn = bytes.withUnsafeMutableBytes { place -> Bool in
                guard let context = CGContext(data: place.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard isDrawn else { return nil }
            (self.bytes, self.width, self.height, self.size) = (bytes, width, height, size)
        }

        private func value(_ x: CGFloat, _ y: CGFloat) -> Int? {
            let column = Int((x * CGFloat(width) / size.width).rounded(.down)), row = Int(((size.height - y) * CGFloat(height) / size.height).rounded(.down))
            return column >= 0 && column < width && row >= 0 && row < height ? Int(bytes[row * width + column]) : nil
        }

        /// Along a level or an upright line there is only one color.
        func isPlain(from start: CGPoint, to end: CGPoint) -> Bool {
            let step = size.width / CGFloat(width), count = Int(max(abs(end.x - start.x), abs(end.y - start.y)) / step)
            guard count > 0 else { return false }
            var own: Int?
            for index in 0...count {
                let way = CGFloat(index) / CGFloat(count)
                guard let next = value(start.x + (end.x - start.x) * way, start.y + (end.y - start.y) * way) else { continue }
                if let own, abs(next - own) > 8 { return false }
                own = own ?? next
            }
            return own != nil
        }

        /// Few letters go below the line that all of them stand on.
        func foot(of line: CGRect) -> CGFloat? {
            let step = size.width / CGFloat(width)
            guard line.height > 6 * step, let own = value(line.minX - step, line.midY) ?? value(line.maxX + step, line.midY) else { return nil }
            let rows = stride(from: line.minY - 2 * step, through: line.midY, by: step).map { y in
                (y: y, ink: stride(from: line.minX, through: line.maxX, by: step).reduce(0) { count, x in count + (value(x, y).map { abs($0 - own) > 40 } == true ? 1 : 0) })
            }
            guard let most = rows.map(\.ink).max(), most > 0 else { return nil }
            return rows.first { $0.ink * 2 >= most }.map { $0.y - step / 2 }
        }

        /// Everywhere in the line where nothing is written.
        func spaces(in line: CGRect) -> [ClosedRange<CGFloat>] {
            let step = size.width / CGFloat(width)
            guard let own = value(line.minX - step, line.midY) ?? value(line.maxX + step, line.midY) else { return [] }
            var all: [ClosedRange<CGFloat>] = [], start: CGFloat?
            for place in stride(from: line.minX, through: line.maxX, by: step) {
                if stride(from: line.minY + step, to: line.maxY - step, by: step).allSatisfy({ y in value(place, y).map { abs($0 - own) <= 24 } ?? true }) {
                    start = start ?? place
                } else if let from = start {
                    all.append(from...max(from, place - step))
                    start = nil
                }
            }
            return start.map { all + [$0...max($0, line.maxX)] } ?? all
        }

        /// The widest space between letters that is close to `x`.
        func space(near x: CGFloat, in line: CGRect) -> ClosedRange<CGFloat>? {
            spaces(in: line).compactMap { space in
                let from = max(space.lowerBound, x - line.height), to = min(space.upperBound, x + line.height)
                return from <= to ? from...to : nil
            }.max { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }
        }

        /// One color around the text, with four sides close to it. Not a row of
        /// a table: that has no side between its columns.
        func button(around line: CGRect) -> CGRect? {
            let step = size.width / CGFloat(width), tall = line.height
            /// How far the color of the start goes, in points.
            func way(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat, most: CGFloat) -> CGFloat? {
                guard let own = value(x, y) else { return nil }
                var far: CGFloat = 0
                while far <= most {
                    far += step
                    guard let next = value(x + dx * far, y + dy * far) else { return nil }
                    if abs(next - own) > 10 { return far }
                }
                return nil
            }
            func edge(_ x: CGFloat, up isUp: Bool) -> CGFloat? {
                isUp ? way(x, line.maxY + step, 0, 1, most: tall * 1.6).map { line.maxY + step + $0 } : way(x, line.minY - step, 0, -1, most: tall * 1.6).map { line.minY - step - $0 }
            }
            let columns = [0.1, 0.5, 0.9].map { line.minX + line.width * $0 }
            let tops = columns.compactMap { edge($0, up: true) }, bottoms = columns.compactMap { edge($0, up: false) }
            guard tops.count == 3, bottoms.count == 3, tops.max()! - tops.min()! <= tall * 0.2, bottoms.max()! - bottoms.min()! <= tall * 0.2 else { return nil }
            let top = tops[1], bottom = bottoms[1]
            /// Beside the text there can be an icon, so it also looks above and
            /// below it. With round ends the middle goes further than those.
            func side(_ x: CGFloat, _ way: (CGFloat, CGFloat) -> CGFloat?) -> CGFloat? {
                guard let high = way(x, (line.maxY + top) / 2), let low = way(x, (line.minY + bottom) / 2), abs(high - low) <= tall * 0.25 else { return nil }
                let middle = way(x, line.midY) ?? 0
                return middle - min(high, low) > (top - bottom) / 2 ? nil : max(high, low, middle)
            }
            guard let left = side(line.minX - step, { way($0, $1, -1, 0, most: tall * 6) }), let right = side(line.maxX + step, { way($0, $1, 1, 0, most: tall * 6) }) else { return nil }
            return CGRect(x: line.minX - step - left, y: bottom, width: line.width + 2 * step + left + right, height: top - bottom)
        }

        /// How often each gray is in it.
        private func counts(in area: CGRect) -> [Int]? {
            let x = CGFloat(width) / size.width, y = CGFloat(height) / size.height
            let columns = max(0, Int(area.minX * x))..<max(max(0, Int(area.minX * x)), min(width, Int(area.maxX * x)))
            let rows = max(0, Int((size.height - area.maxY) * y))..<max(max(0, Int((size.height - area.maxY) * y)), min(height, Int((size.height - area.minY) * y)))
            guard !columns.isEmpty, !rows.isEmpty else { return nil }
            var counts = [Int](repeating: 0, count: 256)
            for row in rows { for column in columns { counts[Int(bytes[row * width + column])] += 1 } }
            return counts
        }

        private func share(_ counts: [Int], near gray: Int, _ far: Int) -> CGFloat {
            CGFloat(counts[max(0, gray - far)...min(255, gray + far)].reduce(0, +)) / CGFloat(counts.reduce(0, +))
        }

        /// How much of it is not in its usual color, from 0 to 1.
        func share(ofInkIn area: CGRect) -> CGFloat {
            guard let counts = counts(in: area) else { return 1 }
            // Thin text is little ink, but as bad as a picture.
            return min(1, 4 * (1 - share(counts, near: counts.indices.max { counts[$0] < counts[$1] }!, 12)))
        }

        /// How much of it is nearly this gray, from 0 to 1.
        func share(of gray: Int, in area: CGRect) -> CGFloat { counts(in: area).map { share($0, near: min(255, max(0, gray)), 40) } ?? 0 }
    }
}
