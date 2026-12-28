import AVFoundation
import os

/// Makes a video out of pieces that are there already, and encodes only what is
/// different. Between two key pictures a video needs nothing from outside, so such a
/// stretch can be taken over as it is stored: that is as quick as copying a file.
enum VideoPieces {
    /// A video that was made from the same film.
    struct Source: Sendable {
        var url: URL
        /// Where it begins in the film.
        var start: CMTime
        /// Where it does not show what is wanted now, in seconds of the film.
        var changes: [ClosedRange<Double>]
    }

    /// Raised when the same look is drawn in another way: older files are not mixed
    /// with new pieces then.
    static let version = 1

    /// From one key picture to the next.
    private struct Group { var source: Int, start: CMTime, end: CMTime }
    /// In the time of the finished video.
    private struct Part { var url: URL, offset: CMTime, start: CMTime, end: CMTime }
    private struct Unfit: Error {}
    #if DEBUG
    static let notes = OSAllocatedUnfairLock(initialState: "")
    #endif

    /// False when too little can be used again, or when the pieces do not fit
    /// together. Then `destination` is not there.
    static func make(_ film: AVURLAsset, _ zoom: VideoTrimmer.Zoom, from sources: [Source], range: CMTimeRange?, bitRate: @Sendable (ClosedRange<Double>) -> Int, into destination: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Bool {
        let length = try await film.load(.duration), start = max(range?.start ?? .zero, .zero), end = min(range?.end ?? length, length)
        guard end > start else { return false }
        var groups: [Group] = []
        for (index, source) in sources.enumerated() {
            groups += (try? await self.groups(source, index, size: zoom.plan.size, start: start, end: end)) ?? []
        }
        // Of two that begin together the longer one.
        groups.sort { ($0.start, $1.end) < ($1.start, $0.end) }

        // What is there, and the gaps between.
        var parts: [Part?] = [], gaps: [(at: Int, start: CMTime, end: CMTime, clock: ClosedRange<CMTime>)] = [], gone = 0.0, all = 0.0
        for piece in zoom.plan.time.pieces(in: start.seconds...end.seconds) {
            var now = piece.film.lowerBound == start.seconds ? start : CMTime(film: piece.film.lowerBound)
            let stop = piece.film.upperBound == end.seconds ? end : CMTime(film: piece.film.upperBound), shift = zoom.plan.time.isPlain ? .zero : CMTime(film: piece.shift)
            all += piece.length
            func gap(until time: CMTime) {
                guard time > now else { return }
                let clock = piece.speed == 1 ? now + shift...time + shift : CMTime(film: piece.start)...CMTime(film: piece.end)
                gaps.append((parts.count, now, time, clock))
                parts.append(nil)
                gone += (clock.upperBound - clock.lowerBound).seconds
                now = time
            }
            for group in groups where piece.speed == 1 && group.start >= now && group.start < stop {
                // Too short to begin an encoder for: it goes along with the next.
                gap(until: group.start)
                let source = sources[group.source], end = min(group.end, stop)
                if let last = parts.last ?? nil, last.url == source.url, last.end == group.start + shift, last.offset == source.start + shift { parts[parts.count - 1]?.end = end + shift } else {
                    parts.append(Part(url: source.url, offset: source.start + shift, start: group.start + shift, end: end + shift))
                }
                now = end
            }
            gap(until: stop)
        }
        #if DEBUG
        notes.withLock { $0 = String(format: "%.1f of %.1f s drawn in %d parts", gone, all, gaps.count) }
        #endif
        guard gone < all * 0.95 else { return false }

        let room = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? FileManager.default.removeItem(at: room) }
        do {
            var done = 0.0
            for (number, gap) in gaps.enumerated() {
                try Task.checkCancellation()
                let seconds = (gap.clock.upperBound - gap.clock.lowerBound).seconds, file = room.appendingPathComponent("\(number).mp4"), before = done
                var piece = zoom
                piece.bitRate = bitRate(gap.start.seconds...gap.end.seconds)
                try await VideoTrimmer.piece(film, piece, start: gap.start, end: gap.end, into: file) { progress?((before + $0 * seconds) / max(gone, 0.01) * 0.95) }
                parts[gap.at] = Part(url: file, offset: gap.clock.lowerBound, start: gap.clock.lowerBound, end: gap.clock.upperBound)
                done += seconds
            }
            try await join(parts.compactMap { $0 }, sound: film, isCut: start > .zero || end < length, start: start, end: end, time: zoom.plan.time, into: destination)
            return true
        } catch {
            try? FileManager.default.removeItem(at: destination)
            if Task.isCancelled { throw CancellationError() }
            AppState.debugLog("the pieces do not fit: \(error)")
            return false
        }
    }

    /// The stretches of a source that can be taken over.
    private static func groups(_ source: Source, _ index: Int, size: CGSize, start: CMTime, end: CMTime) async throws -> [Group] {
        let asset = AVURLAsset(url: source.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let (natural, reorders, segments, cursors) = try await track.load(.naturalSize, .requiresFrameReordering, .segments, .canProvideSampleCursors)
        guard natural == size, !reorders, cursors, segments.count == 1, let map = segments.first?.timeMapping, map.source.start.isNumeric,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return [] }
        var keys: [CMTime] = []
        let shift = map.target.start - map.source.start + source.start, stop = map.target.end + source.start
        repeat {
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                let time = cursor.presentationTimeStamp + shift
                // What an edit hides at the start is not ours to show.
                if time >= source.start { keys.append(time) }
            }
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return keys.indices.compactMap { at in
            let low = keys[at], next = at + 1 < keys.count ? keys[at + 1] : stop
            guard next > low, low >= start, low < end else { return nil }
            // It can end anywhere, only not begin: no picture needs a later one.
            let change = source.changes.filter { $0.upperBound > low.seconds - 0.02 && $0.lowerBound < next.seconds + 0.02 }.map(\.lowerBound).min()
            let high = change.map { min(next, CMTime(value: CMTimeValue((($0 - 0.02) * 60).rounded(.down)), timescale: 60)) } ?? next
            return (high - low).seconds > (change == nil ? 0 : 0.5) ? Group(source: index, start: low, end: high) : nil
        }
    }

    // MARK: - Joining

    private static func join(_ parts: [Part], sound film: AVURLAsset, isCut: Bool, start: CMTime, end: CMTime, time: VideoTime, into destination: URL) async throws {
        var tracks: [URL: (asset: AVURLAsset, track: AVAssetTrack, format: CMFormatDescription)] = [:]
        for part in parts where tracks[part.url] == nil {
            let asset = AVURLAsset(url: part.url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first, let format = try await track.load(.formatDescriptions).first else { throw Unfit() }
            tracks[part.url] = (asset, track, format)
        }
        guard let format = common(tracks.values.map(\.format)) else { throw Unfit() }
        let writer = try AVAssetWriter(outputURL: destination, fileType: RecordingFiles.kind(destination))
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        let (sounds, pumps) = try await VideoTrimmer.sounds(film, start: start, end: end, isCut: isCut, time: time, writer)
        if !pumps.isEmpty { guard sounds.startReading() else { throw RecordingError.writer(sounds.error) } }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: parts.first?.start ?? start)
        let ready = tracks
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { if writer.status == .writing { input.markAsFinished() } }
                var last = CMTime.negativeInfinity
                for part in parts {
                    guard let (asset, track, _) = ready[part.url] else { throw Unfit() }
                    last = try await copy(part, asset, track, format, after: last, input, writer)
                }
            }
            for pump in pumps { group.addTask { await pump.run() } }
            do { try await group.waitForAll() } catch {
                writer.cancelWriting()
                throw error
            }
        }
        if Task.isCancelled { writer.cancelWriting(); throw CancellationError() }
        guard writer.status == .writing, sounds.status != .failed else {
            writer.cancelWriting()
            throw RecordingError.writer(writer.error ?? sounds.error)
        }
        writer.endSession(atSourceTime: parts.last?.end ?? end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    private static func copy(_ part: Part, _ asset: AVURLAsset, _ track: AVAssetTrack, _ format: CMFormatDescription, after: CMTime, _ input: AVAssetWriterInput, _ writer: AVAssetWriter) async throws -> CMTime {
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.timeRange = CMTimeRange(start: part.start - part.offset, end: part.end - part.offset)
        reader.add(output)
        guard reader.startReading() else { throw RecordingError.writer(reader.error) }
        var last = after, isFirst = true
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0 else { continue }
            let time = sample.presentationTimeStamp + part.offset
            guard time >= part.start - CMTime(value: 1, timescale: 1_000), time < part.end else { continue }
            guard sample.numSamples == 1, let data = sample.dataBuffer, time > last else { throw Unfit() }
            let notes = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let isKey = !(notes?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
            // Without its key picture a piece would show rubbish.
            if isFirst, !isKey || time > part.start + CMTime(value: 1, timescale: 1_000) { throw Unfit() }
            isFirst = false
            let moved = try CMSampleBuffer(dataBuffer: data, formatDescription: format, numSamples: 1, sampleTimings: [
                CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: time, decodeTimeStamp: time),
            ], sampleSizes: [data.dataLength])
            if !isKey, let all = CMSampleBufferGetSampleAttachmentsArray(moved, createIfNecessary: true), CFArrayGetCount(all) > 0 {
                let note = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(note, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            while writer.status == .writing, !input.isReadyForMoreMediaData {
                if Task.isCancelled { throw CancellationError() }
                try? await Task.sleep(for: .microseconds(300))
            }
            guard input.append(moved) else { throw RecordingError.writer(writer.error) }
            last = time
        }
        guard reader.status == .completed, !isFirst else { throw Unfit() }
        return last
    }

    /// One description that is true for all of them. The encoder writes the same one
    /// each time, except for the level: how much a player must be able to do. The
    /// highest is right for every piece.
    private static func common(_ formats: [CMFormatDescription]) -> CMFormatDescription? {
        func sets(_ format: CMFormatDescription) -> [[UInt8]]? {
            var count = 0, header: Int32 = 0
            guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264,
                  CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header) == noErr,
                  count == 2, header == 4 else { return nil }
            return (0..<2).compactMap { index in
                var bytes: UnsafePointer<UInt8>?, size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let bytes, size > 3 else { return nil }
                return Array(UnsafeBufferPointer(start: bytes, count: size))
            }
        }
        let all = formats.compactMap(sets)
        guard all.count == formats.count, var first = all.first, first.count == 2 else { return nil }
        for one in all {
            guard one.count == 2, one[1] == first[1] else { return nil }
            var other = one[0]
            other[3] = first[0][3]
            guard other == first[0] else { return nil }
            first[0][3] = max(first[0][3], one[0][3])
        }
        // The colors and the rest, as in the first.
        guard let extensions = CMFormatDescriptionGetExtensions(formats[0]) as? [CFString: Any] else { return nil }
        var kept = extensions
        kept[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = nil
        kept[kCMFormatDescriptionExtension_VerbatimSampleDescription] = nil
        var result: CMFormatDescription?
        first[0].withUnsafeBufferPointer { a in
            first[1].withUnsafeBufferPointer { b in
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: [a.baseAddress!, b.baseAddress!], parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4, formatDescriptionOut: &result)
            }
        }
        guard let made = result, let own = CMFormatDescriptionGetExtensions(made) as? [CFString: Any] else { return nil }
        var full: CMFormatDescription?
        let size = CMVideoFormatDescriptionGetDimensions(made)
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264, width: size.width, height: size.height, extensions: own.merging(kept) { _, old in old } as CFDictionary, formatDescriptionOut: &full)
        return full
    }
}

// MARK: - What is different

extension VideoPlan {
    /// The times at which two looks of one film differ. Nil: all the time.
    static func changes(_ old: VideoLook, _ oldPlan: VideoPlan, _ new: VideoLook, _ newPlan: VideoPlan, in range: ClosedRange<Double>) -> [ClosedRange<Double>]? {
        guard oldPlan.size == newPlan.size, oldPlan.part == newPlan.part else { return nil }
        var changes: [ClosedRange<Double>] = []
        let before = old.edits.marks, after = new.edits.marks
        let common = before.filter(after.contains)
        // Another order can put one over the other. And twice the same is rare
        // enough not to think about.
        guard common == after.filter(before.contains) else { return nil }
        for mark in before.filter({ !after.contains($0) }) + after.filter({ !before.contains($0) }) {
            guard let time = mark.time else { return nil }
            changes.append(time.lowerBound - Time.fade - 0.1...time.upperBound + Time.fade + 0.1)
        }
        return changes + Self.changes(oldPlan, newPlan, range)
    }

    /// Where the camera looks at something else, the person is somewhere else, or another
    /// shortcut is there, each by its own clock.
    private static func changes(_ old: VideoPlan, _ new: VideoPlan, _ range: ClosedRange<Double>) -> [ClosedRange<Double>] {
        // They are there all the time, or never.
        guard (old.face == nil) == (new.face == nil) else { return [range.lowerBound...max(range.lowerBound, range.upperBound + 1)] }
        let isSameFace = old.face == new.face && (old.time == new.time || (new.face?.steps.count ?? 1) == 1)
        let isSameSign = old.signs.map(\.sign) == new.signs.map(\.sign) && (old.time == new.time || new.signs.isEmpty) && old.signs.map(\.box) == new.signs.map(\.box)
        guard old.camera != new.camera || old.time != new.time && !(old.camera.steps.isEmpty && new.camera.steps.isEmpty) || !isSameFace || !isSameSign else { return [] }
        var changes: [ClosedRange<Double>] = [], from: Double?
        let frames = Int(range.lowerBound * 60)...max(Int(range.lowerBound * 60), Int((range.upperBound * 60).rounded(.up)))
        for frame in frames {
            let time = Double(frame) / 60, a = old.view(at: time), b = new.view(at: time)
            var isSame = abs(a.minX - b.minX) < 1e-4 && abs(a.minY - b.minY) < 1e-4 && abs(a.width - b.width) < 1e-4
            if isSame, !isSameFace { isSame = old.faceBox(at: time) == new.faceBox(at: time) }
            if isSame, !isSameSign {
                let a = old.sign(at: time), b = new.sign(at: time)
                isSame = a?.sign.sign.words == b?.sign.sign.words && a?.sign.box == b?.sign.box && abs((a?.share ?? 0) - (b?.share ?? 0)) < 0.01
            }
            if !isSame { from = from ?? time - 1.0 / 60 } else if let start = from { changes.append(start...time); from = nil }
        }
        if let from { changes.append(from...max(from, range.upperBound + 1)) }
        return changes
    }

    /// The stretches of a file with this plan, each as a film of its own: it knows where
    /// it begins, and that it has nothing of the rest. Only what runs as it was filmed.
    func sources(_ file: URL, _ changes: [ClosedRange<Double>]) -> [VideoPieces.Source] {
        let begin = cut?.lowerBound ?? 0
        guard !time.isPlain else { return [VideoPieces.Source(url: file, start: CMTime(film: begin), changes: changes)] }
        return time.pieces(in: cut ?? 0...(time.pieces.last?.film.upperBound ?? 0)).filter { $0.speed == 1 }.map { piece in
            VideoPieces.Source(url: file, start: CMTime(film: time.clock(begin) - piece.shift), changes: changes + [
                -1e6...piece.film.lowerBound - 0.03, piece.film.upperBound + 0.021...max(1e6, piece.film.upperBound + 1),
            ])
        }
    }

    /// Seconds in which every picture is new, in one stretch.
    func movingLength(in range: ClosedRange<Double>) -> Double {
        Double(stride(from: range.lowerBound, to: range.upperBound, by: 1.0 / 30).count { isMoving(at: $0) }) / 30
    }
}
