import AVFoundation

/// The person who records, in a round window over the video. The camera is filmed
/// beside the screen and never into it: so the person can be moved, or left out,
/// afterwards, and the zoom on clicks does not take the window along.
struct Face: Codable, Equatable, Sendable {
    /// From this moment of the film on it is here. 0 is the left or upper edge, 1 the
    /// other one, with some air: a corner stays a corner in every shape and size.
    struct Step: Codable, Equatable, Sendable { var time: Double, place: CGPoint }

    /// In order, never empty.
    private(set) var steps: [Step]
    /// How wide it is, as a part of the shorter side of the video.
    var size: Double

    static let sizes = 0.12...0.6, usual = 0.24, corner = CGPoint(x: 1, y: 1)
    /// To the edges of the video, measured like the size.
    static let air = 0.03
    /// The way to another place, in seconds.
    static let moving = 0.4

    init(place: CGPoint = corner, size: Double = usual) {
        steps = [Step(time: 0, place: place)]
        self.size = min(max(size, Self.sizes.lowerBound), Self.sizes.upperBound)
    }

    /// While it is filmed: somebody put it somewhere else.
    mutating func add(_ place: CGPoint, time: Double) {
        guard place != steps.last?.place else { return }
        let start = max(0, time - Self.moving)
        // Put down and taken again at once is one move.
        if let last = steps.last, start - last.time < 1 { steps[steps.count - 1].place = place } else { steps.append(Step(time: start, place: place)) }
    }

    /// Afterwards: only for as long as it stood there.
    mutating func move(to place: CGPoint, at time: Double) { steps[index(at: time)].place = place }

    /// Where it goes to, or stands, at this moment.
    func place(at time: Double) -> CGPoint { steps[index(at: time)].place }

    private func index(at time: Double) -> Int { steps.lastIndex { $0.time <= time } ?? 0 }

    /// In a video of this size, from the top left. `clock` is the time of the video.
    func box(at clock: Double, _ time: VideoTime = .film, in all: CGSize) -> CGRect {
        var place = steps[0].place
        for step in steps.dropFirst() {
            let start = time.clock(step.time)
            guard start < clock else { break }
            let share = ZoomCamera.ease((clock - start) / Self.moving)
            place = CGPoint(x: place.x + (step.place.x - place.x) * share, y: place.y + (step.place.y - place.y) * share)
        }
        return Self.box(place, size, in: all)
    }

    static func box(_ place: CGPoint, _ size: Double, in all: CGSize) -> CGRect {
        let short = min(all.width, all.height), side = short * size, air = short * Self.air
        return CGRect(x: air + place.x * (all.width - side - 2 * air), y: air + place.y * (all.height - side - 2 * air), width: side, height: side)
    }

    /// The other way round. `near`: this close to an edge it means the edge.
    static func place(_ box: CGRect, in all: CGSize, near: Double = 0) -> CGPoint {
        let air = min(all.width, all.height) * Self.air
        func side(_ low: Double, _ free: Double) -> Double {
            guard free > 0 else { return 0.5 }
            let value = min(max(low - air, 0), free)
            return value < near ? 0 : value > free - near ? 1 : value / free
        }
        return CGPoint(x: side(box.minX, all.width - box.width - 2 * air), y: side(box.minY, all.height - box.height - 2 * air))
    }
}

/// The pictures of the camera for the video, one after the other.
final class FaceReader: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var now: (picture: CVPixelBuffer, time: Double)?, next: (picture: CVPixelBuffer, time: Double)?
    /// Another one for every new picture.
    private(set) var number = 0

    /// Longer without a picture: the camera was gone.
    static let patience = 0.5

    /// Nil when there is nothing of the camera in this part of the film.
    init?(_ file: URL, from start: CMTime, to end: CMTime) async throws {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .video).first, try await track.load(.timeRange).end > start else { return nil }
        reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: max(.zero, start - CMTime(value: 1, timescale: 4)), end: end)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: ZoomPainter.attributes)
        output.alwaysCopiesSampleData = false
        reader.add(output)
    }

    /// Not before it is its turn: a video with many cuts has one for each part, and only
    /// so many can be open at the same time.
    private var isOpen = false
    private func open() {
        isOpen = true
        guard reader.startReading() else { return }
        next = read()
    }

    var error: Error? { reader.status == .failed ? reader.error : nil }

    private func read() -> (CVPixelBuffer, Double)? {
        while let sample = output.copyNextSampleBuffer() {
            if let picture = sample.imageBuffer { return (picture, sample.presentationTimeStamp.seconds) }
        }
        return nil
    }

    /// Of a moment of the film. Only ever a later one than before.
    func picture(at time: Double) -> CVPixelBuffer? {
        if !isOpen { open() }
        while let next, next.time <= time + 0.004 {
            now = next
            number += 1
            self.next = autoreleasepool { read() }
        }
        guard let now, time - now.time < Self.patience else { return nil }
        return now.picture
    }
}
