#if DEBUG
import AppKit
import AVFoundation

/// Crop and marks on recordings, with made-up films. `--test-recording edit`.
/// Most of it is about covers: what somebody hides must not leave the app.
@MainActor
enum VideoEditTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  video edit: \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run() async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-video-edit-tests", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            times()
            guests()
            try notes()
            try await pictures(folder)
            try await store(folder.appendingPathComponent("store", isDirectory: true))
        } catch { check("tests", false, "\(error)") }
        return failures
    }

    private static let points = CGSize(width: 600, height: 400)

    private static func cover(_ rect: CGRect, _ color: NSColor? = nil, _ time: ClosedRange<Double>? = nil) -> VideoEdits.Mark {
        VideoEdits.Mark(mark: AnnotationStore.encode(BlurAnnotation(bounds: rect, color: color ?? .clear))!, time: time)
    }

    private static func box(_ rect: CGRect, _ color: NSColor, _ time: ClosedRange<Double>?) -> VideoEdits.Mark {
        VideoEdits.Mark(mark: AnnotationStore.encode(RectangleAnnotation(bounds: rect, color: color, strokeWidth: 30))!, time: time)
    }

    // MARK: - Rules

    private static func times() {
        let mark = VideoPlan.Time(range: 3...6), cover = VideoPlan.Time(range: 3...6, fades: false)
        check("a mark is all there in its time, and fades outside of it", mark.share(at: 3) == 1 && mark.share(at: 6) == 1 && abs(mark.share(at: 2.9) - 0.5) < 1e-9 && mark.share(at: 2.79) == 0 && mark.share(at: 6.21) == 0)
        check("a cover never fades", [2.98, 3, 4, 6, 6.02].map(cover.share) == [0, 1, 1, 1, 0])
        check("without a time it is always there", VideoPlan.Time().share(at: 1_000) == 1)
        check("a cut hides what is cut off", VideoEdits(cut: 2...8).hides && !VideoEdits(cut: 2...8).isEmpty && !VideoLook(edits: VideoEdits(cut: 2...8)).isPlain)
        let size = CGSize(width: 1_201, height: 799)
        var isRight = true
        for step in 0..<400 {
            let x = Double(step * 7 % 590), y = Double(step * 13 % 390), crop = CGRect(x: x, y: y, width: Double(step % 97 + 1), height: Double(step * 3 % 89 + 1)).intersection(CGRect(origin: .zero, size: points))
            let (part, out) = VideoPlan.part(crop, points: points, size: size)
            isRight = isRight && Int(out.width) % 2 == 0 && Int(out.height) % 2 == 0 && out.width >= 64 && out.height >= 64
                && part.minX >= 0 && part.minY >= 0 && part.maxX <= 1 + 1e-9 && part.maxY <= 1 + 1e-9
        }
        check("every crop is a size that a video can have", isRight)
        let left = RecordingActivity(items: [.init(start: 1, end: 1, box: CGRect(x: 0.6, y: 0.5, width: 0, height: 0)), .init(start: 3, end: 3, box: CGRect(x: 0.1, y: 0.5, width: 0, height: 0))], points: points)
            .inside(CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        check("clicks outside of the crop do not count", left.items.count == 1 && abs(left.items[0].box.minX - 0.2) < 1e-9 && left.points.width == 300)
    }

    private static func cover_(_ time: ClosedRange<Double>?) -> VideoEdits.Mark { cover(CGRect(x: 0, y: 0, width: 50, height: 50), nil, time) }

    /// Marks and clicks anywhere: no mark is ever cut off by the zoom.
    private static func guests() {
        var state: UInt64 = 11, lost = 0, zooms = 0, slowest = 0.0
        func next() -> Double { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Double(state >> 33) / Double(1 << 31) }
        for _ in 0..<200 {
            var time = 1.0, items: [RecordingActivity.Item] = []
            while time < 55 { items.append(.init(start: time, end: time, box: CGRect(x: next(), y: next(), width: 0, height: 0))); time += 0.5 + next() * 9 }
            let marks = (0..<4).map { _ in
                let start = next() * 55
                return ZoomCamera.Guest(box: CGRect(x: next() * 0.8, y: next() * 0.8, width: next() * 0.3, height: next() * 0.3), start: start, end: start + 4)
            }
            let began = Date()
            let camera = ZoomCamera(RecordingActivity(items: items, points: CGSize(width: 1512, height: 982)), length: 60, most: 1.75, keeping: marks)
            slowest = max(slowest, Date().timeIntervalSince(began))
            zooms += camera.steps.count
            for mark in marks {
                let box = mark.box.intersection(ZoomCamera.whole)
                for step in 0...80 where !camera.view(at: mark.start + Double(step) / 20).insetBy(dx: -0.02, dy: -0.02).contains(box) { lost += 1 }
            }
        }
        check("the zoom never cuts off a mark", lost == 0 && zooms > 400, String(format: "%d moments, %d movements, at most %.0f ms", lost, zooms, slowest * 1000))
    }

    /// Notes of older versions, and what an older version makes of new ones.
    private static func notes() throws {
        let old = #"{"activity":{"items":[{"start":2,"end":2.1,"box":[[0.2,0.3],[0,0]]}],"points":[1512,982]},"length":30,"film":[3024,1964],"size":[2520,1636],"quality":"balanced","isOn":true,"file":{"bytes":12345,"date":819776449.02}}"#
        let entry = try JSONDecoder().decode(ZoomStore.Entry.self, from: Data(old.utf8))
        check("a note of the version before opens", entry.look == VideoLook(zooms: true) && entry.wanted == entry.look && entry.isReady && entry.knowsClicks && entry.file.bytes == 12_345)
        struct Old: Codable { var isOn = false }
        func opensInOld(_ entry: ZoomStore.Entry) -> Bool { (try? JSONDecoder().decode(Old.self, from: JSONEncoder().encode(entry))) != nil }
        var covered = entry
        covered.wanted.edits.marks = [cover_(nil)]
        check("an older Captura leaves a covered video alone", opensInOld(entry) && !opensInOld(covered))
        let again = try JSONDecoder().decode(ZoomStore.Entry.self, from: JSONEncoder().encode(covered))
        check("covers come back from the disk", again.wanted == covered.wanted && again.look == entry.look && !again.isReady)
        var broken = covered.wanted
        broken.edits.marks[0].mark.bounds = nil
        check("no video is made without a mark that cannot be read", (try? VideoPlan(entry, broken)) == nil)
    }

    // MARK: - Pictures

    /// Stripes, two pixels wide: whatever leaks shows at once. One new picture
    /// after ten seconds, and nothing in between.
    static func stripes(_ url: URL, size: CGSize = CGSize(width: 1_200, height: 800), pictures: Int = 2, each: Double = 10, pixel: (Int, Int) -> UInt32 = { ($0 / 4 + $1 / 4) % 2 == 0 ? 0xFFFFFFFF : 0xFF000000 }) async throws {
        let raw = url.deletingPathExtension().appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: raw, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height), AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: ScreenRecorder.compression(size: size, quality: .high, fps: 30),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { throw RecordingError.noFrames }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<Int(size.height) {
            let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<Int(size.width) { row[x] = pixel(x, y) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for index in 0..<pictures {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(index) * each, preferredTimescale: 600))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: Double(pictures) * each, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
        try await RecordingFiles.export(AVURLAsset(url: raw), range: nil, to: url)
        try FileManager.default.removeItem(at: raw)
    }

    private static func picture(_ url: URL, at time: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// The darkest and the brightest place in a part of a picture, from 0 to 1
    /// from the top left.
    private static func range(_ image: CGImage, _ part: CGRect) -> (low: Int, high: Int) {
        let pixels = CGRect(x: part.minX * Double(image.width), y: part.minY * Double(image.height), width: part.width * Double(image.width), height: part.height * Double(image.height)).integral
        guard let cut = image.cropping(to: pixels) else { return (0, 255) }
        var data = [UInt8](repeating: 0, count: cut.width * cut.height)
        CGContext(data: &data, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: cut.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?
            .draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
        return (Int(data.min() ?? 0), Int(data.max() ?? 255))
    }

    private static func render(_ film: URL, _ entry: ZoomStore.Entry, _ look: VideoLook, _ name: String) async throws -> URL {
        let result = film.deletingLastPathComponent().appendingPathComponent("\(name).mp4")
        try? FileManager.default.removeItem(at: result)
        try await VideoTrimmer.zoom(AVURLAsset(url: film), .init(plan: VideoPlan(entry, look), bitRate: 30_000_000, painter: ZoomPainter.shared!), into: result)
        return result
    }

    private static func pictures(_ folder: URL) async throws {
        guard ZoomPainter.shared != nil else { return check("this Mac can draw it", false) }
        let film = folder.appendingPathComponent("stripes.mp4")
        try await stripes(film)
        guard let stamp = ZoomStore.FileStamp(film) else { return }
        let clicks = RecordingActivity(items: [.init(start: 2, end: 2, box: CGRect(x: 0.45, y: 0.55, width: 0, height: 0)), .init(start: 14, end: 14, box: CGRect(x: 0.5, y: 0.5, width: 0, height: 0))], points: CGSize(width: 1_200, height: 800))
        var entry = ZoomStore.Entry(activity: RecordingActivity(items: [], points: points), length: 20, film: CGSize(width: 1_200, height: 800), size: CGSize(width: 1_200, height: 800), quality: "high", file: stamp)
        // In the middle, 200 by 100 points.
        let place = CGRect(x: 200, y: 150, width: 200, height: 100), inside = CGRect(x: 0.34, y: 0.385, width: 0.32, height: 0.23)

        // The film stands still for ten seconds, and the cover comes and goes in them.
        let timed = try await render(film, entry, VideoLook(edits: VideoEdits(marks: [cover(place, .black, 3...6)])), "timed")
        var seen: [Bool] = []
        for time in [2.5, 2.97, 3.0, 4.5, 6.0, 6.05, 9.0] { seen.append(range(try await picture(timed, at: time), inside).high < 40) }
        check("over a still film a cover comes and goes in time", seen == [false, false, true, true, true, false, false], "\(seen)")

        // What moves over it, and what cuts it.
        for (name, color) in [("a blur", nil), ("a color", NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))] as [(String, NSColor?)] {
            entry.activity = clicks
            var edits = VideoEdits(marks: [cover(CGRect(x: 400.6, y: 300.4, width: 401, height: 199.3), color)]), worst = 0
            // Its place, a little smaller than its rounded edge.
            let exact = CGRect(x: 401 / 1_200.0, y: 1 - 499.5 / 800, width: 400 / 1_200.0, height: 199 / 800.0)
            for crop in [nil, CGRect(x: 100, y: 60, width: 1_001, height: 667)] {
                edits.crop = crop
                let look = VideoLook(zooms: true, edits: edits), plan = try VideoPlan(entry, look), file = try await render(film, entry, look, "leak")
                for time in [0.0, 1.3, 1.7, 2.1, 3.5, 9.9, 13.9, 19.8] {
                    let view = plan.view(at: time)
                    // Three pixels of the result: the filter and the encoder mix neighbors.
                    let shown = CGRect(x: (exact.minX - view.minX) / view.width, y: (exact.minY - view.minY) / view.height, width: exact.width / view.width, height: exact.height / view.height)
                        .insetBy(dx: 3 / plan.size.width, dy: 3 / plan.size.height).intersection(ZoomCamera.whole)
                    let (low, high) = range(try await picture(file, at: time), shown)
                    worst = max(worst, high - low)
                }
                if crop != nil { check("a crop and a zoom are there, for \(name)", plan.size.width < 1_200 && !plan.camera.steps.isEmpty) }
            }
            check("under \(name) nothing is seen, also at its edge while it zooms", worst < 26, "\(worst) of 255 between the darkest and the brightest place")
        }

        // The colors people chose.
        entry.activity = RecordingActivity(items: [], points: points)
        let colors: [NSColor] = [.init(srgbRed: 1, green: 69 / 255, blue: 58 / 255, alpha: 1), .init(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1), .init(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1)]
        let marks = colors.enumerated().flatMap { index, color in [cover(CGRect(x: 20 + index * 190, y: 220, width: 150, height: 150), color), box(CGRect(x: 40 + index * 190, y: 60, width: 120, height: 100), color, 0...20)] }
        let colored = try await picture(try await render(film, entry, VideoLook(edits: VideoEdits(marks: marks)), "colors"), at: 5)
        var far = 0
        for (index, color) in colors.enumerated() {
            let parts = AnnotationStore.rgba(color).map { Int(($0 * 255).rounded()) }, wanted = parts[0] << 16 | parts[1] << 8 | parts[2]
            // In the middle of the cover, and in the left side of the box.
            for (x, y) in [(95.0 + Double(index) * 190, 295.0), (40.0 + Double(index) * 190, 110.0)] {
                let now = ZoomTests.color(colored, x / 600, y / 400) // from the bottom
                far = max(far, [16, 8, 0].map { abs((now >> $0 & 255) - (wanted >> $0 & 255)) }.max()!)
            }
        }
        check("covers and marks have the color that was chosen", far <= 4, "\(far) of 255 away")

        // Black letters stay black under a marker.
        var paper = VideoEdits(marks: [.init(mark: AnnotationStore.encode(HighlightAnnotation(bounds: CGRect(x: 100, y: 100, width: 400, height: 200), color: .init(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)))!, time: nil)])
        paper.crop = nil
        let marked = try await picture(try await render(film, entry, VideoLook(edits: paper), "marker"), at: 5), light = range(marked, CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2))
        check("a highlight keeps black black", light.low < 45 && light.high > 200 && light.high < 250, "\(light)")

        // Paper on the left, a dark page on the right, both with bars for letters.
        let pages = folder.appendingPathComponent("pages.mp4")
        try await stripes(pages) { x, _ in x < 600 ? (x % 40 < 12 ? 0xFF000000 : 0xFFFFFFFF) : (x % 40 < 12 ? 0xFFFFFFFF : 0xFF1E1E1E) }
        if let stamp = ZoomStore.FileStamp(pages) {
            let entry = ZoomStore.Entry(activity: RecordingActivity(items: [], points: points), length: 20, film: CGSize(width: 1_200, height: 800), size: CGSize(width: 1_200, height: 800), quality: "high", file: stamp)
            let marks = [40.0, 340.0].map { x in
                VideoEdits.Mark(mark: AnnotationStore.encode(HighlightAnnotation(bounds: CGRect(x: x, y: 100, width: 200, height: 200), color: .init(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)))!, time: nil)
            }
            let pointer = VideoEdits.Mark(mark: AnnotationStore.encode(PointerAnnotation(tip: CGPoint(x: 100, y: 380), shape: .arrow, size: 8))!, time: 3...8)
            let made = try await render(pages, entry, VideoLook(edits: VideoEdits(marks: marks + [pointer])), "dark"), shown = try await picture(made, at: 5), early = try await picture(made, at: 1)
            let body = [early, shown].map { ZoomTests.color($0, 226 / 1_200, 0.81) & 255 }
            check("a pointer is in the film for its time", body[0] > 200 && body[1] < 45, "\(body)")
            // From the film itself. Not exact: it is mixed in the colors of the film.
            let bare = try await picture(pages, at: 5)
            func parts(_ image: CGImage, _ x: Double) -> [Double] {
                let color = ZoomTests.color(image, x / 1_200, 0.5)
                return [16, 8, 0].map { Double(color >> $0 & 255) / 255 }
            }
            let ink = [1, 0.8, 0]
            var far = 0.0, seen: [String] = []
            // Paper, a letter on it, the dark page, and a letter on that.
            for (x, isDark) in [(226.0, false), (206, false), (826, true), (806, true)] {
                let before = parts(bare, x), now = parts(shown, x)
                let wanted = zip(before, ink).map { isDark ? $0 + 0.4 * $1 * (1 - $0) : $0 * (1 - 0.4 * (1 - $1)) }
                far = max(far, zip(now, wanted).map { abs($0 - $1) * 255 }.max()!)
                seen.append("\(before.map { Int($0 * 255) }) \(now.map { Int($0 * 255) })")
            }
            check("on a dark page a highlight gives light, and white letters stay white", far <= 14, "\(far) of 255 away: \(seen)")
        }

        // Two lights with their own time, one after the other.
        func spot(_ x: CGFloat, _ time: ClosedRange<Double>?) -> VideoEdits.Mark {
            .init(mark: AnnotationStore.encode(SpotlightAnnotation(bounds: CGRect(x: x, y: 150, width: 150, height: 100), radius: 8))!, time: time)
        }
        let lit = VideoLook(edits: VideoEdits(marks: [spot(50, 3...6), spot(400, 5...8)])), spots = try await render(film, entry, lit, "spots")
        let left = CGRect(x: 0.1, y: 0.4, width: 0.2, height: 0.2), right = CGRect(x: 0.69, y: 0.4, width: 0.2, height: 0.2), rest = CGRect(x: 0.4, y: 0.05, width: 0.2, height: 0.2)
        var shown: [String] = []
        for time in [2.5, 4, 5.5, 7, 9.0] {
            let now = try await picture(spots, at: time)
            shown.append([left, right, rest].map { range(now, $0).high > 200 ? "1" : range(now, $0).high < 120 ? "0" : "?" }.joined())
        }
        check("a spotlight comes and goes, and two share the darkness", shown == ["111", "100", "110", "010", "111"], "\(shown)")
        let plan = try VideoPlan(entry, lit)
        check("only while it comes and goes every picture is new", plan.isMoving(at: 2.9) && !plan.isMoving(at: 4) && plan.isMoving(at: 4.9) && !plan.isMoving(at: 7) && plan.layers.count == 1)
        let cropped = [spot(50, nil), spot(400, nil)].map { (try? VideoPlan(entry, VideoLook(edits: VideoEdits(crop: CGRect(x: 300, y: 50, width: 300, height: 300), marks: [$0]))).layers.count) ?? -1 }
        check("a light outside the crop does not darken the video", cropped == [0, 1], "\(cropped)")
        // While the film goes closer the light stays on its place.
        entry.activity = clicks
        let near = VideoLook(zooms: true, edits: VideoEdits(marks: [.init(mark: AnnotationStore.encode(SpotlightAnnotation(bounds: CGRect(x: 480, y: 300, width: 300, height: 160), radius: 8))!, time: nil)])), close = try VideoPlan(entry, near), closer = try await render(film, entry, near, "near")
        var worst = (inside: 255, outside: 0)
        for time in [1.3, 2.1, 3.5, 14.5] {
            let view = close.view(at: time), now = try await picture(closer, at: time), area = CGRect(x: 0.4, y: 0.425, width: 0.25, height: 0.2)
            let seen = CGRect(x: (area.minX - view.minX) / view.width, y: (area.minY - view.minY) / view.height, width: area.width / view.width, height: area.height / view.height)
            let inner = seen.insetBy(dx: 0.03, dy: 0.05).intersection(ZoomCamera.whole), below = CGRect(x: seen.minX, y: seen.maxY + 0.02, width: seen.width, height: 0.06).intersection(ZoomCamera.whole)
            if !inner.isNull { worst.inside = min(worst.inside, range(now, inner).high) }
            if !below.isNull, below.height > 0.03 { worst.outside = max(worst.outside, range(now, below).high) }
        }
        check("the light goes along with the zoom", worst.inside > 200 && (1..<140).contains(worst.outside) && !close.camera.steps.isEmpty, "\(worst)")
    }

    // MARK: - Files in the person's folder

    private static func store(_ folder: URL) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let home = folder.appendingPathComponent("app"), movies = folder.appendingPathComponent("movies", isDirectory: true)
        try manager.createDirectory(at: movies, withIntermediateDirectories: true)
        let store = ZoomStore(folder: home), film = folder.appendingPathComponent("film.mp4")
        try await stripes(film, pictures: 60, each: 0.5)
        let plain = try Data(contentsOf: film)
        func recording(_ name: String) async throws -> (file: URL, id: String) {
            let file = movies.appendingPathComponent("\(name).mp4")
            try manager.copyItem(at: film, to: file)
            guard let id = await store.add(file, activity: RecordingActivity(points: points), size: CGSize(width: 1_200, height: 800), quality: .balanced) else { throw RecordingError.noFrames }
            return (file, id)
        }
        let black = VideoLook(edits: VideoEdits(marks: [cover(CGRect(x: 150, y: 100, width: 300, height: 200), .black)]))
        func isCovered(_ file: URL) async throws -> Bool { range(try await picture(file, at: 10), CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)).high < 40 }
        func kept(_ id: String) -> Bool { manager.fileExists(atPath: home.appendingPathComponent("Captura/Zoom/\(id).mp4").path) }
        func running(_ id: String) async { for _ in 0..<2_000 where store.jobs[id] != nil && store.jobs[id]?.percent == nil { try? await Task.sleep(for: .milliseconds(1)) } }
        let board = NSPasteboard(name: NSPasteboard.Name("dev.arthurmachado.Captura.edit-test-\(ProcessInfo.processInfo.processIdentifier)"))
        defer { board.releaseGlobally() }
        func copied() -> String? { (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent }

        // Nobody clicked in it: the film stays anyway.
        let a = try await recording("a")
        store.want(black, a.id, file: a.file)
        let early = store.isReady(a.id) || store.handOut(a.file, a.id) != nil
        await store.finish(a.id)
        var isRight = try await isCovered(a.file)
        check("a cover is in the file, and the film is kept", isRight && kept(a.id) && (try? Data(contentsOf: store.film(a.id, of: a.file))) == plain && store.isReady(a.id))
        check("until then the file stays in the app", !early && store.handOut(a.file, a.id) == a.file)
        store.tidy(a.id)
        check("closing the window keeps the film", kept(a.id))
        store.want(VideoLook(), a.id, file: a.file)
        await store.finish(a.id)
        check("without the cover it is the old file again", (try? Data(contentsOf: a.file)) == plain && !kept(a.id) && store.isReady(a.id))

        // Copied before it was covered.
        store.copy(a.file, a.id, to: board)
        let before = copied()
        store.note(black, a.id, file: a.file)
        let after = copied()
        store.want(black, a.id, file: a.file)
        await store.finish(a.id)
        isRight = try await isCovered(a.file)
        check("what was copied before is taken back until it is covered", before == "a.mp4" && after == nil && copied() == "a.mp4" && isRight)

        store.note(VideoLook(edits: VideoEdits(marks: black.edits.marks + [box(CGRect(x: 20, y: 20, width: 80, height: 60), .red, 2...6)])), a.id, file: a.file)
        let isTaken = copied() == nil
        store.note(black, a.id, file: a.file)
        store.deliverWaiting(a.id)
        check("and comes back when the change is undone", isTaken && copied() == "a.mp4")

        // Quitting in the middle, and the next start.
        let b = try await recording("b")
        store.want(black, b.id, file: b.file)
        store.copy(b.file, b.id, to: board)
        await running(b.id)
        await store.cancelAll()
        check("quitting gives no uncovered video away", copied() == nil && !store.isReady(b.id) && (try? Data(contentsOf: b.file)) == plain)
        let next = ZoomStore(folder: home)
        next.clean(keeping: [])
        next.resume()
        let goesOn = next.jobs[b.id] != nil && next.jobs.count == 1 && next.uncovered == [b.id]
        await next.finish(b.id)
        isRight = try await isCovered(b.file)
        check("and the next start goes on with it", goesOn && isRight && next.isReady(b.id))

        // A folder that takes nothing.
        let c = try await recording("c")
        store.want(black, c.id, file: c.file)
        store.copy(c.file, c.id, to: board)
        await running(c.id)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: movies.path)
        await store.finish(c.id)
        let said = HUD.message
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: movies.path)
        check("a failure gives nothing away, and says so", copied() == nil && !store.isReady(c.id) && said.contains("still shows what you covered") && store.jobs.isEmpty && (try? Data(contentsOf: c.file)) == plain, said)
        store.resume()
        check("it does not try again by itself", store.jobs.isEmpty)
        store.copy(c.file, c.id, to: board)
        await store.finish(c.id)
        isRight = try await isCovered(c.file)
        check("but when somebody copies it", copied() == "c.mp4" && isRight)

        // The Mac goes down while the file is replaced: before it, and after it.
        let d = try await recording("d")
        func note(_ id: String, _ change: (inout ZoomStore.Entry) -> Void) throws {
            let url = home.appendingPathComponent("Captura/Zoom/\(id).json")
            var entry = try JSONDecoder().decode(ZoomStore.Entry.self, from: Data(contentsOf: url))
            change(&entry)
            try JSONEncoder().encode(entry).write(to: url)
        }
        let coveredStamp = ZoomStore.FileStamp(c.file)!, plainStamp = ZoomStore.FileStamp(d.file)!
        try note(d.id) { $0.wanted = black; $0.path = d.file.path; $0.next = .init(file: coveredStamp, look: black, film: $0.film) }
        let second = ZoomStore(folder: home)
        second.resume()
        let doesAgain = second.jobs[d.id] != nil
        await second.finish(d.id)
        isRight = try await isCovered(d.file)
        check("a crash just before the new file: it is made again", doesAgain && isRight && second.isReady(d.id))
        try note(d.id) { $0.next = .init(file: $0.file, look: black, film: $0.film); $0.file = plainStamp; $0.look = VideoLook() }
        let third = ZoomStore(folder: home)
        check("a crash just after it: it is known", third.look(d.id, file: d.file)?.isReady == true && kept(d.id))

        // Renamed in Finder while it is made: the work goes on under the new name.
        let g = try await recording("g"), renamed = movies.appendingPathComponent("holiday.mp4")
        var moves: [String] = []
        store.onMove = { old, new, _ in moves = [old.lastPathComponent, new.lastPathComponent] }
        store.want(black, g.id, file: g.file)
        store.copy(g.file, g.id, to: board)
        await running(g.id)
        try manager.moveItem(at: g.file, to: renamed)
        await store.finish(g.id)
        isRight = try await isCovered(renamed)
        check("a new name in Finder does not stop the cover", isRight && store.isReady(g.id) && moves == ["g.mp4", "holiday.mp4"] && copied() == "holiday.mp4" && !manager.fileExists(atPath: g.file.path))

        // A disk so full that not even the wish can be written.
        let h = try await recording("h"), notes = home.appendingPathComponent("Captura/Zoom")
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: notes.path)
        let isNoted = store.note(black, h.id, file: h.file), isOut = store.handOut(h.file, h.id) != nil
        store.want(black, h.id, file: h.file)
        store.copy(h.file, h.id, to: board)
        await store.finish(h.id)
        let isGivenAway = copied() != nil || store.isReady(h.id)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: notes.path)
        check("a full disk gives nothing away either", !isNoted && !isOut && !isGivenAway && store.uncovered.contains(h.id))
        store.tryAgain(h.id, h.file)
        await store.finish(h.id)
        isRight = try await isCovered(h.file)
        check("and later it is covered", isRight && store.isReady(h.id) && !store.uncovered.contains(h.id) && ZoomStore(folder: home).entry(h.id)?.look == black)

        // A film larger than its file, without clicks: a cover, then none, then one again.
        let i = movies.appendingPathComponent("i.mp4")
        try manager.copyItem(at: film, to: i)
        guard let large = await store.add(i, activity: RecordingActivity(points: points), size: CGSize(width: 900, height: 600), quality: .balanced) else { return }
        for look in [black, VideoLook(zooms: true), black] { store.want(look, large, file: i); await store.finish(large) }
        let corner = range(try await picture(i, at: 10), CGRect(x: 0.26, y: 0.26, width: 0.48, height: 0.48)), beside = range(try await picture(i, at: 10), CGRect(x: 0.05, y: 0.05, width: 0.18, height: 0.18))
        check("a cover is at its place, also when the film was larger", corner.high < 40 && beside.high > 150 && store.entry(large)?.film == store.entry(large)?.size, "\(corner), \(beside)")
        var wrong: CVPixelBuffer?, target: CVPixelBuffer?
        for (size, buffer) in [((1_200, 800), 0), ((900, 600), 1)] {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, size.0, size.1, ZoomPainter.pixelFormat, ZoomPainter.attributes as CFDictionary, &made)
            if buffer == 0 { wrong = made } else { target = made }
        }
        if let wrong, let target, let entry = store.entry(large) {
            check("no cover is painted on a film of another size", try !ZoomPainter.shared!.draw(wrong, VideoPlan(entry, black), at: 1, into: target))
        }

        // Clear Recents in the middle, and then the Mac goes down.
        let j = try await recording("j")
        store.want(black, j.id, file: j.file)
        await running(j.id)
        store.leave(j.id)
        await store.cancelAll()
        let isRemembered = store.entry(j.id)?.isReady == false
        let fourth = ZoomStore(folder: home)
        fourth.resume()
        await fourth.finish(j.id)
        isRight = try await isCovered(j.file)
        check("clearing Recents does not forget a cover", isRemembered && isRight)

        // Somebody goes on drawing while the file is made.
        let e = try await recording("e")
        store.want(black, e.id, file: e.file)
        await running(e.id)
        var more = black
        more.edits.marks.append(box(CGRect(x: 20, y: 20, width: 80, height: 60), .red, 2...6))
        store.note(more, e.id, file: e.file)
        await store.finish(e.id)
        check("work that ends does not forget newer marks", store.entry(e.id)?.wanted == more && store.entry(e.id)?.look == black && !store.isReady(e.id))
        store.leave(e.id)
        store.clean(keeping: [])
        check("nor does clearing Recents", store.entry(e.id) != nil && kept(e.id))

        // An older recording.
        let f = movies.appendingPathComponent("f.mp4")
        try manager.copyItem(at: film, to: f)
        let adopted = await store.adopt(f), entry = adopted.flatMap(store.entry)
        check("an older recording can be changed too", entry.map { !$0.knowsClicks && $0.activity.points.width == 1_200 && $0.isReady } == true)
        let left = Set((try? manager.contentsOfDirectory(atPath: movies.path)) ?? [])
        check("only the videos are in the folder", left == ["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4", "f.mp4", "h.mp4", "holiday.mp4", "i.mp4", "j.mp4"], left.sorted().joined(separator: ", "))
    }
}
#endif
