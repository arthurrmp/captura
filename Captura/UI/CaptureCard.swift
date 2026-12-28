import AppKit
import Combine
import SwiftUI

/// A new screenshot or recording waits in the corner for a moment: copy it, edit
/// it, save it, or drag it straight into another app. It never takes the
/// keyboard, so people can go on with what they were doing. It is in Recents
/// already, so letting the card go loses nothing.
@MainActor
final class CaptureCard {
    private(set) static var current: CaptureCard?

    struct Actions {
        var edit: () -> Void
        var copy: () -> Void
        /// Saves the picture and gives the file, or nil when it failed.
        var save: () async -> URL?
        /// Called when the pointer arrives: makes the file for a drag early.
        var prepare: () -> Void
        /// The file to drag out.
        var file: () -> URL?
        /// Gets the place of the card on the screen.
        var keepOnTop: (NSRect) -> Void = { _ in }
        var delete: () -> Void = {}
    }

    static let firstSeconds = 6.0
    /// Somebody who stopped a recording is still at the other end of the screen.
    static let firstSecondsOfVideo = 10.0
    /// After the pointer leaves.
    static let laterSeconds = 3.0
    /// From the edge of the screen.
    static let margin: CGFloat = 16
    /// Around the card, for the soft shadow of the glass.
    static let room: CGFloat = 40

    let model: CaptureCardModel
    /// The picture in Recents.
    var item: HistoryItem.ID?
    private let actions: Actions
    private let panel: CardPanel
    private var life: Task<Void, Never>?
    private var secondsLeft = firstSeconds
    /// The person is busy with the card: it does not count down.
    private var isBusy = false
    /// Where the card rests.
    private var home = NSPoint.zero
    /// How far two fingers pushed it.
    private var push: CGSize?
    private var jobs: AnyCancellable?

    #if DEBUG
    static var testPointer: NSPoint?
    static var testVoiceOver = false
    var testPanel: NSPanel { panel }
    func testCopy() { copy() }
    func testEdit() { edit() }
    #endif
    private static var pointer: NSPoint {
        #if DEBUG
        if let testPointer { return testPointer }
        #endif
        return NSEvent.mouseLocation
    }
    private static var hasVoiceOver: Bool {
        #if DEBUG
        if testVoiceOver { return true }
        #endif
        return NSWorkspace.shared.isVoiceOverEnabled
    }

    /// A newer screenshot replaces the one that is waiting.
    @discardableResult
    static func show(_ image: NSImage, isCopied: Bool, isSaving: Bool, folder: String, video: CaptureCardModel.Video? = nil, actions: Actions) -> CaptureCard {
        close()
        let card = CaptureCard(image, isCopied: isCopied, isSaving: isSaving, folder: folder, video: video, actions: actions)
        current = card
        card.takePlace()
        Task {
            await card.model.makePicture(from: image)
            // Closed again already, or a newer one is there.
            if current === card { card.appear() }
        }
        return card
    }

    /// The file of this recording is still being made: the card says how far it is,
    /// and stays until somebody could have seen that it is done.
    func follow(_ zoom: String) {
        jobs = ZoomStore.shared.$jobs.sink { [weak self] jobs in
            guard let self else { return }
            let isCopying = model.isCopying, text = jobs[zoom].map { job in
                job.percent.map { isCopying ? String(localized: "Copying \($0)%") : String(localized: "Saving \($0)%") }
                    ?? (isCopying ? String(localized: "Copying\u{2026}") : String(localized: "Saving\u{2026}"))
            }
            guard model.working != text else { return }
            model.working = text
            // The store says what went wrong. Only this must not say the opposite.
            model.isMissing = text == nil && !ZoomStore.shared.isReady(zoom)
        }
    }

    /// Somebody copied this video before its file was ready: the card says how far
    /// it is, and then that it can be pasted.
    func waitForCopy(_ zoom: String) {
        model.isCopying = true
        follow(zoom)
    }

    /// False when the card is about something else.
    func copied(_ file: URL) -> Bool {
        guard model.isCopying, model.video?.file == file else { return false }
        (model.isCopying, model.isCopied, model.working) = (false, true, nil)
        return true
    }

    /// At once, for the next screenshot.
    static func close() { current?.close(animated: false) }

    private init(_ image: NSImage, isCopied: Bool, isSaving: Bool, folder: String, video: CaptureCardModel.Video?, actions: Actions) {
        self.actions = actions
        model = CaptureCardModel(image, isCopied: isCopied, isSaving: isSaving, folder: folder, video: video)
        if video != nil { secondsLeft = Self.firstSecondsOfVideo }
        panel = CardPanel(
            contentRect: NSRect(origin: .zero, size: model.cardSize).insetBy(dx: -Self.room, dy: -Self.room), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = CardHost(rootView: CaptureCardView(
            model: model,
            edit: { [weak self] in self?.edit() },
            copy: { [weak self] in self?.copy() },
            save: { [weak self] in self?.save() },
            close: { [weak self] in self?.close(animated: true) },
            file: { [weak self] in self?.dragFile() },
            onDrag: { [weak self] in self?.dragChanged($0) },
            onEnter: { [weak self] in self?.tick(0) },
            keepOnTop: { [weak self] in self?.keepOnTop() },
            delete: { [weak self] in self?.delete() }
        ))
        host.sizingOptions = []
        host.makeMenu = { [weak self] in
            var items: [(LocalizedStringResource, () -> Void)] = [("Move to the Trash", { self?.delete() })]
            if video == nil { items.insert(("Keep on top", { self?.keepOnTop() }), at: 0) }
            return QuickMenu(items) { self?.isBusy = $0 }
        }
        panel.contentView = host
        // It never has the keyboard: nobody needs an order of its buttons.
        panel.initialFirstResponder = host
        panel.onScroll = { [weak self] in self?.pushed($0) }
    }

    private func takePlace() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let place = NSPoint(x: visible.maxX - Self.margin - panel.frame.width + Self.room, y: visible.minY + Self.margin - Self.room)
        home = place
        panel.setFrameOrigin(NSPoint(x: place.x + slide, y: place.y))
        panel.alphaValue = 0
    }

    private func appear() {
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(NSRect(origin: home, size: panel.frame.size), display: true)
        }
        // Looks where the pointer is instead of waiting to be told: the card
        // may appear right under it, and must never stay behind by mistake.
        life = Task { [weak self] in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self else { return }
                let now = Date()
                // After the Mac slept, the card still gets its moment.
                tick(min(now.timeIntervalSince(last), 0.5))
                last = now
            }
        }
    }

    private var slide: CGFloat { Design.reducesMotion ? 0 : 24 }

    private func tick(_ seconds: Double) {
        guard !isBusy else { return }
        // Nobody can hear and reach the card in six seconds: it waits, with
        // its buttons.
        let isUnderPointer = Self.hasVoiceOver || frame.contains(Self.pointer)
        if isUnderPointer, !model.isHovered { actions.prepare() }
        if model.isHovered != isUnderPointer { model.isHovered = isUnderPointer }
        if model.working != nil { secondsLeft = max(secondsLeft, Self.firstSeconds) }
        if isUnderPointer {
            secondsLeft = max(secondsLeft - seconds, Self.laterSeconds)
        } else {
            secondsLeft -= seconds
            if secondsLeft <= 0 { close(animated: true) }
        }
    }

    /// The glass, without the room for its shadow.
    private var frame: NSRect { panel.frame.insetBy(dx: Self.room, dy: Self.room) }

    /// `away` is where to, from here.
    private func close(animated: Bool, away: CGSize? = nil) {
        guard Self.current === self else { return }
        Self.current = nil
        life?.cancel()
        jobs = nil
        HintPanel.shared.hide()
        guard animated else { return panel.orderOut(nil) }
        panel.ignoresMouseEvents = true
        let panel = panel, end = panel.frame.offsetBy(dx: away?.width ?? slide, dy: away?.height ?? 0)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(end, display: true)
        }, completionHandler: { panel.orderOut(nil) })
    }

    // MARK: - Two fingers

    /// Sideways or down, the card follows the fingers and leaves; a small push
    /// brings it back.
    private func pushed(_ event: NSEvent) {
        switch event.phase {
        case .began:
            push = .zero
            isBusy = true
        case .changed:
            // The way the fingers go, whatever the scroll direction is.
            let way: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            push?.width += event.scrollingDeltaX * way
            push?.height += event.scrollingDeltaY * way
            guard let push, !Design.reducesMotion else { return }
            let offset = Self.offset(push)
            panel.setFrameOrigin(NSPoint(x: home.x + offset.width, y: home.y + offset.height))
        case .ended, .cancelled:
            guard let push else { return }
            self.push = nil
            isBusy = false
            let offset = Self.offset(push), length = hypot(offset.width, offset.height)
            if event.phase == .ended, length > 50 {
                let far = Design.reducesMotion ? 0 : 320 / length
                return close(animated: true, away: CGSize(width: offset.width * far, height: offset.height * far))
            }
            secondsLeft = max(secondsLeft, Self.laterSeconds)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(NSRect(origin: home, size: panel.frame.size), display: true)
            }
        default: break
        }
    }

    /// One way at a time, and never up.
    private static func offset(_ push: CGSize) -> CGSize {
        abs(push.width) >= abs(push.height) ? CGSize(width: push.width, height: 0) : CGSize(width: 0, height: min(-push.height, 0))
    }

    // MARK: - Actions

    private func keepOnTop() {
        let place = frame
        close(animated: false)
        actions.keepOnTop(place)
    }

    private func delete() {
        close(animated: true)
        actions.delete()
    }

    private func edit() {
        close(animated: false)
        actions.edit()
    }

    private func copy() {
        // It stays to say how far it is.
        if model.working == nil { close(animated: true) }
        actions.copy()
    }

    private func save() {
        if model.saved != nil {
            // A video can still be on its way into its file.
            guard let saved = model.video == nil ? model.saved : actions.file() else { return }
            close(animated: true)
            NSWorkspace.shared.activateFileViewerSelecting([saved])
            return
        }
        guard !model.isSaving else { return }
        model.isSaving = true
        Task {
            let saved = await actions.save()
            model.isSaving = false
            guard saved != nil else { return }
            close(animated: true)
            HUD.show(icon: "checkmark.circle.fill", "Saved to \(model.folder)")
        }
    }

    private func dragFile() -> URL? {
        guard let file = actions.file() else {
            // About a video there was a message already.
            if model.video == nil { HUD.show(icon: "exclamationmark.triangle", "The picture could not be made ready") }
            return nil
        }
        return file
    }

    /// The card is what people hold while they drag, so it leaves the corner.
    private func dragChanged(_ phase: CardDragView.Phase) {
        HintPanel.shared.hide()
        switch phase {
        case .began:
            isBusy = true
            panel.alphaValue = 0
        case .ended(let wasTaken):
            isBusy = false
            guard !wasTaken else { return close(animated: false) }
            panel.alphaValue = 1
            secondsLeft = Self.laterSeconds
        }
    }
}

/// The app you work in stays in front, and the first click counts.
private final class CardHost: NSHostingView<CaptureCardView> {
    var makeMenu: () -> NSMenu? = { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }
}

/// Nothing in the card scrolls, so every push is for the card itself.
private final class CardPanel: NSPanel {
    var onScroll: (NSEvent) -> Void = { _ in }

    override func sendEvent(_ event: NSEvent) {
        event.type == .scrollWheel ? onScroll(event) : super.sendEvent(event)
    }
}

@MainActor
final class CaptureCardModel: ObservableObject {
    @Published var isHovered = false
    @Published var isSaving: Bool
    /// The file in the person's own folder, when there is one.
    @Published var saved: URL?

    /// How far the file of a recording is, in words. Nil when it is done.
    @Published var working: String?
    /// That did not work: the changes are not in the file.
    @Published var isMissing = false

    /// It is a recording: the file is there already, and this long.
    struct Video { var file: URL, seconds: Double }
    let video: Video?
    @Published var isCopied: Bool
    /// It goes to the clipboard when its file is ready.
    var isCopying = false
    /// Saved without being asked, as chosen in the settings.
    let savesItself: Bool
    let folder: String
    /// Small copy, sharp on a Retina screen. Empty until it is made.
    @Published private(set) var picture: NSImage
    let size: CGSize
    /// Glass around the picture, so nothing cuts its corners and it has an edge
    /// on every page. 8 points: the corner inside is then `Radius.item`.
    static let rim = Design.Radius.panel - Design.Radius.item
    var cardSize: CGSize { CGSize(width: size.width + 2 * Self.rim, height: size.height + 2 * Self.rim) }
    /// A long page shows its top.
    let isLong: Bool

    init(_ image: NSImage, isCopied: Bool, isSaving: Bool, folder: String, video: Video? = nil) {
        self.isCopied = isCopied
        self.isSaving = isSaving
        self.folder = folder
        self.video = video
        saved = video?.file
        savesItself = isSaving || video != nil
        let real = CGSize(width: max(image.size.width, 1), height: max(image.size.height, 1))
        size = Self.size(for: real)
        isLong = real.height > real.width * 2.5
        let fit = size.width / real.width
        let factor = min(1, isLong ? fit : min(fit, size.height / real.height))
        picture = NSImage(size: CGSize(width: real.width * factor, height: real.height * factor))
    }

    /// In the background: it reads the whole screenshot, and the person is
    /// working in another app already.
    func makePicture(from image: NSImage) async {
        let shown = picture.size
        if let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), CGFloat(source.width) > shown.width * 2 {
            let small = await Task.detached(priority: .userInitiated) { ImageEncoder.scaled(source, width: Int(shown.width * 2), height: Int(shown.height * 2)) }.value
            picture = NSImage(cgImage: small, size: shown)
        } else {
            picture = NSImage(size: shown, flipped: false) { image.draw(in: $0); return true }
        }
    }

    /// What already happened, in words. The settings show it too.
    static func done(isCopied: Bool, isSaved: Bool) -> String? {
        switch (isCopied, isSaved) {
        case (true, true): String(localized: "Copied and saved")
        case (true, false): String(localized: "Copied")
        case (false, true): String(localized: "Saved")
        case (false, false): nil
        }
    }

    /// The shape of the picture, with room for the buttons.
    static func size(for picture: CGSize) -> CGSize {
        let width: CGFloat = 240
        return CGSize(width: width, height: min(max(width * picture.height / picture.width, 124), 180).rounded())
    }
}

private struct CaptureCardView: View {
    @ObservedObject var model: CaptureCardModel
    let edit: () -> Void
    let copy: () -> Void
    let save: () -> Void
    let close: () -> Void
    let file: () -> URL?
    let onDrag: (CardDragView.Phase) -> Void
    let onEnter: () -> Void
    let keepOnTop: () -> Void
    let delete: () -> Void
    /// The name of the button under the pointer.
    @State private var pointed: LocalizedStringResource?

    var body: some View {
        ZStack {
            Design.graphite.opacity(0.6)
            Image(nsImage: model.picture)
                .frame(width: model.size.width, height: model.size.height, alignment: model.isLong ? .top : .center)
                .clipped()
            CardDragArea(picture: model.picture, click: edit, file: file, onDrag: onDrag, onEnter: onEnter)
            HStack {
                if let working = model.working { CardBadge(text: working, icon: "hourglass") } else if model.isMissing { CardBadge(text: String(localized: "Not saved"), icon: "exclamationmark.triangle") } else if let done { CardBadge(text: done) }
                Spacer(minLength: 0)
                if let video = model.video { CardBadge(text: RecordingModel.clock(video.seconds.rounded()), icon: "video.fill") }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(8)
            .opacity(model.isHovered ? 0 : 1)
            .allowsHitTesting(false)
            // Most cards leave without the pointer ever coming.
            if model.isHovered { controls.transition(.opacity).onDisappear { pointed = nil } }
        }
        .frame(width: model.size.width, height: model.size.height)
        .clipShape(.item)
        .padding(CaptureCardModel.rim)
        .floatingPanel(hasShadow: true)
        .animation(.easeOut(duration: 0.14), value: model.isHovered)
        .padding(CaptureCard.room)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.video == nil ? "New screenshot" : "New recording")
        .accessibilityActions {
            Button("Edit", action: edit)
            Button("Copy", action: copy)
            Button(saveName, action: save)
            if model.video == nil { Button("Keep on top", action: keepOnTop) } else { Button("Move to the Trash", action: delete) }
            Button("Close", action: close)
        }
    }

    private var done: String? {
        CaptureCardModel.done(isCopied: model.isCopied, isSaved: model.savesItself && model.saved != nil)
    }

    private var isInFolder: Bool { model.savesItself && (model.isSaving || model.saved != nil) }
    private var saveName: LocalizedStringResource { isInFolder ? "Show in Finder" : "Save to \(model.folder)" }

    private var controls: some View {
        ZStack {
            // The picture stays visible: the whole of it can be clicked, and
            // dragged. So these are words, not a button to aim at.
            Group {
                Design.graphite.opacity(0.66)
                VStack(spacing: 2) {
                    Text(pointed ?? "Click to edit").font(.system(size: 14, weight: .semibold))
                    if pointed == nil { Text("or drag it out").font(.system(size: 12, weight: .medium)).opacity(0.85) }
                }
                .foregroundStyle(.white)
            }
            .allowsHitTesting(false)
            corner(.topLeading, "xmark", "Close", close)
            if model.video == nil { corner(.topTrailing, "pin", "Keep on top", keepOnTop) } else {
                // Most recordings that are not kept are thrown away right here.
                corner(.topTrailing, "trash", "Move to the Trash", delete)
            }
            corner(.bottomLeading, "doc.on.doc", "Copy", copy)
            corner(.bottomTrailing, isInFolder ? "folder" : "square.and.arrow.down", saveName, save).disabled(model.isSaving)
        }
    }

    /// Generous: just missing it would open the editor.
    private func corner(_ place: Alignment, _ icon: String, _ label: LocalizedStringResource, _ action: @escaping () -> Void) -> some View {
        CardButton(icon: icon, label: label, size: 28, reach: 8, isOnPicture: true, onPoint: { isInside in
            if isInside { pointed = label } else if pointed == label { pointed = nil }
        }, action: action)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: place)
    }
}

struct CardBadge: View {
    let text: String
    var icon = "checkmark"
    var height: CGFloat = 24

    var body: some View {
        HStack(spacing: 5) { Image(systemName: icon); Text(text) }
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .background(Capsule().fill(Design.graphite))
    }
}

struct CardButton: View {
    let icon: String
    let label: LocalizedStringResource
    var size = Bar.control
    /// How far around the circle a click still counts.
    var reach: CGFloat = 0
    /// Nothing dark under it: it brings its own.
    var isOnPicture = false
    /// For who shows the name somewhere else than beside the pointer.
    var onPoint: ((Bool) -> Void)?
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Hover { hovered in
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: size > 30 ? 14 : 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(.white.opacity(hovered ? 0.24 : 0.16)).background(Circle().fill(Design.graphite.opacity(isOnPicture ? 0.8 : 0))))
                    .opacity(isEnabled ? 1 : 0.4)
                    .padding(reach)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .hint(label, onPoint: onPoint)
        .accessibilityLabel(label)
    }
}

// MARK: - Dragging the picture out

private struct CardDragArea: NSViewRepresentable {
    let picture: NSImage
    let click: () -> Void
    let file: () -> URL?
    let onDrag: (CardDragView.Phase) -> Void
    let onEnter: () -> Void

    func makeNSView(context: Context) -> CardDragView { CardDragView() }
    func updateNSView(_ view: CardDragView, context: Context) {
        view.picture = picture
        view.click = click
        view.file = file
        view.onDrag = onDrag
        view.onEnter = onEnter
    }
}

/// AppKit, because SwiftUI does not say when a drag ended or whether another
/// app took the picture.
final class CardDragView: NSView, NSDraggingSource {
    enum Phase { case began, ended(wasTaken: Bool) }

    fileprivate var picture = NSImage()
    fileprivate var click: () -> Void = {}
    fileprivate var file: () -> URL? = { nil }
    fileprivate var onDrag: (Phase) -> Void = { _ in }
    fileprivate var onEnter: () -> Void = {}
    private var start: NSPoint?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    /// The buttons must be there before the first click.
    override func mouseEntered(with event: NSEvent) { onEnter() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        click()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        self.start = nil
        guard let file = file() else { return }
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let size = picture.size
        item.setDraggingFrame(
            NSRect(x: bounds.midX - size.width / 2, y: isFlipped ? 0 : bounds.maxY - size.height, width: size.width, height: size.height)
                .offsetBy(dx: 0, dy: size.height < bounds.height ? (size.height - bounds.height) / 2 : 0),
            contents: picture
        )
        beginDraggingSession(with: [item], event: event, source: self)
        onDrag(.began)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDrag(.ended(wasTaken: !operation.isEmpty))
    }
}
