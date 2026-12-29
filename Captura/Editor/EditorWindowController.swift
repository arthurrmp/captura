import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import NaturalLanguage
import Translation
import Vision

final class EditorWindowController: NSWindowController {
    private let canvasView: EditorCanvasView
    private let ocrService: OCRService
    private let preferences: Preferences
    private let state = EditorState()
    private let tools: EditorTools
    private var toolbar: EditorToolbar?
    private var cancellables = Set<AnyCancellable>()
    private var keyMonitor: Any?

    /// Sidecar path this session persists its editable annotations to, so
    /// reopening the capture from history restores them. Nil for previews.
    private let documentURL: URL?
    private var saveWorkItem: DispatchWorkItem?
    /// Whether the user changed anything this session (annotations or framing),
    /// gating the Recents thumbnail refresh on close.
    private var didEdit = false
    /// Changes that a copy made from here does not have yet.
    private var isCopyOld = false
    /// How this picture is known on the clipboard.
    private let pictureID: URL
    /// Every picture shown so far, and whether it lost its background: a crop
    /// of such a picture lost it too.
    private let cutouts = NSMapTable<NSImage, NSNumber>.weakToStrongObjects()
    private weak var shownImage: NSImage?
    /// Every capture so far, and whether a service changed it.
    private let remade = NSMapTable<NSImage, NSNumber>.weakToStrongObjects()
    private weak var shownCapture: NSImage?

    /// Receives the edited render (annotations + framing) so the Recents
    /// thumbnail can be refreshed. Set by the opener that owns the history item.
    var onExportPreview: ((NSImage) -> Void)?
    /// A picture was joined to the capture (or that was undone): this file is
    /// the capture now, with this shadow margin. False when it was not kept.
    var onCaptureChanged: ((Data, CGFloat) -> Bool)?
    /// True: a picture that a service changed is about to take the place of the
    /// one on the disk, which should stay somewhere. False when that failed.
    /// Called with false: the change was undone.
    var onRemade: ((Bool) -> Bool)?
    /// False once the capture was thrown away in Recents: then nothing of it
    /// is written any more, or it would come back.
    var isKept: (() -> Bool)?
    /// The person does not want this screenshot.
    var onDelete: (() -> Void)?
    /// The picture as it is now, while its edits are not on the disk. Nil once
    /// they are.
    var onHold: ((NSImage?) -> Void)?
    /// The whole picture, for edits that the marks cannot bring back.
    var onWhole: ((NSImage) -> Void)?
    /// Before saving to a file: what to do when it is written.
    var onWrite: ((URL) -> (() -> Void)?)?
    /// The disk did not take the last changes.
    private var isUnstored = false
    /// Covers can also come while the person is somewhere else already.
    private var hasLeft = false
    /// The capture that is on the disk, and a newer one on its way there.
    private var savedCapture: NSImage
    private var captureFile: CaptureFile?
    /// Files of screenshots get the mark of macOS.
    var isScreenshot = true

    private static var controllers: [EditorWindowController] = []

    #if DEBUG
    var testCanvas: EditorCanvasView { canvasView }
    var testState: EditorState { state }
    var testPictureID: URL { pictureID }
    func testKey(_ event: NSEvent) -> Bool { handleKeyEvent(event) }
    func testFinalImage() -> NSImage { finalImage() }
    var testHasLooked: Bool { known.object(forKey: canvasView.image) != nil }
    func testRemoveBackground(_ result: NSImage) {
        cutouts.setObject(true, forKey: result)
        canvasView.applyImageTransition(to: result, shiftingAnnotationsBy: .zero)
    }
    #endif

    /// Brings an already open editor for this capture forward.
    static func focus(documentURL: URL) -> Bool {
        guard let open = controllers.first(where: { $0.documentURL == documentURL }) else { return false }
        open.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    static func isOpen(documentURL: URL) -> Bool { controllers.contains { $0.documentURL == documentURL } }
    static func window(documentURL: URL) -> NSWindow? { controllers.first { $0.documentURL == documentURL }?.window }

    /// Closing stores the marks and hands on the finished picture; quitting
    /// alone does neither.
    static func closeAll() {
        isQuitting = true
        controllers.forEach { $0.window?.close() }
        isQuitting = false
    }
    private static var isQuitting = false

    /// Closed editors whose picture is still being written.
    private static var storing: [URL: Task<Void, Never>] = [:]
    static func isStoring(documentURL: URL) -> Bool { storing[documentURL] != nil }
    /// Before that, the file and its marks do not belong together.
    static func stored(documentURL: URL) async { await storing[documentURL]?.value }

    /// `copiesOnOpen` is for new captures only: reopening an old one must not
    /// replace what is on the clipboard.
    init(image: NSImage, ocrService: OCRService, preferences: Preferences, documentURL: URL? = nil, shadowMargin: CGFloat = 0, copiesOnOpen: Bool = true) {
        self.ocrService = ocrService
        self.preferences = preferences
        self.documentURL = documentURL
        self.savedCapture = image
        self.pictureID = documentURL ?? URL(fileURLWithPath: "/\(UUID().uuidString)")
        self.canvasView = EditorCanvasView(image: image)
        canvasView.shadowMargin = shadowMargin
        tools = EditorTools(state: state, canvas: canvasView, preferences: preferences)

        let windowSize = Self.windowSize(for: image.size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Captura"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.center()
        window.isReleasedWhenClosed = false
        window.backgroundColor = Design.hex(0x17181B)
        // As every capture. In the colors of the screen, the whole picture was
        // converted to them before it could show up.
        window.colorSpace = .sRGB
        // Always dark, like a darkroom: the picture is what should glow.
        window.appearance = NSAppearance(named: .darkAqua)

        super.init(window: window)

        Self.controllers.append(self)
        window.delegate = self
        setupUI()
        bindState()
        restoreDocument()
        detectQRCode()
        lookAhead()

        // The app has no main menu (menu bar agent), so command shortcuts are
        // dispatched with a local monitor; SwiftUI's hosting view would
        // otherwise swallow key equivalents before they reach the canvas.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return handleKeyEvent(event) ? nil : event
        }

        AppPresence.opened(self)
        window.makeFirstResponder(canvasView)

        if copiesOnOpen, preferences.copyToClipboardAfterCapture {
            copyToClipboard(showToast: false)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func windowSize(for imageSize: CGSize) -> CGSize {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let maxW = screen.width * 0.85
        let maxH = screen.height * 0.85
        // Breathing room around the canvas for the floating palettes.
        let w = imageSize.width + 96
        let h = imageSize.height + 168
        return CGSize(
            width: max(min(w, maxW), 640),
            height: max(min(h, maxH), 440)
        )
    }

    private func setupUI() {
        guard let window else { return }

        canvasView.currentColor = NSColor(state.color)
        canvasView.currentStrokeWidth = CGFloat(state.strokeWidth)
        canvasView.background = state.background
        state.backgroundPadding = min(128, max(16, preferences.backgroundPadding))
        canvasView.backgroundPadding = CGFloat(state.backgroundPadding)

        state.onNewKey = { [weak self] in if self?.state.askShown == false { self?.askForChange() } }
        state.makeBackdrop = { [weak self] in self.map { Self.small($0.canvasView.pictureForBackground, side: 480, quality: .high) } }
        state.glow = Self.glow(canvasView.image)

        canvasView.onAnnotationsChanged = { [weak self] in
            guard let self else { return }
            let canUndo = !canvasView.undoActions.isEmpty, canRedo = !canvasView.redoActions.isEmpty
            if state.canUndo != canUndo { state.canUndo = canUndo }
            if state.canRedo != canRedo { state.canRedo = canRedo }
            scheduleDocumentSave()
            tools.showSelectedCover()
            if state.toast?.action?.title == Self.undo, !canvasView.canUndoJoin { state.hideToast() }
            readAgainIfNeeded()
            NSAccessibility.post(element: canvasView, notification: .layoutChanged)
        }
        shownImage = canvasView.image
        cutouts.setObject(false, forKey: canvasView.image)
        shownCapture = canvasView.capture
        remade.setObject(false, forKey: canvasView.capture)
        canvasView.onImageChanged = { [weak self] image in
            guard let self else { return }
            if cutouts.object(forKey: image) == nil { cutouts.setObject(shownImage.flatMap(cutouts.object) ?? false, forKey: image) }
            shownImage = image
            // A picture that was joined to a changed one is a changed one.
            if remade.object(forKey: canvasView.capture) == nil { remade.setObject(shownCapture.flatMap(remade.object) ?? false, forKey: canvasView.capture) }
            shownCapture = canvasView.capture
            stopChangeWhenOld()
            state.backdropImage = nil
            // The glow looks glitchy when built from a transparent image
            // (after subject lift); keep the last opaque one.
            if !canvasView.imageHasTransparency {
                state.glow = Self.glow(image)
            }
            state.isSubjectLifted = image === lift?.lifted
            lookAhead()
            tools.showStyle() // sizes go with the size of the picture
        }
        canvasView.onPickingEnded = { [weak self] in
            self?.isChoosing = false
            if self?.state.toast?.action?.title == Self.done { self?.state.hideToast() }
        }
        // What the original in Recents should have on it.
        canvasView.onBeforeJoinAgain = { [weak self] in
            if self?.saveWorkItem != nil { self?.saveDocument(waits: true) }
        }
        canvasView.onCropCommit = { [weak self] in
            self?.applyCrop()
        }
        canvasView.onTextSelected = { [weak self] text in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            Haptics.tap()
            state.showToast(icon: "doc.on.clipboard.fill", "Copied \(text.count) characters")
        }

        let actions = EditorActions(
            undo: { [weak self] in self?.canvasView.performUndo() },
            redo: { [weak self] in self?.canvasView.performRedo() },
            copy: { [weak self] in self?.copyToClipboard() },
            save: { [weak self] in self?.saveToFile() },
            share: { [weak self] anchor in self?.share(from: anchor) },
            ocr: { [weak self] in self?.performOCR() },
            liftSubject: { [weak self] in self?.liftSubject() },
            openQR: { [weak self] in self?.openQR() },
            hideDetails: { [weak self] in self?.hideDetails() },
            translate: { [weak self] in self?.translateCapture() },
            ask: { [weak self] in self?.askForChange() },
            performAsk: { [weak self] in self?.ask($0) },
            performTranslate: { [weak self] source, target in
                self?.performTranslate(source: source, target: target)
            }
        )

        let toolbar = EditorToolbar(state: state, actions: actions)
        toolbar.show(in: window)
        self.toolbar = toolbar

        let hosting = NSHostingView(rootView: EditorRootView(state: state, canvasView: canvasView))
        hosting.sizingOptions = .minSize
        hosting.frame = window.contentView!.bounds
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
    }

    /// The blurred echo behind the canvas needs no detail, only a few pixels;
    /// blurring the full capture there cost a second 30 MB copy on the graphics
    /// chip.
    private static func glow(_ image: NSImage) -> NSImage {
        // Only some of the pixels: looking at all of them took a few milliseconds.
        small(small(image, side: 96, quality: .none), side: 8, quality: .high)
    }

    private static func small(_ image: NSImage, side: CGFloat, quality: CGInterpolationQuality) -> NSImage {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let factor = min(1, side / CGFloat(max(source.width, source.height, 1)))
        let small = ImageEncoder.tiny(source, width: Int(CGFloat(source.width) * factor), height: Int(CGFloat(source.height) * factor), quality: quality)
        return NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
    }

    private func bindState() {
        tools.bind()
        state.$background
            .dropFirst()
            .sink { [weak self] background in
                self?.canvasView.background = background
                self?.scheduleDocumentSave()
            }
            .store(in: &cancellables)

        state.border.$padding
            .dropFirst()
            .sink { [weak self] padding in
                guard let self else { return }
                canvasView.backgroundPadding = CGFloat(padding)
                scheduleDocumentSave()
                guard !isRestoring else { return }
                newPadding = padding
                savePaddingSoon()
            }
            .store(in: &cancellables)
    }

    /// A choice that is not in the settings yet.
    private var newPadding: Double?
    private var isRestoring = false
    private var paddingSave: DispatchWorkItem?

    /// Not at once: the slider sends dozens of values.
    private func savePaddingSoon() {
        paddingSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.savePadding() }
        paddingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: save)
    }

    private func savePadding() {
        paddingSave?.cancel()
        paddingSave = nil
        if let newPadding { preferences.backgroundPadding = newPadding }
        newPadding = nil
    }

    // MARK: - Editable document persistence

    /// Loads the sidecar (if any) and restores annotations + framing as the
    /// session's clean baseline.
    private func restoreDocument() {
        guard let documentURL,
              let data = try? Data(contentsOf: documentURL),
              let document = try? JSONDecoder().decode(AnnotationDocument.self, from: data)
        else { return }
        isRestoring = true
        defer { isRestoring = false }

        let restored = document.annotations.compactMap(AnnotationStore.decode)
        if !restored.isEmpty {
            canvasView.loadAnnotations(restored)
        }
        if let crop = document.cropRect {
            canvasView.restoreCrop(crop, cut: document.cut)
        } else if let cut = document.cut {
            canvasView.restoreCut(cut)
        }
        // Framing flows to the canvas through the state bindings. A border
        // without a background was never chosen for this picture.
        if document.backgroundID != CaptureBackground.none.id { state.backgroundPadding = document.backgroundPadding }
        state.background = AnnotationStore.background(for: document.backgroundID)

        // Restoring is not editing.
        saveWorkItem?.cancel()
        saveWorkItem = nil
        didEdit = false
        isCopyOld = false
    }

    /// Coalesces rapid edits into a single write shortly after activity settles.
    private func scheduleDocumentSave() {
        isCopyOld = true
        stopSearchWhenUndone()
        guard documentURL != nil else {
            if hasLeft { passOn() }
            return
        }
        didEdit = true
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveDocument() }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Writes the current annotations + framing to the sidecar, or removes it
    /// when there is nothing worth restoring.
    /// `finished` is the picture with everything on it, when that is there.
    private func saveDocument(waits: Bool = false, finished: NSImage? = nil) {
        guard let documentURL else { return }
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard isKept?() != false else { return }
        guard saveCapture(waits: waits) else {
            // Not ready yet, it tries again; or the disk did not take it.
            if saveWorkItem == nil { markUnstored(finished) }
            return
        }

        // A removed background is not saved (U redoes it), and removing it
        // also trims the picture; save as if it had not happened, so the
        // annotations land in the right place on the untrimmed capture.
        let trim = state.isSubjectLifted ? lift?.trimOrigin ?? .zero : .zero
        let size = state.isSubjectLifted ? lift?.original.size ?? canvasView.image.size : canvasView.image.size
        let origin = CGPoint(x: canvasView.frameOrigin.x - trim.x, y: canvasView.frameOrigin.y - trim.y)
        let crop = CGRect(origin: origin, size: size)
        let marks = canvasView.annotations.filter { !($0 is TranslationPatchAnnotation) } // these are not saved
        let cut = canvasView.cutMarks(in: crop)
        let annotations = marks.map { annotation -> Annotation in
            guard trim != .zero else { return annotation }
            let moved = annotation.duplicated()
            moved.move(by: CGSize(width: trim.x, height: trim.y))
            return moved
        }
        var document = AnnotationStore.makeDocument(
            annotations: annotations,
            background: state.background,
            padding: state.backgroundPadding,
            crop: crop == CGRect(origin: .zero, size: canvasView.capture.size) ? nil : crop
        )
        if document.crop != nil || !cut.isEmpty { document.cut = marks.indices.filter { cut.contains(marks[$0].id) } }
        if cutouts.object(forKey: canvasView.image) == true || canvasView.annotations.contains(where: { AnnotationStore.encode($0) == nil }) { document.isIncomplete = true }
        if document.isEmpty {
            try? FileManager.default.removeItem(at: documentURL)
        } else {
            guard let data = try? JSONEncoder().encode(document), (try? data.write(to: documentURL, options: .atomic)) != nil else { return markUnstored(finished) }
            if document.isIncomplete == true { onWhole?(finished ?? canvasView.picture()) }
        }
        if isUnstored {
            isUnstored = false
            onHold?(nil)
        }
        if hasLeft { passOn() }
    }

    /// Without its marks the file still shows what was covered: from now on
    /// Recents gives the picture as it is here.
    private func markUnstored(_ finished: NSImage?) {
        isUnstored = true
        onHold?(finished ?? canvasView.picture())
        state.showToast(icon: "externaldrive.badge.exclamationmark", "The changes could not be kept. Is the disk full?", stays: true)
    }

    /// The marks belong to the picture under them, so a joined picture is
    /// written first, and until then both stay as they were. True when the
    /// marks can be written now.
    private func saveCapture(waits: Bool) -> Bool {
        let capture = canvasView.capture
        guard capture !== savedCapture else { captureFile = nil; return true }
        let file: CaptureFile
        if let captureFile, captureFile.capture === capture { file = captureFile } else {
            file = CaptureFile(capture)
            captureFile = file
        }
        guard waits || file.isReady else {
            let work = DispatchWorkItem { [weak self] in self?.saveDocument() }
            saveWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
            return false
        }
        captureFile = nil
        guard let onCaptureChanged, let data = file.wait() else { return false }
        let wasRemade = remade.object(forKey: savedCapture) == true, isRemade = remade.object(forKey: capture) == true
        let keepsOriginal = isRemade && !wasRemade && !lacksOriginal
        if keepsOriginal, onRemade?(true) == false { return false }
        guard onCaptureChanged(data, canvasView.shadowMargin) else {
            // The next try makes it again.
            if keepsOriginal { _ = onRemade?(false) }
            return false
        }
        if wasRemade, !isRemade { _ = onRemade?(false) }
        savedCapture = capture
        return true
    }

    /// Returns true when the event was consumed.
    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        // While the annotation text field (or any text view) is being edited,
        // only intercept Escape to cancel the edit.
        if window?.firstResponder is NSTextView {
            if event.keyCode == 53 { // Escape
                canvasView.cancelTextEditing()
                window?.makeFirstResponder(canvasView)
                return true
            }
            return false
        }

        // The place of the key counts when the letters are not Latin ones.
        // Plus and minus as they are typed: on a French keyboard they share a
        // key with a digit.
        let typed = event.charactersIgnoringModifiers ?? "", key = ["-", "+", "="].contains(typed) ? typed : KeyNames.latin(event)
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if tools.handle(key, event) { return true }
        if mods.contains(.command) {
            guard mods.subtracting([.command, .shift]).isEmpty else { return false }
            if event.keyCode == 51 || event.keyCode == 117 {
                if !event.isARepeat { deleteScreenshot() }
                return true
            }
            switch key {
            case "c":
                copyToClipboard()
            case "v":
                pastePicture()
            case "s":
                saveToFile()
            case "r":
                performOCR()
            case "t":
                translateCapture()
            case "u":
                liftSubject()
            case "f":
                hideDetails()
            case "e":
                askForChange()
            case "o":
                guard state.qrPayload != nil else { return false }
                openQR()
            case "w", "q":
                // ⌘Q here almost always means "close the editor", not "kill
                // Captura's hotkeys", quitting stays available in the panel.
                window?.close()
            case "=", "+":
                canvasView.zoomIn()
            case "-":
                canvasView.zoomOut()
            case "0":
                canvasView.zoomActualSize()
            default:
                return false
            }
            return true
        }

        guard mods.subtracting(.shift).isEmpty else { return false }

        switch event.keyCode {
        case 36, 76: // Return, Enter: commit picks / apply pending crop
            if canvasView.isPickingActive {
                finishChoosing()
                return true
            }
            if case .crop = canvasView.mode, canvasView.hasCropSelection {
                applyCrop()
                return true
            }
            return false
        case 53: // Escape
            if canvasView.isPickingActive {
                let wasLifted = isChoosing
                canvasView.exitPicking()
                // Back to how it was before "Choose which".
                if wasLifted, let lift, let found = known.object(forKey: lift.original)?.things {
                    Task { await cutOut(lift.chosen, of: found, from: lift.original) }
                } else {
                    state.showToast(icon: "xmark.circle", "Canceled")
                }
                return true
            }
            if canvasView.isTextSelectionActive || textReading != nil {
                performOCR()
            } else if canvasView.hasCropSelection {
                canvasView.cancelCrop()
            } else if canvasView.hasSelection {
                canvasView.deselectAll()
                canvasView.needsDisplay = true
            } else if canvasView.annotations.isEmpty {
                // Only dismiss when there's no annotation work to lose.
                window?.close()
            }
            return true
        default:
            break
        }

        // These have Command now, like everything that is not a drawing tool.
        // Alone they still work, for who learned them that way.
        switch key {
        case "u":
            liftSubject()
            return true
        case "f":
            hideDetails()
            return true
        case "q":
            guard state.qrPayload != nil else { return false }
            openQR()
            return true
        default:
            return tools.choose(key)
        }
    }

    /// Dev hook (--preview-overhang): seeds annotations that overhang the
    /// image so canvas growth can be verified in snapshots.
    func addPreviewOverhangAnnotations() {
        let size = canvasView.image.size
        canvasView.addAnnotation(ArrowAnnotation(
            start: CGPoint(x: size.width - 300, y: 200),
            end: CGPoint(x: size.width + 120, y: -90),
            color: .systemRed, strokeWidth: 4
        ))
        let rect = RectangleAnnotation(
            bounds: CGRect(x: -140, y: size.height - 200, width: 260, height: 120),
            color: .systemYellow, strokeWidth: 3
        )
        rect.isSelected = true
        canvasView.addAnnotation(rect)
        // Fully-visible thick arrow: the tip is where shaft-overshoot bugs show.
        canvasView.addAnnotation(ArrowAnnotation(
            start: CGPoint(x: 380, y: 420),
            end: CGPoint(x: 700, y: 300),
            color: .white, strokeWidth: 10, headLength: 30
        ))
        // Tiny arrow: the head must scale down instead of floating tailless.
        canvasView.addAnnotation(ArrowAnnotation(
            start: CGPoint(x: 820, y: 420),
            end: CGPoint(x: 840, y: 405),
            color: .white, strokeWidth: 4, headLength: 18
        ))
        // Number balloon with its always-on pointer.
        let badge = NumberAnnotation(
            target: CGPoint(x: 1050, y: 380),
            badgeCenter: CGPoint(x: 950, y: 450),
            number: 1,
            color: .systemRed
        )
        canvasView.addAnnotation(badge)
        canvasView.needsDisplay = true
    }

    /// Dev hook (--preview-background): applies an export background + padding
    /// so the live editor framing can be verified in snapshots.
    func applyPreviewBackground() {
        state.background = CaptureBackground.presets.first { $0.id == "Twilight" } ?? .none
        state.backgroundPadding = 96
    }

    /// Dev hook (--test-persist-io): seeds annotations + framing, writes the
    /// sidecar, wipes the canvas, then restores from disk, confirming the whole
    /// save/reopen path (not just the encoder). Returns true on a clean round trip.
    func runPersistIOTest() -> Bool {
        addPreviewOverhangAnnotations()
        state.background = CaptureBackground.presets.first { $0.id == "Ocean" } ?? .none
        state.backgroundPadding = 80
        let before = canvasView.annotations.count

        saveDocument()
        canvasView.loadAnnotations([])
        state.background = .none
        state.backgroundPadding = 48

        restoreDocument()
        let after = canvasView.annotations.count
        let ok = before > 0 && after == before && state.background.id == "Ocean" && state.backgroundPadding == 80
        print("persist-io: before=\(before) afterReload=\(after) bg=\(state.background.id) pad=\(Int(state.backgroundPadding)) -> \(ok ? "PASS" : "FAIL")")
        return ok
    }

    /// What stands out in each picture shown so far, so that undo knows it at
    /// once.
    private let known = NSMapTable<NSImage, KnownThings>.weakToStrongObjects()
    private final class KnownThings {
        let things: PictureThings
        init(_ things: PictureThings) { self.things = things }
    }
    /// The search that is going on.
    private var look: (image: NSImage, task: Task<PictureThings, Error>)?

    /// The picture without its background, and the one it was made from.
    private struct Lift {
        let original: NSImage, lifted: NSImage, trimOrigin: CGPoint
        let chosen: [Int]
    }
    private var lift: Lift?

    /// Looks before somebody asks: the button is only there for something, and
    /// then it works at once.
    private func lookAhead() {
        let image = canvasView.image
        showWhetherItCanLift()
        guard look?.image !== image, known.object(forKey: image) == nil, cutouts.object(forKey: image) != true else { return }
        Task { [weak self] in
            // The window comes first, and of several changes only the last counts.
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, canvasView.image === image, look?.image !== image else { return }
            _ = try? await things(in: image)
        }
    }

    private func things(in image: NSImage) async throws -> PictureThings {
        if let found = known.object(forKey: image) { return found.things }
        if look?.image !== image {
            guard let page = TextPage(image) else { throw CocoaError(.featureUnsupported) }
            look?.task.cancel()
            look = (image, Task { try await TextHelper.things(in: page) })
        }
        guard let task = look?.task else { throw CancellationError() }
        let answer = await task.result
        if look?.image === image { look = nil }
        if case .success(let found) = answer { known.setObject(KnownThings(found), forKey: image) } else if canvasView.image === image { hasLookedInVain = image }
        showWhetherItCanLift()
        return try answer.get()
    }
    /// The search failed: the button stays, and pressing it looks again.
    private weak var hasLookedInVain: NSImage?

    private func showWhetherItCanLift() {
        let image = canvasView.image
        let can = state.isSubjectLifted || cutouts.object(forKey: image) != true
            && (hasLookedInVain === image || known.object(forKey: image)?.things.all.isEmpty == false)
        if state.canLift != can { state.canLift = can }
    }

    /// Takes the background away, and trims the picture to what is left. The
    /// same again brings it back.
    func liftSubject() {
        if canvasView.isPickingActive { return canvasView.exitPicking() }
        if state.isSubjectLifted {
            restoreBackground()
            Haptics.tap()
            return state.showToast(icon: "person.and.background.dotted", "Background restored")
        }
        guard !isLifting else { return }
        isLifting = true
        let original = canvasView.image, chosen = lift?.original === original ? lift?.chosen : nil
        Task {
            defer { isLifting = false }
            // Usually it is known already. A message about waiting comes late.
            let message = Task { [state] in
                try await Task.sleep(for: .seconds(0.7))
                state.showToast(icon: "person.and.background.dotted", "Looking for people and things\u{2026}", stays: true)
            }
            let answer = try? await things(in: original)
            message.cancel()
            guard canvasView.image === original else { return state.hideToast() }
            guard let answer else { return liftFailed() }
            guard !answer.all.isEmpty else { return state.showToast(icon: "person.slash", "No person or thing to cut out") }
            await cutOut(chosen ?? Array(answer.all.indices), of: answer, from: original)
        }
    }

    private func restoreBackground() {
        guard let lift, canvasView.image === lift.lifted else { return }
        canvasView.applyImageTransition(to: lift.original, shiftingAnnotationsBy: CGPoint(x: -lift.trimOrigin.x, y: -lift.trimOrigin.y))
    }

    /// The covers that "Hide private details" made, and the search that is
    /// still going on.
    private var detailCovers: Set<UUID> = []
    private var detailSearch: DetailSearch?

    private final class DetailSearch {
        let image: NSImage
        let batch = EditorCanvasView.MarkBatch()
        var covers: [(area: CGRect, cover: BlurAnnotation)] = []
        var task: Task<Void, Never>?
        var sawTranslation = false
        var message: EditorState.Toast?
        init(_ image: NSImage) { self.image = image }
    }

    private var shownDetailCovers: Set<UUID> { detailCovers.intersection(canvasView.reachable.map(\.id)) }

    /// Covers faces and private text (see `PrivateDetails`) as one undoable
    /// step. The covers are like any other; pressing again takes them away.
    func hideDetails() {
        let existing = shownDetailCovers
        guard existing.isEmpty else {
            stopSearch()
            canvasView.removeAnnotations(ids: existing)
            Haptics.tap()
            return state.showToast(icon: "eye", "Covers removed")
        }
        guard detailSearch == nil else { return }
        lookForDetails()
    }

    /// The quick reading finds most of it at once. The careful one can take a
    /// minute, adds what is missing, and may fail: then it says so.
    private func lookForDetails() {
        stopSearch()
        let search = DetailSearch(canvasView.image), size = search.image.size, reader = ocrService.reader
        detailSearch = search
        state.showToast(icon: "eye.slash", "Looking for private details\u{2026}", stays: true)
        search.message = state.toast
        showWhatGoesOn()
        guard let page = TextPage(canvasView.coveredImage()) else { return endSearch(search, isComplete: false) }
        // A translation has the same details in other places.
        let translation = canvasView.annotations.contains { $0 is TranslationPatchAnnotation } ? TextPage(canvasView.coveredImage(translated: true)) : nil
        let pages = [page] + (translation.map { [$0] } ?? [])
        search.sawTranslation = translation != nil

        search.task = Task { [weak self] in
            async let looking = Task.detached(priority: .userInitiated) { try? reader.faces(page) }.value
            async let reading = Task.detached(priority: .userInitiated) { pages.map { (try? reader.quickDetails($0)) ?? .init() } }.value
            let (faces, quick) = await (looking, reading)
            self?.cover(quick.flatMap(\.areas), faces: faces ?? [], in: search, size: size)
            let careful = Task.detached(priority: .userInitiated) { () -> (areas: [CGRect], isWhole: Bool) in
                var all: [CGRect] = [], isAllWhole = true
                for (page, quick) in zip(pages, quick) {
                    let (found, isWhole) = try await reader.carefully(quick.lines, { try await reader.details(page) }, lines: \.lines)
                    all += found.areas
                    isAllWhole = isAllWhole && isWhole
                }
                return (all, isAllWhole)
            }
            let rest = await withTaskCancellationHandler { try? await OCRService.answer(of: careful, within: .seconds(150)) } onCancel: { careful.cancel() }
            self?.cover(rest?.areas ?? [], faces: [], in: search, size: size)
            self?.endSearch(search, isComplete: faces != nil && rest?.isWhole == true)
        }
    }

    /// True when there was one, which now has not looked at everything.
    @discardableResult
    private func stopSearch() -> Bool {
        guard let search = detailSearch else { return false }
        detailSearch = nil
        showWhatGoesOn()
        search.task?.cancel()
        return true
    }

    /// Its covers were taken away with undo while it was looking.
    private func stopSearchWhenUndone() {
        guard let search = detailSearch, !search.covers.isEmpty else { return }
        let left = Set(canvasView.annotations.map(\.id))
        guard !search.covers.contains(where: { left.contains($0.cover.id) }) else { return }
        stopSearch()
        state.hideToast()
    }

    private func cover(_ text: [CGRect], faces: [CGRect], in search: DetailSearch, size: CGSize) {
        // Cropped or undone meanwhile: these places are for another picture.
        guard detailSearch === search, canvasView.image === search.image else { return }
        let solid = EditorTools.cover(tools.chosenCover ?? .black)
        var new: [(area: CGRect, cover: BlurAnnotation)] = faces.map { part in
            let area = CGRect(x: part.minX * size.width, y: part.minY * size.height, width: part.width * size.width, height: part.height * size.height)
                .intersection(CGRect(origin: .zero, size: size))
            return (area, BlurAnnotation(bounds: area, blurRadius: max(12, area.width / 6)))
        }
        for part in text {
            let area = PrivateDetails.cover(part, size: size)
            guard !area.isNull else { continue }
            guard let same = search.covers.firstIndex(where: { $0.cover.isSolid && PrivateDetails.isSame($0.area, area) }) else {
                new.append((area, BlurAnnotation(bounds: area, color: solid)))
                continue
            }
            // Read twice: the cover is as large as both. One that was moved or
            // taken away stays as it is.
            let (old, cover) = search.covers[same], both = old.union(area)
            guard both != old, cover.bounds == old, shownDetailCovers.contains(cover.id) else { continue }
            search.covers[same].area = both
            canvasView.grow(cover, to: both)
        }
        guard !new.isEmpty else { return }
        search.covers += new
        detailCovers.formUnion(new.map(\.cover.id))
        canvasView.add(new.map(\.cover), to: search.batch)
        Haptics.tap()
        if hasLeft { passOn() }
    }

    private func endSearch(_ search: DetailSearch, isComplete: Bool) {
        guard detailSearch === search else { return }
        stopSearch()
        // Another picture by now, or a translation of what was just found.
        let isTranslated = canvasView.annotations.contains { $0 is TranslationPatchAnnotation }
        guard canvasView.image === search.image, search.sawTranslation || !isTranslated else { return lookForDetails() }
        let count = shownDetailCovers.count
        if hasLeft { passOn() }
        switch (count, isComplete) {
        case (0, true): state.showToast(icon: "eye", canvasView.coveredAreas.isEmpty ? "Nothing found. Please check yourself." : "Nothing more found. Please check yourself.")
        case (_, true): state.showToast(icon: "eye.slash", "\(count) covered. Please check the rest.")
        case (0, false): state.showToast(icon: "exclamationmark.triangle", "Could not read everything. Please check yourself.", seconds: 4)
        case (_, false): state.showToast(icon: "exclamationmark.triangle", "\(count) covered, but not everything could be read. Please check.", seconds: 4)
        }
    }

    // MARK: - Changing it with words

    /// A change that a service is working on, and the picture it is for.
    private final class Change {
        let image: NSImage, words: String
        var message: EditorState.Toast?
        var task: Task<Void, Never>?
        init(_ image: NSImage, _ words: String) { (self.image, self.words) = (image, words) }
    }
    private var goingOn: Change?
    /// The disk was full before the change, so there is nothing to keep of it.
    private var lacksOriginal = false

    /// Two things can go on at the same time. Their messages stay.
    private func showWhatGoesOn() { state.standing = detailSearch?.message ?? goingOn?.message }

    func askForChange() {
        guard goingOn == nil else { return }
        guard AIKey.shared.kept != nil else { return state.asksForKey = true }
        state.hasMarks = canvasView.annotations.contains { !($0 is BlurAnnotation) }
        state.askShown.toggle()
        guard state.askShown else { return }
        Task { await AIKey.shared.look() }
        // Reading takes a second or two, and so does writing.
        _ = readForMarks()
    }

    /// What can be read in the picture now, as people see it: nothing is marked
    /// under a cover.
    private final class PageReading {
        let image: NSImage, covers: [CGRect], page: TextPage
        let lines: Task<[RecognizedTextBlock], Error>
        init(_ image: NSImage, _ covers: [CGRect], _ page: TextPage, _ reader: TextReader) {
            (self.image, self.covers, self.page) = (image, covers, page)
            lines = Task.detached(priority: .userInitiated) {
                async let quick = Task.detached(priority: .userInitiated) { (try? reader.fast?(page)) ?? [] }.value
                return MarkPlaces.apart(OCRService.completed(try await reader.accurate(page), with: await quick), in: page.picture)
            }
        }
    }
    private var pageReading: PageReading?

    private func readForMarks() -> PageReading? {
        let image = canvasView.image, covers = canvasView.annotations.filter { $0 is BlurAnnotation || $0 is TranslationPatchAnnotation }.map(\.bounds)
        if let pageReading, pageReading.image === image, pageReading.covers == covers { return pageReading }
        pageReading = TextPage(canvasView.coveredImage(translated: true)).map { PageReading(image, covers, $0, ocrService.reader) }
        return pageReading
    }

    /// The service looks at the picture and says which tools and where, for less
    /// than a cent, and all of it is done here. When the picture itself should
    /// change, that goes on at once: a box that comes back with the same words looks
    /// like a mistake. The message says who does it and for how much, with a Cancel.
    func ask(_ words: String) {
        guard goingOn == nil else { return }
        guard let kept = AIKey.shared.kept else { return state.asksForKey = true }
        guard state.pictureWords != words else { return change(words) }
        // What it finds a moment later would go out without a cover.
        guard detailSearch == nil else { return state.showToast(icon: "eye.slash", "Private details are still being hidden", seconds: 5) }
        canvasView.commitTextEditing()
        takeOpenCrop()
        guard let reading = readForMarks() else { return }
        let request = Change(canvasView.image, words), picture = reading.page.picture, whole = canvasView.image.size
        let marks = canvasView.reachable.filter { !($0 is TranslationPatchAnnotation) }, names = marks.map { mark in
            let isBlur = (mark as? BlurAnnotation)?.isSolid == false, isHand = (mark as? PointerAnnotation)?.shape == .hand
            return PictureAI.mark(isBlur ? "blur" : isHand ? "hand" : mark is BlurAnnotation ? "cover" : mark.tool?.rawValue ?? "mark", isBlur || !(mark is BlurAnnotation || mark.takesColor) ? nil : .init(closestTo: mark.color),
                                  at: CGPoint(x: mark.bounds.midX / whole.width, y: 1 - mark.bounds.midY / whole.height), isSelected: mark.isSelected)
        }
        // It may have failed, and then the next one reads again.
        pageReading = nil
        goingOn = request
        state.isChanging = true
        state.showToast(icon: EditorState.Toast.busy, "\(kept.service.name) is looking at the picture\u{2026}", stays: true, action: .init(title: "Cancel") { [weak self] in
            guard self?.stopChange() == true else { return }
            self?.state.hideToast()
        })
        request.message = state.toast
        showWhatGoesOn()
        request.task = Task { [weak self] in
            var model: PictureAI.Model?
            let answer: Result<[MarkWords.Job], Error>
            do {
                model = try await AIKey.shared.reader()
                let key = try await AIKey.shared.read(), id = model?.id
                let work = Task.detached(priority: .userInitiated) { () -> [MarkWords.Job] in
                    // Then only the model for pictures is left.
                    guard let id else { return [.init(step: .init(kind: .picture), targets: [], words: "")] }
                    let things = MarkWords.things(in: try await reading.lines.value), size = CGSize(width: picture.width, height: picture.height)
                    return try await PictureAI.steps(for: words, on: picture, lines: things.map(\.all), marks: names, service: kept.service, model: id, key: key)
                        .map { MarkWords.job($0, in: things, size: size) }
                }
                answer = .success(try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() })
            } catch { answer = .failure(error) }
            guard let self, goingOn === request else { return }
            stopChange()
            state.hideToast()
            switch answer {
            // Nobody has read the words: it may be an arrow that they want, and that must
            // not become a new picture without a question.
            case .success where model == nil && AIKey.shared.kept?.readers?.isEmpty == false: offerPicture(words)
            case .success(let jobs): carryOut(jobs, on: picture, marks, words)
            case .failure(let error):
                let problem = error as? PictureAI.Problem ?? .other("")
                if problem == .modelGone, let model { Task { await AIKey.shared.drop(model) } }
                guard problem == .other("") || problem == .modelGone else { return changeFailed(problem, kept.service) }
                state.showToast(icon: "exclamationmark.triangle", "This did not work", seconds: 12, action: .init(title: "Try again") { [weak self] in
                    if self?.state.askShown == false { self?.askForChange() }
                })
            }
        }
    }

    /// `old` are the marks that the service was told about.
    private func carryOut(_ jobs: [MarkWords.Job], on picture: CGImage, _ old: [Annotation], _ words: String) {
        let wishes = jobs.filter { $0.step.kind == .picture }
        guard wishes.isEmpty || wishes.count < jobs.count else { return changePicture(words) }
        var maker = MarkMaker(picture, canvas: canvasView, tools: tools)
        var undos = 0, said: [String] = [], part: CGRect?, later: [MarkWords.Step] = [], isComplete = true
        let background = state.background, padding = state.backgroundPadding
        // First what is about the marks that are there: a new one is not meant.
        for step in jobs.map(\.step) where step.kind == .delete || step.kind == .restyle {
            let marks = Set(step.marks).filter(old.indices.contains).map { old[$0] }.filter { mark in canvasView.annotations.contains { $0 === mark } }
            let isDone = step.kind == .delete ? !canvasView.removeAnnotations(ids: Set(marks.map(\.id))).isEmpty : canvasView.restyle(marks, color: step.shade.color, by: step.size.factor)
            guard isDone else { isComplete = false; continue }
            undos += 1
            said.append(step.kind == .delete ? String(localized: "\(marks.count) marks removed") : String(localized: "\(marks.count) marks changed"))
        }
        // What goes around something comes first: the rest stays out of it.
        func isAround(_ job: MarkWords.Job) -> Bool { job.step.kind == .box || job.step.kind == .circle }
        for job in jobs.filter(isAround) + jobs.filter({ !isAround($0) }) {
            switch job.step.kind {
            case .delete, .restyle, .picture: break
            // "Remove the background" can be both, and only one of them is there.
            case .cutout where background != .none && !state.canLift: show(.none, padding: padding)
            case .background where job.step.say.lowercased() == CaptureBackground.none.id && background == .none: later.append(.init(kind: .cutout))
            case .cutout, .hide, .translate: later.append(job.step)
            case .crop:
                part = maker.crop(to: job.targets)
                if part == nil { isComplete = false }
            case .background: show(background: job.step)
            case .copy:
                guard !job.words.isEmpty else { isComplete = false; continue }
                Clipboard.copy(job.words)
                said.append(String(localized: "Copied \(job.words.count) characters"))
            default: if !maker.add(job) { isComplete = false }
            }
        }
        if !maker.marks.isEmpty {
            canvasView.madeWithWords.formUnion(maker.marks.map(\.id))
            canvasView.addAnnotations(maker.marks)
            undos += 1
        }
        // The marks move with it.
        if let part {
            let tool = state.tool
            canvasView.setCropSelection(part)
            applyCrop()
            if tool != .crop { state.tool = tool }
            undos += 1
            said.append(String(localized: "Cropped"))
        }
        let hasNewBackground = state.background != background || state.backgroundPadding != padding
        if hasNewBackground { said.append(state.background == .none ? String(localized: "Background removed") : String(localized: "Background changed")) }
        said += MarkWords.said(maker.added)
        guard !said.isEmpty || !later.isEmpty || !wishes.isEmpty else {
            return state.showToast(icon: "text.magnifyingglass", "Found nothing like this", seconds: 6, action: .init(title: "Try again") { [weak self] in
                if self?.state.askShown == false { self?.askForChange() }
            })
        }
        if !isComplete { said.append(String(localized: "Not everything was found")) }
        state.askWords = ""
        Haptics.tap()
        if !said.isEmpty {
            state.showToast(icon: "sparkles", .plain(said.joined(separator: String(localized: ". "))), seconds: 8, action: undos == 0 && !hasNewBackground ? nil : .init(title: .plain(Self.undo)) { [weak self] in
                guard let self else { return }
                for _ in 0..<undos { canvasView.performUndo() }
                if hasNewBackground { show(background, padding: padding) }
                // To say it in another way.
                state.askWords = words
            })
        }
        if !later.isEmpty { carryOut(later: later) }
        // The rest of it needs a new picture.
        guard !wishes.isEmpty else { return }
        let rest = wishes.map(\.step.say).filter { !$0.isEmpty }
        changePicture(rest.isEmpty ? words : rest.joined(separator: ". "), after: later)
    }

    /// The words stay in the box until it worked, and "Try again" needs no second look.
    private func changePicture(_ words: String, after steps: [MarkWords.Step] = []) {
        // What was just hidden is for the person to check before a picture goes out, and a
        // translation is still being written.
        guard steps.allSatisfy({ $0.kind == .cutout }) else { return offerPicture(words) }
        state.askWords = words
        state.pictureWords = words
        guard !steps.isEmpty else { return change(words) }
        Task { [weak self] in
            // The other task starts first, and then it is lifting.
            repeat { try? await Task.sleep(for: .milliseconds(100)) } while self?.isLifting == true
            guard let self, !hasLeft else { return }
            change(words)
        }
    }

    /// The box comes back with the model and the price, and the next press does it.
    private func offerPicture(_ words: String) {
        state.askWords = words
        state.pictureWords = words
        if !state.askShown { askForChange() }
    }

    private func show(background step: MarkWords.Step) {
        let named = CaptureBackground.presets.first { $0.id.lowercased() == step.say.lowercased() }
        let isThere = state.background != .none
        show(named ?? (isThere ? state.background : CaptureBackground.presets[1]), padding: step.size == .usual ? state.backgroundPadding : step.size == .small ? 24 : 96)
    }

    /// The border that the person likes stays the one for the next pictures.
    private func show(_ background: CaptureBackground, padding: Double) {
        let was = isRestoring
        isRestoring = true
        defer { isRestoring = was }
        if state.background != background { state.background = background }
        if state.backgroundPadding != padding { state.backgroundPadding = padding }
    }

    /// The tools that take a moment, one after the other. They say themselves
    /// how it went. Pressing their button again would undo it, words never do.
    private func carryOut(later steps: [MarkWords.Step]) {
        Task { [weak self] in
            for kind in [MarkWords.Kind.cutout, .hide, .translate] {
                guard let step = steps.first(where: { $0.kind == kind }) else { continue }
                for _ in 0..<1200 where self?.isLifting == true || self?.detailSearch != nil { try? await Task.sleep(for: .milliseconds(100)) }
                guard let self, !hasLeft else { return }
                switch kind {
                case .cutout:
                    if canvasView.isPickingActive { canvasView.exitPicking() }
                    if state.isSubjectLifted { state.showToast(icon: "person.and.background.dotted", "The background is gone already") } else { liftSubject() }
                case .hide: lookForDetails()
                default:
                    _ = removeTranslationPatches()
                    translateInPlace(transform: nil, source: nil, target: step.say.isEmpty ? translationTargetLanguage() : Locale.Language(identifier: step.say))
                }
            }
        }
    }

    /// Sends the picture with its covers to the service of the person, and puts
    /// what came back in its place. The marks stay here, and stay marks.
    func change(_ words: String) {
        guard goingOn == nil, let kept = AIKey.shared.kept else { return }
        // What it finds a moment later would go out without a cover.
        guard detailSearch == nil else { return state.showToast(icon: "eye.slash", "Private details are still being hidden", seconds: 5) }
        canvasView.commitTextEditing()
        takeOpenCrop()
        let image = canvasView.image, scale = canvasView.pixelScale, edge = canvasView.edgeFillColor.cgColor, reader = ocrService.reader
        // Without its background there is no window any more whose shape counts.
        let hasShadow = canvasView.shadowMargin > 0 && !state.isSubjectLifted
        guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let covered = canvasView.coveredImage().cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let size = CGSize(width: covered.width, height: covered.height), model = kept.model
        guard let frame = PictureAI.Frame(for: size, kept.service) else { return changeFailed(.tooLong, kept.service) }
        let change = Change(image, words)
        goingOn = change
        state.isChanging = true
        let price = AIPrices.shared.price(of: model, kept.service)
        state.showToast(icon: EditorState.Toast.busy, price.map { "\(model.shortTitle) is changing the picture for about \($0)\u{2026}" } ?? "\(model.shortTitle) is changing the picture\u{2026}", stays: true, action: .init(title: "Cancel") { [weak self] in
            guard self?.stopChange() == true else { return }
            self?.state.showToast(icon: "xmark.circle", "Canceled. \(kept.service.name) may still charge for it", seconds: 4)
        })
        change.message = state.toast
        showWhatGoesOn()
        change.task = Task { [weak self] in
            do {
                let key = try await AIKey.shared.read()
                let work = Task.detached(priority: .userInitiated) { () -> (merge: PictureMerge, picture: CGImage?, use: AIPrices.Use?) in
                    func ask(_ frame: PictureAI.Frame) async throws -> (answer: (picture: CGImage, use: AIPrices.Use?), sent: PictureAI.Sent) {
                        let sent = try PictureAI.Sent(covered, frame: frame, edge: edge)
                        try Task.checkCancellation()
                        return (try await PictureAI.change(sent, words: words, service: kept.service, model: model.id, key: key), sent)
                    }
                    let answer: (picture: CGImage, use: AIPrices.Use?), sent: PictureAI.Sent
                    do { (answer, sent) = try await ask(frame) } catch PictureAI.Problem.unfit(let words) {
                        // This model does not take every shape and size.
                        guard let plain = PictureAI.Frame(for: size, kept.service, isPlain: true) else { throw PictureAI.Problem.unfit(words) }
                        (answer, sent) = try await ask(plain)
                    }
                    let frame = sent.frame
                    let place = CGRect(x: frame.place.minX / CGFloat(frame.width), y: frame.place.minY / CGFloat(frame.height), width: frame.place.width / CGFloat(frame.width), height: frame.place.height / CGFloat(frame.height))
                    guard let merge = PictureMerge(answer.picture, over: picture, seen: sent.picture, place: place, keepsShape: hasShadow) else { throw PictureAI.Problem.noPicture }
                    async let before = Self.lines(in: merge.before, reader), after = Self.lines(in: merge.after, reader)
                    return (merge, merge.merged(words: PictureMerge.otherWords(await before, await after)), answer.use)
                }
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                AIPrices.shared.learn(result.use, model, kept.service)
                // Not in the middle of a drag or a word.
                while !Task.isCancelled, NSEvent.pressedMouseButtons != 0 && self?.window?.isKeyWindow == true || self?.window?.firstResponder is NSTextView { try? await Task.sleep(for: .milliseconds(100)) }
                guard let self, goingOn === change else { return }
                stopChange()
                func show(_ picture: CGImage) {
                    self.show(changed: NSImage(cgImage: picture, size: CGSize(width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale)), hasShadow: hasShadow)
                }
                if let picture = result.picture { return show(picture) }
                // It was paid for, so nobody but the person throws it away.
                state.showToast(icon: "sparkles", "The picture from \(kept.service.name) looks the same", seconds: 12, action: .init(title: "Use it anyway") { [weak self] in
                    guard let self, canvasView.image === image, let whole = result.merge.whole() else { return }
                    show(whole)
                })
            } catch {
                guard let self, goingOn === change else { return }
                stopChange()
                guard !(error is CancellationError) else { return state.hideToast() }
                if error as? PictureAI.Problem == .modelGone { return await replace(model, of: kept.service) }
                changeFailed(error as? PictureAI.Problem ?? .other(""), kept.service)
            }
        }
    }

    /// None when reading fails: then the pixels alone say what is new.
    nonisolated private static func lines(in picture: CGImage, _ reader: TextReader) async -> [RecognizedTextBlock] {
        let reading = Task.detached(priority: .userInitiated) { try await reader.accurate(TextPage(picture)) }
        return (try? await OCRService.answer(of: reading, within: .seconds(20))) ?? []
    }

    private func show(changed picture: NSImage, hasShadow: Bool) {
        // What the original in Recents should have on it.
        if saveWorkItem != nil { saveDocument(waits: true) }
        // Without its covers it must not lie there.
        lacksOriginal = documentURL == nil || isUnstored
        cutouts.setObject(false, forKey: picture)
        remade.setObject(true, forKey: picture)
        state.askWords = ""
        canvasView.replace(with: picture, hasShadow: hasShadow)
        Haptics.tap()
        state.showToast(icon: "sparkles", "Changed", seconds: 8, action: .init(title: .plain(Self.undo)) { [weak self] in
            guard let self, canvasView.canUndoJoin else { return }
            canvasView.performUndo()
            state.showToast(icon: "arrow.uturn.backward", "The old picture is back")
        })
    }

    /// True when there was one.
    @discardableResult
    private func stopChange() -> Bool {
        guard let change = goingOn else { return false }
        goingOn = nil
        state.isChanging = false
        showWhatGoesOn()
        change.task?.cancel()
        return true
    }

    /// Cropped, joined or undone meanwhile: what comes back would be for
    /// another picture.
    private func stopChangeWhenOld() {
        guard let goingOn, goingOn.image !== canvasView.image else { return }
        stopChange()
        state.showToast(icon: "xmark.circle", Self.stopped, seconds: 4)
        // "Cropped to 300 x 200" comes right after it.
        state.addition = Self.stopped
        DispatchQueue.main.async { [state] in state.addition = nil }
    }
    private static let stopped: LocalizedStringResource = "The change with AI was stopped"

    private func replace(_ model: PictureAI.Model, of service: PictureAI.Service) async {
        state.showToast(icon: EditorState.Toast.busy, "\(service.name) does not have \(model.shortTitle) any more\u{2026}", stays: true)
        await AIKey.shared.drop(model)
        guard let new = AIKey.shared.kept?.model, new != model else { return changeFailed(.noModel, service) }
        state.showToast(icon: "sparkles", "\(service.name) does not have \(model.shortTitle) any more. Now it is \(new.shortTitle)", seconds: 12, action: .init(title: "Try again") { [weak self] in
            if self?.state.askShown == false { self?.askForChange() }
        })
    }

    private func changeFailed(_ problem: PictureAI.Problem, _ service: PictureAI.Service) {
        let name = service.name
        func say(_ message: LocalizedStringResource, _ title: LocalizedStringResource? = nil, _ run: @escaping @MainActor () -> Void = {}) {
            state.showToast(icon: "exclamationmark.triangle", message, seconds: title == nil ? 6 : 12, action: title.map { .init(title: $0, run: run) })
        }
        /// The words are still there.
        func again(_ message: LocalizedStringResource) { say(message, "Try again") { [weak self] in if self?.state.askShown == false { self?.askForChange() } } }
        func newKey(_ message: LocalizedStringResource) { say(message, "New key") { [state] in state.asksForKey = true } }
        switch problem {
        case .offline: again("Could not reach \(name)")
        case .slow: again("\(name) took too long")
        case .busy: again("\(name) is busy")
        case .wrongKey: newKey("\(name) does not accept the key")
        case .noKey: newKey("Could not read your key")
        case .noCredit where service == .google: say("\(name) needs a payment method", "Set up payment") { NSWorkspace.shared.open(service.accountPage) }
        case .noCredit: say("There is no credit at \(name)", "Add credit") { NSWorkspace.shared.open(service.accountPage) }
        case .notVerified: say("\(name) wants to know who you are first", "Open \(name)") { NSWorkspace.shared.open(service.verifyPage) }
        case .refused: again("\(name) refused this change")
        case .noPicture: again("\(name) sent no picture back")
        case .modelGone, .noModel, .noList: say("\(name) has no model for this now")
        case .tooLong: say("This picture is too long")
        case .other(let words), .unfit(let words): again(words.isEmpty ? "The picture could not be changed" : "\(name) says: \(String(words.prefix(110)))")
        }
    }

    /// Toggle: translates the capture IN PLACE. Paragraphs are grouped from
    /// OCR lines, translated on-device, and painted over the original text
    /// in the sampled background color with auto-fitted type. Pressing
    /// cmd+T again removes the patches.
    private var translationPatchIds: Set<UUID> = []
    private var isTranslating = false

    /// First press opens the language pair popover (preselected from the
    /// last-used pair, Settings, or the system language); second press while
    /// patches are visible restores the original text.
    func translateCapture() {
        if removeTranslationPatches() { return }
        state.translationDefaultSource = translationSourceLanguage()
        state.translationDefaultTarget = translationTargetLanguage()
        state.translationPickerShown = true
    }

    /// Called by the popover's Translate button with the picked pair.
    func performTranslate(source: Locale.Language?, target: Locale.Language?) {
        preferences.translationLastSource = source?.maximalIdentifier ?? "auto"
        if let target {
            preferences.translationLastTarget = target.maximalIdentifier
        }
        translateInPlace(transform: nil, source: source, target: target)
    }

    /// Removes visible translation patches; true when there were any.
    private func removeTranslationPatches() -> Bool {
        let existing = translationPatchIds.filter { id in canvasView.annotations.contains { $0.id == id } }
        guard !existing.isEmpty else { return false }
        canvasView.removeAnnotations(ids: existing)
        translationPatchIds = []
        Haptics.tap()
        state.showToast(icon: "translate", "Original text restored")
        return true
    }

    /// `transform` overrides the translation step (dev previews use it to
    /// bypass the Translation framework and the language popover).
    func translateInPlace(transform: (([String]) -> [String])?) {
        translateInPlace(transform: transform, source: nil, target: translationTargetLanguage())
    }

    private func translateInPlace(transform: (([String]) -> [String])?, source: Locale.Language?, target: Locale.Language?) {
        if removeTranslationPatches() { return }
        let image = canvasView.coveredImage(), covers = canvasView.coveredAreas, original = canvasView.image
        // Two at the same time would lie on top of each other.
        guard !isTranslating, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        isTranslating = true
        state.showToast(icon: "translate", "Reading text\u{2026}", stays: true)

        Task { [weak self] in
            guard let self else { return }
            guard let blocks = try? await ocrService.lines(in: image) else {
                isTranslating = false
                return state.showToast(icon: "exclamationmark.triangle", "Could not read the text")
            }
            AppState.debugLog("translate: OCR returned \(blocks.count) blocks")
            guard !blocks.isEmpty else {
                isTranslating = false
                state.showToast(icon: "text.magnifyingglass", "No text found")
                return
            }

            let paragraphs = Self.groupIntoParagraphs(blocks, imageSize: image.size, pixelSize: CGSize(width: cgImage.width, height: cgImage.height))
            AppState.debugLog("translate: \(paragraphs.count) paragraphs")
            let texts = paragraphs.map(\.text)

            let imageSize = image.size
            let apply: (Result<[String], Error>) -> Void = { [weak self] result in
                guard let self else { return }
                let translated: [String]
                switch result {
                case .success(let texts): translated = texts
                case .failure(let error):
                    isTranslating = false
                    state.showToast(icon: "translate", Self.whyNotTranslated(error, texts, to: target), seconds: 4)
                    return
                }
                Task { @MainActor [weak self] in
                    // Typography analysis renders candidate weights per
                    // paragraph; keep that work off the main thread.
                    let typography = await Task.detached(priority: .userInitiated) {
                        paragraphs.map {
                            TranslationTypography.analyze(lines: $0.lines, in: cgImage, imageSize: imageSize)
                        }
                    }.value
                    guard let self else { return }
                    isTranslating = false
                    // Cropped or joined meanwhile: these places are for another picture.
                    guard canvasView.image === original else {
                        state.showToast(icon: "translate", "The picture changed. Please translate it again")
                        return
                    }
                    // What was covered meanwhile must not come back in it.
                    guard covers == canvasView.coveredAreas else { return translateInPlace(transform: transform, source: source, target: target) }
                    let patches = zip(zip(paragraphs, typography), translated).map { pair, text in
                        TranslationPatchAnnotation(bounds: pair.0.rect, text: text, typography: pair.1)
                    }
                    canvasView.addAnnotations(patches)
                    AppState.debugLog("translate: \(patches.count) patches applied")
                    translationPatchIds = Set(patches.map(\.id))
                    Clipboard.copy(translated.joined(separator: "\n\n"))
                    Haptics.tap()
                    state.showToast(icon: "translate", "Translated. \u{2318}T brings the original back")
                }
            }

            if let transform {
                apply(.success(transform(texts)))
            } else {
                state.showToast(icon: "translate", "Translating\u{2026}", stays: true)
                state.requestTranslation(texts, source: source, target: target, completion: apply)
            }
        }
    }

    static func whyNotTranslated(_ error: Error, _ texts: [String], to target: Locale.Language?) -> LocalizedStringResource {
        switch error {
        case is CancellationError, TranslationError.alreadyCancelled: return "Canceled"
        case TranslationError.notInstalled: return "These languages are not on this Mac yet"
        case TranslationError.unableToIdentifyLanguage, TranslationError.nothingToTranslate: return "Could not find the language. Please choose it"
        case TranslationError.unsupportedLanguagePairing, TranslationError.unsupportedSourceLanguage, TranslationError.unsupportedTargetLanguage:
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(texts.joined(separator: "\n"))
            if let code = target?.languageCode?.identifier, recognizer.dominantLanguage?.rawValue.hasPrefix(code) == true {
                return Locale.words.localizedString(forLanguageCode: code).map { "This text is already in \($0)" } ?? "This text is already in this language"
            }
            return "This Mac cannot translate between these languages"
        default: return "Could not translate. Please try again"
        }
    }

    /// Popover source preselection: last-used, or auto-detect (nil).
    private func translationSourceLanguage() -> Locale.Language? {
        let last = preferences.translationLastSource
        return last == "auto" ? nil : Locale.Language(identifier: last)
    }

    /// Popover target preselection: last-used beats the Settings choice,
    /// which beats the primary system language. Explicit target also beats
    /// the framework's guess against the preferred languages list, which
    /// happily lands on unexpected languages.
    private func translationTargetLanguage() -> Locale.Language? {
        if !preferences.translationLastTarget.isEmpty {
            return Locale.Language(identifier: preferences.translationLastTarget)
        }
        let setting = preferences.translationTarget
        if setting != "auto" {
            return Locale.Language(identifier: setting)
        }
        guard let primary = Locale.preferredLanguages.first else { return nil }
        return Locale.Language(identifier: primary)
    }

    struct Paragraph {
        var rect: CGRect
        var text: String
        var lines: [ParagraphLine]
    }

    /// Groups OCR lines (pixel coords, top-left origin) into paragraphs in
    /// canvas coordinates: adjacent baselines with overlapping x-ranges.
    nonisolated static func groupIntoParagraphs(_ blocks: [RecognizedTextBlock], imageSize: CGSize, pixelSize: CGSize) -> [Paragraph] {
        let sx = imageSize.width / max(pixelSize.width, 1)
        let sy = imageSize.height / max(pixelSize.height, 1)

        let lines = blocks.map { block in
            ParagraphLine(
                rect: CGRect(
                    x: block.bounds.minX * sx,
                    y: imageSize.height - (block.bounds.minY + block.bounds.height) * sy,
                    width: block.bounds.width * sx,
                    height: block.bounds.height * sy
                ),
                text: block.text
            )
        }

        var paragraphs: [(rect: CGRect, lines: [ParagraphLine], lastLine: CGRect, order: Int)] = []
        for (order, line) in lines.enumerated().sorted(by: { $0.element.rect.maxY > $1.element.rect.maxY }) { // top to bottom
            // The line above, in the same column.
            let above = paragraphs.lastIndex { last in
                let gap = last.lastLine.minY - line.rect.maxY
                let overlap = min(last.rect.maxX, line.rect.maxX) - max(last.rect.minX, line.rect.minX)
                return gap < line.rect.height * 0.85 && gap > -line.rect.height * 0.5 && overlap > min(last.rect.width, line.rect.width) * 0.3
            }
            if let above {
                paragraphs[above].rect = paragraphs[above].rect.union(line.rect)
                paragraphs[above].lines.append(line)
                paragraphs[above].lastLine = line.rect
            } else {
                paragraphs.append((line.rect, [line], line.rect, order))
            }
        }
        // As it was read: one column after the other.
        return paragraphs.sorted { $0.order < $1.order }.map { paragraph in
            Paragraph(
                rect: paragraph.rect,
                text: paragraph.lines.map(\.text).joined(separator: " "),
                lines: paragraph.lines
            )
        }
    }

    /// Several were found, and not all of them should stay.
    private func chooseSubjects() {
        guard let lift, let found = known.object(forKey: lift.original)?.things else { return }
        restoreBackground()
        let places = found.places(on: lift.original.size)
        let targets = found.all.indices.map { EditorCanvasView.PickTarget(rect: places[$0], mask: found.whole($0), label: String(localized: "Person or thing \($0 + 1)")) }
        canvasView.enterPicking(targets, allowsMultiple: true, initialSelection: lift.chosen) { [weak self] chosen in
            guard let self else { return }
            Task { await self.cutOut(chosen, of: found, from: lift.original) }
        }
        isChoosing = true
        askWhatStays("Click what should stay or go")
    }

    private func askWhatStays(_ message: LocalizedStringResource) {
        state.showToast(icon: "hand.tap", message, stays: true, action: .init(title: .plain(Self.done)) { [weak self] in self?.finishChoosing() })
    }

    private func finishChoosing() {
        guard !isChoosing || canvasView.hasPicks else { return askWhatStays("Click at least one thing that should stay") }
        canvasView.commitPicking()
    }

    private func cutOut(_ chosen: [Int], of found: PictureThings, from original: NSImage) async {
        let size = original.size, places = found.places(on: size)
        // Trimmed to what stays, with some air, unless that is nearly everything.
        let union = chosen.map { places[$0] }.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -20, dy: -20).intersection(CGRect(origin: .zero, size: size)).integral
        let isNearlyAll = union.isNull || (union.width >= size.width * 0.92 && union.height >= size.height * 0.92)
        guard let picture = original.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return liftFailed() }
        let x = CGFloat(picture.width) / size.width, y = CGFloat(picture.height) / size.height
        let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        let part = isNearlyAll ? all : CGRect(x: union.minX * x, y: (size.height - union.maxY) * y, width: union.width * x, height: union.height * y).integral.intersection(all)
        let cut = await Task.detached(priority: .userInitiated) { found.cut(chosen, from: picture, part: part) }.value
        // Cropped or undone meanwhile: this is for another picture.
        guard canvasView.image === original else { return state.hideToast() }
        guard let cut else { return liftFailed() }
        let image = NSImage(cgImage: cut, size: CGSize(width: part.width / x, height: part.height / y))
        let origin = CGPoint(x: part.minX / x, y: size.height - part.maxY / y)
        lift = Lift(original: original, lifted: image, trimOrigin: origin, chosen: chosen)
        cutouts.setObject(true, forKey: image)
        canvasView.applyImageTransition(to: image, shiftingAnnotationsBy: origin)
        Haptics.tap()
        guard found.all.count > 1 else { return state.showToast(icon: "person.and.background.dotted", "Background removed. \u{2318}U brings it back", seconds: 4) }
        state.showToast(
            icon: "person.and.background.dotted",
            chosen.count == found.all.count ? "Background removed. All \(chosen.count) things stay" : "Background removed. \(chosen.count) of \(String(found.all.count)) things stay",
            seconds: 10, action: .init(title: "Choose which") { [weak self] in self?.chooseSubjects() }
        )
    }

    private var isLifting = false
    /// Choosing between people and things, not between QR codes.
    private var isChoosing = false
    private static let done = String(localized: "Done"), undo = String(localized: "Undo")

    private func liftFailed() {
        state.showToast(icon: "exclamationmark.triangle", "The background could not be removed. Please try again")
    }

    /// The picture and the covers as they were read last.
    private var lastRead: (image: NSImage, covers: [CGRect])?
    private var qrTask: Task<Void, Never>?

    /// A new cover hides what was read before.
    private func readAgainIfNeeded() {
        guard let lastRead, lastRead.image !== canvasView.image || lastRead.covers != canvasView.coveredAreas else { return }
        if canvasView.isTextSelectionActive { canvasView.exitTextSelection() }
        detectQRCode()
    }

    /// Detects QR codes in the capture; the toolbar shows an Open button
    /// when any are present.
    private func detectQRCode() {
        let image = canvasView.image, covers = canvasView.coveredAreas
        lastRead = (image, covers)
        qrTask?.cancel()
        // A cover hides a code, it never makes one.
        guard image !== withoutCodes else { return show(codes: []) }
        qrTask = Task { [weak self] in
            // Several changes in a row are read once.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let picture = self?.canvasView.coveredImage(), let page = TextPage(picture) else { return }
            let size = picture.size, found = try? await TextHelper.places(ofCodesIn: page)
            guard let self, !Task.isCancelled else { return }
            if covers.isEmpty, found?.isEmpty == true { withoutCodes = image }
            // When it cannot be read, a code from before may be covered now.
            show(codes: (found ?? []).map { code in
                let place = code.place
                return (code.text, CGRect(x: place.minX * size.width, y: place.minY * size.height, width: place.width * size.width, height: place.height * size.height))
            })
        }
    }

    private func show(codes: [(String, CGRect)]) {
        let known = Set(qrCodes.map(\.0))
        qrCodes = codes
        if state.qrPayload != codes.first?.0 { state.qrPayload = codes.first?.0 }
        guard codes.contains(where: { !known.contains($0.0) }) else { return }
        state.showToast(
            icon: "qrcode",
            codes.count == 1 ? "QR code found. \u{2318}O opens it" : "\(codes.count) QR codes found. \u{2318}O to choose"
        )
    }

    /// The last picture in which there was none.
    private weak var withoutCodes: NSImage?
    private var qrCodes: [(String, CGRect)] = []

    func openQR() {
        if canvasView.isPickingActive {
            canvasView.exitPicking()
            return
        }
        guard !qrCodes.isEmpty else { return }
        if qrCodes.count == 1 {
            act(onQRPayload: qrCodes[0].0)
            return
        }
        let targets = qrCodes.map { payload, rect in
            EditorCanvasView.PickTarget(rect: rect, mask: nil, label: String(payload.prefix(28)))
        }
        canvasView.enterPicking(targets, allowsMultiple: false) { [weak self] chosen in
            guard let self, let index = chosen.first else { return }
            act(onQRPayload: qrCodes[index].0)
        }
    }

    private func act(onQRPayload payload: String) {
        if let url = URL(string: payload), let scheme = url.scheme,
           ["http", "https", "mailto", "tel", "facetime"].contains(scheme.lowercased()) {
            NSWorkspace.shared.open(url)
            state.showToast(icon: "qrcode", "Link opened")
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
            state.showToast(icon: "doc.on.clipboard.fill", "Code copied")
        }
    }

    /// Dev check (--test-lift-undo): image edit -> undo -> redo round trip.
    func debugVerifyImageEditUndo() {
        let before = canvasView.image
        let transparent = NSImage(size: before.size)
        transparent.lockFocus()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: 40, y: 40, width: 200, height: 200)).fill()
        transparent.unlockFocus()

        canvasView.applyImageEdit(transparent)
        let applied = canvasView.image === transparent
        let transparencyFlag = canvasView.imageHasTransparency
        canvasView.performUndo()
        let restored = canvasView.image === before
        let flagBack = !canvasView.imageHasTransparency
        canvasView.performRedo()
        let redone = canvasView.image === transparent
        canvasView.performUndo()
        AppState.debugLog("lift-undo check: applied=\(applied) flag=\(transparencyFlag) restored=\(restored) flagBack=\(flagBack) redone=\(redone)")
    }

    /// Dev hook: enters crop mode with a selection so the overlay chrome can
    /// be snapshot-verified without mouse input.
    func previewCropSelection() {
        state.tool = .crop
        let size = canvasView.image.size
        canvasView.setCropSelection(CGRect(
            x: size.width * 0.18, y: size.height * 0.22,
            width: size.width * 0.55, height: size.height * 0.5
        ))
    }

    private func applyCrop() {
        guard canvasView.applyCrop() else { return }
        if detailSearch != nil { lookForDetails() }
        Haptics.tap()
        state.tool = .annotate(canvasView.pen.isNear ? .pen : .arrow)
        let size = canvasView.image.size
        state.showToast(icon: "crop", "Cropped to \(Int(size.width)) \u{00D7} \(Int(size.height))")
    }


    // MARK: - Joining a picture

    private func pastePicture() {
        guard let picture = Self.picture(on: Clipboard.pasteboard) else {
            state.showToast(icon: "photo", "There is no picture to paste")
            return
        }
        join(picture, at: .right)
    }

    func join(_ picture: NSImage, at side: EditorCanvasView.Side) {
        guard canvasView.join(picture, at: side) else {
            state.showToast(icon: "exclamationmark.triangle", "This picture is too large to add")
            return
        }
        Haptics.tap()
        state.showToast(icon: "plus.rectangle.on.rectangle", "Picture added")
    }

    /// A picture file, or a picture that was copied out of another app.
    static func picture(on board: NSPasteboard) -> NSImage? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier]]
        if let file = board.readObjects(forClasses: [NSURL.self], options: options)?.first as? URL {
            return NSImage(contentsOf: file).flatMap { $0.size.width >= 1 && $0.size.height >= 1 ? $0 : nil }
        }
        // Copying a file of another kind puts its icon there.
        guard board.availableType(from: [.fileURL]) == nil,
              let picture = NSImage(pasteboard: board), picture.size.width >= 1, picture.size.height >= 1 else { return nil }
        return picture
    }

    // MARK: - Actions

    /// Only when somebody keeps the screenshot. The window closes as always:
    /// what goes to the Trash is the finished picture, with its covers.
    private func deleteScreenshot() {
        guard let onDelete else { return }
        window?.close()
        onDelete()
    }

    /// The annotated capture wrapped in the chosen export background.
    private func finalImage() -> NSImage {
        canvasView.commitTextEditing()
        canvasView.deselectAll()
        // With nothing on it that is the picture itself, and not a second one.
        guard !canvasView.annotations.isEmpty || canvasView.background != .none else { return canvasView.image }
        return canvasView.picture()
    }

    /// User-invoked copy confirms via the global HUD and dismisses the editor
    /// (copy is the "I'm done" action). The silent variant runs on open.
    func copyToClipboard(showToast: Bool = true) {
        if showToast { takeOpenCrop() }
        let isUnfinished = showToast && stopSearch(), isStopped = showToast && stopChange()
        Clipboard.copy(finalImage(), of: pictureID, options: preferences.clipboardOptions)
        isCopyOld = false
        if showToast {
            window?.close()
            HUD.show(icon: "doc.on.doc.fill", isUnfinished ? "Picture copied, but the search for private details was not finished" : isStopped ? "Picture copied. The change with AI was not finished" : "Picture copied", duration: isUnfinished || isStopped ? 5 : 1.8)
        }
    }

    /// What is open counts: a box that nobody confirmed is what people see.
    private func takeOpenCrop() {
        if canvasView.hasCropSelection { applyCrop() }
    }

    func saveToFile() {
        guard let window else { return }
        takeOpenCrop()
        let panel = NSSavePanel()
        let options = preferences.fileOptions
        let format = options.format
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = "\(name).\(format.rawValue)"
        panel.directoryURL = preferences.saveDirectory

        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            write(to: url, options: options)
        }
    }

    func write(to url: URL, options: ImageEncoder.Options) {
        let image = finalImage()
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let pointSize = image.size, isWritten = onWrite?(url)
        // People save and quit right after. Started here and not in the task
        // below, which cannot start any more when Captura is quitting.
        RunningWrites.count += 1
        let writing = Task.detached(priority: .userInitiated) { [isScreenshot] () -> Result<Int, Error> in
            Result {
                guard let data = ImageEncoder.data(for: source, pointSize: pointSize, options: options) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try ScreenshotMark.write(data, to: url, isScreenshot: isScreenshot)
                return data.count
            }
        }
        Task { [state] in
            let result = await writing.value
            RunningWrites.count -= 1
            switch result {
            case .success(let bytes):
                isWritten?()
                let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                state.showToast(icon: "checkmark.circle.fill", "Saved \(url.lastPathComponent) (\(size))")
            case .failure(let error):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "The picture could not be saved")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    func share(from anchor: NSView? = nil) {
        takeOpenCrop()
        // A file, not an NSImage: the receiving app would get an
        // uncompressed copy otherwise.
        let image = finalImage()
        let options = preferences.fileOptions
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = ImageEncoder.data(for: source, pointSize: image.size, options: options) else { return }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name).\(options.format.rawValue)")
        guard (try? ScreenshotMark.write(data, to: file, isScreenshot: isScreenshot)) != nil else {
            state.showToast(icon: "exclamationmark.triangle", "Sharing failed. Is the disk full?")
            return
        }
        let picker = NSSharingServicePicker(items: [file])
        if let anchor, anchor.window === window {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let contentView = window?.contentView {
            picker.show(relativeTo: contentView.bounds, of: contentView, preferredEdge: .minY)
        }
    }

    private var textReading: Task<Void, Never>?

    func performOCR() {
        if canvasView.isTextSelectionActive {
            canvasView.exitTextSelection()
            return
        }
        // The same key again: no more.
        if let textReading {
            textReading.cancel()
            self.textReading = nil
            return state.showToast(icon: "xmark.circle", "Canceled")
        }
        textReading = Task { [weak self] in
            guard let self else { return }
            let covers = canvasView.coveredAreas, original = canvasView.image
            let slow = Task { [state] in
                try await Task.sleep(for: .seconds(1))
                try Task.checkCancellation()
                state.showToast(icon: "text.viewfinder", "Reading text\u{2026}", stays: true)
            }
            let picture = canvasView.coveredImage()
            let blocks = await withTaskCancellationHandler { try? await ocrService.lines(in: picture) } onCancel: { slow.cancel() }
            slow.cancel()
            // Not in the middle of a drag or a word.
            while !Task.isCancelled, NSEvent.pressedMouseButtons != 0 && window?.isKeyWindow == true || window?.firstResponder is NSTextView { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            textReading = nil
            // Something was covered meanwhile: the text may still have it. Or
            // it was cropped, and these places are for another picture.
            guard covers == canvasView.coveredAreas, original === canvasView.image else { return performOCR() }
            guard let blocks else { return state.showToast(icon: "exclamationmark.triangle", "Could not read the text") }
            guard !blocks.isEmpty else { return state.showToast(icon: "text.magnifyingglass", "No text found") }
            canvasView.enterTextSelection(pixelBlocks: blocks)
            state.showToast(icon: "text.viewfinder", "Drag over text to copy it. Esc when done")
        }
    }

    /// The same name everywhere: in Recents, saved, shared or dragged out.
    private var name: String {
        documentURL?.deletingPathExtension().lastPathComponent ?? CaptureName.make(nil)
    }
}

/// A capture as the file that Recents keeps, made in the background: a large
/// one takes most of a second.
private final class CaptureFile: @unchecked Sendable {
    let capture: NSImage
    private let ready = DispatchGroup()
    private var data: Data?

    init(_ capture: NSImage) {
        self.capture = capture
        guard let image = capture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let size = capture.size
        DispatchQueue.global(qos: .userInitiated).async(group: ready) { [self] in
            data = ImageEncoder.losslessPNG(for: image, pointSize: size)
        }
    }

    var isReady: Bool { ready.wait(timeout: .now()) == .success }

    func wait() -> Data? {
        ready.wait()
        return data
    }
}

extension NSImage {
    /// The same picture with all its pixels in memory. One from a file is only
    /// read when it is drawn: on the main thread, and again each time macOS ran
    /// short of memory meanwhile. For a large one that is a tenth of a second.
    @MainActor
    func unpacked() async -> NSImage {
        guard representations.first is NSBitmapImageRep, let packed = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return self }
        let picture = await Task.detached(priority: .userInitiated) { ImageEncoder.scaled(packed, width: packed.width, height: packed.height) }.value
        return NSImage(cgImage: picture, size: size)
    }
}

enum Haptics {
    /// Subtle trackpad tick for mode changes and snaps.
    static func tap() {
        // Nobody should feel a test.
        guard !TestRun.isActive else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }
}

extension EditorWindowController: NSWindowDelegate {
    /// The last changes, and the finished picture for Recents. A joined
    /// picture can take a second or two to write, and nobody should look at a
    /// window that hangs: until then `image` stands in for it.
    private func store(_ image: NSImage) {
        func finish() {
            if saveWorkItem != nil || isUnstored { saveDocument(waits: true, finished: image) }
            if isUnstored {
                onHold?(image)
                HUD.show(icon: "externaldrive.badge.exclamationmark", "The changes could not be kept. Is the disk full?", duration: 5, untilSeen: true)
            } else {
                onHold?(nil)
            }
            onExportPreview?(image)
        }
        guard !Self.isQuitting, saveWorkItem != nil, canvasView.capture !== savedCapture else { return finish() }
        saveWorkItem?.cancel()
        onHold?(image)
        let capture = canvasView.capture
        let file = captureFile.flatMap { $0.capture === capture ? $0 : nil } ?? CaptureFile(capture)
        captureFile = file
        RunningWrites.count += 1
        let task = Task {
            _ = await Task.detached(priority: .userInitiated) { file.wait() }.value
            if isKept?() != false { finish() }
            RunningWrites.count -= 1
            if let documentURL { Self.storing[documentURL] = nil }
        }
        if let documentURL { Self.storing[documentURL] = task }
    }

    /// The person goes to another window, often to paste. The clipboard, the
    /// saved file and a picture kept on top still show this one as it was:
    /// someone who has covered a password would give it away.
    func windowDidResignKey(_ notification: Notification) {
        hasLeft = true
        passOn()
    }

    func windowDidBecomeKey(_ notification: Notification) { hasLeft = false }

    private func passOn() {
        guard isCopyOld else { return }
        // This comes back here when it is done.
        if saveWorkItem != nil { saveDocument() }
        guard isCopyOld else { return }
        let image = canvasView.picture(), isInRecents = documentURL != nil && isKept?() != false
        if Clipboard.holds(pictureID) { Clipboard.copy(image, of: pictureID, options: preferences.clipboardOptions) }
        let isWaiting = isInRecents && saveWorkItem != nil
        if isInRecents, !isWaiting, !isUnstored { onExportPreview?(image) }
        // An open crop box, or a joined picture that is still being written.
        isCopyOld = isWaiting || canvasView.hasCropSelection
    }

    func windowWillClose(_ notification: Notification) {
        // Flush any pending edits before the session goes away.
        canvasView.commitTextEditing()
        takeOpenCrop()
        let isInRecents = didEdit && isKept?() != false, isOnClipboard = isCopyOld && Clipboard.holds(pictureID)
        if isInRecents || isOnClipboard {
            let image = finalImage()
            if isInRecents { store(image) }
            // The clipboard still has this picture as it was, without the
            // changes. Someone who covered a password would paste it.
            if isOnClipboard { Clipboard.copy(image, of: pictureID, options: preferences.clipboardOptions) }
        }
        isCopyOld = false
        tools.save()
        savePadding()
        if stopSearch() { HUD.show(icon: "eye.slash", "The search for private details was not finished", duration: 4) }
        if stopChange() { HUD.show(icon: "sparkles", Self.stopped, duration: 4) }
        textReading?.cancel()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        AppPresence.closed(self)
        // This can be the last reference, and the close is still running in
        // AppKit and often in the SwiftUI button that asked for it. Let go
        // once they are done, or they touch freed memory.
        DispatchQueue.main.async { Self.controllers.removeAll { $0 === self } }
    }
}
