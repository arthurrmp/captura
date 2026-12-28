import SwiftUI

/// The length of the video as one line: the moment shown, and when the mark
/// somebody works on is there.
struct TimeBar: View {
    @ObservedObject var editor: RecordingEditor
    @State private var held: Held?
    /// A part of a long video, larger, while somebody pulls an end: a second is
    /// less than a point otherwise.
    @State private var part: ClosedRange<Double>?
    /// From the thing that is held to the pointer.
    @State private var grab = 0.0
    @State private var pointer = 0.0
    @State private var hasMoved = false
    /// Where the line stood when somebody took an end: many ends should go there.
    @State private var snap = 0.0
    @State private var isCaught = false
    @State private var ticks: Timer?
    /// Seconds in a second, while the enlarged part moves on by itself.
    @State private var speed = 0.0
    @State private var pressed = 0.0
    @State private var lastChosen: UUID?

    #if DEBUG
    /// Where the line is in its window, from the top left.
    static var testFrame = CGRect.zero
    #endif

    private enum Held: Equatable { case line, end(RecordingEditor.End, of: Int?) }

    /// Seconds in the larger part.
    private static let close = 20.0

    var body: some View {
        HStack(spacing: 10) {
            BarIcon(icon: editor.isPlaying ? "pause.fill" : "play.fill", label: editor.isPlaying ? "Stop" : "Play", keys: KeyNames.space, size: 32, action: editor.playOrStop)
            Text(clock(now, isExact: isExact || isPulling)).foregroundStyle(.white).frame(minWidth: 44, alignment: .trailing)
            GeometryReader { space in
                let shown = part ?? span
                TimeLine(
                    now: time.clock(editor.now), lit: lit, color: Color(nsColor: editor.litColor), others: rows(editor.others),
                    length: isPulling ? pulledLength : nil, low: shown.lowerBound, high: shown.upperBound, span: span, cutting: editor.cutting, held: heldPart, seams: seams
                )
                // The thin lines need some of the room below.
                .padding(.bottom, -TimeLine.below)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag($0, space.size.width) }.onEnded { drop($0, space.size.width) })
            }
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Self.testFrame = $0 }
            #endif
            .accessibilityElement()
            .accessibilityLabel("Moment in the video")
            .accessibilityValue(clock(now, isExact: false))
            .accessibilityAdjustableAction { editor.go(to: time.film(time.clock(editor.now) + ($0 == .increment ? 1 : -1))) }
            Text(clock(editor.videoLength, isExact: isExact)).foregroundStyle(.white.opacity(0.6)).opacity(part == nil || editor.cutting != nil ? 1 : 0).padding(.trailing, 12)
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .padding(Bar.padding)
        .frame(height: RecordingEditorView.bar)
        .floatingBar()
        .onDisappear { ticks?.invalidate() }
    }

    /// The line shows the video, and all of the film while its time is changed.
    private var time: VideoTime { editor.clock }
    private var span: ClosedRange<Double> { time.clock(editor.span.lowerBound)...time.clock(editor.span.upperBound) }
    private var length: Double { max(0.05, span.upperBound - span.lowerBound) }
    private var isExact: Bool { length < 600 }
    /// Where the video is. While its time is changed too: then it stands still in what
    /// is cut out.
    private var now: Double {
        guard let cutting = editor.cutting else { return time.clock(editor.now) - span.lowerBound }
        let time = VideoTime(cutting.paces, length: editor.length)
        return max(0, time.clock(min(editor.now, cutting.ends.upperBound)) - time.clock(cutting.ends.lowerBound))
    }

    /// What can be pulled: the time of a mark as far as it is in the video.
    private var lit: ClosedRange<Double>? { editor.cutting != nil ? nil : editor.lit.flatMap(inVideo) }

    private func inVideo(_ film: ClosedRange<Double>) -> ClosedRange<Double>? {
        guard film.overlaps(editor.span) else { return nil }
        let range = time.clock(film.lowerBound)...time.clock(film.upperBound)
        // All of it is cut out.
        guard range.upperBound > range.lowerBound || film.upperBound == film.lowerBound else { return nil }
        return range.clamped(to: span)
    }

    /// Where something is cut out, and what is faster, so that people find it again.
    private var seams: (cuts: [Double], fast: [ClosedRange<Double>]) {
        guard editor.cutting == nil else { return ([], []) }
        return (time.gaps.map { time.clock($0.lowerBound) }, time.pieces.filter { $0.speed != 1 }.map { $0.start...$0.end })
    }

    private var isPulling: Bool { if case .end = held { hasMoved || part != nil } else { false } }
    private var heldPart: Int? { if case .end(_, let index?) = held { index } else { nil } }

    /// Of the part that is held, as long as it is in the video. What is cut out: as long
    /// as it was.
    private var pulledLength: String? {
        guard let cutting = editor.cutting else { return lit.map { said($0.upperBound - $0.lowerBound) } }
        return heldPart.flatMap { cutting.paces.indices.contains($0) ? cutting.paces[$0] : nil }.map { pace in
            let film = pace.range.upperBound - pace.range.lowerBound
            return said(pace.isGone ? film : film / pace.speed)
        }
    }

    /// Tenths, because marks are placed by them.
    private func clock(_ time: Double, isExact: Bool) -> String {
        let tenths = Int((time * 10 + 0.001).rounded(.down))
        return RecordingModel.clock(Double(tenths / 10)) + (isExact ? "\(Locale.words.decimalSeparator ?? ".")\(tenths % 10)" : "")
    }

    /// How long a piece is.
    private func said(_ time: Double) -> String { time >= 60 ? clock(time, isExact: true) : String(localized: "\(time.formatted(.number.precision(.fractionLength(1)).locale(.words))) s") }

    /// Marks that are there at the same time get two rows, so nobody takes them
    /// for one.
    private func rows(_ spans: [RecordingEditor.Span]) -> [TimeLine.Other] {
        var ends = [-1.0, -1.0]
        return spans.sorted { $0.range.lowerBound < $1.range.lowerBound }.compactMap { mark in
            guard let range = inVideo(mark.range) else { return nil }
            let row = ends.firstIndex { $0 <= range.lowerBound } ?? 1
            ends[row] = max(ends[row], range.upperBound)
            return TimeLine.Other(id: mark.id, range: range, color: Color(nsColor: mark.color), row: row)
        }
    }

    // MARK: - The pointer

    private var line: TimeLine.Scale { TimeLine.Scale(low: (part ?? span).lowerBound, high: (part ?? span).upperBound) }

    private func drag(_ value: DragGesture.Value, _ width: Double) {
        pointer = value.location.x
        if held == nil { take(value.startLocation, width) }
        // A press alone changes no time.
        if !hasMoved, held != .line, abs(value.translation.width) < 2 { return }
        hasMoved = hasMoved || abs(value.translation.width) >= 2
        move(width)
    }

    private func take(_ point: CGPoint, _ width: Double) {
        (held, grab, hasMoved, snap, pressed, speed) = (.line, 0, false, time.clock(editor.now), point.x, 0)
        if point.y > 7, point.y < 27 {
            // The handles are the sides of the frame, outside of the time.
            let near = handles(width).filter { abs(point.x - $0.x) <= 9 }.min { abs(point.x - $0.x) < abs(point.x - $1.x) }
            if let handle = near {
                held = .end(handle.end, of: handle.index)
                grab = point.x - line.place(handle.time, width)
                stretch(around: handle.time, width)
            }
        }
        if held == .line { editor.stop() }
    }

    private struct Handle { var end: RecordingEditor.End, index: Int? = nil, time: Double, x: Double }

    /// Everything that can be pulled, and where it is seen.
    private func handles(_ width: Double) -> [Handle] {
        guard let cutting = editor.cutting else {
            guard let lit else { return [] }
            let (low, high) = line.frame(lit, width)
            return [Handle(end: .start, time: lit.lowerBound, x: low - 3), Handle(end: .end, time: lit.upperBound, x: high + 3)]
        }
        let look = TimeLine.look(cutting, line, width)
        var all = [Handle(end: .start, time: cutting.ends.lowerBound, x: look.ends.low - 3), Handle(end: .end, time: cutting.ends.upperBound, x: look.ends.high + 3)]
        for part in look.parts {
            let pace = cutting.paces[part.index], shift = TimeLine.shift(pace)
            all.append(Handle(end: .start, index: part.index, time: pace.range.lowerBound, x: part.low + shift))
            all.append(Handle(end: .end, index: part.index, time: pace.range.upperBound, x: part.high - shift))
        }
        return all
    }

    /// The end that is held stays under the pointer.
    private func stretch(around time: Double, _ width: Double) {
        guard length > Self.close * 1.5 else { return }
        let low = span.lowerBound + (time - span.lowerBound) * (1 - Self.close / length)
        withAnimation(Design.reducesMotion ? nil : .snappy(duration: 0.25)) { part = low...low + Self.close }
        ticks?.invalidate()
        ticks = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { _ in MainActor.assumeIsolated { slide(width) } }
    }

    /// Pulled to the side of the line: the part moves on.
    private func slide(_ width: Double) {
        guard hasMoved, let part else { return }
        // Only when the hand goes that way: an end can be near the side already.
        let way = pointer < min(TimeLine.edge + 8, pressed - 4) ? -1.0 : pointer > max(width - TimeLine.edge - 8, pressed + 4) ? 1 : 0
        guard way != 0 else { return speed = 0 }
        guard speed >= 0 else { return }
        // Slow at first, and then as fast as a long video needs.
        speed = min(max(15, speed * 1.05), max(15, length / 3))
        var low = min(max(span.lowerBound, part.lowerBound + way * speed / 30), span.upperBound - Self.close)
        // It stops where the line stood: that is where most ends should go.
        let here = line.time(pointer - grab, width) - part.lowerBound, before = part.lowerBound + here, after = low + here
        if min(before, after) < snap, snap < max(before, after) {
            low = min(max(span.lowerBound, snap - here), span.upperBound - Self.close)
            speed = -1
        }
        self.part = low...low + Self.close
        move(width)
    }

    private func move(_ width: Double) {
        let time = line.time(pointer - grab, width), point = line.time(1, width) - line.time(0, width)
        switch held {
        case .end(let end, let index):
            let moment = self.time.film(tenth(caught(time, [snap], min(5 * point, 0.15))))
            if editor.cutting != nil { editor.pull(end, of: index, to: moment) } else { editor.pull(end, to: moment) }
        default: editor.go(to: self.time.film(caught(time, editor.places.map(self.time.clock), min(4 * point, 1))))
        }
    }

    /// So that the clock and the length say the same.
    private func tenth(_ time: Double) -> Double { time == snap ? time : (time * 10).rounded() / 10 }

    private func caught(_ time: Double, _ places: [Double], _ reach: Double) -> Double {
        let place = places.min { abs($0 - time) < abs($1 - time) }.flatMap { abs($0 - time) < reach ? $0 : nil }
        if (place != nil) != isCaught {
            isCaught = place != nil
            if isCaught { Haptics.tap() }
        }
        return place ?? time
    }

    private func drop(_ value: DragGesture.Value, _ width: Double) {
        if held != .line { editor.endPull() } else if !hasMoved, editor.cutting == nil, value.location.y > 25 {
            // A click on the thin line of a mark.
            let time = line.time(value.location.x, width), reach = 4 * (line.time(1, width) - line.time(0, width)), row = value.location.y < 30 ? 0 : 1
            let near = rows(editor.others).filter { time > $0.range.lowerBound - reach && time < $0.range.upperBound + reach }
            // The row under the pointer first. Several at one place: the next one
            // with every click.
            let here = near.contains { $0.row == row } ? near.filter { $0.row == row } : near
            if let next = here.count == 1 ? here[0] : here.first(where: { $0.id != lastChosen }) {
                lastChosen = near.count > 1 ? editor.focused : nil
                editor.choose(next.id)
            }
        }
        ticks?.invalidate()
        (held, isCaught, ticks) = (nil, false, nil)
        withAnimation(Design.reducesMotion ? nil : .snappy(duration: 0.25)) { part = nil }
    }
}

/// What the line looks like, for a part of the video.
private struct TimeLine: View, Animatable {
    var now: Double
    var lit: ClosedRange<Double>?
    var color: Color
    var others: [Other]
    struct Other { var id: UUID, range: ClosedRange<Double>, color: Color, row: Int }
    /// Of the lit piece, while somebody pulls it.
    var length: String?
    var low: Double
    var high: Double
    var span: ClosedRange<Double>
    /// The frames are around what stays of the video: the rest is hardly there.
    var cutting: RecordingEditor.Timing?
    var held: Int?
    /// In the finished line: where something is cut out, and what is faster.
    var seams: (cuts: [Double], fast: [ClosedRange<Double>]) = ([], [])

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(low, high) }
        set { (low, high) = (newValue.first, newValue.second) }
    }

    /// Room for a handle at both ends.
    static let edge = 10.0
    private static let side = 6.0
    /// Between a time and its handle, so that the line stands free there.
    private static let air = 3.0
    /// The same beside a cut: only as much as the line itself, which stands at the end of
    /// what stays and not in it.
    private static let seam = 1.0
    /// Of the handles of a faster part. They are in it, for the same reason.
    private static let grip = 4.0
    /// From an end of a part to the middle of its handle.
    static func shift(_ pace: Pace) -> Double { pace.isGone ? seam + side / 2 : 2 + grip / 2 }
    /// The thin lines go this much below the play button beside it.
    static let below = 3.0

    struct Scale {
        var low: Double, high: Double

        func place(_ time: Double, _ width: Double) -> Double { edge + (time - low) / max(high - low, 0.001) * (width - 2 * edge) }
        func time(_ x: Double, _ width: Double) -> Double { low + (x - edge) / max(width - 2 * edge, 1) * (high - low) }

        /// Never so narrow that nobody sees it. With `air` for a frame around it.
        func piece(_ range: ClosedRange<Double>, _ width: Double, air: Double = 0) -> (low: Double, high: Double) {
            let low = place(range.lowerBound, width) - air, high = place(range.upperBound, width) + air
            let missing = max(0, (air > 0 ? 16 : 6) - (high - low)) / 2
            return (low - missing, high + missing)
        }

        func frame(_ range: ClosedRange<Double>, _ width: Double) -> (low: Double, high: Double) { piece(range, width, air: air) }
    }

    /// Where the frames are drawn: a cut is never so narrow that its two handles meet.
    struct Look {
        var ends: (low: Double, high: Double)
        var parts: [(index: Int, low: Double, high: Double)]
    }

    static func look(_ timing: RecordingEditor.Timing, _ scale: Scale, _ width: Double) -> Look {
        var ends = scale.piece(timing.ends, width, air: air)
        var parts: [(index: Int, low: Double, high: Double)] = [], before = ends.low
        for (index, pace) in timing.paces.enumerated() where pace.range.overlaps(timing.ends) {
            let range = pace.range.clamped(to: timing.ends)
            var (low, high) = (scale.place(range.lowerBound, width), scale.place(range.upperBound, width))
            let missing = max(0, (pace.isGone ? 2 * (seam + side) + 4 : 2 * (2 + grip) + 2) - (high - low)) / 2
            (low, high) = (max(low - missing, before), high + missing)
            parts.append((index, low, high))
            before = high
        }
        ends.high = max(ends.high, before)
        return Look(ends: ends, parts: parts)
    }

    var body: some View {
        Canvas { context, size in
            let scale = Scale(low: low, high: high), width = size.width, middle = (size.height - Self.below) / 2, isCut = cutting != nil
            // It goes on at a side where there is more of the video.
            let hasMore = (left: low > span.lowerBound + 0.01, right: high < span.upperBound - 0.01), fade = 24 / max(width - 2 * Self.edge, 48)
            context.opacity = isCut ? 0.5 : 1
            context.fill(
                bar(scale, middle, width),
                with: .linearGradient(Gradient(stops: [
                    .init(color: .white.opacity(hasMore.left ? 0 : 0.22), location: 0), .init(color: .white.opacity(0.22), location: fade),
                    .init(color: .white.opacity(0.22), location: 1 - fade), .init(color: .white.opacity(hasMore.right ? 0 : 0.22), location: 1),
                ]), startPoint: CGPoint(x: Self.edge, y: 0), endPoint: CGPoint(x: width - Self.edge, y: 0))
            )
            context.opacity = 1
            for other in others {
                let (low, high) = scale.piece(other.range, width), line = CGRect(x: low, y: middle + 10 + 5 * Double(other.row), width: high - low, height: 3)
                // The end of one can be seen on another.
                context.fill(Path(roundedRect: line.insetBy(dx: -1, dy: 0), cornerRadius: 1.5), with: .color(Design.graphite))
                context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(other.color.opacity(isCut ? 0.5 : 0.85)))
            }
            if let cutting { draw(cutting, scale, middle, width, in: &context) }
            if let lit {
                let (low, high) = scale.frame(lit, width), inner = CGRect(x: low, y: middle - 6.5, width: high - low, height: 13)
                // Quiet while the mark is not on the picture.
                let strength = lit.contains(now) || abs(now - lit.lowerBound) < 0.02 ? 1.0 : 0.4
                context.fill(Path(inner), with: .color(Design.graphite))
                context.fill(Path(inner), with: .color(color.opacity(0.25 * strength)))
                var frame = Path(roundedRect: CGRect(x: low - Self.side, y: middle - 8, width: high - low + 2 * Self.side, height: 16), cornerRadius: 5)
                frame.addRect(inner)
                context.fill(frame, with: .color(color.opacity(strength)), style: FillStyle(eoFill: true))
                if let length, inner.width > 40 {
                    context.draw(Text(length).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.white), at: CGPoint(x: inner.midX, y: middle))
                }
            }
            // The moment shown: thin, with its dot above everything else, so nobody
            // takes it for an end.
            let x = scale.place(now, width)
            var knob = Path(CGRect(x: x - 1, y: 4, width: 2, height: middle + 6))
            knob.addEllipse(in: CGRect(x: x - 4, y: 0, width: 8, height: 8))
            context.stroke(knob, with: .color(Design.graphite.opacity(0.7)), lineWidth: 2)
            context.fill(knob, with: .color(.white))
        }
    }

    /// The line itself. It is open where something is cut out, and in short pieces where
    /// it is faster.
    private func bar(_ scale: Scale, _ middle: Double, _ width: Double) -> Path {
        var holes: [(low: Double, high: Double)] = seams.cuts.map { (scale.place($0, width) - 2, scale.place($0, width) + 2) }
        for range in seams.fast {
            let (low, high) = scale.piece(range, width)
            holes += stride(from: low, to: high, by: 6).map { ($0, $0 + 3) }
        }
        var path = Path(), low = Self.edge
        for hole in holes.sorted(by: { $0.low < $1.low }) + [(width - Self.edge, width)] {
            let high = min(hole.low, width - Self.edge)
            if high - low > 0.5 { path.addRoundedRect(in: CGRect(x: low, y: middle - 2, width: high - low, height: 4), cornerSize: CGSize(width: min(2, (high - low) / 2), height: min(2, (high - low) / 2))) }
            low = max(low, hole.high)
        }
        return path
    }

    /// What stays is in white frames, and what is faster says how much.
    private func draw(_ timing: RecordingEditor.Timing, _ scale: Scale, _ middle: Double, _ width: Double, in context: inout GraphicsContext) {
        let look = Self.look(timing, scale, width), height = 16.0, thin = 1.5
        // From one cut to the next.
        var runs: [(low: Double, high: Double)] = [], low = look.ends.low
        for part in look.parts where timing.paces[part.index].isGone {
            // The handles are in the cut, beside the time that stays.
            runs.append((low, part.low + Self.seam))
            low = part.high - Self.seam
        }
        runs.append((low, look.ends.high))
        for run in runs {
            let inner = CGRect(x: run.low, y: middle - height / 2 + thin, width: max(0, run.high - run.low), height: height - 2 * thin)
            context.fill(Path(inner), with: .color(Design.graphite))
            context.fill(Path(inner), with: .color(.white.opacity(0.25)))
            var frame = Path(roundedRect: CGRect(x: run.low - Self.side, y: middle - height / 2, width: inner.width + 2 * Self.side, height: height), cornerRadius: 5)
            frame.addRect(inner)
            context.fill(frame, with: .color(.white), style: FillStyle(eoFill: true))
        }
        for part in look.parts {
            let pace = timing.paces[part.index], place = CGPoint(x: (part.low + part.high) / 2, y: middle), room = part.high - part.low
            func write(_ words: String, _ color: Color) {
                let text = context.resolve(Text(words).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(color))
                if text.measure(in: CGSize(width: 200, height: 20)).width < room - 2 * Self.shift(pace) + (pace.isGone ? Self.side + 4 : Self.grip + 4) { context.draw(text, at: place) }
            }
            if pace.isGone {
                if held == part.index, let length { write(length, .white) }
                continue
            }
            let box = CGRect(x: part.low, y: middle - height / 2, width: room, height: height)
            context.fill(Path(box), with: .color(.white.opacity(0.62)))
            for x in [box.minX + 2, box.maxX - 2 - Self.grip] {
                context.fill(Path(roundedRect: CGRect(x: x - 1, y: box.minY - 1, width: Self.grip + 2, height: height + 2), cornerRadius: 2.5), with: .color(Design.graphite))
                context.fill(Path(roundedRect: CGRect(x: x, y: box.minY, width: Self.grip, height: height), cornerRadius: 2), with: .color(.white))
            }
            write(held == part.index ? length ?? "" : "\(Int(pace.speed))\u{00D7}", Design.graphite)
        }
    }
}
