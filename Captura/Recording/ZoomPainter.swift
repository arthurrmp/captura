import AVFoundation
import CoreVideo
import Metal

/// Draws a frame of a film as a person wants to see it: covers and marks on
/// it, and then the part of it that is shown as a whole frame.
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

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipelines: [String: MTLComputePipelineState]

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
        var pipelines: [String: MTLComputePipelineState] = [:]
        for name in ["zoom", "tiles", "cells", "blurY", "blurC", "solidY", "solidC", "shade", "highlightY", "highlightC", "pictureY", "pictureC", "darkY", "darkC", "faceY", "faceC"] {
            guard let function = library.makeFunction(name: name), let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
            pipelines[name] = pipeline
        }
        self.device = device
        self.queue = queue
        self.pipelines = pipelines
    }

    /// Brightness, and color for two by two pixels.
    private typealias Planes = (y: MTLTexture, c: MTLTexture)

    private struct Camera { var origin: SIMD2<Float>, scale: SIMD2<Float> }

    /// `view` is the part of `frame` to show, from 0 to 1, from the top left.
    @discardableResult
    func draw(_ frame: CVPixelBuffer, view: CGRect, into result: CVPixelBuffer) -> Bool {
        draw(frame, VideoPlan(size: .zero, part: view), at: 0, into: result)
    }

    /// `frame` as `plan` shows it at `time`. `face`: what the camera filmed then.
    @discardableResult
    func draw(_ frame: CVPixelBuffer, _ plan: VideoPlan, at time: Double, face: CVPixelBuffer? = nil, into result: CVPixelBuffer) -> Bool {
        start(frame, plan, at: time, face: face, into: result)?.finish() ?? false
    }

    /// A picture that the graphics chip is working on. It keeps the buffers
    /// until then, so that nobody else gets them meanwhile.
    final class Drawing: @unchecked Sendable {
        private let commands: MTLCommandBuffer
        /// The film, the result, and the person.
        private let buffers: [CVPixelBuffer]

        fileprivate init(_ commands: MTLCommandBuffer, _ buffers: [CVPixelBuffer]) {
            self.commands = commands
            self.buffers = buffers
        }

        /// Waits for it.
        func finish() -> Bool {
            commands.waitUntilCompleted()
            CVBufferPropagateAttachments(buffers[0], buffers[1])
            return commands.status == .completed
        }
    }

    /// Does not wait, so that a film can have some pictures on their way at once.
    func start(_ frame: CVPixelBuffer, _ plan: VideoPlan, at time: Double, face: CVPixelBuffer? = nil, into result: CVPixelBuffer) -> Drawing? {
        // What Metal makes for one picture goes with it.
        autoreleasepool { commit(frame, plan, at: time, face, into: result) }
    }

    private func commit(_ frame: CVPixelBuffer, _ plan: VideoPlan, at time: Double, _ face: CVPixelBuffer?, into result: CVPixelBuffer) -> Drawing? {
        guard let film = planes(frame, .shaderRead), let end = planes(result, .shaderWrite),
              let commands = queue.makeCommandBuffer() else { return nil }
        var shown = film
        let layers = plan.layers.map { ($0, $0.share(at: time)) }.filter { $0.1 > 0 }
        if !layers.isEmpty {
            // Every place is counted in pixels of one film. On another one a cover
            // would be beside what it hides.
            guard plan.film.map({ Int($0.width) == film.y.width && Int($0.height) == film.y.height }) ?? true else { return nil }
            guard let room = room(.film, film.y.width, film.y.height), copy(film, to: room.a, nil, commands) else { return nil }
            for (layer, share) in layers { guard paint(layer, Float(share), film, room, commands, at: time) else { return nil } }
            shown = room.a
        }
        // The person and the shortcuts are not part of what the camera goes closer to.
        let person = face.flatMap { face in plan.faceBox(at: time).map { (face, $0) } }, sign = plan.sign(at: time)
        var over: Room?
        if person != nil || sign != nil {
            guard let room = room(.result, end.y.width, end.y.height) else { return nil }
            over = room
        }
        guard scale(shown, plan.view(at: time), to: over?.a ?? end, commands) else { return nil }
        if let over {
            if let (face, box) = person { guard paint(face, box, over, commands) else { return nil } }
            if let (sign, share) = sign {
                let layer = VideoPlan.Layer(ink: .picture(sign.ink), place: sign.place, time: .init(range: nil))
                guard paint(layer, Float(share), over.a, over, commands) else { return nil }
            }
            guard copy(over.a, to: end, nil, commands) else { return nil }
        }
        commands.commit()
        return Drawing(commands, [frame, result] + [face].compactMap { $0 })
    }

    /// `view` of a picture as all of another one.
    private func scale(_ shown: Planes, _ view: CGRect, to end: Planes, _ commands: MTLCommandBuffer) -> Bool {
        guard let encoder = commands.makeComputeCommandEncoder() else { return false }
        for (read, write, isColor) in [(shown.y, end.y, false), (shown.c, end.c, true)] {
            let size = SIMD2(Double(read.width), Double(read.height)), out = SIMD2(Double(write.width), Double(write.height))
            let scale = SIMD2(Double(view.width), Double(view.height)) * size / out
            var origin = SIMD2(Double(view.minX), Double(view.minY)) * size
            // Colors are stored for the left one of two pixels, not for the
            // middle between them: a quarter of a step in both pictures.
            if isColor { origin.x += 0.25 * (1 - scale.x) }
            var camera = Camera(origin: SIMD2<Float>(origin), scale: SIMD2<Float>(scale))
            run("zoom", encoder, [read, write], &camera, (write.width, write.height))
        }
        encoder.endEncoding()
        return true
    }

    // MARK: - The person

    private struct Disc {
        /// Where the painted part begins, and where the picture of the person does.
        var origin: SIMD2<Int32>, face: SIMD2<Int32>
        var side: Int32
    }

    /// Round, as in a mirror, and with a soft shadow, so that it stands out from a
    /// white page.
    private func paint(_ face: CVPixelBuffer, _ box: CGRect, _ room: Room, _ commands: MTLCommandBuffer) -> Bool {
        guard let from = planes(face, .shaderRead) else { return false }
        let wide = room.a.y.width, high = room.a.y.height, side = max(2, Int(box.width / 2) * 2), x = Int((box.minX / 2).rounded()) * 2, y = Int((box.minY / 2).rounded()) * 2
        // First in its own size, with every pixel of the camera.
        let short = Double(min(from.y.width, from.y.height)), width = short / Double(from.y.width), height = short / Double(from.y.height)
        guard let small = self.room(.face, side, side), scale(from, CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height), to: small.a, commands) else { return false }
        let air = (side / 6) / 2 * 2 + 2, left = max(0, x - air), top = max(0, y - air)
        let place = (x: left, y: top, width: (min(wide, x + side + air) - left) / 2 * 2, height: (min(high, y + side + air) - top) / 2 * 2)
        guard place.width > 0, place.height > 0, copy(room.a, to: room.b, place, commands), let encoder = commands.makeComputeCommandEncoder() else { return false }
        defer { encoder.endEncoding() }
        var disc = Disc(origin: SIMD2(Int32(left), Int32(top)), face: SIMD2(Int32(x), Int32(y)), side: Int32(side))
        run("faceY", encoder, [room.b.y, small.a.y, room.a.y], &disc, (place.width, place.height))
        run("faceC", encoder, [room.b.c, small.a.c, room.a.c], &disc, (place.width / 2, place.height / 2))
        return true
    }

    // MARK: - Covers and marks

    private struct Area {
        /// Where it begins in the film, and how large it is, in pixels.
        var origin: SIMD2<Int32>, size: SIMD2<Int32>
        /// Pixels in one tile, and tiles in one cell.
        var tile: Int32 = 1
        var share: Float
        var cells = SIMD2<Float>(1, 1)
        var color = SIMD4<Float>(0, 0, 0, 0)
    }

    private struct Light { var box: SIMD4<Float>, radius: Float, share: Float }

    private func paint(_ layer: VideoPlan.Layer, _ share: Float, _ film: Planes, _ room: Room, _ commands: MTLCommandBuffer, at time: Double = 0) -> Bool {
        let place = layer.place
        guard place.x >= 0, place.y >= 0, place.width > 0, place.height > 0, place.x + place.width <= film.y.width, place.y + place.height <= film.y.height else { return false }
        var area = Area(origin: SIMD2(Int32(place.x), Int32(place.y)), size: SIMD2(Int32(place.width), Int32(place.height)), share: share)
        // What is under it, to read from while its place is painted.
        guard copy(room.a, to: room.b, layer.place, commands), let encoder = commands.makeComputeCommandEncoder() else { return false }
        defer { encoder.endEncoding() }
        let whole = (place.width, place.height), half = (place.width / 2, place.height / 2)
        switch layer.ink {
        case .solid(let color):
            area.color = SIMD4(color, 1)
            run("solidY", encoder, [room.b.y, room.b.c, room.a.y], &area, whole)
            run("solidC", encoder, [room.b.y, room.b.c, room.a.c], &area, half)
        case .highlight(let color):
            // The page under it can change from one moment to the next.
            guard let shade = texture(.r16Float, 1, 1) else { return false }
            area.color = SIMD4(color, Float(HighlightAnnotation.dark))
            run("shade", encoder, [room.b.y, room.b.c, shade], &area, (1, 1))
            run("highlightY", encoder, [room.b.y, room.b.c, room.a.y, shade], &area, whole)
            run("highlightC", encoder, [room.b.y, room.b.c, room.a.c, shade], &area, half)
        case .dark(let lights):
            // More than anybody draws, and as much as fits.
            let now = lights.map { light in
                Light(box: SIMD4(Float(light.box.minX), Float(light.box.minY), Float(light.box.maxX), Float(light.box.maxY)), radius: Float(light.radius), share: Float(light.time.share(at: time)))
            }.filter { $0.share > 0 }.prefix(100)
            area.tile = Int32(now.count)
            area.share *= Float(SpotlightAnnotation.darkness)
            now.withContiguousStorageIfAvailable { encoder.setBytes($0.baseAddress!, length: MemoryLayout<Light>.stride * $0.count, index: 1) }
            run("darkY", encoder, [room.b.y, room.a.y], &area, whole)
            run("darkC", encoder, [room.b.c, room.a.c], &area, half)
        case .picture(let picture):
            run("pictureY", encoder, [room.b.y, room.a.y, picture], &area, whole)
            run("pictureC", encoder, [room.b.c, room.a.c, picture], &area, half)
        case .blur(let block):
            // Always from the film itself: a blur of a blur would bring back
            // some of what a stronger cover under it hides.
            let tile = max(1, Int(block / 8)), tiles = ((place.width + tile - 1) / tile, (place.height + tile - 1) / tile)
            let cells = (max(1, Int((Double(place.width) / block).rounded())), max(1, Int((Double(place.height) / block).rounded())))
            guard let small = texture(.rgba16Float, tiles.0, tiles.1), let grid = texture(.rgba16Float, cells.0, cells.1) else { return false }
            area.tile = Int32(tile)
            area.cells = SIMD2(Float(place.width) / Float(cells.0), Float(place.height) / Float(cells.1))
            run("tiles", encoder, [film.y, film.c, small], &area, tiles)
            run("cells", encoder, [small, grid], &area, cells)
            run("blurY", encoder, [room.b.y, grid, room.a.y], &area, whole)
            run("blurC", encoder, [room.b.c, grid, room.a.c], &area, half)
        }
        return true
    }

    private func run<Values>(_ name: String, _ encoder: MTLComputeCommandEncoder, _ textures: [MTLTexture], _ values: inout Values, _ size: (Int, Int)) {
        let pipeline = pipelines[name]!, wide = pipeline.threadExecutionWidth
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
        encoder.setBytes(&values, length: MemoryLayout<Values>.stride, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: size.0, height: size.1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: wide, height: max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / wide)), depth: 1)
        )
    }

    private func copy(_ from: Planes, to: Planes, _ place: (x: Int, y: Int, width: Int, height: Int)?, _ commands: MTLCommandBuffer) -> Bool {
        guard let encoder = commands.makeBlitCommandEncoder() else { return false }
        let place = place ?? (0, 0, from.y.width, from.y.height)
        for (a, b, part) in [(from.y, to.y, 1), (from.c, to.c, 2)] {
            let origin = MTLOrigin(x: place.x / part, y: place.y / part, z: 0)
            encoder.copy(
                from: a, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: MTLSize(width: place.width / part, height: place.height / part, depth: 1),
                to: b, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin
            )
        }
        encoder.endEncoding()
        return true
    }

    // MARK: - Room to work in

    /// Two frames in the size of the film. One is enough for everybody: the
    /// graphics chip takes the pictures one after the other, and each begins with
    /// the whole film.
    private struct Room { let a: Planes, b: Planes }
    /// What it is for: one picture can need all of them.
    private enum Use { case film, result, face }
    /// The last two sizes: two different films can be open.
    private var rooms: [Use: [Room]] = [:]
    private let lock = NSLock()

    private func room(_ use: Use, _ width: Int, _ height: Int) -> Room? {
        lock.lock()
        defer { lock.unlock() }
        if let ready = rooms[use]?.first(where: { $0.a.y.width == width && $0.a.y.height == height }) { return ready }
        func planes() -> Planes? {
            guard let y = texture(.r8Unorm, width, height), let c = texture(.rg8Unorm, (width + 1) / 2, (height + 1) / 2) else { return nil }
            return (y, c)
        }
        guard let a = planes(), let b = planes() else { return nil }
        let room = Room(a: a, b: b)
        rooms[use] = (rooms[use] ?? []).suffix(1) + [room]
        return room
    }

    /// Nobody plays or saves a video any more.
    func rest() {
        lock.lock()
        rooms = [:]
        lock.unlock()
    }

    private func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        let shape = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        shape.usage = [.shaderRead, .shaderWrite]
        shape.storageMode = .private
        return device.makeTexture(descriptor: shape)
    }

    /// A mark, as a picture that can be laid over the film.
    func texture(_ picture: CGImage) -> MTLTexture? {
        let shape = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: picture.width, height: picture.height, mipmapped: false)
        shape.usage = .shaderRead
        shape.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let data = picture.dataProvider?.data, let bytes = CFDataGetBytePtr(data), let texture = device.makeTexture(descriptor: shape) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, picture.width, picture.height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: picture.bytesPerRow)
        return texture
    }

    private func planes(_ buffer: CVPixelBuffer, _ usage: MTLTextureUsage) -> Planes? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2, let y = texture(buffer, 0, .r8Unorm, usage), let c = texture(buffer, 1, .rg8Unorm, usage) else { return nil }
        return (y, c)
    }

    /// Not from Core Video's own store: it keeps every picture for a second and
    /// the last ones for ever, and nobody else can use their room meanwhile.
    private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        let shape = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: CVPixelBufferGetWidthOfPlane(buffer, plane), height: CVPixelBufferGetHeightOfPlane(buffer, plane), mipmapped: false
        )
        shape.usage = usage
        shape.storageMode = device.hasUnifiedMemory ? .shared : .managed
        return device.makeTexture(descriptor: shape, iosurface: surface, plane: plane)
    }

    // MARK: - On the graphics chip

    /// In words, so that building Captura needs no extra download from Apple.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    typedef texture2d<float, access::read> Read;
    typedef texture2d<float, access::write> Write;

    struct Camera { float2 origin; float2 scale; };

    static float weight(float x) {
        x = abs(x);
        if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
        if (x < 2) return ((-0.5 * x + 2.5) * x - 4) * x + 2;
        return 0;
    }

    kernel void zoom(Read from [[texture(0)]], Write to [[texture(1)]],
                     constant Camera &camera [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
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

    struct Area { int2 origin; int2 size; int tile; float share; float2 cells; float4 color; };

    // Video keeps black at 16 and white at 235, with the weights of Rec. 709.
    constant float3 bright = float3(0.2126, 0.7152, 0.0722);

    static float toY(float3 rgb) { return dot(rgb, bright) * 219.0 / 255.0; }
    static float2 toC(float3 rgb) {
        float y = dot(rgb, bright);
        return float2((rgb.b - y) / 1.8556, (rgb.r - y) / 1.5748) * 224.0 / 255.0;
    }
    static float3 toRGB(float y, float2 c) {
        y = (y * 255.0 - 16.0) / 219.0;
        c = (c * 255.0 - 128.0) / 224.0;
        float r = y + 1.5748 * c.y, b = y + 1.8556 * c.x;
        return saturate(float3(r, (y - bright.r * r - bright.b * b) / bright.g, b));
    }

    // Averages of small tiles, and of them the averages of the cells.
    kernel void tiles(Read filmY [[texture(0)]], Read filmC [[texture(1)]], Write to [[texture(2)]],
                      constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        int2 low = int2(at) * area.tile, high = min(low + area.tile, area.size);
        float3 sum = 0;
        for (int y = low.y; y < high.y; y++)
            for (int x = low.x; x < high.x; x++) {
                uint2 place = uint2(area.origin + int2(x, y));
                sum += float3(filmY.read(place).r, filmC.read(place / 2).rg);
            }
        to.write(float4(sum / float((high.x - low.x) * (high.y - low.y)), 1), at);
    }

    kernel void cells(Read from [[texture(0)]], Write to [[texture(1)]],
                      constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        float2 low = float2(at) * area.cells / float(area.tile), high = float2(at + 1) * area.cells / float(area.tile);
        int2 last = min(int2(ceil(high)), int2(from.get_width(), from.get_height()));
        float3 sum = 0;
        float all = 0;
        for (int y = int(low.y); y < last.y; y++)
            for (int x = int(low.x); x < last.x; x++) {
                float2 part = min(high, float2(x, y) + 1) - max(low, float2(x, y));
                float share = max(part.x, 0.0) * max(part.y, 0.0);
                sum += from.read(uint2(x, y)).rgb * share;
                all += share;
            }
        to.write(float4(sum / max(all, 1e-6), 1), at);
    }

    // Very soft between the cells, and nothing but the cells.
    static float3 smooth(Read cells, float2 at) {
        float2 place = at - 0.5, base = floor(place), t = place - base;
        int2 edge = int2(cells.get_width(), cells.get_height()) - 1;
        float2 w[4] = { (1 - t) * (1 - t) * (1 - t) / 6, (3 * t * t * t - 6 * t * t + 4) / 6, (-3 * t * t * t + 3 * t * t + 3 * t + 1) / 6, t * t * t / 6 };
        float3 sum = 0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++)
                sum += cells.read(uint2(clamp(int2(base) + int2(x, y) - 1, int2(0), edge))).rgb * w[x].x * w[y].y;
        return sum;
    }

    kernel void blurY(Read under [[texture(0)]], Read cells [[texture(1)]], Write to [[texture(2)]],
                      constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) + at;
        float y = smooth(cells, (float2(at) + 0.5) / area.cells).r;
        to.write(float4(mix(under.read(place).r, y, area.share)), place);
    }

    kernel void blurC(Read under [[texture(0)]], Read cells [[texture(1)]], Write to [[texture(2)]],
                      constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) / 2 + at;
        float2 c = smooth(cells, (float2(at) * 2 + 1) / area.cells).gb;
        to.write(float4(mix(under.read(place).rg, c, area.share), 0, 0), place);
    }

    kernel void solidY(Read underY [[texture(0)]], Read underC [[texture(1)]], Write to [[texture(2)]],
                       constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) + at;
        to.write(float4(mix(underY.read(place).r, toY(area.color.rgb) + 16.0 / 255.0, area.share)), place);
    }

    kernel void solidC(Read underY [[texture(0)]], Read underC [[texture(1)]], Write to [[texture(2)]],
                       constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) / 2 + at;
        to.write(float4(mix(underC.read(place).rg, toC(area.color.rgb) + 128.0 / 255.0, area.share), 0, 0), place);
    }

    // How much of the page under a marker is dark, from some points of it. In between
    // it is a little of both, so nothing jumps when a page goes by.
    kernel void shade(Read underY [[texture(0)]], Read underC [[texture(1)]], Write to [[texture(2)]],
                      constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        float all = 0;
        for (int y = 0; y < 40; y++)
            for (int x = 0; x < 40; x++) {
                uint2 place = uint2(area.origin + int2((float2(x, y) + 0.5) / 40 * float2(area.size)));
                float3 rgb = toRGB(underY.read(place).r, underC.read(place / 2).rg);
                all += pow(dot(pow(rgb, 2.2), bright), 1 / 2.2) < area.color.a ? 1 : 0;
            }
        to.write(float4(smoothstep(0.5, 0.65, all / 1600)), at);
    }

    // Like a real marker it takes light away, so black letters stay black. On a dark
    // page it gives light, and white letters stay white.
    static float3 marked(float3 rgb, constant Area &area, float dark) {
        float share = 0.4 * area.share;
        return mix(rgb * (1 - share * (1 - area.color.rgb)), rgb + share * area.color.rgb * (1 - rgb), dark);
    }

    kernel void highlightY(Read underY [[texture(0)]], Read underC [[texture(1)]], Write to [[texture(2)]], Read shade [[texture(3)]],
                           constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) + at;
        float3 rgb = toRGB(underY.read(place).r, underC.read(place / 2).rg);
        to.write(float4(toY(marked(rgb, area, shade.read(uint2(0)).r)) + 16.0 / 255.0), place);
    }

    kernel void highlightC(Read underY [[texture(0)]], Read underC [[texture(1)]], Write to [[texture(2)]], Read shade [[texture(3)]],
                           constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) / 2 + at, first = place * 2;
        float y = (underY.read(first).r + underY.read(first + uint2(1, 0)).r + underY.read(first + uint2(0, 1)).r + underY.read(first + 1).r) / 4;
        to.write(float4(toC(marked(toRGB(y, underC.read(place).rg), area, shade.read(uint2(0)).r)) + 128.0 / 255.0, 0, 0), place);
    }

    struct Light { float4 box; float radius; float share; };

    // The darkness is as deep as the brightest light is there. Every light takes away as
    // much of it as there is of itself.
    static float dark(float2 at, constant Area &area, constant Light *lights) {
        float all = 0, lit = 0;
        for (int i = 0; i < area.tile; i++) {
            float4 box = lights[i].box;
            float2 half_ = (box.zw - box.xy) / 2;
            float radius = min(lights[i].radius, min(half_.x, half_.y));
            float2 way = abs(at - (box.xy + box.zw) / 2) - half_ + radius;
            float away = length(max(way, 0.0)) + min(max(way.x, way.y), 0.0) - radius;
            all = max(all, lights[i].share);
            lit = max(lit, lights[i].share * saturate(0.5 - away));
        }
        return all > 0 ? area.share * (all - lit) / all : 0;
    }

    kernel void darkY(Read under [[texture(0)]], Write to [[texture(1)]],
                      constant Area &area [[buffer(0)]], constant Light *lights [[buffer(1)]], uint2 at [[thread_position_in_grid]]) {
        to.write(float4(mix(under.read(at).r, 16.0 / 255.0, dark(float2(at) + 0.5, area, lights))), at);
    }

    kernel void darkC(Read under [[texture(0)]], Write to [[texture(1)]],
                      constant Area &area [[buffer(0)]], constant Light *lights [[buffer(1)]], uint2 at [[thread_position_in_grid]]) {
        to.write(float4(mix(under.read(at).rg, float2(128.0 / 255.0), dark(float2(at) * 2 + float2(0.5, 1), area, lights)), 0, 0), at);
    }

    kernel void pictureY(Read under [[texture(0)]], Write to [[texture(1)]], Read picture [[texture(2)]],
                         constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) + at;
        float4 ink = picture.read(at) * area.share;
        to.write(float4(under.read(place).r * (1 - ink.a) + toY(ink.rgb) + ink.a * 16.0 / 255.0), place);
    }

    kernel void pictureC(Read under [[texture(0)]], Write to [[texture(1)]], Read picture [[texture(2)]],
                         constant Area &area [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(area.origin) / 2 + at;
        // A color belongs to the left one of two pixels, between two rows.
        int width = int(picture.get_width()) - 1;
        float4 ink = 0;
        for (int x = -1; x <= 1; x++) {
            int column = clamp(int(at.x) * 2 + x, 0, width);
            ink += (picture.read(uint2(column, at.y * 2)) + picture.read(uint2(column, at.y * 2 + 1))) * (x == 0 ? 0.25 : 0.125);
        }
        ink *= area.share;
        to.write(float4(under.read(place).rg * (1 - ink.a) + toC(ink.rgb) + ink.a * 128.0 / 255.0, 0, 0), place);
    }

    struct Disc { int2 origin; int2 face; int side; };

    // How dark the shadow is at this distance outside of the edge.
    static float shade(float away, float side) {
        float far = max(away, 0.0) / (side * 0.065);
        return 0.34 * exp(-far * far);
    }

    kernel void faceY(Read under [[texture(0)]], Read face [[texture(1)]], Write to [[texture(2)]],
                      constant Disc &disc [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(disc.origin) + at;
        int2 spot = int2(place) - disc.face;
        float side = disc.side;
        float2 way = float2(spot) + 0.5 - side / 2;
        float dark = shade(length(way - float2(0, side * 0.015)) - side / 2, side);
        float y = mix(under.read(place).r, 16.0 / 255.0, dark);
        float share = saturate(side / 2 - length(way) + 0.5);
        if (share > 0) {
            int2 pixel = clamp(int2(disc.side - 1 - spot.x, spot.y), int2(0), int2(disc.side - 1));
            y = mix(y, face.read(uint2(pixel)).r, share);
        }
        to.write(float4(y), place);
    }

    kernel void faceC(Read under [[texture(0)]], Read face [[texture(1)]], Write to [[texture(2)]],
                      constant Disc &disc [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 place = uint2(disc.origin) / 2 + at;
        int2 spot = int2(place) - disc.face / 2;
        float side = disc.side;
        float2 way = float2(spot) * 2 + float2(0.5, 1) - side / 2;
        float dark = shade(length(way - float2(0, side * 0.015)) - side / 2, side);
        float2 c = mix(under.read(place).rg, float2(128.0 / 255.0), dark);
        float share = saturate((side / 2 - length(way)) / 2 + 0.5);
        if (share > 0) {
            int last = disc.side / 2 - 1;
            int2 pixel = clamp(int2(last - spot.x, spot.y), int2(0), int2(last));
            c = mix(c, face.read(uint2(pixel)).rg, share);
        }
        to.write(float4(c, 0, 0), place);
    }
    """
}
