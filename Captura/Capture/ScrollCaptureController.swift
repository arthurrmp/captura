import Accelerate
import AppKit
import ScreenCaptureKit
import SwiftUI

// MARK: - Stitcher (pure, testable)

/// Incrementally stitches frames of a scrolling region into one tall image.
///
/// Matching works on per-row "signatures": each frame is downsampled to
/// `buckets` grayscale columns at full row resolution. For a downward scroll
/// of `d` pixels, `current[y] ≈ previous[y + d]`, and `bestOffset` looks for
/// the one `d` where that is clearly true. Rows belonging to fixed bottom
/// chrome (sticky footers) are detected early, rows that stay identical
/// across scrolled pairs while carrying actual detail, and are excluded from
/// appended bands so they don't repeat.
struct ScrollStitcher {
    let width: Int
    let height: Int
    private let buckets = 32

    /// Everything joined so far. Every copy of the stitcher has the same one, so
    /// only the newest copy may go on.
    private var page: JoinedPage?
    private(set) var totalHeight = 0
    private(set) var failStreak = 0

    private var prevSignature: [[Float]]?
    /// The most rows that were different when the page moved. Less than the
    /// frame when a large part of it never moves, like a film above a list.
    private var movingRows: Int?
    /// The end of the last frame: all of it until it is known what stands still,
    /// then only the bar at the bottom. Mostly there is none.
    private var lastFrame: CGImage?

    // Frames are buffered until sticky-chrome detection locks, so fixed
    // footers never get baked into the first appended bands.
    private var pending: [(frame: CGImage, d: Int)] = []
    private var locked = false
    private var fixedMask: [Bool]?
    private var equalMask: [Bool]?
    private var candidateMask: [Bool]?
    private var candidateEqualMask: [Bool]?
    /// White beside a side column looks like a bar too, until the page moves
    /// further than what is above it. No bar is taller than this.
    private var barLimit = Int.max
    private var detectionPairs = 0
    private let detectionPairsNeeded = 2
    private let maxPendingFrames = 6

    /// Very tall captures cost memory by area: about 100 million pixels
    /// (400 MB) is where Macs with 8 GB start to struggle.
    private var maxTotalHeight: Int { min(30_000, 100_000_000 / max(width, 1)) }

    /// Rows of fixed bottom chrome (sticky footers). A trailing run of rows
    /// that stayed equal across scrolled pairs counts only when it contains
    /// detailed fixed rows, otherwise a blank page margin would qualify.
    var bottomSkip: Int {
        guard let equal = equalMask, let strong = fixedMask, barLimit > 0 else { return 0 }
        var run = 0
        var hasDetail = false
        for y in stride(from: height - 1, through: 0, by: -1) {
            if equal[y] {
                run += 1
                if strong[y] { hasDetail = true }
            } else {
                break
            }
        }
        return hasDetail ? min(run, barLimit) : 0
    }

    var isFull: Bool { totalHeight >= maxTotalHeight }

    /// Height including buffered frames, for live UI feedback.
    var estimatedHeight: Int {
        guard !pending.isEmpty else { return totalHeight }
        return totalHeight + height + pending.dropFirst().reduce(0) { $0 + $1.d }
    }

    enum AddResult: Equatable {
        case appended(rows: Int)
        case unchanged
        /// Part of what is already there: the page was scrolled back.
        case back(rows: Int)
        case noMatch
        case rejected
    }

    mutating func add(_ frame: CGImage) -> AddResult {
        guard frame.width == width, frame.height == height,
              let signature = Self.signatures(of: frame, buckets: buckets)
        else { return .rejected }

        guard let prev = prevSignature else {
            pending.append((frame, 0))
            prevSignature = signature
            lastFrame = frame
            return .appended(rows: height)
        }

        // Nothing moved: most of the time, while somebody reads.
        if signature == prev, height > 40 {
            failStreak = 0
            return .unchanged
        }
        guard let (d, score) = Self.bestOffset(prev: prev, cur: signature, isLost: failStreak > 0, movingRows: movingRows) else {
            failStreak += 1
            return .noMatch
        }
        failStreak = 0
        if d == 0 {
            // Something came in while the page stood still, like the next part
            // of a list. From here on it looks like this.
            if score > 0 { prevSignature = signature }
            return .unchanged
        }
        // The last good frame stays the one to go on from.
        if d < 0 { return .back(rows: -d) }
        // A bar shows only when the page moved some rows. Until it is known, the
        // first slow ones are counted together.
        if !locked, d < 8 { return .unchanged }

        if locked {
            appendLocked(frame: frame, d: d)
        } else {
            pending.append((frame, d))
            updateFixedDetection(prev: prev, cur: signature, d: d)
            if detectionPairs >= detectionPairsNeeded || pending.count >= maxPendingFrames {
                lock()
            }
        }
        if let first = signature.indices.first(where: { signature[$0] != prev[$0] }), let last = signature.indices.last(where: { signature[$0] != prev[$0] }) {
            movingRows = max(movingRows ?? 0, last - first)
        }
        prevSignature = signature
        lastFrame = locked ? bottomSkip > 0 ? Self.copyBand(of: frame, fromRow: height - bottomSkip, rows: bottomSkip) : nil : frame
        return .appended(rows: d)
    }

    /// Locks the fixed-row mask and flushes buffered frames into segments.
    private mutating func lock() {
        fixedMask = candidateMask
        equalMask = candidateEqualMask
        locked = true
        barLimit = highestBar(at: pending.map(\.d).max() ?? 0)
        let skip = bottomSkip
        for (index, entry) in pending.enumerated() {
            if index == 0 {
                appendCopy(of: entry.frame, fromRow: 0, rows: height - skip)
            } else if entry.d > 0 {
                let band = min(entry.d, height - skip)
                appendCopy(of: entry.frame, fromRow: height - skip - band, rows: band)
            }
        }
        pending.removeAll()
    }

    /// A page that moved by `d` is taller than that, see `bestOffset`. What is
    /// left of the frame is all that a bar can be.
    private func highestBar(at d: Int) -> Int { max(0, height - (d - 1) * 100 / 85) }

    /// Appends the new band, skipping fixed bottom chrome so it doesn't
    /// repeat mid-image; the final frame's strip is appended by `finish()`.
    private mutating func appendLocked(frame: CGImage, d: Int) {
        guard totalHeight < maxTotalHeight else { return }
        let bar = bottomSkip
        if highestBar(at: d) < bar, let last = lastFrame {
            // What was taken for a bar comes next on the page.
            barLimit = highestBar(at: d)
            appendCopy(of: last, fromRow: last.height - bar, rows: bar - bottomSkip)
        }
        let skip = bottomSkip
        let band = min(d, height - skip)
        guard band > 0 else { return }
        appendCopy(of: frame, fromRow: height - skip - band, rows: band)
    }

    /// Flushes any buffered frames, appends the fixed bottom strip once, and
    /// gives the final image: the page itself, not a copy.
    mutating func finish() -> CGImage? {
        if !locked { lock() }
        let skip = bottomSkip
        if skip > 0, let frame = lastFrame {
            appendCopy(of: frame, fromRow: frame.height - skip, rows: skip)
        }
        defer { page = nil }
        return page?.finished(rows: totalHeight)
    }

    private mutating func appendCopy(of frame: CGImage, fromRow: Int, rows: Int) {
        // The last step can go past the limit, and a bar comes after it.
        if page == nil { page = JoinedPage(width: width, most: maxTotalHeight + 4 * height) }
        guard rows > 0, let band = frame.cropping(to: CGRect(x: 0, y: fromRow, width: width, height: rows)), page?.put(band, at: totalHeight) == true else { return }
        totalHeight += rows
    }

    private mutating func updateFixedDetection(prev: [[Float]], cur: [[Float]], d: Int) {
        guard !locked, d >= 8 else { return }

        var strong = [Bool](repeating: false, count: height)
        var equal = [Bool](repeating: false, count: height)
        for y in 0..<height {
            // Fixed = same pixels at the same screen row despite scrolling.
            // "Strong" additionally requires detail, so uniform rows (which
            // match anything) can't establish fixed chrome on their own.
            var sad: Float = 0
            var minV: Float = .greatestFiniteMagnitude
            var maxV: Float = -.greatestFiniteMagnitude
            for b in 0..<buckets {
                sad += abs(cur[y][b] - prev[y][b])
                minV = min(minV, cur[y][b])
                maxV = max(maxV, cur[y][b])
            }
            equal[y] = (sad / Float(buckets)) < 1.0
            strong[y] = equal[y] && (maxV - minV) > 6
        }

        // A cursor or a clock changes one line of a bar. Changes in one line
        // after the other are a list where only the numbers differ.
        var lowest = 0, above = Int.max, changes = 0
        for y in stride(from: height - 1, to: 0, by: -1) {
            guard equal[y] else { break }
            guard (0..<buckets).contains(where: { abs((cur[y][$0] - cur[y - 1][$0]) - (prev[y][$0] - prev[y - 1][$0])) >= 3 }) else { continue }
            if changes == 0 { lowest = y }
            if above - y > 4 { changes += 1 }
            above = y
            if changes >= 5, lowest - y > 120 { equal[lowest] = false; break }
        }

        if let candidate = candidateMask {
            for y in 0..<height { strong[y] = strong[y] && candidate[y] }
        }
        if let candidateEqual = candidateEqualMask {
            for y in 0..<height { equal[y] = equal[y] && candidateEqual[y] }
        }
        candidateMask = strong
        candidateEqualMask = equal
        detectionPairs += 1
    }

    /// Scaled-down render of everything stitched so far, for the live preview.
    /// Bounded on both axes, and only what is new is made small, so the cost
    /// stays flat as the capture grows.
    /// Before the fixed-row mask locks nothing is joined yet, so the
    /// latest frame stands in and the preview is never blank mid-scroll.
    func composePreview(maxWidth: Int, maxHeight: Int) -> CGImage? {
        guard width > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        guard totalHeight > 0 else {
            guard let frame = lastFrame else { return nil }
            return Self.scaledCopy(of: frame, width: width, height: height, maxWidth: maxWidth, maxHeight: maxHeight)
        }
        guard let small = page?.small(rows: totalHeight, width: maxWidth) else { return nil }
        return Self.scaledCopy(of: small, width: width, height: totalHeight, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    /// `image` shows something that is `width` by `height`, perhaps smaller already.
    private static func scaledCopy(of image: CGImage, width: Int, height: Int, maxWidth: Int, maxHeight: Int) -> CGImage? {
        let scale = min(
            CGFloat(maxWidth) / CGFloat(max(width, 1)),
            CGFloat(maxHeight) / CGFloat(max(height, 1)),
            1
        )
        let w = max(1, Int((CGFloat(width) * scale).rounded()))
        let h = max(1, Int((CGFloat(height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: Signature math

    /// Downsamples to `buckets` grayscale columns, keeping full row resolution.
    static func signatures(of image: CGImage, buckets: Int) -> [[Float]]? {
        let h = image.height
        guard h > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: buckets, height: h,
            bitsPerComponent: 8, bytesPerRow: buckets,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: buckets, height: h))
        guard let data = ctx.data else { return nil }

        let ptr = data.bindMemory(to: UInt8.self, capacity: buckets * h)
        var rows = [[Float]](repeating: [Float](repeating: 0, count: buckets), count: h)
        for y in 0..<h {
            // Bitmap memory row 0 is the top scanline, already top-down,
            // matching CGImage row order.
            let src = y * buckets
            for b in 0..<buckets {
                rows[y][b] = Float(ptr[src + b])
            }
        }
        return rows
    }

    /// Edges of one frame, to be looked for in the other frame. Everything is
    /// in columns: `i` is the row plus `h` times the column.
    private struct Side {
        /// An edge: a `step` in brightness at `i`, and how much it counts.
        var edges: [(i: Int, step: Float, weight: Float)] = []
        /// The other frame: twice the same, or the range within a row of it.
        var low: [Float], high: [Float]
        /// Where a page that moved down by a row is over there: below or above.
        let direction: Int

        /// A few hundred edges tell as much as all of them.
        func thinned(to count: Int) -> Side {
            var side = self
            side.edges = stride(from: 0, to: edges.count, by: max(1, edges.count / count)).map { edges[$0] }
            return side
        }

        func loosened() -> Side {
            var side = self
            for i in 1..<(low.count - 1) {
                side.low[i] = min(low[i - 1], low[i], low[i + 1])
                side.high[i] = max(low[i - 1], low[i], low[i + 1])
            }
            return side
        }
    }

    /// Finds how many rows further down the page `cur` is than `prev`, less
    /// than 0 when it is further up, and the share that does not fit there.
    /// Nil when the page is lost: no place fits clearly better than the others.
    ///
    /// Most rows of a list, a chat or code are empty and fit anywhere. So only
    /// steps in brightness from one row to the next count, like the edges of
    /// letters, and only those that are not where they were before: bars and
    /// side columns stand still and say nothing about the page.
    ///
    /// Once the page is lost (`isLost`) it can be anywhere, also where it only
    /// looks much the same. So then the place must fit better still, and share
    /// half of what is seen: the way back leads past such a place.
    ///
    /// `movingRows` is how much of the frame moves with the page. When most of
    /// that changed at once, the page did not stand still.
    static func bestOffset(prev: [[Float]], cur: [[Float]], isLost: Bool = false, movingRows: Int? = nil) -> (d: Int, score: Float)? {
        let h = min(prev.count, cur.count)
        guard h > 40, let buckets = prev.first?.count else { return nil }

        func steps(_ rows: [[Float]]) -> [Float] {
            var steps = [Float](repeating: 0, count: h * buckets)
            for y in 1..<h { for b in 0..<buckets { steps[b * h + y] = rows[y][b] - rows[y - 1][b] } }
            return steps
        }
        let before = steps(prev), now = steps(cur)

        var came = Side(low: before, high: before, direction: 1), went = Side(low: now, high: now, direction: -1), stayed = came
        var inColumn = [Float](repeating: 0, count: buckets), movedInColumn = inColumn
        var filled = [Int](repeating: 0, count: h), changed = filled
        // Strong edges count more, but not without end: faint text counts too.
        func weight(_ step: Float) -> Float { min(abs(step), 12) }
        for i in 0..<(h * buckets) where before[i] != 0 || now[i] != 0 {
            let y = i % h, b = i / h, size = max(abs(before[i]), abs(now[i]))
            filled[y] += 1
            inColumn[b] += weight(size)
            guard abs(now[i] - before[i]) >= size / 2 else { stayed.edges.append((i, now[i], weight(now[i]))); continue }
            changed[y] += 1
            movedInColumn[b] += weight(size)
            if now[i] != 0 { came.edges.append((i, now[i], weight(now[i]))) }
            if before[i] != 0 { went.edges.append((i, before[i], weight(before[i]))) }
        }

        // One small thing alone on a white page, like a page number. Nothing
        // around it stands still, so it is the page that moved.
        if stayed.edges.isEmpty, let a = came.edges.first?.i, let b = went.edges.first?.i, abs(b - a) <= h * 85 / 100, came.edges.count == went.edges.count,
           (came.edges.map { $0.i % h }.max()! - came.edges.map { $0.i % h }.min()!) < h / 10,
           zip(came.edges, went.edges).allSatisfy({ $1.i - $0.i == b - a && abs($1.step - $0.step) < 2 }) { return (b - a, 0) }

        /// How many rows of a bar stand still there. It covers the page, so
        /// nothing is looked for in it. One or two changes in a few rows are a
        /// blinking cursor; in more rows they are a list with running numbers.
        func bar(_ rows: some Sequence<Int>) -> Int {
            var length = 0, blinking = 0, hasDetail = false
            for y in rows {
                if changed[y] > 0 { blinking += 1 }
                if changed[y] > 2 || blinking > 4 { break }
                length += 1
                hasDetail = hasDetail || filled[y] > 0
            }
            return hasDetail ? length : 0
        }
        let page = bar(0..<h)..<max(bar(0..<h), h - bar((0..<h).reversed()))
        guard !page.isEmpty, let first = changed.firstIndex(where: { $0 > 0 }), let last = changed.lastIndex(where: { $0 > 0 }) else { return (0, 0) }

        // A column counts by the root of what is in it, so that a film or a
        // small overview at the side cannot outvote the page.
        let roots = inColumn.map { max($0, 1).squareRoot() }
        func edges(of side: Side, in page: Range<Int>) -> Side {
            var side = side
            side.edges = side.edges.filter { page.contains($0.i % h) }.map { ($0.i, $0.step, $0.weight / roots[$0.i / h]) }
            return side
        }

        /// The place that fits much better than all others.
        func clearest(_ sides: [Side], in page: Range<Int>, tolerance: Float, limit: Float) -> (d: Int, score: Float)? {
            // A page that moved on by nearly all that is seen of it shares too
            // little to tell.
            let far = page.count * 85 / 100
            var sides = sides.map { $0.thinned(to: 800) }
            let scores = misfits(sides, h, page, far, tolerance)
            var places: [Int] = []
            for n in scores.indices.sorted(by: { scores[$0] < scores[$1] }) where places.allSatisfy({ abs($0 - (n - far)) > 3 }) {
                places.append(n - far)
                if places.count == 24 { break }
            }
            guard places.count > 1 else { return nil }
            // An edge that fits at all of these says nothing about which one it
            // is. In a list of equal lines only the running number does.
            for s in sides.indices {
                for e in sides[s].edges.indices {
                    let (i, step, _) = sides[s].edges[e], y = i % h
                    var seen = 1, fits = 0
                    for d in places where page.contains(y + sides[s].direction * d) {
                        let there = i + sides[s].direction * d
                        seen += 1
                        if max(sides[s].low[there] - step, step - sides[s].high[there]) < abs(step) * tolerance { fits += 1 }
                    }
                    sides[s].edges[e].weight *= 1 - Float(fits) / Float(seen)
                }
            }
            let better = misfits(sides, h, page, far, tolerance)
            places.sort { better[$0 + far] < better[$1 + far] }
            guard better[places[0] + far] < better[places[1] + far] * limit, !isLost || abs(places[0]) <= page.count / 2 else { return nil }
            let d = (max(-far, places[0] - 3)...min(far, places[0] + 3)).min { better[$0 + far] < better[$1 + far] }!
            return (d, better[d + far])
        }

        let moved = [edges(of: came, in: page), edges(of: went, in: page)], limit: Float = isLost ? 0.4 : 0.6
        if let found = clearest(moved, in: page, tolerance: 0.25, limit: limit) { return found }
        // Drawn a part of a pixel lower, an edge can be one row off.
        if let (d, score) = clearest(moved.map { $0.loosened() }, in: page, tolerance: 0.6, limit: 0.35) {
            if abs(d) <= 1 { return (0, 0) }
            let exact = misfits(moved.map { $0.thinned(to: 800) }, h, page, h, 0.25)
            return ((d - 1...d + 1).min { exact[$0 + h] < exact[$1 + h] }!, score)
        }
        // Moved on by ten lines, only the first digit of their numbers is not
        // where it was. Then the rest counts too.
        if let found = clearest(moved + [edges(of: stayed, in: page)], in: page, tolerance: 0.25, limit: limit), abs(found.d) > 3 { return found }

        // Or the page stands still, and only a part of it is different, like a
        // film. What is above and below that must not fit anywhere else: equal
        // lines do, and a side column says nothing about the page.
        let share = zip(movedInColumn, roots).reduce(0) { $0 + $1.0 / $1.1 } / roots.reduce(0, +), reach = last - first, moving = min(movingRows ?? h, h)
        guard share < 0.5, reach < moving * 3 / 10 else { return nil }
        if reach < moving / 10 { return (0, share) }
        var rest = edges(of: stayed, in: 0..<h)
        rest.edges = rest.edges.filter { movedInColumn[$0.i / h] > 0 && !(first - reach / 8...last + reach / 8).contains($0.i % h) }
            .map { ($0.i, $0.step, $0.weight * movedInColumn[$0.i / h] / inColumn[$0.i / h]) }
        return clearest([rest], in: 0..<h, tolerance: 0.25, limit: 0.38)?.d == 0 ? (0, share) : nil
    }

    /// The share that does not fit, for each offset from `-far` to `far`.
    private static func misfits(_ sides: [Side], _ h: Int, _ page: Range<Int>, _ far: Int, _ tolerance: Float) -> [Float] {
        // `sums` holds where a weight begins and ends, `wrong` half of it, more
        // or less: whole columns at once are many times faster.
        var sums = [Float](repeating: 0, count: 2 * far + 2), wrong = sums, total: Float = 0, count = 0
        let gap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * h), other = gap + h
        defer { gap.deallocate() }
        wrong.withUnsafeMutableBufferPointer { wrong in
            for side in sides {
                side.low.withUnsafeBufferPointer { low in side.high.withUnsafeBufferPointer { high in
                    for (i, step, weight) in side.edges {
                        let y = i % h, from = max(page.lowerBound, y - far), rows = min(page.upperBound, y + far + 1) - from
                        let n = vDSP_Length(rows), there = i - y + from, at = wrong.baseAddress! + far + (from - y) * side.direction
                        var less = -step, step = step, minus: Float = -1, limit = abs(step) * tolerance, half = weight / 2
                        vDSP_vsadd(low.baseAddress! + there, 1, &less, gap, 1, n)
                        vDSP_vsmsa(high.baseAddress! + there, 1, &minus, &step, other, 1, n)
                        vDSP_vmax(gap, 1, other, 1, gap, 1, n)
                        vDSP_vthrsc(gap, 1, &limit, &half, gap, 1, n)
                        vDSP_vadd(at, side.direction, gap, 1, at, side.direction, n)
                        let start = far + (side.direction > 0 ? from - y : y - from - rows + 1)
                        sums[start] += weight
                        sums[start + rows] -= weight
                        total += weight
                        count += 1
                    }
                } }
            }
        }
        // As if some more did not fit: a few edges alone prove little.
        let doubt = total * (0.03 + 16 / Float(max(count, 1)))
        var sum: Float = 0
        return (0...2 * far).map { n in
            sum += sums[n]
            return (doubt + wrong[n] + sum / 2) / (doubt + sum)
        }
    }

    /// Deep-copies `rows` rows starting at top-down row `fromRow` so the
    /// (large) source frame isn't retained by the crop.
    static func copyBand(of image: CGImage, fromRow: Int, rows: Int) -> CGImage? {
        guard rows > 0, fromRow >= 0, fromRow + rows <= image.height else { return nil }
        guard let cropped = image.cropping(to: CGRect(x: 0, y: fromRow, width: image.width, height: rows)),
              let ctx = CGContext(
                  data: nil, width: image.width, height: rows,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: ImageEncoder.sRGB,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: image.width, height: rows))
        return ctx.makeImage()
    }
}

// MARK: - The joined page

/// The rows of a page while it grows, each where it is in the finished picture.
///
/// A long page takes 400 MB. So it lies in a file, and macOS decides how much of
/// that is in memory. The file has no name: nobody can open it, and it is gone
/// with Captura, also after a crash. Where the disk is nearly full, it is memory
/// as usual.
private final class JoinedPage: @unchecked Sendable {
    /// Room is made in pieces of this many bytes.
    private static let piece = 16 << 20

    private let width: Int, rowBytes: Int, size: Int
    private let start: UnsafeMutableRawPointer
    private var file: Int32
    /// So much of it can be written.
    private var ready = 0

    init?(width: Int, most rows: Int) {
        self.width = width
        // As Core Graphics has it by itself.
        rowBytes = (width * 4 + 63) / 64 * 64
        size = (rowBytes * rows + Self.piece - 1) / Self.piece * Self.piece
        // Only addresses, so that every piece can follow the one before.
        guard size > 0, let start = mmap(nil, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0), start != MAP_FAILED else { return nil }
        self.start = start
        var name = Array(NSTemporaryDirectory().appending("captura-page-XXXXXX").utf8CString)
        file = mkstemp(&name)
        if file >= 0 { unlink(name) }
    }

    deinit {
        munmap(start, size)
        if file >= 0 { close(file) }
    }

    private func makeRoom(for bytes: Int) -> Bool {
        guard bytes <= size else { return false }
        while ready < bytes {
            let place = start + ready, all = PROT_READ | PROT_WRITE
            // The room on the disk is taken first: a full disk later on would
            // cost rows, or stop Captura.
            var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(Self.piece), fst_bytesalloc: 0)
            // Some of the disk stays free: the picture itself has to be saved too.
            var disk = statfs()
            let hasRoom = file >= 0 && fstatfs(file, &disk) == 0 && UInt64(disk.f_bavail) * UInt64(disk.f_bsize) > 2_000_000_000
            let isOnDisk = hasRoom && fcntl(file, F_PREALLOCATE, &room) == 0 && ftruncate(file, off_t(ready + Self.piece)) == 0
                && mmap(place, Self.piece, all, MAP_SHARED | MAP_FIXED, file, off_t(ready)) != MAP_FAILED
            if !isOnDisk {
                if file >= 0 { close(file) }
                file = -1
                guard mmap(place, Self.piece, all, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != MAP_FAILED else { return false }
            }
            ready += Self.piece
        }
        return true
    }

    /// Writes the rows of `band` from `row` on.
    func put(_ band: CGImage, at row: Int) -> Bool {
        guard makeRoom(for: (row + band.height) * rowBytes), let context = CGContext(
            data: start + row * rowBytes, width: width, height: band.height, bitsPerComponent: 8, bytesPerRow: rowBytes,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        context.draw(band, in: CGRect(x: 0, y: 0, width: width, height: band.height))
        return true
    }

    /// The first rows as a picture, which keeps the page as long as it needs it.
    /// Without an alpha channel, so nothing has to look for see-through pixels or
    /// copy the picture again afterwards.
    private func picture(rows: Int) -> CGImage? {
        guard rows > 0, rows * rowBytes <= ready, let provider = CGDataProvider(
            dataInfo: Unmanaged.passRetained(self).toOpaque(), data: start, size: rows * rowBytes,
            releaseData: { page, _, _ in page.map { Unmanaged<JoinedPage>.fromOpaque($0).release() } }
        ) else { return nil }
        return CGImage(
            width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: ImageEncoder.sRGB,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    func finished(rows: Int) -> CGImage? {
        strip = nil
        // What was not used of the last piece.
        if file >= 0 { ftruncate(file, off_t(rows * rowBytes)) }
        return picture(rows: rows)
    }

    // MARK: Small

    /// All of it at the width of the preview, and how many rows are in it. Only
    /// what is used of it takes memory.
    private var strip: (context: CGContext, width: Int, rows: Int)?

    func small(rows: Int, width most: Int) -> CGImage? {
        let small = min(most, width), scale = CGFloat(small) / CGFloat(width)
        if strip?.width != small {
            strip = CGContext(
                data: nil, width: small, height: max(1, Int(CGFloat(size / rowBytes) * scale)), bitsPerComponent: 8, bytesPerRow: 0,
                space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ).map { ($0, small, 0) }
        }
        guard let strip, let all = picture(rows: rows) else { return nil }
        let context = strip.context, height = CGFloat(context.height), end = min(height, (CGFloat(rows) * scale).rounded())
        // The last rows there had only a part of what belongs in them.
        let from = max(0, (CGFloat(strip.rows) * scale).rounded(.down) - 2), new = CGRect(x: 0, y: height - end, width: CGFloat(small), height: end - from)
        context.saveGState()
        context.clip(to: new)
        context.clear(new)
        context.interpolationQuality = .low
        context.draw(all, in: CGRect(x: 0, y: height - CGFloat(rows) * scale, width: CGFloat(small), height: CGFloat(rows) * scale))
        context.restoreGState()
        self.strip?.rows = rows
        return context.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(small), height: max(1, end)))
    }
}

// MARK: - Controller

/// Runs a scrolling capture session: the user picks a region, scrolls the
/// content underneath while frames are captured and stitched live, then
/// clicks Done (or the region border's chrome) to get one tall capture.
@MainActor
final class ScrollCaptureController {
    private(set) static var active: ScrollCaptureController?
    /// The app under the area, read when it was chosen: for the file name.
    private(set) static var source: String?

    private let region: SelectedRegion
    private let completion: (NSImage?) -> Void
    private let onStopped: ((NSImage) -> Void)?
    private let model = ScrollCaptureModel()

    private var borderWindow: NSWindow?
    private var controlPanel: NSPanel?
    private var previewPanel: NSPanel?
    private var holdsEscape = false
    /// Where the bar ends. Not read from the panel: it may already have grown.
    private var controlsRight: CGFloat?
    private var timer: Timer?
    private var autoScrollTimer: Timer?
    private var scroller: AutoScroller?
    private var failedPictures = 0
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var stitcher: ScrollStitcher?
    /// The frame that is being joined right now.
    private var joining: Task<(ScrollStitcher, ScrollStitcher.AddResult, CGImage?), Never>?
    private var pixelScale: CGFloat = 2
    private var capturing = false
    private var finished = false

    /// `completion` gets the finished picture, or nil when there is none.
    /// `onStopped` gets what was there when the person stopped with Escape: it
    /// belongs in Recents, and nothing should open. Only one of them is called.
    static func start(
        captureService: CaptureService, onStopped: ((NSImage) -> Void)? = nil, completion: @escaping (NSImage?) -> Void
    ) {
        guard active == nil else { return }
        captureService.selectRegion(afterFlash: false) { regionOrNil in
            // Selection phase is over (chosen or cancelled); the scroll
            // session has its own chrome, the mode picker would only overlap.
            CaptureModePicker.hide()
            guard let region = regionOrNil else {
                completion(nil)
                return
            }
            guard region.rect.width >= 120, region.rect.height >= 150 else {
                HUD.show(icon: "exclamationmark.triangle", "Choose a larger area to scroll")
                completion(nil)
                return
            }
            let controller = ScrollCaptureController(region: region, onStopped: onStopped, completion: completion)
            source = ScreenWindow.app(over: region)
            active = controller
            controller.begin()
        }
    }

    /// Starts directly on a given region (used by the --preview-scroll hook).
    /// `uiOnly` shows the border + control chrome without capturing, so the
    /// UI can be verified without Screen Recording permission.
    static func start(
        region: SelectedRegion, uiOnly: Bool = false, onStopped: ((NSImage) -> Void)? = nil, completion: @escaping (NSImage?) -> Void
    ) {
        guard active == nil else { return }
        let controller = ScrollCaptureController(region: region, onStopped: onStopped, completion: completion)
        active = controller
        if uiOnly {
            controller.showBorder()
            controller.showPreview()
            controller.showControls()
        } else {
            controller.begin()
        }
    }

    private init(region: SelectedRegion, onStopped: ((NSImage) -> Void)?, completion: @escaping (NSImage?) -> Void) {
        self.region = region
        self.onStopped = onStopped
        self.completion = completion
    }

    private func begin() {
        showBorder()
        showPreview()
        showControls()
        takeEscape()

        Task {
            do {
                let content = try await CaptureService.shareableContent()
                // No fallback: region.rect is display-local, another screen
                // would stitch the wrong content.
                guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
                    fail("Display not found")
                    return
                }
                guard !finished else { return }
                // Like a video: a notification in the middle would not match
                // the page, or stay in the picture.
                let filter = CaptureService.filter(display, in: content, video: true, hidesDesktopFiles: false)
                let scale = CGFloat(filter.pointPixelScale)
                let config = CaptureService.screenshotConfiguration()
                config.sourceRect = region.rect
                config.width = Int(region.rect.width * scale)
                config.height = Int(region.rect.height * scale)

                self.filter = filter
                self.config = config
                self.pixelScale = scale
                self.stitcher = ScrollStitcher(width: config.width, height: config.height)

                timer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.captureTick() }
                }
            } catch {
                cancel()
                AppState.current?.captureFailed(error)
            }
        }
    }

    private func captureTick() {
        guard !capturing, !finished, let filter, let config else { return }
        capturing = true
        scroller?.frameStarts()
        Task {
            defer { capturing = false }
            let frame: CGImage
            do { frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) } catch {
                // The display went away, or the permission.
                failedPictures += 1
                guard failedPictures == 10, !finished else { return }
                let isEmpty = !hasContent
                cancel()
                if isEmpty { AppState.current?.captureFailed(error) }
                return
            }
            failedPictures = 0
            await add(frame)
        }
    }

    private func add(_ frame: CGImage) async {
        guard !finished, let current = stitcher else { return }

        // Signature matching is heavy; keep it off the main thread so the
        // user's scrolling stays fluid. The live preview is rendered in the
        // same hop, and only when the frame actually added rows.
        let joining = Task.detached(priority: .userInitiated) { () -> (ScrollStitcher, ScrollStitcher.AddResult, CGImage?) in
            var stitcher = current
            let result = stitcher.add(frame)
            var preview: CGImage?
            if case .appended = result {
                preview = stitcher.composePreview(
                    maxWidth: Self.previewPixelWidth,
                    maxHeight: Self.previewPixelHeight
                )
            }
            return (stitcher, result, preview)
        }
        self.joining = joining
        let (updated, result, preview) = await joining.value

        guard !finished else { return }
        stitcher = updated
        model.capturedPoints = Int(CGFloat(updated.estimatedHeight) / pixelScale)
        if let preview {
            model.preview = NSImage(
                cgImage: preview,
                size: NSSize(width: preview.width, height: preview.height)
            )
        }
        if updated.isFull { return finish(saying: Self.fullMessage) }
        follow(result, isLost: updated.failStreak >= 3)
    }

    /// Says in the bar how it goes, and lets the automatic scrolling go on.
    private func follow(_ result: ScrollStitcher.AddResult, isLost: Bool) {
        guard model.autoScrolling else {
            // The last words of the automatic scrolling stay until the page
            // matches again.
            if isLost, model.line != .stopped { model.line = .lost }
            if result != .noMatch, result != .rejected { model.line = .scroll }
            return
        }
        guard pointerIsInside else { return }
        switch scroller?.frameEnded(result) {
        case .endOfPage: finish(saying: Self.endMessage)
        case .lost:
            stopAutoScroll()
            model.line = .stopped
        case nil:
            model.line = scroller?.isSearching == true ? .goingBack : scroller?.isWaiting == true ? .waiting : .scrolling
        }
    }

    static let fullMessage: LocalizedStringResource = "This is as long as one picture can be."
    static let endMessage: LocalizedStringResource = "End of the page."
    static let stoppedMessage: LocalizedStringResource = "Stopped. The picture is in Recents."

    // MARK: - Auto-scroll (requires Accessibility)

    func toggleAutoScroll() {
        if model.autoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    private func startAutoScroll() {
        guard ScreenPermissions.accessibilityTrusted else {
            ScreenPermissions.requestAccessibility()
            HUD.show(icon: "accessibility", "Allow Accessibility, then press Scroll for me again")
            return
        }
        scroller = AutoScroller(height: region.rect.height)
        model.autoScrolling = true
        model.line = .scrolling
        // Park the pointer inside the region so scroll events land on it.
        warpPointerIntoRegion()
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autoScrollTick() }
        }
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        scroller = nil
        model.autoScrolling = false
        model.line = .scroll
    }

    private var pointerIsInside: Bool { region.cocoaRect.contains(NSEvent.mouseLocation) }

    private func autoScrollTick() {
        guard !finished else {
            stopAutoScroll()
            return
        }
        // Moving the pointer out of the region pauses scrolling, so the
        // Done/Cancel buttons stay reachable; moving back resumes.
        guard pointerIsInside else {
            model.line = .paused
            return
        }
        if model.line == .paused { model.line = .scrolling }
        guard let points = scroller?.tick(), points != 0 else { return }
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-points), wheel2: 0, wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func warpPointerIntoRegion() {
        let cocoa = region.cocoaRect
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: cocoa.midX, y: primaryMaxY - cocoa.midY))
    }

    // MARK: - Ending

    /// More than the first frame: something a person would miss.
    private var hasContent: Bool { stitcher.map { $0.estimatedHeight > $0.height } ?? false }

    /// Done. `message` says why, when nobody pressed Done.
    func finish(saying message: LocalizedStringResource? = nil) {
        end { [completion] picture in
            completion(picture)
            if let message { HUD.show(icon: "arrow.up.and.down.text.horizontal", message, duration: 3.5) }
        }
    }

    /// Escape, or the cross. One key must not throw minutes of scrolling away,
    /// so what is there goes to Recents.
    func cancel() {
        guard hasContent, let onStopped else {
            stitcher = nil
            return end(completion)
        }
        end { [completion] picture in
            guard let picture else { return completion(nil) }
            onStopped(picture)
            HUD.show(icon: "clock.arrow.circlepath", Self.stoppedMessage, duration: 3)
        }
    }

    private func end(_ then: @escaping (NSImage?) -> Void) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        stopAutoScroll()
        tearDownUI()
        guard let current = stitcher else {
            Self.active = nil
            return then(nil)
        }
        stitcher = nil

        Task { [joining] in
            // It reads the same pieces that are freed below.
            _ = await joining?.value
            let composed = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                var stitcher = current
                // Already in its final form, so this gives the same picture back.
                return stitcher.finish().map(ImageEncoder.normalized)
            }.value
            Self.active = nil
            then(composed.map {
                NSImage(cgImage: $0, size: NSSize(width: CGFloat($0.width) / pixelScale, height: CGFloat($0.height) / pixelScale))
            })
        }
    }

    private func fail(_ message: LocalizedStringResource) {
        HUD.show(icon: "exclamationmark.triangle", message)
        cancel()
    }

    // MARK: UI

    private func showBorder() {
        let frame = region.cocoaRect.insetBy(dx: -7, dy: -7)
        let window = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ScrollBorderView())
        window.orderFrontRegardless()
        borderWindow = window
    }

    // Preview render budget, in pixels. Capping both axes keeps the per-tick
    // cost flat no matter how tall the capture grows.
    nonisolated private static let previewPixelWidth = 340
    nonisolated private static let previewPixelHeight = 1400

    fileprivate static let shadowRoom: CGFloat = 10
    /// Taller glass has a wider shadow. This panel lets clicks through, so its
    /// room may lie over the page.
    fileprivate static let previewShadowRoom: CGFloat = 44

    /// Live preview of the stitched image, parked beside the region (right when
    /// there is room, left otherwise) so it never covers the content being
    /// scrolled. Click-through: the region and the control panel stay usable.
    private func showPreview() {
        let regionRect = region.cocoaRect
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? regionRect.insetBy(dx: -200, dy: -200)

        let imageWidth: CGFloat = 172
        // With its edges and the line of text, as tall as the frame.
        let imageHeight = min(max(regionRect.height - 38, 240), 560)
        let view = ScrollPreviewPanel(model: model, imageWidth: imageWidth, imageHeight: imageHeight)
        let hosting = NSHostingView(rootView: view)
        hosting.setFrameSize(hosting.fittingSize)
        // What can be seen, without the room for the shadow.
        let room = Self.previewShadowRoom
        let size = NSSize(width: hosting.frame.width - 2 * room, height: hosting.frame.height - 2 * room)

        let panel = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting

        var origin = NSPoint(
            x: regionRect.maxX + 20,
            y: regionRect.midY - size.height / 2
        )
        if origin.x + size.width > bounds.maxX - 8 {
            origin.x = regionRect.minX - size.width - 20
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        origin.y = max(bounds.minY + 8, min(origin.y, bounds.maxY - size.height - 8))
        panel.setFrameOrigin(NSPoint(x: origin.x - room, y: origin.y - room))
        panel.orderFrontRegardless()
        previewPanel = panel
    }

    private func showControls() {
        let view = ScrollControlPanel(
            model: model,
            onToggleAuto: { [weak self] in self?.toggleAutoScroll() },
            onDone: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.cancel() },
            // Not from inside the layout pass that reported the size.
            onResize: { [weak self] size in DispatchQueue.main.async { self?.placeControls(size) } }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        hosting.setFrameSize(hosting.fittingSize)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting

        controlPanel = panel
        placeControls(hosting.fittingSize)
        panel.orderFrontRegardless()
    }

    /// Below the region when there's room, above it otherwise; clamped to the
    /// screen that hosts the region. The words change later; Done stays where
    /// it is.
    private func placeControls(_ size: CGSize) {
        guard let panel = controlPanel, size.width > 1, size.height > 1 else { return }
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? region.cocoaRect.insetBy(dx: -100, dy: -100)
        let right = controlsRight ?? region.cocoaRect.midX + size.width / 2
        var origin = NSPoint(
            x: right - size.width,
            y: region.cocoaRect.minY - size.height - 20 + Self.shadowRoom
        )
        if origin.y < bounds.minY + 8 {
            origin.y = region.cocoaRect.maxY + 20 - Self.shadowRoom
        }
        if origin.y + size.height > bounds.maxY - 8 {
            origin.y = region.cocoaRect.minY + 16
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        if controlsRight == nil { controlsRight = origin.x + size.width }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    /// Escape stops the session like every other capture. The person is in
    /// another app while scrolling, so the key is taken from there.
    private func takeEscape() {
        holdsEscape = true
        EscapeKey.take { [weak self] in self?.cancel() }
    }

    #if DEBUG
    /// A session with made-up pictures, for the gallery. Escape is only taken
    /// when asked: it belongs to the person at this Mac.
    func testAdd(_ frame: CGImage) async {
        if stitcher == nil { stitcher = ScrollStitcher(width: frame.width, height: frame.height) }
        await add(frame)
    }
    func testEscape() { takeEscape() }
    func testLine(_ index: Int) -> String? {
        guard ScrollCaptureModel.Line.allCases.indices.contains(index) else { return nil }
        model.line = ScrollCaptureModel.Line.allCases[index]
        model.autoScrolling = [.scrolling, .paused, .waiting, .goingBack].contains(model.line)
        return "\(model.line)"
    }
    #endif

    private func tearDownUI() {
        if holdsEscape { EscapeKey.release() }
        holdsEscape = false
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlPanel?.orderOut(nil)
        controlPanel = nil
        previewPanel?.orderOut(nil)
        previewPanel = nil
    }
}

@MainActor
private final class ScrollCaptureModel: ObservableObject {
    @Published var capturedPoints = 0
    @Published var line = Line.scroll
    @Published var autoScrolling = false
    @Published var preview: NSImage?

    /// The one line of words in the bar.
    enum Line: CaseIterable {
        case scroll, scrolling, paused, waiting, goingBack, lost, stopped

        var words: LocalizedStringResource {
            switch self {
            case .scroll: "Scroll down the page"
            case .scrolling: "Scrolling, move the pointer away to pause"
            case .paused: "Paused, move the pointer back to go on"
            case .waiting: "Waiting for the page"
            case .goingBack: "Lost the page, going back a little"
            case .lost: "Lost the page, scroll back a little"
            case .stopped: "The page stopped matching here. Everything above is saved."
            }
        }

        var isWarning: Bool { [.goingBack, .lost, .stopped].contains(self) }
    }
}

private struct ScrollBorderView: View {
    var body: some View {
        AreaFrame()
    }
}

private struct ScrollPreviewPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let imageWidth: CGFloat
    let imageHeight: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: Design.Radius.panel - 6, style: .continuous)
                    .fill(.white.opacity(0.07))

                if let preview = model.preview {
                    // Scaled to fit, so the whole capture stays visible and
                    // shrinks as it grows; bottom-anchored, so newly stitched
                    // rows arrive where the eye already is.
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .clipShape(.rect(cornerRadius: Design.Radius.panel - 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Design.Radius.panel - 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(4)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.up.and.down.text.horizontal")
                            .font(.system(size: 18, weight: .light))
                        Text("Your page grows\nhere as you scroll")
                            .font(.system(size: 12, weight: .medium))
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(width: imageWidth, height: imageHeight)
            .animation(Design.reducesMotion ? nil : .easeOut(duration: 0.18), value: model.capturedPoints)

            Text(model.capturedPoints == 0 ? "Nothing yet" : "\(model.capturedPoints) points tall")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding([.horizontal, .top], 6)
        .padding(.bottom, 9)
        .floatingPanel()
        // Room for the shadow of the glass, or the panel cuts it square.
        .padding(ScrollCaptureController.previewShadowRoom)
        .fixedSize()
    }
}

private struct ScrollControlPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let onToggleAuto: () -> Void
    let onDone: () -> Void
    let onCancel: () -> Void
    let onResize: (CGSize) -> Void

    var body: some View {
        HStack(spacing: 10) {
            BarIcon(icon: "xmark", label: "Cancel", keys: "Esc", action: onCancel)
            HStack(spacing: 7) {
                if model.line.isWarning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white)
                }
                Text(model.line.words)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.trailing, 6)

            Button(action: onToggleAuto) {
                Label(model.autoScrolling ? "Pause" : "Scroll for me", systemImage: model.autoScrolling ? "pause.fill" : "arrow.down")
            }
            .buttonStyle(.ink(.plain, height: Bar.control))
            .hint(model.autoScrolling ? "Pause" : ScreenPermissions.accessibilityTrusted ? "Captura scrolls the page for you" : "Captura scrolls the page for you. macOS asks for Accessibility first")

            Button("Done", action: onDone)
                .buttonStyle(.ink(.filled, height: Bar.control))
                .hint("Finish the picture")
        }
        .padding(Bar.padding)
        .floatingBar()
        // Room for the shadow of the glass, or the panel cuts it square.
        .padding(ScrollCaptureController.shadowRoom)
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size) { onResize($0) }
    }
}
