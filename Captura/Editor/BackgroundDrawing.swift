import AppKit

/// How a picture sits on its background. The canvas, the exported file and the
/// small preview all use these pieces.
///
/// A picture without see-through places becomes a card with round corners. One
/// that has them (a window, a removed background) keeps its own shape: nothing
/// is put behind it, and the shadow follows its outline.
extension CaptureBackground {
    /// The round corners of the card.
    static func cardPath(_ card: CGRect) -> CGPath {
        let radius = min(14, card.width / 4, card.height / 4)
        return CGPath(roundedRect: card, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static let shadowRoom: CGFloat = 60

    /// The soft shadow of a card, or of the outline of `shape`, with room for
    /// it on each side. It has no detail, so it is made small.
    ///
    /// It is a picture and not `setShadow`: that one is as large in pixels at
    /// every zoom, so the canvas would not look like the file.
    static func shadow(of shape: CGImage?, size: CGSize) -> CGImage? {
        let scale = min(0.5, 1500 / max(size.width, size.height, 1))
        let full = CGRect(origin: .zero, size: size).insetBy(dx: -shadowRoom, dy: -shadowRoom)
        let width = Int((full.width * scale).rounded(.up)), height = Int((full.height * scale).rounded(.up))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // The shape itself is drawn beside the picture: only its shadow lands inside.
        context.setShadow(
            offset: CGSize(width: CGFloat(width), height: -10 * scale), blur: 32 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.4)
        )
        context.translateBy(x: -CGFloat(width), y: 0)
        context.scaleBy(x: CGFloat(width) / full.width, y: CGFloat(height) / full.height)
        let card = CGRect(origin: CGPoint(x: shadowRoom, y: shadowRoom), size: size)
        if let shape {
            context.draw(shape, in: card)
        } else {
            context.addPath(cardPath(card))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillPath()
        }
        return context.makeImage()
    }

    /// Paints the background into `frame`, with the shadow of what stands on it.
    func fill(_ frame: CGRect, shadow: CGImage?, of card: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: frame)
        switch self {
        case .none: break
        case .solid(_, let color):
            ctx.setFillColor(color.cgColor)
            ctx.fill(frame)
        case .gradient(_, let colors, let angle):
            guard let gradient = CGGradient(colorsSpace: ImageEncoder.sRGB, colors: colors.map(\.cgColor) as CFArray, locations: nil) else { break }
            let radians = angle * .pi / 180
            let dx = cos(radians), dy = sin(radians)
            let half = hypot(frame.width, frame.height) / 2
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: frame.midX - dx * half, y: frame.midY - dy * half),
                end: CGPoint(x: frame.midX + dx * half, y: frame.midY + dy * half),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        if let shadow {
            ctx.interpolationQuality = .high
            ctx.draw(shadow, in: card.insetBy(dx: -Self.shadowRoom, dy: -Self.shadowRoom))
        }
        ctx.restoreGState()
    }

    /// `image` on this background, for the small preview.
    func render(around image: NSImage, padding: CGFloat) -> NSImage {
        guard self != .none, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let scale = image.size.width > 0 ? CGFloat(cgImage.width) / image.size.width : 1
        let padding = (padding * scale).rounded() / scale
        let card = CGRect(origin: CGPoint(x: padding, y: padding), size: image.size)
        let frame = CGRect(x: 0, y: 0, width: image.size.width + padding * 2, height: image.size.height + padding * 2)
        guard let ctx = CGContext(
            data: nil, width: Int((frame.width * scale).rounded()), height: Int((frame.height * scale).rounded()),
            bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctx.scaleBy(x: scale, y: scale)
        let isCard = !ImageEncoder.hasTransparency(cgImage)
        fill(frame, shadow: Self.shadow(of: isCard ? nil : cgImage, size: image.size), of: card, in: ctx)
        if isCard {
            ctx.addPath(Self.cardPath(card))
            ctx.clip()
        }
        ctx.draw(cgImage, in: card)
        return ctx.makeImage().map { NSImage(cgImage: $0, size: frame.size) } ?? image
    }

    /// Takes the old shadow away from the picture of a window that was cut out
    /// of its margin: beside the round corners some of it is left, and on a
    /// background that shows as dark slivers. It starts at the edges and goes
    /// on through what is only black and see-through; the soft pixels on the
    /// outline keep only the part that belongs to the window.
    static func withoutShadow(_ window: CGImage) -> CGImage {
        let width = window.width, height = window.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return window }
        context.draw(window, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return window }

        var seen = [Bool](repeating: false, count: width * height)
        var shadow: [Int] = [], outline: [(pixel: Int, shadow: Double, depth: Int)] = []
        func look(_ x: Int, _ y: Int, beside dark: Double?, depth: Int) {
            guard x >= 0, y >= 0, x < width, y < height else { return }
            let pixel = y * width + x, i = pixel * 4, alpha = bytes[i + 3]
            guard !seen[pixel], alpha < 252 else { return }
            if depth == 0, max(bytes[i], bytes[i + 1], bytes[i + 2]) <= 3, alpha < 160 {
                seen[pixel] = true
                shadow.append(pixel)
            } else if let dark, depth < (x == 0 || y == 0 || x == width - 1 || y == height - 1 ? 24 : 3) {
                // Where a round corner runs into a straight edge, its soft
                // pixels go on for a while.
                seen[pixel] = true
                outline.append((pixel, dark, depth + 1))
            }
        }
        func around(_ pixel: Int, beside dark: Double, depth: Int) {
            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] { look(pixel % width + dx, pixel / width + dy, beside: dark, depth: depth) }
        }
        for x in 0..<width { look(x, 0, beside: nil, depth: 0); look(x, height - 1, beside: nil, depth: 0) }
        for y in 0..<height { look(0, y, beside: nil, depth: 0); look(width - 1, y, beside: nil, depth: 0) }
        var next = 0
        while next < shadow.count {
            around(shadow[next], beside: Double(bytes[shadow[next] * 4 + 3]) / 255, depth: 0)
            next += 1
        }
        // A window that is black and see-through itself is not a shadow.
        guard !shadow.isEmpty, shadow.count < width * height / 10 else { return window }
        next = 0
        while next < outline.count {
            around(outline[next].pixel, beside: outline[next].shadow, depth: outline[next].depth)
            next += 1
        }
        for (pixel, dark, _) in outline {
            let i = pixel * 4, alpha = max(0, (Double(bytes[i + 3]) / 255 - dark) / (1 - dark))
            bytes[i + 3] = UInt8((alpha * 255).rounded())
            for part in i..<i + 3 { bytes[part] = min(bytes[part], bytes[i + 3]) }
        }
        for pixel in shadow { for part in 0..<4 { bytes[pixel * 4 + part] = 0 } }
        return context.makeImage() ?? window
    }
}
