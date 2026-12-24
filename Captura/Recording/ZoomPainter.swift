import AVFoundation
import CoreVideo
import Metal

/// Draws a part of a video frame as a whole frame.
///
/// It works on the brightness and the color of the video as they are stored,
/// without a detour over red, green and blue: so every gray and every color
/// stays exactly what it was. The filter is a sharp one (Catmull-Rom), because
/// what people zoom in on is mostly text.
final class ZoomPainter: @unchecked Sendable {
    static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    /// For buffers this can read and draw into.
    static let attributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
    ]
    /// Nil on a Mac without a usable graphics chip, such as some virtual ones.
    static let shared = ZoomPainter()

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let textures: CVMetalTextureCache

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: nil),
              let function = library.makeFunction(name: "zoom"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { return nil }
        self.queue = queue
        self.pipeline = pipeline
        textures = cache
    }

    private struct Camera { var origin: SIMD2<Float>, scale: SIMD2<Float> }

    /// `view` is the part of `frame` to show, from 0 to 1, from the top left.
    @discardableResult
    func draw(_ frame: CVPixelBuffer, view: CGRect, into result: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPlaneCount(frame) == 2, CVPixelBufferGetPlaneCount(result) == 2,
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(pipeline)
        var held: [CVMetalTexture] = []
        for (plane, format) in [MTLPixelFormat.r8Unorm, .rg8Unorm].enumerated() {
            guard let from = texture(frame, plane, format, .shaderRead), let to = texture(result, plane, format, .shaderWrite),
                  let read = CVMetalTextureGetTexture(from), let write = CVMetalTextureGetTexture(to) else { encoder.endEncoding(); return false }
            held += [from, to]
            let size = SIMD2(Double(read.width), Double(read.height)), out = SIMD2(Double(write.width), Double(write.height))
            let scale = SIMD2(Double(view.width), Double(view.height)) * size / out
            var origin = SIMD2(Double(view.minX), Double(view.minY)) * size
            // Colors are stored for the left one of two pixels, not for the
            // middle between them: a quarter of a step in both pictures.
            if plane == 1 { origin.x += 0.25 * (1 - scale.x) }
            var camera = Camera(origin: SIMD2<Float>(origin), scale: SIMD2<Float>(scale))
            encoder.setTexture(read, index: 0)
            encoder.setTexture(write, index: 1)
            encoder.setBytes(&camera, length: MemoryLayout<Camera>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: write.width, height: write.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
        }
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        CVBufferPropagateAttachments(frame, result)
        return withExtendedLifetime(held) { commands.status == .completed }
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, textures, buffer, [kCVMetalTextureUsage: usage.rawValue] as CFDictionary, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture
        )
        return texture
    }

    /// In words, so that building Captura needs no extra download from Apple.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Camera { float2 origin; float2 scale; };

    static float weight(float x) {
        x = abs(x);
        if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
        if (x < 2) return ((-0.5 * x + 2.5) * x - 4) * x + 2;
        return 0;
    }

    kernel void zoom(texture2d<float, access::read> from [[texture(0)]],
                     texture2d<float, access::write> to [[texture(1)]],
                     constant Camera &camera [[buffer(0)]],
                     uint2 at [[thread_position_in_grid]]) {
        float2 middle = camera.origin + (float2(at) + 0.5) * camera.scale - 0.5;
        // When the result is smaller than the film, every pixel counts.
        float2 wide = max(camera.scale, 1.0);
        int2 first = int2(ceil(middle - 2 * wide)), last = int2(floor(middle + 2 * wide));
        int2 edge = int2(from.get_width(), from.get_height()) - 1;
        float4 sum = 0;
        float all = 0;
        for (int y = first.y; y <= last.y; y++) {
            float row = weight((y - middle.y) / wide.y);
            for (int x = first.x; x <= last.x; x++) {
                float share = row * weight((x - middle.x) / wide.x);
                sum += from.read(uint2(clamp(int2(x, y), int2(0), edge))) * share;
                all += share;
            }
        }
        to.write(sum / all, at);
    }
    """
}
