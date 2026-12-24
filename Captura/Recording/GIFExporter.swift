import AVFoundation
import CoreVideo

/// Turns a recording into a GIF that stays reasonably small.
///
/// ImageIO keeps every frame in memory and writes all of them whole. This one
/// streams to disk and stores only the pixels that changed, which for screen
/// recordings is usually a small part of the picture.
enum GIFExporter {
    static let longestSeconds: TimeInterval = 60
    private static let framesPerSecond = 12.0
    private static let longestSide: CGFloat = 900

    /// Made in a temporary place on the same disk and moved when it is ready,
    /// so quitting or canceling never leaves half a GIF beside the video.
    static func export(
        _ asset: AVAsset, named name: String, in folder: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let manager = FileManager.default
        let place = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? manager.removeItem(at: place) }
        let temporary = place.appendingPathComponent("made.gif")
        try await export(asset, to: temporary, progress: progress)
        try Task.checkCancellation()
        let result = CaptureName.unused(name, "gif", in: folder)
        try manager.moveItem(at: temporary, to: result)
        return result
    }

    private static func export(_ asset: AVAsset, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let natural = try await track.load(.naturalSize)
        let length = try await asset.load(.duration).seconds
        let factor = min(1, longestSide / max(natural.width, natural.height))
        let width = max(2, Int(natural.width * factor) / 2 * 2), height = max(2, Int(natural.height * factor) / 2 * 2)

        let work = Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw RecordingError.writer(reader.error) }

            let writer = try GIFWriter(url: destination, width: width, height: height)
            // The newest frame of each 1/12 s slot is the one that counts.
            var waiting: (pixels: [UInt8], slot: Int)?
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let buffer = sample.imageBuffer else { continue }
                let time = sample.presentationTimeStamp.seconds
                let slot = Int(time * framesPerSecond)
                if let ready = waiting, ready.slot != slot {
                    try writer.add(ready.pixels, atHundredths: hundredths(ready.slot))
                }
                waiting = (copy(buffer, width: width, height: height), slot)
                progress(min(1, time / max(length, 0.1)))
            }
            guard reader.status == .completed else { throw RecordingError.writer(reader.error) }
            guard let waiting else { throw RecordingError.noFrames }
            try writer.add(waiting.pixels, atHundredths: hundredths(waiting.slot))
            try writer.finish(atHundredths: max(hundredths(waiting.slot) + 8, Int(length * 100)))
        }
        // A detached task does not notice when its caller is cancelled.
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func hundredths(_ slot: Int) -> Int { Int((Double(slot) / framesPerSecond * 100).rounded()) }

    /// Tightly packed BGRA.
    private static func copy(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return pixels }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let rows = min(height, CVPixelBufferGetHeight(buffer)), columns = min(width, CVPixelBufferGetWidth(buffer))
        pixels.withUnsafeMutableBytes { out in
            for y in 0..<rows {
                memcpy(out.baseAddress! + y * width * 4, base + y * stride, columns * 4)
            }
        }
        return pixels
    }
}

/// Writes GIF frames as they come. A frame is held back until the next change
/// is known, because GIF stores how long a frame stays before the frame itself.
final class GIFWriter {
    private let width: Int, height: Int
    private let file: FileHandle
    /// The original pixels behind what the GIF currently shows.
    private var shown: [UInt8]
    private var held: (start: Int, body: Data, transparent: Int)?
    private static let tolerance: Int32 = 7

    init(url: URL, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        shown = [UInt8](repeating: 0, count: width * height * 4)
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        var header = Data("GIF89a".utf8)
        header.append(contentsOf: Self.short(width) + Self.short(height) + [0x70, 0, 0])
        // Loop forever.
        header.append(contentsOf: [0x21, 0xFF, 11] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0])
        try file.write(contentsOf: header)
    }

    func add(_ pixels: [UInt8], atHundredths time: Int) throws {
        let isFirst = held == nil
        guard let area = changedArea(pixels, everything: isFirst) else { return }
        try flush(until: time)
        held = (time, encode(pixels, area: area, everything: isFirst), 255)
    }

    func finish(atHundredths time: Int) throws {
        try flush(until: time)
        try file.write(contentsOf: Data([0x3B]))
        try file.close()
    }

    private func flush(until time: Int) throws {
        guard let frame = held else { return }
        let delay = min(65_535, max(2, time - frame.start))
        // Keep the picture under the next frame; index 255 is see-through.
        try file.write(contentsOf: Data([0x21, 0xF9, 4, 0x05] + Self.short(delay) + [UInt8(frame.transparent), 0]) + frame.body)
        held = nil
    }

    private struct Area { var x0: Int, y0: Int, x1: Int, y1: Int }

    @inline(__always)
    private static func differs(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
        abs(Int32(a[0]) - Int32(b[0])) > tolerance || abs(Int32(a[1]) - Int32(b[1])) > tolerance
            || abs(Int32(a[2]) - Int32(b[2])) > tolerance
    }

    private func changedArea(_ pixels: [UInt8], everything: Bool) -> Area? {
        if everything { return Area(x0: 0, y0: 0, x1: width, y1: height) }
        var area = Area(x0: width, y0: height, x1: 0, y1: 0)
        pixels.withUnsafeBufferPointer { new in
            shown.withUnsafeBufferPointer { old in
                for y in 0..<height {
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        guard Self.differs(new.baseAddress! + i, old.baseAddress! + i) else { continue }
                        area.x0 = min(area.x0, x); area.x1 = max(area.x1, x + 1)
                        area.y0 = min(area.y0, y); area.y1 = max(area.y1, y + 1)
                    }
                }
            }
        }
        return area.x1 > area.x0 ? area : nil
    }

    private func encode(_ pixels: [UInt8], area: Area, everything: Bool) -> Data {
        let columns = area.x1 - area.x0, rows = area.y1 - area.y0
        var keys = [Int32](repeating: -1, count: columns * rows)
        var sums = [SIMD4<UInt32>](repeating: .zero, count: 1 << 15)
        for y in 0..<rows {
            for x in 0..<columns {
                let i = ((area.y0 + y) * width + area.x0 + x) * 4
                let b = pixels[i], g = pixels[i + 1], r = pixels[i + 2]
                let changed = everything
                    || abs(Int32(b) - Int32(shown[i])) > Self.tolerance
                    || abs(Int32(g) - Int32(shown[i + 1])) > Self.tolerance
                    || abs(Int32(r) - Int32(shown[i + 2])) > Self.tolerance
                guard changed else { continue }
                shown[i] = b; shown[i + 1] = g; shown[i + 2] = r
                let key = Int(r >> 3) << 10 | Int(g >> 3) << 5 | Int(b >> 3)
                keys[y * columns + x] = Int32(key)
                sums[key] &+= SIMD4(UInt32(r), UInt32(g), UInt32(b), 1)
            }
        }
        let entries = sums.indices.compactMap { key -> PaletteReducer.Entry? in
            let sum = sums[key]
            guard sum.w > 0 else { return nil }
            let n = Float(sum.w)
            return .init(color: SIMD4(Float(sum.x) / n, Float(sum.y) / n, Float(sum.z) / n, 255), count: n, key: key)
        }
        // One slot is reserved for "unchanged".
        let palette = PaletteReducer.palette(for: entries, colors: 255)
        var lookup = [UInt8](repeating: 0, count: 1 << 15)
        for entry in entries { lookup[entry.key] = UInt8(PaletteReducer.nearest(entry.color, in: palette)) }
        let indexes = keys.map { $0 < 0 ? UInt8(255) : lookup[Int($0)] }

        var data = Data([0x2C] + Self.short(area.x0) + Self.short(area.y0) + Self.short(columns) + Self.short(rows) + [0x87])
        var table = [UInt8](repeating: 0, count: 768)
        for (i, color) in palette.enumerated() {
            table[i * 3] = UInt8(color.x); table[i * 3 + 1] = UInt8(color.y); table[i * 3 + 2] = UInt8(color.z)
        }
        data.append(contentsOf: table)
        data.append(Self.compress(indexes))
        return data
    }

    private static func short(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }

    /// GIF's LZW with 8-bit symbols, split into 255-byte blocks.
    static func compress(_ indexes: [UInt8]) -> Data {
        let clear = 256, end = 257
        var output = [UInt8]()
        output.reserveCapacity(indexes.count / 3)
        var bits: UInt32 = 0, bitCount = 0, size = 9, next = 258
        func emit(_ code: Int) {
            bits |= UInt32(code) << UInt32(bitCount)
            bitCount += size
            while bitCount >= 8 { output.append(UInt8(bits & 255)); bits >>= 8; bitCount -= 8 }
        }
        // Open addressing: prefix and symbol to code.
        let slots = 16_384
        var hashKeys = [Int32](repeating: -1, count: slots), hashCodes = [Int32](repeating: 0, count: slots)
        emit(clear)
        var prefix = Int(indexes.first ?? 0)
        for symbol in indexes.dropFirst() {
            let key = Int32(prefix << 8 | Int(symbol))
            var slot = (prefix &* 2_654_435 ^ Int(symbol) &* 40_503) & (slots - 1)
            while hashKeys[slot] != -1, hashKeys[slot] != key { slot = (slot + 1) & (slots - 1) }
            if hashKeys[slot] == key { prefix = Int(hashCodes[slot]); continue }
            emit(prefix)
            if next < 4096 {
                hashKeys[slot] = key
                hashCodes[slot] = Int32(next)
                if next == 1 << size { size += 1 }
                next += 1
            } else {
                emit(clear)
                for i in hashKeys.indices { hashKeys[i] = -1 }
                size = 9
                next = 258
            }
            prefix = Int(symbol)
        }
        emit(prefix)
        emit(end)
        if bitCount > 0 { output.append(UInt8(bits & 255)) }

        var data = Data([8])
        var start = 0
        while start < output.count {
            let count = min(255, output.count - start)
            data.append(UInt8(count))
            data.append(contentsOf: output[start..<start + count])
            start += count
        }
        data.append(0)
        return data
    }
}
