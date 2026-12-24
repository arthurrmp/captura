import AVFoundation

/// Shows the zoom in the player while the file is still without it. Same
/// camera and same painter as the file, so what people see is what they get.
enum ZoomPreview {
    static func composition(for asset: AVAsset, camera: ZoomCamera, size: CGSize) async throws -> AVVideoComposition? {
        guard ZoomPainter.shared != nil, let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = Compositor.self
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1, timescale: 60)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        composition.instructions = [Instruction(track: track.trackID, camera: camera)]
        return composition
    }

    private final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
        let timeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)
        let enablePostProcessing = false
        let containsTweening = true
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID = kCMPersistentTrackID_Invalid
        let track: CMPersistentTrackID
        let camera: ZoomCamera

        init(track: CMPersistentTrackID, camera: ZoomCamera) {
            self.track = track
            self.camera = camera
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
                  ZoomPainter.shared?.draw(frame, view: instruction.camera.view(at: request.compositionTime.seconds), into: result) == true
            else { return request.finish(with: RecordingError.noFrames) }
            request.finish(withComposedVideoFrame: result)
        }
    }
}
