import AppKit
import AVFoundation

/// The person and the shortcuts on the film in the editor, just as the finished video has
/// them. They are not on the canvas: the zoom goes closer to that, and not to them. The
/// person can be dragged, and pulled larger.
@MainActor
final class FilmOverlay: NSView {
    /// Where the film is, from the lower left.
    var film = NSRect.zero { didSet { if film != oldValue { place() } } }

    var onMove: ((CGPoint) -> Void)?, onResize: ((Double) -> Void)?
    /// Nobody can move the person now.
    var isFixed = false { didSet { person.isFixed = isFixed } }
    /// The hand comes and goes.
    var onGrab: (() -> Void)?, onDrop: (() -> Void)?

    private let person = PersonView()
    private let sign = CALayer()
    /// `box` is in a film of this size, from the top left.
    private var face: (place: CGPoint, size: Double, box: (CGSize) -> CGRect)?
    private var shown: (words: [String], share: Double)?
    private var pictures: [[String]: CGImage] = [:]
    private var height = 0.0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        sign.contentsGravity = .resize
        layer?.addSublayer(sign)
        person.isHidden = true
        addSubview(person)
        person.onDrag = { [weak self] in self?.drag($0) }
        person.onPull = { [weak self] in self?.pull($0) }
        person.onGrab = { [weak self] in self?.onGrab?() }
        person.onDrop = { [weak self] in self?.onDrop?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Everything else goes to the canvas.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    /// Nil: nobody is there.
    func show(_ face: Face?, at time: Double, _ clock: VideoTime) {
        self.face = face.map { face in (face.place(at: time), face.size, { face.box(at: clock.clock(time), clock, in: $0) }) }
        place()
    }

    func show(_ picture: CVPixelBuffer?) { person.picture = picture }

    func show(_ words: [String]?, share: Double) {
        if let words { shown = (words, share) } else { shown = nil }
        placeSign()
    }

    private func place() {
        if let face, film.width > 0, person.picture != nil {
            let box = face.box(film.size)
            person.isHidden = false
            person.inward = CGSize(width: face.place.x > 0.5 ? -1 : 1, height: face.place.y > 0.5 ? -1 : 1)
            person.circle = NSRect(x: film.minX + box.minX, y: film.maxY - box.maxY, width: box.width, height: box.height)
        } else { person.isHidden = true }
        placeSign()
    }

    private func placeSign() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let scale = window?.backingScaleFactor ?? 2, wanted = PressedKeys.height(in: film.size) * scale
        guard let shown, film.width > 0 else { return sign.isHidden = true }
        // Sharp in every size of the window.
        if abs(wanted - height) > 0.5 { (height, pictures) = (wanted, [:]) }
        guard let picture = pictures[shown.words] ?? PressedKeys.picture(shown.words, height: wanted, CGColorSpace(name: CGColorSpace.sRGB)!) else { return sign.isHidden = true }
        pictures[shown.words] = picture
        let size = CGSize(width: Double(picture.width) / scale, height: Double(picture.height) / scale), box = PressedKeys.box(size, in: film.size, face: face?.box(film.size))
        sign.isHidden = false
        sign.contents = picture
        sign.opacity = Float(shown.share)
        sign.frame = NSRect(x: film.minX + box.minX, y: film.maxY - box.maxY, width: size.width, height: size.height)
    }

    // MARK: - In the hand

    private func drag(_ corner: NSPoint) {
        let side = person.circle.width
        onMove?(Face.place(CGRect(x: corner.x - film.minX, y: film.maxY - corner.y - side, width: side, height: side), in: film.size, near: 12))
    }

    /// It grows away from the edges that it stands at. `handle`: where its handle is wanted.
    private func pull(_ handle: NSPoint) {
        guard let face, film.width > 0 else { return }
        let short = min(film.width, film.height), air = short * Face.air, place = face.place, inward = person.inward
        // This spot of it stays where it is, whatever its size.
        let fixed = CGPoint(x: air + place.x * (film.width - 2 * air), y: air + place.y * (film.height - 2 * air))
        let way = CGPoint(x: 0.5 - place.x + inward.width * 0.3536, y: 0.5 - place.y + inward.height * 0.3536)
        let hand = CGPoint(x: handle.x - film.minX - fixed.x, y: film.maxY - handle.y - fixed.y)
        let side = (hand.x * way.x + hand.y * way.y) / (way.x * way.x + way.y * way.y)
        onResize?(min(max(side / short, Face.sizes.lowerBound), Face.sizes.upperBound))
    }

    #if DEBUG
    var testPerson: NSRect? { person.isHidden ? nil : person.circle }
    var testSign: (words: [String], frame: NSRect)? { sign.isHidden ? nil : shown.map { ($0.words, sign.frame) } }
    func testDrag(to corner: NSPoint) { onGrab?(); drag(corner); onDrop?() }
    func testPull(to handle: NSPoint) { onGrab?(); pull(handle); onDrop?() }
    #endif
}

/// The round window. Its handle comes when the pointer does.
private final class PersonView: NSView {
    var onDrag: ((NSPoint) -> Void)?, onPull: ((NSPoint) -> Void)?, onGrab: (() -> Void)?, onDrop: (() -> Void)?
    private let round = CALayer(), below = CALayer(), film = CALayer(), handle = CALayer()
    private static let air: CGFloat = 26, dot: CGFloat = 12
    private var isPointed = false { didSet { showHandle() } }
    var isFixed = false {
        didSet {
            showHandle()
            window?.invalidateCursorRects(for: self)
        }
    }
    private var hand: (isPull: Bool, from: NSPoint)? { didSet { showHandle() } }

    /// In the view around it.
    var circle = NSRect.zero { didSet { if circle != oldValue { lay() } } }
    /// Towards the middle of the video, counted from the top left.
    var inward = CGSize(width: -1, height: -1) { didSet { if inward != oldValue { lay() } } }

    var picture: CVPixelBuffer? {
        didSet {
            guard picture !== oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            film.contents = picture
            CATransaction.commit()
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        below.shadowOpacity = 0.4
        layer?.addSublayer(below)
        round.masksToBounds = true
        layer?.addSublayer(round)
        film.contentsGravity = .resizeAspectFill
        // As in a mirror, like the video.
        film.transform = CATransform3DMakeScale(-1, 1, 1)
        round.addSublayer(film)
        handle.backgroundColor = .white
        handle.borderColor = NSColor(Design.graphite).cgColor
        handle.borderWidth = 1.5
        handle.cornerRadius = Self.dot / 2
        handle.frame.size = CGSize(width: Self.dot, height: Self.dot)
        handle.opacity = 0
        layer?.addSublayer(handle)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Camera"))
        setAccessibilityElement(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var middle: NSPoint { NSPoint(x: bounds.midX, y: bounds.midY) }
    private var spot: NSPoint { NSPoint(x: middle.x + inward.width * circle.width * 0.3536, y: middle.y - inward.height * circle.width * 0.3536) }

    private func lay() {
        frame = circle.insetBy(dx: -Self.air, dy: -Self.air)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inner = bounds.insetBy(dx: Self.air, dy: Self.air)
        round.frame = inner
        round.cornerRadius = inner.width / 2
        film.position = CGPoint(x: inner.width / 2, y: inner.height / 2)
        film.bounds.size = inner.size
        below.frame = inner
        below.shadowPath = CGPath(ellipseIn: CGRect(origin: .zero, size: inner.size), transform: nil)
        below.shadowRadius = inner.width * 0.045
        below.shadowOffset = CGSize(width: 0, height: -inner.width * 0.015)
        handle.position = spot
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    private func showHandle() { handle.opacity = !isFixed && isPointed || hand != nil ? 1 : 0 }

    private func isOnHandle(_ point: NSPoint) -> Bool { hypot(point.x - spot.x, point.y - spot.y) <= 12 }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, !isFixed else { return nil }
        let place = convert(point, from: superview)
        return hypot(place.x - middle.x, place.y - middle.y) <= circle.width / 2 || isOnHandle(place) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isPointed = true }
    override func mouseExited(with event: NSEvent) { isPointed = false }

    override func resetCursorRects() {
        guard !isFixed else { return }
        addCursorRect(bounds.insetBy(dx: Self.air, dy: Self.air), cursor: .openHand)
        let place: NSCursor.FrameResizePosition = switch (inward.width < 0, inward.height < 0) {
        case (true, true): .topLeft
        case (false, true): .topRight
        case (true, false): .bottomLeft
        case (false, false): .bottomRight
        }
        addCursorRect(NSRect(x: spot.x - 10, y: spot.y - 10, width: 20, height: 20), cursor: .frameResize(position: place, directions: .all))
    }

    override func mouseDown(with event: NSEvent) {
        guard let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil), isPull = isOnHandle(convert(event.locationInWindow, from: nil))
        let from = isPull ? superview.convert(spot, from: self) : circle.origin
        hand = (isPull, NSPoint(x: point.x - from.x, y: point.y - from.y))
        if !isPull { NSCursor.closedHand.push() }
        onGrab?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let hand, let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil), wish = NSPoint(x: point.x - hand.from.x, y: point.y - hand.from.y)
        hand.isPull ? onPull?(wish) : onDrag?(wish)
    }

    override func mouseUp(with event: NSEvent) {
        guard let hand else { return }
        if !hand.isPull { NSCursor.pop() }
        self.hand = nil
        onDrop?()
    }
}
