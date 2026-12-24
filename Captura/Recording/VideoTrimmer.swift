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
            try await encode(asset, picture, start: start, end: end, to: destination, progress: progress)
        }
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

    private static func encode(_ asset: AVAsset, _ picture: AVAssetTrack, start: CMTime, end: CMTime, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let size = try await picture.load(.naturalSize)
        let frameRate = try await picture.load(.nominalFrameRate)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        // From the picture that is on screen at `start`, which began earlier.
        let first = max(try await cursor(picture, at: start)?.shownAt ?? .zero, .zero)
        let pictures = try AVAssetReader(asset: asset)
        pictures.timeRange = CMTimeRange(start: min(first, start), end: end)
        let videoOut = AVAssetReaderTrackOutput(track: picture, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOut.alwaysCopiesSampleData = false
        pictures.add(videoOut)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: ScreenRecorder.colors,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: try await bitRate(picture, size: size, start: start, end: end),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
                AVVideoMaxKeyFrameIntervalDurationKey: 4,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: nil)
        writer.add(videoIn)

        // Sound can be cut anywhere, so it gets a reader with the exact ends.
        let sounds = try AVAssetReader(asset: asset)
        sounds.timeRange = CMTimeRange(start: start, end: end)
        var pumps: [RecordingFiles.Pump] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let channels = try await track.load(.formatDescriptions).first?.audioStreamBasicDescription?.mChannelsPerFrame ?? 1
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

        guard pictures.startReading() else { throw RecordingError.writer(pictures.error) }
        if !pumps.isEmpty { guard sounds.startReading() else { throw RecordingError.writer(sounds.error) } }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: start)
        let frames = Frames(output: videoOut, input: videoIn, adaptor: adaptor, writer: writer, start: start, end: end, progress: progress)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await frames.run() }
            for pump in pumps { group.addTask { await pump.run() } }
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

    /// Moves the frames. What began before the cut is shown from the cut on;
    /// of several such frames only the last one was still visible.
    private struct Frames: @unchecked Sendable {
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let writer: AVAssetWriter
        let start: CMTime, end: CMTime
        let progress: (@Sendable (Double) -> Void)?

        func run() async {
            var waiting: (frame: CVPixelBuffer, time: CMTime)?
            while writer.status == .writing, let sample = output.copyNextSampleBuffer() {
                guard let frame = sample.imageBuffer, sample.presentationTimeStamp < end else { continue }
                let time = max(sample.presentationTimeStamp, start)
                if let ready = waiting, time > ready.time { await append(ready) }
                waiting = (frame, time)
                progress?((time - start).seconds / (end - start).seconds)
            }
            if let waiting { await append(waiting) }
            if writer.status == .writing { input.markAsFinished() }
        }

        private func append(_ item: (frame: CVPixelBuffer, time: CMTime)) async {
            while writer.status == .writing, !input.isReadyForMoreMediaData { try? await Task.sleep(for: .microseconds(500)) }
            guard writer.status == .writing else { return }
            adaptor.append(item.frame, withPresentationTime: item.time)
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
