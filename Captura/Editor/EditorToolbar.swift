import AppKit
import Combine
import SwiftUI

/// The window's own toolbar: macOS draws the glass, the groups and the spacing,
/// on the same line as the window buttons.
///
/// The buttons are plain views. With SwiftUI's `.toolbar` each of them is a
/// small world of its own, and those took half of the time that the editor
/// needs to open. Only Copy is still one, because it is glass on glass.
@MainActor
final class EditorToolbar: NSObject, NSToolbarDelegate, NSPopoverDelegate {
    private let state: EditorState
    private let actions: EditorActions
    /// A name of its own: macOS keeps toolbars with the same name alike, and the
    /// button for a QR code would come into every open window.
    private let toolbar = NSToolbar(identifier: UUID().uuidString)
    private var cancellables = Set<AnyCancellable>()
    private weak var window: NSWindow?
    private var languages: NSPopover?
    private var words: NSPopover?

    private static let copy = NSToolbarItem.Identifier("copy")

    private lazy var undo = EditorToolButton("Undo", "arrow.uturn.backward", "\u{2318}Z", isFirst: true) { [actions] _ in actions.undo() }
    private lazy var redo = EditorToolButton("Redo", "arrow.uturn.forward", "\u{21E7}\u{2318}Z", isLast: true) { [actions] _ in actions.redo() }
    private lazy var text = EditorToolButton("Copy text", "text.viewfinder", "\u{2318}R", isFirst: true) { [actions] _ in actions.ocr() }
    private lazy var lift = EditorToolButton("Remove background", "person.and.background.dotted", "\u{2318}U") { [actions] _ in actions.liftSubject() }
    private lazy var ask = EditorToolButton("Edit with AI", "sparkles", "\u{2318}E", isFirst: true, isLast: true) { [actions] _ in actions.ask() }
    private lazy var hide = EditorToolButton("Hide private details", "eye.slash", "\u{2318}F") { [actions] _ in actions.hideDetails() }
    private lazy var translate = EditorToolButton("Translate", "translate", "\u{2318}T", isLast: true) { [actions] _ in actions.translate() }
    private lazy var code = EditorToolButton("Open QR code", "qrcode", "\u{2318}O", isLast: true) { [actions] _ in actions.openQR() }
    private lazy var save = EditorToolButton("Save", "square.and.arrow.down", "\u{2318}S", isFirst: true) { [actions] _ in actions.save() }
    private lazy var share = EditorToolButton("Share", "square.and.arrow.up", isLast: true) { [actions] in actions.share($0) }

    init(state: EditorState, actions: EditorActions) {
        self.state = state
        self.actions = actions
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    func show(in window: NSWindow) {
        self.window = window
        window.toolbar = toolbar
        lift.setAccessibilityRole(.checkBox)
        state.$canUndo.sink { [weak self] in self?.undo.isEnabled = $0 }.store(in: &cancellables)
        state.$canRedo.sink { [weak self] in self?.redo.isEnabled = $0 }.store(in: &cancellables)
        state.$isSubjectLifted.combineLatest(state.$canLift).removeDuplicates { $0 == $1 }.sink { [weak self] isLifted, canLift in
            self?.lift.isOn = isLifted
            self?.lift.isEnabled = canLift || isLifted
            self?.lift.hint.text = isLifted ? String(localized: "Restore background") : canLift ? String(localized: "Remove background") : String(localized: "No person or thing to cut out")
        }.store(in: &cancellables)
        AIKey.shared.$kept.map { $0 != nil }.removeDuplicates().sink { [weak self] in self?.show(ask: $0) }.store(in: &cancellables)
        state.$isChanging.removeDuplicates().sink { [weak self] in self?.ask.isEnabled = !$0 }.store(in: &cancellables)
        state.$qrPayload.map { $0 != nil }.removeDuplicates().sink { [weak self] in self?.show(code: $0) }.store(in: &cancellables)
        state.$translationPickerShown.removeDuplicates().sink { [weak self] in self?.show(languages: $0) }.store(in: &cancellables)
        state.$askShown.removeDuplicates().sink { [weak self] in self?.show(words: $0) }.store(in: &cancellables)
    }

    private func show(code isThere: Bool) {
        let old = toolbar.items.firstIndex { $0.view === code }
        guard isThere != (old != nil) else { return }
        translate.isLast = !isThere
        if let old { toolbar.removeItem(at: old) } else if let place = toolbar.items.firstIndex(where: { $0.view === translate }) {
            toolbar.insertItem(withItemIdentifier: .init(code.name), at: place + 1)
        }
    }

    /// Only for people who have a key. The others can add one in Settings.
    private func show(ask isThere: Bool) {
        let old = toolbar.items.firstIndex { $0.view === ask }
        guard isThere != (old != nil) else { return }
        if let old {
            if state.askShown { state.askShown = false }
            // With the space behind it.
            for _ in 0..<2 { toolbar.removeItem(at: old) }
        } else if let place = toolbar.items.firstIndex(where: { $0.view === text }) {
            toolbar.insertItem(withItemIdentifier: .space, at: place)
            toolbar.insertItem(withItemIdentifier: .init(ask.name), at: place)
        }
    }

    private func show(languages isShown: Bool) {
        guard isShown != (languages != nil) else { return }
        guard isShown else {
            languages?.close()
            return
        }
        languages = popover(TranslateLanguagePopover(state: state, onTranslate: actions.performTranslate), at: translate)
    }

    private func show(words isShown: Bool) {
        guard isShown != (words != nil) else { return }
        guard isShown else {
            // It can be wanted again before it is quite gone.
            let old = words
            words = nil
            old?.close()
            return
        }
        let popover = popover(AskPopover(state: state, onAsk: actions.performAsk), at: ask)
        // People look something up in another app, and come back.
        popover.behavior = .semitransient
        words = popover
    }

    private func popover(_ view: some View, at button: EditorToolButton) -> NSPopover {
        // Shade on the glass: under it is often a white page.
        let popover = NSPopover(), content = NSHostingController(rootView: view.background(Design.graphite.opacity(0.75).ignoresSafeArea()))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.behavior = .transient
        popover.delegate = self
        // A button that was added just now is in the window after the next
        // layout. macOS ends the app when the button of a box is in no window.
        if button.window == nil { window?.layoutIfNeeded() }
        if button.window != nil {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else if let window, let content = window.contentView {
            let top = content.convert(NSRect(x: window.contentLayoutRect.midX, y: window.contentLayoutRect.maxY - 1, width: 1, height: 1), from: nil)
            popover.show(relativeTo: top, of: content, preferredEdge: content.isFlipped ? .maxY : .minY)
        }
        return popover
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === words {
            words = nil
            if state.askShown { state.askShown = false }
        } else if notification.object as? NSPopover === languages {
            languages = nil
            if state.translationPickerShown { state.translationPickerShown = false }
        }
    }

    // MARK: - What macOS asks for

    private var groups: [[EditorToolButton]] { [[undo, redo], [text, lift, hide, translate], [save, share]] }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let names = groups.map { $0.map { NSToolbarItem.Identifier($0.name) } }
        return names[0] + [.flexibleSpace] + (AIKey.shared.kept == nil ? [] : [.init(ask.name), .space]) + names[1] + [.space] + names[2] + [.space, Self.copy]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.init(code.name), .init(ask.name)]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.isBordered = true
        if identifier == Self.copy {
            // What nearly everyone does next gets its name.
            item.label = String(localized: "Copy")
            item.style = .prominent
            item.backgroundTintColor = NSColor(Design.ink)
            item.view = CopyHost(rootView: CopyButton(hint: "Copy the picture", action: actions.copy))
        } else if let button = (groups.joined() + [code, ask]).first(where: { $0.name == identifier.rawValue }) {
            item.label = button.name
            item.isNavigational = button === undo || button === redo
            item.view = button
        }
        return item
    }
}

private final class CopyHost: NSHostingView<CopyButton> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// An icon in the toolbar. It looks and behaves like the ones that SwiftUI
/// makes there.
final class EditorToolButton: NSView, NSGestureRecognizerDelegate {
    let name: String
    let hint = HintView()
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            presses.isEnabled = isEnabled
            setAccessibilityEnabled(isEnabled)
            needsDisplay = true
        }
    }
    var isOn = false {
        didSet {
            setAccessibilityValue(isOn)
            needsDisplay = true
        }
    }
    /// Only the ends of a group have more air.
    var isLast: Bool { didSet { if isLast != oldValue { fit() } } }
    private let isFirst: Bool
    private let icon: NSImage
    private let run: (NSView) -> Void
    private lazy var presses = NSPressGestureRecognizer(target: self, action: #selector(press))
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }

    init(_ name: LocalizedStringResource, _ symbol: String, _ keys: String? = nil, isFirst: Bool = false, isLast: Bool = false, _ run: @escaping (NSView) -> Void) {
        (self.name, self.isFirst, self.isLast, self.run) = (String(localized: name), isFirst, isLast, run)
        icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium, scale: .large)) ?? NSImage()
        super.init(frame: .zero)
        hint.text = self.name
        hint.keys = keys
        hint.autoresizingMask = [.width, .height]
        addSubview(hint)
        fit()
        presses.minimumPressDuration = 0
        presses.allowableMovement = .greatestFiniteMagnitude
        presses.delaysPrimaryMouseButtonEvents = true
        presses.delegate = self
        addGestureRecognizer(presses)
        setAccessibilityRole(.button)
        setAccessibilityLabel(self.name)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Size

    /// What lights up under the pointer.
    private var spot: NSRect {
        NSRect(x: isFirst ? 4 : 3, y: 4, width: max(30, icon.alignmentRect.width + 10), height: 28)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: spot.maxX + (isLast ? 4 : 2), height: 36) }

    private func fit() {
        setFrameSize(intrinsicContentSize)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let isActive = window?.isKeyWindow == true || window?.isMainWindow == true
        let isLit = isActive || isHovered || isPressed
        let shape = Capsule().path(in: spot).cgPath
        if isOn {
            context.setFillColor((isActive ? NSColor.controlAccentColor : .quaternaryLabelColor).cgColor)
            context.addPath(shape)
            context.fillPath()
        }
        if isEnabled, isHovered || isPressed {
            context.setFillColor((isPressed ? NSColor.quaternaryLabelColor : .quinaryLabel).cgColor)
            context.addPath(shape)
            context.fillPath()
        }
        let color: NSColor = !isEnabled ? (isActive ? .tertiaryLabelColor : .quaternaryLabelColor)
            : !isLit ? .tertiaryLabelColor : isOn && isActive ? .white : .labelColor
        // Some icons have parts that are only half there: the color goes on top
        // of the drawn icon and keeps them.
        let middle = icon.alignmentRect, corner = NSPoint(x: spot.midX - middle.midX, y: spot.midY - middle.midY)
        let place = backingAlignedRect(NSRect(origin: corner, size: icon.size), options: .alignAllEdgesNearest)
        context.beginTransparencyLayer(in: place, auxiliaryInfo: nil)
        icon.draw(in: place)
        color.setFill()
        place.fill(using: .sourceIn)
        context.endTransparencyLayer()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        center.removeObserver(self)
        guard let newWindow else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            center.addObserver(self, selector: #selector(windowChanged), name: name, object: newWindow)
        }
    }

    @objc private func windowChanged() { needsDisplay = true }

    // MARK: - The mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    /// One click is enough, also when another window is in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The empty parts of the toolbar move the window, a button does not.
    override var mouseDownCanMoveWindow: Bool { false }
    /// A second click on Undo, when there is nothing left, is not a double-click
    /// on the title of the window.
    override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    @objc private func press(_ recognizer: NSPressGestureRecognizer) {
        let isInside = bounds.contains(recognizer.location(in: self))
        isPressed = isInside && [.began, .changed].contains(recognizer.state)
        if isInside, recognizer.state == .ended { run(self) }
    }

    /// Before all others: the glass of the whole group grows under a press, but
    /// not when the press is for a button on it.
    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldBeRequiredToFailBy other: NSGestureRecognizer) -> Bool { true }

    // MARK: - Without a mouse

    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { spot }
    override func drawFocusRingMask() { NSBezierPath(cgPath: Capsule().path(in: spot).cgPath).fill() }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        run(self)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        run(self)
        return true
    }
}
