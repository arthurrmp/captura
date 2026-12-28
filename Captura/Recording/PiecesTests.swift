#if DEBUG
import AppKit
import AVFoundation

/// A video made of pieces has to be the same as one that was made in one go, and
/// be there much sooner.
@MainActor
enum PiecesTests {
    private static var failures = 0
    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  pieces: \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    enum Part: String { case changes, cuts, ahead }

    /// Each part by itself, because they take a while.
    static func run(_ part: Part) async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-pieces-tests-\(part.rawValue)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            switch part {
            case .changes:
                try await changes(folder)
                try await sound(folder)
            case .cuts: try await cuts(folder)
            case .ahead: try await ahead(folder)
            }
        } catch { check("tests", false, "\(error)") }
        return failures
    }

    private static func mark(_ mark: Annotation, _ time: ClosedRange<Double>?) -> VideoEdits.Mark { .init(mark: AnnotationStore.encode(mark)!, time: time) }

    /// The same look, drawn without any piece.
    private static func atOnce(_ film: URL, _ entry: ZoomStore.Entry, _ look: VideoLook, into url: URL) async throws -> Double {
        let plan = try VideoPlan(entry, look), began = Date()
        let range = plan.cut.map { CMTimeRange(start: CMTime(seconds: $0.lowerBound, preferredTimescale: 600), end: CMTime(seconds: $0.upperBound, preferredTimescale: 600)) }
        let bits = ZoomStore.bitRate(entry, plan, filmBytes: ZoomStore.FileStamp(film)?.bytes ?? 0)
        try await VideoTrimmer.zoom(AVURLAsset(url: film), .init(plan: plan, bitRate: bits, painter: ZoomPainter.shared!), only: range, into: url)
        return Date().timeIntervalSince(began)
    }

    /// Every picture, small, with its time. A broken one stops the reading.
    private static func pictures(_ url: URL) async throws -> [(time: Double, look: [UInt8])] {
        try await Task.detached {
            let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset), track = try await asset.loadTracks(withMediaType: .video)[0]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: ZoomPainter.attributes)
            output.alwaysCopiesSampleData = false
            reader.add(output)
            reader.startReading()
            var result: [(Double, [UInt8])] = []
            while let sample = output.copyNextSampleBuffer() {
                guard let buffer = sample.imageBuffer else { continue }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
                let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
                // The middle of 8 by 8 pixels, so that a hard edge does not count.
                var look: [UInt8] = []
                for row in 0..<24 { for column in 0..<36 {
                    let x = (column * 2 + 1) * width / 72, y = (row * 2 + 1) * height / 48
                    var sum = 0
                    for dy in -4..<4 { for dx in -4..<4 { sum += Int(base[(y + dy) * stride + x + dx]) } }
                    look.append(UInt8(sum / 64))
                } }
                result.append((sample.presentationTimeStamp.seconds, look))
            }
            guard reader.status == .completed else { throw RecordingError.writer(reader.error) }
            return result
        }.value
    }

    private static func compare(_ name: String, _ made: URL, _ right: URL) async throws {
        async let one = pictures(made), two = pictures(right)
        let (a, b) = try await (one, two)
        // At moments, not one by one: a piece begins with a picture of its own.
        var worst = 0.0, where_ = 0.0, far = 0, i = 0, j = 0
        let end = min(a.last?.time ?? 0, b.last?.time ?? 0)
        for step in 0...Int(end * 60) {
            let time = Double(step) / 60 + 0.004
            while i + 1 < a.count, a[i + 1].time <= time { i += 1 }
            while j + 1 < b.count, b[j + 1].time <= time { j += 1 }
            let differences = zip(a[i].look, b[j].look).map { abs(Int($0) - Int($1)) }
            let average = Double(differences.reduce(0, +)) / Double(differences.count)
            if average > worst { (worst, where_) = (average, time) }
            far = max(far, differences.count { $0 > 24 })
        }
        let ordered = zip(a, a.dropFirst()).allSatisfy { $0.time < $1.time }
        let lengths = try await (AVURLAsset(url: made).load(.duration).seconds, AVURLAsset(url: right).load(.duration).seconds)
        check("\(name): every moment looks the same", worst < 1.5 && far < 20 && ordered, String(format: "%.2f of 255 at %.2f s, %d places, %d and %d pictures", worst, where_, far, a.count, b.count))
        check("\(name): as long", abs(lengths.0 - lengths.1) < 0.02 && abs((a.last?.time ?? 0) - (b.last?.time ?? 0)) < 0.04, String(format: "%.3f and %.3f s", lengths.0, lengths.1))
    }

    /// A film of somebody at work, in a store, and what is drawn on it.
    @MainActor
    private struct Bench {
        let store: ZoomStore, file: URL, right: URL, id: String
        let arrow = mark(ArrowAnnotation(start: CGPoint(x: 300, y: 300), end: CGPoint(x: 600, y: 500), color: .systemRed, strokeWidth: 6), 10...13)
        let cover = mark(BlurAnnotation(bounds: CGRect(x: 200, y: 200, width: 300, height: 120), color: .black), 21...23)

        @MainActor
        init?(_ folder: URL) async throws {
            (store, file, right) = (ZoomStore(folder: folder.appendingPathComponent("app")), folder.appendingPathComponent("demo.mp4"), folder.appendingPathComponent("right.mp4"))
            let activity = try await ZoomTests.demo(file)
            guard let id = await store.add(file, activity: activity, size: CGSize(width: 2520, height: 1636), quality: .balanced) else { return nil }
            self.id = id
        }

        @MainActor
        func make(_ name: String, _ look: VideoLook, pieces: Bool? = true) async throws {
            let began = Date()
            store.want(look, id, file: file)
            await store.finish(id)
            let took = Date().timeIntervalSince(began), notes = VideoPieces.notes.withLock { $0 }
            guard let entry = store.entry(id), entry.look == look else { return check("\(name): it is made", false) }
            let whole = try await atOnce(store.film(id, of: file), entry, look, into: right)
            check("\(name): made of pieces", pieces == nil || store.usedPieces == pieces, String(format: "%.2f s instead of %.2f, ", took, whole) + notes)
            try await compare(name, file, right)
            try? FileManager.default.removeItem(at: right)
        }
    }

    private static func changes(_ folder: URL) async throws {
        guard let bench = try await Bench(folder) else { return check("a recording", false) }
        let (arrow, cover) = (bench.arrow, bench.cover)
        var look = VideoLook()
        look.edits.marks = [arrow]
        try await bench.make("an arrow on a new recording", look)
        look.edits.marks = [arrow, cover]
        try await bench.make("then a cover", look)
        look.edits.marks = [cover]
        try await bench.make("the arrow gone again", look)
        look.edits.cut = 5.3...27.1
        try await bench.make("then shorter", look)
        look.zooms = true
        look.closer = 1.75
        try await bench.make("then with the zoom", look, pieces: nil)
        look.edits.marks = [cover, arrow]
        try await bench.make("and an arrow again", look)
    }

    /// The middle cut out, and parts that run faster.
    private static func cuts(_ folder: URL) async throws {
        guard let bench = try await Bench(folder) else { return check("a recording", false) }
        var look = VideoLook(edits: VideoEdits(marks: [bench.arrow, bench.cover], paces: [Pace(range: 6.1...9.4, speed: 0), Pace(range: 14...18, speed: 4)]))
        try await bench.make("cut and faster", look)
        look.edits.paces.append(Pace(range: 24...26, speed: 0))
        try await bench.make("one more cut", look)
        look.edits.paces.removeFirst()
        try await bench.make("the first one back", look)
        look.edits.paces = []
        try await bench.make("all of it again", look)
        look = VideoLook(zooms: true, closer: 1.75, edits: VideoEdits(marks: [bench.arrow], cut: 2...27, paces: [Pace(range: 12.3...16.7, speed: 0), Pace(range: 19...23, speed: 2)]))
        try await bench.make("with the zoom", look, pieces: nil)
    }

    /// The recording runs, and the zoom is made behind it.
    private static func ahead(_ folder: URL) async throws {
        let demo = folder.appendingPathComponent("live.mp4"), activity = try await ZoomTests.demo(demo)
        var settings = RecordingSettings()
        settings.zooms = true
        let recorder = ScreenRecorder(rawURL: folder.appendingPathComponent("live.mov"), settings: settings), size = CGSize(width: 1512, height: 982)
        recorder.testSize(size)
        try recorder.testStart(size: CGSize(width: 2520, height: 1636))
        let ahead = ZoomAhead(recorder, closer: 1.75)
        await ahead.start()
        // As fast as it was filmed, and what somebody did is known only then.
        try await Task.detached {
            let asset = AVURLAsset(url: demo), reader = try AVAssetReader(asset: asset), output = try await AVAssetReaderTrackOutput(track: asset.loadTracks(withMediaType: .video)[0], outputSettings: ZoomPainter.attributes)
            reader.add(output)
            reader.startReading()
            let start = recorder.testNow
            while let sample = output.copyNextSampleBuffer() {
                guard let frame = sample.imageBuffer else { continue }
                let time = sample.presentationTimeStamp.seconds
                let wait = time - (recorder.testNow - start).seconds
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
                recorder.testFrame(frame)
                recorder.testActivity(activity.cut(to: 0...max(0.01, time)))
            }
        }.value
        let lost = recorder.lostPictures
        let length = try await recorder.stop(), stopped = Date(), made = await ahead.finish()
        let covered = made.pieces.reduce(0) { $0 + ($1.end - $1.start).seconds }
        check("made while it records", covered > length * 0.5 && lost == 0, String(format: "%.1f of %.1f s, %d pictures lost, ended in %.2f s; ", covered, length, lost, Date().timeIntervalSince(stopped)) + (await ahead.notes.joined(separator: ", ")))
        let file = folder.appendingPathComponent("done.mp4"), store = ZoomStore(folder: folder.appendingPathComponent("live-app"))
        try await RecordingFiles.export(AVURLAsset(url: recorder.rawURL), range: nil, to: file)
        guard let id = await store.add(file, activity: activity.cut(to: 0...max(0, length - 1.2)), size: size, quality: .balanced) else { return check("a live recording", false) }
        store.take(made, for: id)
        let look = VideoLook(zooms: true, closer: 1.75), began = Date()
        store.want(look, id, file: file)
        await store.finish(id)
        let took = Date().timeIntervalSince(began), notes = VideoPieces.notes.withLock { $0 }, right = folder.appendingPathComponent("live-right.mp4")
        guard let entry = store.entry(id), entry.look == look else { return check("the zoom is there", false) }
        let whole = try await atOnce(store.film(id, of: file), entry, look, into: right)
        check("the zoom is ready soon after", store.usedPieces, String(format: "%.2f s instead of %.2f, ", took, whole) + notes)
        try await compare("live", file, right)
        check("nothing is left behind", !FileManager.default.fileExists(atPath: made.folder.path))
    }

    /// The sound does not notice.
    private static func sound(_ folder: URL) async throws {
        let store = ZoomStore(folder: folder.appendingPathComponent("sound-app")), file = folder.appendingPathComponent("sound.mp4")
        try await RecordingTests.film(file, frames: 900, sounds: 1)
        let asset = AVURLAsset(url: file), size = try await asset.loadTracks(withMediaType: .video)[0].load(.naturalSize)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty, let id = await store.add(file, activity: RecordingActivity(points: size), size: size, quality: .balanced) else { return check("a recording with sound", false) }
        var look = VideoLook()
        look.edits.marks = [mark(RectangleAnnotation(bounds: CGRect(x: 40, y: 40, width: 80, height: 60), color: .systemRed, strokeWidth: 4), 5...6)]
        for (name, cut) in [("whole", nil), ("cut", 3.0...13.0)] as [(String, ClosedRange<Double>?)] {
            look.edits.cut = cut
            store.want(look, id, file: file)
            await store.finish(id)
            let film = store.film(id, of: file), right = folder.appendingPathComponent("sound-\(name).mp4")
            guard let entry = store.entry(id), entry.look == look else { return check("sound, \(name)", false) }
            _ = try await atOnce(film, entry, look, into: right)
            async let one = RecordingTests.samples(AVURLAsset(url: file), track: 0), two = RecordingTests.samples(AVURLAsset(url: right), track: 0)
            let (a, b) = try await (one, two)
            var away = 0.0
            for (x, y) in zip(a, b) { away += Double(abs(x - y)) }
            check("the sound is the same, \(name)", store.usedPieces && abs(a.count - b.count) < 1_100 && !a.isEmpty && away / Double(a.count) < 0.005, String(format: "%d and %d, %.4f apart", a.count, b.count, away / Double(max(a.count, 1))))
        }
    }
}
#endif
