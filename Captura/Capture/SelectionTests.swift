#if DEBUG
import AppKit

/// Choosing: what is on the screen meanwhile, and the picture that comes out.
extension RegressionTests {
    static func choosing() {
        piecesLookLikeOneDrawing()
        nothingLargeIsStored()
        lightGlides()
        linesAndCrossAreOne()
        onePointer()
        for (width, height) in [(301, 1), (37, 255), (640, 257), (333, 2339)] {
            let raw = noise(width, height), whole = ImageEncoder.normalized(raw)
            check("a picture made in bands is the same", CaptureService.opaqueCopy(raw).map(pixels) == pixels(whole), "\(width)x\(height)")
        }
        let raw = noise(60, 60), all = pixels(ImageEncoder.normalized(raw))
        let wrong = (0..<3600).filter { index in
            let bytes = all[index * 4..<index * 4 + 3], color = ColorPickerOverlay.color(in: raw, x: index % 60, y: index / 60)
            return color?.hexString != "#" + bytes.map { String(format: "%02X", $0) }.joined()
        }
        check("a color read from the still is the one in the picture", wrong.isEmpty, "\(wrong.count) of 3600 differ")
    }

    /// Every color, in the way a display has it.
    private static func noise(_ width: Int, _ height: Int) -> CGImage {
        var seed: UInt32 = 7
        let bytes = (0..<width * height * 4).map { index -> UInt8 in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return index % 4 == 3 ? 255 : UInt8(seed >> 24)
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func piecesLookLikeOneDrawing() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        func compare(_ name: String, besides crossing: CGPoint? = nil, _ change: (SelectionLayers) -> Void, _ draw: () -> Void) {
            let layers = SelectionLayers()
            layers.update(.init(bounds: bounds), change)
            func picture(_ paint: (CGContext) -> Void) -> [UInt8] {
                pixels(canvas(1600, 1000, alpha: true) { context in
                    context.scaleBy(x: 2, y: 2)
                    paint(context)
                })
            }
            let new = picture { layers.root.render(in: $0) }, old = picture { _ in draw() }
            var far = 0, worst = 0
            for index in new.indices {
                if let crossing, hypot(CGFloat(index / 4 % 1600) / 2 - crossing.x, 500 - CGFloat(index / 6400) / 2 - crossing.y) < 2 { continue }
                let difference = abs(Int(new[index]) - Int(old[index]))
                worst = max(worst, difference)
                if difference > 8 { far += 1 }
            }
            check("the pieces look like one drawing: \(name)", far == 0 && old.contains { $0 > 0 }, "largest difference \(worst) of 255, \(far) are far off")
        }
        func dim(_ alpha: CGFloat) {
            NSColor.black.withAlphaComponent(alpha).setFill()
            bounds.fill()
        }
        for rect in [
            CGRect(x: 200, y: 150, width: 300, height: 200), CGRect(x: 40.5, y: 90, width: 13, height: 260.5), CGRect(x: 90, y: 60, width: 640, height: 40),
            CGRect(x: 300, y: 200, width: 55, height: 57.5), CGRect(x: 0, y: 0, width: 800, height: 500), CGRect(x: 700, y: 0, width: 100, height: 100),
            CGRect(x: 500, y: 300, width: 9, height: 4.5),
        ] {
            let isSmall = rect.width <= 12 || rect.height <= 12, center = CGPoint(x: rect.midX, y: rect.minY - 28), text = AreaRules.label(rect.size)
            compare("an area of \(text)", {
                $0.dim(0.3, around: rect)
                $0.guides(for: rect)
                isSmall ? $0.outline(rect) : $0.viewfinder(around: rect)
                $0.label(text, center: center)
            }) {
                dim(0.3)
                NSColor.clear.setFill()
                rect.fill(using: .copy)
                let near = rect.insetBy(dx: -8, dy: -8), lines = NSBezierPath()
                func line(_ from: CGPoint, _ to: CGPoint) { lines.move(to: from); lines.line(to: to) }
                for x in [rect.minX, rect.maxX] {
                    line(CGPoint(x: x, y: near.minY), CGPoint(x: x, y: bounds.minY))
                    line(CGPoint(x: x, y: near.maxY), CGPoint(x: x, y: bounds.maxY))
                }
                for y in [rect.minY, rect.maxY] {
                    line(CGPoint(x: near.minX, y: y), CGPoint(x: bounds.minX, y: y))
                    line(CGPoint(x: near.maxX, y: y), CGPoint(x: bounds.maxX, y: y))
                }
                lines.lineWidth = 0.5
                lines.setLineDash([4, 4], count: 2, phase: 0)
                NSColor.white.withAlphaComponent(0.45).setStroke()
                lines.stroke()
                if isSmall {
                    NSColor.white.setStroke()
                    NSBezierPath(rect: rect.insetBy(dx: -0.5, dy: -0.5)).stroke()
                } else {
                    OverlayLabel.frame(around: rect)
                }
                OverlayLabel.draw([.text(text)], center: center, within: bounds)
            }
        }
        for window in [CGRect(x: 100, y: 100, width: 400, height: 300), CGRect(x: -80, y: 200, width: 300, height: 400), CGRect(x: 0, y: 0, width: 800, height: 470)] {
            compare("a window at \(Int(window.minX)), \(Int(window.minY))", {
                $0.dim(aroundWindow: window)
                $0.viewfinder(around: window.intersection(bounds.insetBy(dx: 6, dy: 6)), radius: 16)
            }) {
                dim(0.3)
                NSGraphicsContext.current?.compositingOperation = .copy
                NSColor.black.withAlphaComponent(0.01).setFill()
                NSBezierPath(roundedRect: window, xRadius: 16, yRadius: 16).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                OverlayLabel.frame(around: window.intersection(bounds.insetBy(dx: 6, dy: 6)), radius: 16)
            }
        }
        compare("the whole screen", {
            $0.dim(0.1)
            $0.viewfinder(around: bounds.insetBy(dx: 14, dy: 14), radius: 20)
        }) {
            dim(0.1)
            OverlayLabel.frame(around: bounds.insetBy(dx: 14, dy: 14), radius: 20)
        }
        for point in [CGPoint(x: 300, y: 200), CGPoint(x: 300.25, y: 200.5), CGPoint(x: 411.4, y: 99.9)] {
            // Where they cross they are a little brighter, under the middle of
            // the pointer.
            compare("the lines at \(point.x), \(point.y)", besides: point, { $0.dim(0.3); $0.crosshair(at: point) }) {
                dim(0.3)
                let lines = NSBezierPath()
                lines.lineWidth = 0.5
                lines.move(to: CGPoint(x: 0, y: point.y)); lines.line(to: CGPoint(x: bounds.maxX, y: point.y))
                lines.move(to: CGPoint(x: point.x, y: 0)); lines.line(to: CGPoint(x: point.x, y: bounds.maxY))
                NSColor.white.withAlphaComponent(0.5).setStroke()
                lines.stroke()
            }
        }
    }

    /// The light on the window that a click takes.
    private static func lightGlides() {
        let left = CGRect(x: 100, y: 100, width: 300, height: 400), right = CGRect(x: 900, y: 200, width: 500, height: 300)
        /// Until it rests, at 120 pictures a second: how long, and how far it went at most.
        func play(_ focus: inout SelectionFocus, _ look: (SelectionFocus) -> Void = { _ in }) -> Double {
            for index in 0..<240 {
                if focus.isResting { return Double(index) / 120 }
                focus.go(1 / 120)
                look(focus)
            }
            return 9
        }
        var focus = SelectionFocus()
        check("it is dark before there is a window", focus.isResting && focus.frame == 0 && focus.inside == 0.3 && focus.outside == 0.3)
        focus.aim(at: .window(left))
        let first = play(&focus)
        check("the light comes to a window", first < 0.7 && focus.rect == left && focus.frame == 1 && focus.dashes == 1 && focus.inside == 0, "\(first) s")
        focus.aim(at: .window(right))
        var near = 9.0, most = 0.0, isWhole = true, longest = 0.0, time = 0.0
        let second = play(&focus) { now in
            time += 1 / 120
            let far = max(abs(now.rect.minX - right.minX), abs(now.rect.maxX - right.maxX))
            if far < 24, near == 9 { near = time }
            most = max(most, now.rect.maxX - right.maxX)
            longest = max(longest, now.rect.width)
            isWhole = isWhole && now.rect.width > 0 && now.rect.height > 0 && now.outside == 0.3 && now.inside == 0 && now.frame == 1
        }
        check("it glides to the next one, quickly", near < 0.3 && second < 0.7 && focus.rect == right, "near after \(near) s, still after \(second) s")
        check("the edge in front leads, and goes only a little too far", longest > 530 && most > 0 && most < 30, "\(longest) wide on its way, \(most) too far")
        check("nothing blinks on the way", isWhole)
        // To another one before it is there.
        focus.aim(at: .window(left))
        for _ in 0..<8 { focus.go(1 / 120) }
        let before = focus.rect
        focus.aim(at: .window(right))
        focus.go(1 / 1000)
        check("somebody who changes the mind sees no jump", hypot(focus.rect.minX - before.minX, focus.rect.maxX - before.maxX) < 12)
        _ = play(&focus)
        focus.aim(at: .nothing)
        _ = play(&focus)
        check("and it goes away", focus.frame == 0 && focus.inside == 0.3 && focus.dashes == 0)
        focus.aim(at: .window(left), atOnce: true)
        check("less motion: it is there at once", focus.isResting && focus.rect == left && focus.frame == 1)
    }

    /// Which of the two pointers is there, and that none of it goes on afterwards.
    private static func onePointer() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = SelectionOverlayView(frame: window.frame)
        view.paintsPointer = false
        window.contentView = view
        func crosses() -> [CGRect] {
            view.updateLayer()
            return (view.layer?.sublayers?.first?.sublayers ?? []).filter { !$0.isHidden && $0.contents != nil && $0.frame.size == NSCursor.capture.image.size }.map(\.frame)
        }
        func move(_ x: CGFloat, _ y: CGFloat) {
            NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0).map(view.mouseMoved)
        }
        move(300, 200)
        check("until the bar is there, the cross is the one of macOS", crosses().isEmpty && view.testMouse == NSPoint(x: 300, y: 200))
        view.takePointer()
        check("then Captura paints it", crosses().count == 1)
        view.externalDrag(.began, at: NSPoint(x: 700, y: 200), modifiers: [])
        view.externalDrag(.moved, at: NSPoint(x: 900, y: 240), modifiers: [])
        check("over the next screen it waits at the edge", crosses().count == 1 && crosses().allSatisfy { abs($0.midX - 800) < 1 && abs($0.midY - 240) < 1 }, "\(crosses())")
        view.stop()
        move(100, 100)
        check("after Escape it does not follow any more", view.testMouse != NSPoint(x: 100, y: 100))
        window.close()
    }

    /// The two lines and the cross between them are painted together.
    private static func linesAndCrossAreOne() {
        let layers = SelectionLayers()
        for point in [CGPoint(x: 300, y: 200), CGPoint(x: 411.5, y: 99)] {
            layers.update(.init(bounds: CGRect(x: 0, y: 0, width: 800, height: 500))) {
                $0.reticle(.capture, at: point)
                $0.crosshair(at: point)
            }
            let shown = (layers.root.sublayers ?? []).filter { !$0.isHidden }, cross = shown.first { $0.contents != nil }
            let lines = shown.filter { $0.contents == nil }
            check("the lines meet in the middle of the cross", cross.map { hypot($0.frame.midX - point.x, $0.frame.midY - point.y) < 0.5 } == true && !lines.isEmpty && lines.allSatisfy {
                $0.frame.width < 1 ? abs($0.frame.midX - point.x) <= 0.5 : abs($0.frame.midY - point.y) <= 0.5
            }, "\(String(describing: cross?.frame))")
        }
    }

    /// One picture as large as the screen is 64 MB, and it takes three to move.
    private static func nothingLargeIsStored() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1800, height: 1100), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = SelectionOverlayView(frame: window.frame)
        view.clickableWindows = [.init(id: 1, rect: NSRect(x: 300, y: 300, width: 900, height: 700))]
        view.onWindow = { _, _ in }
        window.contentView = view
        func stored(_ layer: CALayer?) -> Int {
            guard let layer else { return 0 }
            let own = layer.contents.map { contents in
                CFGetTypeID(contents as CFTypeRef) == CGImage.typeID ? (contents as! CGImage).bytesPerRow * (contents as! CGImage).height : Int(layer.bounds.width * layer.bounds.height) * 16
            }
            return (own ?? 0) + (layer.sublayers ?? []).reduce(0) { $0 + stored($1) }
        }
        var most = 0
        func look(_ act: () -> Void) {
            act()
            view.updateLayer()
            most = max(most, stored(view.layer))
        }
        look { view.externalDrag(.began, at: NSPoint(x: 400, y: 400), modifiers: []) }
        for step in 1...40 { look { view.externalDrag(.moved, at: NSPoint(x: 400 + step * 30, y: 400 + step * 15), modifiers: []) } }
        check("the overlay stores next to nothing", most > 0 && most < 2_000_000, "\(most / 1000) KB")
        window.close()
    }
}
#endif
