import AppKit
import SwiftUI

/// The pictures Captura shows of itself: a lake at four times of day, and a
/// small web page to take a screenshot of. Drawn, so they add nothing to the
/// size of the app.
@MainActor
enum SamplePicture {
    enum Time: Int, CaseIterable {
        case morning, noon, evening, night

        fileprivate var sky: [Int] {
            switch self {
            case .morning: [0xF3C98B, 0x9CC2C9, 0x3E7C97]
            case .noon: [0xD9EDEA, 0x8FC3D6, 0x3F86B5]
            case .evening: [0xF9C08A, 0xE98A7B, 0x7A4F7F]
            case .night: [0x5F7FA3, 0x2C4169, 0x121B36]
            }
        }
        fileprivate var land: [Int] {
            switch self {
            case .morning: [0x5E8E8C, 0x2F6670, 0x15404F]
            case .noon: [0x7FAE9A, 0x41806F, 0x1C5550]
            case .evening: [0x9A5D78, 0x5E3F63, 0x2C2444]
            case .night: [0x33507A, 0x1E3358, 0x0C1631]
            }
        }
        /// Where the sun sits, clear of what the settings put on top.
        fileprivate var sun: CGPoint? {
            switch self {
            case .morning: CGPoint(x: 0.9, y: 0.62)
            // Setting behind the hills.
            case .evening: CGPoint(x: 0.47, y: 0.42)
            case .noon: CGPoint(x: 0.88, y: 0.52)
            case .night: nil
            }
        }
    }

    /// Whoever shows a picture keeps it. After that it goes, and the next window
    /// draws it again: all of them together take 50 MB, and are needed for a
    /// minute now and then.
    private struct Shown { weak var image: NSImage? }
    private static var shown: [String: Shown] = [:]

    private static func kept(_ name: String, _ make: () -> NSImage) -> NSImage {
        if let ready = shown[name]?.image { return ready }
        let image = make()
        shown[name] = Shown(image: image)
        return image
    }

    static func lake(_ time: Time) -> NSImage {
        kept("\(time)") { hills(NSSize(width: 640, height: 400), sky: time.sky, land: time.land, sun: time.sun, detailed: true) }
    }

    static func hills(
        _ size: NSSize, sky: [Int] = Time.morning.sky, land: [Int] = Time.morning.land,
        sun: CGPoint? = CGPoint(x: 0.66, y: 0.5), detailed: Bool = false
    ) -> NSImage {
        draw(size) { context in
            // The sky is most of the work, and the same from left to right. So a
            // strip is painted and repeated: its fine grain does so every 64 pixels,
            // which are 32 points.
            NSGradient(colors: sky.map { Design.hex($0) })!.draw(in: NSRect(x: 0, y: 0, width: min(32, size.width), height: size.height), angle: 90)
            for row in 0..<context.height {
                guard let start = context.data.map({ $0 + row * context.bytesPerRow }) else { break }
                for x in stride(from: 256, to: context.width * 4, by: 256) { memcpy(start + x, start, min(256, context.width * 4 - x)) }
            }
            func random(_ seed: Int) -> CGFloat { abs(sin(CGFloat(seed) * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1) }
            if let sun {
                Design.hex(0xFFF1D6).setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width * sun.x, y: size.height * sun.y, width: size.width * 0.09, height: size.width * 0.09)).fill()
            } else {
                for star in 0..<70 {
                    Design.hex(0xE9EEF7, 0.25 + random(star + 300) * 0.6).setFill()
                    let side = 0.8 + random(star + 200) * 1.4
                    NSBezierPath(ovalIn: NSRect(x: random(star) * size.width, y: size.height * (0.45 + random(star + 100) * 0.55), width: side, height: side)).fill()
                }
            }
            for (index, value) in land.enumerated() {
                func height(_ x: CGFloat) -> CGFloat {
                    size.height * (0.44 - CGFloat(index) * 0.13)
                        + size.height * 0.07 * sin(x * (5 + CGFloat(index) * 2) + CGFloat(index) * 2.1)
                        + size.height * 0.03 * sin(x * 13 + CGFloat(index))
                }
                let path = NSBezierPath()
                path.move(to: .zero)
                for step in 0...80 { path.line(to: NSPoint(x: CGFloat(step) / 80 * size.width, y: height(CGFloat(step) / 80))) }
                path.line(to: NSPoint(x: size.width, y: 0))
                path.close()
                Design.hex(value).setFill()
                path.fill()
                guard detailed, index > 0 else { continue }
                // Pines along the nearer ridges, uneven like a real treeline.
                for step in 0..<(index == 1 ? 46 : 30) {
                    let noise = random(step * 37 + index * 11)
                    guard noise > 0.3 else { continue }
                    let x = (CGFloat(step) + noise) / (index == 1 ? 46 : 30)
                    let tall = size.height * (index == 1 ? 0.045 : 0.085) * (0.55 + noise * 0.7), base = height(x) - 2
                    let tree = NSBezierPath()
                    tree.move(to: NSPoint(x: x * size.width - tall * 0.24, y: base))
                    tree.line(to: NSPoint(x: x * size.width, y: base + tall))
                    tree.line(to: NSPoint(x: x * size.width + tall * 0.24, y: base))
                    tree.close()
                    tree.fill()
                }
            }
        }
    }

    /// Something worth a screenshot, 800 by 500 points at Retina density.
    static var page: NSImage { kept("page", drawPage) }

    private static func drawPage() -> NSImage {
        let size = NSSize(width: 800, height: 500), photo = hills(NSSize(width: 360, height: 220))
        return draw(size) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            Design.hex(0xF4F5F6).setFill()
            NSRect(x: 0, y: 456, width: 800, height: 44).fill()
            for (index, value) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
                Design.hex(value).setFill()
                NSBezierPath(ovalIn: NSRect(x: 16 + index * 20, y: 472, width: 12, height: 12)).fill()
            }
            func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight, _ value: Int) {
                (string as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: Design.hex(value),
                ])
            }
            text("Lake cabin", 60, 384, 30, .bold, 0x1B2A30)
            text("Three nights in March, two guests", 60, 358, 14, .regular, 0x60707A)
            photo.draw(in: NSRect(x: 380, y: 200, width: 360, height: 220))
            for (index, line) in ["Check in after 3 pm", "Boat and firewood included", "20 minutes from town"].enumerated() {
                text(line, 60, CGFloat(300 - index * 30), 15, .medium, 0x32434B)
            }
            text("$640", 380, 150, 24, .semibold, 0x1B2A30)
            text("for the whole stay", 446, 154, 14, .regular, 0x60707A)
            Design.hex(0x15404F).setFill()
            NSBezierPath(roundedRect: NSRect(x: 600, y: 142, width: 140, height: 40), xRadius: 10, yRadius: 10).fill()
            text("Book it", 645, 152, 15, .semibold, 0xFFFFFF)
            text("Booking code  LK-4471-09", 72, 82, 15, .medium, 0x32434B)
        }
    }

    /// An area of the page: the photo, the price and the button.
    static var area: NSImage {
        kept("area") {
            let size = NSSize(width: 512, height: 320)
            return draw(size) { _ in
                NSColor.white.setFill()
                NSRect(origin: .zero, size: size).fill()
                page.draw(in: NSRect(x: 66, y: 16, width: 380, height: 288), from: NSRect(x: 370, y: 137, width: 380, height: 288), operation: .copy, fraction: 1)
            }
        }
    }

    static func draw(_ size: NSSize, _ body: (CGContext) -> Void) -> NSImage {
        let context = CGContext(
            data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        body(context)
        NSGraphicsContext.restoreGraphicsState()
        return NSImage(cgImage: context.makeImage()!, size: size)
    }
}

/// The lake, filling whatever space it gets.
struct Lake: View {
    let time: SamplePicture.Time

    var body: some View {
        Color.clear
            .overlay { Image(nsImage: SamplePicture.lake(time)).resizable().scaledToFill() }
            .clipped()
            .accessibilityHidden(true)
    }
}

/// The sample page as a small window.
struct SampleWindow: View {
    let width: CGFloat
    var shadow = true

    var body: some View {
        Image(nsImage: SamplePicture.page)
            .resizable()
            .interpolation(.high)
            .frame(width: width, height: width * 0.625)
            .clipShape(RoundedRectangle(cornerRadius: width * 0.03, style: .continuous))
            .shadow(color: .black.opacity(shadow ? 0.4 : 0), radius: 14, y: 8)
            .accessibilityHidden(true)
    }
}
