import AppKit
import QuartzCore
import SwiftUI

final class SelectionOverlayView: NSView {
    var onSelection: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var cursor: NSCursor = .capture

    /// A click picks a window, and the button in the message the whole
    /// screen. Both stay nil when only an area makes sense.
    struct ClickableWindow {
        let id: CGWindowID
        /// In this view's coordinates.
        let rect: NSRect
    }
    /// Front to back.
    var clickableWindows: [ClickableWindow] = []
    var onWindow: ((CGWindowID) -> Void)?
    var onWholeScreen: (() -> Void)?

    private var message: NSView?
    private var pointsAtWholeScreen = false { didSet { needsDisplay = true } }

    private var isOverMessage: Bool {
        guard let message, !message.isHidden, let mouseLocation else { return false }
        return message.frame.contains(mouseLocation)
    }

    private var hoveredWindow: ClickableWindow? {
        guard onWindow != nil, !isOverMessage, let mouseLocation else { return nil }
        return clickableWindows.first { $0.rect.contains(mouseLocation) }
    }

    /// Where the button went down. `startPoint` can move during a drag.
    private var pressStart: NSPoint?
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

        NSColor.black.withAlphaComponent(pointsAtWholeScreen ? 0.1 : 0.3).setFill()
        bounds.fill()

        guard let rect = currentRect else {
            if pointsAtWholeScreen {
                // Inside the screen, clear of the round corners of the glass.
                OverlayLabel.frame(around: bounds.insetBy(dx: 14, dy: 14), radius: 20)
            } else if !isOverMessage {
                if let window = hoveredWindow { drawWindowHighlight(window) }
                drawCrosshair()
            }
            return
        }

        NSColor.clear.setFill()
        rect.fill(using: .copy)

        drawGuides(for: rect)
        if rect.width > 12, rect.height > 12 {
            OverlayLabel.frame(around: rect)
        } else {
            NSColor.white.setStroke()
            NSBezierPath(rect: rect.insetBy(dx: -0.5, dy: -0.5)).stroke()
        }

        drawDimensions(for: rect)
    }

    private func drawFlash() {
        // No flash rect: a window or screen was picked, just clear the dim.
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

    private func drawWindowHighlight(_ window: ClickableWindow) {
        let shape = NSBezierPath(roundedRect: window.rect, xRadius: 16, yRadius: 16)
        // Not fully clear: a click must still land on this overlay.
        NSGraphicsContext.current?.compositingOperation = .copy
        NSColor.black.withAlphaComponent(0.01).setFill()
        shape.fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        // A window that fills the screen: the frame stays inside the screen.
        OverlayLabel.frame(around: window.rect.intersection(bounds.insetBy(dx: 6, dy: 6)), radius: 16)
    }

    /// Says what the mouse does here, with a button for the whole screen.
    func showMessage(repeatKeys: String? = nil) {
        let wholeScreen: (() -> Void)? = onWholeScreen == nil ? nil : { [weak self] in self?.pickWholeScreen() }
        let view = MessageHost(rootView: OverlayMessage(
            onWholeScreen: wholeScreen, repeatKeys: repeatKeys,
            onPoint: { [weak self] in self?.pointsAtWholeScreen = $0 },
            onCancel: { [weak self] in
                guard let self, !selectionLocked else { return }
                onCancel?()
            }
        ))
        let size = view.fittingSize
        view.frame = NSRect(
            x: (bounds.midX - size.width / 2).rounded(), y: bounds.maxY - 90 - (size.height / 2).rounded(),
            width: size.width, height: size.height
        )
        view.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        addSubview(view)
        message = view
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

    /// The edges, carried on to the sides of the screen: they show what the
    /// area lines up with.
    private func drawGuides(for rect: NSRect) {
        let path = NSBezierPath()
        path.lineWidth = 0.5
        path.setLineDash([4, 4], count: 2, phase: 0)
        let near = rect.insetBy(dx: -8, dy: -8)
        for x in [rect.minX, rect.maxX] {
            path.move(to: NSPoint(x: x, y: near.minY))
            path.line(to: NSPoint(x: x, y: bounds.minY))
            path.move(to: NSPoint(x: x, y: near.maxY))
            path.line(to: NSPoint(x: x, y: bounds.maxY))
        }
        for y in [rect.minY, rect.maxY] {
            path.move(to: NSPoint(x: near.minX, y: y))
            path.line(to: NSPoint(x: bounds.minX, y: y))
            path.move(to: NSPoint(x: near.maxX, y: y))
            path.line(to: NSPoint(x: bounds.maxX, y: y))
        }
        NSColor.white.withAlphaComponent(0.45).setStroke()
        path.stroke()
    }

    private func drawDimensions(for rect: NSRect) {
        OverlayLabel.draw(
            [.text("\(Int(rect.width)) \u{00D7} \(Int(rect.height))")],
            center: NSPoint(x: rect.midX, y: rect.minY - 28), within: bounds
        )
    }

    override func mouseMoved(with event: NSEvent) {
        guard !selectionLocked else { return }
        mouseLocation = convert(event.locationInWindow, from: nil)
        // The overlay panel is non-activating, so Captura stays inactive and
        // cursor rects aren't honored; re-assert the reticle on every move.
        (isOverMessage ? NSCursor.arrow : cursor).set()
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
        case .ended: finishDrag(canClick: false)
        }
    }

    private func beginDrag(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        startPoint = point
        lastDragPoint = point
        mouseLocation = point
        pressStart = point
        currentRect = nil
        animationTargetRect = nil
        optionAnchor = nil
        updateOptionAnchor(modifiers: modifiers)
    }

    private func continueDrag(to current: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard let start = startPoint else { return }
        message?.isHidden = true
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

    private func finishDrag(canClick: Bool = true) {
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
            message?.isHidden = false
            needsDisplay = true
            // A click, not a very thin drag: that picks the window.
            if canClick, let from = pressStart, let to = lastDragPoint, hypot(to.x - from.x, to.y - from.y) < 4,
               let window = hoveredWindow {
                pick { onWindow?(window.id) }
            }
            return
        }
        beginFlash(for: rect)
        onSelection?(rect)
    }

    /// Not in the middle of a drag: that is an area.
    func pickWholeScreen() {
        guard startPoint == nil, let onWholeScreen else { return }
        pick(onWholeScreen)
    }

    private func pick(_ action: () -> Void) {
        guard !selectionLocked else { return }
        selectionLocked = true
        message?.isHidden = true
        needsDisplay = true
        Haptics.tap()
        action()
    }

    override func keyDown(with event: NSEvent) {
        // Once the selection is locked the completion has fired; Esc during
        // the flash would deliver a second, cancelling callback.
        guard !selectionLocked else { return }
        if event.keyCode == 53 { onCancel?() } // Escape
    }
}

private struct OverlayMessage: View {
    /// Nil when only an area makes sense.
    let onWholeScreen: (() -> Void)?
    let repeatKeys: String?
    let onPoint: (Bool) -> Void
    let onCancel: () -> Void
    @State private var isHovered = false
    @State private var isOverCancel = false

    var body: some View {
        HStack(spacing: 0) {
            Text(onWholeScreen == nil ? "Drag over an area" : "Drag an area, click a window, or")
                .font(.system(size: 13, weight: .medium))
            if let onWholeScreen {
                Button(action: onWholeScreen) {
                    HStack(spacing: 8) {
                        Text("Whole screen")
                        if let repeatKeys {
                            Text(repeatKeys).font(.system(size: 12, weight: .medium)).opacity(0.7)
                        }
                    }
                }
                    .buttonStyle(MessageButton(isHovered: isHovered))
                    .onHover {
                        isHovered = $0
                        onPoint($0)
                    }
                    .padding(.leading, 9)
            }
            Button(action: onCancel) {
                HStack(spacing: 6) {
                    Text("esc")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(RoundedRectangle.small.fill(.white.opacity(0.14)))
                    Text("Cancel").font(.system(size: 13, weight: .medium))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isOverCancel ? 1 : 0.8)
            .onHover { isOverCancel = $0 }
            .padding(.leading, 14)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(Capsule().fill(Design.graphite.opacity(0.86)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .padding(2)
        .fixedSize()
    }
}

private struct MessageButton: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isHovered ? Design.graphite : .white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(Capsule().fill(.white.opacity(isHovered ? 1 : 0.24)))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// The overlay on a second screen has no keyboard focus: its first click must
/// count too.
private final class MessageHost: NSHostingView<OverlayMessage> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
