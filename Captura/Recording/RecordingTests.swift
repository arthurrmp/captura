#if DEBUG
import AppKit
import AVFoundation
import ScreenCaptureKit

/// Recording without the screen and without a microphone: made-up pictures and
/// sounds, part of `--test-regressions`.
@MainActor
enum RecordingTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run() async -> Int {
        failures = 0
        let folder = TestRun.folder.appendingPathComponent("captura-recording-tests", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        meter()
        reasons()
        devices()
        keys()
        do {
            try await names(folder)
            try await trimming(folder)
            try await gif(folder)
            try await changedSound(folder)
            try await manyInputs(folder)
        } catch { check("recording tests", false, "\(error)") }
        return failures
    }

    // MARK: - Microphone

    private static func meter() {
        var meter = SoundMeter()
        func feed(_ peak: Float, from: Double, to: Double) { for time in stride(from: from, to: to, by: 0.02) { meter.add(peak: peak, at: time) } }
        feed(0, from: 0, to: 4)
        check("a sleepy microphone gets time", !meter.hearsNothing(at: 4))
        feed(0, from: 4, to: 6)
        check("complete silence is noticed", meter.hearsNothing(at: 6) && meter.level == 0)
        feed(0.2, from: 6, to: 6.1)
        check("and forgotten when sound comes", !meter.hearsNothing(at: 6.1) && meter.level > 0.6, String(format: "level %.2f", meter.level))
        feed(0.0008, from: 6.1, to: 60)
        check("a quiet room is not silence", !meter.hearsNothing(at: 60) && meter.level < 0.1, String(format: "level %.2f", meter.level))
        feed(0, from: 60, to: 70)
        check("a pause between sentences is not silence", !meter.hearsNothing(at: 70))
        check("nothing arriving at all is silence", meter.hearsNothing(at: 73))
        meter.restart(at: 73)
        check("a new start counts again", !meter.hearsNothing(at: 74))

        for (name, format) in [
            ("float", AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!),
            ("16-bit stereo", AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!),
            ("32-bit", AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 48_000, channels: 2, interleaved: false)!),
        ] {
            let peak = tone(format, loud: 0.5, at: .zero).flatMap(SoundMeter.peak) ?? -1
            check("the level of \(name) sound", abs(peak - 0.5) < 0.01, "\(peak)")
        }
    }

    private static func devices() {
        let devices = [Microphones.Device(id: "a", name: "A")]
        check("a missing microphone counts as not chosen", Microphones.usable("a", among: devices) == "a" && Microphones.usable("b", among: devices) == nil && Microphones.usable("", among: devices) == nil)
        let model = MicrophoneModel()
        model.lose(at: 100)
        model.hear(0.6, soundAt: 99.9)
        model.hear(0.6, soundAt: 100.2)
        check("the last words do not bring a lost microphone back", model.line == MicrophoneModel.gone)
        model.hear(0, soundAt: 101)
        let stillLost = model.line == MicrophoneModel.gone
        model.hear(0.6, soundAt: 101)
        check("new words do", stillLost && model.line == nil)
        check("the microphone is only opened when it may be", MicrophonePreview.mayListen(isOn: true, permission: .authorized, isTest: false)
            && !MicrophonePreview.mayListen(isOn: false, permission: .authorized, isTest: false)
            && !MicrophonePreview.mayListen(isOn: true, permission: .notDetermined, isTest: false)
            && !MicrophonePreview.mayListen(isOn: true, permission: .denied, isTest: false)
            && !MicrophonePreview.mayListen(isOn: true, permission: .authorized))
    }

    /// A headset leaves in the middle: other rate, other channels, other
    /// numbers, and once something that is no sound at all.
    private static func changedSound(_ folder: URL) async throws {
        var settings = RecordingSettings()
        settings.microphone = true
        let recorder = ScreenRecorder(rawURL: folder.appendingPathComponent("changed.mov"), settings: settings)
        try recorder.testStart(size: CGSize(width: 320, height: 200))
        let formats = [
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!,
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!,
            AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 16_000, channels: 1, interleaved: false)!,
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!,
        ]
        let start = recorder.testNow
        for step in 0..<48 {
            guard let picture = picture(step) else { throw RecordingError.noFrames }
            recorder.testFrame(picture)
            let time = start + CMTime(value: CMTimeValue(step), timescale: 20)
            if let sound = tone(formats[step / 12], loud: 0.3, at: time, seconds: 0.05) { recorder.testVoice(sound) }
            try await Task.sleep(for: .seconds(max(0, (time + CMTime(value: 1, timescale: 20) - recorder.testNow).seconds)))
        }
        let length = try await recorder.stop()
        let asset = AVURLAsset(url: recorder.rawURL)
        let sound = try await samples(asset, track: 0)
        // Every part has the tone, at its own pitch: 440 crossings a second.
        let parts = (0..<4).map { part -> (loud: Double, pitch: Double) in
            let piece = sound[min(sound.count, Int((Double(part) * 0.6 + 0.15) * 48_000))..<min(sound.count, Int((Double(part) * 0.6 + 0.5) * 48_000))]
            var crossings = 0, last: Float = 0
            for value in piece { if last < 0, value >= 0 { crossings += 1 }; last = value }
            return ((piece.reduce(0) { $0 + Double($1 * $1) } / Double(max(piece.count, 1))).squareRoot(), Double(crossings) / 0.35)
        }
        check("a changed sound format does not damage the file", length > 2 && sound.count > 48_000 * 2, String(format: "%.1f s, %.1f s of sound, %d dropped", length, Double(sound.count) / 48_000, recorder.droppedSounds))
        check("and the voice goes on as it was", parts.allSatisfy { $0.loud > 0.15 && abs($0.pitch - 440) < 15 }, parts.map { String(format: "%.2f at %.0f", $0.loud, $0.pitch) }.joined(separator: ", "))
    }

    /// An audio interface with more inputs than two ears, without a word on
    /// what each one is for. The voice is on the last input only.
    private static func manyInputs(_ folder: URL) async throws {
        /// The loudness before and after the change. Nil stands for something that is no sound.
        @MainActor @Sendable func record(_ channels: [UInt32?], _ kind: AVAudioCommonFormat = .pcmFormatFloat32) async throws -> (loud: [Double], dropped: Int, isLost: Bool, level: Double) {
            var settings = RecordingSettings()
            settings.microphone = true
            let recorder = ScreenRecorder(rawURL: folder.appendingPathComponent("\(UUID().uuidString).mov"), settings: settings)
            var isLost = false, level = 0.0
            recorder.onVoiceLost = { isLost = true }
            recorder.onLevel = { value, _ in level = max(level, value) }
            try recorder.testStart(size: CGSize(width: 320, height: 200))
            let start = recorder.testNow
            for step in 0..<32 {
                guard let picture = picture(step) else { throw RecordingError.noFrames }
                recorder.testFrame(picture)
                let time = start + CMTime(value: CMTimeValue(step), timescale: 20)
                if let count = channels[step / 16] {
                    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | count)!
                    let format = AVAudioFormat(commonFormat: kind, sampleRate: 48_000, interleaved: kind == .pcmFormatInt16, channelLayout: layout)
                    let plain = try CMAudioFormatDescription(audioStreamBasicDescription: format.streamDescription.pointee)
                    if let sound = tone(format, loud: 0.3, at: time, seconds: 0.05, onlyLast: true, as: plain) { recorder.testVoice(sound) }
                } else {
                    recorder.testVoice(try CMSampleBuffer(dataBuffer: nil, formatDescription: nil, numSamples: 0, sampleTimings: [], sampleSizes: []))
                }
                try await Task.sleep(for: .seconds(max(0, (time + CMTime(value: 1, timescale: 20) - recorder.testNow).seconds)))
            }
            _ = try await recorder.stop()
            let asset = AVURLAsset(url: recorder.rawURL)
            let sound = try await asset.loadTracks(withMediaType: .audio).isEmpty ? [] : samples(asset, track: 0)
            let loud = [0.2, 1.0].map { from -> Double in
                let piece = sound[min(sound.count, Int(from * 48_000))..<min(sound.count, Int((from + 0.4) * 48_000))]
                return (piece.reduce(0) { $0 + Double($1 * $1) } / Double(max(piece.count, 1))).squareRoot()
            }
            return (loud, recorder.droppedSounds, isLost, level)
        }
        async let three = record([3, 3]), four = record([4, 4]), eight = record([8, 8], .pcmFormatInt16), more = record([1, 4]), fewer = record([4, 1]), broken = record([nil, nil])
        for (name, found) in [("3 inputs", try await three), ("4 inputs", try await four), ("8 inputs", try await eight), ("1 input, then 4", try await more), ("4 inputs, then 1", try await fewer)] {
            check("the voice from \(name) is in the file", found.loud.allSatisfy { abs($0 - 0.21) < 0.03 } && found.dropped < 3 && !found.isLost && found.level > 0.5, found.loud.map { String(format: "%.2f", $0) }.joined(separator: ", ") + ", \(found.dropped) dropped")
        }
        let lost = try await broken
        check("sound that cannot be written is not shown as a voice", lost.isLost && lost.level == 0 && lost.dropped == 32, "\(lost.dropped) dropped, level \(lost.level)")
    }

    // MARK: - Ending

    private static func reasons() {
        let window = CaptureTarget.window(1), screen = CaptureTarget.screen(1)
        func reason(_ error: Error?, gone: Bool = false, _ target: CaptureTarget = screen, slept: Bool = false) -> StopReason {
            StopReason(error: error, targetIsGone: gone, target: target, sleptNearby: slept)
        }
        func stream(_ code: SCStreamError.Code) -> Error { NSError(domain: SCStreamErrorDomain, code: code.rawValue) }
        let full = NSError(domain: AVFoundationErrorDomain, code: -1, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        check("only a certain cause is named", reason(stream(.systemStoppedStream)) == .unknown && reason(nil) == .unknown
            && reason(stream(.systemStoppedStream), gone: true, window) == .windowClosed && reason(nil, gone: true) == .displayGone
            && reason(stream(.systemStoppedStream), slept: true) == .sleep && reason(full) == .diskFull && reason(CocoaError(.fileWriteOutOfSpace)) == .diskFull)
        check("Stop Sharing needs no message", reason(stream(.userStopped)) == .person && StopReason.person.message(saved: 1) == nil)
        check("the message says what is saved", StopReason.displayGone.message(saved: 760) == "Recording stopped: the display was disconnected. 12:40 saved."
            && StopReason.unknown.message(saved: 760, elsewhere: "Movies") == "Recording stopped by itself. 12:40 saved in Movies.")
        check("a window that never was is gone", StopReason.isGone(.window(.max)) && !StopReason.isGone(.screen(CGMainDisplayID())))
    }

    /// During a cut the file is still the uncut one.
    private static func keys() {
        func action(_ key: String, isBusy: Bool) -> RecordingWindowController.KeyAction? { RecordingWindowController.action(.command, key, isBusy: isBusy) }
        let all = ["c", "s", "t", "\u{7F}"]
        check("the keys of the player", all.map { action($0, isBusy: false) } == [.copy, .save, .trim, .delete] && RecordingWindowController.action([], "\u{1B}", isBusy: false) == .close)
        check("while the zoom is saved, copying works and saving waits", RecordingWindowController.action(.command, "s", isBusy: false, isSaving: true) == .wait
            && ["c", "t", "\u{7F}"].map { RecordingWindowController.action(.command, $0, isBusy: false, isSaving: true) } == [.copy, .trim, .delete])
        check("during a cut only closing is left", all.allSatisfy { action($0, isBusy: true) == .wait } && action("w", isBusy: true) == .close
            && RecordingWindowController.action([], "\u{1B}", isBusy: true) == .close && action("h", isBusy: true) == nil)
    }

    private static func names(_ folder: URL) async throws {
        for (source, wanted) in [("Safari", "Safari 2026-12-"), (nil, "Recording 2026-12-")] {
            let raw = folder.appendingPathComponent("name.mov")
            try await film(raw, frames: 5)
            let file = try await RecordingFiles.finish(raw: raw, in: folder, source: source, date: Date(timeIntervalSince1970: 1_798_000_000))
            check("a recording is called after its app", file.lastPathComponent.hasPrefix(wanted), file.lastPathComponent)
        }
    }

    private static func gif(_ folder: URL) async throws {
        let video = folder.appendingPathComponent("gif.mov"), place = folder.appendingPathComponent("gifs", isDirectory: true)
        try await film(video, frames: 60)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let seen = Seen()
        let canceled = Task {
            try await GIFExporter.export(AVURLAsset(url: video), named: "a", in: place) { _ in seen.files += files(place) }
        }
        while seen.files.isEmpty, !canceled.isCancelled { try await Task.sleep(for: .milliseconds(1)); if seen.calls > 3 { canceled.cancel() } }
        let result = await canceled.result
        check("a canceled GIF leaves nothing", (try? result.get()) == nil && files(place).isEmpty, "\(files(place))")
        let made = try await GIFExporter.export(AVURLAsset(url: video), named: "a", in: place) { _ in seen.files += files(place) }
        check("a GIF appears only when it is ready", seen.files.isEmpty && files(place) == ["a.gif"] && NSImage(contentsOf: made) != nil)
    }

    nonisolated private static func files(_ folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    private final class Seen: @unchecked Sendable {
        var files: [String] = [] { didSet { calls += 1 } }
        var calls = 0
    }

    // MARK: - Trimming

    private static func trimming(_ folder: URL) async throws {
        let film = folder.appendingPathComponent("film.mov")
        try await self.film(film, frames: 300, sounds: 2)
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: 30) }

        // What copying does, so it is known when macOS changes it.
        let copied = folder.appendingPathComponent("copied.mp4")
        try await RecordingFiles.export(AVURLAsset(url: film), range: CMTimeRange(start: time(75), end: time(200)), to: copied)
        let left = try await pictures(copied, folder)
        check("a plain copy would keep cut pictures", left.hidden.min()! < 75 && left.stored > 125, "shows \(left.shown.count), stores \(left.stored), from \(left.hidden.min()!)")

        for (name, start, end) in [("start and end", 75, 200), ("only the start", 100, 300), ("only the end", 0, 133), ("at a key picture", 119, 300)] {
            let result = folder.appendingPathComponent("trimmed.mp4")
            try? FileManager.default.removeItem(at: result)
            let asset = AVURLAsset(url: film)
            let track = try await asset.loadTracks(withMediaType: .video)[0]
            let copies = try await VideoTrimmer.canCopy(track, isEndCut: end < 300), isCopy = start == 0 && copies
            let began = Date()
            try await VideoTrimmer.trim(asset, to: CMTimeRange(start: time(start), end: time(end)), into: result)
            let took = Date().timeIntervalSince(began)
            let found = try await pictures(result, folder), wanted = Array(start..<end)
            check("trimming \(name) leaves nothing behind", found.shown == wanted && Set(found.hidden).isSubset(of: wanted) && found.stored == wanted.count, "\(found.shown.first ?? -1) to \(found.shown.last ?? -1), \(found.stored) stored, \(isCopy ? "copied" : "encoded") in \(String(format: "%.2f", took)) s")
            let cut = AVURLAsset(url: result)
            let length = try await cut.load(.duration).seconds
            check("trimming \(name) has the right length", abs(length - Double(end - start) / 30) < 0.03, String(format: "%.3f s", length))
            guard start < 150, end > 165 else { continue }
            // Both tracks beep from picture 150 on.
            for index in 0..<2 {
                let sound = try await samples(cut, track: index)
                let beep = Double(sound.firstIndex { abs($0) > 0.1 } ?? 0) / 48_000, wanted = Double(150 - start) / 30
                check("sound \(index + 1) stays in step", abs(beep - wanted) < 0.03, String(format: "%.3f of %.3f s", beep, wanted))
            }
        }
        try await trimmingFinished(film, folder)
        // Half a second into a picture that stands still for two.
        let still = folder.appendingPathComponent("still.mov"), cut = folder.appendingPathComponent("still.mp4")
        try await self.film(still, frames: 10, each: 60)
        let copy = folder.appendingPathComponent("still-copy.mov")
        try FileManager.default.copyItem(at: still, to: copy)
        for file in [still, try await RecordingFiles.finish(raw: copy, in: folder, source: "Still", date: Date())] {
            try? FileManager.default.removeItem(at: cut)
            try await VideoTrimmer.trim(AVURLAsset(url: file), to: CMTimeRange(start: time(330), end: time(500)), into: cut)
            let found = try await pictures(cut, folder)
            let length = try await AVURLAsset(url: cut).load(.duration).seconds
            check("a still picture is shown from the cut on", found.shown == [5, 6, 7, 8] && found.stored == 4 && abs(length - 170.0 / 30) < 0.03, "\(found.shown), \(String(format: "%.2f", length)) s")
        }
    }

    /// What people really trim: the file `finish` made, and one that an older
    /// Captura cut by copying. In both the clock of the stored pictures runs
    /// apart from the one people see, so every cut near a key picture counts.
    private static func trimmingFinished(_ film: URL, _ folder: URL) async throws {
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: 30) }
        let silent = folder.appendingPathComponent("silent.mov"), loud = folder.appendingPathComponent("loud.mov")
        try await self.film(silent, frames: 300)
        try FileManager.default.copyItem(at: film, to: loud)
        let one = try await RecordingFiles.finish(raw: silent, in: folder, source: nil, date: Date())
        let two = try await RecordingFiles.finish(raw: loud, in: folder, source: "Two sounds", date: Date())
        let old = folder.appendingPathComponent("old.mp4"), again = folder.appendingPathComponent("again.mp4")
        try await RecordingFiles.export(AVURLAsset(url: one), range: CMTimeRange(start: time(75), end: time(300)), to: old)
        try await VideoTrimmer.trim(AVURLAsset(url: one), to: CMTimeRange(start: time(20), end: time(300)), into: again)

        for (file, wanted) in [(one, true), (two, true), (old, false), (again, true)] {
            let copies = try await VideoTrimmer.canCopy(AVURLAsset(url: file).loadTracks(withMediaType: .video)[0], isEndCut: false)
            check("a cut is only copied when nothing is hidden", copies == wanted, "\(file.lastPathComponent): \(copies)")
        }

        // The first picture of each file, and the cuts in it.
        let cases: [(name: String, file: URL, first: Int, cuts: [(Int, Int)])] = [
            ("a finished recording", one, 0, [(1, 300), (2, 300), (118, 300), (119, 300), (120, 300), (121, 300), (122, 300), (240, 300), (0, 133), (0, 300)]),
            ("one with two sounds", two, 0, [(1, 300), (120, 300), (121, 300)]),
            ("an earlier copied trim", old, 75, [(75, 300), (76, 300), (119, 300), (120, 300), (121, 300), (196, 300), (75, 200)]),
            ("an earlier trim", again, 20, [(20, 100), (21, 300), (140, 300), (141, 300)]),
        ]
        for (name, file, first, cuts) in cases {
            var wrong: [String] = []
            for (start, end) in cuts {
                let result = folder.appendingPathComponent("finished-cut.mp4")
                try? FileManager.default.removeItem(at: result)
                try await VideoTrimmer.trim(AVURLAsset(url: file), to: CMTimeRange(start: time(start - first), end: time(end - first)), into: result)
                let found = try await pictures(result, folder), wanted = Array(start..<end)
                if found.shown != wanted || !Set(found.hidden).isSubset(of: wanted) || found.stored != wanted.count {
                    wrong.append("\(start) to \(end) shows \(found.shown.first ?? -1) to \(found.shown.last ?? -1), hides \(found.hidden.min() ?? -1) to \(found.hidden.max() ?? -1), stores \(found.stored)")
                }
            }
            check("trimming \(name) leaves nothing behind", wrong.isEmpty, wrong.isEmpty ? "\(cuts.count) cuts" : wrong.joined(separator: "; "))
        }
    }

    /// `shown`: the numbers a player shows. `hidden`: what it finds when the
    /// list that says what to skip is made unreadable. `stored`: how many
    /// pictures are in the file at all.
    private static func pictures(_ file: URL, _ folder: URL) async throws -> (shown: [Int], hidden: [Int], stored: Int) {
        var data = try Data(contentsOf: file)
        var from = data.startIndex
        while let found = data.range(of: Data("edts".utf8), in: from..<data.endIndex) {
            data.replaceSubrange(found, with: Data("free".utf8))
            from = found.upperBound
        }
        let open = folder.appendingPathComponent("open-\(UUID().uuidString).\(file.pathExtension)")
        try data.write(to: open)
        defer { try? FileManager.default.removeItem(at: open) }
        var stored = 0
        if let cursor = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)[0].makeSampleCursorAtFirstSampleInDecodeOrder() {
            repeat { stored += 1 } while cursor.stepInDecodeOrder(byCount: 1) == 1
        }
        return (try await numbers(file), try await numbers(open), stored)
    }

    private static func numbers(_ file: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: file)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        reader.startReading()
        var result: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: 100 * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            result.append((0..<10).reduce(0) { $0 | (row[($1 * 32 + 16) * 4] > 127 ? 1 << $1 : 0) })
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        guard reader.status == .completed else { throw RecordingError.writer(reader.error) }
        return result
    }

    private static func samples(_ asset: AVAsset, track index: Int) async throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .audio)[index], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        reader.startReading()
        var result: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            try sample.withAudioBufferList { list, _ in
                for buffer in list { result += UnsafeRawBufferPointer(start: buffer.mData, count: Int(buffer.mDataByteSize)).bindMemory(to: Float.self) }
            }
        }
        return result
    }

    // MARK: - With ScreenCaptureKit

    /// A window of our own, behind the desktop picture where nobody sees it:
    /// four plain colors, round corners, and something that moves.
    static func stage(_ size: NSSize) -> (window: NSWindow, timer: Timer) {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = NSWindow.Level(Int(CGWindowLevelForKey(.minimumWindow)) + 10)
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.cornerRadius = 40
        view.layer?.masksToBounds = true
        for (index, color) in stageColors.enumerated() {
            let layer = CALayer()
            layer.backgroundColor = Design.hex(color).cgColor
            layer.frame = CGRect(x: CGFloat(index) * size.width / 4, y: 0, width: size.width / 4, height: size.height)
            view.layer?.addSublayer(layer)
        }
        nonisolated(unsafe) let dot = CALayer()
        dot.backgroundColor = .white
        dot.frame = CGRect(x: 60, y: 60, width: 30, height: 30)
        view.layer?.addSublayer(dot)
        window.contentView = view
        window.orderFrontRegardless()
        var step = 0
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            step += 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.frame.origin.x = 60 + CGFloat(step * 5 % Int(size.width - 160))
            CATransaction.commit()
        }
        RunLoop.main.add(timer, forMode: .common)
        return (window, timer)
    }
    private static let stageColors = [0xE03030, 0x30A040, 0x3050D0, 0x808080]

    /// Colors, corners and speed, with and without circles around clicks.
    static func look(_ folder: URL) async throws -> Int {
        failures = 0
        let size = NSSize(width: 1000, height: 640), stage = stage(size)
        defer { stage.timer.invalidate(); stage.window.orderOut(nil) }
        try await Task.sleep(for: .seconds(0.5))
        for showsClicks in [true, false] {
            var settings = RecordingSettings()
            settings.showsClicks = showsClicks
            settings.fps = 60
            settings.quality = .high
            let name = showsClicks ? "with clicks" : "without clicks"
            let recorder = ScreenRecorder(rawURL: folder.appendingPathComponent("\(showsClicks).mov"), settings: settings)
            try await recorder.start(.window(CGWindowID(stage.window.windowNumber)))
            try await Task.sleep(for: .seconds(3))
            let length = try await recorder.stop()
            let asset = AVURLAsset(url: recorder.rawURL)
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 2, preferredTimescale: 600)).image
            var stored = 0
            if let cursor = try await asset.loadTracks(withMediaType: .video)[0].makeSampleCursorAtFirstSampleInDecodeOrder() {
                repeat { stored += 1 } while cursor.stepInDecodeOrder(byCount: 1) == 1
            }
            let read = stageColors.indices.map { color(frame, at: CGPoint(x: (Double($0) + 0.5) / 4, y: 0.3)) }
            check("the colors are right \(name)", zip(read, stageColors).allSatisfy { distance($0, $1) <= 6 }, read.map { String(format: "%06X", $0) }.joined(separator: " "))
            let corner = color(frame, at: CGPoint(x: 0.001, y: 0.001))
            check("round corners are graphite \(name)", distance(corner, 0x17181B) <= 5, String(format: "%06X", corner))
            check("frames arrive \(name)", Double(stored) / length > 20, String(format: "%.0f per second, %dx%d", Double(stored) / length, frame.width, frame.height))
        }
        return failures
    }

    /// Notifications are left out of every video. That needs their app in the
    /// list macOS gives, also while none is on screen.
    static func privacy(_ folder: URL) async throws -> Int {
        failures = 0
        let content = try await CaptureService.shareableContent()
        check("notifications can be left out", content.applications.contains { $0.bundleIdentifier == "com.apple.notificationcenterui" })
        guard let screen = NSScreen.main else { return 1 }
        var settings = RecordingSettings()
        settings.hidesDesktopFiles = true
        settings.quality = .small
        let recorder = ScreenRecorder(rawURL: folder.appendingPathComponent("privacy.mov"), settings: settings)
        try await recorder.start(.screen(screen.displayID))
        try await Task.sleep(for: .seconds(1.5))
        let length = try await recorder.stop()
        check("recording works with the desktop files hidden", length > 1)
        return failures
    }

    private static func color(_ image: CGImage, at point: CGPoint) -> Int {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .none
        let x = (point.x * Double(image.width)).rounded(.down), y = (point.y * Double(image.height)).rounded(.down)
        context.draw(image, in: CGRect(x: -x, y: y - Double(image.height) + 1, width: Double(image.width), height: Double(image.height)))
        return Int(pixel[0]) << 16 | Int(pixel[1]) << 8 | Int(pixel[2])
    }

    private static func distance(_ a: Int, _ b: Int) -> Int {
        [16, 8, 0].map { abs((a >> $0 & 255) - (b >> $0 & 255)) }.max()!
    }

    // MARK: - Made-up recordings

    /// A picture that shows `number` as ten black or white bars.
    private static func picture(_ number: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRow(buffer)
        for bar in 0..<10 {
            for y in 0..<200 { memset(bytes + y * stride + bar * 128, number >> bar & 1 == 1 ? 255 : 0, 128) }
        }
        return buffer
    }

    private static func tone(_ format: AVAudioFormat, loud: Double, at time: CMTime, seconds: Double = 0.1, onlyLast: Bool = false, as description: CMAudioFormatDescription? = nil) -> CMSampleBuffer? {
        let count = Int(format.sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        let channels = Int(format.channelCount), step = buffer.stride
        let first = Int((time.seconds * format.sampleRate).rounded())
        for i in 0..<count {
            let value = sin(Double(first + i) / format.sampleRate * 440 * 2 * .pi) * loud
            for channel in (onlyLast ? channels - 1 : 0)..<channels {
                buffer.floatChannelData?[channel][i * step] = Float(value)
                buffer.int16ChannelData?[channel][i * step] = Int16(value * 32_767)
                buffer.int32ChannelData?[channel][i * step] = Int32(value * 2_147_483_647)
            }
        }
        return SoundConverter.sample(buffer, at: time, as: description)
    }

    /// Numbered pictures, 30 per second, encoded like a recording. Each stays
    /// for `each` thirtieths. The sounds beep while pictures 150 to 164 show.
    private static func film(_ url: URL, frames: Int, each: Int = 1, sounds: Int = 0) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 200,
            AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: ScreenRecorder.compression(size: CGSize(width: 320, height: 200), quality: .balanced, fps: 30),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        let tracks = (0..<sounds).map { _ in
            AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
            ])
        }
        tracks.forEach(writer.add)
        for input in [video] + tracks { input.expectsMediaDataInRealTime = true }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        func ready(_ input: AVAssetWriterInput) async throws {
            for _ in 0..<2_000 {
                guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
                if input.isReadyForMoreMediaData { return }
                try await Task.sleep(for: .milliseconds(2))
            }
            throw RecordingError.writer(nil)
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for frame in 0..<frames {
            try await ready(video)
            guard let picture = picture(frame) else { throw RecordingError.noFrames }
            adaptor.append(picture, withPresentationTime: CMTime(value: CMTimeValue(frame * each), timescale: 30))
            for input in tracks {
                try await ready(input)
                let time = CMTime(value: CMTimeValue(frame * 1_600), timescale: 48_000)
                if let sound = tone(format, loud: (150..<165).contains(frame) ? 0.4 : 0, at: time, seconds: 1 / 30) { input.append(sound) }
            }
        }
        video.markAsFinished()
        tracks.forEach { $0.markAsFinished() }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames * each), timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }
}
#endif
