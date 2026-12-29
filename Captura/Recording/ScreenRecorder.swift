import AVFoundation
import ScreenCaptureKit

/// Where a photo or a video comes from.
enum CaptureTarget {
    case region(SelectedRegion)
    case window(CGWindowID)
    case screen(CGDirectDisplayID)

    var isWholeScreen: Bool { if case .screen = self { true } else { false } }
}

enum RecordingQuality: String, CaseIterable, Identifiable {
    case small, balanced, high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: String(localized: "Small")
        case .balanced: String(localized: "Balanced")
        case .high: String(localized: "Best")
        }
    }

    /// Output size in pixels for a target of `points` on a display of
    /// `scale`. Even numbers only (H.264), inside the encoder's limits.
    func pixelSize(points: CGSize, scale: CGFloat) -> CGSize {
        let native = CGSize(width: points.width * scale, height: points.height * scale)
        let base = self == .small ? points : native
        let longest: CGFloat = switch self {
        case .small: 1920
        case .balanced: 2560
        case .high: 4096
        }
        let shortest: CGFloat = longest * 9 / 16
        // Portrait targets get the same pixel budget, turned around.
        let limit = base.width >= base.height
            ? CGSize(width: longest, height: max(shortest, longest * 0.7))
            : CGSize(width: max(shortest, longest * 0.7), height: longest)
        var factor = min(1, limit.width / max(base.width, 1), limit.height / max(base.height, 1))
        let maxPixels: CGFloat = 4096 * 2304
        let pixels = base.width * base.height * factor * factor
        if pixels > maxPixels { factor *= (maxPixels / pixels).squareRoot() }
        func even(_ value: CGFloat) -> CGFloat { max(32, (value * factor / 2).rounded(.down) * 2) }
        return CGSize(width: even(base.width), height: even(base.height))
    }

    func bitRate(size: CGSize, fps: Int) -> Int {
        let bitsPerPixel: CGFloat = switch self {
        case .small: 0.045
        case .balanced: 0.055
        case .high: 0.08
        }
        // 60 fps does not need twice the bits: neighbors are more alike.
        let rate: CGFloat = fps > 30 ? 45 : CGFloat(fps)
        return max(700_000, Int(size.width * size.height * rate * bitsPerPixel))
    }
}

struct RecordingSettings {
    var quality: RecordingQuality = .balanced
    var fps = 30
    var systemAudio = false
    var microphone = false
    /// `AVCaptureDevice.uniqueID`; nil for the one macOS uses.
    var microphoneID: String?
    var showsCursor = true
    var showsClicks = true
    var hidesDesktopFiles = false
    /// The person is filmed too, into a file of their own, and stands here.
    var face: Face?
    /// The film is made as sharp as possible, because parts of it will be
    /// shown larger. `quality` is then for the file that is made from it.
    var zooms = false
}

enum RecordingError: LocalizedError {
    case targetGone, noFrames, writer(Error?)

    var errorDescription: String? {
        switch self {
        case .targetGone: String(localized: "That window or display is no longer available.")
        case .noFrames: String(localized: "macOS did not send any picture.")
        case .writer(let error): error?.localizedDescription ?? String(localized: "The video file could not be written.")
        }
    }
}

/// Records the screen into a QuickTime file.
///
/// The file is written in fragments, so if the app or the Mac goes down the
/// part recorded so far can still be opened (see `RecordingFiles.recover`).
/// All mutable state lives on `queue`; the capture callbacks arrive there too.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let rawURL: URL
    let settings: RecordingSettings
    private let queue = DispatchQueue(label: "dev.arthurmachado.Captura.recorder", qos: .userInitiated)

    private var stream: SCStream?
    private var config: SCStreamConfiguration?
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var systemAudio: AVAssetWriterInput?
    private var microphone: AVAssetWriterInput?

    /// How large the finished file should be, in pixels. The film can be larger.
    private(set) var fileSize = CGSize.zero

    /// Capture time of the first frame: zero in the file.
    private var origin: CMTime?
    private var pausedAt: CMTime?
    private var resumedAt: CMTime?
    private var pausedTotal = CMTime.zero
    private var lastFrame: CVPixelBuffer?
    private var lastVideoTime = CMTime.invalid
    private var lastAudioTimes: [ObjectIdentifier: CMTime] = [:]
    private var converters: [ObjectIdentifier: SoundConverter] = [:]
    private var meter = SoundMeter()
    private var levelShownAt = 0.0, voiceAt = 0.0
    /// Since when the voice arrives but cannot be written.
    private var voiceLostSince: Double?
    private var saidVoiceIsLost = false
    private var hearsNothing = false
    private var ended = false
    private var heartbeat: DispatchSourceTimer?
    /// What the person did, for the zoom.
    private var activity = RecordingActivity(points: .zero)
    /// Where the picture is from (points, top left): on its display, and for a
    /// window over all displays. And the part of the picture it fills: a window
    /// that gets another shape leaves an edge empty.
    private var place: (screen: CGRect, picture: CGRect)?
    private var pointerTimer: DispatchSourceTimer?
    /// Films the person, once there is a picture of them.
    private var faceWriter: FaceWriter?
    private var faceEnd: Task<Bool, Never>?
    /// The last one from before the start: the video begins with it.
    private var faceBefore: CVPixelBuffer?
    private var person: Face?
    /// Where the person is, and where they were moved to. Nil: nobody is filmed.
    var face: Face? { queue.sync { person } }
    private var isPressed = false
    /// Pictures that the encoder had no time for.
    private var lost = 0
    var lostPictures: Int { queue.sync { lost } }
    /// Sound buffers thrown away, for the tests.
    private(set) var droppedSounds = 0

    /// The capture stopped by itself: the display went away, the user pressed "Stop Sharing" in the menu bar, or the file
    /// could not be written. Called once, on the main queue.
    var onInterrupted: ((Error?) -> Void)?
    /// How loud the voice is, 0 to 1, some times per second, and when the last
    /// sound came. On the main queue.
    var onLevel: ((Double, Double) -> Void)?
    /// The voice arrives, but not in the file. On the main queue.
    var onVoiceLost: (() -> Void)?
    /// The microphone gives only silence, or sound again. On the main queue.
    var onHearsNothing: ((Bool) -> Void)?

    init(rawURL: URL, settings: RecordingSettings) {
        self.rawURL = rawURL
        self.settings = settings
        person = settings.face
    }

    // MARK: - Control

    func start(_ target: CaptureTarget) async throws {
        let content = try await CaptureService.shareableContent()
        let config = SCStreamConfiguration()
        let filter: SCContentFilter
        var points: CGSize

        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw RecordingError.targetGone }
            filter = SCContentFilter(desktopIndependentWindow: window)
            points = window.frame.size
            config.ignoreShadowsSingleWindow = true
            // Behind the round corners. Without it they are video black.
            config.backgroundColor = Self.graphite
        case .screen(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw RecordingError.targetGone }
            filter = await CaptureService.filter(display, in: content, video: true, hidesDesktopFiles: settings.hidesDesktopFiles)
            points = CGSize(width: display.width, height: display.height)
        case .region(let region):
            guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else { throw RecordingError.targetGone }
            filter = await CaptureService.filter(display, in: content, video: true, hidesDesktopFiles: settings.hidesDesktopFiles)
            points = region.rect.size
            config.sourceRect = region.rect
        }

        fileSize = settings.quality.pixelSize(points: points, scale: CGFloat(filter.pointPixelScale))
        var size = fileSize, quality = settings.quality
        if settings.zooms {
            let best = RecordingQuality.high.pixelSize(points: points, scale: CGFloat(filter.pointPixelScale))
            // Not for something so small that there is nothing to zoom in on.
            if ZoomCamera.most(points: points, film: best, file: fileSize) >= ZoomCamera.least { (size, quality) = (best, .high) }
        }
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        config.queueDepth = 8
        // ScreenCaptureKit draws the circle around a click only into BGRA. The
        // colors are the same either way; 420v needs less memory.
        let showsClicks = settings.showsCursor && settings.showsClicks
        config.pixelFormat = showsClicks ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // Core Media's own 709: with the one from Core Graphics a middle gray
        // plays much too bright.
        config.colorSpaceName = CGColorSpace.coreMedia709
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.captureResolution = .best
        config.captureDynamicRange = .SDR
        config.showsCursor = settings.showsCursor
        config.showMouseClicks = showsClicks
        config.capturesAudio = settings.systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = settings.microphone
        config.microphoneCaptureDeviceID = settings.microphoneID
        self.config = config
        var area: CGRect?
        if case .region(let region) = target { displayID = region.displayID; area = region.rect }
        if case .screen(let id) = target { displayID = id; area = CGRect(origin: .zero, size: points) }
        place = area.map { ($0, CGRect(x: 0, y: 0, width: 1, height: 1)) }
        activity.points = points

        try prepareWriter(size: size, quality: quality)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if settings.systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if settings.microphone { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        self.stream = stream
        startHeartbeat()
        startPointer()
        queue.async { [self] in meter.restart(at: CACurrentMediaTime()) }
        do {
            try await stream.startCapture()
        } catch {
            queue.sync { ended = true }
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: rawURL)
            throw error
        }
    }

    /// ScreenCaptureKit does not keep the color it is given.
    private static let graphite = Design.hex(0x17181B).cgColor

    /// The display that is recorded; nil for a window.
    private var displayID: CGDirectDisplayID?

    /// What is left out was decided at the start. An editor that was opened, or
    /// a picture that was put on top since then, is on the screen and belongs
    /// in the video.
    @discardableResult
    func lookAgain() async -> Bool {
        guard let stream, let displayID, let content = try? await CaptureService.shareableContent(),
              let display = content.displays.first(where: { $0.displayID == displayID }) else { return false }
        return (try? await stream.updateContentFilter(CaptureService.filter(display, in: content, video: true, hidesDesktopFiles: settings.hidesDesktopFiles))) != nil
    }

    /// Goes on with another microphone, in the same file.
    func useMicrophone(_ id: String) async throws {
        guard let stream, let config, settings.microphone else { throw RecordingError.noFrames }
        config.microphoneCaptureDeviceID = id
        try await stream.updateConfiguration(config)
    }

    /// Seconds since the microphone last sent anything usable, also silence.
    var voiceIsAway: TimeInterval { queue.sync { CACurrentMediaTime() - voiceAt } }

    /// macOS sends no frames while nothing moves, and the file only grows a
    /// recoverable piece when a frame arrives: a crash after minutes of
    /// talking over a still slide lost all of it. So a still picture is
    /// repeated once a second, which costs next to nothing.
    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !ended, pausedAt == nil else { return }
            if settings.microphone { listen(nil) }
            guard let origin, let lastFrame else { return }
            // Slightly in the past: a real frame on its way must stay newer.
            let time = now - CMTime(value: 150, timescale: 1000)
            guard (time - origin - pausedTotal - lastVideoTime).seconds > 0.8 else { return }
            append(lastFrame, at: time)
        }
        timer.resume()
        heartbeat = timer
    }

    /// Looks thirty times a second where the pointer is and whether somebody
    /// types. That costs next to nothing.
    private func startPointer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30, leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in self?.lookAtPointer() }
        timer.resume()
        pointerTimer = timer
    }

    private func lookAtPointer() {
        if isPressed { isPressed = CGEventSource.buttonState(.combinedSessionState, button: .left) }
        if let point = Self.pointer, let (time, spot) = spot(point, ago: 0) {
            activity.move(to: spot, time: time)
            if isPressed { activity.drag(to: spot, time: time) }
        }
        // macOS says when some key was pressed, not which one.
        let ago = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        if ago < 0.1, let time = position(ago: ago) { activity.type(time: time) }
    }

    #if DEBUG
    /// Instead of the real pointer, which somebody is using.
    nonisolated(unsafe) static var testPointer: CGPoint?
    private static var pointer: CGPoint? { testPointer ?? CGEvent(source: nil)?.location }
    #else
    private static var pointer: CGPoint? { CGEvent(source: nil)?.location }
    #endif

    /// `point` is in points over all displays, from the top left.
    func noteClick(at point: CGPoint, ago: Double) {
        queue.async { [self] in
            guard let (time, spot) = spot(point, ago: ago), CGRect(x: 0, y: 0, width: 1, height: 1).contains(spot) else { return }
            activity.press(at: spot, time: time)
            isPressed = true
        }
    }

    /// A shortcut that somebody wants to have in the video.
    func notePress(_ keys: String, ago: Double) {
        queue.async { [self] in if let time = position(ago: ago) { activity.press(keys, time: time) } }
    }

    /// Somebody put the round window somewhere else. In a pause: from there on.
    func moveFace(to place: CGPoint) {
        queue.async { [self] in
            guard let origin else { person = person.map { Face(place: place, size: $0.size) }; return }
            person?.add(place, time: ((pausedAt ?? now) - origin - pausedTotal).seconds)
        }
    }

    /// A picture of the camera, with its time on the clock of the Mac.
    func receive(face picture: CVPixelBuffer, at host: CMTime) {
        queue.async { [self] in
            guard person != nil, faceEnd == nil, !ended else { return }
            let time = stream?.synchronizationClock.map { CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: $0) } ?? host
            guard let origin else { return faceBefore = picture }
            if let resumedAt, time < resumedAt { return }
            guard pausedAt == nil, writer?.status == .writing else { return }
            if faceWriter == nil {
                do { faceWriter = try FaceWriter(RecordingFiles.face(of: rawURL)) } catch {
                    AppState.debugLog("the camera cannot be filmed: \(error)")
                    return person = nil
                }
                if let faceBefore { faceWriter?.append(faceBefore, at: .zero) }
                faceBefore = nil
            }
            faceWriter?.append(picture, at: time - origin - pausedTotal)
        }
    }

    /// The camera is gone: what it filmed until now is all there is.
    func endFace() {
        queue.async { [self] in
            guard let writer = faceWriter else { return person = nil }
            guard faceEnd == nil else { return }
            faceEnd = Task { await writer.finish() }
        }
    }

    /// The camera films no more, and its film is complete.
    func hasWholeFace() async -> Bool { await queue.sync { faceEnd }?.value ?? false }

    /// The film of the camera. After `stop`. Also one that could not be finished: most of
    /// it is on the disk.
    func finishedFace() async -> URL? {
        guard let writer = queue.sync(execute: { faceWriter }) else { return nil }
        let film = RecordingFiles.face(of: rawURL), end = queue.sync { faceEnd }
        let isWhole = if let end { await end.value } else { await writer.finish() }
        if isWhole { return film }
        if await ZoomStore.isReadable(film) { return film }
        writer.cancel()
        return nil
    }

    /// The time in the file; nil before the first picture and in a pause.
    private func position(ago: Double) -> Double? {
        guard !ended, pausedAt == nil, let origin else { return nil }
        let time = now - CMTime(seconds: ago, preferredTimescale: 1_000_000)
        if let resumedAt, time < resumedAt { return nil }
        let position = (time - origin - pausedTotal).seconds
        return position >= 0 ? position : nil
    }

    private func spot(_ point: CGPoint, ago: Double) -> (Double, CGPoint)? {
        guard let time = position(ago: ago), let place, place.screen.width > 0, place.screen.height > 0 else { return nil }
        // Asked each time: another display can be connected meanwhile.
        let corner = displayID.map { CGDisplayBounds($0).origin } ?? .zero, screen = place.screen.offsetBy(dx: corner.x, dy: corner.y)
        return (time, CGPoint(
            x: place.picture.minX + (point.x - screen.minX) / screen.width * place.picture.width,
            y: place.picture.minY + (point.y - screen.minY) / screen.height * place.picture.height
        ))
    }

    /// Windows move and change size while they are recorded.
    private func follow(_ info: [SCStreamFrameInfo: Any], _ frame: CVPixelBuffer) {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? { info[key].flatMap { CGRect(dictionaryRepresentation: $0 as! CFDictionary) } }
        guard displayID == nil, let screen = rect(.screenRect), let content = rect(.contentRect), let factor = info[.scaleFactor] as? Double else { return }
        // A popover that sticks out makes everything smaller, and macOS does not
        // say where the window is then. Better no zoom than one in a wrong place.
        let scale = info[.contentScale] as? Double ?? 1
        guard abs(content.width - screen.width * scale) < 1.5, abs(content.height - screen.height * scale) < 1.5 else { return place = nil }
        let width = Double(CVPixelBufferGetWidth(frame)) / factor, height = Double(CVPixelBufferGetHeight(frame)) / factor
        place = (screen, CGRect(x: content.minX / width, y: content.minY / height, width: content.width / width, height: content.height / height))
    }

    func pause() {
        queue.async { [self] in
            guard pausedAt == nil, !ended else { return }
            pausedAt = now
        }
    }

    func resume() {
        queue.async { [self] in
            guard let start = pausedAt, !ended else { return }
            let time = now
            // Paused before the first frame: nothing to subtract yet.
            if origin != nil { pausedTotal = pausedTotal + (time - start) }
            pausedAt = nil
            resumedAt = time
            meter.restart(at: CACurrentMediaTime())
            // The screen may have changed meanwhile without a new frame coming.
            if let lastFrame { append(lastFrame, at: time) }
        }
    }

    /// What the person did, once the recording has ended.
    var finishedActivity: RecordingActivity { queue.sync { activity } }

    /// Ends the capture and closes the file. Returns its length in seconds.
    func stop() async throws -> TimeInterval {
        let end = queue.sync { () -> CMTime in pausedAt ?? now }
        try? await stream?.stopCapture()
        let length = try queue.sync { () throws -> CMTime in
            ended = true
            heartbeat?.cancel()
            pointerTimer?.cancel()
            guard let origin, let writer else { throw RecordingError.noFrames }
            guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
            pausedAt = nil
            // Frames only arrive when something changes; repeat the last one so
            // a still ending keeps its full length.
            if let lastFrame { append(lastFrame, at: end, force: true) }
            let length = max(end - origin - pausedTotal, lastVideoTime)
            video?.markAsFinished()
            systemAudio?.markAsFinished()
            microphone?.markAsFinished()
            writer.endSession(atSourceTime: length)
            lastFrame = nil
            faceBefore = nil
            return length
        }
        await writer?.finishWriting()
        guard writer?.status == .completed else { throw RecordingError.writer(writer?.error) }
        return length.seconds
    }

    func cancel() async {
        queue.sync { ended = true; lastFrame = nil; faceBefore = nil; heartbeat?.cancel(); pointerTimer?.cancel() }
        try? await stream?.stopCapture()
        writer?.cancelWriting()
        queue.sync { faceWriter?.cancel() }
        try? FileManager.default.removeItem(at: rawURL)
    }

    // MARK: - Writing

    static let colors = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    static func compression(size: CGSize, quality: RecordingQuality, fps: Int) -> [String: Any] {
        [
            AVVideoAverageBitRateKey: quality.bitRate(size: size, fps: fps),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 4,
            // So that pieces of it can be used again, see `VideoPieces`.
            AVVideoAllowFrameReorderingKey: false,
        ]
    }

    private func prepareWriter(size: CGSize, quality: RecordingQuality) throws {
        let writer = try AVAssetWriter(outputURL: rawURL, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: Self.colors,
            AVVideoCompressionPropertiesKey: Self.compression(size: size, quality: quality, fps: settings.fps),
        ])
        video.expectsMediaDataInRealTime = true
        writer.add(video)
        self.video = video
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)

        func audioInput(channels: Int, bitRate: Int) -> AVAssetWriterInput {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: bitRate,
            ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            return input
        }
        if settings.systemAudio { systemAudio = audioInput(channels: 2, bitRate: 128_000) }
        if settings.microphone { microphone = audioInput(channels: 1, bitRate: 96_000) }

        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
    }

    private var now: CMTime { CMClockGetTime(stream?.synchronizationClock ?? CMClockGetHostTimeClock()) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !ended, sample.isValid else { return }
        switch type {
        case .screen:
            guard let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let frame = sample.imageBuffer else { return }
            follow(info[0], frame)
            receive(frame, at: sample.presentationTimeStamp)
        case .audio:
            append(sample, to: systemAudio)
        case .microphone:
            receive(voice: sample)
        @unknown default:
            break
        }
        if writer?.status == .failed { interrupt(writer?.error) }
    }

    private func receive(_ frame: CVPixelBuffer, at time: CMTime) {
        if origin == nil {
            origin = time
            // A pause pressed before the first picture starts here instead.
            if pausedAt != nil { pausedAt = time }
        }
        lastFrame = frame
        guard pausedAt == nil else { return }
        append(frame, at: time)
    }

    private func receive(voice sample: CMSampleBuffer) {
        let time = CACurrentMediaTime()
        // Only what gets into the file may fill the icon.
        guard append(sample, to: microphone) else {
            let since = voiceLostSince ?? time
            voiceLostSince = since
            if time - since > 1, !saidVoiceIsLost {
                saidVoiceIsLost = true
                DispatchQueue.main.async { [self] in onVoiceLost?() }
            }
            return
        }
        voiceLostSince = nil
        saidVoiceIsLost = false
        voiceAt = time
        // A format nobody can read is not silence.
        listen(SoundMeter.peak(of: sample) ?? 1)
    }

    /// Nil asks again without new sound: a dead microphone may send nothing.
    private func listen(_ peak: Float?) {
        let time = CACurrentMediaTime()
        if let peak { meter.add(peak: peak, at: time) }
        let isSilent = pausedAt == nil && meter.hearsNothing(at: time)
        if isSilent != hearsNothing {
            hearsNothing = isSilent
            DispatchQueue.main.async { [self] in onHearsNothing?(isSilent) }
        }
        guard time - levelShownAt > 0.05 else { return }
        levelShownAt = time
        let level = pausedAt == nil && time - voiceAt < 0.5 ? meter.level : 0, soundAt = voiceAt
        DispatchQueue.main.async { [self] in onLevel?(level, soundAt) }
    }

    #if DEBUG
    /// A recording of made-up pictures and sounds, with nothing of the Mac.
    func testStart(size: CGSize) throws {
        try prepareWriter(size: size, quality: settings.quality)
        startHeartbeat()
    }
    func testActivity(_ new: RecordingActivity) { queue.sync { activity = new } }
    func testSize(_ size: CGSize) { fileSize = size }
    func testFrame(_ frame: CVPixelBuffer) { queue.sync { receive(frame, at: now) } }
    func testVoice(_ sample: CMSampleBuffer) { queue.sync { receive(voice: sample) } }
    var testNow: CMTime { queue.sync { now } }
    #endif

    private func append(_ frame: CVPixelBuffer, at time: CMTime, force: Bool = false) {
        guard let origin, let video, let adaptor, writer?.status == .writing else { return }
        let position = time - origin - pausedTotal
        guard position >= .zero, !lastVideoTime.isValid || position > lastVideoTime else { return }
        if force {
            // The very last frame decides the length, so wait a moment for it.
            for _ in 0..<50 where !video.isReadyForMoreMediaData { usleep(10_000) }
        }
        guard video.isReadyForMoreMediaData else { return lost += 1 }
        if adaptor.append(frame, withPresentationTime: position) { lastVideoTime = position }
    }

    /// False when the sound is lost. What a pause leaves out is not lost.
    @discardableResult
    private func append(_ original: CMSampleBuffer, to input: AVAssetWriterInput?) -> Bool {
        guard let origin, let input, writer?.status == .writing else { return true }
        let key = ObjectIdentifier(input)
        let converter = converters[key] ?? SoundConverter()
        converters[key] = converter
        guard let sample = converter.convert(original) else { droppedSounds += 1; return false }
        let time = sample.presentationTimeStamp
        // Sound captured around a pause can arrive late; keep only what
        // belongs to the recorded stretches.
        if let pausedAt, time + sample.duration > pausedAt { return true }
        if let resumedAt, pausedAt == nil, time < resumedAt { return true }
        var position = time - origin - pausedTotal
        guard position >= .zero else { return true }
        if let end = lastAudioTimes[key], position < end {
            // Sound clocks drift by microseconds against the Mac's. Line the
            // buffer up; dropping it would be an audible click.
            guard (end - position).seconds < 0.015 else { droppedSounds += 1; return false }
            position = end
        } else if sample !== original, let end = lastAudioTimes[key], (position - end).seconds < 0.015 {
            // Changing the sample rate gives a few samples more or less.
            position = end
        }
        guard input.isReadyForMoreMediaData else { droppedSounds += 1; return false }
        guard let moved = try? CMSampleBuffer(copying: sample, withNewTiming: [
            CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: sample.formatDescription?.audioStreamBasicDescription.map { CMTimeScale($0.mSampleRate) } ?? 48_000),
                presentationTimeStamp: position,
                decodeTimeStamp: .invalid
            ),
        ]), input.append(moved) else { return false }
        lastAudioTimes[key] = position + sample.duration
        return true
    }

    private func interrupt(_ error: Error?) {
        guard !ended else { return }
        ended = true
        DispatchQueue.main.async { [self] in
            onInterrupted?(error)
            onInterrupted = nil
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in interrupt(error) }
    }
}

/// Writes the person into a file, as a square: more is never shown.
private final class FaceWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var last = CMTime.invalid
    static let side = 720

    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Self.side, AVVideoHeightKey: Self.side,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill, AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_500_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoExpectedSourceFrameRateKey: 30, AVVideoMaxKeyFrameIntervalDurationKey: 2, AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ picture: CVPixelBuffer, at time: CMTime) {
        guard writer.status == .writing, time >= .zero, !last.isValid || time > last, input.isReadyForMoreMediaData else { return }
        if adaptor.append(picture, withPresentationTime: time) { last = time }
    }

    /// Once, when nothing more comes.
    func finish() async -> Bool {
        guard writer.status == .writing, last.isValid else { return false }
        input.markAsFinished()
        // The last picture stays for as long as any other.
        writer.endSession(atSourceTime: last + CMTime(value: 1, timescale: 30))
        await writer.finishWriting()
        return writer.status == .completed
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: writer.outputURL)
    }
}
