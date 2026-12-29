import Foundation

/// The light on what a click takes. It glides from one window to the next: the edge in front
/// arrives first, and the one behind follows it.
struct SelectionFocus {
    enum Target: Equatable { case nothing, window(CGRect), screen(CGRect) }
    private(set) var target = Target.nothing
    /// Nothing moves any more.
    private(set) var isResting = true

    /// Left, bottom, right and top, where they go, and how fast each one is.
    private var edges = SIMD4<Double>.zero, goal = SIMD4<Double>.zero, speed = SIMD4<Double>.zero
    private var pull = SIMD4<Double>(repeating: Self.quick)
    /// How dark it is in the light and around it, and how much there is of the frame.
    private(set) var inside: Double, outside: Double, frame = 0.0
    /// The small dashes between the corners. They come when the frame is almost there.
    private(set) var dashes = 0.0

    private static let dark = Double(SelectionLayers.dark)
    /// Turns in a second: the edge in front, and the one behind.
    private static let quick = 2 * Double.pi / 0.26, slow = 2 * Double.pi / 0.31
    /// Less than 1 goes a little too far and comes back.
    private static let damping = 0.82

    init() { (inside, outside) = (Self.dark, Self.dark) }

    var rect: CGRect { CGRect(x: edges.x, y: edges.y, width: max(0, edges.z - edges.x), height: max(0, edges.w - edges.y)) }
    var isScreen: Bool { if case .screen = target { true } else { false } }

    private static func edges(_ rect: CGRect) -> SIMD4<Double> { SIMD4(rect.minX, rect.minY, rect.maxX, rect.maxY) }

    /// How dark it gets, in it and around it.
    private var depth: (inside: Double, outside: Double) {
        switch target {
        case .nothing: (Self.dark, Self.dark)
        case .window: (0, Self.dark)
        case .screen: (0.1, 0.1)
        }
    }

    /// `atOnce`: for who asked for less motion, and when only the mode changed.
    mutating func aim(at new: Target, atOnce: Bool = false) {
        if new != target {
            let old = target
            target = new
            isResting = false
            switch new {
            case .nothing:
                // It opens a little while it goes.
                goal += SIMD4(-1, -1, 1, 1) * 8
                pull = SIMD4(repeating: Self.quick)
            case .window(let rect), .screen(let rect):
                goal = Self.edges(rect)
                if old == .nothing, frame < 0.3 {
                    // Out of nothing: it closes in on the window.
                    edges = goal + SIMD4(-1, -1, 1, 1) * 16
                    speed = .zero
                }
                let way = goal - edges
                for (low, high) in [(0, 2), (1, 3)] {
                    let isOneWay = way[low] * way[high] > 0
                    pull[low] = isOneWay && way[low] > 0 ? Self.slow : Self.quick
                    pull[high] = isOneWay && way[high] < 0 ? Self.slow : Self.quick
                }
            }
        }
        if atOnce, !isResting { rest() }
    }

    /// Where it is after some more seconds.
    mutating func go(_ seconds: Double) {
        guard !isResting else { return }
        // In small steps, so that it is the same on every display.
        let steps = max(1, Int((min(seconds, 0.05) * 1000).rounded(.up))), step = min(seconds, 0.05) / Double(steps)
        for _ in 0..<steps {
            speed += (pull * pull * (goal - edges) - 2 * Self.damping * pull * speed) * step
            edges += speed * step
        }
        let depth = depth, isThere = target != .nothing, far = abs(goal - edges).max()
        func fade(_ value: inout Double, to end: Double, _ time: Double) {
            value += (end - value) * (1 - exp(-seconds / time))
            if abs(end - value) < 0.004 { value = end }
        }
        fade(&inside, to: depth.inside, 0.05)
        fade(&outside, to: depth.outside, 0.05)
        fade(&frame, to: isThere ? 1 : 0, 0.05)
        fade(&dashes, to: isThere && far < 12 ? 1 : 0, far < 12 ? 0.05 : 0.02)
        if far < 0.2, abs(speed).max() < 4, inside == depth.inside, outside == depth.outside, frame == (isThere ? 1 : 0), dashes == frame { rest() }
    }

    private mutating func rest() {
        (edges, speed) = (goal, .zero)
        (inside, outside) = depth
        frame = target == .nothing ? 0 : 1
        dashes = frame
        isResting = true
    }
}

private func abs(_ value: SIMD4<Double>) -> SIMD4<Double> { value.replacing(with: -value, where: value .< 0) }
