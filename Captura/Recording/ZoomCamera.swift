import CoreGraphics
import Foundation

/// Which part of a recording is shown at each moment, from 0 to 1 over the
/// picture, from the top left.
///
/// Clicks decide when it goes closer, and the pointer where it looks then: the
/// view goes along with the pointer, slower than the hand and without corners.
/// It knows the whole recording, so it is never late and need not hurry. Every
/// other rule here is there to keep it calm.
struct ZoomCamera: Equatable, Sendable {
    /// `side` is how much of the picture is shown then: 1 is all of it.
    struct Step: Equatable, Sendable { var time: Double, side: Double, length: Double }

    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// In order. Before the first one everything is shown.
    private(set) var steps: [Step] = []
    /// Where it looks, for each time it is close. 0 is the left or upper edge of
    /// the picture, 1 the other one, so the view never leaves the picture.
    private var walks: [Walk] = []

    private struct Walk: Equatable, Sendable {
        static let rate = 30.0
        var start: Double
        var x: [Double], y: [Double]

        func place(at time: Double) -> (x: Double, y: Double) {
            let at = min(max((time - start) * Self.rate, 0), Double(x.count - 1)), low = Int(at), high = min(low + 1, x.count - 1), share = at - Double(low)
            return (x[low] + (x[high] - x[low]) * share, y[low] + (y[high] - y[low]) * share)
        }
    }

    init() {}

    static func ease(_ value: Double) -> Double {
        let x = min(max(value, 0), 1), u = 1 - pow(1 - x, 1.5)
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    private func side(at time: Double) -> Double {
        var now = 1.0
        for step in steps {
            guard step.time < time else { break }
            now += (step.side - now) * Self.ease((time - step.time) / step.length)
        }
        return now
    }

    func view(at time: Double) -> CGRect {
        let side = side(at: time)
        guard side < 1, let walk = walks.last(where: { $0.start <= time }) ?? walks.first else { return Self.whole }
        let place = walk.place(at: time)
        return CGRect(x: place.x * (1 - side), y: place.y * (1 - side), width: side, height: side)
    }

    /// Something is different than one picture before.
    func isMoving(at time: Double) -> Bool {
        let now = view(at: time), before = view(at: time - 1.0 / 60)
        return max(abs(now.minX - before.minX), abs(now.minY - before.minY), abs(now.width - before.width)) > 1e-4
    }

    /// Seconds in which it moves.
    var movingLength: Double {
        steps.reduce(0) { $0 + $1.length } + walks.reduce(0) { sum, walk in
            sum + Double(zip(walk.x.indices.dropFirst(), walk.x.indices).count { max(abs(walk.x[$0] - walk.x[$1]), abs(walk.y[$0] - walk.y[$1])) > 1e-3 }) / Walk.rate
        }
    }

    #if DEBUG
    /// To these views, at these times.
    init(_ moves: [(view: CGRect, time: Double, length: Double)]) {
        steps = moves.map { Step(time: $0.time, side: $0.view.width, length: $0.length) }
        walks = moves.filter { $0.view.width < 1 }.map { Walk(start: $0.time, x: [$0.view.minX / (1 - $0.view.width)], y: [$0.view.minY / (1 - $0.view.height)]) }
    }
    #endif

    /// The next moment at which it has come close, or the first one.
    func arrival(after time: Double) -> Double? {
        let close = steps.filter { $0.side < 1 }
        return (close.first { $0.time > time } ?? close.first).map { $0.time + $0.length }
    }
}

// MARK: - From clicks and the pointer to a view

extension ZoomCamera {
    /// Something a person put on the picture. While it is there, all of it is
    /// in the view.
    struct Guest: Sendable { var box: CGRect, start: Double, end: Double }

    /// How close it goes when nobody chose, and what can be chosen.
    static let usual = 1.75, choices = 1.25...2.5
    /// Less than this is not worth moving for.
    static let least = 1.2

    /// Seconds. It starts before the click, so that it is there when it happens.
    private static let lead = 0.8, moveIn = 1.2, moveOut = 1.5
    /// How long it stays after a click, and after the last key.
    private static let hold = 2.2, holdAfterKeys = 1.2
    /// It only goes back when the whole picture then has a quiet moment, and when
    /// the pointer has come to rest: two movements at once are restless. It waits
    /// so long for that.
    private static let rest = 2.5, restAtEnd = 1.0, quiet = 1.2, patience = 3.0
    private static let earliest = 0.5, still = 1.2
    /// The pointer moves the view more than its own way, so it is nearer to the
    /// middle than on the screen, and small moves not at all.
    private static let pull = 1.3, calm = 0.05
    /// Seconds over which a move is spread. And so much later than the hand: a page
    /// that slides away under a pointer that rests looks like a mistake.
    private static let softness = 0.34, behind = 0.15
    /// Widths of the view, in a second. Faster makes people dizzy: then it stays
    /// further away. Who wants to be very close gets a little more of it.
    private static func fastest(_ most: Double) -> Double { 1.3 + max(0, most - usual) }
    /// The pointer stays this far from the edge of the view.
    private static let margin = 0.07

    /// How close it may go. Somebody has to see where they are, and a pixel of the
    /// film cannot be stretched without end.
    static func most(points: CGSize, film: CGSize, file: CGSize, wish: Double = usual) -> Double {
        min(wish, points.width / 520, points.height / 330, 2.2 * film.width / max(file.width, 1))
    }

    /// `length` is when the video ends, and `from` when it begins, if it is cut.
    /// Marks never start a zoom. Where one would be cut off, the view waits for
    /// it, or does not go as close.
    init(_ activity: RecordingActivity, from: Double = 0, length: Double, most: Double, keeping guests: [Guest] = []) {
        guard most >= Self.least else { return }
        typealias Item = RecordingActivity.Item
        let pointer = Pointer(activity)
        func leaves(_ click: Item) -> Double {
            let first = max(click.end + Self.hold, (click.typed ?? -.infinity) + Self.holdAfterKeys)
            return stride(from: first, to: first + Self.patience, by: 0.1).first { pointer.rests(from: $0 - Self.quiet, to: $0) } ?? first + Self.patience
        }
        func goesBack(_ until: Double, _ next: Item?) -> Bool {
            if let next { return next.start - Self.lead - until >= Self.moveOut + Self.rest }
            return length - until >= Self.moveOut + Self.restAtEnd
        }
        // Clicks with no quiet moment in between are one time that it is close.
        var times: [(clicks: [Item], until: Double)] = []
        for click in activity.items where click.start >= from && click.start < length {
            if let last = times.last, !goesBack(last.until, click) {
                times[times.count - 1] = (last.clicks + [click], max(last.until, leaves(click)))
            } else { times.append(([click], leaves(click))) }
        }
        for (index, time) in times.enumerated() {
            let start = max(from + Self.earliest, time.clicks[0].start - Self.lead, steps.last.map { $0.time + $0.length } ?? 0)
            guard length - (start + Self.lead) >= Self.still else { continue }
            let back = goesBack(time.until, index + 1 < times.count ? times[index + 1].clicks[0] : nil) ? max(time.until, start + Self.lead + Self.still) : nil
            let new = [Step(time: start, side: 0, length: Self.moveIn)] + (back.map { [Step(time: $0, side: 1, length: Self.moveOut)] } ?? [])
            guard let (side, walk) = Self.walk(new, end: back.map { $0 + Self.moveOut } ?? length, pointer, time.clicks, guests, most: most) else { continue }
            steps += new.map { $0.side == 1 ? $0 : Step(time: $0.time, side: side, length: $0.length) }
            walks.append(walk)
        }
    }

    /// As close as it can go without hurrying, and the way it looks meanwhile.
    private static func walk(_ steps: [Step], end: Double, _ pointer: Pointer, _ clicks: [RecordingActivity.Item], _ guests: [Guest], most: Double) -> (Double, Walk)? {
        let start = steps[0].time, count = max(2, Int(((end - start) * Walk.rate).rounded(.up)) + 1)
        func time(_ index: Int) -> Double { start + Double(index) / Walk.rate }
        let spots = (0..<count).map { pointer.place(at: time($0)) }
        // All of a mark has to fit.
        let here = guests.compactMap { guest -> Guest? in
            let box = guest.box.intersection(whole)
            return box.isNull || guest.end < start || guest.start > end ? nil : Guest(box: box, start: guest.start, end: guest.end)
        }
        var side = max(1 / most, here.map { max($0.box.width, $0.box.height) / 0.96 }.max() ?? 0)
        while side <= 1 / least + 1e-9 {
            var camera = ZoomCamera()
            camera.steps = steps.map { $0.side == 1 ? $0 : Step(time: $0.time, side: side, length: $0.length) }
            let sides = (0..<count).map { camera.side(at: time($0)) }
            func along(_ value: (CGPoint) -> Double, _ low: (CGRect) -> Double, _ high: (CGRect) -> Double) -> [Double] {
                var limits = Array(repeating: 0.0...1.0, count: count)
                // What has to be in the view for a while: from a little before to
                // a little after, because the view cannot jump there.
                func keep(_ from: Double, _ to: Double, _ box: (low: Double, high: Double), _ edge: Double, around: Double = 0.32) {
                    let first = max(0, Int(((from - start - around) * Walk.rate).rounded(.down))), last = min(count - 1, Int(((to - start + around) * Walk.rate).rounded(.up)))
                    guard first <= last else { return }
                    for index in first...last where sides[index] < 0.999 {
                        let free = 1 - sides[index], edge = edge * sides[index], old = limits[index]
                        let least = min(max((box.high + edge - sides[index]) / free, 0), 1), most = min(max((box.low - edge) / free, 0), 1)
                        // Who came first wins.
                        let low = min(max(least, old.lowerBound), old.upperBound)
                        limits[index] = low...max(low, min(max(most, old.lowerBound), old.upperBound))
                    }
                }
                for guest in here { keep(guest.start, guest.end, (low(guest.box), high(guest.box)), 0) }
                for click in clicks {
                    let spot = pointer.place(at: click.start), end = pointer.place(at: click.end)
                    keep(click.start, click.start, (value(spot), value(spot)), margin)
                    keep(click.end, max(click.end, click.typed ?? 0), (value(end), value(end)), margin)
                }
                // And the pointer, except while it flies: nobody sees it then.
                for index in 1..<count where abs(value(spots[index]) - value(spots[index - 1])) * Walk.rate < 0.8 {
                    keep(time(index), time(index), (value(spots[index]), value(spots[index])), margin / 2, around: 0)
                }
                // It waits while the pointer only trembles.
                var rests = 0.5
                let wish = spots.indices.map { index in
                    let spot = pointer.place(at: time(index) - behind)
                    let goal = min(max(0.5 + (value(spot) - 0.5) * pull, 0), 1)
                    rests = index == 0 ? goal : min(max(rests, goal - calm), goal + calm)
                    return rests
                }
                var way = Self.soft(wish, softness)
                // Into the limits, and soft again, less and less: so it bends early
                // instead of turning a corner.
                for seconds in [0.2, 0.17, 0.15, 0.13, 0.12, 0.11] {
                    way = Self.soft(zip(way, limits).map { min(max($0, $1.lowerBound), $1.upperBound) }, seconds)
                }
                return way
            }
            let walk = Walk(start: start, x: along({ $0.x }, { $0.minX }, { $0.maxX }), y: along({ $0.y }, { $0.minY }, { $0.maxY }))
            // How fast the picture passes by.
            let speed = (1..<count).map { index in
                let free = 1 - sides[index]
                return hypot(walk.x[index] - walk.x[index - 1], walk.y[index] - walk.y[index - 1]) * free * Walk.rate / sides[index]
            }.max() ?? 0
            camera.walks = [walk]
            // Nothing that matters is cut off.
            let isWhole = clicks.allSatisfy { click in
                let spot = pointer.place(at: click.start)
                return camera.view(at: click.start).insetBy(dx: -0.01, dy: -0.01).contains(spot)
            } && here.allSatisfy { guest in
                stride(from: max(guest.start, start), through: min(guest.end, end), by: 0.1).allSatisfy { camera.view(at: $0).insetBy(dx: -2e-3, dy: -2e-3).contains(guest.box) }
            }
            if speed <= fastest(most), isWhole { return (side, walk) }
            side = side == 1 / least ? 2 : min(side * 1.12, 1 / least)
        }
        return nil
    }

    /// Every value mixed with the ones around it. It looks as far ahead as back,
    /// so it is never late.
    private static func soft(_ values: [Double], _ seconds: Double) -> [Double] {
        let width = seconds * Walk.rate, reach = Int((width * 2.6).rounded(.up))
        let bell = (0...reach).map { exp(-Double($0 * $0) / (2 * width * width)) }, sum = bell[0] + 2 * bell.dropFirst().reduce(0, +)
        return values.withUnsafeBufferPointer { values in
            values.indices.map { index in
                var mixed = values[index] * bell[0]
                for step in 1...reach { mixed += (values[max(0, index - step)] + values[min(values.count - 1, index + step)]) * bell[step] }
                return mixed / sum
            }
        }
    }

    /// Where the pointer was at any moment.
    private struct Pointer {
        private var spots: [RecordingActivity.Spot]

        init(_ activity: RecordingActivity) {
            spots = activity.path
            guard spots.isEmpty else { return }
            // An older recording only knows its clicks: from one to the next in a
            // straight line, just before it.
            for item in activity.items {
                let place = CGPoint(x: item.box.midX, y: item.box.midY)
                if let last = spots.last { spots.append(.init(time: max(last.time, item.start - 0.6), place: last.place)) }
                spots.append(.init(time: item.start - 0.1, place: place))
                spots.append(.init(time: item.end, place: place))
            }
        }

        /// It hardly moves in that time.
        func rests(from: Double, to: Double) -> Bool {
            let start = place(at: from)
            return stride(from: from + 0.1, through: to, by: 0.1).allSatisfy { let now = place(at: $0); return hypot(now.x - start.x, now.y - start.y) < 0.03 }
        }

        func place(at time: Double) -> CGPoint {
            guard let first = spots.first, let last = spots.last else { return CGPoint(x: 0.5, y: 0.5) }
            guard time > first.time else { return first.place }
            guard time < last.time else { return last.place }
            var low = 0, high = spots.count - 1
            while high - low > 1 {
                let middle = (low + high) / 2
                if spots[middle].time <= time { low = middle } else { high = middle }
            }
            let a = spots[low], b = spots[high], share = b.time > a.time ? (time - a.time) / (b.time - a.time) : 1
            return CGPoint(x: a.place.x + (b.place.x - a.place.x) * share, y: a.place.y + (b.place.y - a.place.y) * share)
        }
    }
}
