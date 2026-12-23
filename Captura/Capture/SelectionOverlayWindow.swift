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

final class SelectionOverlayWindow {
    private var windows: [NSWindow] = []
    private var overlayViews: [SelectionOverlayView] = []
    private let completion: (SelectedRegion?) -> Void
    private let cursor: NSCursor
    /// Set for recordings: a click picks a window, Return a whole screen.
    private let onPick: ((RecordingTarget) -> Void)?

    init(
        cursor: NSCursor = .capture,
        onPick: ((RecordingTarget) -> Void)? = nil,
        completion: @escaping (SelectedRegion?) -> Void
    ) {
        self.cursor = cursor
        self.onPick = onPick
        self.completion = completion
    }

    /// Normal windows of other apps, front to back, in global coordinates
    /// with a top-left origin.
    private static func visibleWindows() -> [(id: CGWindowID, name: String, frame: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  info[kCGWindowLayer as String] as? Int == 0,
                  info[kCGWindowOwnerPID as String] as? pid_t != own,
                  let bounds = info[kCGWindowBounds as String],
                  let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary),
                  frame.width > 50, frame.height > 50 else { return nil }
            return (id, info[kCGWindowOwnerName as String] as? String ?? "", frame)
        }
    }

    func beginSelection() {
        let candidates = onPick == nil ? [] : Self.visibleWindows()
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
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
            window.backgroundColor = .clear
            window.ignoresMouseEvents = false
            window.acceptsMouseMovedEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let overlayView = SelectionOverlayView(frame: screen.frame)
            overlayView.cursor = cursor
            overlayView.onSelection = { [weak self] rect in
                self?.completion(SelectedRegion(localRect: rect, on: screen))
            }
            overlayView.onCancel = { [weak self] in
                self?.completion(nil)
            }
            if let onPick {
                overlayView.hint = [
                    .text("Drag over an area or click a window"), .key("return"), .text("whole screen"), .key("esc"), .text("cancel"),
                ]
                overlayView.clickableWindows = candidates.map { window in
                    .init(id: window.id, name: window.name, rect: NSRect(
                        x: window.frame.minX - screen.frame.minX,
                        y: primaryTop - window.frame.maxY - screen.frame.minY,
                        width: window.frame.width, height: window.frame.height
                    ))
                }
                overlayView.onWindow = { onPick(.window($0)) }
                overlayView.onWholeScreen = {
                    // The overlay with keyboard focus is not always the one
                    // the pointer is on.
                    let mouse = NSEvent.mouseLocation
                    let target = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? screen
                    onPick(.screen(target.displayID))
                }
            }

            window.contentView = overlayView
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
            overlayViews.append(overlayView)
        }

        cursor.push()
    }

    /// The overlay view hosting a bar-initiated drag; the drag stays bound to
    /// the screen it began on, like a native drag would.
    private weak var externalDragView: SelectionOverlayView?

    /// Drives a selection drag from global mouse coordinates (see
    /// `CaptureService.driveSelectionDrag`).
    func driveDrag(_ phase: SelectionDragPhase, at globalPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        if phase == .began {
            externalDragView = overlayViews.first { view in
                guard let frame = view.window?.frame else { return false }
                return NSMouseInRect(globalPoint, frame, false)
            }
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
        NSCursor.pop()
        let closing = windows
        windows.removeAll()
        overlayViews.removeAll()

        for window in closing {
            window.ignoresMouseEvents = true
        }
        let delay: TimeInterval = afterFlash ? 0.38 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            for window in closing {
                window.orderOut(nil)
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
