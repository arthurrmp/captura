import AppKit
import ImageIO
import SwiftUI

/// A picture that stays above the other windows, to look at while working in
/// another app. It never takes the keyboard. Unlike the card it is a normal
/// thing on the screen, so it is in screenshots.
@MainActor
final class PinnedPicture: NSPanel, ShownInPictures {
    private(set) static var all: [PinnedPicture] = []

    private static let longest: CGFloat = 480
    /// The cross still fits.
    private static let shortest: CGFloat = 48
    private static let rim = CaptureCardModel.rim
    /// Around the glass, for its soft shadow.
    static let room = CaptureCard.room

    let id: String
    private let model: PinnedPictureModel

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func isShowing(_ id: String) -> Bool { all.contains { $0.id == id } }

    /// `card` is where the picture was until now, on the screen.
    static func show(_ image: NSImage, id: String, from card: NSRect? = nil, copy: @escaping () -> Void, edit: @escaping () -> Void) {
        // The same picture twice is one too many.
        if let open = all.first(where: { $0.id == id }) { return open.orderFrontRegardless() }
        let picture = PinnedPicture(image, id: id, copy: copy, edit: edit)
        all.append(picture)
        Task {
            // Unpacking a whole screenshot must not hold up the app. Once more
            // when it was edited meanwhile.
            while await !picture.model.fit(area(in: picture.firstSize)) {}
            // Closed again already.
            if all.contains(where: { $0 === picture }) { picture.appear(from: card) }
        }
    }

    /// The picture was edited.
    static func refresh(_ id: String, _ image: NSImage) { all.first { $0.id == id }?.replace(image) }

    /// The picture was deleted.
    static func close(_ id: String) { all.first { $0.id == id }?.leave() }

    private init(_ image: NSImage, id: String, copy: @escaping () -> Void, edit: @escaping () -> Void) {
        self.id = id
        model = PinnedPictureModel(image)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .fullScreenDisallowsTiling, .ignoresCycle]
        let menu: [(LocalizedStringResource, () -> Void)] = [("Copy", copy), ("Edit", edit), ("Close", { [weak self] in self?.leave() })]
        let host = PinnedPictureHost(rootView: PinnedPictureView(model: model, menu: menu, edit: edit, close: { [weak self] in self?.leave() }))
        host.sizingOptions = []
        contentView = host
        // A display was unplugged, and the picture was on it.
        NotificationCenter.default.addObserver(self, selector: #selector(comeBack), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    // MARK: - Place and size

    /// Where the glass is, without the room around it.
    fileprivate(set) var glass: NSRect {
        get { frame.insetBy(dx: Self.room, dy: Self.room) }
        set { setFrame(newValue.insetBy(dx: -Self.room, dy: -Self.room), display: true) }
    }

    private static var visible: NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
    }

    private var firstSize: CGSize {
        let visible = Self.visible
        return Self.size(for: model.size, longest: min(Self.longest, visible.width / 2, visible.height * 0.8))
    }

    private func appear(from card: NSRect?) {
        let visible = Self.visible, size = firstSize
        var corner = card.map { NSPoint(x: $0.maxX, y: $0.minY) } ?? NSPoint(x: visible.maxX - CaptureCard.margin, y: visible.minY + CaptureCard.margin)
        // Another one there: next to it, so that both can be seen.
        while Self.all.contains(where: { abs($0.glass.maxX - corner.x) < 8 && abs($0.glass.minY - corner.y) < 8 }) {
            corner.x -= 28
            corner.y += 28
        }
        let place = NSRect(x: corner.x - size.width, y: corner.y, width: size.width, height: size.height)
        // It grows out of the card.
        glass = Design.reducesMotion ? place : card ?? place
        alphaValue = card == nil ? 0 : 1
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            animator().setFrame(place.insetBy(dx: -Self.room, dy: -Self.room), display: true)
        }
    }

    /// The frame around a picture whose longer side is at most `longest`, and
    /// at most `zoom` times its real size.
    static func size(for picture: CGSize, longest: CGFloat, zoom: CGFloat = 1) -> CGSize {
        let width = max(picture.width, 1), height = max(picture.height, 1)
        let factor = min(max(zoom, shortest / min(width, height)), longest / max(width, height))
        return CGSize(width: max(width * factor, shortest).rounded() + 2 * rim, height: max(height * factor, shortest).rounded() + 2 * rim)
    }

    /// Pulls one corner; the opposite one stays, and so does the shape.
    fileprivate func resize(from start: NSRect, by move: CGSize, corner: PinHandleView.Corner) {
        // Whichever way the pointer went further.
        let wide = move.width * corner.x, high = move.height * corner.y * start.width / start.height
        let wanted = start.width + (abs(wide) > abs(high) ? wide : high) - 2 * Self.rim
        let picture = model.size, room = (screen ?? NSScreen.main)?.visibleFrame.size ?? start.size
        let least = Self.shortest / min(picture.width, picture.height), most = min(room.width / picture.width, room.height / picture.height)
        let factor = max(min(wanted / picture.width, most), least)
        let size = CGSize(width: (picture.width * factor).rounded() + 2 * Self.rim, height: (picture.height * factor).rounded() + 2 * Self.rim)
        glass = NSRect(
            x: corner.x > 0 ? start.minX : start.maxX - size.width, y: corner.y > 0 ? start.minY : start.maxY - size.height,
            width: size.width, height: size.height
        )
    }

    #if DEBUG
    var testPicture: NSImage? { model.image }
    func testZoom(_ factor: CGFloat) {
        let size = model.size
        glass.size = CGSize(width: size.width * factor + 2 * Self.rim, height: size.height * factor + 2 * Self.rim)
        fitPicture()
    }
    #endif

    /// A sharp picture for this size of the window. While somebody pulls a
    /// corner it is all of the picture.
    fileprivate func fitPicture(isResizing: Bool = false) {
        let area = isResizing ? CGSize(width: CGFloat.infinity, height: .infinity) : Self.area(in: glass.size)
        Task { await model.fit(area) }
    }

    /// The glass without its rim: the picture is there, pixel for pixel.
    private static func area(in glass: CGSize) -> CGSize { CGSize(width: glass.width - 2 * rim, height: glass.height - 2 * rim) }

    private func replace(_ image: NSImage) {
        // As large as the person made it.
        let longest = max(glass.width, glass.height) - 2 * Self.rim, zoom = longest / max(model.size.width, model.size.height, 1)
        model.show(image)
        // Not there yet: it gets its size when it appears.
        guard isVisible else { return }
        let size = Self.size(for: image.size, longest: longest, zoom: max(zoom, 1))
        glass = NSRect(x: glass.minX, y: glass.maxY - size.height, width: size.width, height: size.height)
        fitPicture()
    }

    @objc private func comeBack() {
        // Another display can need more pixels.
        if isVisible { fitPicture() }
        guard !NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: 30, dy: 30).intersects(glass) }), let visible = NSScreen.main?.visibleFrame else { return }
        glass.origin = NSPoint(x: visible.maxX - CaptureCard.margin - glass.width, y: visible.minY + CaptureCard.margin)
    }

    private func leave() {
        Self.all.removeAll { $0 === self }
        HintPanel.shared.hide()
        ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            animator().alphaValue = 0
        }, completionHandler: { self.orderOut(nil) })
    }
}

/// The app you work in stays in front, and the first click counts.
private final class PinnedPictureHost: NSHostingView<PinnedPictureView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The window is small and stays for hours, so it shows a copy in its own size
/// and keeps the whole picture packed, as in a file.
@MainActor
private final class PinnedPictureModel: ObservableObject {
    /// Nil until the first copy is made.
    @Published private(set) var image: NSImage?
    @Published var isHovered = false
    /// The real size, in points.
    private(set) var size: CGSize
    private var whole: CGImage?
    /// The one that is being packed.
    private var packing: CGImage?
    /// Goes up with every new picture and size: what is late is thrown away.
    private var version = 0

    init(_ image: NSImage) {
        size = image.size
        whole = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// The old one goes at once: something may have been covered in it.
    func show(_ image: NSImage) {
        version += 1
        (self.image, size) = (image, image.size)
        whole = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Makes the picture as sharp as an area of this size needs it, in points.
    /// False when there was something newer to show before it was done.
    @discardableResult
    func fit(_ area: CGSize) async -> Bool {
        guard let whole else { return true }
        version += 1
        let version = version, density = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let width = CGFloat(whole.width), height = CGFloat(whole.height)
        // A long page can have ten times the pixels of the screen.
        let factor = min(max(area.width * density / width, area.height * density / height), 1, 8_000 / max(width, height))
        let fitting = await Task.detached(priority: .userInitiated) {
            ImageEncoder.scaled(whole, width: Int((width * factor).rounded()), height: Int((height * factor).rounded()))
        }.value
        guard version == self.version else { return false }
        // Pixel for pixel: in its real size it would be scaled once more.
        image = NSImage(cgImage: fitting, size: CGSize(width: CGFloat(fitting.width) / density, height: CGFloat(fitting.height) / density))
        pack()
        return true
    }

    /// One that comes from a file is packed already.
    private func pack() {
        guard let whole, whole.utType == nil, packing !== whole else { return }
        packing = whole
        let size = size
        Task {
            let packed = await Task.detached(priority: .utility) { () -> CGImage? in
                let source = ImageEncoder.losslessPNG(for: whole, pointSize: size).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                return source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }.value
            if packing === whole { packing = nil }
            if self.whole === whole, let packed { self.whole = packed }
        }
    }
}

private struct PinnedPictureView: View {
    @ObservedObject var model: PinnedPictureModel
    let menu: [(LocalizedStringResource, () -> Void)]
    let edit: () -> Void
    let close: () -> Void

    var body: some View {
        Image(nsImage: model.image ?? NSImage())
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .background(Design.graphite.opacity(0.6))
            .clipShape(.item)
            .padding(CaptureCardModel.rim)
            .overlay { PinHandle(menu: menu, open: edit, isHovered: $model.isHovered) }
            .overlay(alignment: .topLeading) {
                // Next to the corner, which is for resizing.
                CardButton(icon: "xmark", label: "Close", size: 26, isOnPicture: true, action: close)
                    .padding(PinHandleView.reach)
                    .opacity(model.isHovered ? 1 : 0)
                    .allowsHitTesting(model.isHovered)
            }
            .floatingPanel(hasShadow: true)
            .animation(.easeOut(duration: 0.14), value: model.isHovered)
            .padding(PinnedPicture.room)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Picture on top")
            .accessibilityActions { ForEach(menu, id: \.0.key) { Button($0.0, action: $0.1) } }
    }
}

private struct PinHandle: NSViewRepresentable {
    let menu: [(LocalizedStringResource, () -> Void)]
    let open: () -> Void
    @Binding var isHovered: Bool

    func makeNSView(context: Context) -> PinHandleView { PinHandleView() }
    func updateNSView(_ view: PinHandleView, context: Context) {
        view.items = menu
        view.open = open
        view.onHover = { isHovered = $0 }
    }
}

/// Moves the window from anywhere, resizes it at a corner, opens it with a
/// double-click.
final class PinHandleView: NSView {
    /// 1 is right or top, -1 is left or bottom.
    typealias Corner = (x: CGFloat, y: CGFloat)
    fileprivate static let reach: CGFloat = 20

    fileprivate var items: [(LocalizedStringResource, () -> Void)] = []
    fileprivate var open: () -> Void = {}
    fileprivate var onHover: (Bool) -> Void = { _ in }
    private var start: (pointer: NSPoint, frame: NSRect, corner: Corner?)?

    #if DEBUG
    static var testPointer: NSPoint?
    #endif
    private var pointer: NSPoint {
        #if DEBUG
        if let testPointer = Self.testPointer { return testPointer }
        #endif
        return NSEvent.mouseLocation
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) {
        onHover(false)
        NSCursor.arrow.set()
    }

    override func mouseMoved(with event: NSEvent) {
        guard let corner = corner(at: event.locationInWindow) else { return NSCursor.arrow.set() }
        let position: NSCursor.FrameResizePosition = switch corner {
        case (1, 1): .topRight
        case (1, _): .bottomRight
        case (_, 1): .topLeft
        default: .bottomLeft
        }
        NSCursor.frameResize(position: position, directions: .all).set()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { QuickMenu(items) }

    override func mouseDown(with event: NSEvent) {
        guard let window = window as? PinnedPicture else { return }
        start = (pointer, window.glass, corner(at: event.locationInWindow))
        if start?.corner != nil { window.fitPicture(isResizing: true) }
        if event.clickCount == 2 { open() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, let window = window as? PinnedPicture else { return }
        HintPanel.shared.hide()
        let move = CGSize(width: pointer.x - start.pointer.x, height: pointer.y - start.pointer.y)
        if let corner = start.corner {
            window.resize(from: start.frame, by: move, corner: corner)
        } else {
            window.glass.origin = NSPoint(x: start.frame.minX + move.width, y: start.frame.minY + move.height)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if start?.corner != nil { (window as? PinnedPicture)?.fitPicture() }
        start = nil
    }

    private func corner(at place: NSPoint) -> Corner? {
        let point = convert(place, from: nil)
        let x: CGFloat = point.x < Self.reach ? -1 : point.x > bounds.width - Self.reach ? 1 : 0
        let y: CGFloat = point.y < Self.reach ? -1 : point.y > bounds.height - Self.reach ? 1 : 0
        return x == 0 || y == 0 ? nil : (x, y)
    }
}

/// A right-click menu made of names and what they do.
final class QuickMenu: NSMenu, NSMenuDelegate {
    private let actions: [() -> Void]
    private let onOpen: (Bool) -> Void

    init(_ items: [(LocalizedStringResource, () -> Void)], onOpen: @escaping (Bool) -> Void = { _ in }) {
        actions = items.map(\.1)
        self.onOpen = onOpen
        super.init(title: "")
        for (index, item) in items.enumerated() {
            let entry = NSMenuItem(title: String(localized: item.0), action: #selector(choose(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            addItem(entry)
        }
        delegate = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func choose(_ item: NSMenuItem) { actions[item.tag]() }
    func menuWillOpen(_ menu: NSMenu) { onOpen(true) }
    func menuDidClose(_ menu: NSMenu) { onOpen(false) }
}
