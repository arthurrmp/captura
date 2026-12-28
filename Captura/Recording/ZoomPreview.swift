import AVFoundation

/// Shows the zoom, the crop and the marks in the player while the file is still
/// without them. Same plan and same painter as the file, so what people see is
/// what they get.
enum ZoomPreview {
    static func composition(for asset: AVAsset, _ plan: VideoPlan) async throws -> AVVideoComposition? {
        try await asset.loadTracks(withMediaType: .video).first.flatMap { composition(track: $0.trackID, plan) }
    }

    /// At once, for what changes under the pointer.
    /// `clock`: the time that the player has already, when parts of the film are cut out of
    /// what it plays, or faster.
    static func composition(track: CMPersistentTrackID, _ plan: VideoPlan, clock: VideoTime = .film) -> AVVideoComposition? {
        guard ZoomPainter.shared != nil else { return nil }
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = Compositor.self
        composition.renderSize = plan.size
        composition.frameDuration = CMTime(value: 1, timescale: 60)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        composition.instructions = [Instruction(track: track, plan: plan, clock: clock)]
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

        init(track: CMPersistentTrackID, plan: VideoPlan, clock: VideoTime) {
            self.track = track
            self.plan = plan
            self.clock = clock
            requiredSourceTrackIDs = [NSNumber(value: track)]
        }
    }

    private final class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
        let sourcePixelBufferAttributes: [String: any Sendable]? = ZoomPainter.attributes
        let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = ZoomPainter.attributes

        func renderContextChanged(_ context: AVVideoCompositionRenderContext) {}

        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            guard let instruction = request.videoCompositionInstruction as? Instruction,
                  let frame = request.sourceFrame(byTrackID: instruction.track),
                  let result = request.renderContext.newPixelBuffer(),
                  ZoomPainter.shared?.draw(frame, instruction.plan, at: instruction.clock.film(request.compositionTime.seconds), into: result) == true
            else { return request.finish(with: RecordingError.noFrames) }
            request.finish(withComposedVideoFrame: result)
        }
    }
}
