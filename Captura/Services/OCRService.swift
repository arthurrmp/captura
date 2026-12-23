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
            Self.recognize(cgImage: cgImage)
        }.value
    }

    private static func recognize(cgImage: CGImage) -> [RecognizedTextBlock] {
        // Vision refuses images this small (a stray click-size selection).
        guard cgImage.width > 2, cgImage.height > 2 else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        // Results are read after `perform` instead of in a completion handler:
        // on failure Vision both calls that handler and throws, and resuming a
        // continuation twice crashed the app.
        do {
            try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        } catch {
            return []
        }
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let rect = CGRect(
                x: box.origin.x * size.width,
                y: (1 - box.origin.y - box.height) * size.height,
                width: box.width * size.width,
                height: box.height * size.height
            )
            return RecognizedTextBlock(text: candidate.string, bounds: rect, confidence: candidate.confidence)
        }
    }

    func recognizeAllText(in image: NSImage) async -> String {
        let blocks = await recognizeText(in: image)
        return blocks.map(\.text).joined(separator: "\n")
    }
}
