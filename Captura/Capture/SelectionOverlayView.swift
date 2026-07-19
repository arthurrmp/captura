import AppKit
import QuartzCore

final class SelectionOverlayView: NSView {
    var onSelection: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var cursor: NSCursor = .capture

    private var startPoint: NSPoint?
    private var lastDragPoint: NSPoint?
    private var currentRect: NSRect?
    private var mouseLocation: NSPoint?
    private var optionAnchor: NSPoint?

    private var displayLink: CADisplayLink?
    private var animationStartRect: NSRect?
    private var animationStartTime: CFTimeInterval?
    private var animationTargetRect: NSRect?
    private let animationDuration: CFTimeInterval = 0.12

    // Post-selection capture flash
    private var flashRect: NSRect?
    private var flashStart: CFTimeInterval?
    private var flashTimer: Timer?
    private let flashDuration: CFTimeInterval = 0.32
    private var selectionLocked = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)

        // Seed from the current pointer so the crosshair lines and cursor
        // appear the instant the overlay opens, before any mouse move.
        if let window {
            mouseLocation = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            window.invalidateCursorRects(for: self)
            needsDisplay = true
        }

        if let trackingArea = trackingAreas.first {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func draw(_ dirtyRect: NSRect) {
        if selectionLocked {
            drawFlash()
            return
        }

        NSColor.black.withAlphaComponent(0.3).setFill()
        bounds.fill()

        guard let rect = currentRect else {
            drawCrosshair()
            drawHint()
            return
        }

        NSColor.clear.setFill()
        rect.fill(using: .copy)

        NSColor.white.setStroke()
        let border = NSBezierPath(rect: rect)
        border.lineWidth = 1
        border.stroke()

        drawDimensions(for: rect)
        drawSelectionGuides(for: rect)
    }

    private func drawFlash() {
        guard let rect = flashRect, let start = flashStart else { return }
        let t = CGFloat(min(1, (CACurrentMediaTime() - start) / flashDuration))
        let easeOut = 1 - pow(1 - t, 3)

        // The surrounding dim dissolves together with the flash, so the
        // screen returns to normal instead of fighting a dark frame.
        NSColor.black.withAlphaComponent(0.3 * (1 - easeOut)).setFill()
        bounds.fill()
        NSColor.clear.setFill()
        rect.fill(using: .copy)

        // Brief bright pop inside the capture, gone within the first 40%.
        let pop = max(0, 1 - t / 0.4)
        if pop > 0 {
            NSColor.white.withAlphaComponent(0.5 * pop * pop).setFill()
            rect.fill()
        }

        // Hairline ring rippling outward from the selection edge.
        let expansion = 12 * easeOut
        let ripple = rect.insetBy(dx: -expansion, dy: -expansion)
        let ring = NSBezierPath(
            roundedRect: ripple,
            xRadius: 2 + expansion / 2,
            yRadius: 2 + expansion / 2
        )
        ring.lineWidth = 1.5
        NSColor.white.withAlphaComponent(0.9 * pow(1 - t, 2)).setStroke()
        ring.stroke()
    }

    private func drawHint() {
        guard mouseLocation != nil, startPoint == nil else { return }
        let text = "Drag to select an area  ·  Tab switches mode  ·  Esc to cancel"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.9),
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let labelRect = NSRect(
            x: bounds.midX - size.width / 2 - 14,
            y: bounds.maxY - 96,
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

    private func beginFlash(for rect: NSRect) {
        selectionLocked = true
        Haptics.tap()
        flashRect = rect
        flashStart = CACurrentMediaTime()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            needsDisplay = true
            if let start = flashStart, CACurrentMediaTime() - start > flashDuration {
                timer.invalidate()
                flashTimer = nil
            }
        }
        needsDisplay = true
    }

    private func drawCrosshair() {
        guard let mouse = mouseLocation else { return }

        NSColor.white.withAlphaComponent(0.5).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 0.5

        // Horizontal line
        path.move(to: NSPoint(x: bounds.minX, y: mouse.y))
        path.line(to: NSPoint(x: bounds.maxX, y: mouse.y))

        // Vertical line
        path.move(to: NSPoint(x: mouse.x, y: bounds.minY))
        path.line(to: NSPoint(x: mouse.x, y: bounds.maxY))

        path.stroke()
    }

    private func drawSelectionGuides(for rect: NSRect) {
        NSColor.white.withAlphaComponent(0.3).setStroke()
        let dashes: [CGFloat] = [4, 4]
        let path = NSBezierPath()
        path.lineWidth = 0.5
        path.setLineDash(dashes, count: 2, phase: 0)

        // Extend edges of selection to screen edges
        path.move(to: NSPoint(x: rect.minX, y: bounds.minY))
        path.line(to: NSPoint(x: rect.minX, y: bounds.maxY))
        path.move(to: NSPoint(x: rect.maxX, y: bounds.minY))
        path.line(to: NSPoint(x: rect.maxX, y: bounds.maxY))
        path.move(to: NSPoint(x: bounds.minX, y: rect.minY))
        path.line(to: NSPoint(x: bounds.maxX, y: rect.minY))
        path.move(to: NSPoint(x: bounds.minX, y: rect.maxY))
        path.line(to: NSPoint(x: bounds.maxX, y: rect.maxY))

        path.stroke()
    }

    private func drawDimensions(for rect: NSRect) {
        let text = "\(Int(rect.width)) \u{00D7} \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)

        let labelRect = NSRect(
            x: rect.midX - size.width / 2 - 6,
            y: rect.minY - size.height - 10,
            width: size.width + 12,
            height: size.height + 4
        )

        let bg = NSBezierPath(roundedRect: labelRect, xRadius: 4, yRadius: 4)
        NSColor.black.withAlphaComponent(0.7).setFill()
        bg.fill()

        let textPoint = NSPoint(x: labelRect.origin.x + 6, y: labelRect.origin.y + 2)
        (text as NSString).draw(at: textPoint, withAttributes: attrs)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !selectionLocked else { return }
        mouseLocation = convert(event.locationInWindow, from: nil)
        // The overlay panel is non-activating, so Captura stays inactive and
        // cursor rects aren't honored; re-assert the reticle on every move.
        cursor.set()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard !selectionLocked else { return }
        beginDrag(at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !selectionLocked else { return }
        continueDrag(to: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    /// A selection drag that started on the mode picker bar: AppKit delivers
    /// those events to the bar's panel, so the picker forwards them here.
    func externalDrag(_ phase: SelectionDragPhase, at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard !selectionLocked else { return }
        switch phase {
        case .began: beginDrag(at: point, modifiers: modifiers)
        case .moved: continueDrag(to: point, modifiers: modifiers)
        case .ended: finishDrag()
        }
    }

    private func beginDrag(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        startPoint = point
        lastDragPoint = point
        currentRect = nil
        optionAnchor = nil
        updateOptionAnchor(modifiers: modifiers)
    }

    private func continueDrag(to current: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard let start = startPoint else { return }
        lastDragPoint = current
        updateOptionAnchor(modifiers: modifiers)
        let target = selectionRect(from: start, to: current, modifiers: modifiers)
        animationTargetRect = target
        if animationStartTime == nil {
            currentRect = target
        }
        mouseLocation = current
        needsDisplay = true
    }

    override func flagsChanged(with event: NSEvent) {
        guard let current = lastDragPoint else { return }
        let wasOptionHeld = optionAnchor != nil
        updateOptionAnchor(modifiers: event.modifierFlags)
        let isOptionHeld = optionAnchor != nil

        if wasOptionHeld && !isOptionHeld {
            // Freeze rect on option release, startPoint has been moved to
            // the opposite corner so subsequent mouse movement stays seamless.
            needsDisplay = true
            return
        }

        guard let start = startPoint else { return }
        let target = selectionRect(from: start, to: current, modifiers: event.modifierFlags)
        beginAnimation(to: target)
    }

    private func beginAnimation(to target: NSRect) {
        animationTargetRect = target
        animationStartRect = currentRect ?? target
        animationStartTime = CACurrentMediaTime()
        if displayLink == nil {
            let link = displayLink(target: self, selector: #selector(animationTick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        needsDisplay = true
    }

    private func stopAnimation() {
        displayLink?.invalidate()
        displayLink = nil
        animationStartRect = nil
        animationStartTime = nil
    }

    @objc private func animationTick() {
        guard let startRect = animationStartRect,
              let startTime = animationStartTime,
              let target = animationTargetRect else {
            stopAnimation()
            return
        }
        let elapsed = CACurrentMediaTime() - startTime
        let t = min(1, elapsed / animationDuration)
        let eased = 1 - pow(1 - t, 3) // ease out cubic
        currentRect = NSRect(
            x: startRect.origin.x + (target.origin.x - startRect.origin.x) * eased,
            y: startRect.origin.y + (target.origin.y - startRect.origin.y) * eased,
            width: startRect.width + (target.width - startRect.width) * eased,
            height: startRect.height + (target.height - startRect.height) * eased
        )
        needsDisplay = true
        if t >= 1 {
            currentRect = target
            stopAnimation()
        }
    }

    private func updateOptionAnchor(modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.option) {
            if optionAnchor == nil {
                if let rect = currentRect {
                    optionAnchor = NSPoint(x: rect.midX, y: rect.midY)
                } else {
                    optionAnchor = startPoint
                }
            }
            return
        }

        if let anchor = optionAnchor, let current = lastDragPoint {
            startPoint = NSPoint(x: 2 * anchor.x - current.x, y: 2 * anchor.y - current.y)
        }
        optionAnchor = nil
    }

    private func selectionRect(
        from start: NSPoint,
        to current: NSPoint,
        modifiers: NSEvent.ModifierFlags
    ) -> NSRect {
        if modifiers.contains(.option), let anchor = optionAnchor {
            var dx = current.x - anchor.x
            var dy = current.y - anchor.y

            if modifiers.contains(.shift) {
                let side = max(abs(dx), abs(dy))
                dx = dx < 0 ? -side : side
                dy = dy < 0 ? -side : side
            }

            return NSRect(
                x: anchor.x - abs(dx),
                y: anchor.y - abs(dy),
                width: abs(dx) * 2,
                height: abs(dy) * 2
            )
        }

        var dx = current.x - start.x
        var dy = current.y - start.y

        if modifiers.contains(.shift) {
            let side = max(abs(dx), abs(dy))
            dx = dx < 0 ? -side : side
            dy = dy < 0 ? -side : side
        }

        return NSRect(
            x: min(start.x, start.x + dx),
            y: min(start.y, start.y + dy),
            width: abs(dx),
            height: abs(dy)
        )
    }

    override func mouseUp(with event: NSEvent) {
        guard !selectionLocked else { return }
        finishDrag()
    }

    private func finishDrag() {
        defer {
            startPoint = nil
            lastDragPoint = nil
            optionAnchor = nil
            stopAnimation()
        }
        let finalRect = animationTargetRect ?? currentRect
        guard let rect = finalRect, rect.width > 2, rect.height > 2 else {
            currentRect = nil
            animationTargetRect = nil
            needsDisplay = true
            return
        }
        beginFlash(for: rect)
        onSelection?(rect)
    }

    override func keyDown(with event: NSEvent) {
        // Once the selection is locked the completion has fired; Esc during
        // the flash would deliver a second, cancelling callback.
        guard !selectionLocked else { return }
        if event.keyCode == 53 { // Escape
            onCancel?()
        }
    }
}
