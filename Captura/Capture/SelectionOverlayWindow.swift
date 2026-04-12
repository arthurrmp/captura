import AppKit

final class KeyableOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class SelectionOverlayWindow {
    private var windows: [NSWindow] = []
    private var overlayViews: [SelectionOverlayView] = []
    private let completion: (CGRect?, CGDirectDisplayID) -> Void

    init(completion: @escaping (CGRect?, CGDirectDisplayID) -> Void) {
        self.completion = completion
    }

    func beginSelection() {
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
            overlayView.onSelection = { [weak self] rect in
                guard let self else { return }
                let displayID = screen.displayID
                // Convert from screen coordinates to display coordinates
                let flippedY = screen.frame.maxY - rect.maxY
                let captureRect = CGRect(
                    x: rect.origin.x - screen.frame.origin.x,
                    y: flippedY - screen.frame.origin.y,
                    width: rect.width,
                    height: rect.height
                )
                self.completion(captureRect, displayID)
            }
            overlayView.onCancel = { [weak self] in
                self?.completion(nil, 0)
            }

            window.contentView = overlayView
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
            overlayViews.append(overlayView)
        }

        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
    }

    func close() {
        NSCursor.pop()
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
        overlayViews.removeAll()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? 0
    }
}
