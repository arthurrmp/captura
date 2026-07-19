import AppKit

/// Click-to-capture overlay for "Screen" mode reached via the mode picker.
/// Selecting the mode must never take the shot itself (Tab-cycling through
/// modes would fire captures); instead each display dims and a click captures
/// the clicked one, mirroring the system screenshot bar's screen mode.
final class ScreenPickerOverlay {
    private var windows: [NSWindow] = []
    private let completion: (NSScreen?) -> Void

    init(completion: @escaping (NSScreen?) -> Void) {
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

            let view = ScreenPickView(frame: screen.frame, screen: screen)
            view.onSelect = { [weak self] screen in
                self?.completion(screen)
            }
            view.onCancel = { [weak self] in
                self?.completion(nil)
            }
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }
        NSCursor.pointingHand.push()
    }

    func close() {
        NSCursor.pop()
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
    }
}

private final class ScreenPickView: NSView {
    var onSelect: ((NSScreen) -> Void)?
    var onCancel: (() -> Void)?

    private let screen: NSScreen
    private var hovered = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: NSRect, screen: NSScreen) {
        self.screen = screen
        super.init(frame: frame)

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        // Seed from the current pointer so the display under the cursor is
        // highlighted the instant the overlay opens, before any mouse move.
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            hovered = bounds.contains(point)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(hovered ? 0.18 : 0.3).setFill()
        bounds.fill()

        guard hovered else { return }

        // Inset and rounded so the ring reads as a deliberate selection card
        // and clears the physical corner curvature of built-in displays
        // (notched panels have visibly rounded glass; externals get a
        // gentler radius).
        let inset: CGFloat = 8
        let radius: CGFloat = screen.safeAreaInsets.top > 0 ? 24 : 12
        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset),
            xRadius: radius,
            yRadius: radius
        )
        border.lineWidth = 4
        border.stroke()

        let text = "Click to capture this screen"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let labelRect = NSRect(
            x: bounds.midX - size.width / 2 - 14,
            y: bounds.midY - size.height / 2 - 6,
            width: size.width + 28,
            height: size.height + 12
        )
        let bg = NSBezierPath(roundedRect: labelRect, xRadius: labelRect.height / 2, yRadius: labelRect.height / 2)
        NSColor.black.withAlphaComponent(0.55).setFill()
        bg.fill()
        (text as NSString).draw(
            at: NSPoint(x: labelRect.origin.x + 14, y: labelRect.origin.y + 6),
            withAttributes: attrs
        )
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        // Non-activating overlay: cursor rects aren't honored while another
        // app stays active; re-assert on every move.
        NSCursor.pointingHand.set()
        if !hovered {
            hovered = true
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(screen)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
        }
    }
}
