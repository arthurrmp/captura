import CoreGraphics
import Foundation

/// Which part of a recording is shown at each moment, from 0 to 1 over the
/// picture, from the top left.
///
/// It moves rarely. The pointer alone never moves it, only clicks do, and
/// clicks that belong together share one view that stands still. Every other
/// rule here is there to keep it calm.
struct ZoomCamera: Equatable, Sendable {
    struct Step: Equatable, Sendable { var time: Double, view: CGRect, length: Double }

    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// In order. Before the first one everything is shown.
    private(set) var steps: [Step] = []

    static func ease(_ value: Double) -> Double {
        let x = min(max(value, 0), 1), u = 1 - pow(1 - x, 1.5)
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    func view(at time: Double) -> CGRect {
        var now = Self.whole
        for step in steps {
            guard step.time < time else { break }
            let share = Self.ease((time - step.time) / step.length)
            func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * share }
            now = share == 1 ? step.view : CGRect(
                x: mix(now.minX, step.view.minX), y: mix(now.minY, step.view.minY),
                width: mix(now.width, step.view.width), height: mix(now.height, step.view.height)
            )
        }
        return now
    }

    func isMoving(at time: Double) -> Bool { steps.contains { $0.time < time && time < $0.time + $0.length } }

    mutating func move(to view: CGRect, at time: Double, length: Double) {
        guard view != (steps.last?.view ?? Self.whole) else { return }
        steps.append(Step(time: time, view: view, length: length))
    }
}

// MARK: - Marks in the view

extension ZoomCamera {
    /// Something a person put on the picture. While it is there, all of it is
    /// in the view.
    struct Guest: Sendable { var box: CGRect, start: Double, end: Double }

    /// Marks never start a zoom. Where one would be cut off, the view takes it
    /// in, or stays whole.
    init(_ activity: RecordingActivity, length: Double, most: Double, keeping guests: [Guest]) {
        self.init(activity, length: length, most: most)
        guard !steps.isEmpty else { return }
        let guests = guests.compactMap { guest -> Guest? in
            let box = guest.box.intersection(Self.whole)
            return box.isNull ? nil : Guest(box: box, start: max(0, guest.start), end: min(length, guest.end))
        }
        var items = activity.items
        func lost() -> (Guest, Double)? {
            for guest in guests {
                for time in stride(from: guest.start, through: guest.end, by: 0.1) where !view(at: time).insetBy(dx: -1e-3, dy: -1e-3).contains(guest.box) { return (guest, time) }
            }
            return nil
        }
        while let (guest, time) = lost(), !items.isEmpty {
            // The clicks that made this view.
            let near = items.indices.filter { items[$0].start - Self.farLead <= time && time <= max(items[$0].end + Self.hold, (items[$0].typed ?? 0) + Self.holdAfterKeys) + Self.moveOut }
            let last = items.indices.last { items[$0].start - Self.farLead <= time } ?? items.startIndex
            let small = Set(near + [last]).filter { !items[$0].box.insetBy(dx: -1e-6, dy: -1e-6).contains(guest.box) }
            if small.isEmpty { items.remove(at: last) } else { for index in small { items[index].box = items[index].box.union(guest.box) } }
            self.init(RecordingActivity(items: items, points: activity.points), length: length, most: most)
        }
    }
}

// MARK: - From clicks to movements

extension ZoomCamera {
    /// Seconds. It starts before the click, so that it is there when it happens.
    private static let lead = 0.8, moveIn = 1.2, moveOut = 1.5
    /// From one far place to another without going back.
    private static let farLead = 1.1, farMove = 1.6
    /// How long it stays after a click, and after the last key.
    private static let hold = 2.2, holdAfterKeys = 1.2
    /// It only goes back when the whole picture then has a quiet moment.
    private static let rest = 2.5, restAtEnd = 1.0
    private static let earliest = 0.5, still = 1.2, burst = 1.2, short = 2.5, shortest = 1.8
    /// Clicks stay this far from the edge of the view.
    private static let margin = 0.12
    static let least = 1.3

    /// How close it may go. Somebody has to see where they are, and text has
    /// to stay sharp: a pixel of the film is never stretched much.
    static func most(points: CGSize, film: CGSize, file: CGSize) -> Double {
        min(1.75, points.width / 640, points.height / 400, 1.5 * film.width / max(file.width, 1))
    }

    init(_ activity: RecordingActivity, length: Double, most: Double) {
        guard most >= Self.least else { return }
        typealias Item = RecordingActivity.Item
        func join(_ a: Item, _ b: Item) -> Item {
            Item(start: a.start, end: max(a.end, b.end), box: a.box.union(b.box), typed: [a.typed, b.typed].compactMap { $0 }.max())
        }
        func leaves(_ shot: Item) -> Double { max(shot.end + Self.hold, (shot.typed ?? -.infinity) + Self.holdAfterKeys) }
        func goesBack(_ shot: Item, _ next: Item?) -> Bool {
            if let next { return next.start - Self.lead - leaves(shot) >= Self.moveOut + Self.rest }
            return length - leaves(shot) >= Self.moveOut + Self.restAtEnd
        }
        func view(_ item: Item) -> CGRect { Self.view(of: item.box, most: most) }

        // A double click, or two clicks right after each other, are one.
        var clicks: [Item] = []
        for item in activity.items {
            if let last = clicks.last, item.start - last.end < Self.burst { clicks[clicks.count - 1] = join(last, item) } else { clicks.append(item) }
        }
        // Clicks that fit into one view share it.
        var shots: [Item] = []
        for item in clicks {
            if let last = shots.last, !goesBack(last, item), view(join(last, item)).width <= 1 / most + 1e-9 {
                shots[shots.count - 1] = join(last, item)
            } else { shots.append(item) }
        }
        // And nobody can follow a view that is there for a moment only.
        var index = 0
        while index + 1 < shots.count {
            let both = join(shots[index], shots[index + 1]), gap = shots[index + 1].start - shots[index].start
            if !goesBack(shots[index], shots[index + 1]), gap < (view(both) == Self.whole ? Self.shortest : Self.short) {
                shots[index...index + 1] = [both]
                index = 0
            } else { index += 1 }
        }

        for (index, shot) in shots.enumerated() {
            let now = steps.last?.view ?? Self.whole
            let target = view(shot)
            let isFar = now != Self.whole && target != Self.whole && hypot(target.midX - now.midX, target.midY - now.midY) > 0.3 * now.width
            let start = max(Self.earliest, shot.start - (isFar ? Self.farLead : Self.lead), steps.last.map { $0.time + $0.length } ?? 0)
            if now == Self.whole, length - (start + Self.lead) < Self.still { continue }
            if now == Self.whole || !Self.isCalm(shot.box, in: now) { move(to: target, at: start, length: isFar ? Self.farMove : Self.moveIn) }
            if goesBack(shot, index + 1 < shots.count ? shots[index + 1] : nil) {
                move(to: Self.whole, at: max(leaves(shot), start + Self.lead + Self.still), length: Self.moveOut)
            }
        }
    }

    /// The view for a place: the click stays about where it was on the screen,
    /// so the picture grows around it instead of sliding away.
    private static func view(of box: CGRect, most: Double) -> CGRect {
        let free = 1 - 2 * margin
        let zoom = min(most, free / max(box.width, 1e-6), free / max(box.height, 1e-6))
        guard zoom >= least else { return whole }
        let side = 1 / zoom
        func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double { min(max(value, low), high) }
        func place(_ low: Double, _ high: Double) -> Double {
            let middle = (low + high) / 2
            let start = clamp(middle * (1 - side), middle - 0.75 * side, middle - 0.25 * side)
            return clamp(clamp(start, high - (1 - margin) * side, low - margin * side), 0, 1 - side)
        }
        return CGRect(x: place(box.minX, box.maxX), y: place(box.minY, box.maxY), width: side, height: side)
    }

    /// Far enough from the edge of the view, where that is not also the edge
    /// of the picture.
    private static func isCalm(_ box: CGRect, in view: CGRect) -> Bool {
        func fits(_ low: Double, _ high: Double, _ start: Double, _ side: Double) -> Bool {
            low >= (start > 1e-3 ? start + margin * side : 0) - 1e-9
                && high <= (start + side < 1 - 1e-3 ? start + (1 - margin) * side : 1) + 1e-9
        }
        return fits(box.minX, box.maxX, view.minX, view.width) && fits(box.minY, box.maxY, view.minY, view.height)
    }
}
