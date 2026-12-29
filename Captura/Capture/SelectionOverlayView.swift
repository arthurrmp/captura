import AppKit
import Carbon.HIToolbox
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
    /// The second value: Option was held.
    var onWindow: ((CGWindowID, Bool) -> Void)?
    var onWholeScreen: (() -> Void)?

    /// Where keys go: the view with the pointer, on any screen.
    var keyView: (() -> SelectionOverlayView?)?
    /// Asks for the pixels around a point: how many on each side, and where
    /// they go when they are there.
    var magnify: ((NSPoint, Int, @escaping (CGImage?) -> Void) -> Void)?

    private let layers = SelectionLayers()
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

    var isDragging: Bool { startPoint != nil }

    /// Less than this is a hand that shakes, not a move.
    private static let shake: CGFloat = 4
    /// The pointer really moved since the button went down: an area, not a click.
    private var hasMoved = false

    /// Shift makes a square, and ten pixels out of one with the arrow keys.
    /// The keys leave the shape as it was: a square only when the mouse drew
    /// it with Shift. Where Shift went down tells the two apart.
    private var shiftPoint: NSPoint?
    private var drewSquare = false

    private func isSquare(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        aim == nil ? modifiers.contains(.shift) : drewSquare
    }

    /// Space is held: the area moves with the pointer and keeps its size.
    private struct Grip {
        let rect: NSRect
        let pointer: NSPoint
        /// The corner that follows the pointer, and the one across.
        let end: NSPoint
        let start: NSPoint
    }
    private var grip: Grip?
    /// From the pointer to the corner it moves. Not zero after the area was
    /// pushed against the edge of the screen.
    private var reach = CGSize.zero

    /// Where the arrow keys put the pointer. It stays there until the mouse
    /// really moves: pressing the button must not shake it off.
    private var aim: NSPoint?
    private var loupe: LoupeView?
    private var isMagnifying = false
    /// Pixels on each side of the magnifier. Even: the pointer is between two.
    private static let magnified = 14

    private var rules: AreaRules { AreaRules(bounds: bounds, scale: window?.backingScaleFactor ?? 2) }

    private var displayLink: CADisplayLink?
    private var animationStartRect: NSRect?
    private var animationStartTime: CFTimeInterval?
    private var animationTargetRect: NSRect?
    private let animationDuration: CFTimeInterval = 0.12

    // Post-selection capture flash
    static var flashDuration: CFTimeInterval { Design.reducesMotion ? 0.15 : 0.32 }
    /// For the tests.
    var reducesMotion = Design.reducesMotion
    private lazy var flashDuration: CFTimeInterval = Self.flashDuration
    private var selectionLocked = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(layers.root)
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        guard !selectionLocked, let window else { return }
        // Not where the bar with the modes lies: there the usual arrow stays.
        let bar = (CaptureModePicker.frame.map { convert(window.convertFromScreen($0), from: nil) } ?? .zero).intersection(bounds)
        let parts = bar.isEmpty ? [bounds] : [
            NSRect(x: bounds.minX, y: bar.maxY, width: bounds.width, height: bounds.maxY - bar.maxY), NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bar.minY - bounds.minY),
            NSRect(x: bounds.minX, y: bar.minY, width: bar.minX - bounds.minX, height: bar.height), NSRect(x: bar.maxX, y: bar.minY, width: bounds.maxX - bar.maxX, height: bar.height),
        ]
        for part in parts where !part.isEmpty { addCursorRect(part, cursor: paintsPointer ? .nothing : cursor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endGlide() }
        window?.makeFirstResponder(self)

        // Seed from the current pointer so the crosshair lines and cursor
        // appear the instant the overlay opens, before any mouse move.
        if let window {
            mouseLocation = place
            window.invalidateCursorRects(for: self)
            needsDisplay = true
        }

        if let trackingArea = trackingAreas.first {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    private var screen: SelectionLayers.Screen { .init(of: self) }

    /// Never draws: a picture as large as the screen costs far too much.
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // The flash plays by itself, and a picked window needs nothing.
        guard !selectionLocked else { return }
        catchUp()
        layers.update(screen) { layers in
            if paintsPointer, let mouseLocation, !isOverMessage {
                // A drag can go on over the next screen: then it waits at the edge.
                layers.reticle(cursor, at: NSPoint(x: min(max(mouseLocation.x, bounds.minX), bounds.maxX), y: min(max(mouseLocation.y, bounds.minY), bounds.maxY)))
            }
            guard let rect = currentRect else { return showPointer(layers) }
            layers.dim(SelectionLayers.dark, around: rect)
            if aim == nil { layers.guides(for: rect) }
            if rect.width > 12, rect.height > 12 { layers.viewfinder(around: rect) } else { layers.outline(rect) }
            // Where a short animation is going, not where it is.
            layers.label(AreaRules.label((animationTargetRect ?? rect).size), center: NSPoint(x: rect.midX, y: rect.minY - 28))
        }
    }

    /// Before there is an area.
    private func showPointer(_ layers: SelectionLayers) {
        // Inside the screen, clear of the round corners of the glass.
        let target: SelectionFocus.Target = pointsAtWholeScreen ? .screen(bounds.insetBy(dx: 14, dy: 14)) : hoveredWindow.map { .window($0.rect) } ?? .nothing
        focus.aim(at: target, atOnce: reducesMotion || startsSettled)
        startsSettled = false
        glide()
        layers.dim(aroundWindow: focus.rect, inside: focus.inside, outside: focus.outside)
        // A window that fills the screen: the frame stays inside the screen.
        layers.viewfinder(
            around: focus.rect.intersection(bounds.insetBy(dx: 6, dy: 6)), radius: focus.isScreen ? 20 : SelectionLayers.windowRadius, share: focus.frame, dashShare: focus.dashes
        )
        // The magnifier takes the place of the lines.
        if !isOverMessage, aim == nil, let mouseLocation { layers.crosshair(at: mouseLocation) }
    }

    // MARK: - The light on what a click takes

    private var focus = SelectionFocus()
    /// The first light is there at once. Only a change glides.
    var startsSettled = true
    private var glideLink: CADisplayLink?
    private var glideTime: CFTimeInterval = 0

    /// Until the light is where it goes.
    private func glide() {
        guard !focus.isResting, window != nil else { return endGlide() }
        guard glideLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(glideTick))
        link.add(to: .main, forMode: .common)
        glideLink = link
        glideTime = CACurrentMediaTime()
    }

    @objc private func glideTick(_ link: CADisplayLink) {
        guard currentRect == nil, !selectionLocked else { return endGlide() }
        focus.go(max(0, link.targetTimestamp - glideTime))
        glideTime = link.targetTimestamp
        needsDisplay = true
    }

    func endGlide() {
        glideLink?.invalidate()
        glideLink = nil
    }

    // MARK: - The pointer

    /// Where the mouse is now. Nil on another screen, and over the bar with the modes.
    private var place: NSPoint? {
        guard let window else { return nil }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return NSMouseInRect(point, bounds, false) && !isOverBar(point) ? point : nil
    }

    private func isOverBar(_ point: NSPoint) -> Bool {
        window.map { CaptureModePicker.covers($0.convertPoint(toScreen: convert(point, to: nil))) } ?? false
    }

    /// The last event can be a little old already.
    private func catchUp() {
        guard Self.usesMouse, startPoint == nil, mouseLocation != nil else { return }
        mouseLocation = place.map(settled)
    }

    /// Off in the first moment: the bar with the modes is made then, and a painted cross
    /// would stand still.
    var paintsPointer = true
    func takePointer() {
        guard !paintsPointer, !selectionLocked else { return }
        paintsPointer = true
        window?.invalidateCursorRects(for: self)
        guard mouseLocation != nil else { return }
        guard !Self.usesMouse || place != nil else { return leave() }
        // First ours, then the other one goes: never none at all.
        needsDisplay = true
        displayIfNeeded()
        CATransaction.flush()
        if !isOverMessage { hidePointer() }
    }

    /// The pointer of macOS makes room for our own, which moves together with the lines.
    private func hidePointer() {
        if Self.usesMouse { (paintsPointer ? .nothing : cursor).set() }
    }

    /// The mouse is on another screen, or over the bar, which has the usual arrow.
    private func leave() {
        guard !selectionLocked, startPoint == nil else { return }
        mouseLocation = nil
        needsDisplay = true
        if Self.usesMouse, CaptureModePicker.covers(NSEvent.mouseLocation) { NSCursor.arrow.set() }
    }

    /// Nothing here changes the pointer any more, also not an event that is still on its way.
    func stop() {
        selectionLocked = true
        window?.invalidateCursorRects(for: self)
        endGlide()
    }

    /// Never in a test: somebody is using that mouse.
    private static var usesMouse: Bool {
        #if DEBUG
        !TestRun.isActive || isForReal
        #else
        true
        #endif
    }
    #if DEBUG
    static var isForReal = false
    /// What is painted now, and where.
    var testMouse: NSPoint? { mouseLocation }
    #endif

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseExited(with event: NSEvent) { leave() }

    /// Says what the mouse does here, with a button for the whole screen.
    func showMessage(_ again: ShortcutAgain? = nil) {
        // Everything here is painted: this is what VoiceOver reads.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(onWholeScreen == nil ? String(localized: "Choose an area") : String(localized: "Choose what to capture"))
        let shortcut = again.map { $0.record == nil ? String(localized: "Press \($0.keys) to take the whole screen at once.") : String(localized: "Press \($0.keys) to record the whole screen at once.") }
        setAccessibilityHelp(onWholeScreen == nil
            ? String(localized: "Drag over an area of the screen. Press Escape to cancel.")
            : [String(localized: "Drag over an area, or click a window."), shortcut, String(localized: "Press Escape to cancel.")].compactMap { $0 }.joined(separator: " "))
        let wholeScreen: (() -> Void)? = onWholeScreen == nil ? nil : { [weak self] in self?.pickWholeScreen() }
        let view = MessageHost(rootView: OverlayMessage(
            onWholeScreen: wholeScreen, again: again,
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
        layers.flash(rect, on: screen, duration: flashDuration, isCalm: reducesMotion)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !selectionLocked else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard !isOverBar(point) else { return leave() }
        mouseLocation = settled(point)
        // The overlay panel is non-activating, so Captura stays inactive and
        // cursor rects aren't honored; say it again on every move.
        if isOverMessage { NSCursor.arrow.set() } else { hidePointer() }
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
        case .began:
            hidePointer()
            beginDrag(at: point, modifiers: modifiers)
        case .moved: continueDrag(to: point, modifiers: modifiers)
        case .ended: finishDrag(canClick: false)
        }
    }

    private func beginDrag(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        let point = settled(point)
        startPoint = point
        lastDragPoint = point
        mouseLocation = point
        pressStart = point
        currentRect = nil
        animationTargetRect = nil
        optionAnchor = nil
        hasMoved = false
        shiftPoint = modifiers.contains(.shift) ? point : nil
        drewSquare = false
        updateOptionAnchor(modifiers: modifiers)
    }

    private func continueDrag(to point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard startPoint != nil else { return }
        let pointer = settled(point)
        message?.isHidden = true
        mouseLocation = pointer
        needsDisplay = true
        if let from = pressStart, hypot(pointer.x - from.x, pointer.y - from.y) >= Self.shake { hasMoved = true }
        if let grip {
            let way = rules.move(grip.rect, by: CGSize(width: pointer.x - grip.pointer.x, height: pointer.y - grip.pointer.y))
            stopAnimation()
            animationTargetRect = grip.rect.offsetBy(dx: way.width, dy: way.height)
            currentRect = animationTargetRect
            let end = NSPoint(x: grip.end.x + way.width, y: grip.end.y + way.height)
            startPoint = NSPoint(x: grip.start.x + way.width, y: grip.start.y + way.height)
            if optionAnchor != nil { optionAnchor = currentRect.map { NSPoint(x: $0.midX, y: $0.midY) } }
            lastDragPoint = end
            reach = CGSize(width: end.x - pointer.x, height: end.y - pointer.y)
            return
        }
        let current = NSPoint(x: pointer.x + reach.width, y: pointer.y + reach.height)
        lastDragPoint = current
        if aim == nil {
            if modifiers.contains(.shift) {
                let from = shiftPoint ?? pointer
                shiftPoint = from
                if hypot(pointer.x - from.x, pointer.y - from.y) >= Self.shake { drewSquare = true }
            } else {
                shiftPoint = nil
                drewSquare = false
            }
        }
        updateOptionAnchor(modifiers: modifiers)
        guard let start = startPoint else { return }
        let target = selectionRect(from: start, to: current, modifiers: modifiers)
        animationTargetRect = target
        if animationStartTime == nil {
            currentRect = target
        }
    }

    /// Space goes down or up during a drag, like in the Mac's own screenshot.
    private func holdArea(_ isHeld: Bool, modifiers: NSEvent.ModifierFlags) {
        guard isHeld else {
            guard grip != nil else { return }
            grip = nil
            updateOptionAnchor(modifiers: modifiers)
            return
        }
        // The key repeats while it is held.
        guard grip == nil, let start = startPoint, let current = lastDragPoint, let pointer = mouseLocation,
              let rect = animationTargetRect ?? currentRect else { return }
        let from = optionAnchor ?? start
        let isLeft = current.x < from.x, isLow = current.y < from.y
        grip = Grip(
            rect: rect, pointer: pointer,
            end: NSPoint(x: isLeft ? rect.minX : rect.maxX, y: isLow ? rect.minY : rect.maxY),
            start: NSPoint(x: isLeft ? rect.maxX : rect.minX, y: isLow ? rect.maxY : rect.minY)
        )
    }

    // MARK: - One pixel at a time

    /// The pointer, or where the arrow keys put it while the hand only shakes.
    private func settled(_ point: NSPoint) -> NSPoint {
        guard let aim else { return point }
        if hypot(point.x - aim.x, point.y - aim.y) < Self.shake { return aim }
        stopAiming()
        return point
    }

    private func stopAiming() {
        aim = nil
        loupe?.removeFromSuperview()
        loupe = nil
    }

    private func nudge(_ dx: CGFloat, _ dy: CGFloat, modifiers: NSEvent.ModifierFlags) {
        guard let from = mouseLocation ?? place else { return }
        let step = rules.pixel * (modifiers.contains(.shift) ? 10 : 1), corner = rules.snapped(from)
        let point = rules.snapped(NSPoint(x: corner.x + dx * step, y: corner.y + dy * step))
        aim = point
        mouseLocation = point
        movePointer(to: point)
        if isDragging {
            hasMoved = true
            // The edge is where the magnifier shows it, not on its way.
            stopAnimation()
            continueDrag(to: point, modifiers: modifiers)
        }
        showLoupe()
        needsDisplay = true
    }

    /// The real pointer comes along. This sends no event, so nothing waits
    /// for one, and the mouse works on at once.
    private func movePointer(to point: NSPoint) {
        // Never in a test: somebody is using that mouse.
        guard let window, !TestRun.isActive, let top = NSScreen.screens.first?.frame.maxY else { return }
        // One pixel inside: past the edge begins the next screen.
        let inside = NSPoint(x: min(point.x, bounds.maxX - rules.pixel), y: max(point.y, bounds.minY + rules.pixel))
        let global = window.convertPoint(toScreen: convert(inside, to: nil))
        CGWarpMouseCursorPosition(CGPoint(x: global.x, y: top - global.y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Beside the pointer, on the outside of the area, and never over the
    /// size under it.
    private func showLoupe() {
        guard let aim, magnify != nil else { return }
        let side = LoupeView.side, gap: CGFloat = 24
        let isLeft = startPoint.map { aim.x < $0.x } ?? false
        var x = isLeft ? aim.x - gap - side : aim.x + gap
        if x < bounds.minX + 8 { x = aim.x + gap }
        if x + side > bounds.maxX - 8 { x = aim.x - gap - side }
        let y = min(max(aim.y - 8, bounds.minY + 8), bounds.maxY - side - 8)
        let view = loupe ?? LoupeView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        view.isForAreas = true
        view.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        loupe = view
        fillLoupe()
    }

    /// One picture at a time, and always the newest place in the end: a held
    /// key is faster than the screen can be read.
    private func fillLoupe() {
        guard !isMagnifying, let aim else { return }
        isMagnifying = true
        magnify?(aim, Self.magnified) { [weak self] pixels in
            guard let self else { return }
            isMagnifying = false
            guard let pixels, let loupe, let now = self.aim else { return }
            loupe.capturedImage = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
            loupe.needsDisplay = true
            if loupe.superview == nil { addSubview(loupe) }
            if now != aim { fillLoupe() }
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if let view = keyView?(), view !== self { return view.changeFlags(event.modifierFlags) }
        changeFlags(event.modifierFlags)
    }

    private func changeFlags(_ modifiers: NSEvent.ModifierFlags) {
        if !modifiers.contains(.shift) {
            shiftPoint = nil
            if aim == nil { drewSquare = false }
        } else if shiftPoint == nil {
            shiftPoint = mouseLocation
        }
        guard grip == nil, let current = lastDragPoint else { return }
        let wasOptionHeld = optionAnchor != nil
        updateOptionAnchor(modifiers: modifiers)
        let isOptionHeld = optionAnchor != nil

        if wasOptionHeld && !isOptionHeld {
            // Freeze rect on option release, startPoint has been moved to
            // the opposite corner so subsequent mouse movement stays seamless.
            needsDisplay = true
            return
        }

        guard let start = startPoint else { return }
        let target = selectionRect(from: start, to: current, modifiers: modifiers)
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

        // From the corner across: at an edge the area is smaller than the
        // pointer is far away.
        if let anchor = optionAnchor, let current = lastDragPoint, let rect = animationTargetRect ?? currentRect {
            startPoint = NSPoint(x: current.x < anchor.x ? rect.maxX : rect.minX, y: current.y < anchor.y ? rect.maxY : rect.minY)
        }
        optionAnchor = nil
    }

    private func selectionRect(
        from start: NSPoint,
        to current: NSPoint,
        modifiers: NSEvent.ModifierFlags
    ) -> NSRect {
        let isSquare = isSquare(modifiers)
        if modifiers.contains(.option), let anchor = optionAnchor {
            return rules.area(from: anchor, to: current, isSquare: isSquare, fromMiddle: true)
        }
        return rules.area(from: start, to: current, isSquare: isSquare)
    }

    override func mouseUp(with event: NSEvent) {
        guard !selectionLocked else { return }
        finishDrag(modifiers: event.modifierFlags)
    }

    private func finishDrag(canClick: Bool = true, modifiers: NSEvent.ModifierFlags = []) {
        defer {
            grip = nil
            reach = .zero
            startPoint = nil
            lastDragPoint = nil
            optionAnchor = nil
            stopAnimation()
        }
        let finalRect = animationTargetRect ?? currentRect
        // Not by the size of the area: with Option it is twice the move.
        guard hasMoved, let rect = finalRect, rect.width > 2, rect.height > 2 else {
            currentRect = nil
            animationTargetRect = nil
            message?.isHidden = false
            needsDisplay = true
            if let mouseLocation, isOverBar(mouseLocation) {
                startPoint = nil
                leave()
            }
            // A click, not a very thin drag: that picks the window.
            if canClick, !hasMoved, let window = hoveredWindow {
                pick { onWindow?(window.id, modifiers.contains(.option)) }
            }
            return
        }
        stopAiming()
        beginFlash(for: rect)
        onSelection?(rect)
    }

    func pickWholeScreen() {
        guard startPoint == nil, let onWholeScreen else { return }
        pick(onWholeScreen)
    }

    private func pick(_ action: () -> Void) {
        guard !selectionLocked else { return }
        selectionLocked = true
        stopAiming()
        message?.isHidden = true
        layers.clear()
        Haptics.tap()
        action()
    }

    override func keyDown(with event: NSEvent) {
        if let view = keyView?(), view !== self { return view.press(event) }
        press(event)
    }

    override func keyUp(with event: NSEvent) {
        guard event.keyCode == UInt16(kVK_Space) else { return }
        (keyView?() ?? self).holdArea(false, modifiers: event.modifierFlags)
    }

    private func press(_ event: NSEvent) {
        // Once the selection is locked the completion has fired; Esc during
        // the flash would deliver a second, cancelling callback.
        guard !selectionLocked else { return }
        switch Int(event.keyCode) {
        case kVK_Escape: onCancel?()
        case kVK_Space: holdArea(true, modifiers: event.modifierFlags)
        case kVK_LeftArrow: nudge(-1, 0, modifiers: event.modifierFlags)
        case kVK_RightArrow: nudge(1, 0, modifiers: event.modifierFlags)
        case kVK_UpArrow: nudge(0, 1, modifiers: event.modifierFlags)
        case kVK_DownArrow: nudge(0, -1, modifiers: event.modifierFlags)
        default: break
        }
    }
}

/// The shortcut that opened the selection takes the whole screen when it is
/// pressed again.
struct ShortcutAgain {
    let keys: String
    /// A video starts right away then, and the button for the whole screen
    /// leads to its options. Nil when both do the same.
    var record: (() -> Void)?
}

private struct OverlayMessage: View {
    /// Nil when only an area makes sense.
    let onWholeScreen: (() -> Void)?
    let again: ShortcutAgain?
    let onPoint: (Bool) -> Void
    let onCancel: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Text(onWholeScreen == nil ? "Drag over an area" : "Drag an area, click a window, or")
                .font(.system(size: 13, weight: .medium))
            if let onWholeScreen {
                Button(action: onWholeScreen) {
                    HStack(spacing: 8) {
                        Text("Whole screen")
                        if let again, again.record == nil {
                            Text(again.keys).font(.system(size: 12, weight: .medium)).opacity(0.7)
                        }
                    }
                }
                    .buttonStyle(MessageButton(isHovered: isHovered))
                    .onHover {
                        isHovered = $0
                        onPoint($0)
                    }
                    .padding(.leading, 9)
                if let again, let record = again.record {
                    MessageKey(keys: again.keys, title: "Record it now", action: record).onHover(perform: onPoint)
                }
            }
            MessageKey(keys: "Esc", title: "Cancel", action: onCancel)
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

/// A key and what it does. A click does the same.
private struct MessageKey: View {
    let keys: String
    let title: LocalizedStringResource
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(keys)
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(RoundedRectangle.small.fill(.white.opacity(0.14)))
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isHovered ? 1 : 0.8)
        .onHover { isHovered = $0 }
        .padding(.leading, 14)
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
