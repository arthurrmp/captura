#if DEBUG
import AppKit
import AVFoundation

/// Parts in the middle that are cut out or faster. `--test-recording time`.
@MainActor
enum VideoTimeTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  time: \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run() async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-time-tests", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            clocks()
            tidy()
            try notes()
            camera()
            try await pictures(folder)
            try await covers(folder)
            try await sound(folder)
        } catch { check("tests", false, "\(error)") }
        return failures
    }

    private static func gone(_ range: ClosedRange<Double>) -> Pace { Pace(range: range, speed: 0) }

    // MARK: - Rules

    private static func clocks() {
        let time = VideoTime([gone(4...6), Pace(range: 10...14, speed: 4)], length: 20)
        check("what is after a cut comes sooner", [0, 3.9, 4, 5, 6, 8].map(time.clock) == [0, 3.9, 4, 4, 4, 6], "\([0, 3.9, 4, 5, 6, 8].map(time.clock))")
        check("four seconds are one at four times the speed", time.clock(10) == 8 && time.clock(12) == 8.5 && time.clock(14) == 9 && time.clock(20) == 15 && time.length(0...20) == 15)
        check("at a cut the video shows what comes after it", time.film(4) == 6 && abs(time.film(3.99) - 3.99) < 1e-9 && time.film(8.5) == 12 && time.film(15) == 20)
        check("what is cut out is not in the video", [3.99, 4, 5.99, 6, 12].map(time.skips) == [false, true, true, false, false])
        var isRight = true
        for step in 0...900 { let clock = Double(step) / 60; isRight = isRight && abs(time.clock(time.film(clock)) - clock) < 1e-9 }
        check("there and back it is the same moment", isRight)
        let odd = VideoTime([Pace(range: 1...2, speed: 8), Pace(range: 2...2.3, speed: 8)], length: 5)
        check("every piece ends with a whole picture", odd.pieces.allSatisfy { abs(($0.start * 60).rounded() - $0.start * 60) < 1e-9 } && odd.pieces.count == 4)
        check("without a change it is the film", VideoTime([], length: 9) == .film && VideoTime.film.clock(7.7) == 7.7 && VideoTime.film.film(7.7) == 7.7 && !VideoTime.film.skips(3) && VideoTime.film.length(2...5) == 3)
        let part = time.pieces(in: 2...12)
        check("a stretch of it", part.map(\.film) == [2...4, 6...10, 10...12] && part.map(\.start) == [2, 4, 8] && part.map(\.length) == [2, 4, 0.5])
    }

    private static func tidy() {
        func tidy(_ paces: [Pace], _ ends: ClosedRange<Double> = 0...20) -> (ends: ClosedRange<Double>, paces: [Pace]) { Pace.tidy(paces, in: ends) }
        var now = tidy([gone(8...10), gone(3...5), gone(4.5...6)])
        check("two cuts that touch are one", now.paces == [gone(3...6), gone(8...10)] && now.ends == 0...20)
        now = tidy([gone(0...3), Pace(range: 5...6, speed: 2), gone(17...20)])
        check("a cut at the end only makes it shorter", now.ends == 3...17 && now.paces == [Pace(range: 5...6, speed: 2)])
        now = tidy([gone(2...6), Pace(range: 12...16, speed: 4)], 4...14)
        check("what the ends cut off is gone", now.ends == 6...14 && now.paces == [Pace(range: 12...14, speed: 4)])
        now = tidy([Pace(range: 2...4, speed: 4), gone(4...6), Pace(range: 6...7, speed: 4)])
        check("a cut between two fast parts stays", now.paces.count == 3)
    }

    private static func notes() throws {
        let edits = VideoEdits(cut: 1...9, paces: [gone(3...4), Pace(range: 5...6, speed: 8)])
        check("it comes back from the disk", try JSONDecoder().decode(VideoEdits.self, from: JSONEncoder().encode(edits)) == edits)
        let old = Data(#"{"marks":[],"cut":[2,8]}"#.utf8)
        check("what an older Captura wrote can be read", try JSONDecoder().decode(VideoEdits.self, from: old) == VideoEdits(cut: 2...8))
        check("a cut hides something, a faster part does not", edits.hides && !VideoEdits(paces: [Pace(range: 5...6, speed: 8)]).hides && !VideoEdits(paces: [Pace(range: 5...6, speed: 8)]).isEmpty)
    }

    /// The view must not hurry where the video does.
    private static func camera() {
        let points = CGSize(width: 1512, height: 982)
        func click(_ time: Double, _ x: Double, _ y: Double) -> RecordingActivity.Item { .init(start: time, end: time, box: CGRect(x: x, y: y, width: 0, height: 0)) }
        let activity = RecordingActivity(items: [click(5, 0.3, 0.3), click(14, 0.8, 0.7), click(30, 0.2, 0.8)], path: [
            .init(time: 0, place: CGPoint(x: 0.5, y: 0.5)), .init(time: 4, place: CGPoint(x: 0.5, y: 0.5)), .init(time: 5, place: CGPoint(x: 0.3, y: 0.3)), .init(time: 12, place: CGPoint(x: 0.3, y: 0.3)),
            .init(time: 14, place: CGPoint(x: 0.8, y: 0.7)), .init(time: 28, place: CGPoint(x: 0.8, y: 0.7)), .init(time: 30, place: CGPoint(x: 0.2, y: 0.8)),
        ], points: points)
        let time = VideoTime([gone(10...20), Pace(range: 21...29, speed: 8)], length: 40), short = activity.timed(time)
        check("clicks that are cut out bring nothing closer", short.items.map(\.start) == [5, 13], "\(short.items.map(\.start))")
        check("the pointer is where it was", short.path.contains { $0.time == 10 && $0.place.x == 0.3 } && short.path.contains { $0.time == 10 && $0.place.x == 0.8 } && zip(short.path, short.path.dropFirst()).allSatisfy { $0.time <= $1.time })
        let camera = ZoomCamera(short, length: time.clock(40), most: 1.75)
        var worst = 0.0
        for frame in 1..<Int(time.clock(40) * 60) {
            let now = camera.view(at: Double(frame) / 60), before = camera.view(at: Double(frame - 1) / 60)
            worst = max(worst, hypot(now.midX - before.midX, now.midY - before.midY) * 60 / now.width, abs(now.width - before.width) * 60)
        }
        check("the view never jumps at a cut", !camera.steps.isEmpty && worst < 1.7, String(format: "%.2f widths in a second", worst))
    }

    // MARK: - Files

    private static func make(_ film: URL, _ edits: VideoEdits, size: CGSize, length: Double, into url: URL) async throws {
        guard let stamp = ZoomStore.FileStamp(film), let painter = ZoomPainter.shared else { throw RecordingError.noFrames }
        try? FileManager.default.removeItem(at: url)
        let entry = ZoomStore.Entry(activity: RecordingActivity(points: size), length: length, film: size, size: size, quality: "high", file: stamp)
        let plan = try VideoPlan(entry, VideoLook(edits: edits)), range = plan.cut.map { CMTimeRange(start: CMTime(film: $0.lowerBound), end: CMTime(film: $0.upperBound)) }
        try await VideoTrimmer.zoom(AVURLAsset(url: film), .init(plan: plan, bitRate: 4_000_000, painter: painter), only: range, into: url)
    }

    /// The number of the picture that is on the screen at each sixtieth.
    private static func shown(_ url: URL) async throws -> (numbers: [Int], length: Double) {
        let asset = AVURLAsset(url: url), length = try await asset.load(.duration).seconds, numbers = try await RecordingTests.numbers(url)
        var times: [Double] = []
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return ([], length) }
        repeat { times.append(cursor.presentationTimeStamp.seconds) } while cursor.stepInDecodeOrder(byCount: 1) == 1
        let first = times.first ?? 0
        times = times.map { $0 - first }
        guard times.count == numbers.count else { return ([], length) }
        var at = 0
        return ((0..<Int((length * 60).rounded())).map { step in
            while at + 1 < times.count, times[at + 1] <= Double(step) / 60 + 1e-3 { at += 1 }
            return numbers[at]
        }, length)
    }

    private static func pictures(_ folder: URL) async throws {
        // Thirty numbered pictures in a second.
        let film = folder.appendingPathComponent("numbers.mov"), made = folder.appendingPathComponent("made.mp4"), size = CGSize(width: 320, height: 200)
        try await RecordingTests.film(film, frames: 600)
        for (name, edits) in [
            ("the middle cut out", VideoEdits(paces: [gone(5...12.1)])),
            ("a faster part", VideoEdits(paces: [Pace(range: 4...12, speed: 8)])),
            ("everything", VideoEdits(cut: 1.5...18.3, paces: [Pace(range: 2...3, speed: 2), gone(5...7.5), Pace(range: 7.5...11.5, speed: 4), gone(15...16)])),
        ] {
            try await make(film, edits, size: size, length: 20, into: made)
            let (numbers, length) = try await shown(made), time = edits.time(20), start = time.clock(edits.cut?.lowerBound ?? 0)
            var wrong = 0, worst = ""
            for (step, number) in numbers.enumerated() {
                // The last picture of the film at that moment; one beside it at a fast place.
                let moment = time.film(start + Double(step) / 60), right = Int(moment * 30 + 1e-3)
                if number != right { wrong += 1; worst = String(format: "%.3f s: %d and not %d", Double(step) / 60, number, right) }
            }
            check("\(name): every picture comes when it should", wrong == 0 && !numbers.isEmpty, "\(wrong) of \(numbers.count) wrong. \(worst)")
            check("\(name): as long as it should be", abs(length - time.length(edits.cut ?? 0...20)) < 0.02, String(format: "%.3f s", length))
            let hidden = Set(numbers).filter { number in edits.paces.contains { $0.isGone && $0.range.contains(Double(number) / 30 + 0.02) } }
            check("\(name): nothing of what is cut out is in the file", hidden.isEmpty, "\(hidden.sorted())")
        }
    }

    /// A film that stands still, and a cover that is there for a moment in a fast part.
    private static func covers(_ folder: URL) async throws {
        let film = folder.appendingPathComponent("stripes.mp4"), made = folder.appendingPathComponent("covered.mp4"), size = CGSize(width: 1_200, height: 800)
        try await VideoEditTests.stripes(film)
        let cover = VideoEdits.Mark(mark: AnnotationStore.encode(BlurAnnotation(bounds: CGRect(x: 400, y: 300, width: 400, height: 200), color: .black))!, time: 5.05...5.6)
        let edits = VideoEdits(marks: [cover], paces: [gone(1...3), Pace(range: 4...12, speed: 8)]), time = edits.time(20)
        try await make(film, edits, size: size, length: 20, into: made)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: made))
        (generator.requestedTimeToleranceBefore, generator.requestedTimeToleranceAfter) = (.zero, .zero)
        var wrong: [Double] = []
        for step in Int(time.clock(4.5) * 60)...Int(time.clock(6.4) * 60) {
            let clock = Double(step) / 60, moment = time.film(clock), image = try await generator.image(at: CMTime(film: clock + 0.004)).image
            let light = ZoomTests.color(image, 0.5005, 0.5) & 255, beside = ZoomTests.color(image, 0.5005 + 4.0 / 1_200, 0.5) & 255
            let isCovered = light < 40 && beside < 40
            if isCovered != (moment > 5.05 - 1.0 / 120 && moment < 5.6 + 1.0 / 120) { wrong.append(moment) }
        }
        check("in a fast part a cover comes with its first picture", wrong.isEmpty, "\(wrong)")
    }

    private static func sound(_ folder: URL) async throws {
        // It beeps from 5 to 5.5 seconds.
        let film = folder.appendingPathComponent("beep.mov"), made = folder.appendingPathComponent("sound.mp4"), size = CGSize(width: 320, height: 200)
        try await RecordingTests.film(film, frames: 600, sounds: 2)
        func beep(_ edits: VideoEdits, track: Int = 0) async throws -> (start: Double, end: Double, tone: Double, length: Double)? {
            try await make(film, edits, size: size, length: 20, into: made)
            let samples = try await RecordingTests.samples(AVURLAsset(url: made), track: track)
            // The encoder writes a little before the first sample.
            guard let first = samples.firstIndex(where: { abs($0) > 0.15 }), let last = samples.lastIndex(where: { abs($0) > 0.15 }) else { return nil }
            let middle = samples[(first + (last - first) / 4)..<(last - (last - first) / 4)], turns = zip(middle, middle.dropFirst()).count { $0 < 0 && $1 >= 0 }
            return (Double(first) / 48_000, Double(last) / 48_000, Double(turns) / (Double(middle.count) / 48_000), Double(samples.count) / 48_000)
        }
        func text(_ beep: (start: Double, end: Double, tone: Double, length: Double)?) -> String { beep.map { String(format: "%.3f to %.3f s, %.0f Hz, %.2f s in all", $0.start, $0.end, $0.tone, $0.length) } ?? "nothing" }
        var now = try await beep(VideoEdits(paces: [gone(1...3.5)]))
        check("the sound moves with the picture", now.map { abs($0.start - 2.5) < 0.03 && abs($0.end - 3) < 0.03 && abs($0.tone - 440) < 8 && abs($0.length - 17.5) < 0.1 } == true, text(now))
        now = try await beep(VideoEdits(cut: 1...19, paces: [gone(2...4)]), track: 1)
        check("also the second one, in a shorter video", now.map { abs($0.start - 2) < 0.03 && abs($0.end - 2.5) < 0.03 && abs($0.length - 16) < 0.1 } == true, text(now))
        now = try await beep(VideoEdits(paces: [Pace(range: 4...8, speed: 2)]))
        check("twice as fast, a voice is not higher", now.map { abs($0.start - 4.5) < 0.06 && abs($0.end - 4.75) < 0.06 && abs($0.tone - 440) < 25 && abs($0.length - 18) < 0.1 } == true, text(now))
        now = try await beep(VideoEdits(paces: [Pace(range: 4...8, speed: 8)]))
        check("faster than that it is quiet", now == nil, text(now))
        now = try await beep(VideoEdits(paces: [gone(4...7)]))
        check("what is cut out is not heard", now == nil, text(now))
    }
}
#endif
