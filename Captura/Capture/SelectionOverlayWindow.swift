import AppKit

/// A borderless panel that takes keyboard focus (Esc, arrows) WITHOUT
/// activating Captura. Activating would deactivate the app being captured,
/// which both dismisses transient UI there (fullscreen media viewers, menus)
/// and leaves focus stranded on Captura after clipboard-only flows like OCR.
final class KeyableOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style.union(.nonactivatingPanel), backing: backing, defer: flag)
        // Panels default to hiding when the app deactivates; the overlay's
        // whole point is to live while another app stays active.
        hidesOnDeactivate = false
    }
}

@MainActor
final class SelectionOverlayWindow {
    /// What covers one screen: the still, when there is one, and the overlay.
    private struct Pane {
        let displayID: CGDirectDisplayID
        let window: NSWindow
        let view: SelectionOverlayView
        var still: StillWindow?
    }

    private var panes: [Pane] = []
    private let completion: (CaptureChoice?) -> Void
    private let cursor: NSCursor
    /// False when only an area makes sense: a scrolling page, or text.
    private let areaOnly: Bool
    private let again: ShortcutAgain?
    private var frozen: FrozenScreens?
    private let hidesDesktopFiles: Bool

    /// The desktop or the displays (true) are not the ones this was opened on.
    var onScreensChanged: ((Bool) -> Void)?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(
        cursor: NSCursor = .capture,
        areaOnly: Bool,
        again: ShortcutAgain? = nil,
        frozen: FrozenScreens? = nil,
        hidesDesktopFiles: Bool = false,
        completion: @escaping (CaptureChoice?) -> Void
    ) {
        self.cursor = cursor
        self.areaOnly = areaOnly
        self.again = again
        self.frozen = frozen
        self.hidesDesktopFiles = hidesDesktopFiles
        self.completion = completion
    }

    /// `previous` is the overlay of the mode before this one. Its windows stay
    /// and only get new content, so the screen does not flash.
    func beginSelection(replacing previous: SelectionOverlayWindow? = nil) {
        // Read now, also for the name of the picture: after a delay another
        // app can be in front.
        let candidates = areaOnly ? [] : ScreenWindow.visible()
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        for screen in NSScreen.screens {
            let id = screen.displayID
            let old = previous?.takePane(id, screen.frame)
            let window = old?.window ?? Self.makeWindow(screen)

            let overlayView = SelectionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            overlayView.cursor = cursor
            overlayView.paintsPointer = old != nil
            overlayView.onSelection = { [weak self] rect in
                let region = SelectedRegion(localRect: rect, on: screen)
                self?.choose(.region(region), on: id, source: ScreenWindow.app(over: region, in: candidates))
            }
            overlayView.onCancel = { [weak self] in self?.end(nil) }

            if !areaOnly {
                overlayView.clickableWindows = candidates.map { window in
                    .init(id: window.id, rect: NSRect(
                        x: window.frame.minX - screen.frame.minX,
                        y: primaryTop - window.frame.maxY - screen.frame.minY,
                        width: window.frame.width, height: window.frame.height
                    ))
                }
                overlayView.onWindow = { [weak self] picked, flipsShadow in
                    // Always live and by itself: in the still, other windows
                    // can cover it.
                    self?.end(CaptureChoice(target: .window(picked), source: candidates.first { $0.id == picked }?.app, flipsShadow: flipsShadow))
                }
                overlayView.onWholeScreen = { [weak self] in self?.choose(.screen(id), on: id) }
            }
            overlayView.keyView = { [weak self] in self?.viewForKeys }
            overlayView.magnify = { [weak self] point, count, done in self?.magnify(point, on: screen, count: count, done) }
            overlayView.showMessage(again)

            window.contentView = overlayView
            window.makeKeyAndOrderFront(nil)
            var pane = Pane(displayID: id, window: window, view: overlayView, still: old?.still)
            if frozen == nil {
                pane.still?.remove()
                pane.still = nil
            }
            panes.append(pane)
        }
        previous?.close()
        (CaptureModePicker.covers(NSEvent.mouseLocation) ? .arrow : previous == nil ? cursor : .nothing).push()
        // On the screen now, not after the bar with the modes is made.
        for pane in panes { pane.window.displayIfNeeded() }
        CATransaction.flush()

        for (id, still) in frozen?.stills ?? [:] { freeze(id, still) }
        frozen?.onStill = { [weak self] in self?.freeze($0, $1) }
        observeScreens()
        // When the bar with the modes is there too.
        DispatchQueue.main.async { [weak self] in self?.panes.forEach { $0.view.takePointer() } }
    }

    static func makeWindow(_ screen: NSScreen) -> NSWindow {
        // Without naming the screen: then the place would count from its
        // corner, and the window would miss every display but the first.
        let window = KeyableOverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return window
    }

    // MARK: - The frozen screen

    private func freeze(_ id: CGDirectDisplayID, _ still: CGImage) {
        guard let index = panes.firstIndex(where: { $0.displayID == id }), panes[index].still == nil,
              let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        let window = StillWindow(screen: screen)
        window.show(still)
        panes[index].still = window
    }

    /// Back to the live screen.
    func unfreeze() {
        frozen?.release()
        frozen = nil
        for index in panes.indices {
            panes[index].still?.remove()
            panes[index].still = nil
        }
    }

    /// For the next mode, when it needs a still too: the same moment.
    func handOverStills() -> FrozenScreens? {
        defer { frozen = nil }
        return frozen
    }

    private func takePane(_ id: CGDirectDisplayID, _ frame: NSRect) -> Pane? {
        panes.firstIndex { $0.displayID == id && $0.window.frame == frame }.map { panes.remove(at: $0) }
    }

    private func choose(_ target: CaptureTarget, on id: CGDirectDisplayID, source: String? = nil) {
        end(CaptureChoice(target: target, still: frozen?.stills[id], source: source))
    }

    private func end(_ choice: CaptureChoice?) { completion(choice) }

    // MARK: - A changed screen

    private func observeScreens() {
        let screens = Self.screens()
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onScreensChanged?(false) }
        }))
        observers.append((.default, NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Also comes when only the Dock moves.
            MainActor.assumeIsolated { if Self.screens() != screens { self?.onScreensChanged?(true) } }
        }))
    }

    private static func screens() -> [String] {
        NSScreen.screens.map { "\($0.displayID) \($0.frame) \($0.backingScaleFactor)" }
    }

    // MARK: - Mouse and keys

    private var paneUnderPointer: Pane? {
        let mouse = NSEvent.mouseLocation
        return panes.first { NSMouseInRect(mouse, $0.window.frame, false) }
    }

    /// Only one screen has the keyboard, and it is not always the one with
    /// the pointer.
    private var viewForKeys: SelectionOverlayView? { panes.first { $0.view.isDragging }?.view ?? paneUnderPointer?.view }

    /// Not in the middle of a drag, on any screen: that is an area.
    func pickWholeScreen() {
        guard !panes.contains(where: \.view.isDragging) else { return }
        (paneUnderPointer ?? panes.first)?.view.pickWholeScreen()
    }

    /// The whole screen with the pointer, as it stands still. Nil when it is
    /// live.
    var frozenScreen: CaptureChoice? {
        guard let id = (paneUnderPointer ?? panes.first)?.displayID, let still = frozen?.stills[id] else { return nil }
        return CaptureChoice(target: .screen(id), still: still)
    }

    /// `count` pixels on each side around `point`, for the magnifier: from the
    /// still, or from the live screen while there is none.
    private func magnify(_ point: NSPoint, on screen: NSScreen, count: Int, _ done: @escaping (CGImage?) -> Void) {
        let scale = screen.backingScaleFactor, side = CGFloat(count) / scale
        let area = CGRect(x: point.x - side / 2, y: screen.frame.height - point.y - side / 2, width: side, height: side)
        if let still = frozen?.stills[screen.displayID] {
            return done(FrozenScreens.pixels(of: still, area.applying(.init(scaleX: scale, y: scale))))
        }
        let hides = hidesDesktopFiles
        Task {
            done(try? await CaptureService.live(
                screen.displayID, area: area, pixels: CGSize(width: count, height: count), hidesDesktopFiles: hides
            ))
        }
    }

    /// The overlay view hosting a bar-initiated drag; the drag stays bound to
    /// the screen it began on, like a native drag would.
    private weak var externalDragView: SelectionOverlayView?

    /// Drives a selection drag from global mouse coordinates (see
    /// `CaptureService.driveSelectionDrag`).
    func driveDrag(_ phase: SelectionDragPhase, at globalPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        if phase == .began {
            externalDragView = panes.first { NSMouseInRect(globalPoint, $0.window.frame, false) }?.view
        }
        guard let view = externalDragView, let window = view.window else { return }
        let local = NSPoint(
            x: globalPoint.x - window.frame.origin.x,
            y: globalPoint.y - window.frame.origin.y
        )
        view.externalDrag(phase, at: local, modifiers: modifiers)
        if phase == .ended {
            externalDragView = nil
        }
    }

    /// Closes the overlay. With `afterFlash`, the windows linger briefly so the
    /// capture flash can play (the capture itself excludes Captura's windows).
    func close(afterFlash: Bool = false) {
        for pane in panes { pane.view.stop() }
        NSCursor.pop()
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        frozen?.release()
        frozen = nil
        let closing = panes
        panes.removeAll()

        for pane in closing {
            pane.window.ignoresMouseEvents = true
            guard afterFlash, let still = pane.still else { continue }
            // Back to the live screen together with the light.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = SelectionOverlayView.flashDuration
                still.animator().alphaValue = 0
            }
        }
        let delay: TimeInterval = afterFlash ? SelectionOverlayView.flashDuration + 0.06 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            for pane in closing {
                pane.window.orderOut(nil)
                pane.still?.remove()
            }
        }
    }
}

/// Phases of a selection drag driven from outside the overlay's own event
/// stream (a drag that started on the mode picker bar).
enum SelectionDragPhase {
    case began, moved, ended
}

extension NSCursor {
    /// For a place where Captura draws the pointer itself.
    static let nothing = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true }, hotSpot: .zero)

    /// Hairline reticle, Apple-style: black core with a soft white halo
    /// (never blends with the white selection border), open center, and a
    /// pinpoint center dot. The OCR variant adds a small "T" badge.
    private static func captureReticle(badge: String?) -> NSCursor {
        let size = NSSize(width: 26, height: 26)
        let image = NSImage(size: size, flipped: false) { _ in
            func arms(_ color: NSColor, _ width: CGFloat) {
                let path = NSBezierPath()
                path.lineWidth = width
                path.lineCapStyle = .round
                path.move(to: NSPoint(x: 1, y: 13)); path.line(to: NSPoint(x: 9, y: 13))
                path.move(to: NSPoint(x: 17, y: 13)); path.line(to: NSPoint(x: 25, y: 13))
                path.move(to: NSPoint(x: 13, y: 1)); path.line(to: NSPoint(x: 13, y: 9))
                path.move(to: NSPoint(x: 13, y: 17)); path.line(to: NSPoint(x: 13, y: 25))
                color.setStroke()
                path.stroke()
            }
            arms(NSColor.white.withAlphaComponent(0.95), 3.4)
            arms(NSColor.black.withAlphaComponent(0.92), 1.3)

            // Pinpoint center.
            NSColor.white.withAlphaComponent(0.95).setFill()
            NSBezierPath(ovalIn: NSRect(x: 11, y: 11, width: 4, height: 4)).fill()
            NSColor.black.withAlphaComponent(0.92).setFill()
            NSBezierPath(ovalIn: NSRect(x: 12, y: 12, width: 2, height: 2)).fill()

            if let badge {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.boldSystemFont(ofSize: 11),
                    .foregroundColor: NSColor.white,
                    .strokeColor: NSColor.black,
                    .strokeWidth: -3.5,
                ]
                (badge as NSString).draw(at: NSPoint(x: 17, y: 0), withAttributes: attrs)
            }
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 13, y: 13))
    }

    /// Pixel-capture cursor (area, scroll, timed).
    static let capture: NSCursor = captureReticle(badge: nil)

    /// OCR capture cursor: same reticle plus a "T" badge.
    static let textCapture: NSCursor = captureReticle(badge: "T")
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? 0
    }
}
