import AVFoundation

/// Shows the zoom, the crop and the marks in the player while the file is still
/// without them. Same plan and same painter as the file, so what people see is
/// what they get.
enum ZoomPreview {
    static func composition(for asset: AVAsset, _ plan: VideoPlan) async throws -> AVVideoComposition? {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        return tracks.first { $0.trackID != VideoTime.faceTrack }.flatMap { composition(track: $0.trackID, plan, face: tracks.contains { $0.trackID == VideoTime.faceTrack }) }
    }

    /// At once, for what changes under the pointer.
    /// `clock`: the time that the player has already, when parts of the film are cut out of
    /// what it plays, or faster. `face`: the person is a second track. `faces` gets their
    /// pictures too, for a window that shows them itself.
    static func composition(track: CMPersistentTrackID, _ plan: VideoPlan, clock: VideoTime = .film, face: Bool = false, faces: FaceFrames? = nil) -> AVVideoComposition? {
        guard ZoomPainter.shared != nil else { return nil }
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = Compositor.self
        composition.renderSize = plan.size
        composition.frameDuration = CMTime(value: 1, timescale: 60)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        composition.instructions = [Instruction(track: track, plan: plan, clock: clock, hasFace: face, faces: faces)]
        return composition
    }

    private final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
        let timeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)
        let enablePostProcessing = false
        let containsTweening = true
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID = kCMPersistentTrackID_Invalid
        let track: CMPersistentTrackID
        let plan: VideoPlan
        let clock: VideoTime
        let hasFace: Bool
        let faces: FaceFrames?

        init(track: CMPersistentTrackID, plan: VideoPlan, clock: VideoTime, hasFace: Bool, faces: FaceFrames?) {
            self.track = track
            self.plan = plan
            self.clock = clock
            self.hasFace = hasFace
            self.faces = faces
            requiredSourceTrackIDs = ([track] + (hasFace ? [VideoTime.faceTrack] : [])).map { NSNumber(value: $0) }
        }
    }

    private final class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
        let sourcePixelBufferAttributes: [String: any Sendable]? = ZoomPainter.attributes
        let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = ZoomPainter.attributes

        func renderContextChanged(_ context: AVVideoCompositionRenderContext) {}

        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            guard let instruction = request.videoCompositionInstruction as? Instruction,
                  let frame = request.sourceFrame(byTrackID: instruction.track),
                  let result = request.renderContext.newPixelBuffer() else { return request.finish(with: RecordingError.noFrames) }
            let face = instruction.hasFace ? request.sourceFrame(byTrackID: VideoTime.faceTrack) : nil
            guard ZoomPainter.shared?.draw(frame, instruction.plan, at: instruction.clock.film(request.compositionTime.seconds), face: face, into: result) == true
            else { return request.finish(with: RecordingError.noFrames) }
            instruction.faces?.put(face, at: request.compositionTime.seconds)
            request.finish(withComposedVideoFrame: result)
        }
    }
}

/// The last pictures of the person that the player asked for: a little more than what is
/// on the screen, because it works ahead.
final class FaceFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [(time: Double, picture: CVPixelBuffer?)] = []
    /// More would keep the room that the next ones need.
    private static let most = 24
    /// Another one came. On any queue.
    var onNew: (@Sendable () -> Void)?

    func put(_ picture: CVPixelBuffer?, at time: Double) {
        lock.lock()
        // It jumped back, or far ahead: nothing from before counts.
        if let last = frames.last, time < last.time || time > last.time + 1 { frames = [] }
        frames.append((time, picture))
        if frames.count > Self.most { frames.removeFirst(frames.count - Self.most) }
        lock.unlock()
        onNew?()
    }

    /// What belongs to this moment of the player. False when nothing is there yet.
    func picture(at time: Double) -> (isThere: Bool, picture: CVPixelBuffer?) {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = frames.last(where: { $0.time <= time + 0.004 }) ?? frames.first else { return (false, nil) }
        return (true, frame.picture)
    }

    func clear() {
        lock.lock()
        frames = []
        lock.unlock()
    }
}
