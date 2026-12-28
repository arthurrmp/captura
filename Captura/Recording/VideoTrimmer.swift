import AVFoundation

/// Keeps one stretch of a recording.
///
/// Copying a stretch without encoding is quick, but a picture depends on the
/// ones before it, back to the last key picture some seconds ago. A copy has
/// to take those along and only marks them as "do not show", and a player or
/// another app can still read them. Somebody who cuts a password out of the
/// start must not send it anyway: such a cut is encoded again.
enum VideoTrimmer {
    static func trim(_ asset: AVAsset, to range: CMTimeRange, into destination: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let length = try await asset.load(.duration)
        let start = max(range.start, .zero), end = min(range.end, length)
        guard end > start else { throw RecordingError.noFrames }
        if start == .zero, try await canCopy(picture, isEndCut: end < length) {
            try await RecordingFiles.export(asset, range: CMTimeRange(start: start, end: end), to: destination)
        } else {
            try await encode(asset, picture, start: start, end: end, zoom: nil, to: destination, progress: progress)
        }
    }

    /// The recording as `plan` shows it.
    struct Zoom: Sendable {
        var plan: VideoPlan
        var bitRate: Int
        var painter: ZoomPainter
        /// What the camera filmed, when the plan shows the person.
        var face: URL?
        /// Asked now and then: returns when the work may go on.
        var pause: @Sendable () async -> Void = {}
    }

    static func zoom(_ asset: AVAsset, _ zoom: Zoom, only range: CMTimeRange? = nil, into destination: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let length = try await asset.load(.duration), start = max(range?.start ?? .zero, .zero), end = min(range?.end ?? length, length)
        guard end > start else { throw RecordingError.noFrames }
        try await encode(asset, picture, start: start, end: end, zoom: zoom, isCut: start > .zero || end < length, to: destination, progress: progress)
    }

    /// One stretch without its sound, to be joined with others. `start` and `end` are in
    /// the film.
    static func piece(_ asset: AVAsset, _ zoom: Zoom, start: CMTime, end: CMTime, into destination: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        try await encode(asset, picture, start: start, end: end, zoom: zoom, hasSound: false, to: destination, progress: progress)
    }

    /// With the start kept, a copy is safe when the file hides nothing already
    /// (an older Captura cut by copying) and no picture is stored before one
    /// that is shown earlier.
    static func canCopy(_ picture: AVAssetTrack, isEndCut: Bool) async throws -> Bool {
        let segments = try await picture.load(.segments)
        guard segments.count == 1, let shown = segments.first?.timeMapping.source, shown.start.isNumeric,
              try await picture.load(.canProvideSampleCursors) else { return false }
        if isEndCut, try await picture.load(.requiresFrameReordering) { return false }
        guard let first = picture.makeSampleCursor(presentationTimeStamp: shown.start),
              first.presentationTimeStamp >= shown.start, first.stepInPresentationOrder(byCount: -1) == 0,
              let last = picture.makeSampleCursor(presentationTimeStamp: shown.end) else { return false }
        return last.presentationTimeStamp < shown.end && last.stepInPresentationOrder(byCount: 1) == 0
    }

    /// The stored picture that is on screen at `time`, and when it appeared.
    /// Stored pictures have their own clock: in a finished recording it is two
    /// pictures ahead, in a copied cut it can be seconds.
    private static func cursor(_ track: AVAssetTrack, at time: CMTime) async throws -> (stored: AVSampleCursor, shownAt: CMTime)? {
        let wanted = try await track.loadSamplePresentationTime(forTrackTime: time)
        guard wanted.isNumeric, try await track.load(.canProvideSampleCursors),
              let cursor = track.makeSampleCursor(presentationTimeStamp: wanted) else { return nil }
        return (cursor, time - (wanted - cursor.presentationTimeStamp))
    }

    // MARK: - Encoding

    private static func encode(_ asset: AVAsset, _ picture: AVAssetTrack, start: CMTime, end: CMTime, zoom: Zoom?, isCut: Bool = true, hasSound: Bool = true, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let natural = try await picture.load(.naturalSize), size = zoom?.plan.size ?? natural
        let frameRate = try await picture.load(.nominalFrameRate)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let bits: Int
        if let zoom { bits = zoom.bitRate } else { bits = try await bitRate(picture, size: size, start: start, end: end) }
        // How many pictures there really are. An encoder that waits for more keeps
        // bits for them, and the first ones look poor.
        let time = zoom?.plan.time ?? .film, pieces = time.pieces(in: start.seconds...end.seconds)
        var share = min(1, ((zoom?.plan.movingLength ?? 0) + pieces.reduce(0) { $0 + ($1.speed == 1 ? 0 : $1.length) }) / max(pieces.reduce(0) { $0 + $1.length }, 0.1))
        if zoom?.plan.face != nil { share = max(share, 0.5) }
        let rate = Double(frameRate) * (1 - share) + 60 * share
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bits,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoExpectedSourceFrameRateKey: max(1, Int(rate.rounded())),
                AVVideoMaxKeyFrameIntervalDurationKey: 4,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        videoIn.expectsMediaDataInRealTime = false
        // The zoom is drawn into pictures of its own.
        var drawn: [String: Any]?
        if zoom != nil {
            drawn = ZoomPainter.attributes
            drawn?[kCVPixelBufferWidthKey as String] = Int(size.width)
            drawn?[kCVPixelBufferHeightKey as String] = Int(size.height)
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: drawn)
        writer.add(videoIn)

        let (sounds, pumps) = hasSound ? try await self.sounds(asset, start: start, end: end, isCut: isCut, time: time, writer) : (try AVAssetReader(asset: asset), [])
        var stretches: [Stretch] = []
        for piece in pieces {
            // The ends as they were asked for, not as sums of seconds.
            let low = piece.film.lowerBound == start.seconds ? start : CMTime(film: piece.film.lowerBound), high = piece.film.upperBound == end.seconds ? end : CMTime(film: piece.film.upperBound)
            stretches.append(try await Stretch(asset, picture, piece, start: low, end: high, face: zoom?.plan.face == nil ? nil : zoom?.face, rate: frameRate))
        }
        let opens = time.isPlain ? start : CMTime(film: time.clock(start.seconds)), closes = time.isPlain ? end : CMTime(film: stretches.last.map { $0.piece.end } ?? 0)

        if !pumps.isEmpty { guard sounds.startReading() else { throw RecordingError.writer(sounds.error) } }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: opens)
        let frames = Frames(stretches, input: videoIn, adaptor: adaptor, writer: writer, zoom: zoom, progress: progress)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await frames.run() }
            for pump in pumps { group.addTask { await pump.run() } }
        }
        if Task.isCancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if let failed = (stretches.map(\.reader) + [sounds]).first(where: { $0.status == .failed })?.error ?? stretches.compactMap(\.faces?.error).first {
            writer.cancelWriting()
            throw RecordingError.writer(failed)
        }
        guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
        writer.endSession(atSourceTime: closes)
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    /// The sound from `start` to `end` of the film, on its way into `writer`. It can be
    /// cut anywhere, so it gets a reader with the exact ends.
    static func sounds(_ asset: AVAsset, start: CMTime, end: CMTime, isCut: Bool, time: VideoTime = .film, _ writer: AVAssetWriter) async throws -> (AVAssetReader, [RecordingFiles.Pump]) {
        var tracks = try await asset.loadTracks(withMediaType: .audio), mix: AVAudioMix?
        for track in tracks { _ = try await track.load(.timeRange) }
        var source = asset
        if !time.isPlain, !tracks.isEmpty {
            // As the player has it.
            let made = try time.asset(picture: nil, sounds: tracks)
            (source, mix, tracks) = (made.asset, made.mix, made.asset.tracks(withMediaType: .audio))
        }
        let sounds = try AVAssetReader(asset: source)
        sounds.timeRange = time.isPlain ? CMTimeRange(start: start, end: end) : CMTimeRange(start: CMTime(film: time.clock(start.seconds)), end: CMTime(film: time.clock(end.seconds)))
        var pumps: [RecordingFiles.Pump] = []
        for track in tracks {
            let format = try await track.load(.formatDescriptions).first, channels = format?.audioStreamBasicDescription?.mChannelsPerFrame ?? 1
            if !isCut, time.isPlain {
                // Nothing is cut, so the sound stays exactly as it is.
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
                input.expectsMediaDataInRealTime = false
                sounds.add(output)
                writer.add(input)
                pumps.append(.init(output: output, input: input, writer: writer))
                continue
            }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ]
            let output: AVAssetReaderOutput
            if let mix {
                let mixed = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings), own = AVMutableAudioMix()
                own.inputParameters = mix.inputParameters.filter { $0.trackID == track.trackID }
                mixed.audioMix = own
                mixed.audioTimePitchAlgorithm = .spectral
                output = mixed
            } else { output = AVAssetReaderTrackOutput(track: track, outputSettings: settings) }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels == 1 ? 96_000 : 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            sounds.add(output)
            writer.add(input)
            pumps.append(.init(output: output, input: input, writer: writer))
        }
        return (sounds, pumps)
    }

    /// The pictures of one piece of the film.
    private struct Stretch: @unchecked Sendable {
        let piece: VideoTime.Piece
        let start: CMTime, end: CMTime
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        /// The person at the same time.
        let faces: FaceReader?
        /// With them there is always something new. That many sixtieths of a second are
        /// between two pictures, unless the view moves.
        let pause: Int

        init(_ asset: AVAsset, _ picture: AVAssetTrack, _ piece: VideoTime.Piece, start: CMTime, end: CMTime, face: URL?, rate: Float) async throws {
            if let face { faces = try await FaceReader(face, from: start, to: end) } else { faces = nil }
            pause = rate > 35 ? 1 : 2
            (self.piece, self.start, self.end) = (piece, start, end)
            // From the picture that is on screen at `start`, which began earlier.
            let first = max(try await cursor(picture, at: start)?.shownAt ?? .zero, .zero)
            reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: min(first, start), end: end)
            output = AVAssetReaderTrackOutput(track: picture, outputSettings: ZoomPainter.attributes)
            output.alwaysCopiesSampleData = false
            reader.add(output)
        }
    }

    /// Moves the frames. What began before the cut is shown from the cut on;
    /// of several such frames only the last one was still visible.
    private final class Frames: @unchecked Sendable {
        let stretches: [Stretch]
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let writer: AVAssetWriter
        let zoom: Zoom?
        let progress: (@Sendable (Double) -> Void)?
        /// Pictures that the graphics chip is drawing, in order. While it does, the
        /// next one is read and the last one encoded.
        private var line: [(drawing: ZoomPainter.Drawing, picture: CVPixelBuffer, time: CMTime)] = []
        /// More would not be faster, and every picture takes its room.
        private static let most = 3, mostRooms = 8
        private static let step = CMTime(value: 1, timescale: 60)

        init(_ stretches: [Stretch], input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor, writer: AVAssetWriter, zoom: Zoom?, progress: (@Sendable (Double) -> Void)?) {
            (self.stretches, self.input, self.adaptor, self.writer, self.zoom, self.progress) = (stretches, input, adaptor, writer, zoom, progress)
        }

        func run() async {
            let all = max(stretches.reduce(0) { $0 + ($1.end - $1.start).seconds }, 0.1)
            var done = 0.0, count = 0, said = 0
            for stretch in stretches where writer.status == .writing && !Task.isCancelled {
                guard stretch.reader.startReading() else { break }
                var waiting: (frame: CVPixelBuffer, time: CMTime)?
                while writer.status == .writing, !Task.isCancelled, let sample = autoreleasepool(invoking: { stretch.output.copyNextSampleBuffer() }) {
                    guard let frame = sample.imageBuffer, sample.presentationTimeStamp < stretch.end else { continue }
                    if count % 30 == 0 { await zoom?.pause() }
                    count += 1
                    let time = max(sample.presentationTimeStamp, stretch.start)
                    if let ready = waiting, time > ready.time { await show(ready, until: time, stretch) }
                    waiting = (frame, time)
                    let percent = Int((done + (time - stretch.start).seconds) / all * 100)
                    if percent != said { progress?(Double(percent) / 100); said = percent }
                }
                if let waiting { await show(waiting, until: stretch.end, stretch) }
                done += (stretch.end - stretch.start).seconds
            }
            while !line.isEmpty { await writeFirst() }
            if writer.status == .writing { input.markAsFinished() }
        }

        /// A film has a new picture only when something changes, but the camera
        /// also moves over a still one, and marks come and go: then sixty times
        /// a second.
        private func show(_ item: (frame: CVPixelBuffer, time: CMTime), until next: CMTime, _ stretch: Stretch) async {
            guard let plan = zoom?.plan else { return await append(item.frame, item.time.seconds, at: item.time, stretch) }
            guard stretch.piece.speed == 1 else { return await showFast(item, until: next, stretch) }
            if stretch.faces != nil { return await showFace(item, until: next, stretch, plan) }
            let step = Self.step, shift = CMTime(film: stretch.piece.shift)
            // Whole numbers: 4.15 seconds times sixty is a little more than 249.
            var time = CMTimeConvertScale(item.time, timescale: 60, method: .roundTowardPositiveInfinity)
            if item.time == stretch.start || !plan.isMoving(at: item.time.seconds) {
                await append(item.frame, item.time.seconds, at: item.time + shift, stretch)
                if time <= item.time { time = time + step }
            }
            while time < next, !Task.isCancelled {
                if plan.isMoving(at: time.seconds) || plan.isMoving(at: (time - step).seconds) { await append(item.frame, time.seconds, at: time + shift, stretch) }
                time = time + step
            }
        }

        /// The person moves all the time. The film and the camera each have pictures at
        /// their own moments: both go into one steady rhythm, or there would be twice as many.
        private func showFace(_ item: (frame: CVPixelBuffer, time: CMTime), until next: CMTime, _ stretch: Stretch, _ plan: VideoPlan) async {
            let shift = CMTime(film: stretch.piece.shift)
            var number = Int(CMTimeConvertScale(item.time, timescale: 60, method: .roundTowardPositiveInfinity).value)
            if item.time == stretch.start {
                await append(item.frame, item.time.seconds, at: item.time + shift, stretch)
                if CMTime(value: CMTimeValue(number), timescale: 60) <= item.time { number += 1 }
            }
            while case let time = CMTime(value: CMTimeValue(number), timescale: 60), time < next, !Task.isCancelled {
                if number % stretch.pause == 0 || plan.isMoving(at: time.seconds) { await append(item.frame, time.seconds, at: time + shift, stretch) }
                number += 1
            }
        }

        /// Faster than it was filmed: many pictures come in the time of one, and of
        /// those only the last is seen. All sixty are drawn, so that no cover comes late
        /// that is there only for a moment.
        private func showFast(_ item: (frame: CVPixelBuffer, time: CMTime), until next: CMTime, _ stretch: Stretch) async {
            let piece = stretch.piece, first = CMTime(film: piece.start)
            func number(_ time: CMTime) -> Int { Int(((time - stretch.start).seconds / piece.rate * 60 - 1e-4).rounded(.up)) }
            for number in number(item.time)..<max(number(item.time), number(next)) where !Task.isCancelled {
                await append(item.frame, stretch.start.seconds + Double(number) / 60 * piece.rate, at: first + CMTime(value: CMTimeValue(number), timescale: 60), stretch)
            }
        }

        /// `moment` is in the film, `time` in the video.
        private func append(_ frame: CVPixelBuffer, _ moment: Double, at time: CMTime, _ stretch: Stretch) async {
            guard let zoom else { return await write(frame, at: time) }
            guard let picture = await room(), let drawing = zoom.painter.start(frame, zoom.plan, at: moment, face: stretch.faces?.picture(at: moment), into: picture) else { return writer.cancelWriting() }
            line.append((drawing, picture, time))
            if line.count == Self.most { await writeFirst() }
        }

        /// A buffer for the next picture. The encoder would take any number of them.
        private func room() async -> CVPixelBuffer? {
            let limit = [kCVPixelBufferPoolAllocationThresholdKey: Self.mostRooms] as CFDictionary, started = CACurrentMediaTime()
            while writer.status == .writing, let pool = adaptor.pixelBufferPool {
                var buffer: CVPixelBuffer?
                // An encoder that wants more of them before it begins gets them.
                let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, CACurrentMediaTime() - started < 1 ? limit : nil, &buffer)
                guard result == kCVReturnWouldExceedAllocationThreshold else { return buffer }
                // What is drawn goes to the encoder first, which then frees one.
                if line.isEmpty { try? await Task.sleep(for: .microseconds(500)) } else { await writeFirst() }
            }
            return nil
        }

        private func writeFirst() async {
            let first = line.removeFirst()
            guard first.drawing.finish() else { return writer.cancelWriting() }
            await write(first.picture, at: first.time)
        }

        private func write(_ picture: CVPixelBuffer, at time: CMTime) async {
            while writer.status == .writing, !input.isReadyForMoreMediaData { try? await Task.sleep(for: .microseconds(500)) }
            guard writer.status == .writing else { return }
            _ = autoreleasepool { adaptor.append(picture, withPresentationTime: time) }
        }
    }

    /// As many bits as this stretch has now, and some more, because encoding
    /// twice costs a little each time.
    private static func bitRate(_ track: AVAssetTrack, size: CGSize, start: CMTime, end: CMTime) async throws -> Int {
        let least = RecordingQuality.small.bitRate(size: size, fps: 30)
        guard let (cursor, shownAt) = try await cursor(track, at: start) else { return least * 2 }
        let stop = cursor.presentationTimeStamp + (end - shownAt)
        var bytes: Int64 = 0
        repeat { bytes += cursor.currentSampleStorageRange.length } while cursor.stepInDecodeOrder(byCount: 1) == 1 && cursor.presentationTimeStamp < stop
        return max(least, Int(Double(bytes) * 8 / max((end - start).seconds, 0.1) * 1.3))
    }
}
