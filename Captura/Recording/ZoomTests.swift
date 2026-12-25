#if DEBUG
import AppKit
import AVFoundation

/// The zoom on clicks, with made-up films and made-up clicks.
/// `--test-recording zoom`.
@MainActor
enum ZoomTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  zoom: \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run() async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-zoom-tests", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        rules()
        anyClicks()
        remembering()
        do {
            try await file(folder)
            try await store(folder.appendingPathComponent("store", isDirectory: true))
            try await sizes(folder.appendingPathComponent("sizes", isDirectory: true))
        } catch { check("tests", false, "\(error)") }
        return failures
    }

    // MARK: - The camera

    private nonisolated static let screen = CGSize(width: 1512, height: 982)

    private nonisolated static func click(_ time: Double, _ x: Double, _ y: Double, until end: Double? = nil, to: CGPoint? = nil, typed: Double? = nil) -> RecordingActivity.Item {
        let start = CGPoint(x: x, y: y)
        return .init(start: time, end: end ?? time + 0.08, box: CGRect(origin: start, size: .zero).union(CGRect(origin: to ?? start, size: .zero)), typed: typed)
    }

    private nonisolated static func camera(_ items: [RecordingActivity.Item], length: Double, most: Double = 1.75) -> ZoomCamera {
        ZoomCamera(RecordingActivity(items: items, points: screen), length: length, most: most)
    }

    private static func rules() {
        func text(_ camera: ZoomCamera) -> String { camera.steps.map { String(format: "%.1f s: %.2fx", $0.time, 1 / $0.side) }.joined(separator: ", ") }
        func times(_ camera: ZoomCamera, _ wanted: [Double]) -> Bool {
            camera.steps.count == wanted.count && zip(camera.steps, wanted).allSatisfy { abs($0.time - $1) < 0.11 }
        }
        let one = camera([click(4, 0.3, 0.4)], length: 10)
        check("one click: closer before it, back after it", times(one, [3.2, 6.2]) && abs(one.steps[0].side - 1 / 1.75) < 1e-6, text(one))
        check("it has arrived when the click happens", one.view(at: 4).width < 1 / 1.75 + 0.03 && one.view(at: 4).contains(CGPoint(x: 0.3, y: 0.4)))
        let early = camera([click(0.2, 0.3, 0.4)], length: 10)
        check("the video begins with the whole picture", times(early, [0.5, 2.5]), text(early))
        check("nothing starts just before the end", camera([click(9.5, 0.3, 0.4)], length: 10).steps.isEmpty)
        check("it does not turn back at the very end", times(camera([click(7, 0.3, 0.4)], length: 10), [6.2]))
        let slow = camera((0..<4).map { click(3 + Double($0) * 6.2, $0 % 2 == 0 ? 0.1 : 0.9, 0.5) }, length: 26)
        check("clicks some seconds apart do not go in and out", slow.steps.count <= 2, text(slow))
        let typing = camera([click(3, 0.3, 0.4, typed: 9)], length: 20)
        check("it stays while somebody types", times(typing, [2.2, 10.2]), text(typing))
        check("a small picture gets no zoom", camera([click(4, 0.3, 0.4)], length: 10, most: ZoomCamera.most(points: CGSize(width: 600, height: 380), film: screen, file: screen)).steps.isEmpty)
        let points = CGSize(width: 1512, height: 982), film = CGSize(width: 2560, height: 1662)
        check("it goes as close as somebody wants", ZoomCamera.most(points: points, film: film, file: film) == 1.75 && ZoomCamera.most(points: points, film: film, file: film, wish: 1.4) == 1.4 && abs(ZoomCamera.most(points: points, film: film, file: film, wish: 2.5) - 2.2) < 1e-6)

        // The way of the pointer, thirty times a second.
        func going(_ length: Double, _ clicks: [Double], most: Double = 1.75, _ guests: [ZoomCamera.Guest] = [], _ place: (Double) -> CGPoint) -> ZoomCamera {
            var activity = RecordingActivity(points: screen)
            for index in 0..<Int(length * 30) { activity.move(to: place(Double(index) / 30), time: Double(index) / 30) }
            for time in clicks { activity.press(at: place(time), time: time) }
            return ZoomCamera(activity, length: length, most: most, keeping: guests)
        }
        func way(_ time: Double) -> CGPoint {
            let share = ZoomCamera.ease((time - 4.5) / 1.5)
            return CGPoint(x: 0.15 + 0.7 * share, y: 0.25 + 0.5 * share)
        }
        for most in [1.4, 1.75, 2.5] {
            let along = going(14, [3, 8], most: most) { way($0) }, from = along.view(at: 4), to = along.view(at: 7)
            let isThere = stride(from: 3.0, through: 9, by: 1.0 / 60).allSatisfy { along.view(at: $0).contains(way($0)) }
            check("the view goes along with the pointer, \(most) times", isThere && along.steps.count == 2 && to.midX - from.midX > 0.5 * (1 - 1 / most), String(format: "%.2f to %.2f", from.midX, to.midX))
        }
        let along = going(14, [3, 8]) { way($0) }
        check("it sets off before the pointer does", along.view(at: 4.5).midX > along.view(at: 3.6).midX + 0.004)
        let trembling = going(12, [4]) { CGPoint(x: 0.4 + 0.012 * sin($0 * 9), y: 0.5 + 0.012 * cos($0 * 7)) }
        check("it stands still while the pointer trembles", stride(from: 4.5, to: 6, by: 0.1).allSatisfy { !trembling.isMoving(at: $0) })
        let far = camera([click(4, 0.05, 0.1), click(7.5, 0.95, 0.9)], length: 14)
        check("an older recording goes from click to click", far.steps.count == 2 && far.view(at: 4).contains(CGPoint(x: 0.05, y: 0.1)) && far.view(at: 7.5).contains(CGPoint(x: 0.95, y: 0.9)) && abs(far.view(at: 5.8).midX - 0.5) < 0.2, text(far))
        let box = CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.2)
        let kept = going(14, [3, 8], [.init(box: box, start: 3, end: 7)]) { way($0) }
        check("a mark stays in the view", !kept.steps.isEmpty && stride(from: 3.0, through: 7, by: 0.05).allSatisfy { kept.view(at: $0).insetBy(dx: -2e-3, dy: -2e-3).contains(box) }, text(kept))
        check("a mark over everything keeps the whole picture", going(14, [3, 8], [.init(box: CGRect(x: 0.02, y: 0.1, width: 0.95, height: 0.2), start: 3, end: 7)]) { way($0) }.steps.isEmpty)
    }

    /// Five hundred recordings with clicks at any time and place.
    private static func anyClicks() {
        var outside = 0, overlaps = 0, fast = 0.0, lost = 0, clicks = 0, moves = 0
        // Side by side: 1.8 million pictures take minutes one after the other.
        let lock = NSLock()
        nonisolated(unsafe) var all: [Found] = []
        DispatchQueue.concurrentPerform(iterations: 500) { number in
            let found = anyClicks(number)
            lock.withLock { all.append(found) }
        }
        for one in all {
            (outside, overlaps, fast) = (outside + one.outside, overlaps + one.overlaps, max(fast, one.fast))
            (lost, clicks, moves) = (lost + one.lost, clicks + one.clicks, moves + one.moves)
        }
        check("the view never leaves the picture", outside == 0, "\(outside) of 1.8 million pictures")
        check("one movement ends before the next", overlaps == 0, "\(overlaps)")
        check("it goes in and out rarely, and moves softly", moves < 500 * 8 && fast < 2.6, String(format: "%.1f a minute, at most %.2f widths a second", Double(moves) / 500, fast))
        // The camera may still settle, so an edge can be cut for a moment.
        check("what is clicked is in the view", lost == 0, "\(lost) of \(clicks) are not")
    }

    private struct Found: Sendable { var outside = 0, overlaps = 0, fast = 0.0, lost = 0, clicks = 0, moves = 0 }

    private nonisolated static func anyClicks(_ number: Int) -> Found {
        var random = Numbers(state: UInt64(number + 1) &* 0x9E37_79B9_7F4A_7C15), found = Found()
        do {
            var time = 0.0, items: [RecordingActivity.Item] = []
            while true {
                time += pow(random.next(), 2) * 9 + 0.1
                guard time < 60 else { break }
                let x = random.next(), y = random.next(), isDrag = random.next() < 0.1
                items.append(click(time, x, y, until: isDrag ? time + 1 : nil, to: isDrag ? CGPoint(x: random.next(), y: random.next()) : nil, typed: random.next() < 0.2 ? time + random.next() * 6 : nil))
                time = items.last!.end
            }
            let camera = camera(items, length: 60)
            found.moves = camera.steps.count
            for (a, b) in zip(camera.steps, camera.steps.dropFirst()) where b.time < a.time + a.length - 1e-9 { found.overlaps += 1 }
            var before = ZoomCamera.whole
            for frame in 0...3_600 {
                let view = camera.view(at: Double(frame) / 60)
                if view.minX < -1e-9 || view.minY < -1e-9 || view.maxX > 1 + 1e-9 || view.maxY > 1 + 1e-9 { found.outside += 1 }
                found.fast = max(found.fast, abs(view.midX - before.midX) * 60 / view.width, abs(view.width - before.width) * 60 / view.width)
                before = view
            }
            for item in items {
                found.clicks += 1
                // Only the middle of a drag is known here.
                if item.box.size == .zero, !camera.view(at: item.start).insetBy(dx: -0.025, dy: -0.025).contains(item.box.origin) { found.lost += 1 }
            }
        }
        return found
    }

    private struct Numbers {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 33) / Double(1 << 31)
        }
    }

    private static func remembering() {
        var activity = RecordingActivity(points: screen)
        activity.type(time: 1)
        activity.press(at: CGPoint(x: 0.5, y: 0.5), time: 2)
        activity.drag(to: CGPoint(x: 0.7, y: 1.4), time: 2.5)
        activity.type(time: 4)
        activity.type(time: 9)
        let item = activity.items.first
        check("a drag is one place", activity.items.count == 1 && item?.box.maxX == 0.7 && item?.box.maxY == 1 && item?.end == 2.5)
        check("only typing right after a click counts", item?.typed == 4)
        activity.press(at: .zero, time: 12)
        let cut = activity.cut(to: 1.5...3).items
        check("a cut takes the clicks along", cut.count == 1 && cut[0].start == 0.5 && cut[0].end == 1 && cut[0].typed == 1.5)
        check("and leaves the others behind", activity.cut(to: 5...20).items.map(\.start) == [7])

        var walk = RecordingActivity(points: screen)
        for (time, x) in [(0.0, 0.1), (0.03, 0.1), (0.06, 0.1), (2.0, 0.4), (2.03, 0.5), (2.06, 1.5), (4, 0.9)] { walk.move(to: CGPoint(x: x, y: 0.5), time: time) }
        let spots = walk.path.map { String(format: "%.2f:%.1f", $0.time, $0.place.x) }.joined(separator: " ")
        check("the way of the pointer: only what is new, and it waits where it left", spots == "0.00:0.1 1.97:0.1 2.00:0.4 2.03:0.5 3.97:0.5 4.00:0.9", spots)
        let read = (try? JSONEncoder().encode(walk)).flatMap { try? JSONDecoder().decode(RecordingActivity.self, from: $0) }
        check("it is the same from the disk", read.map { $0.points == walk.points && zip($0.path, walk.path).allSatisfy { abs($0.time - $1.time) < 0.0011 && abs($0.place.x - $1.place.x) < 1e-4 } && $0.path.count == walk.path.count } == true)
        let half = walk.inside(CGRect(x: 0.4, y: 0, width: 0.4, height: 1)).path.map(\.place.x)
        check("in a part it waits at the edge", zip(half, [0, 0, 0, 0.25, 0.25, 1]).allSatisfy { abs($0 - $1) < 1e-9 } && half.count == 6, "\(half)")
        check("a cut knows where it was", walk.cut(to: 1...3).path.first == .init(time: 0, place: CGPoint(x: 0.1, y: 0.5)))
    }

    // MARK: - Files in the person's folder

    private static let clicks = (0..<9).map { click(2 + Double($0) * 6.6, $0 % 2 == 0 ? 0.2 : 0.8, 0.2) }

    /// A minute with nine zooms: long enough to disturb the work.
    private static func recording(_ folder: URL, _ store: ZoomStore, _ name: String, items: [RecordingActivity.Item] = clicks, size: CGSize = CGSize(width: 1200, height: 800)) async throws -> (file: URL, id: String, plain: Data) {
        let raw = folder.appendingPathComponent("\(name).mov"), file = folder.appendingPathComponent("\(name).mp4")
        try await film(raw, size: CGSize(width: 1200, height: 800), pictures: 120, each: 0.5)
        try await RecordingFiles.export(AVURLAsset(url: raw), range: nil, to: file)
        try FileManager.default.removeItem(at: raw)
        let activity = RecordingActivity(items: items, points: CGSize(width: 1200, height: 800))
        guard let id = await store.add(file, activity: activity, size: size, quality: .balanced) else { throw RecordingError.noFrames }
        return (file, id, try Data(contentsOf: file))
    }

    private static func isZoomed(_ file: URL) async throws -> Bool {
        let frames = try await frames(file)
        return frames.contains { $0.time > 2.2 && $0.time < 3.5 && distance($0.middle, quarters[3]) > 20 }
    }

    private static func running(_ store: ZoomStore, _ id: String) async {
        for _ in 0..<2_000 where store.jobs[id] != nil && store.jobs[id]?.percent == nil { try? await Task.sleep(for: .milliseconds(1)) }
    }

    private static func store(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ZoomStore(folder: folder.appendingPathComponent("app")), manager = FileManager.default
        func kept(_ id: String) -> Bool { manager.fileExists(atPath: folder.appendingPathComponent("app/Captura/Zoom/\(id).mp4").path) }
        func files() -> [String] { ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "app" }.sorted() }
        async let made = recording(folder, store, "a"), second = recording(folder, store, "b"), third = recording(folder, store, "c")
        let (a, b, c) = try await (made, second, third)

        store.set(true, a.id, file: a.file)
        await store.finish(a.id)
        check("switched on, the file has it", try await isZoomed(a.file) && store.entry(a.id)?.isOn == true)
        check("and the film without it is kept", kept(a.id) && (try? Data(contentsOf: store.film(a.id, of: a.file))) == a.plain)
        try await same(a.file, film: store.film(a.id, of: a.file), store.entry(a.id))
        store.set(false, a.id, file: a.file)
        await store.finish(a.id)
        check("switched off, the file is the old one again", (try? Data(contentsOf: a.file)) == a.plain && store.entry(a.id)?.isOn == false && !kept(a.id))

        // Changing one's mind.
        for isOn in [true, false, true, false, true] { store.set(isOn, a.id, file: a.file); await running(store, a.id) }
        await store.finish(a.id)
        check("the last wish counts", try await isZoomed(a.file) && store.entry(a.id)?.isOn == true && kept(a.id))
        store.set(false, a.id, file: a.file)
        await running(store, a.id)
        store.set(true, a.id, file: a.file)
        await store.finish(a.id)
        check("also back to what it was", try await isZoomed(a.file) && store.entry(a.id)?.isOn == true)

        // Somebody deletes, renames or changes the file meanwhile.
        store.set(true, b.id, file: b.file)
        await running(store, b.id)
        let wasRunning = store.jobs[b.id] != nil
        try manager.removeItem(at: b.file)
        await store.finish(b.id)
        check("a deleted video does not come back", wasRunning && !manager.fileExists(atPath: b.file.path) && !kept(b.id) && !files().contains("b.mp4"))
        let renamed = folder.appendingPathComponent("renamed.mp4")
        store.set(true, c.id, file: c.file)
        await running(store, c.id)
        try manager.moveItem(at: c.file, to: renamed)
        await store.finish(c.id)
        let followed = try? Data(contentsOf: renamed)
        check("one with a new name gets its zoom there", !manager.fileExists(atPath: c.file.path) && followed != nil && followed != c.plain && store.entry(c.id)?.look.zooms == true)
        store.set(false, c.id, file: renamed)
        await store.finish(c.id)
        try manager.moveItem(at: renamed, to: c.file)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: c.file.path)
        check("a file somebody else changed is left alone", store.look(c.id, file: c.file) == nil && store.entry(c.id) == nil)

        // Copying before it is ready.
        let board = NSPasteboard(name: NSPasteboard.Name("dev.arthurmachado.Captura.zoom-test"))
        defer { board.releaseGlobally() }
        func copied() -> String? { (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent }
        let d = try await recording(folder, store, "d")
        store.set(true, d.id, file: d.file)
        store.copy(d.file, d.id, to: board)
        let early = copied()
        await store.finish(d.id)
        check("copying waits for the file", early == nil && copied() == "d.mp4")
        store.set(false, d.id, file: d.file)
        store.copy(d.file, d.id, to: board)
        board.clearContents()
        board.setString("something else", forType: .string)
        await store.finish(d.id)
        check("but never replaces what was copied since", board.string(forType: .string) == "something else")

        // Quitting in the middle.
        store.set(true, d.id, file: d.file)
        store.copy(d.file, d.id, to: board)
        await running(store, d.id)
        let began = Date()
        await store.cancelAll()
        let took = Date().timeIntervalSince(began)
        check("quitting leaves the plain video, and what was copied", (try? Data(contentsOf: d.file)) == d.plain && copied() == "d.mp4" && store.entry(d.id)?.isOn == false && !kept(d.id) && took < 1, String(format: "%.2f s", took))

        // Two at once: nobody waits for the other one.
        store.set(true, a.id, file: a.file)
        store.set(false, a.id, file: a.file)
        await store.finish(a.id)
        store.set(true, a.id, file: a.file)
        store.set(true, d.id, file: d.file)
        await running(store, a.id)
        let start = Date()
        await store.cancel(d.id)
        let alone = Date().timeIntervalSince(start)
        check("stopping one does not wait for the other", alone < 0.3 && store.jobs[a.id] != nil && store.jobs[d.id] == nil, String(format: "%.2f s", alone))
        store.set(true, d.id, file: d.file)
        let end = Date()
        await store.cancelAll()
        check("quitting stops them all", Date().timeIntervalSince(end) < 1 && store.jobs.isEmpty && (try? Data(contentsOf: a.file)) == a.plain && (try? Data(contentsOf: d.file)) == d.plain)
        store.set(true, a.id, file: a.file)
        await store.finish(a.id)

        // On a disk that is away for a moment.
        let away = folder.appendingPathComponent("away.mp4")
        try manager.moveItem(at: a.file, to: away)
        let isUnknown = store.look(a.id, file: a.file) == nil
        try manager.moveItem(at: away, to: a.file)
        check("a file that is away does not cost the film", isUnknown && kept(a.id) && store.look(a.id, file: a.file)?.isOn == true)

        // What belongs to nobody goes.
        store.set(true, d.id, file: d.file)
        await store.finish(d.id)
        store.clean(keeping: [])
        check("a new recording is not cleaned away", kept(d.id))
        for id in [a.id, d.id] {
            try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: folder.appendingPathComponent("app/Captura/Zoom/\(id).json").path)
        }
        store.open = [a.id]
        store.clean(keeping: [])
        check("a film that belongs to no recording is", !kept(d.id) && store.entry(d.id) == nil && kept(a.id))
        store.mostBytes = 1
        store.clean(keeping: [a.id])
        check("the newest film stays, however large", kept(a.id))
        store.leave(a.id)
        let stays = kept(a.id)
        store.open = []
        store.tidy(a.id)
        check("one that left Recents stays until its window closes", stays && !kept(a.id) && store.entry(a.id) == nil)
        check("only the videos are in the folder", files() == ["a.mp4", "c.mp4", "d.mp4"], files().joined(separator: ", "))
    }

    /// The film can be larger than the file that was chosen.
    private static func sizes(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ZoomStore(folder: folder.appendingPathComponent("app")), small = CGSize(width: 900, height: 600)
        func size(_ url: URL) async throws -> CGSize { try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0].load(.naturalSize) }
        async let first = recording(folder, store, "quiet", items: [], size: small), second = recording(folder, store, "clicks", size: small)
        let (quiet, busy) = try await (first, second)
        store.set(true, quiet.id, file: quiet.file)
        store.set(true, busy.id, file: busy.file)
        await store.finish(quiet.id)
        check("without clicks the file still gets the chosen size", try await size(quiet.file) == small && store.entry(quiet.id)?.isOn == false && store.film(quiet.id, of: quiet.file) == quiet.file)
        await store.finish(busy.id)
        var isSmall = try await size(busy.file) == small, isIn = try await isZoomed(busy.file)
        check("with clicks too", isSmall && isIn)
        store.set(false, busy.id, file: busy.file)
        await store.finish(busy.id)
        isSmall = try await size(busy.file) == small
        isIn = try await isZoomed(busy.file)
        check("and without the zoom again", isSmall && !isIn && (try? Data(contentsOf: store.film(busy.id, of: busy.file))) == busy.plain)
    }

    /// The player shows the same as the file.
    static func same(_ file: URL, film: URL, _ entry: ZoomStore.Entry?) async throws {
        guard let entry, let composition = try await ZoomPreview.composition(for: AVURLAsset(url: film), VideoPlan(entry, entry.look)) else { return check("there is a preview", false) }
        func picture(_ url: URL, _ composition: AVVideoComposition?, at time: Double) async throws -> CGImage {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.videoComposition = composition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return try await generator.image(at: CMTime(value: Int64(time * 60), timescale: 60)).image
        }
        // A hard edge between two colors may be a little softer in the file while
        // it moves; everywhere else both are the same.
        var far: [String] = [], sum = 0, count = 0
        for time in [0.5, 1.5, 1.8, 3.0, 4.6] {
            let a = try await picture(film, composition, at: time + (entry.look.edits.cut?.lowerBound ?? 0)), b = try await picture(file, nil, at: time)
            for x in stride(from: 0.05, to: 1, by: 0.045) {
                for y in stride(from: 0.05, to: 1, by: 0.045) {
                    let away = distance(color(a, x, y), color(b, x, y))
                    sum += away
                    count += 1
                    if away > 12 { far.append(String(format: "%.1f s %.2f %.2f: %d", time, x, y, away)) }
                }
            }
        }
        check("the player shows what the file has", Double(sum) / Double(count) < 2 && far.count <= count / 100, String(format: "%.2f of 255 on average, ", Double(sum) / Double(count)) + "\(far.count) of \(count) places differ: \(far.prefix(6).joined(separator: ", "))")
    }

    static func color(_ image: CGImage, _ x: Double, _ y: Double) -> Int {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -(x * Double(image.width)).rounded(.down), y: -(y * Double(image.height)).rounded(.down), width: Double(image.width), height: Double(image.height)))
        return Int(pixel[0]) << 16 | Int(pixel[1]) << 8 | Int(pixel[2])
    }

    // MARK: - The file

    /// Four quarters, each in one plain color.
    private static let quarters = [0xE03030, 0x30A040, 0x3050D0, 0x808080]

    private static func file(_ folder: URL) async throws {
        guard let painter = ZoomPainter.shared else { return check("this Mac can draw it", false) }
        let film = folder.appendingPathComponent("film.mov"), result = folder.appendingPathComponent("zoomed.mp4")
        // A picture every half second: the camera has to move over still ones.
        try await self.film(film, size: CGSize(width: 1200, height: 800), pictures: 16, each: 0.5)
        let camera = ZoomCamera([(CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.4), 2, 1.2), (ZoomCamera.whole, 5, 1.5)])
        let size = CGSize(width: 900, height: 600), began = Date()
        try await VideoTrimmer.zoom(AVURLAsset(url: film), .init(plan: VideoPlan(size: size, camera: camera), bitRate: 6_000_000, painter: painter), into: result)
        let took = Date().timeIntervalSince(began)
        // Encoding a film changes a color a little; the zoom must not.
        let plain = try await self.frames(film)[0].corners
        let frames = try await self.frames(result), length = try await AVURLAsset(url: result).load(.duration).seconds
        check("the length stays", abs(length - 8) < 0.02, String(format: "%.3f s in %.2f s", length, took))
        check("the first and the last picture show everything", [frames.first, frames.last].allSatisfy { frame in
            zip(frame?.corners ?? [], plain).allSatisfy { distance($0, $1) <= 2 } && frame?.corners.count == 4
        }, [frames.first, frames.last].map { $0?.corners.map { String(format: "%06X", $0) }.joined(separator: " ") ?? "-" }.joined(separator: " / "))
        let still = frames.filter { $0.time > 3.25 && $0.time < 5 }
        check("in the zoom only the chosen quarter is left", !still.isEmpty && still.allSatisfy { $0.corners.allSatisfy { distance($0, plain[3]) <= 2 } },
              still.first.map { $0.corners.map { String(format: "%06X", $0) }.joined(separator: " ") } ?? "-")
        for (name, from, length) in [("going in", 2.0, 1.2), ("going out", 5.0, 1.5)] {
            let times = frames.map(\.time).filter { $0 > from + 0.02 && $0 < from + length - 0.02 }
            let steps = zip(times.dropFirst(), times).map { $0 - $1 }
            check("\(name) is sixty pictures a second", steps.count > 40 && steps.allSatisfy { abs($0 - 1.0 / 60) < 0.0015 }, "\(times.count) pictures, \(String(format: "%.4f to %.4f", steps.min() ?? 0, steps.max() ?? 0))")
        }
        let quiet = frames.filter { $0.time < 1.99 }.count
        check("where nothing moves the film stays as it is", quiet == 4, "\(quiet) pictures in 2 s")

        // A film that has sixty pictures a second already.
        let busy = folder.appendingPathComponent("busy.mov"), smooth = folder.appendingPathComponent("smooth.mp4")
        try await self.film(busy, size: CGSize(width: 640, height: 400), pictures: 1_200, each: 1.0 / 60)
        let many = ZoomCamera([1.0, 3.7, 6.6, 9.4, 12.3, 15.9].enumerated().map { index, time in
            (index % 2 == 0 ? CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6) : ZoomCamera.whole, time, 1.5)
        })
        try await VideoTrimmer.zoom(AVURLAsset(url: busy), .init(plan: VideoPlan(size: CGSize(width: 640, height: 400), camera: many), bitRate: 2_000_000, painter: painter), into: smooth)
        let all = try await self.frames(smooth).map(\.time), gaps = zip(all.dropFirst(), all).map { $0 - $1 }
        check("no picture is missing while it moves", all.count == 1_200 && gaps.allSatisfy { $0 < 0.02 }, "\(all.count) pictures, longest gap \(String(format: "%.4f", gaps.max() ?? 0)) s")
    }

    // MARK: - A film to look at

    /// Somebody at work: a window over the lake, a pointer that travels,
    /// clicks, typing and a drag. Half a minute. The short one is for README.md
    /// and goes round and round: one click on the button, and back again.
    static func demo(_ url: URL, scale: CGFloat = 5.0 / 3, isShort: Bool = false) async throws -> RecordingActivity {
        let points = CGSize(width: 1512, height: 982), length = isShort ? 7.6 : 30.0
        let size = CGSize(width: (points.width * scale / 2).rounded(.down) * 2, height: (points.height * scale / 2).rounded(.down) * 2)
        let clicks = isShort ? [click(2.4, 0.777, 0.664)] : [
            click(3.2, 0.2, 0.26), click(5.4, 0.41, 0.4, typed: 8.6), click(15, 0.77, 0.72),
            click(17.2, 0.6, 0.55, until: 18.4, to: CGPoint(x: 0.74, y: 0.62)), click(25, 0.13, 0.03),
        ]
        // Where the pointer is, and when it leaves for the next place.
        let path: [(from: Double, to: Double, x: Double, y: Double)] = isShort ? [(0, 0, 0.42, 0.74), (1.1, 2.1, 0.777, 0.664), (5, 6.4, 0.42, 0.74)] : [
            (0, 0, 0.5, 0.62), (2.1, 3, 0.2, 0.26), (4.5, 5.2, 0.41, 0.4), (11.8, 12.6, 0.5, 0.8), (14, 14.8, 0.77, 0.72),
            (16.2, 17, 0.6, 0.55), (17.3, 18.3, 0.74, 0.62), (20.5, 21.5, 0.45, 0.45), (23.8, 24.8, 0.13, 0.03), (26, 27, 0.4, 0.5),
        ]
        func pointer(at time: Double) -> CGPoint {
            var now = CGPoint(x: path[0].x, y: path[0].y)
            for leg in path where time > leg.from {
                let t = leg.to > leg.from ? min(1, (time - leg.from) / (leg.to - leg.from)) : 1, share = t * t * (3 - 2 * t)
                now = CGPoint(x: now.x + (leg.x - now.x) * share, y: now.y + (leg.y - now.y) * share)
            }
            return now
        }
        let space = CGColorSpace(name: CGColorSpace.itur_709)!
        func context(_ data: UnsafeMutableRawPointer?, _ stride: Int) -> CGContext {
            CGContext(data: data, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: stride, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        }
        func draw(_ image: NSImage, _ rect: CGRect, in context: CGContext) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
        let still = context(nil, 0)
        draw(SamplePicture.lake(.noon), CGRect(origin: .zero, size: size), in: still)
        let window = CGRect(x: 0.09 * size.width, y: 0.08 * size.height, width: 0.82 * size.width, height: 0.82 * size.width * 0.625)
        still.setShadow(offset: CGSize(width: 0, height: -20), blur: 60, color: CGColor(gray: 0, alpha: 0.45))
        draw(SamplePicture.page, window, in: still)
        still.setShadow(offset: .zero, blur: 0)
        still.setFillColor(gray: 0, alpha: 0.3)
        still.fill(CGRect(x: 0, y: size.height - 26 * scale, width: size.width, height: 26 * scale))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: still, flipped: false)
        NSAttributedString(string: "\(isShort ? "Safari" : "Notes")     File     Edit     View     Window     Help", attributes: [
            .font: NSFont.systemFont(ofSize: 13 * scale, weight: .medium), .foregroundColor: NSColor.white,
        ]).draw(at: NSPoint(x: 24 * scale, y: size.height - 21 * scale))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: ScreenRecorder.compression(size: size, quality: .balanced, fps: 30),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        var last = "", letters = 0
        let arrow = NSCursor.arrow.image, side = NSSize(width: arrow.size.width * scale, height: arrow.size.height * scale)
        for frame in 0..<Int(length * 30) {
            let time = Double(frame) / 30, place = pointer(at: time)
            let ring = clicks.first { time >= $0.start && time < max($0.end, $0.start + 0.35) } != nil
            letters = isShort ? 0 : Int(max(0, min(time, 8.6) - 5.8) * 7)
            let isBooked = isShort && time > 2.5
            let key = "\(place) \(ring) \(letters) \(isBooked)"
            // Like macOS: no picture when nothing has changed.
            guard key != last else { continue }
            last = key
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { throw RecordingError.noFrames }
            CVPixelBufferLockBaseAddress(buffer, [])
            let stride = CVPixelBufferGetBytesPerRow(buffer), base = CVPixelBufferGetBaseAddress(buffer)!
            for y in 0..<Int(size.height) { memcpy(base + y * stride, still.data! + y * still.bytesPerRow, Int(size.width) * 4) }
            let picture = context(base, stride), spot = CGPoint(x: place.x * size.width, y: (1 - place.y) * size.height)
            if letters > 0 {
                NSGraphicsContext.current = NSGraphicsContext(cgContext: picture, flipped: false)
                NSAttributedString(string: String("Bring the boat back".prefix(letters)), attributes: [
                    .font: NSFont.systemFont(ofSize: 15 * scale), .foregroundColor: NSColor.black, .backgroundColor: NSColor.white,
                ]).draw(at: NSPoint(x: 0.41 * size.width, y: 0.605 * size.height))
            }
            if isBooked {
                let part = window.width / 800, button = CGRect(x: window.minX + 600 * part, y: window.minY + 142 * part, width: 140 * part, height: 40 * part)
                NSGraphicsContext.current = NSGraphicsContext(cgContext: picture, flipped: false)
                Design.hex(0x5E8F8B).setFill()
                NSBezierPath(roundedRect: button, xRadius: 10 * part, yRadius: 10 * part).fill()
                let label = NSAttributedString(string: "Booked", attributes: [.font: NSFont.systemFont(ofSize: 15 * part, weight: .semibold), .foregroundColor: NSColor.white])
                label.draw(at: NSPoint(x: button.midX - label.size().width / 2, y: button.midY - label.size().height / 2))
            }
            if ring {
                picture.setStrokeColor(CGColor(gray: 0.1, alpha: 0.8))
                picture.setLineWidth(3 * scale)
                picture.strokeEllipse(in: CGRect(x: spot.x, y: spot.y, width: 0, height: 0).insetBy(dx: -16 * scale, dy: -16 * scale))
            }
            draw(arrow, CGRect(x: spot.x - NSCursor.arrow.hotSpot.x * scale, y: spot.y - side.height + NSCursor.arrow.hotSpot.y * scale, width: side.width, height: side.height), in: picture)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: length, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
        return RecordingActivity(items: clicks, path: (0..<Int(length * 30)).map { .init(time: Double($0) / 30, place: pointer(at: Double($0) / 30)) }, points: points)
    }

    private static func film(_ url: URL, size: CGSize, pictures: Int, each: Double) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: ScreenRecorder.compression(size: size, quality: .high, fps: 30),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        guard let picture = picture(size) else { throw RecordingError.noFrames }
        for index in 0..<pictures {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            adaptor.append(picture, withPresentationTime: CMTime(seconds: Double(index) * each, preferredTimescale: 600))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: Double(pictures) * each, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    private static func picture(_ size: CGSize) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<Int(size.height) {
            for half in 0..<2 {
                var color = 0xFF000000 | UInt32(quarters[(y < Int(size.height) / 2 ? 0 : 2) + half])
                memset_pattern4(base + y * stride + half * Int(size.width) / 2 * 4, &color, Int(size.width) / 2 * 4)
            }
        }
        return buffer
    }

    /// The time of every picture, and the colors near its four corners.
    private static func frames(_ url: URL) async throws -> [(time: Double, corners: [Int], middle: Int)] {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        reader.startReading()
        var result: [(time: Double, corners: [Int], middle: Int)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            // Near the corners, and a little right of the middle and below it.
            let colors = [(20, 20), (width - 20, 20), (20, height - 20), (width - 20, height - 20), (width * 3 / 5, height * 3 / 5)].map { x, y in
                Int((base + y * stride).assumingMemoryBound(to: UInt32.self)[x] & 0xFFFFFF)
            }
            result.append((sample.presentationTimeStamp.seconds, Array(colors.prefix(4)), colors[4]))
        }
        return result
    }

    /// How different two moments of two films are, from 0 to 255.
    static func difference(_ a: URL, at first: Double, _ b: URL, at second: Double) async throws -> Double {
        func picture(_ url: URL, _ time: Double) async throws -> CGImage {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        }
        let one = try await picture(a, first), two = try await picture(b, second)
        var sum = 0, count = 0
        for x in stride(from: 0.05, to: 1, by: 0.05) {
            for y in stride(from: 0.05, to: 1, by: 0.05) { sum += distance(color(one, x, y), color(two, x, y)); count += 1 }
        }
        return Double(sum) / Double(count)
    }

    private static func distance(_ a: Int, _ b: Int) -> Int {
        [16, 8, 0].map { abs((a >> $0 & 255) - (b >> $0 & 255)) }.max()!
    }
}
#endif
