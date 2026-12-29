import AppKit
import QuartzCore

/// What the selection shows, in small pieces.
///
/// One drawing as large as the screen takes 64 MB, and three of them to move
/// smoothly. Here nothing is stored but a few lines and corners. The rest is
/// plain color, which macOS lays over the screen by itself, and a move only
/// touches the pixels that change.
@MainActor
final class SelectionLayers {
    let root = CALayer()

    /// What is left of the dark in the light, while that comes and goes.
    private let shade = CALayer()
    /// Around the clear part, or one over everything.
    private let dims = (0..<4).map { _ in CALayer() }
    private let window = CALayer()
    private let guides = (0..<8).map { _ in CALayer() }
    private let outline = CALayer()
    private let frame = CALayer()
    private let dashes = (0..<4).map { _ in CALayer() }
    /// Two for each line: most places are between two pixels.
    private let cross = (0..<4).map { _ in CALayer() }
    private let label = CALayer()
    /// Our own cross. macOS moves its pointer before anybody can draw something beside it,
    /// so the lines would always come a little later.
    private let reticle = CALayer()
    private let light = CALayer()
    private let ring = CALayer()
    /// Back to front.
    private lazy var pieces = [shade] + dims + [window] + guides + [outline, frame] + dashes + cross + [label, reticle, light, ring]

    static let dark: CGFloat = 0.3
    static let windowRadius: CGFloat = 16

    /// The screen this is for. In its own colors, or macOS converts every
    /// picture again, and that takes longer than drawing it.
    struct Screen: Equatable {
        var bounds = CGRect.zero
        var scale: CGFloat = 2
        var colors = ImageEncoder.sRGB

        /// A small picture, exactly as sharp as this screen.
        func picture(_ size: CGSize, _ draw: () -> Void) -> CGImage? {
            guard let context = CGContext(
                data: nil, width: max(1, Int((size.width * scale).rounded())), height: max(1, Int((size.height * scale).rounded())), bitsPerComponent: 8, bytesPerRow: 0,
                space: colors, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            context.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            draw()
            NSGraphicsContext.restoreGraphicsState()
            return context.makeImage()
        }
    }
    private var screen = Screen()
    private var bounds: CGRect { screen.bounds }
    private var scale: CGFloat { screen.scale }
    private var pixel: CGFloat { 1 / scale }

    init() {
        root.masksToBounds = true
        // Under the message and the magnifier, which are views.
        root.zPosition = -1
        for layer in pieces {
            layer.isHidden = true
            root.addSublayer(layer)
        }
        for layer in dims + [shade] { layer.backgroundColor = .black }
        for layer in cross { layer.backgroundColor = .white }
        for layer in guides + dashes { layer.magnificationFilter = .nearest }
        outline.borderColor = .white
        outline.borderWidth = 1
        light.backgroundColor = .white
        ring.borderColor = .white
        ring.borderWidth = 1.5
    }

    // MARK: - While choosing

    /// Everything that is not said in `change` is gone.
    func update(_ screen: Screen, _ change: (SelectionLayers) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if self.screen != screen {
            self.screen = screen
            guideImages = nil
            frameKey = nil
            dashSize = nil
            labelKey = nil
            window.contents = nil
            reticleImage = nil
        }
        root.frame = bounds
        shown.removeAll(keepingCapacity: true)
        change(self)
        for layer in pieces { layer.isHidden = !shown.contains(ObjectIdentifier(layer)) }
        CATransaction.commit()
    }

    private var shown: Set<ObjectIdentifier> = []

    private func show(_ layer: CALayer, _ frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        layer.frame = frame
        shown.insert(ObjectIdentifier(layer))
    }

    /// Dark everywhere but in `clear`.
    func dim(_ alpha: CGFloat, around clear: CGRect? = nil) {
        for layer in dims { layer.opacity = Float(alpha) }
        guard let clear = clear?.intersection(bounds), !clear.isEmpty else { return show(dims[0], bounds) }
        let hole = whole(clear)
        show(dims[0], CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: hole.minY - bounds.minY))
        show(dims[1], CGRect(x: bounds.minX, y: hole.maxY, width: bounds.width, height: bounds.maxY - hole.maxY))
        show(dims[2], CGRect(x: bounds.minX, y: hole.minY, width: hole.minX - bounds.minX, height: hole.height))
        show(dims[3], CGRect(x: hole.maxX, y: hole.minY, width: bounds.maxX - hole.maxX, height: hole.height))
    }

    /// Dark everywhere but in a window with round corners. `inside`: how dark it still is
    /// there, on its way.
    func dim(aroundWindow rect: CGRect, inside: CGFloat = 0, outside: CGFloat = dark) {
        if inside > 0 {
            shade.opacity = Float(inside)
            show(shade, bounds)
        }
        // Together with the shade it is as dark as wanted.
        let rest = 1 - (1 - outside) / (1 - inside)
        guard rest > 0.001 else { return }
        let rect = whole(rect), radius = Self.windowRadius
        dim(rest, around: rect)
        window.opacity = Float(rest / Self.dark)
        if window.contents == nil {
            // The corners, and one pixel between them that gets as large as it has to.
            let size = CGSize(width: radius * 2 + pixel, height: radius * 2 + pixel)
            window.contents = screen.picture(size) {
                NSColor.black.withAlphaComponent(Self.dark).setFill()
                NSRect(origin: .zero, size: size).fill()
                // Not fully clear: a click must still land on this overlay.
                NSGraphicsContext.current?.compositingOperation = .copy
                NSColor.black.withAlphaComponent(0.01).setFill()
                NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: radius, yRadius: radius).fill()
            }
            stretch(window, size)
        }
        show(window, rect)
    }

    /// The cross that people aim with, as sharp as the one of macOS.
    func reticle(_ cursor: NSCursor, at point: CGPoint) {
        if reticleImage != cursor.image {
            reticleImage = cursor.image
            // Some people have a larger pointer.
            larger = CGFloat(max(1, min(4, UserDefaults(suiteName: "com.apple.universalaccess")?.double(forKey: "mouseDriverCursorSize") ?? 1)))
        }
        let size = CGSize(width: cursor.image.size.width * larger, height: cursor.image.size.height * larger)
        if reticle.bounds.size != size || reticle.contents == nil {
            reticle.contents = screen.picture(size) { cursor.image.draw(in: NSRect(origin: .zero, size: size)) }
            reticle.contentsScale = scale
        }
        // The hot spot is counted from the top.
        let corner = CGPoint(x: point.x - cursor.hotSpot.x * larger, y: point.y - size.height + cursor.hotSpot.y * larger)
        show(reticle, CGRect(x: (corner.x * scale).rounded() / scale, y: (corner.y * scale).rounded() / scale, width: size.width, height: size.height))
    }
    private var reticleImage: NSImage? { didSet { reticle.contents = nil } }
    private var larger: CGFloat = 1

    func crosshair(at point: CGPoint) {
        // Half a point wide. Where that ends inside a pixel, the pixel gets
        // its part of the white.
        for (index, value) in [point.x, point.y].enumerated() {
            let from = (value - 0.25) * scale, to = (value + 0.25) * scale, first = from.rounded(.down)
            for side in 0..<2 {
                let start = first + CGFloat(side), part = min(to, start + 1) - max(from, start)
                guard part > 0.001 else { continue }
                let line = cross[index * 2 + side]
                line.opacity = Float(0.5 * part)
                show(line, index == 0
                    ? CGRect(x: start / scale, y: bounds.minY, width: pixel, height: bounds.height)
                    : CGRect(x: bounds.minX, y: start / scale, width: bounds.width, height: pixel))
            }
        }
    }

    /// The edges, carried on to the sides of the screen: they show what the
    /// area lines up with.
    func guides(for rect: CGRect) {
        guard let images = makeGuides() else { return }
        let rect = whole(rect), near = rect.insetBy(dx: -8, dy: -8)
        // Half a point wide and on an edge between pixels: half on each side.
        for (index, x) in [rect.minX, rect.maxX].enumerated() {
            guide(guides[index], images.up, CGRect(x: x - pixel, y: near.maxY, width: 2 * pixel, height: bounds.maxY - near.maxY), fromStart: true)
            guide(guides[2 + index], images.up, CGRect(x: x - pixel, y: bounds.minY, width: 2 * pixel, height: near.minY - bounds.minY), fromStart: false)
        }
        for (index, y) in [rect.minY, rect.maxY].enumerated() {
            guide(guides[4 + index], images.across, CGRect(x: near.maxX, y: y - pixel, width: bounds.maxX - near.maxX, height: 2 * pixel), fromStart: true)
            guide(guides[6 + index], images.across, CGRect(x: bounds.minX, y: y - pixel, width: near.minX - bounds.minX, height: 2 * pixel), fromStart: false)
        }
    }

    /// The dashes begin at the area, so each line shows one end of a picture
    /// that is long enough for every place.
    private func guide(_ layer: CALayer, _ image: CGImage, _ frame: CGRect, fromStart: Bool) {
        layer.contents = image
        if image.height > 1 {
            let part = frame.height * scale / CGFloat(image.height)
            layer.contentsRect = CGRect(x: 0, y: fromStart ? 0 : 1 - part, width: 1, height: part)
        } else {
            let part = frame.width * scale / CGFloat(image.width)
            layer.contentsRect = CGRect(x: fromStart ? 0 : 1 - part, y: 0, width: part, height: 1)
        }
        show(layer, frame)
    }

    private var guideImages: (up: CGImage, across: CGImage)?

    private func makeGuides() -> (up: CGImage, across: CGImage)? {
        if let guideImages { return guideImages }
        // Begins and ends with a dash, to fit from both sides.
        let dash: CGFloat = 4, length = (max(bounds.width, bounds.height) / (2 * dash)).rounded(.up) * 2 * dash + dash
        func image(_ size: CGSize, _ step: CGPoint) -> CGImage? {
            screen.picture(size) {
                NSColor.white.withAlphaComponent(0.45 * min(1, 0.25 * scale)).setFill()
                for index in stride(from: 0, to: length, by: 2 * dash) {
                    NSRect(x: step.x * index, y: step.y * index, width: max(pixel, step.x * dash), height: max(pixel, step.y * dash)).fill()
                }
            }
        }
        if let up = image(CGSize(width: pixel, height: length), CGPoint(x: 0, y: 1)), let across = image(CGSize(width: length, height: pixel), CGPoint(x: 1, y: 0)) {
            guideImages = (up, across)
        }
        return guideImages
    }

    /// Around an area that is too small for the viewfinder.
    func outline(_ rect: CGRect) { show(outline, whole(rect).insetBy(dx: -1, dy: -1)) }

    private struct FrameKey: Equatable { let size: CGSize, radius: CGFloat }
    private var frameKey: FrameKey?
    private var dashSize: CGSize?

    /// The viewfinder just outside `rect`, as `OverlayLabel.frame` draws it.
    /// `share` and `dashShare`: how much there is of it, and of its dashes.
    func viewfinder(around rect: CGRect, radius: CGFloat = Viewfinder.radius, share: CGFloat = 1, dashShare: CGFloat = 1) {
        let rect = whole(rect)
        guard !rect.isNull, !rect.isEmpty, share > 0 else { return }
        frame.opacity = Float(share)
        // Room for the thick corners.
        let room: CGFloat = 6
        // The corners do not change above this size: only the lines between
        // them get longer, and that is one pixel, pulled.
        let least = OverlayLabel.cornerLength(radius) * 3
        let small = CGSize(width: min(rect.width, least), height: min(rect.height, least)), key = FrameKey(size: small, radius: radius)
        if frameKey != key {
            frameKey = key
            let size = CGSize(width: small.width + 2 * room, height: small.height + 2 * room)
            frame.contents = screen.picture(size) {
                OverlayLabel.frame(around: NSRect(x: room, y: room, width: small.width, height: small.height), radius: radius, hasDashes: false)
            }
            stretch(frame, size)
        }
        show(frame, rect.insetBy(dx: -room, dy: -room))

        guard dashShare > 0 else { return }
        for layer in dashes { layer.opacity = Float(dashShare) }
        let outer = rect.insetBy(dx: -2, dy: -2)
        if dashSize != outer.size {
            dashSize = outer.size
            let length = OverlayLabel.cornerLength(radius)
            // One pixel high, pulled to the width of the line.
            let across = screen.picture(CGSize(width: outer.width, height: pixel)) {
                NSColor.white.setFill()
                for x in Viewfinder.starts(outer.width, in: outer, length: length) { NSRect(x: x, y: 0, width: Viewfinder.dash, height: pixel).fill() }
            }
            let up = screen.picture(CGSize(width: pixel, height: outer.height)) {
                NSColor.white.setFill()
                for y in Viewfinder.starts(outer.height, in: outer, length: length) { NSRect(x: 0, y: y, width: pixel, height: Viewfinder.dash).fill() }
            }
            for (layer, image) in zip(dashes, [across, across, up, up]) { layer.contents = image }
        }
        show(dashes[0], CGRect(x: outer.minX, y: outer.minY - 1, width: outer.width, height: 2))
        show(dashes[1], CGRect(x: outer.minX, y: outer.maxY - 1, width: outer.width, height: 2))
        show(dashes[2], CGRect(x: outer.minX - 1, y: outer.minY, width: 2, height: outer.height))
        show(dashes[3], CGRect(x: outer.maxX - 1, y: outer.minY, width: 2, height: outer.height))
    }

    private struct LabelKey: Equatable { let text: String, place: CGRect }
    private var labelKey: LabelKey?

    /// The size of the area, under it.
    func label(_ text: String, center: CGPoint) {
        let place = OverlayLabel.place([.text(text)], center: center, within: bounds)
        let edge = place.insetBy(dx: -1, dy: -1)
        let box = CGRect(
            x: (edge.minX * scale).rounded(.down) / scale, y: (edge.minY * scale).rounded(.down) / scale,
            width: (edge.width * scale).rounded(.up) / scale + pixel, height: (edge.height * scale).rounded(.up) / scale + pixel
        )
        // The same picture also when only the place changes, except inside a pixel.
        let key = LabelKey(text: text, place: place.offsetBy(dx: -box.minX, dy: -box.minY))
        if labelKey != key {
            labelKey = key
            label.contents = screen.picture(box.size) { OverlayLabel.draw([.text(text)], in: key.place) }
            label.contentsScale = scale
        }
        show(label, box)
    }

    // MARK: - After the choice

    /// All of it gone at once.
    func clear() { update(screen) { _ in } }

    /// The dark around `rect` goes away together with a short light in it and
    /// a ring that runs outward. Core Animation plays it by itself, also when
    /// the app is busy with the picture. `isCalm`: only the dark goes.
    func flash(_ rect: CGRect, on screen: Screen, duration: CFTimeInterval, isCalm: Bool) {
        // All in one step, or the light could be seen at its full strength.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        update(screen) { layers in
            layers.dim(Self.dark, around: rect)
            guard !isCalm else { return }
            layers.show(layers.light, layers.whole(rect))
            layers.show(layers.ring, rect.insetBy(dx: -0.75, dy: -0.75))
        }
        func play(_ layer: CALayer, _ key: String, _ from: Any, _ to: Any, _ curve: CAMediaTimingFunction, _ length: CFTimeInterval = 1) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration * length
            animation.timingFunction = curve
            layer.add(animation, forKey: key)
        }
        // Fast at first: the rest shrinks with its third power, or its second.
        let third = CAMediaTimingFunction(controlPoints: 1 / 3, 1, 2 / 3, 1), second = CAMediaTimingFunction(controlPoints: 1 / 3, 2 / 3, 2 / 3, 1)
        for layer in dims {
            play(layer, "opacity", Self.dark, 0, third)
            layer.opacity = 0
        }
        if !isCalm {
            play(light, "opacity", 0.5, 0, second, 0.4)
            light.opacity = 0
            play(ring, "opacity", 0.9, 0, second)
            ring.opacity = 0
            let size = ring.bounds.size, spread: CGFloat = 12
            play(ring, "bounds.size", size, CGSize(width: size.width + 2 * spread, height: size.height + 2 * spread), third)
            play(ring, "cornerRadius", 2.75, 2.75 + spread / 2, third)
        }
    }

    // MARK: - Pictures

    /// On whole pixels: a layer that ends inside one would look ragged. Areas
    /// are there already, except on their way to another shape.
    private func whole(_ rect: CGRect) -> CGRect {
        guard !rect.isNull else { return rect }
        let x = (rect.minX * scale).rounded() / scale, y = (rect.minY * scale).rounded() / scale
        return CGRect(x: x, y: y, width: (rect.maxX * scale).rounded() / scale - x, height: (rect.maxY * scale).rounded() / scale - y)
    }

    /// Only the pixel in the middle grows with the layer.
    private func stretch(_ layer: CALayer, _ size: CGSize) {
        let width = (size.width * scale).rounded(), height = (size.height * scale).rounded()
        layer.contentsScale = scale
        layer.contentsCenter = CGRect(x: (width / 2).rounded(.down) / width, y: (height / 2).rounded(.down) / height, width: 1 / width, height: 1 / height)
    }
}

extension SelectionLayers.Screen {
    init(of view: NSView) {
        self.init(bounds: view.bounds, scale: view.window?.backingScaleFactor ?? 2, colors: view.window?.colorSpace?.cgColorSpace ?? ImageEncoder.sRGB)
    }
}
