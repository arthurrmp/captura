import AppKit
import Vision

struct RecognizedTextBlock {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

final class OCRService {
    func recognizeText(in image: NSImage) async -> [RecognizedTextBlock] {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        // Vision performs the request synchronously on the calling thread;
        // keep that work off the main actor.
        return await Task.detached(priority: .userInitiated) {
            await Self.recognize(cgImage: cgImage)
        }.value
    }

    private static func recognize(cgImage: CGImage) async -> [RecognizedTextBlock] {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                guard let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }

                let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
                let blocks = observations.compactMap { observation -> RecognizedTextBlock? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    let box = observation.boundingBox
                    let rect = CGRect(
                        x: box.origin.x * imageSize.width,
                        y: (1 - box.origin.y - box.height) * imageSize.height,
                        width: box.width * imageSize.width,
                        height: box.height * imageSize.height
                    )
                    return RecognizedTextBlock(text: candidate.string, bounds: rect, confidence: candidate.confidence)
                }
                continuation.resume(returning: blocks)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                // The completion handler is not called when perform throws.
                continuation.resume(returning: [])
            }
        }
    }

    func recognizeAllText(in image: NSImage) async -> String {
        let blocks = await recognizeText(in: image)
        return blocks.map(\.text).joined(separator: "\n")
    }
}
