#if DEBUG
import AppKit
import AVFoundation
import Carbon

/// The person and the shortcuts in a video. `--test-recording person`.
@MainActor
enum FaceTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  person: \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run() async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-person-tests", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            places()
            names()
            signs()
            place()
            try notes()
            async let left: Void = leaving(folder)
            try await recording(folder)
            try await left
            try await store(folder)
            try await noRoom(folder)
            try await quick(folder)
        } catch { check("tests", false, "\(error)") }
        return failures
    }

    // MARK: - Rules

    private static func places() {
        let wide = CGSize(width: 1600, height: 900), tall = CGSize(width: 600, height: 1400)
        let corners = [wide, tall].map { Face.box(Face.corner, 0.2, in: $0) }
        check("a corner stays a corner in every shape", corners[0] == CGRect(x: 1600 - 27 - 180, y: 900 - 27 - 180, width: 180, height: 180) && corners[1] == CGRect(x: 600 - 18 - 120, y: 1400 - 18 - 120, width: 120, height: 120), "\(corners)")
        var isBack = true
        for x in [0, 0.3, 1] { for y in [0, 0.71, 1] {
            let back = Face.place(Face.box(CGPoint(x: x, y: y), 0.3, in: wide), in: wide)
            isBack = isBack && abs(back.x - x) < 1e-9 && abs(back.y - y) < 1e-9
        } }
        check("there and back it is the same place", isBack)
        check("it never leaves the video", Face.place(CGRect(x: -300, y: 5000, width: 200, height: 200), in: wide) == CGPoint(x: 0, y: 1))
        check("close to an edge it goes there", Face.place(CGRect(x: 35, y: 400, width: 200, height: 200), in: wide, near: 12).x == 0)
        var face = Face(place: CGPoint(x: 1, y: 1), size: 0.2)
        face.add(CGPoint(x: 0, y: 1), time: 5)
        check("moved while recording, it goes there softly", face.box(at: 4.5, in: wide).minX == corners[0].minX && face.box(at: 5.01, in: wide).minX == 27
            && (60...1300).contains(face.box(at: 4.75, in: wide).minX), "\(face.box(at: 4.75, in: wide).minX)")
        face.add(CGPoint(x: 0, y: 0), time: 5.6)
        check("moved again at once is one move", face.steps.count == 2 && face.place(at: 9) == .zero)
        face.move(to: CGPoint(x: 1, y: 0), at: 2)
        check("afterwards only the time it stood there is moved", face.place(at: 2) == CGPoint(x: 1, y: 0) && face.place(at: 9) == .zero)
        let cut = VideoTime([Pace(range: 2...8, speed: 0)], length: 20)
        check("in a cut video it stands where it should", face.box(at: 1.9, cut, in: wide).minX > 1000 && face.box(at: 2.5, cut, in: wide).minX == 27)
        check("too large or too small is not possible", Face(size: 3).size == Face.sizes.upperBound && Face(size: 0).size == Face.sizes.lowerBound)
    }

    private static func names() {
        func name(_ code: Int, _ flags: NSEvent.ModifierFlags = [], _ isTyping: Bool = false) -> String? { PressedKeys.name(code, flags, isTyping: isTyping) }
        let letters = [kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_1, kVK_ANSI_Keypad5, kVK_ANSI_Slash, kVK_Space, kVK_Delete, kVK_ForwardDelete]
        check("what somebody types is never kept", letters.allSatisfy { name($0) == nil && name($0, .shift) == nil }, letters.compactMap { name($0) ?? name($0, .shift) }.joined(separator: ", "))
        let special = letters.dropLast(3)
        check("nor a letter with Option, which writes too", special.allSatisfy { name($0, .option) == nil && name($0, [.option, .shift]) == nil })
        check("a shortcut", name(kVK_Return, [.shift, .command]) == "\u{21E7} \u{2318} Return" && name(kVK_ANSI_S, .command)?.hasPrefix("\u{2318} ") == true && name(kVK_Space, .control) == "\u{2303} Space", name(kVK_ANSI_S, .command) ?? "-")
        check("the signs have the order of macOS", name(kVK_F5, [.command, .shift, .option, .control]) == "\u{2303} \u{2325} \u{21E7} \u{2318} F5")
        check("keys that write nothing", name(kVK_Escape) == "Esc" && name(kVK_LeftArrow) == "\u{2190}" && name(kVK_LeftArrow, .option) == "\u{2325} \u{2190}" && name(kVK_F5) == "F5")
        check("in a text Return and the arrows belong to it", name(kVK_Return, [], true) == nil && name(kVK_LeftArrow, .option, true) == nil && name(kVK_Escape, [], true) == "Esc" && name(kVK_ANSI_C, .command, true) != nil)
        check("Caps Lock and fn are not part of a name", name(kVK_LeftArrow, [.function, .numericPad, .capsLock]) == "\u{2190}")
    }

    private static func signs() {
        func signs(_ presses: [(Double, String)], _ time: VideoTime = .film, until end: Double = 60) -> [PressedKeys.Sign] { PressedKeys.signs(presses.map { .init(time: $0.0, keys: $0.1) }, time, until: end) }
        let one = signs([(3, "A")])
        check("one shortcut stays for a moment", one.count == 1 && one[0].start == 3 && one[0].end == 3 + PressedKeys.stays && one[0].isFirst && one[0].isLast)
        check("it is there at once, and goes softly", one[0].share(at: 2.99) == 0 && one[0].share(at: 3) > 0.3 && one[0].share(at: 3.1) == 1 && (0.3...0.6).contains(one[0].share(at: one[0].end - 0.12)) && one[0].share(at: one[0].end) == 0)
        let same = signs([(3, "Z"), (3.4, "Z"), (3.8, "Z")])
        check("the same again is counted", same.map(\.words) == [["Z"], ["Z \u{00D7}2"], ["Z \u{00D7}3"]] && same.map(\.isFirst) == [true, false, false] && same.map(\.isLast) == [false, false, true], "\(same.map(\.words))")
        check("quick ones stand together", signs([(3, "A"), (3.3, "C"), (3.6, "Tab"), (3.9, "V")]).map(\.words) == [["A"], ["A", "C"], ["A", "C", "Tab"], ["C", "Tab", "V"]])
        check("a later one takes the place", signs([(3, "A"), (4.2, "C")]).map(\.words) == [["A"], ["C"]])
        check("they never overlap", zip(same, same.dropFirst()).allSatisfy { $0.end == $1.start })
        let cut = VideoTime([Pace(range: 2...8, speed: 0), Pace(range: 10...20, speed: 4)], length: 30)
        let timed = signs([(1, "A"), (5, "B"), (12, "C"), (29.5, "D")], cut, until: cut.clock(30))
        check("what is cut out takes its shortcuts along", timed.map(\.words) == [["A"], ["C"], ["D"]])
        check("in a fast part they stay long enough to read", timed.count == 3 && timed[1].start == 4.5 && abs(timed[1].end - timed[1].start - PressedKeys.stays) < 1e-9 && timed[2].end == cut.clock(30), "\(timed.map { [$0.start, $0.end] })")
        let start = PressedKeys.signs([(1, "A"), (4.9, "B"), (5.2, "C")].map { .init(time: $0.0, keys: $0.1) }, .film, from: 5, until: 60)
        check("what was pressed in a start that is cut off is not shown", start.map(\.words) == [["C"]] && start.first?.isFirst == true, "\(start.map(\.words))")
        let video = CGSize(width: 1600, height: 900), size = CGSize(width: 200, height: 50), low = PressedKeys.box(size, in: video, face: Face.box(Face.corner, 0.24, in: video))
        check("below in the middle, or above when somebody is there", low.midX == 800 && low.maxY == 855 && PressedKeys.box(size, in: video, face: Face.box(CGPoint(x: 0.5, y: 1), 0.24, in: video)).minY == 45)
        check("they can be read in every size", PressedKeys.height(in: CGSize(width: 300, height: 200)) == 26 && PressedKeys.picture(["\u{21E7} \u{2318} S", "Esc"], height: 80, CGColorSpaceCreateDeviceRGB())?.height == 80)
    }

    /// Only what is pressed in what is recorded.
    private static func place() {
        let windows: [(id: CGWindowID, owner: Int, frame: NSRect)] = [(1, 10, NSRect(x: 0, y: 0, width: 400, height: 400)), (2, 20, NSRect(x: 500, y: 0, width: 400, height: 400)), (3, 10, NSRect(x: 900, y: 0, width: 400, height: 400))]
        func isIn(_ target: CaptureTarget, _ area: NSRect?, _ app: Int) -> Bool { KeyListener.isInVideo(target, area, app: app, windows: windows) }
        check("in a video of a window, only the shortcuts of its app", isIn(.window(1), windows[0].frame, 10) && !isIn(.window(1), windows[0].frame, 20) && !isIn(.window(9), nil, 10))
        let part = NSRect(x: 450, y: 50, width: 300, height: 300), region = CaptureTarget.region(SelectedRegion(rect: part, displayID: 1, cocoaRect: part))
        check("in a video of an area, only of what is in it", isIn(region, part, 20) && !isIn(region, part, 10) && isIn(region, part, 30))
        check("in a video of the screen, all of them", isIn(.screen(1), NSRect(x: 0, y: 0, width: 1600, height: 900), 10) && isIn(.screen(1), NSRect(x: 0, y: 0, width: 1600, height: 900), 20))
    }

    /// Notes of an older Captura, and all of the new things there and back.
    private static func notes() throws {
        var activity = RecordingActivity(points: CGSize(width: 100, height: 100))
        activity.press("Esc", time: 2)
        activity.press("\u{2318} S", time: 9)
        let back = try JSONDecoder().decode(RecordingActivity.self, from: JSONEncoder().encode(activity))
        check("shortcuts are remembered", back == activity && back.keys.count == 2)
        check("cut, they come sooner", activity.cut(to: 1...5).keys == [.init(time: 1, keys: "Esc")])
        var look = VideoLook()
        look.edits.keys = true
        look.edits.face = Face(place: .zero, size: 0.3)
        check("so is the person", try JSONDecoder().decode(VideoLook.self, from: JSONEncoder().encode(look)) == look && !look.isPlain)
        let old = try JSONDecoder().decode(VideoEdits.self, from: Data(#"{"marks":[]}"#.utf8))
        check("older notes still open", old == VideoEdits() && old.isEmpty)
        var without = look.edits
        without.face = nil
        check("without the person something is taken away", without.hides(from: look.edits) && !look.edits.hides(from: without) && VideoEdits().hides(from: without) && !VideoEdits().hides(from: VideoEdits()))
    }

    // MARK: - Pictures

    /// One color, or the left and the right half in two.
    static func plain(_ size: CGSize, _ left: Int, _ right: Int? = nil) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let buffer_ = buffer!
        CVPixelBufferLockBaseAddress(buffer_, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer_, []) }
        let base = CVPixelBufferGetBaseAddress(buffer_)!, stride = CVPixelBufferGetBytesPerRow(buffer_)
        for y in 0..<Int(size.height) {
            let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<Int(size.width) { row[x] = UInt32(0xFF000000) | UInt32(x < Int(size.width) / 2 ? left : right ?? left) }
        }
        return buffer_
    }

    /// Somebody who talks, drawn: for the pictures of the gallery.
    static func drawn(_ time: Double) -> CVPixelBuffer {
        let buffer = plain(CGSize(width: 720, height: 720), 0)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: 720, height: 720, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        func fill(_ color: Int, _ rect: CGRect) {
            context.setFillColor(CGColor(srgbRed: Double(color >> 16 & 255) / 255, green: Double(color >> 8 & 255) / 255, blue: Double(color & 255) / 255, alpha: 1))
            context.fillEllipse(in: rect)
        }
        // A room with a lamp on one side, so that a mirror can be seen.
        fill(0xC9B79C, CGRect(x: -400, y: -400, width: 1520, height: 1520))
        fill(0xF3DDA6, CGRect(x: 40, y: 480, width: 170, height: 170))
        let sway = 14 * sin(time * 1.3), nod = 8 * sin(time * 2.1), mouth = 12 + 14 * abs(sin(time * 7))
        fill(0x2F5D62, CGRect(x: 110 + sway / 2, y: -300, width: 500, height: 520))
        fill(0xE0AC8A, CGRect(x: 305 + sway, y: 170, width: 110, height: 140))
        fill(0x3A2A20, CGRect(x: 205 + sway, y: 250 + nod, width: 310, height: 370))
        fill(0xEDBE9C, CGRect(x: 230 + sway, y: 230 + nod, width: 260, height: 320))
        fill(0x3A2A20, CGRect(x: 225 + sway, y: 480 + nod, width: 270, height: 120))
        for x in [300.0, 400] { fill(0x2A2220, CGRect(x: x + sway, y: 400 + nod, width: 22, height: 26)) }
        fill(0x9C4A43, CGRect(x: 325 + sway, y: 300 + nod - mouth / 2, width: 72, height: mouth))
        return buffer
    }

    private static func picture(_ url: URL, at time: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(film: time)).image
    }

    /// `y` counts from the top, as every place in a video.
    private static func color(_ image: CGImage, _ x: Double, _ y: Double) -> Int { ZoomTests.color(image, x, 1 - y) }

    private static func isNear(_ a: Int, _ b: Int, _ most: Int = 26) -> Bool { [16, 8, 0].allSatisfy { abs((a >> $0 & 255) - (b >> $0 & 255)) <= most } }
    private static let gray = 0x808080, red = 0xC83232, blue = 0x3250C8
    private static let size = CGSize(width: 1280, height: 720)

    /// What is seen of the person in a finished video: the color a little left and right of
    /// the middle of the place. In a mirror the halves change sides.
    private static func colors(_ url: URL, _ face: Face, at time: Double, _ video: VideoTime = .film, in size: CGSize = size) async throws -> (left: Int, right: Int, outside: Int) {
        let image = try await picture(url, at: video.clock(time)), box = face.box(at: video.clock(time), video, in: size)
        func color(_ x: Double, _ y: Double) -> Int { Self.color(image, (box.minX + box.width * x) / size.width, (box.minY + box.height * y) / size.height) }
        return (color(0.3, 0.5), color(0.7, 0.5), color(0.02, 0.02))
    }

    private static func isThere(_ colors: (left: Int, right: Int, outside: Int)) -> Bool { isNear(colors.left, blue) && isNear(colors.right, red) }
    private static func words(_ colors: (left: Int, right: Int, outside: Int)) -> String { String(format: "%06X %06X %06X", colors.left, colors.right, colors.outside) }

    /// A recording as it runs: the screen stands still, the camera never does.
    private static func recording(_ folder: URL) async throws {
        try RecordingFiles.newRawURL()
        var settings = RecordingSettings()
        settings.face = Face(place: CGPoint(x: 1, y: 1), size: 0.3)
        let recorder = ScreenRecorder(rawURL: RecordingFiles.workingDirectory.appendingPathComponent("person.mov"), settings: settings)
        recorder.testSize(size)
        try recorder.testStart(size: size)
        let ahead = ZoomAhead(recorder, closer: nil), screen = plain(size, gray), person = plain(CGSize(width: 1280, height: 720), red, blue), other = plain(CGSize(width: 1280, height: 720), 0x202020)
        await ahead.start()
        func film(_ seconds: Double, _ picture: CVPixelBuffer? = nil) async {
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() - start < seconds {
                recorder.receive(face: picture ?? person, at: CMClockGetTime(CMClockGetHostTimeClock()))
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        // The camera is there before the first picture of the screen.
        await film(0.3)
        recorder.testFrame(screen)
        await film(4)
        recorder.notePress("\u{2318} S", ago: 0)
        await film(3)
        let pausedAt = recorder.testNow
        recorder.pause()
        await film(1.5, other)
        recorder.resume()
        let away = (recorder.testNow - pausedAt).seconds
        await film(0.5)
        recorder.moveFace(to: CGPoint(x: 0, y: 1))
        await film(5)
        let length = try await recorder.stop(), found = await recorder.finishedFace(), made = await ahead.finish()
        guard let found, let face = recorder.face else { return check("the camera is filmed", false) }
        let film = AVURLAsset(url: found), track = try await film.loadTracks(withMediaType: .video)[0], (natural, range) = try await track.load(.naturalSize, .timeRange)
        check("the camera is filmed, as a square", natural == CGSize(width: 720, height: 720), "\(natural)")
        check("as long as the screen, without the pause", range.start == .zero && abs(range.end.seconds - length) < 0.15 && (12...13.4).contains(length), String(format: "%.2f and %.2f s, %.2f paused", range.end.seconds, length, away))
        check("the move is remembered", face.steps.count == 2 && abs((face.steps.last?.time ?? 0) - 7.2) < 0.4 && face.steps[1].place == CGPoint(x: 0, y: 1), "\(face.steps)")
        let covered = made.pieces.reduce(0) { $0 + ($1.end - $1.start).seconds }
        check("it is added while the recording runs", covered > 3.9, String(format: "%.1f of %.1f s, ", covered, length) + (await ahead.notes.joined(separator: ", ")))

        let file = folder.appendingPathComponent("Person.mp4"), home = folder.appendingPathComponent("app"), store = ZoomStore(folder: home)
        try await RecordingFiles.export(AVURLAsset(url: recorder.rawURL), range: nil, to: file)
        guard let id = await store.add(file, activity: recorder.finishedActivity, size: size, quality: .balanced, person: (found, face)) else { return check("it is stored", false) }
        store.take(made, for: id)
        check("the film of the camera is kept with it", store.face(id) != nil && !FileManager.default.fileExists(atPath: found.path))
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: true)
        await store.finish(id)
        guard let entry = store.entry(id), entry.look.edits.face == face, entry.look.edits.keys else { return check("the video has the person", false) }
        check("what was made during the recording is used", store.usedPieces, VideoPieces.notes.withLock { $0 })
        let before = try await colors(file, face, at: 2), after = try await colors(file, face, at: length - 1)
        check("the person is in the corner, as in a mirror", isThere(before) && isNear(before.outside, gray), words(before))
        check("and then where they were moved to", isThere(after) && face.box(at: length - 1, in: size).minX < 30, words(after))
        // What the camera saw in the pause is nowhere.
        var isClean = true
        for time in stride(from: 6.6, through: 7.6, by: 0.1) {
            let now = try await colors(file, face, at: time)
            isClean = isClean && !isNear(now.left, 0x202020, 10)
        }
        check("a pause is a pause for the camera too", isClean)
        let sign = VideoPlan.signs(entry.activity.keys, .film, until: length, face, size)
        guard let first = sign.first, let key = entry.activity.keys.first else { return check("the shortcut is in the video", false) }
        let there = try await picture(file, at: key.time + 0.5), gone = try await picture(file, at: key.time - 0.3), later = try await picture(file, at: first.sign.end + 0.1)
        let spot = CGPoint(x: (first.box.minX + 8) / size.width, y: first.box.midY / size.height)
        let shades = [there, gone, later].map { color($0, spot.x, spot.y) }
        check("the shortcut is in the video, for a moment", isNear(shades[0], 0x26272A, 20) && isNear(shades[1], gray) && isNear(shades[2], gray), shades.map { String(format: "%06X", $0) }.joined(separator: " "))
    }

    /// The camera is unplugged in the middle: what comes after it is made ahead, too.
    private static func leaving(_ folder: URL) async throws {
        try RecordingFiles.newRawURL()
        var settings = RecordingSettings()
        settings.face = Face(size: 0.3)
        let recorder = ScreenRecorder(rawURL: RecordingFiles.workingDirectory.appendingPathComponent("leaving.mov"), settings: settings)
        recorder.testSize(size)
        try recorder.testStart(size: size)
        let ahead = ZoomAhead(recorder, closer: nil), person = plain(CGSize(width: 1280, height: 720), red, blue)
        await ahead.start()
        recorder.receive(face: person, at: CMClockGetTime(CMClockGetHostTimeClock()))
        recorder.testFrame(plain(size, gray))
        let start = CACurrentMediaTime()
        while CACurrentMediaTime() - start < 5 {
            recorder.receive(face: person, at: CMClockGetTime(CMClockGetHostTimeClock()))
            try? await Task.sleep(for: .milliseconds(30))
        }
        recorder.endFace()
        // One that was on its way.
        recorder.receive(face: person, at: CMClockGetTime(CMClockGetHostTimeClock()))
        try? await Task.sleep(for: .seconds(9))
        _ = try await recorder.stop()
        let found = await recorder.finishedFace(), made = await ahead.finish()
        defer { try? FileManager.default.removeItem(at: made.folder) }
        guard let found, let face = recorder.face else { return check("a camera that was unplugged stays in the video", false) }
        let end = made.pieces.last?.end.seconds ?? 0
        check("without the camera it still works ahead", end > 5.5, await ahead.notes.joined(separator: ", "))
        let file = folder.appendingPathComponent("Leaving.mp4"), store = ZoomStore(folder: folder.appendingPathComponent("leaving"))
        try await RecordingFiles.export(AVURLAsset(url: recorder.rawURL), range: nil, to: file)
        guard let id = await store.add(file, activity: recorder.finishedActivity, size: size, quality: .balanced, person: (found, face)) else { return check("it is stored", false) }
        store.take(made, for: id)
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: false)
        await store.finish(id)
        let there = try await colors(file, face, at: 4.5), gone = try await colors(file, face, at: 6.5)
        check("a camera that was unplugged stays in the video until then", isThere(there) && !isThere(gone) && store.usedPieces, "\(words(there)), \(words(gone))")
    }

    // MARK: - The file

    /// The disk is full: the recording is still a mov, and nothing can be added to it.
    private static func noRoom(_ folder: URL) async throws {
        let home = folder.appendingPathComponent("full"), store = ZoomStore(folder: home), manager = FileManager.default, person = plain(CGSize(width: 720, height: 720), red, blue)
        let first = folder.appendingPathComponent("raw.mp4"), file = folder.appendingPathComponent("Full.mov"), filmed = folder.appendingPathComponent("full-camera.mov")
        try await VideoEditTests.stripes(first, size: size, pictures: 1, each: 4)
        try await RecordingFiles.export(AVURLAsset(url: first), range: nil, to: file)
        try await camera(filmed, seconds: 4) { _ in person }
        let face = Face(size: 0.4)
        guard let id = await store.add(file, activity: RecordingActivity(points: CGSize(width: 1280, height: 720)), size: size, quality: .balanced, person: (filmed, face)) else { return check("a recording that is still a mov keeps its camera", false) }
        let board = NSPasteboard(name: NSPasteboard.Name("dev.arthurmachado.Captura.room-test-\(ProcessInfo.processInfo.processIdentifier)"))
        defer { board.releaseGlobally() }
        func copied() -> String? { (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent }
        store.room = .max / 2
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: true)
        store.copy(file, id, to: board, showsWait: false)
        await store.finish(id)
        check("without room the video can be copied as it is", copied() == "Full.mov" && HUD.message == String(localized: "The video is saved, but without the camera"), "\(copied() ?? "-"), \(HUD.message)")
        check("and dragged out", store.handOut(file, id) == file && store.face(id) != nil)
        // Something that has to be hidden is not let out.
        var look = store.entry(id)!.wanted
        look.edits.crop = CGRect(x: 0, y: 0, width: 640, height: 720)
        store.want(look, id, file: file)
        await store.finish(id)
        check("but not when something has to be hidden in it", store.handOut(file, id) == nil)
        look.edits.crop = nil
        store.want(look, id, file: file)
        await store.finish(id)
        store.room = 0
        check("with room it is tried again", store.handOut(file, id) == nil && store.jobs[id] != nil)
        await store.finish(id)
        let now = try await colors(file, face, at: 2)
        check("and then the camera is in it", isThere(now) && store.handOut(file, id) == file, words(now))
        check("the film stays a film", (try await AVURLAsset(url: store.film(id, of: file)).load(.duration).seconds) > 3.9 && store.film(id, of: file) != file)
        store.want(VideoLook(), id, file: file)
        await store.finish(id)
        check("and comes back", !isThere(try await colors(file, face, at: 2)) && store.isReady(id))

        // The video cannot be opened: its camera is not thrown away.
        let broken = folder.appendingPathComponent("Broken.mp4"), other = folder.appendingPathComponent("other.mov")
        try Data("nothing".utf8).write(to: broken)
        try await camera(other, seconds: 1) { _ in person }
        let none = await store.addRecovered(broken, other, face), beside = folder.appendingPathComponent("Broken (\(String(localized: "Camera"))).mov")
        check("a camera without its video is a video of its own", none == nil && manager.fileExists(atPath: beside.path))
    }

    /// Sixty pictures in a second, for a while, and then nothing new on the screen.
    private static func quick(_ folder: URL) async throws {
        let raw = folder.appendingPathComponent("quick-raw.mov"), file = folder.appendingPathComponent("Quick.mp4"), filmed = folder.appendingPathComponent("quick-camera.mov"), person = plain(CGSize(width: 720, height: 720), red, blue)
        let writer = try AVAssetWriter(outputURL: raw, fileType: .mov), input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for number in 0...60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            adaptor.append(plain(size, 0x404040 + number), withPresentationTime: CMTime(value: CMTimeValue(number), timescale: 60))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 4, timescale: 1))
        await writer.finishWriting()
        try await RecordingFiles.export(AVURLAsset(url: raw), range: nil, to: file)
        try await camera(filmed, seconds: 4) { _ in person }
        let store = ZoomStore(folder: folder.appendingPathComponent("quick"))
        guard let id = await store.add(file, activity: RecordingActivity(points: size), size: size, quality: .balanced, person: (filmed, Face())) else { return check("a quick recording", false) }
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: false)
        await store.finish(id)
        let asset = AVURLAsset(url: file), reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var counts = [0, 0, 0, 0]
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0, sample.presentationTimeStamp.isNumeric, case let second = Int(sample.presentationTimeStamp.seconds + 1e-6), counts.indices.contains(second) else { continue }
            counts[second] += 1
        }
        check("with the camera, sixty pictures in a second stay sixty, and a still screen has thirty", (58...62).contains(counts[0]) && (28...33).contains(counts[2]), "\(counts)")
    }

    /// A film of the camera, in the time of the screen.
    static func camera(_ url: URL, seconds: Double, _ frame: (Double) -> CVPixelBuffer) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 720, AVVideoHeightKey: 720, AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill, AVVideoColorPropertiesKey: ScreenRecorder.colors,
        ]), adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for number in 0..<Int(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            adaptor.append(frame(Double(number) / 30), withPresentationTime: CMTime(value: CMTimeValue(number), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    private static func store(_ folder: URL) async throws {
        let home = folder.appendingPathComponent("store"), store = ZoomStore(folder: home), manager = FileManager.default
        let file = folder.appendingPathComponent("Second.mp4"), filmed = folder.appendingPathComponent("second.mov"), person = plain(CGSize(width: 720, height: 720), red, blue)
        try await VideoEditTests.stripes(file, size: size, pictures: 2, each: 6)
        try await camera(filmed, seconds: 8) { _ in person }
        let film = try Data(contentsOf: file), face = Face(place: CGPoint(x: 0, y: 0), size: 0.4)
        var activity = RecordingActivity(points: CGSize(width: 1280, height: 720))
        activity.press("Esc", time: 5)
        guard let id = await store.add(file, activity: activity, size: size, quality: .balanced, person: (filmed, face)) else { return check("a second recording", false) }
        let place = home.appendingPathComponent("Captura/Camera/\(id).mov")
        store.begin(id, file: file, zooms: false, closer: 1.75, keys: true)
        await store.finish(id)
        check("above on the left", isThere(try await colors(file, face, at: 3)), words(try await colors(file, face, at: 3)))
        let late = try await colors(file, face, at: 9)
        check("the camera was taken away: from then on without", !isThere(late), words(late))
        let rate = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)[0].load(.nominalFrameRate)
        check("thirty pictures in a second, not sixty", (15...32).contains(rate), "\(rate)")

        // Cut in the middle, and faster.
        var look = VideoLook()
        look.edits.face = face
        look.edits.paces = [Pace(range: 1...2, speed: 0), Pace(range: 3...5, speed: 4)]
        store.want(look, id, file: file)
        check("until the file is as wished, it stays in the app", !store.isReady(id))
        await store.finish(id)
        let time = look.edits.time(12)
        var isAlways = true
        for moment in [0.5, 2.5, 4, 6.5] { if !isThere(try await colors(file, face, at: moment, time)) { isAlways = false } }
        let seconds = try await AVURLAsset(url: file).load(.duration).seconds
        check("in a cut and faster video too", isAlways && abs(seconds - 9.5) < 0.1, String(format: "%.2f s", seconds))

        // As the window shows it.
        let reel = await store.reel(id, of: file), generator = AVAssetImageGenerator(asset: reel)
        look.edits.paces = []
        generator.videoComposition = try await ZoomPreview.composition(for: reel, VideoPlan(store.entry(id)!, look))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let shown = try await generator.image(at: CMTime(film: 3)).image, box = face.box(at: 3, in: size)
        let left = color(shown, (box.minX + box.width * 0.3) / size.width, box.midY / size.height)
        check("the player shows the person like the file", isNear(left, blue), String(format: "%06X", left))

        // Left out: nothing of the person may be in the file.
        store.want(VideoLook(), id, file: file)
        check("the person has to leave the file first", !store.isReady(id) && store.uncovered.contains(id))
        await store.finish(id)
        check("without everything it is the film again", store.isReady(id) && (try? Data(contentsOf: file)) == film && !store.uncovered.contains(id))
        check("and the person can still come back", store.face(id) == place)
        look.edits.crop = CGRect(x: 640, y: 0, width: 640, height: 720)
        store.want(look, id, file: file)
        await store.finish(id)
        let half = try await colors(file, face, at: 3, in: CGSize(width: 640, height: 720))
        check("in a cropped video the person is in its corner", isThere(half), words(half))

        // Everything goes with the recording.
        store.clean(keeping: [id])
        check("tidying up leaves it alone", manager.fileExists(atPath: place.path))
        store.forget(id)
        check("the film of the camera goes with the recording", !manager.fileExists(atPath: place.path))

        // After a crash.
        let lost = folder.appendingPathComponent("lost.mov"), saved = folder.appendingPathComponent("Third.mp4")
        try await VideoEditTests.stripes(saved, size: size, pictures: 1, each: 3)
        try await camera(lost, seconds: 3) { _ in person }
        let back = await store.addRecovered(saved, lost, Face(place: .zero, size: 0.4))
        if let back { await store.finish(back) }
        check("after a crash the person is still there", isThere(try await colors(saved, face, at: 1)))
        try Data("nothing".utf8).write(to: lost)
        let nothing = await store.addRecovered(saved, lost, nil)
        check("half a film of the camera is no reason to lose the video", nothing == nil && !manager.fileExists(atPath: lost.path) && manager.fileExists(atPath: saved.path))
    }
}
#endif
