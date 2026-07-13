import AppKit
import ScreenCaptureKit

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
    private var onFailure: (() -> Void)?

    /// True while a picker session is on screen (or capturing its snapshots).
    static var isActive: Bool { instance != nil }

    static func start(onFailure: (() -> Void)? = nil) {
        // A second session would orphan the first one's windows and leak its
        // 60fps loupe timer, the running session already owns the screen.
        guard instance == nil else { return }
        let picker = ColorPickerOverlay()
        picker.onFailure = onFailure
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
                    onFailure?()
                    return
                }
                showOverlay()
            }
        }
    }

    @MainActor
    private func captureScreens() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            var captured: [DisplaySnapshot] = []

            for screen in NSScreen.screens {
                guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { continue }

                let filter = SCContentFilter(display: display, excludingWindows: [])
                let scale = CGFloat(filter.pointPixelScale)
                let config = CaptureService.screenshotConfiguration()
                config.width = Int(CGFloat(display.width) * scale)
                config.height = Int(CGFloat(display.height) * scale)

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                captured.append(DisplaySnapshot(frame: screen.frame, image: cgImage))
            }

            snapshots = captured
        } catch {
            print("Screen capture for color picker failed: \(error)")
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
        let size: CGFloat = 140
        let totalHeight = size + 30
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

        // Get center pixel color
        let centerCropRect = CGRect(x: imgX - scale / 2, y: imgY - scale / 2, width: scale, height: scale)
            .intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))

        if centerCropRect.width > 0, centerCropRect.height > 0,
           let pixel = cgImage.cropping(to: centerCropRect) {
            let bitmapRep = NSBitmapImageRep(cgImage: pixel)
            if let color = bitmapRep.colorAt(x: 0, y: 0) {
                loupeView.currentColor = color
            }
        }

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
        let rect = CGRect(x: imgX - scale / 2, y: imgY - scale / 2, width: scale, height: scale)
            .intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard rect.width > 0, rect.height > 0, let pixel = cgImage.cropping(to: rect) else { return nil }
        let bitmapRep = NSBitmapImageRep(cgImage: pixel)
        return bitmapRep.colorAt(x: 0, y: 0)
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

private final class LoupeView: NSView {
    var capturedImage: NSImage?
    var currentColor: NSColor = .clear

    override func draw(_ dirtyRect: NSRect) {
        let loupeSize: CGFloat = 140
        let loupeRect = NSRect(x: 0, y: 30, width: loupeSize, height: loupeSize)

        let bg = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        NSColor.black.withAlphaComponent(0.85).setFill()
        bg.fill()

        if let image = capturedImage {
            NSGraphicsContext.current?.imageInterpolation = .none
            image.draw(in: loupeRect.insetBy(dx: 2, dy: 2))
        }

        // Center pixel highlight
        let pixelSize = (loupeSize - 4) / 11
        let centerX = loupeRect.midX
        let centerY = loupeRect.midY
        NSColor.white.setStroke()
        let cross = NSBezierPath(rect: NSRect(
            x: centerX - pixelSize / 2,
            y: centerY - pixelSize / 2,
            width: pixelSize,
            height: pixelSize
        ))
        cross.lineWidth = 1.5
        cross.stroke()

        let hex = currentColor.hexString

        currentColor.setFill()
        let swatch = NSBezierPath(roundedRect: NSRect(x: 6, y: 6, width: 18, height: 18), xRadius: 3, yRadius: 3)
        swatch.fill()
        NSColor.white.withAlphaComponent(0.3).setStroke()
        swatch.lineWidth = 0.5
        swatch.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        (hex as NSString).draw(at: NSPoint(x: 30, y: 7), withAttributes: attrs)
    }
}

extension NSColor {
    var hexString: String {
        let rgb = usingColorSpace(.sRGB) ?? self
        return String(
            format: "#%02X%02X%02X",
            Int(rgb.redComponent * 255),
            Int(rgb.greenComponent * 255),
            Int(rgb.blueComponent * 255)
        )
    }
}
