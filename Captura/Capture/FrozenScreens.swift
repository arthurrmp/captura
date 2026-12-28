import AppKit
import ScreenCaptureKit

/// Every screen as it was when the shortcut was pressed: what people saw is
/// what they get, also when a video plays on.
///
/// The pictures keep the color profile of their display, so that laying them
/// over the screen changes nothing. When one is late or cannot be made, that
/// screen stays live.
@MainActor
final class FrozenScreens {
    /// Later than this the screen may look different: a jump would show.
    nonisolated static let patience = 0.5

    private(set) var stills: [CGDirectDisplayID: CGImage] = [:]
    /// The mouse pointer at that moment, when it should be in the picture. The stills are
    /// without it, for the colors and the text in them.
    let pointer: ScreenPointer?
    var onStill: ((CGDirectDisplayID, CGImage) -> Void)?
    private var isReleased = false

    #if DEBUG
    /// For pictures of the overlay, which must not show the real screen.
    static var testStill: CGImage?
    #endif

    init(hidesDesktopFiles: Bool, pointer: ScreenPointer? = nil) {
        self.pointer = pointer
        let started = CACurrentMediaTime(), documents = CaptureService.documentWindows()
        #if DEBUG
        if let still = Self.testStill {
            Task { for screen in NSScreen.screens { self.add(screen.displayID, still, started) } }
            return
        }
        #endif
        // Not on the main thread, which is busy with showing the overlay.
        Task.detached(priority: .userInitiated) {
            do {
                try await CaptureService.stills(hidesDesktopFiles: hidesDesktopFiles, documents: documents) { [weak self] id, still in
                    guard let still = try? still.get(), !Self.isBlack(still) else { return }
                    await self?.add(id, still, started)
                }
            } catch {
                AppState.debugLog("The screen stays live: \(error)")
            }
        }
    }

    private func add(_ id: CGDirectDisplayID, _ still: CGImage, _ started: CFTimeInterval) {
        let time = CACurrentMediaTime() - started
        AppState.debugLog("still of display \(id) after \(Int(time * 1000)) ms")
        guard !isReleased, time < Self.patience else { return }
        stills[id] = still
        onStill?(id, still)
    }

    /// Each still is tens of megabytes.
    func release() {
        isReleased = true
        onStill = nil
        stills.removeAll()
    }

    /// A few pixels of a still, black where the screen ends.
    nonisolated static func pixels(of still: CGImage, _ area: CGRect) -> CGImage? {
        let area = CGRect(x: area.minX.rounded(), y: area.minY.rounded(), width: area.width.rounded(), height: area.height.rounded())
        let inside = area.intersection(CGRect(x: 0, y: 0, width: still.width, height: still.height))
        guard let piece = still.cropping(to: inside), let context = CGContext(
            data: nil, width: Int(area.width), height: Int(area.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .none
        context.draw(piece, in: CGRect(x: inside.minX - area.minX, y: area.maxY - inside.maxY, width: inside.width, height: inside.height))
        return context.makeImage()
    }

    /// Protected video comes back black. Then the live screen is better.
    /// Looks at a few small places: reading all of it takes 50 ms.
    nonisolated static func isBlack(_ image: CGImage) -> Bool {
        let steps = 8, side = 4
        for index in 0..<steps * steps {
            let x = (index % steps * 2 + 1) * image.width / (steps * 2), y = (index / steps * 2 + 1) * image.height / (steps * 2)
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            guard let piece = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)), let context = CGContext(
                data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: image.colorSpace ?? ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.draw(piece, in: CGRect(x: 0, y: 0, width: side, height: side))
            if bytes.enumerated().contains(where: { $0.offset % 4 < 3 && $0.element > 2 }) { return false }
        }
        return true
    }
}

/// One still, right under the overlay. A window of its own, so that the bar of
/// a running recording stays visible above it.
final class StillWindow: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        // See-through until the picture is there: never a black screen.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .never
        contentView = view
    }

    /// People see what will be in the picture.
    func show(_ pointer: ScreenPointer?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.contents = pointer?.image
        if let pointer { mark.frame = pointer.frame.offsetBy(dx: -frame.minX, dy: -frame.minY) }
        if mark.superlayer == nil { contentView?.layer?.addSublayer(mark) }
        CATransaction.commit()
    }

    private let mark = CALayer()

    func show(_ still: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layer?.contentsScale = backingScaleFactor
        contentView?.layer?.contents = still
        CATransaction.commit()
        orderFrontRegardless()
    }

    func remove() {
        orderOut(nil)
        contentView?.layer?.contents = nil
    }
}
