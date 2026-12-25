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
        /// Asked now and then: returns when the work may go on.
        var pause: @Sendable () async -> Void = {}
    }

    static func zoom(_ asset: AVAsset, _ zoom: Zoom, only range: CMTimeRange? = nil, into destination: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let length = try await asset.load(.duration), start = max(range?.start ?? .zero, .zero), end = min(range?.end ?? length, length)
        guard end > start else { throw RecordingError.noFrames }
        try await encode(asset, picture, start: start, end: end, zoom: zoom, isCut: start > .zero || end < length, to: destination, progress: progress)
    }

    /// One stretch without its sound, to be joined with others.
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

        // From the picture that is on screen at `start`, which began earlier.
        let first = max(try await cursor(picture, at: start)?.shownAt ?? .zero, .zero)
        let pictures = try AVAssetReader(asset: asset)
        pictures.timeRange = CMTimeRange(start: min(first, start), end: end)
        let videoOut = AVAssetReaderTrackOutput(track: picture, outputSettings: ZoomPainter.attributes)
        videoOut.alwaysCopiesSampleData = false
        pictures.add(videoOut)
        let bits: Int
        if let zoom { bits = zoom.bitRate } else { bits = try await bitRate(picture, size: size, start: start, end: end) }
        // How many pictures there really are. An encoder that waits for more keeps
        // bits for them, and the first ones look poor.
        let share = min(1, (zoom?.plan.movingLength ?? 0) / max((end - start).seconds, 0.1))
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

        let (sounds, pumps) = hasSound ? try await self.sounds(asset, start: start, end: end, isCut: isCut, writer) : (try AVAssetReader(asset: asset), [])

        guard pictures.startReading() else { throw RecordingError.writer(pictures.error) }
        if !pumps.isEmpty { guard sounds.startReading() else { throw RecordingError.writer(sounds.error) } }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: start)
        let frames = Frames(output: videoOut, input: videoIn, adaptor: adaptor, writer: writer, start: start, end: end, zoom: zoom, progress: progress)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await frames.run() }
            for pump in pumps { group.addTask { await pump.run() } }
        }
        if Task.isCancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if let failed = [pictures, sounds].first(where: { $0.status == .failed }) {
            writer.cancelWriting()
            throw RecordingError.writer(failed.error)
        }
        guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    /// The sound from `start` to `end`, on its way into `writer`. It can be cut
    /// anywhere, so it gets a reader with the exact ends.
    static func sounds(_ asset: AVAsset, start: CMTime, end: CMTime, isCut: Bool, _ writer: AVAssetWriter) async throws -> (AVAssetReader, [RecordingFiles.Pump]) {
        let sounds = try AVAssetReader(asset: asset)
        sounds.timeRange = CMTimeRange(start: start, end: end)
        var pumps: [RecordingFiles.Pump] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let format = try await track.load(.formatDescriptions).first, channels = format?.audioStreamBasicDescription?.mChannelsPerFrame ?? 1
            if !isCut {
                // Nothing is cut, so the sound stays exactly as it is.
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
                input.expectsMediaDataInRealTime = false
                sounds.add(output)
                writer.add(input)
                pumps.append(.init(output: output, input: input, writer: writer))
                continue
            }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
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

    /// Moves the frames. What began before the cut is shown from the cut on;
    /// of several such frames only the last one was still visible.
    private final class Frames: @unchecked Sendable {
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let writer: AVAssetWriter
        let start: CMTime, end: CMTime
        let zoom: Zoom?
        let progress: (@Sendable (Double) -> Void)?
        /// Pictures that the graphics chip is drawing, in order. While it does, the
        /// next one is read and the last one encoded.
        private var line: [(drawing: ZoomPainter.Drawing, picture: CVPixelBuffer, time: CMTime)] = []
        /// More would not be faster, and every picture takes its room.
        private static let most = 3, mostRooms = 8

        init(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor, writer: AVAssetWriter, start: CMTime, end: CMTime, zoom: Zoom?, progress: (@Sendable (Double) -> Void)?) {
            (self.output, self.input, self.adaptor, self.writer, self.start, self.end, self.zoom, self.progress) = (output, input, adaptor, writer, start, end, zoom, progress)
        }

        func run() async {
            var waiting: (frame: CVPixelBuffer, time: CMTime)?, count = 0, said = 0
            while writer.status == .writing, !Task.isCancelled, let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
                guard let frame = sample.imageBuffer, sample.presentationTimeStamp < end else { continue }
                if count % 30 == 0 { await zoom?.pause() }
                count += 1
                let time = max(sample.presentationTimeStamp, start)
                if let ready = waiting, time > ready.time { await show(ready, until: time) }
                waiting = (frame, time)
                let percent = Int((time - start).seconds / (end - start).seconds * 100)
                if percent != said { progress?(Double(percent) / 100); said = percent }
            }
            if let waiting { await show(waiting, until: end) }
            while !line.isEmpty { await writeFirst() }
            if writer.status == .writing { input.markAsFinished() }
        }

        /// A film has a new picture only when something changes, but the camera
        /// also moves over a still one, and marks come and go: then sixty times
        /// a second.
        private func show(_ item: (frame: CVPixelBuffer, time: CMTime), until next: CMTime) async {
            guard let plan = zoom?.plan else { return await append(item) }
            let step = CMTime(value: 1, timescale: 60)
            // Whole numbers: 4.15 seconds times sixty is a little more than 249.
            var time = CMTimeConvertScale(item.time, timescale: 60, method: .roundTowardPositiveInfinity)
            if item.time == start || !plan.isMoving(at: item.time.seconds) {
                await append(item)
                if time <= item.time { time = time + step }
            }
            while time < next, !Task.isCancelled {
                if plan.isMoving(at: time.seconds) || plan.isMoving(at: (time - step).seconds) { await append((item.frame, time)) }
                time = time + step
            }
        }

        private func append(_ item: (frame: CVPixelBuffer, time: CMTime)) async {
            guard let zoom else { return await write(item.frame, at: item.time) }
            guard let picture = await room(), let drawing = zoom.painter.start(item.frame, zoom.plan, at: item.time.seconds, into: picture) else { return writer.cancelWriting() }
            line.append((drawing, picture, item.time))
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
