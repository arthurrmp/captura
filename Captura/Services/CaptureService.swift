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
        self.init(localRect: localRect, displayID: screen.displayID, frame: screen.frame, scale: screen.backingScaleFactor)
    }

    /// Always whole pixels and always on the screen, whoever asks.
    init(localRect: NSRect, displayID: CGDirectDisplayID, frame: NSRect, scale: CGFloat) {
        let area = AreaRules(bounds: CGRect(origin: .zero, size: frame.size), scale: scale).valid(localRect)
        self.init(
            rect: CGRect(x: area.minX, y: frame.height - area.maxY, width: area.width, height: area.height),
            displayID: displayID,
            cocoaRect: area.offsetBy(dx: frame.minX, dy: frame.minY)
        )
    }

    enum Today: Equatable { case region(SelectedRegion), noDisplay, tooLarge }

    /// The same place on the screens of today: an area can be from the desk at
    /// work, or from before the resolution changed.
    static func today(_ old: SelectedRegion, on screens: [(id: CGDirectDisplayID, frame: NSRect, scale: CGFloat)]) -> Today {
        guard let screen = screens.first(where: { $0.id == old.displayID }) else { return .noDisplay }
        // Areas from older versions can end a part of a point outside.
        guard CGRect(origin: .zero, size: screen.frame.size).insetBy(dx: -1, dy: -1).contains(old.rect) else { return .tooLarge }
        let local = NSRect(x: old.rect.minX, y: screen.frame.height - old.rect.maxY, width: old.rect.width, height: old.rect.height)
        return .region(SelectedRegion(localRect: local, displayID: screen.id, frame: screen.frame, scale: screen.scale))
    }
}

/// What was chosen, with everything that is only true at that moment.
struct CaptureChoice {
    /// Whether the mouse pointer says something in this picture. Right after choosing an
    /// area or a window it is only where that ended.
    static func hasPointer(_ target: CaptureTarget, wasChosen: Bool, delay: Int) -> Bool { target.isWholeScreen || !wasChosen || delay > 0 }

    var target: CaptureTarget
    /// The frozen screen the choice was made on. Nil: take it live.
    var still: CGImage?
    /// The app it shows most of. Nil when that is not clear.
    var source: String?
    /// Option was held: the opposite of the shadow setting, for this one.
    var flipsShadow = false
    /// The mouse pointer when the screen stood still, for the whole screen. Nil: as it is
    /// when the picture is taken.
    var pointer: ScreenPointer?
}

/// A new screenshot, with what is known about where it came from.
struct Capture {
    var image: NSImage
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
    /// Closed in favor of another mode, which takes over its windows.
    private var outgoing: SelectionOverlayWindow?

    var hidesDesktopFiles: () -> Bool = { false }
    var showsPointer: () -> Bool = { false }
    /// The desktop or the displays changed while choosing: what is on the
    /// overlay is not true anymore. True when it was the displays.
    var onScreensChanged: ((Bool) -> Void)?
    /// Why the last picture failed.
    private(set) var lastError: Error?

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
        select(areaOnly: true, afterFlash: afterFlash, cursor: cursor) { choice in
            if case .region(let region) = choice?.target { completion(region) } else { completion(nil) }
        }
    }

    /// Asks what to capture: drag an area, click a window, or press the button
    /// for the whole screen. The same for a photo and a video.
    /// `afterFlash` plays the capture flash before dismissing (set false when
    /// the selection leads to another UI, like the recording bar).
    func selectTarget(afterFlash: Bool, again: ShortcutAgain? = nil, completion: @escaping (CaptureTarget?) -> Void) {
        select(areaOnly: false, again: again, afterFlash: afterFlash, cursor: .capture) { completion($0?.target) }
    }

    /// The same, for a picture: `freezes` holds the screens still from this
    /// moment on. Give the choice to `capture`.
    func selectPicture(
        areaOnly: Bool = false, freezes: Bool, again: ShortcutAgain? = nil, cursor: NSCursor = .capture,
        completion: @escaping (CaptureChoice?) -> Void
    ) {
        select(areaOnly: areaOnly, freezes: freezes, again: again, afterFlash: true, cursor: cursor, completion: completion)
    }

    /// The same as the button in the message, for the screen with the pointer.
    func pickWholeScreen() { selectionOverlay?.pickWholeScreen() }

    /// The screen with the pointer as people see it while they choose. Nil
    /// when it is live.
    var frozenScreen: CaptureChoice? { selectionOverlay?.frozenScreen }

    private func select(
        areaOnly: Bool, freezes: Bool = false, again: ShortcutAgain? = nil, afterFlash: Bool, cursor: NSCursor,
        completion: @escaping (CaptureChoice?) -> Void
    ) {
        guard !isSelectionActive else {
            completion(nil)
            return
        }
        let started = CACurrentMediaTime(), previous = outgoing
        outgoing = nil
        // First of all: every moment counts for what is on the screen now.
        let frozen = freezes ? previous?.handOverStills() ?? FrozenScreens(hidesDesktopFiles: hidesDesktopFiles(), pointer: showsPointer() ? .now() : nil) : nil
        let overlay = SelectionOverlayWindow(
            cursor: cursor, areaOnly: areaOnly, again: again, frozen: frozen, hidesDesktopFiles: hidesDesktopFiles()
        ) { [weak self] choice in
            var isRegion = false
            if case .region = choice?.target { isRegion = true }
            self?.selectionOverlay?.close(afterFlash: afterFlash && isRegion)
            self?.selectionOverlay = nil
            completion(choice)
        }
        overlay.onScreensChanged = { [weak self] in self?.onScreensChanged?($0) }
        selectionOverlay = overlay
        overlay.beginSelection(replacing: previous)
        AppState.debugLog("overlay after \(Int((CACurrentMediaTime() - started) * 1000)) ms")
    }

    /// Tears down any live selection UI without firing its completion.
    /// Used by the capture mode picker: swapping one selection mode for
    /// another is not a cancel, and must not resolve the original request.
    ///
    /// Another selection that starts right away takes over the windows, and
    /// the still when it needs one: nothing flashes.
    func dismissSelectionUI(keepsStill: Bool = true) {
        guard let overlay = selectionOverlay else { return }
        selectionOverlay = nil
        if !keepsStill { overlay.unfreeze() }
        outgoing = overlay
        DispatchQueue.main.async { [weak self] in
            guard let self, outgoing === overlay else { return }
            outgoing = nil
            overlay.close()
        }
    }

    /// Forwards a drag that started on the mode picker bar into the live
    /// crosshair overlay. AppKit binds the event stream to the window that
    /// received the mouse-down (the bar's panel), so the overlay never sees
    /// these events itself.
    func driveSelectionDrag(_ phase: SelectionDragPhase, at globalPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        selectionOverlay?.driveDrag(phase, at: globalPoint, modifiers: modifiers)
    }

    // MARK: - Taking the picture

    /// Nil when it failed; `lastError` says why, and is nil too when the
    /// window or the display is simply gone.
    func capture(_ choice: CaptureChoice, roundedCorners: Bool = false, shadow: Bool = false, showsPointer: Bool = false) async -> Capture? {
        lastError = nil
        let pointer = showsPointer ? choice.pointer ?? (choice.still == nil ? .now() : nil) : nil
        do {
            var capture: Capture?, place: CGRect?
            switch choice.target {
            case .region(let region):
                capture = try await screen(region.displayID, area: region.rect, still: choice.still, roundedCorners: roundedCorners)
                place = region.cocoaRect
            case .screen(let id):
                capture = try await screen(id, still: choice.still)
                place = NSScreen.screens.first { $0.displayID == id }?.frame
            case .window(let id):
                (capture, place) = try await window(id, shadow: shadow != choice.flipsShadow)
                // Beside the window it is not about that.
                if let pointer, place?.contains(pointer.place) != true { place = nil }
            }
            if let pointer, let place, let taken = capture { capture?.image = await Self.adding(pointer, to: taken.image, at: place, margin: taken.shadowMargin) }
            capture?.source = choice.source
            return capture
        } catch {
            AppState.debugLog("Capture failed: \(error)")
            lastError = error
            return nil
        }
    }

    /// A display or an area of it, cut from the still when there is one.
    private func screen(_ id: CGDirectDisplayID, area: CGRect? = nil, still: CGImage?, roundedCorners: Bool = false) async throws -> Capture? {
        let raw: CGImage, points: CGSize
        if let still, let screen = NSScreen.screens.first(where: { $0.displayID == id }) {
            points = area?.size ?? screen.frame.size
            guard let piece = Self.piece(of: still, area: area, points: screen.frame.size) else { return nil }
            raw = piece
        } else {
            let content = try await Self.shareableContent()
            // No fallback to another display: the area is display-local, so
            // substituting a different screen captures the wrong content.
            guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            let filter = Self.filter(display, in: content, video: false, hidesDesktopFiles: hidesDesktopFiles())
            points = area?.size ?? CGSize(width: display.width, height: display.height)
            raw = try await Self.rawStill(filter, area: area, pixels: Self.pixels(points, filter))
        }
        return Capture(image: NSImage(cgImage: await Self.finished(raw, radius: roundedCorners ? 10 * CGFloat(raw.width) / points.width : 0), size: points))
    }

    private static func adding(_ pointer: ScreenPointer, to image: NSImage, at place: CGRect, margin: CGFloat) async -> NSImage {
        guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let area = place.insetBy(dx: -margin, dy: -margin), size = image.size
        return await Task.detached(priority: .userInitiated) { pointer.drawn(on: picture, of: area) }.value.map { NSImage(cgImage: $0, size: size) } ?? image
    }

    /// With its place on the screen, from the bottom left. Nil when something sticks out
    /// of the window: then nobody knows where the picture begins.
    private func window(_ id: CGWindowID, shadow: Bool) async throws -> (Capture?, CGRect?) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id }) else { return (nil, nil) }

        // Desktop-independent filter captures just this window, regardless
        // of which display it's on or what overlaps it.
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCScreenshotConfiguration()
        config.showsCursor = false
        config.ignoreShadows = true
        config.dynamicRange = .sdr
        // No size: an open popover that sticks out is in the picture too, and
        // in a given size the window would shrink until both fit.
        guard let raw = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config).sdrImage else { throw CocoaError(.featureUnsupported) }
        let size = NSSize(width: CGFloat(raw.width) / scale, height: CGFloat(raw.height) / scale), margin = Self.shadowMargin
        let isWhole = abs(size.width - window.frame.width) <= 1 && abs(size.height - window.frame.height) <= 1
        let place = isWhole ? NSScreen.screens.first.map { CGRect(x: window.frame.minX, y: $0.frame.maxY - window.frame.maxY, width: size.width, height: size.height) } : nil
        if shadow, let padded = await Task.detached(priority: .userInitiated, operation: { Self.applyShadowBackdrop(to: raw, pointPadding: margin, pixelScale: scale) }).value {
            return (Capture(image: NSImage(cgImage: padded, size: NSSize(width: size.width + 2 * margin, height: size.height + 2 * margin)), shadowMargin: margin), place)
        }
        let image = await Task.detached(priority: .userInitiated) { ImageEncoder.normalized(raw) }.value
        return (Capture(image: NSImage(cgImage: image, size: size)), place)
    }

    private static let shadowMargin: CGFloat = 40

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
        filter(display, in: content, video: video, hidesDesktopFiles: hidesDesktopFiles, documents: documentWindows())
    }

    /// Captura's normal windows, which people can capture like any other.
    @MainActor
    static func documentWindows() -> Set<CGWindowID> {
        Set(NSApp.windows.filter { $0.isVisible && isShown($0) }.map { CGWindowID($0.windowNumber) })
    }

    nonisolated private static func filter(
        _ display: SCDisplay, in content: SCShareableContent, video: Bool, hidesDesktopFiles: Bool, documents: Set<CGWindowID>
    ) -> SCContentFilter {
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
        await finished(try await rawStill(filter, area: area, pixels: pixels))
    }

    /// `raw` comes in the colors of the display and belongs to macOS. This is
    /// a copy of our own in sRGB, made in one go. A screen has no see-through
    /// places, only `radius` cuts some: nothing has to look for them.
    nonisolated static func finished(_ raw: CGImage, radius: CGFloat = 0) async -> CGImage {
        (radius > 0 ? applyRoundedCorners(to: raw, pixelRadius: radius) : opaqueCopy(raw)) ?? ImageEncoder.normalized(raw)
    }

    /// In bands side by side: the colors of a whole screen take 40 ms to
    /// change one after the other.
    nonisolated static func opaqueCopy(_ raw: CGImage) -> CGImage? {
        let width = raw.width, height = raw.height, info = CGImageAlphaInfo.noneSkipLast.rawValue
        guard let whole = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB, bitmapInfo: info
        ), let data = whole.data else { return nil }
        let rows = max(256, (height + 7) / 8), tops = Array(stride(from: 0, to: height, by: rows))
        let bands = tops.compactMap { top in
            CGContext(
                data: data + top * whole.bytesPerRow, width: width, height: min(rows, height - top), bitsPerComponent: 8,
                bytesPerRow: whole.bytesPerRow, space: ImageEncoder.sRGB, bitmapInfo: info
            )
        }
        guard bands.count == tops.count else { return nil }
        DispatchQueue.concurrentPerform(iterations: bands.count) { index in
            bands[index].draw(raw, in: CGRect(x: 0, y: tops[index] + bands[index].height - height, width: width, height: height))
        }
        return whole.makeImage()
    }

    /// In the colors of the display, to put back on that display.
    nonisolated private static func rawStill(_ filter: SCContentFilter, area: CGRect? = nil, pixels: CGSize) async throws -> CGImage {
        let config = SCScreenshotConfiguration()
        config.showsCursor = false
        config.ignoreShadows = false
        config.dynamicRange = .sdr
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        if let area { config.sourceRect = area }
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw CocoaError(.featureUnsupported) }
        return image
    }

    nonisolated static func pixels(_ points: CGSize, _ filter: SCContentFilter) -> CGSize {
        let scale = CGFloat(filter.pointPixelScale)
        return CGSize(width: (points.width * scale).rounded(), height: (points.height * scale).rounded())
    }

    /// Every display at the same time, each one handed over the moment it is
    /// there, in the colors of its display.
    nonisolated static func stills(
        hidesDesktopFiles: Bool, documents: Set<CGWindowID>, each: @escaping @Sendable (CGDirectDisplayID, Result<CGImage, Error>) async -> Void
    ) async throws {
        let content = try await shareableContent()
        await withTaskGroup(of: Void.self) { group in
            for display in content.displays {
                let filter = filter(display, in: content, video: false, hidesDesktopFiles: hidesDesktopFiles, documents: documents)
                let size = pixels(CGSize(width: display.width, height: display.height), filter), id = display.displayID
                group.addTask {
                    do {
                        await each(id, .success(try await rawStill(filter, pixels: size)))
                    } catch {
                        await each(id, .failure(error))
                    }
                }
            }
        }
    }

    /// A few pixels of the live screen, for the magnifier.
    static func live(_ id: CGDirectDisplayID, area: CGRect, pixels: CGSize, hidesDesktopFiles: Bool) async throws -> CGImage? {
        let content = try await shareableContent()
        guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        return try await still(filter(display, in: content, video: false, hidesDesktopFiles: hidesDesktopFiles), area: area, pixels: pixels)
    }

    /// Holds on to the whole still: `finished` makes a picture of its own.
    /// `area` is in points from the top left.
    nonisolated static func piece(of still: CGImage, area: CGRect?, points: CGSize) -> CGImage? {
        guard let area else { return still }
        let scale = CGFloat(still.width) / points.width
        return still.cropping(to: CGRect(
            x: (area.minX * scale).rounded(), y: (area.minY * scale).rounded(),
            width: (area.width * scale).rounded(), height: (area.height * scale).rounded()
        ))
    }

    /// Captura's own windows (selection overlays, HUDs, the menu bar panel)
    /// should never appear in a capture.
    nonisolated static func ownApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        guard let bundleID = Bundle.main.bundleIdentifier else { return [] }
        return content.applications.filter { $0.bundleIdentifier == bundleID }
    }

    nonisolated private static func applyRoundedCorners(to image: CGImage, pixelRadius: CGFloat) -> CGImage? {
        let width = image.width
        let height = image.height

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

    nonisolated private static func applyShadowBackdrop(to image: CGImage, pointPadding: CGFloat, pixelScale: CGFloat) -> CGImage? {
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
