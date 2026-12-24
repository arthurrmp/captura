import AppKit
import ScreenCaptureKit

/// A user-selected screen region in both coordinate spaces the app needs.
struct SelectedRegion: Codable, Equatable {
    /// Display-local rect, top-left origin, what SCK's sourceRect wants.
    var rect: CGRect
    var displayID: CGDirectDisplayID
    /// Global Cocoa rect (bottom-left origin), for placing overlay windows.
    var cocoaRect: CGRect
}

extension SelectedRegion {
    /// Builds a region from a rect local to a full-screen overlay on `screen`
    /// (bottom-left origin): SCK wants display-local top-left coordinates,
    /// overlay placement wants global Cocoa.
    init(localRect: NSRect, on screen: NSScreen) {
        self.init(
            rect: CGRect(
                x: localRect.origin.x,
                y: screen.frame.height - localRect.maxY,
                width: localRect.width,
                height: localRect.height
            ),
            displayID: screen.displayID,
            cocoaRect: localRect.offsetBy(dx: screen.frame.origin.x, dy: screen.frame.origin.y)
        )
    }
}


/// A new screenshot, with what is known about where it came from.
struct Capture {
    let image: NSImage
    /// The app it shows most of, for the file name. Nil when not clear.
    var source: String?
    /// See-through room for the shadow around the picture of a window, in
    /// points on each side. Zero for everything else.
    var shadowMargin: CGFloat = 0
    var date = Date()
    /// Its own name, for a picture that comes from a file.
    var title: String?
    var isScreenshot = true

    var name: String {
        let own = title.map { String($0.drop { $0 == "." }.prefix(100)) } ?? ""
        return own.isEmpty ? CaptureName.make(source, date: date) : own
    }
}

/// A window of Captura that is a normal thing on the screen, so it is in
/// pictures and videos like any other window.
protocol ShownInPictures: NSWindow {}

@MainActor
final class CaptureService {
    private var selectionOverlay: SelectionOverlayWindow?

    /// True while a selection UI is on screen. Entry points must not start a
    /// second one: replacing the stored overlay drops the only reference to
    /// live screenSaver-level windows.
    var isSelectionActive: Bool { selectionOverlay != nil }

    /// The most recent area selection, kept for "repeat last capture".
    var lastRegion: SelectedRegion? {
        didSet {
            guard let lastRegion, let data = try? JSONEncoder().encode(lastRegion) else { return }
            UserDefaults.captura.set(data, forKey: "lastCaptureRegion")
        }
    }

    init() {
        if let data = UserDefaults.captura.data(forKey: "lastCaptureRegion"),
           let region = try? JSONDecoder().decode(SelectedRegion.self, from: data) {
            lastRegion = region
        }
    }

    /// Asks for an area, nothing else. Nothing is captured yet.
    func selectRegion(afterFlash: Bool = true, cursor: NSCursor = .capture, completion: @escaping (SelectedRegion?) -> Void) {
        select(areaOnly: true, afterFlash: afterFlash, cursor: cursor) { target in
            if case .region(let region) = target { completion(region) } else { completion(nil) }
        }
    }

    /// Asks what to capture: drag an area, click a window, or press the button
    /// for the whole screen. The same for a photo and a video.
    /// `afterFlash` plays the capture flash before dismissing (set false when
    /// the selection leads to another UI, like the recording bar).
    /// `repeatKeys` is the shortcut that takes the whole screen when it is
    /// pressed again.
    func selectTarget(afterFlash: Bool, repeatKeys: String? = nil, completion: @escaping (CaptureTarget?) -> Void) {
        select(areaOnly: false, repeatKeys: repeatKeys, afterFlash: afterFlash, cursor: .capture, completion: completion)
    }

    /// The same as the button in the message, for the screen with the pointer.
    func pickWholeScreen() { selectionOverlay?.pickWholeScreen() }

    private func select(areaOnly: Bool, repeatKeys: String? = nil, afterFlash: Bool, cursor: NSCursor, completion: @escaping (CaptureTarget?) -> Void) {
        guard !isSelectionActive else {
            completion(nil)
            return
        }
        selectionOverlay = SelectionOverlayWindow(cursor: cursor, areaOnly: areaOnly, repeatKeys: repeatKeys) { [weak self] target in
            var isRegion = false
            if case .region = target { isRegion = true }
            self?.selectionOverlay?.close(afterFlash: afterFlash && isRegion)
            self?.selectionOverlay = nil
            completion(target)
        }
        selectionOverlay?.beginSelection()
    }

    /// Tears down any live selection UI without firing its completion.
    /// Used by the capture mode picker: swapping one selection mode for
    /// another is not a cancel, and must not resolve the original request.
    func dismissSelectionUI() {
        selectionOverlay?.close()
        selectionOverlay = nil
    }

    /// Forwards a drag that started on the mode picker bar into the live
    /// crosshair overlay. AppKit binds the event stream to the window that
    /// received the mouse-down (the bar's panel), so the overlay never sees
    /// these events itself.
    func driveSelectionDrag(_ phase: SelectionDragPhase, at globalPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        selectionOverlay?.driveDrag(phase, at: globalPoint, modifiers: modifiers)
    }

    /// Re-captures the last selected area instantly (no selection UI).
    func repeatLastCapture(roundedCorners: Bool, completion: @escaping (NSImage?) -> Void) {
        guard let region = lastRegion else {
            completion(nil)
            return
        }
        Task {
            let image = await captureRegion(region, roundedCorners: roundedCorners)
            await MainActor.run { completion(image) }
        }
    }

    /// Captures a full display: the given screen, or the one under the cursor.
    func captureFullscreen(screen: NSScreen? = nil, completion: @escaping (NSImage?) -> Void) {
        Task {
            let image = await captureFullscreenImage(preferred: screen)
            await MainActor.run { completion(image) }
        }
    }

    func captureRegion(_ region: SelectedRegion, roundedCorners: Bool) async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            // No fallback to another display: region.rect is display-local, so
            // substituting a different screen captures the wrong content.
            guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
                return nil
            }

            let filter = SCContentFilter(
                display: display,
                excludingApplications: Self.ownApplications(in: content),
                exceptingWindows: []
            )
            let rect = region.rect
            let scale = CGFloat(filter.pointPixelScale)
            let config = Self.screenshotConfiguration()
            config.sourceRect = rect
            config.width = Int(rect.width * scale)
            config.height = Int(rect.height * scale)

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let square = ImageEncoder.normalized(image)
            let final = roundedCorners ? Self.applyRoundedCorners(to: square, pointRadius: 10, pixelScale: scale) ?? square : square
            return NSImage(cgImage: final, size: NSSize(width: rect.width, height: rect.height))
        } catch {
            AppState.debugLog("Area capture failed: \(error)")
            return nil
        }
    }

    func captureWindowImage(windowID: CGWindowID, shadow: Bool) async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }

            // Desktop-independent filter captures just this window, regardless
            // of which display it's on or what overlaps it.
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = CGFloat(filter.pointPixelScale)
            let frame = window.frame
            let config = Self.screenshotConfiguration()
            config.width = Int(frame.width * scale)
            config.height = Int(frame.height * scale)

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            if shadow, let padded = Self.applyShadowBackdrop(to: image, pointPadding: 40, pixelScale: scale) {
                let size = NSSize(width: frame.width + 80, height: frame.height + 80)
                return NSImage(cgImage: padded, size: size)
            }
            return NSImage(cgImage: ImageEncoder.normalized(image), size: NSSize(width: frame.width, height: frame.height))
        } catch {
            AppState.debugLog("Window capture failed: \(error)")
            return nil
        }
    }

    private func captureFullscreenImage(preferred: NSScreen? = nil) async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

            // Capture the requested display, else the one the cursor is on.
            let mouse = NSEvent.mouseLocation
            let screen = preferred
                ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
                ?? NSScreen.main
            guard let display = content.displays.first(where: { $0.displayID == screen?.displayID }) else {
                return nil
            }

            let filter = SCContentFilter(
                display: display,
                excludingApplications: Self.ownApplications(in: content),
                exceptingWindows: []
            )
            let scale = CGFloat(filter.pointPixelScale)
            let config = Self.screenshotConfiguration()
            config.width = Int(CGFloat(display.width) * scale)
            config.height = Int(CGFloat(display.height) * scale)

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return NSImage(cgImage: ImageEncoder.normalized(image), size: NSSize(width: display.width, height: display.height))
        } catch {
            AppState.debugLog("Fullscreen capture failed: \(error)")
            return nil
        }
    }

    // MARK: - Helpers

    nonisolated static func screenshotConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best
        // SDR sRGB output: SCK otherwise returns 16-bit wide-gamut images,
        // which triple PNG sizes with no visible benefit (every editing path
        // flattens to 8-bit sRGB anyway).
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureDynamicRange = .SDR
        return config
    }

    /// Everything a person sees on `display`, except what must stay out:
    /// Captura's bars, cards and overlays, notifications in a video, and the
    /// files on the desktop when that is chosen. Captura's normal windows (the
    /// editor, the player, the settings, a picture kept on top) are there like any other window: what
    /// is in the frame is what you get.
    ///
    /// `content` has to be read with `shareableContent()`: Notification Center
    /// is not listed while it shows nothing.
    @MainActor
    static func filter(_ display: SCDisplay, in content: SCShareableContent, video: Bool, hidesDesktopFiles: Bool) -> SCContentFilter {
        let documents = Set(NSApp.windows.filter { $0.isVisible && isShown($0) }.map { CGWindowID($0.windowNumber) })
        var left = ownApplications(in: content)
        // Shown when their app is left out, left out when it is not.
        var exceptions = content.windows.filter { documents.contains($0.windowID) }
        let onDesktop = content.windows.filter { $0.windowLayer < 0 }
        if video || hidesDesktopFiles {
            left += content.applications.filter { $0.bundleIdentifier == "com.apple.notificationcenterui" }
            // Widgets on the desktop belong to it too.
            if !hidesDesktopFiles { exceptions += onDesktop.filter { $0.owningApplication?.bundleIdentifier == "com.apple.notificationcenterui" } }
            // Without this, a picture would lose a notification on purpose left open.
            if !video { exceptions += content.windows.filter { $0.windowLayer >= 0 && $0.owningApplication?.bundleIdentifier == "com.apple.notificationcenterui" } }
        }
        if hidesDesktopFiles { exceptions += onDesktop.filter { $0.owningApplication?.bundleIdentifier == "com.apple.finder" } }
        return SCContentFilter(display: display, excludingApplications: left, exceptingWindows: exceptions)
    }

    static func isShown(_ window: NSWindow) -> Bool { window.styleMask.contains(.titled) || window is ShownInPictures }

    nonisolated static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    /// A picture of the screen, or of `area` of it (display points, top left).
    /// Not `captureImage`: that one leaves out the shadows between windows, so
    /// a white window on a white page loses its edge.
    nonisolated static func still(_ filter: SCContentFilter, area: CGRect? = nil, pixels: CGSize) async throws -> CGImage {
        let config = SCScreenshotConfiguration()
        config.showsCursor = false
        config.ignoreShadows = false
        config.dynamicRange = .sdr
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        if let area { config.sourceRect = area }
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw CocoaError(.featureUnsupported) }
        // It comes in the color profile of the display.
        return ImageEncoder.normalized(image)
    }

    /// Captura's own windows (selection overlays, HUDs, the menu bar panel)
    /// should never appear in a capture.
    nonisolated static func ownApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        guard let bundleID = Bundle.main.bundleIdentifier else { return [] }
        return content.applications.filter { $0.bundleIdentifier == bundleID }
    }

    private static func applyRoundedCorners(to image: CGImage, pointRadius: CGFloat, pixelScale: CGFloat) -> CGImage? {
        let width = image.width
        let height = image.height
        let pixelRadius = pointRadius * pixelScale

        let colorSpace = ImageEncoder.sRGB
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let path = CGPath(roundedRect: rect, cornerWidth: pixelRadius, cornerHeight: pixelRadius, transform: nil)
        context.addPath(path)
        context.clip()
        context.draw(image, in: rect)
        return context.makeImage()
    }

    private static func applyShadowBackdrop(to image: CGImage, pointPadding: CGFloat, pixelScale: CGFloat) -> CGImage? {
        let pad = pointPadding * pixelScale
        let newWidth = image.width + Int(pad * 2)
        let newHeight = image.height + Int(pad * 2)

        let colorSpace = ImageEncoder.sRGB
        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
        context.setShadow(
            offset: CGSize(width: 0, height: -12 * pixelScale),
            blur: 30 * pixelScale,
            color: shadowColor
        )

        let drawRect = CGRect(x: pad, y: pad, width: CGFloat(image.width), height: CGFloat(image.height))
        context.draw(image, in: drawRect)
        return context.makeImage()
    }
}
