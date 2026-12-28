import AppKit

/// The mouse pointer at one moment: how it looked, and where it was.
///
/// Drawn by Captura, because macOS could only add the one of the moment when a picture
/// is made: by then it is the cross for choosing.
struct ScreenPointer: @unchecked Sendable {
    let image: CGImage
    /// In points.
    let size: CGSize
    /// Its tip, from the top left of `image`.
    let tip: CGPoint
    /// Where the tip was, from the bottom left of the first screen.
    let place: CGPoint

    /// Where all of it is on the screen.
    var frame: CGRect { CGRect(x: place.x - tip.x, y: place.y + tip.y - size.height, width: size.width, height: size.height) }

    @MainActor
    static func now(at place: CGPoint = NSEvent.mouseLocation) -> ScreenPointer? {
        // macOS says it will stop telling one day. Then it is the arrow.
        var cursor = NSCursor.currentSystem ?? .arrow
        // Our own cross, right after somebody chose an area.
        if [NSCursor.capture, .textCapture].contains(where: { $0.image.size == cursor.image.size && $0.hotSpot == cursor.hotSpot }) { cursor = .arrow }
        let larger = max(1, min(4, UserDefaults(suiteName: "com.apple.universalaccess")?.double(forKey: "mouseDriverCursorSize") ?? 1))
        let scale = NSScreen.screens.first { NSMouseInRect(place, $0.frame, false) }?.backingScaleFactor ?? 2
        guard let image = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: [.ctm: AffineTransform(scale: scale * larger) as NSAffineTransform]) else { return nil }
        let size = cursor.image.size, tip = cursor.hotSpot
        return ScreenPointer(
            image: image, size: CGSize(width: size.width * larger, height: size.height * larger), tip: CGPoint(x: tip.x * larger, y: tip.y * larger), place: place
        )
    }

    /// `picture` with the pointer on it. `area` is the place of the picture on the screen,
    /// from the bottom left. Nil when the pointer is somewhere else.
    func drawn(on picture: CGImage, of area: CGRect) -> CGImage? {
        guard area.width > 0, frame.intersects(area) else { return nil }
        let scale = CGFloat(picture.width) / area.width, isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo)
        guard let context = CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: (isOpaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        ) else { return nil }
        context.setBlendMode(.copy)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        context.setBlendMode(.normal)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (frame.minX - area.minX) * scale, y: (frame.minY - area.minY) * scale, width: size.width * scale, height: size.height * scale))
        return context.makeImage()
    }
}
