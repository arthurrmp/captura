import AppKit

final class ColorPickerOverlay {
    private static var instance: ColorPickerOverlay?

    private struct DisplaySnapshot {
        /// Screen frame in global AppKit coordinates (bottom-left origin).
        let frame: NSRect
        let image: CGImage
    }

    private var windows: [NSWindow] = []
    private var loupeWindow: NSWindow?
    private var timer: Timer?
    private var snapshots: [DisplaySnapshot] = []
    private var onFailure: ((Error?) -> Void)?
    private var hidesDesktopFiles = false
    private var error: Error?

    /// True while a picker session is on screen (or capturing its snapshots).
    static var isActive: Bool { instance != nil }

    static func start(hidesDesktopFiles: Bool = false, onFailure: ((Error?) -> Void)? = nil) {
        // A second session would orphan the first one's windows and leak its
        // 60fps loupe timer, the running session already owns the screen.
        guard instance == nil else { return }
        let picker = ColorPickerOverlay()
        picker.onFailure = onFailure
        picker.hidesDesktopFiles = hidesDesktopFiles
        instance = picker
        picker.beginPicking()
    }

    private func beginPicking() {
        Task {
            await captureScreens()
            await MainActor.run {
                guard !snapshots.isEmpty else {
                    // Nothing captured (permission revoked or SCK failure):
                    // presenting the overlay would swallow the click silently.
                    ColorPickerOverlay.instance = nil
                    onFailure?(error)
                    return
                }
                showOverlay()
            }
        }
    }

    @MainActor
    private func captureScreens() async {
        do {
            try await CaptureService.stills(
                hidesDesktopFiles: hidesDesktopFiles, documents: CaptureService.documentWindows()
            ) { [weak self] id, still in
                await self?.add(still.map(ImageEncoder.normalized), of: id)
            }
        } catch {
            self.error = error
        }
        if let error { AppState.debugLog("Screen capture for color picker failed: \(error)") }
    }

    @MainActor
    private func add(_ still: Result<CGImage, Error>, of id: CGDirectDisplayID) {
        switch still {
        case .success(let image):
            guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
            snapshots.append(DisplaySnapshot(frame: screen.frame, image: image))
        case .failure(let error): self.error = error
        }
    }

    private func snapshot(under point: NSPoint) -> DisplaySnapshot? {
        // Only fall back when there is a single display; with several, the
        // fallback would read colors from the wrong screen.
        snapshots.first { NSMouseInRect(point, $0.frame, false) }
            ?? (snapshots.count == 1 ? snapshots.first : nil)
    }

    private func showOverlay() {
        for screen in NSScreen.screens {
            let window = KeyableOverlayWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = NSColor.clear.withAlphaComponent(0.001) // Nearly transparent but captures events
            window.ignoresMouseEvents = false
            window.acceptsMouseMovedEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = ColorPickerEventView(frame: screen.frame)
            view.onPick = { [weak self] in
                guard let self else { return }
                let color = self.colorAtCursor()
                self.close()
                if let color {
                    self.copyColor(color)
                    Task { @MainActor in
                        HUD.show(icon: "eyedropper.full", "\(color.hexString) copied", swatch: color)
                    }
                } else {
                    Task { @MainActor in
                        HUD.show(icon: "eyedropper", "Couldn't read a color there")
                    }
                }
            }
            view.onCancel = { [weak self] in self?.close() }
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }

        createLoupeWindow()
        startTracking()
        NSCursor.crosshair.push()
    }

    private func createLoupeWindow() {
        let size = LoupeView.side
        let totalHeight = LoupeView.height
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size, height: totalHeight),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true

        let loupeView = LoupeView(frame: NSRect(x: 0, y: 0, width: size, height: totalHeight))
        window.contentView = loupeView
        window.orderFront(nil)
        loupeWindow = window
    }

    private func startTracking() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.updateLoupe()
        }
    }

    private func updateLoupe() {
        guard let loupeView = loupeWindow?.contentView as? LoupeView else { return }

        // Non-activating overlay: Captura stays inactive, so cursor rects
        // aren't honored; re-assert the crosshair from the tracking loop.
        NSCursor.crosshair.set()

        let mouseLocation = NSEvent.mouseLocation
        guard let snapshot = snapshot(under: mouseLocation) else { return }
        let cgImage = snapshot.image

        positionLoupe(near: mouseLocation, on: snapshot.frame)

        let scale = CGFloat(cgImage.width) / snapshot.frame.width

        // Get the region around cursor in image coordinates
        let imgX = (mouseLocation.x - snapshot.frame.minX) * scale
        let imgY = (snapshot.frame.maxY - mouseLocation.y) * scale
        let capturePixels: CGFloat = 11
        let halfCapture = capturePixels * scale / 2

        let cropRect = CGRect(
            x: max(0, imgX - halfCapture),
            y: max(0, imgY - halfCapture),
            width: capturePixels * scale,
            height: capturePixels * scale
        ).intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))

        if let cropped = cgImage.cropping(to: cropRect) {
            loupeView.capturedImage = NSImage(cgImage: cropped, size: NSSize(width: capturePixels, height: capturePixels))
        }

        if let color = Self.color(in: cgImage, x: Int(imgX), y: Int(imgY)) { loupeView.currentColor = color }

        loupeView.needsDisplay = true
    }

    /// Places the loupe beside the cursor, flipping sides near screen edges.
    private func positionLoupe(near mouse: NSPoint, on screenFrame: NSRect) {
        guard let loupeWindow else { return }
        let size = loupeWindow.frame.size
        var origin = NSPoint(x: mouse.x + 20, y: mouse.y - size.height - 20)
        if origin.x + size.width > screenFrame.maxX {
            origin.x = mouse.x - size.width - 20
        }
        if origin.y < screenFrame.minY {
            origin.y = mouse.y + 20
        }
        loupeWindow.setFrameOrigin(origin)
    }

    private func colorAtCursor() -> NSColor? {
        let mouseLocation = NSEvent.mouseLocation
        guard let snapshot = snapshot(under: mouseLocation) else { return nil }
        let cgImage = snapshot.image
        let scale = CGFloat(cgImage.width) / snapshot.frame.width
        let imgX = (mouseLocation.x - snapshot.frame.minX) * scale
        let imgY = (snapshot.frame.maxY - mouseLocation.y) * scale
        return Self.color(in: cgImage, x: Int(imgX), y: Int(imgY))
    }

    /// The numbers of one pixel in sRGB, the colors web and design tools use.
    /// Read straight from the bytes: `NSBitmapImageRep.colorAt` calls them
    /// "calibrated", and converting that made every color lighter.
    static func color(in image: CGImage, x: Int, y: Int) -> NSColor? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .none
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return NSColor(srgbRed: CGFloat(bytes[0]) / 255, green: CGFloat(bytes[1]) / 255, blue: CGFloat(bytes[2]) / 255, alpha: 1)
    }

    private func copyColor(_ color: NSColor) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(color.hexString, forType: .string)
    }

    private func close() {
        NSCursor.pop()
        timer?.invalidate()
        timer = nil
        loupeWindow?.orderOut(nil)
        loupeWindow = nil
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
        snapshots.removeAll()
        ColorPickerOverlay.instance = nil
    }
}

private final class ColorPickerEventView: NSView {
    var onPick: (() -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        onPick?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        }
    }
}

/// A round magnifier ringed in the color under the pointer, with its code.
final class LoupeView: NSView {
    static let side: CGFloat = 148, height: CGFloat = 190
    var capturedImage: NSImage?
    var currentColor: NSColor = .clear
    /// For the corner of an area: no color and no code, and a cross instead of
    /// the pixel, because a corner lies between pixels.
    var isForAreas = false

    /// It lies on top of the overlay, which gets the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSRect(x: 2, y: isForAreas ? 2 : 42, width: bounds.width - 4, height: bounds.width - 4)
        Design.hex(0x17181B).setFill()
        NSBezierPath(ovalIn: circle).fill()
        (isForAreas ? .white : currentColor).setFill()
        NSBezierPath(ovalIn: circle.insetBy(dx: 1.5, dy: 1.5)).fill()

        let glass = circle.insetBy(dx: isForAreas ? 5 : 9, dy: isForAreas ? 5 : 9)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: glass).addClip()
        NSColor.black.setFill()
        glass.fill()
        NSGraphicsContext.current?.imageInterpolation = .none
        capturedImage?.draw(in: glass)
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.withAlphaComponent(0.35).setStroke()
        let rim = NSBezierPath(ovalIn: glass)
        rim.lineWidth = 1
        rim.stroke()

        if isForAreas { return drawCross(in: glass) }

        // The pixel that gets picked.
        let side = glass.width / 11
        let pixel = NSBezierPath(rect: NSRect(x: glass.midX - side / 2, y: glass.midY - side / 2, width: side, height: side))
        NSColor.black.withAlphaComponent(0.6).setStroke()
        pixel.lineWidth = 3.5
        pixel.stroke()
        NSColor.white.setStroke()
        pixel.lineWidth = 1.5
        pixel.stroke()

        OverlayLabel.draw([.text(currentColor.hexString)], center: NSPoint(x: bounds.midX, y: 18))
    }

    private func drawCross(in glass: NSRect) {
        for (width, color) in [(3.0, NSColor.white.withAlphaComponent(0.8)), (1, Design.hex(0x17181B))] {
            color.setFill()
            NSRect(x: glass.midX - width / 2, y: glass.minY + 1, width: width, height: glass.height - 2).fill()
            NSRect(x: glass.minX + 1, y: glass.midY - width / 2, width: glass.width - 2, height: width).fill()
        }
    }
}

extension NSColor {
    var hexString: String {
        let rgb = usingColorSpace(.sRGB) ?? self
        return String(
            format: "#%02X%02X%02X",
            Int((rgb.redComponent * 255).rounded()),
            Int((rgb.greenComponent * 255).rounded()),
            Int((rgb.blueComponent * 255).rounded())
        )
    }
}
