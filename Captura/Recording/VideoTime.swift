import AVFoundation

/// A part in the middle of a video that is not as it was filmed.
struct Pace: Codable, Equatable, Sendable {
    /// Seconds in the film.
    var range: ClosedRange<Double>
    /// How many seconds of the film are in one of the video. 0: none, it is cut out.
    var speed: Double

    var isGone: Bool { speed == 0 }

    /// What can be chosen.
    static let speeds = [2.0, 4, 8]
    /// Faster than this a voice is only noise.
    static let fastestSound = 2.0
    /// What always stays of a video, and the shortest part that can be made.
    static let least = 0.5, shortest = 0.2

    /// In order, only inside of what stays, and as few as possible: a part that is cut
    /// out at an end is no part, the video is just shorter there.
    static func tidy(_ paces: [Pace], in ends: ClosedRange<Double>) -> (ends: ClosedRange<Double>, paces: [Pace]) {
        var (low, high) = (ends.lowerBound, ends.upperBound), result: [Pace] = []
        let near = 0.05
        for pace in paces.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            let start = max(pace.range.lowerBound, result.last?.range.upperBound ?? low, low), end = min(pace.range.upperBound, high)
            guard end - start > near else { continue }
            if let last = result.last, last.speed == pace.speed, start - last.range.upperBound < near {
                result[result.count - 1].range = last.range.lowerBound...end
            } else { result.append(Pace(range: start...end, speed: pace.speed)) }
        }
        while let first = result.first, first.isGone, first.range.lowerBound - low < near { low = first.range.upperBound; result.removeFirst() }
        while let last = result.last, last.isGone, high - last.range.upperBound < near { high = last.range.lowerBound; result.removeLast() }
        return (low...max(low, high), result)
    }
}

/// When each moment of the film comes in the video. Counted from the start of the
/// film: until the first change both clocks are the same.
struct VideoTime: Equatable, Sendable {
    /// What stays, at one speed.
    struct Piece: Equatable, Sendable {
        var film: ClosedRange<Double>
        /// In the video.
        var start: Double, length: Double
        /// As somebody chose it.
        var speed: Double

        var end: Double { start + length }
        /// The real speed: a piece ends with a whole picture.
        var rate: Double { (film.upperBound - film.lowerBound) / length }
        /// From the film to the video, at the speed it was filmed.
        var shift: Double { start - film.lowerBound }
    }

    /// In order. Empty: the film as it is.
    let pieces: [Piece]
    /// What is cut out in the middle, in seconds of the film.
    let gaps: [ClosedRange<Double>]
    static let film = VideoTime([], length: 0)

    /// Pictures in a second.
    private static let rate = 60.0
    /// Less than any picture: two sums that should be the same differ a little.
    private static let tiny = 1e-6

    init(_ paces: [Pace], length: Double) {
        guard !paces.isEmpty else { (pieces, gaps) = ([], []); return }
        var pieces: [Piece] = [], now = 0.0, clock = 0.0
        func add(_ film: ClosedRange<Double>, _ speed: Double) {
            let seconds = film.upperBound - film.lowerBound
            guard seconds > Self.tiny else { return }
            // At the speed it was filmed nothing may move, not even a little.
            let length = speed == 1 ? seconds : max(1, (seconds / speed * Self.rate).rounded()) / Self.rate
            pieces.append(Piece(film: film, start: clock, length: length, speed: speed))
            clock += length
        }
        for pace in paces where pace.range.lowerBound >= now - Self.tiny {
            add(now...max(now, pace.range.lowerBound), 1)
            if !pace.isGone { add(pace.range, pace.speed) }
            now = pace.range.upperBound
        }
        add(now...max(now, length), 1)
        self.pieces = pieces
        gaps = zip([0] + pieces.map(\.film.upperBound), pieces.map(\.film.lowerBound)).compactMap { $1 - $0 > Self.tiny ? $0...$1 : nil }
    }

    var isPlain: Bool { pieces.isEmpty }

    /// When this moment of the film is shown. For one that is cut out: when it would
    /// have been.
    func clock(_ film: Double) -> Double {
        guard let first = pieces.first, let last = pieces.last else { return film }
        guard film >= first.film.lowerBound else { return first.start + min(0, film) }
        guard let piece = pieces.last(where: { $0.film.lowerBound <= film + Self.tiny }) else { return film }
        guard film > piece.film.upperBound else { return piece.start + (film - piece.film.lowerBound) / piece.rate }
        return piece == last ? piece.end + film - piece.film.upperBound : piece.end
    }

    /// What the video shows at this moment. At a cut: what comes after it.
    func film(_ clock: Double) -> Double {
        guard let first = pieces.first, let piece = pieces.last(where: { $0.start <= clock + Self.tiny }) else { return pieces.first.map { $0.film.lowerBound + clock - $0.start } ?? clock }
        guard clock >= first.start, clock < piece.end else { return piece.film.upperBound + clock - piece.end }
        return piece.film.lowerBound + max(0, clock - piece.start) * piece.rate
    }

    /// How long a stretch of the film is in the video.
    func length(_ film: ClosedRange<Double>) -> Double { clock(film.upperBound) - clock(film.lowerBound) }

    /// It is not in the video.
    func skips(_ film: Double) -> Bool { gaps.contains { $0.lowerBound - Self.tiny <= film && film < $0.upperBound - Self.tiny } }

    /// The pieces that are in a stretch of the film, and only as much of them.
    func pieces(in range: ClosedRange<Double>) -> [Piece] {
        guard !isPlain else { return [Piece(film: range, start: range.lowerBound, length: range.upperBound - range.lowerBound, speed: 1)] }
        return pieces.compactMap { piece in
            let low = max(piece.film.lowerBound, range.lowerBound), high = min(piece.film.upperBound, range.upperBound)
            guard high - low > Self.tiny else { return nil }
            var piece = piece
            let start = clock(low), end = high == piece.film.upperBound ? piece.end : clock(high)
            (piece.film, piece.start, piece.length) = (low...high, start, end - start)
            return piece
        }
    }
}

extension CMTime {
    /// Fine enough for every picture and every tenth of a second.
    init(film seconds: Double) { self.init(seconds: seconds, preferredTimescale: 600) }
}

// MARK: - A film with another time

extension VideoTime {
    /// The person has a file of their own, where every track can have the same number as
    /// one of the film.
    static let faceTrack: CMPersistentTrackID = 9_000

    /// The film as an asset that already has this time, for the player and for the
    /// sound. The first moment of the film is its first one too. `face`: the person is in
    /// it too, beside the film.
    func asset(picture: AVAssetTrack?, sounds: [AVAssetTrack], face: AVAssetTrack? = nil) throws -> (asset: AVComposition, mix: AVAudioMix?) {
        func exact(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }
        let result = AVMutableComposition()
        var quiet: [AVMutableAudioMixInputParameters] = []
        let all = ([picture] + sounds).compactMap { $0?.timeRange.end.seconds }.max() ?? 0
        for track in [picture, face].compactMap({ $0 }) + sounds {
            guard let copy = result.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: track === face ? Self.faceTrack : track.trackID) else { throw RecordingError.noFrames }
            for piece in isPlain ? [Piece(film: 0...all, start: 0, length: all, speed: 1)] : pieces {
                let start = exact(piece.film.lowerBound)
                // One sound can begin later than the picture, or end sooner.
                let part = CMTimeRange(start: start, end: exact(piece.film.upperBound)).intersection(track.timeRange)
                guard part.duration > .zero else { continue }
                let at = exact(piece.start + (part.start - start).seconds / piece.rate)
                try copy.insertTimeRange(part, of: track, at: at)
                if piece.speed != 1 { copy.scaleTimeRange(CMTimeRange(start: at, duration: part.duration), toDuration: exact(part.duration.seconds / piece.rate)) }
            }
            if track.mediaType == .audio, !isPlain { quiet.append(volume(copy)) }
        }
        guard !quiet.isEmpty else { return (result, nil) }
        let mix = AVMutableAudioMix()
        mix.inputParameters = quiet
        return (result, mix)
    }

    /// Nothing where it runs too fast for a voice. And at every seam it goes down and
    /// up again, so short that nobody hears it: without that a cut clicks.
    private func volume(_ track: AVCompositionTrack) -> AVMutableAudioMixInputParameters {
        let result = AVMutableAudioMixInputParameters(track: track), soft = 0.008
        result.audioTimePitchAlgorithm = .spectral
        for (index, piece) in pieces.enumerated() {
            func ramp(_ from: Float, _ to: Float, _ start: Double, _ length: Double) {
                result.setVolumeRamp(fromStartVolume: from, toEndVolume: to, timeRange: CMTimeRange(
                    start: CMTime(seconds: start, preferredTimescale: 48_000), duration: CMTime(seconds: length, preferredTimescale: 48_000)
                ))
            }
            let edge = min(soft, piece.length / 4)
            guard piece.speed <= Pace.fastestSound else { result.setVolume(0, at: CMTime(seconds: piece.start, preferredTimescale: 48_000)); continue }
            if index == 0 { result.setVolume(1, at: .zero) } else { ramp(0, 1, piece.start, edge) }
            if index < pieces.count - 1 { ramp(1, 0, piece.end - edge, edge) }
        }
        return result
    }
}
