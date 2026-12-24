import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import Vision

final class EditorWindowController: NSWindowController {
    private let canvasView: EditorCanvasView
    private let ocrService: OCRService
    private let preferences: Preferences
    private let state = EditorState()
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

    /// Receives the edited render (annotations + framing) so the Recents
    /// thumbnail can be refreshed. Set by the opener that owns the history item.
    var onExportPreview: ((NSImage) -> Void)?
    /// A picture was joined to the capture (or that was undone): this file is
    /// the capture now, with this shadow margin. False when it was not kept.
    var onCaptureChanged: ((Data, CGFloat) -> Bool)?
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
    /// The disk did not take the last changes.
    private var isUnstored = false
    /// The capture that is on the disk, and a newer one on its way there.
    private var savedCapture: NSImage
    private var captureFile: CaptureFile?
    /// Files of screenshots get the mark of macOS.
    var isScreenshot = true

    private static var controllers: [EditorWindowController] = []

    #if DEBUG
    var testCanvas: EditorCanvasView { canvasView }
    var testState: EditorState { state }
    func testKey(_ event: NSEvent) -> Bool { handleKeyEvent(event) }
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
        // Always dark, like a darkroom: the picture is what should glow.
        window.appearance = NSAppearance(named: .darkAqua)

        super.init(window: window)

        Self.controllers.append(self)
        window.delegate = self
        setupUI()
        bindState()
        restoreDocument()
        detectQRCode()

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

        state.backdropImage = Self.backdrop(canvasView.pictureForBackground)
        state.glow = Self.backdrop(Self.backdrop(canvasView.image), side: 8)

        canvasView.onAnnotationsChanged = { [weak self] in
            guard let self else { return }
            state.canUndo = !canvasView.undoActions.isEmpty
            state.canRedo = !canvasView.redoActions.isEmpty
            scheduleDocumentSave()
            showSelectedCover()
            readAgainIfNeeded()
            NSAccessibility.post(element: canvasView, notification: .layoutChanged)
        }
        shownImage = canvasView.image
        cutouts.setObject(false, forKey: canvasView.image)
        canvasView.onImageChanged = { [weak self] image in
            guard let self else { return }
            if cutouts.object(forKey: image) == nil { cutouts.setObject(shownImage.flatMap(cutouts.object) ?? false, forKey: image) }
            shownImage = image
            state.backdropImage = Self.backdrop(canvasView.pictureForBackground)
            // The glow looks glitchy when built from a transparent image
            // (after subject lift); keep the last opaque one.
            if !canvasView.imageHasTransparency {
                state.glow = Self.backdrop(Self.backdrop(image), side: 8)
            }
            state.isSubjectLifted = image === liftSession?.lifted
            showStyle() // sizes go with the size of the picture
        }
        canvasView.onStrokeWidthChosen = { [weak self] mark in
            guard let self, let tool = mark.tool else { return }
            let width = Double(mark.strokeWidth / canvasView.markScale)
            remember(tool) { $0.strokeWidth = width }
        }
        canvasView.onSelectionChanged = { [weak self] in
            self?.syncStateFromSelection()
        }
        canvasView.onCropCommit = { [weak self] in
            self?.applyCrop()
        }
        canvasView.onAdjustStrokeWidth = { [weak self] delta in
            guard let self else { return }
            let widths = canvasView.strokeWidths, newWidth = min(widths.upperBound, max(widths.lowerBound, state.strokeWidth + delta))
            guard newWidth != state.strokeWidth else { return }
            state.strokeWidth = newWidth
            state.showToast(icon: "lineweight", "Thickness \(Int(newWidth))")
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
            performTranslate: { [weak self] source, target in
                self?.performTranslate(source: source, target: target)
            }
        )

        let rootView = EditorRootView(state: state, canvasView: canvasView, actions: actions)
        let hosting = NSHostingView(rootView: rootView)
        // The toolbar belongs to the window, the rest of its size to us.
        hosting.sceneBridgingOptions = [.toolbars]
        hosting.sizingOptions = .minSize
        hosting.frame = window.contentView!.bounds
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
    }

    /// The blurred echo behind the canvas needs no detail; blurring the full
    /// capture there cost a second 30 MB copy on the graphics chip.
    private static func backdrop(_ image: NSImage, side: CGFloat = 480) -> NSImage {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let factor = min(1, side / CGFloat(max(source.width, source.height, 1)))
        // Looking for see-through pixels first would take longer than this.
        let small = ImageEncoder.scaled(source, width: max(1, Int(CGFloat(source.width) * factor)), height: max(1, Int(CGFloat(source.height) * factor)), alpha: true)
        return NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
    }

    private func bindState() {
        // The first values are what was remembered, not a choice.
        isShowingSelection = true
        defer { isShowingSelection = false }
        state.$tool
            .removeDuplicates()
            .sink { [weak self] tool in
                guard let self else { return }
                if canvasView.isTextSelectionActive {
                    canvasView.exitTextSelection()
                }
                if case .annotate(let annotationTool) = tool { styledTool = annotationTool }
                defer { showStyle() }
                switch tool {
                case .select:
                    canvasView.mode = .select
                case .crop:
                    canvasView.mode = .crop
                case .annotate(let annotationTool):
                    canvasView.mode = .tool(annotationTool)
                }
                // Keep keyboard shortcuts live after palette clicks.
                window?.makeFirstResponder(canvasView)
            }
            .store(in: &cancellables)

        state.$tool
            .removeDuplicates()
            .dropFirst()
            .sink { _ in Haptics.tap() }
            .store(in: &cancellables)

        state.$color
            .sink { [weak self] color in
                guard let self else { return }
                canvasView.currentColor = NSColor(color)
                guard !isShowingSelection else { return }
                let tool = chosenKind
                canvasView.applyColorToSelection(NSColor(color))
                if let tool { remember(tool) { $0.color = AnnotationStore.rgba(NSColor(color)) } }
            }
            .store(in: &cancellables)

        chosenCover = preferences.toolStyles["blur"]?.color.map { Color(nsColor: AnnotationStore.color($0)) }
        state.coverColor = chosenCover
        state.$coverColor
            .removeDuplicates()
            .sink { [weak self] color in
                guard let self else { return }
                let cover = Self.cover(color)
                canvasView.currentCoverColor = cover
                guard !isShowingSelection, color != chosenCover else { return }
                chosenCover = color
                canvasView.applyCoverToSelection(cover)
                rememberCover()
            }
            .store(in: &cancellables)

        state.$strokeWidth
            .sink { [weak self] width in
                guard let self else { return }
                canvasView.currentStrokeWidth = CGFloat(width)
                guard !isShowingSelection else { return }
                canvasView.applyStrokeWidthToSelection(CGFloat(width))
                let share = width / Double(canvasView.markScale)
                if let tool = chosenKind { remember(tool) { $0.strokeWidth = share } }
            }
            .store(in: &cancellables)

        state.$arrowHeadLength
            .sink { [weak self] length in
                guard let self else { return }
                canvasView.currentArrowHeadLength = CGFloat(length)
                guard !isShowingSelection else { return }
                canvasView.applyArrowHeadLengthToSelection(CGFloat(length))
            }
            .store(in: &cancellables)

        state.$background
            .dropFirst()
            .sink { [weak self] background in
                self?.canvasView.background = background
                self?.scheduleDocumentSave()
            }
            .store(in: &cancellables)

        state.$backgroundPadding
            .dropFirst()
            .sink { [weak self] padding in
                guard let self else { return }
                canvasView.backgroundPadding = CGFloat(padding)
                scheduleDocumentSave()
                guard !isRestoring else { return }
                newPadding = padding
                saveLooksSoon()
            }
            .store(in: &cancellables)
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
        guard documentURL != nil else { return }
        didEdit = true
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveDocument() }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Writes the current annotations + framing to the sidecar, or removes it
    /// when there is nothing worth restoring.
    private func saveDocument(waits: Bool = false) {
        guard let documentURL else { return }
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard isKept?() != false else { return }
        guard saveCapture(waits: waits) else {
            // Not ready yet, it tries again; or the disk did not take it.
            if saveWorkItem == nil { markUnstored() }
            return
        }

        // A removed background is not saved (U redoes it), and removing it
        // also trims the picture; save as if it had not happened, so the
        // annotations land in the right place on the untrimmed capture.
        let trim = state.isSubjectLifted ? liftSession?.trimOrigin ?? .zero : .zero
        let size = state.isSubjectLifted ? liftSession?.original.size ?? canvasView.image.size : canvasView.image.size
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
            guard let data = try? JSONEncoder().encode(document), (try? data.write(to: documentURL, options: .atomic)) != nil else { return markUnstored() }
            if document.isIncomplete == true { onWhole?(canvasView.picture()) }
        }
        guard isUnstored else { return }
        isUnstored = false
        onHold?(nil)
    }

    /// Without its marks the file still shows what was covered: from now on
    /// Recents gives the picture as it is here.
    private func markUnstored() {
        isUnstored = true
        onHold?(canvasView.picture())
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
        guard let onCaptureChanged else { return false }
        guard let data = file.wait(), onCaptureChanged(data, canvasView.shadowMargin) else { return false }
        savedCapture = capture
        return true
    }

    /// Reflects the selected annotation's style into the palette controls so
    /// editing the sliders/swatches tweaks what's selected.
    private var isShowingSelection = false

    private func showSelectedCover() {
        let wasShowing = isShowingSelection
        isShowingSelection = true
        defer { isShowingSelection = wasShowing }
        let isCover = canvasView.hasSelection ? canvasView.selectedAnnotations.allSatisfy { $0 is BlurAnnotation } : nil
        if state.selectionIsCover != isCover { state.selectionIsCover = isCover }
        // Looking at an old blur must not turn the next cover into one.
        let shown = isCover == true ? canvasView.selectedAnnotations.first as? BlurAnnotation : nil
        let cover = shown.map { $0.isSolid ? Color(nsColor: $0.color) : nil } ?? chosenCover
        if state.coverColor != cover { state.coverColor = cover }
    }

    /// One fixed, opaque value: nothing may shine through.
    private static func cover(_ color: Color?) -> NSColor {
        color.map { NSColor($0) }.map { ($0.usingColorSpace(.sRGB) ?? $0).withAlphaComponent(1) } ?? .clear
    }

    /// The last choice for covers, kept for the next ones.
    private var chosenCover: Color?

    private func rememberCover() {
        remember(.blur) { $0 = ToolStyle(color: chosenCover.map { AnnotationStore.rgba(NSColor($0)) }) }
    }

    // MARK: - What each tool remembers

    /// The tool whose color and thickness are shown, also while cropping.
    private var styledTool = AnnotationTool.arrow
    /// Choices that are not in the settings yet.
    private var newStyles: [String: ToolStyle] = [:]
    private var newPadding: Double?
    private var isRestoring = false
    private var lookSave: DispatchWorkItem?

    private func style(of tool: AnnotationTool) -> ToolStyle {
        newStyles[tool.rawValue] ?? preferences.toolStyles[tool.rawValue] ?? ToolStyle()
    }

    /// What a new color or thickness is for: the kind of mark that is
    /// selected or typed, or else the tool. Nil when several kinds are
    /// selected: then it is only for those marks.
    private var chosenKind: AnnotationTool? {
        if canvasView.isEditingText { return .text }
        let kinds = Set(canvasView.selectedAnnotations.map(\.tool))
        return kinds.isEmpty ? styledTool : kinds.count == 1 ? kinds.first! : nil
    }

    private func remember(_ tool: AnnotationTool, _ change: (inout ToolStyle) -> Void) {
        var style = style(of: tool)
        change(&style)
        newStyles[tool.rawValue] = style
        saveLooksSoon()
    }

    /// Not at once: the color wheel and the slider send dozens of values.
    private func saveLooksSoon() {
        lookSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.saveLooks() }
        lookSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: save)
    }

    private func saveLooks() {
        lookSave?.cancel()
        lookSave = nil
        if !newStyles.isEmpty { preferences.toolStyles.merge(newStyles) { $1 } }
        newStyles = [:]
        if let newPadding { preferences.backgroundPadding = newPadding }
        newPadding = nil
    }

    /// The look of the tool, when no mark is selected that has its own.
    private func showStyle() {
        guard !canvasView.hasSelection, !canvasView.isEditingText else { return }
        let wasShowing = isShowingSelection
        isShowingSelection = true
        defer { isShowingSelection = wasShowing }
        let style = style(of: styledTool), scale = canvasView.markScale
        if styledTool != .blur {
            state.color = Color(nsColor: style.color.map(AnnotationStore.color) ?? (styledTool == .highlight ? .systemYellow : .systemRed))
        }
        state.strokeWidth = min(12, max(1, style.strokeWidth ?? 3)) * Double(scale)
        state.arrowHeadLength = 18 * Double(scale)
    }

    private func syncStateFromSelection() {
        // Showing a style in the palette must not apply it: with several
        // annotations selected, all of them took the first one's color.
        isShowingSelection = true
        defer { isShowingSelection = false }
        showSelectedCover()
        guard let selected = canvasView.selectedAnnotations.first else { return showStyle() }
        if !(selected is BlurAnnotation) {
            state.color = Color(nsColor: selected.color)
        }
        if selected.supportsStrokeControl {
            state.strokeWidth = Double(selected.strokeWidth)
        }
        if let arrow = selected as? ArrowAnnotation {
            state.arrowHeadLength = Double(arrow.headLength)
        }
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
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if mods.contains(.command) {
            guard mods.subtracting([.command, .shift]).isEmpty else { return false }
            if event.keyCode == 51 || event.keyCode == 117 {
                if !event.isARepeat { deleteScreenshot() }
                return true
            }
            switch key {
            case "z":
                mods.contains(.shift) ? canvasView.performRedo() : canvasView.performUndo()
            case "a":
                canvasView.selectAll()
            case "d":
                canvasView.duplicateSelected()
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
        case 51, 117: // Delete, Forward Delete
            canvasView.deleteSelected()
            return true
        case 123, 124, 125, 126: // Arrow keys nudge the selection
            guard canvasView.hasSelection else { return false }
            let step: CGFloat = mods.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 123: canvasView.nudgeSelection(dx: -step, dy: 0)
            case 124: canvasView.nudgeSelection(dx: step, dy: 0)
            case 125: canvasView.nudgeSelection(dx: 0, dy: -step) // down (unflipped canvas)
            default: canvasView.nudgeSelection(dx: 0, dy: step)
            }
            return true
        case 36, 76: // Return, Enter: commit picks / apply pending crop
            if canvasView.isPickingActive {
                canvasView.commitPicking()
                return true
            }
            if case .crop = canvasView.mode, canvasView.hasCropSelection {
                applyCrop()
                return true
            }
            return false
        case 53: // Escape
            if canvasView.isPickingActive {
                canvasView.exitPicking()
                state.showToast(icon: "xmark.circle", "Canceled")
                return true
            }
            if canvasView.isTextSelectionActive {
                canvasView.exitTextSelection()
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

        switch key {
        case "c":
            state.tool = .crop
            return true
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
            if let tool = AnnotationTool.tool(forKey: key) {
                state.tool = .annotate(tool)
                return true
            }
            return false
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

    /// One computed lift per source image: detection results plus the
    /// applied output, so U toggles between original and lifted instantly.
    private struct LiftSession {
        struct SubjectHit {
            let instance: Int
            let mask: CGImage
            let rect: CGRect
        }
        let original: NSImage
        let observation: VNInstanceMaskObservation
        let handler: VNImageRequestHandler
        let hits: [SubjectHit]
        var lifted: NSImage?
        var trimOrigin: CGPoint = .zero
        var chosen: [Int] = []
    }
    private var liftSession: LiftSession?

    /// Toggle: cuts the chosen subjects onto a transparent background,
    /// auto-trimmed to their bounds (with breathing room), or restores the
    /// original untrimmed capture. Several subjects enter pick mode.
    func liftSubject() {
        if canvasView.isPickingActive {
            canvasView.exitPicking()
            return
        }

        // Toggle off: currently showing the lifted result.
        if let session = liftSession, let lifted = session.lifted, canvasView.image === lifted {
            canvasView.applyImageTransition(
                to: session.original,
                shiftingAnnotationsBy: CGPoint(x: -session.trimOrigin.x, y: -session.trimOrigin.y)
            )
            Haptics.tap()
            state.showToast(icon: "person.and.background.dotted", "Background restored")
            return
        }

        // Same source as the cached session: reuse detection.
        if let session = liftSession, canvasView.image === session.original {
            if session.hits.count == 1 {
                applyLift(chosen: [0])
            } else {
                enterSubjectPicking(session)
            }
            return
        }

        // Fresh detection for the current image.
        liftSession = nil
        state.showToast(icon: "person.and.background.dotted", "Looking for people and things\u{2026}")
        let original = canvasView.image
        guard let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> (VNInstanceMaskObservation, VNImageRequestHandler, [LiftSession.SubjectHit])? in
                let request = VNGenerateForegroundInstanceMaskRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    return nil
                }
                guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }

                var hits: [LiftSession.SubjectHit] = []
                for instance in observation.allInstances {
                    guard let buffer = try? observation.generateScaledMaskForImage(forInstances: [instance], from: handler) else { continue }
                    let ciImage = CIImage(cvPixelBuffer: buffer)
                    let gray = CGColorSpaceCreateDeviceGray()
                    guard let mask = CIContext().createCGImage(ciImage, from: ciImage.extent, format: .L8, colorSpace: gray) else { continue }
                    guard let rect = Self.maskBounds(mask, imageSize: original.size) else { continue }
                    hits.append(LiftSession.SubjectHit(instance: instance, mask: mask, rect: rect))
                }
                guard !hits.isEmpty else { return nil }
                return (observation, handler, hits)
            }.value

            guard let self else { return }
            guard let (observation, handler, hits) = result else {
                state.showToast(icon: "person.slash", "Nothing found to cut out")
                return
            }
            guard canvasView.image === original else { return }
            liftSession = LiftSession(original: original, observation: observation, handler: handler, hits: hits)

            if hits.count == 1 {
                applyLift(chosen: [0])
            } else {
                enterSubjectPicking(liftSession!)
                state.showToast(icon: "person.2", "\(hits.count) found. Click to choose, then press Return")
            }
        }
    }

    /// The covers that the last "Hide private details" made.
    private var detailCovers: Set<UUID> = []
    private var isLookingForDetails = false

    /// Covers faces and private text (see `PrivateDetails`) as one undoable
    /// step. The covers are like any other; pressing again takes them away.
    func hideDetails() {
        let existing = detailCovers.filter { id in canvasView.annotations.contains { $0.id == id } }
        if !existing.isEmpty {
            canvasView.removeAnnotations(ids: existing)
            detailCovers = []
            Haptics.tap()
            state.showToast(icon: "eye", "Covers removed")
            return
        }
        guard !isLookingForDetails else { return }
        isLookingForDetails = true
        state.showToast(icon: "eye.slash", "Looking for private details\u{2026}", stays: true)
        let image = canvasView.image
        let picture = canvasView.coveredImage().cgImage(forProposedRect: nil, context: nil, hints: nil)

        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { picture.map { PrivateDetails.find(in: $0, size: image.size) } }.value
            guard let self else { return }
            isLookingForDetails = false
            // Cropped or undone meanwhile: these places are for another picture.
            guard canvasView.image === image else { return hideDetails() }
            let inside = CGRect(origin: .zero, size: image.size)
            let solid = Self.cover(chosenCover ?? .black)
            let covers = (found?.text ?? []).map { BlurAnnotation(bounds: $0.intersection(inside), color: solid) }
                + (found?.faces ?? []).map { BlurAnnotation(bounds: $0.intersection(inside), blurRadius: max(12, $0.width / 6)) }
            guard !covers.isEmpty else {
                state.showToast(icon: "eye", "Nothing found. Please check yourself.")
                return
            }
            canvasView.addAnnotations(covers)
            detailCovers = Set(covers.map(\.id))
            Haptics.tap()
            state.showToast(icon: "eye.slash", "\(covers.count) covered. Please check the rest.")
        }
    }

    /// Toggle: translates the capture IN PLACE. Paragraphs are grouped from
    /// OCR lines, translated on-device, and painted over the original text
    /// in the sampled background color with auto-fitted type. Pressing
    /// cmd+T again removes the patches.
    private var translationPatchIds: Set<UUID> = []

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

        state.showToast(icon: "translate", "Reading text\u{2026}")
        let image = canvasView.coveredImage(), covers = canvasView.coveredAreas, original = canvasView.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        Task { [weak self] in
            guard let self else { return }
            let blocks = await ocrService.recognizeText(in: image)
            AppState.debugLog("translate: OCR returned \(blocks.count) blocks")
            guard !blocks.isEmpty else {
                state.showToast(icon: "text.magnifyingglass", "No text found")
                return
            }

            let paragraphs = Self.groupIntoParagraphs(blocks, imageSize: image.size, pixelSize: CGSize(width: cgImage.width, height: cgImage.height))
            AppState.debugLog("translate: \(paragraphs.count) paragraphs")
            let texts = paragraphs.map(\.text)

            let imageSize = image.size
            let apply: ([String]?) -> Void = { [weak self] translated in
                guard let self else { return }
                guard let translated else {
                    state.showToast(icon: "translate", "This Mac cannot translate between these languages")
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
                    // Cropped or joined meanwhile: these places are for another picture.
                    guard canvasView.image === original else {
                        state.showToast(icon: "translate", "The picture changed. Please translate it again")
                        return
                    }
                    let patches = zip(zip(paragraphs, typography), translated).map { pair, text in
                        TranslationPatchAnnotation(bounds: pair.0.rect, text: text, typography: pair.1)
                    }
                    canvasView.addAnnotations(patches)
                    AppState.debugLog("translate: \(patches.count) patches applied")
                    translationPatchIds = Set(patches.map(\.id))
                    // Not when something of it was covered meanwhile.
                    if covers == canvasView.coveredAreas { Clipboard.copy(translated.joined(separator: "\n\n")) }
                    Haptics.tap()
                    state.showToast(icon: "translate", "Translated. \u{2318}T brings the original back")
                }
            }

            if let transform {
                apply(transform(texts))
            } else {
                state.requestTranslation(texts, source: source, target: target, completion: apply)
            }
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
        }.sorted { $0.rect.maxY > $1.rect.maxY } // top to bottom

        var paragraphs: [(rect: CGRect, lines: [ParagraphLine], lastLine: CGRect)] = []
        for line in lines {
            if var last = paragraphs.last {
                let gap = last.lastLine.minY - line.rect.maxY
                let overlap = min(last.rect.maxX, line.rect.maxX) - max(last.rect.minX, line.rect.minX)
                let joins = gap < line.rect.height * 0.85 && gap > -line.rect.height * 0.5
                    && overlap > min(last.rect.width, line.rect.width) * 0.3
                if joins {
                    last.rect = last.rect.union(line.rect)
                    last.lines.append(line)
                    last.lastLine = line.rect
                    paragraphs[paragraphs.count - 1] = last
                    continue
                }
            }
            paragraphs.append((line.rect, [line], line.rect))
        }
        return paragraphs.map { paragraph in
            Paragraph(
                rect: paragraph.rect,
                text: paragraph.lines.map(\.text).joined(separator: " "),
                lines: paragraph.lines
            )
        }
    }

    private func enterSubjectPicking(_ session: LiftSession) {
        let targets = session.hits.enumerated().map { index, hit in
            EditorCanvasView.PickTarget(rect: hit.rect, mask: hit.mask, label: "Subject \(index + 1)")
        }
        canvasView.enterPicking(targets, allowsMultiple: true, initialSelection: session.chosen) { [weak self] chosen in
            self?.applyLift(chosen: chosen)
        }
    }

    private func applyLift(chosen: [Int]) {
        guard let session = liftSession else { return }
        let instances = IndexSet(chosen.map { session.hits[$0].instance })
        let imageSize = session.original.size

        // Trim to the chosen subjects plus breathing room, unless they
        // already fill (nearly) the whole frame.
        var union = chosen.map { session.hits[$0].rect }.reduce(CGRect.null) { $0.union($1) }
        union = union.insetBy(dx: -20, dy: -20)
            .intersection(CGRect(origin: .zero, size: imageSize))
            .integral
        let nearlyFull = union.width >= imageSize.width * 0.92 && union.height >= imageSize.height * 0.92
        let trimRect: CGRect? = (union.isNull || nearlyFull) ? nil : union

        Task { @MainActor [weak self] in
            let lifted = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let buffer = try? session.observation.generateMaskedImage(
                    ofInstances: instances,
                    from: session.handler,
                    croppedToInstancesExtent: false
                ) else { return nil }
                let ciImage = CIImage(cvPixelBuffer: buffer)
                guard let full = CIContext().createCGImage(ciImage, from: ciImage.extent) else { return nil }
                guard let trimRect else { return full }
                // Canvas points (bottom-left) to image pixels (top-left).
                let sx = CGFloat(full.width) / imageSize.width
                let sy = CGFloat(full.height) / imageSize.height
                let pixelRect = CGRect(
                    x: trimRect.minX * sx,
                    y: (imageSize.height - trimRect.maxY) * sy,
                    width: trimRect.width * sx,
                    height: trimRect.height * sy
                )
                return full.cropping(to: pixelRect) ?? full
            }.value

            guard let self, let lifted else { return }
            // Cropped or undone meanwhile: this result is for another image.
            guard canvasView.image === session.original else { return }
            let size = trimRect?.size ?? imageSize
            let image = NSImage(cgImage: lifted, size: size)
            let origin = trimRect?.origin ?? .zero
            liftSession?.lifted = image
            liftSession?.trimOrigin = origin
            liftSession?.chosen = chosen
            cutouts.setObject(true, forKey: image)
            canvasView.applyImageTransition(to: image, shiftingAnnotationsBy: origin)
            Haptics.tap()
            state.showToast(icon: "person.and.background.dotted", "Background removed. U brings it back")
        }
    }

    /// Bounding rect of a mask's lit pixels, in canvas coordinates.
    nonisolated private static func maskBounds(_ mask: CGImage, imageSize: CGSize) -> CGRect? {
        let side = 96
        var buffer = [UInt8](repeating: 0, count: side * side)
        guard let ctx = CGContext(
            data: &buffer, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: side, height: side))

        var minX = side, maxX = -1, minY = side, maxY = -1
        for y in 0..<side {
            for x in 0..<side where buffer[y * side + x] > 32 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // Buffer row 0 is the mask's top; canvas is bottom-left origin.
        let sx = imageSize.width / CGFloat(side)
        let sy = imageSize.height / CGFloat(side)
        return CGRect(
            x: CGFloat(minX) * sx,
            y: imageSize.height - CGFloat(maxY + 1) * sy,
            width: CGFloat(maxX - minX + 1) * sx,
            height: CGFloat(maxY - minY + 1) * sy
        )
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
        lastRead = (canvasView.image, canvasView.coveredAreas)
        qrTask?.cancel()
        qrTask = Task { [weak self] in
            // Several changes in a row are read once.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let picture = self?.canvasView.coveredImage(),
                  let cgImage = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let size = picture.size
            let codes = await Task.detached(priority: .utility) { () -> [(String, CGRect)] in
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try? handler.perform([request])
                return (request.results ?? []).compactMap { observation in
                    guard let payload = observation.payloadStringValue else { return nil }
                    // Vision boxes are normalized with a bottom-left origin,
                    // same as the canvas.
                    let box = observation.boundingBox
                    let rect = CGRect(
                        x: box.minX * size.width,
                        y: box.minY * size.height,
                        width: box.width * size.width,
                        height: box.height * size.height
                    )
                    return (payload, rect)
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            let known = Set(qrCodes.map(\.0))
            qrCodes = codes
            if state.qrPayload != codes.first?.0 { state.qrPayload = codes.first?.0 }
            guard codes.contains(where: { !known.contains($0.0) }) else { return }
            state.showToast(
                icon: "qrcode",
                codes.count == 1 ? "QR code detected. Q opens it" : "\(codes.count) QR codes detected. Q to choose"
            )
        }
    }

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
        Haptics.tap()
        state.tool = .annotate(.arrow)
        let size = canvasView.image.size
        state.showToast(icon: "crop", "Cropped to \(Int(size.width)) × \(Int(size.height))")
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
    private func finalImage() -> NSImage { canvasView.renderFinalImage() }

    /// User-invoked copy confirms via the global HUD and dismisses the editor
    /// (copy is the "I'm done" action). The silent variant runs on open.
    func copyToClipboard(showToast: Bool = true) {
        Clipboard.copy(finalImage(), of: pictureID, options: preferences.clipboardOptions)
        isCopyOld = false
        if showToast {
            HUD.show(icon: "doc.on.doc.fill", "Picture copied")
            window?.close()
        }
    }

    func saveToFile() {
        guard let window else { return }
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
        let pointSize = image.size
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
                let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                state.showToast(icon: "checkmark.circle.fill", "Saved \(url.lastPathComponent) (\(size))")
            case .failure(let error):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "The picture could not be saved"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    func share(from anchor: NSView? = nil) {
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

    func performOCR() {
        if canvasView.isTextSelectionActive {
            canvasView.exitTextSelection()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let covers = canvasView.coveredAreas, original = canvasView.image
            let slow = Task { [state] in
                try await Task.sleep(for: .seconds(1))
                try Task.checkCancellation()
                state.showToast(icon: "text.viewfinder", "Reading text", stays: true)
            }
            let blocks = try? await ocrService.lines(in: canvasView.coveredImage())
            slow.cancel()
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
            if saveWorkItem != nil || isUnstored { saveDocument(waits: true) }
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

    func windowWillClose(_ notification: Notification) {
        // Flush any pending edits before the session goes away.
        canvasView.commitTextEditing()
        let isInRecents = didEdit && isKept?() != false, isOnClipboard = isCopyOld && Clipboard.holds(pictureID)
        if isInRecents || isOnClipboard {
            let image = finalImage()
            if isInRecents { store(image) }
            // The clipboard still has this picture as it was, without the
            // changes. Someone who covered a password would paste it.
            if isOnClipboard { Clipboard.copy(image, of: pictureID, options: preferences.clipboardOptions) }
        }
        saveLooks()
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
