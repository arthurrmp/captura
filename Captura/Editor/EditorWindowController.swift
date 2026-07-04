import AppKit
import Combine
import SwiftUI
import Vision

final class EditorWindowController: NSWindowController {
    private let canvasView: EditorCanvasView
    private let ocrService: OCRService
    private let preferences: Preferences
    private let state = EditorState()
    private var cancellables = Set<AnyCancellable>()
    private var keyMonitor: Any?

    private static var controllers: [EditorWindowController] = []

    init(image: NSImage, ocrService: OCRService, preferences: Preferences) {
        self.ocrService = ocrService
        self.preferences = preferences
        self.canvasView = EditorCanvasView(image: image)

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
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 440)
        window.backgroundColor = NSColor(white: 0.11, alpha: 1)

        super.init(window: window)

        Self.controllers.append(self)
        window.delegate = self
        setupUI()
        bindState()

        // The app has no main menu (menu bar agent), so command shortcuts are
        // dispatched with a local monitor; SwiftUI's hosting view would
        // otherwise swallow key equivalents before they reach the canvas.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return handleKeyEvent(event) ? nil : event
        }

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(canvasView)

        if preferences.copyToClipboardAfterCapture {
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
        let h = imageSize.height + 160
        return CGSize(
            width: max(min(w, maxW), 640),
            height: max(min(h, maxH), 440)
        )
    }

    private func setupUI() {
        guard let window else { return }

        canvasView.currentColor = NSColor(state.color)
        canvasView.currentStrokeWidth = CGFloat(state.strokeWidth)

        state.backdropImage = canvasView.image

        canvasView.onAnnotationsChanged = { [weak self] in
            guard let self else { return }
            state.canUndo = !canvasView.undoActions.isEmpty
            state.canRedo = !canvasView.redoActions.isEmpty
        }
        canvasView.onImageChanged = { [weak self] image in
            guard let self else { return }
            // The blurred backdrop echo looks glitchy when built from a
            // transparent image (after subject lift); keep the last opaque one.
            if !canvasView.imageHasTransparency {
                state.backdropImage = image
            }
            state.isSubjectLifted = image === liftSession?.lifted
        }
        canvasView.onSelectionChanged = { [weak self] in
            self?.syncStateFromSelection()
        }
        canvasView.onAdjustStrokeWidth = { [weak self] delta in
            guard let self else { return }
            let newWidth = min(12, max(1, state.strokeWidth + delta))
            guard newWidth != state.strokeWidth else { return }
            state.strokeWidth = newWidth
            state.showToast(icon: "lineweight", "Stroke \(Int(newWidth)) pt")
        }
        canvasView.onTextSelected = { [weak self] text in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            Haptics.tap()
            state.showToast(icon: "doc.on.clipboard.fill", "Copied \(text.count) Characters")
        }

        let actions = EditorActions(
            undo: { [weak self] in self?.canvasView.performUndo() },
            redo: { [weak self] in self?.canvasView.performRedo() },
            copy: { [weak self] in self?.copyToClipboard() },
            save: { [weak self] in self?.saveToFile() },
            share: { [weak self] anchor in self?.share(from: anchor) },
            ocr: { [weak self] in self?.performOCR() },
            pin: { [weak self] in self?.pinToScreen() },
            liftSubject: { [weak self] in self?.liftSubject() },
            openQR: { [weak self] in self?.openQR() },
            blurFaces: { [weak self] in self?.blurFaces() },
            translate: { [weak self] in self?.translateCapture() }
        )

        detectQRCode()

        let export = CaptureExport(exportFile: { [weak self] in
            await MainActor.run { self?.writeTemporaryPNG() }
        })

        let rootView = EditorRootView(state: state, canvasView: canvasView, actions: actions, export: export)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = window.contentView!.bounds
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
    }

    private func bindState() {
        state.$tool
            .removeDuplicates()
            .sink { [weak self] tool in
                guard let self else { return }
                if canvasView.isTextSelectionActive {
                    canvasView.exitTextSelection()
                }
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
                canvasView.applyColorToSelection(NSColor(color))
            }
            .store(in: &cancellables)

        state.$strokeWidth
            .sink { [weak self] width in
                guard let self else { return }
                canvasView.currentStrokeWidth = CGFloat(width)
                canvasView.applyStrokeWidthToSelection(CGFloat(width))
            }
            .store(in: &cancellables)

        state.$arrowHeadLength
            .sink { [weak self] length in
                guard let self else { return }
                canvasView.currentArrowHeadLength = CGFloat(length)
                canvasView.applyArrowHeadLengthToSelection(CGFloat(length))
            }
            .store(in: &cancellables)
    }

    /// Reflects the selected annotation's style into the palette controls so
    /// editing the sliders/swatches tweaks what's selected.
    private func syncStateFromSelection() {
        guard let selected = canvasView.selectedAnnotations.first else { return }
        if !(selected is BlurAnnotation) {
            state.color = Color(nsColor: selected.color)
        }
        let width = Double(selected.strokeWidth)
        if (1...12).contains(width) {
            state.strokeWidth = width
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

        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if mods.contains(.command) {
            guard mods.subtracting([.command, .shift]).isEmpty else { return false }
            switch key {
            case "z":
                mods.contains(.shift) ? canvasView.performRedo() : canvasView.performUndo()
            case "a":
                canvasView.selectAll()
            case "d":
                canvasView.duplicateSelected()
            case "c":
                copyToClipboard()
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
        case "p":
            pinToScreen()
            return true
        case "u":
            liftSubject()
            return true
        case "f":
            blurFaces()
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
        state.showToast(icon: "person.and.background.dotted", "Detecting subjects\u{2026}")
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
                state.showToast(icon: "person.slash", "No subject found")
                return
            }
            liftSession = LiftSession(original: original, observation: observation, handler: handler, hits: hits)

            if hits.count == 1 {
                applyLift(chosen: [0])
            } else {
                enterSubjectPicking(liftSession!)
                state.showToast(icon: "person.2", "\(hits.count) subjects. Click to choose, Return applies")
            }
        }
    }

    /// Toggle: blurs every detected face as one undoable batch; pressing
    /// again removes those blurs.
    private var faceBlurIds: Set<UUID> = []

    func blurFaces() {
        // Toggle off: our face blurs are still present.
        let existing = faceBlurIds.filter { id in canvasView.annotations.contains { $0.id == id } }
        if !existing.isEmpty {
            canvasView.removeAnnotations(ids: existing)
            faceBlurIds = []
            Haptics.tap()
            state.showToast(icon: "face.dashed", "Face blur removed")
            return
        }

        state.showToast(icon: "face.dashed", "Looking for faces\u{2026}")
        let image = canvasView.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let size = image.size

        Task { [weak self] in
            let faces = await Task.detached(priority: .userInitiated) { () -> [CGRect] in
                let request = VNDetectFaceRectanglesRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try? handler.perform([request])
                return (request.results ?? []).map { observation in
                    // Vision boxes are normalized, bottom-left origin like the
                    // canvas. Pad generously so hair and chin are covered.
                    let box = observation.boundingBox
                    let rect = CGRect(
                        x: box.minX * size.width,
                        y: box.minY * size.height,
                        width: box.width * size.width,
                        height: box.height * size.height
                    )
                    return rect.insetBy(dx: -rect.width * 0.22, dy: -rect.height * 0.28)
                }
            }.value

            guard let self else { return }
            guard !faces.isEmpty else {
                state.showToast(icon: "face.dashed", "No faces found")
                return
            }
            let blurs = faces.map { rect in
                BlurAnnotation(bounds: rect, blurRadius: max(12, rect.width / 6))
            }
            canvasView.addAnnotations(blurs)
            faceBlurIds = Set(blurs.map(\.id))
            Haptics.tap()
            state.showToast(icon: "face.dashed", faces.count == 1 ? "Blurred 1 face. F removes" : "Blurred \(faces.count) faces. F removes")
        }
    }

    /// Toggle: translates the capture IN PLACE. Paragraphs are grouped from
    /// OCR lines, translated on-device, and painted over the original text
    /// in the sampled background color with auto-fitted type. Pressing
    /// cmd+T again removes the patches.
    private var translationPatchIds: Set<UUID> = []

    func translateCapture() {
        translateInPlace(transform: nil)
    }

    /// `transform` overrides the translation step (dev previews use it to
    /// bypass the Translation framework).
    func translateInPlace(transform: (([String]) -> [String])?) {
        // Toggle off: patches still present.
        let existing = translationPatchIds.filter { id in canvasView.annotations.contains { $0.id == id } }
        if !existing.isEmpty {
            canvasView.removeAnnotations(ids: existing)
            translationPatchIds = []
            Haptics.tap()
            state.showToast(icon: "translate", "Original text restored")
            return
        }

        state.showToast(icon: "translate", "Reading text\u{2026}")
        let image = canvasView.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        Task { [weak self] in
            guard let self else { return }
            let blocks = await ocrService.recognizeText(in: image)
            guard !blocks.isEmpty else {
                state.showToast(icon: "text.magnifyingglass", "No text found")
                return
            }

            let paragraphs = Self.groupIntoParagraphs(blocks, imageSize: image.size, pixelSize: CGSize(width: cgImage.width, height: cgImage.height))
            let texts = paragraphs.map(\.text)

            let apply: ([String]?) -> Void = { [weak self] translated in
                guard let self else { return }
                guard let translated else {
                    state.showToast(icon: "translate", "Translation unavailable. Check the target language in Settings")
                    return
                }
                var patches: [TranslationPatchAnnotation] = []
                for (paragraph, text) in zip(paragraphs, translated) {
                    let colors = Self.sampleColors(in: cgImage, canvasRect: paragraph.rect, imageSize: image.size)
                    patches.append(TranslationPatchAnnotation(
                        bounds: paragraph.rect,
                        text: text,
                        textColor: colors.text,
                        backgroundColor: colors.background,
                        preferredPointSize: paragraph.lineHeight * 0.8,
                        weight: colors.weight
                    ))
                }
                canvasView.addAnnotations(patches)
                translationPatchIds = Set(patches.map(\.id))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(translated.joined(separator: "\n\n"), forType: .string)
                Haptics.tap()
                state.showToast(icon: "translate", "Translated in place. \u{2318}T restores")
            }

            if let transform {
                apply(transform(texts))
            } else {
                state.requestTranslation(texts, target: translationTargetLanguage(), completion: apply)
            }
        }
    }

    /// Explicit target beats the framework's guess against the preferred
    /// languages list, which happily lands on unexpected languages.
    private func translationTargetLanguage() -> Locale.Language? {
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
        var lineHeight: CGFloat
    }

    /// Groups OCR lines (pixel coords, top-left origin) into paragraphs in
    /// canvas coordinates: adjacent baselines with overlapping x-ranges.
    nonisolated static func groupIntoParagraphs(_ blocks: [RecognizedTextBlock], imageSize: CGSize, pixelSize: CGSize) -> [Paragraph] {
        let sx = imageSize.width / max(pixelSize.width, 1)
        let sy = imageSize.height / max(pixelSize.height, 1)

        struct Line {
            let rect: CGRect
            let text: String
        }
        let lines = blocks.map { block in
            Line(
                rect: CGRect(
                    x: block.bounds.minX * sx,
                    y: imageSize.height - (block.bounds.minY + block.bounds.height) * sy,
                    width: block.bounds.width * sx,
                    height: block.bounds.height * sy
                ),
                text: block.text
            )
        }.sorted { $0.rect.maxY > $1.rect.maxY } // top to bottom

        var paragraphs: [(rect: CGRect, texts: [String], lastLine: CGRect, heights: [CGFloat])] = []
        for line in lines {
            if var last = paragraphs.last {
                let gap = last.lastLine.minY - line.rect.maxY
                let overlap = min(last.rect.maxX, line.rect.maxX) - max(last.rect.minX, line.rect.minX)
                let joins = gap < line.rect.height * 0.85 && gap > -line.rect.height * 0.5
                    && overlap > min(last.rect.width, line.rect.width) * 0.3
                if joins {
                    last.rect = last.rect.union(line.rect)
                    last.texts.append(line.text)
                    last.lastLine = line.rect
                    last.heights.append(line.rect.height)
                    paragraphs[paragraphs.count - 1] = last
                    continue
                }
            }
            paragraphs.append((line.rect, [line.text], line.rect, [line.rect.height]))
        }
        return paragraphs.map { paragraph in
            let sorted = paragraph.heights.sorted()
            let median = sorted[sorted.count / 2]
            return Paragraph(rect: paragraph.rect, text: paragraph.texts.joined(separator: " "), lineHeight: median)
        }
    }

    /// Dominant background color of a region plus the highest-contrast text
    /// color found within it.
    nonisolated static func sampleColors(in cgImage: CGImage, canvasRect: CGRect, imageSize: CGSize) -> (background: NSColor, text: NSColor, weight: NSFont.Weight) {
        let sx = CGFloat(cgImage.width) / imageSize.width
        let sy = CGFloat(cgImage.height) / imageSize.height
        let pixelRect = CGRect(
            x: canvasRect.minX * sx,
            y: (imageSize.height - canvasRect.maxY) * sy,
            width: canvasRect.width * sx,
            height: canvasRect.height * sy
        ).integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))

        guard pixelRect.width > 1, pixelRect.height > 1,
              let crop = cgImage.cropping(to: pixelRect) else {
            return (.white, .black, .regular)
        }

        let w = 32, h = 16
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &buffer, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (.white, .black, .regular) }
        ctx.interpolationQuality = .low
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))

        var histogram: [UInt32: (count: Int, r: Int, g: Int, b: Int)] = [:]
        for i in stride(from: 0, to: buffer.count, by: 4) {
            let r = Int(buffer[i]), g = Int(buffer[i + 1]), b = Int(buffer[i + 2])
            let key = UInt32((r >> 4) << 8 | (g >> 4) << 4 | (b >> 4))
            var entry = histogram[key] ?? (0, 0, 0, 0)
            entry = (entry.count + 1, entry.r + r, entry.g + g, entry.b + b)
            histogram[key] = entry
        }
        guard let bg = histogram.values.max(by: { $0.count < $1.count }), bg.count > 0 else {
            return (.white, .black, .regular)
        }
        let bgR = CGFloat(bg.r) / CGFloat(bg.count) / 255
        let bgG = CGFloat(bg.g) / CGFloat(bg.count) / 255
        let bgB = CGFloat(bg.b) / CGFloat(bg.count) / 255
        let background = NSColor(red: bgR, green: bgG, blue: bgB, alpha: 1)

        // Text color: the most common bucket far from the background.
        func distance(_ e: (count: Int, r: Int, g: Int, b: Int)) -> CGFloat {
            let r = CGFloat(e.r) / CGFloat(e.count) / 255
            let g = CGFloat(e.g) / CGFloat(e.count) / 255
            let b = CGFloat(e.b) / CGFloat(e.count) / 255
            return abs(r - bgR) + abs(g - bgG) + abs(b - bgB)
        }
        // Ink coverage estimates the original weight: bolder faces put more
        // non-background pixels in the same box.
        let total = histogram.values.reduce(0) { $0 + $1.count }
        let ink = histogram.values.filter { distance($0) > 0.35 }.reduce(0) { $0 + $1.count }
        let coverage = total > 0 ? CGFloat(ink) / CGFloat(total) : 0
        let weight: NSFont.Weight = coverage < 0.17 ? .regular
            : coverage < 0.24 ? .medium
            : coverage < 0.31 ? .semibold
            : .bold

        let textEntry = histogram.values
            .filter { distance($0) > 0.55 }
            .max { $0.count < $1.count }
        if let textEntry {
            return (background, NSColor(
                red: CGFloat(textEntry.r) / CGFloat(textEntry.count) / 255,
                green: CGFloat(textEntry.g) / CGFloat(textEntry.count) / 255,
                blue: CGFloat(textEntry.b) / CGFloat(textEntry.count) / 255,
                alpha: 1
            ), weight)
        }
        // Fallback by luminance contrast.
        let luminance = 0.299 * bgR + 0.587 * bgG + 0.114 * bgB
        return (background, luminance > 0.5 ? .black : .white, weight)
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
            let size = trimRect?.size ?? imageSize
            let image = NSImage(cgImage: lifted, size: size)
            let origin = trimRect?.origin ?? .zero
            liftSession?.lifted = image
            liftSession?.trimOrigin = origin
            liftSession?.chosen = chosen
            canvasView.applyImageTransition(to: image, shiftingAnnotationsBy: origin)
            Haptics.tap()
            state.showToast(icon: "person.and.background.dotted", "Background removed. U restores")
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

    /// Detects QR codes in the capture; the action bar shows an Open button
    /// when any are present.
    private func detectQRCode() {
        let image = canvasView.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let size = image.size
        Task { [weak self] in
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
            guard let self, !codes.isEmpty else { return }
            qrCodes = codes
            state.qrPayload = codes[0].0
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
            state.showToast(icon: "qrcode", "Opened QR link")
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
            state.showToast(icon: "doc.on.clipboard.fill", "QR contents copied")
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

    func pinToScreen() {
        PinnedCapture.pin(finalImage(), near: window)
        Haptics.tap()
        state.showToast(icon: "pin.fill", "Pinned. Drag to move, double-click to dismiss")
    }

    private func applyCrop() {
        guard canvasView.applyCrop() else { return }
        Haptics.tap()
        state.tool = .annotate(.arrow)
        let size = canvasView.image.size
        state.showToast(icon: "crop", "Cropped to \(Int(size.width)) × \(Int(size.height))")
    }

    private func writeTemporaryPNG() -> URL? {
        let image = finalImage()
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Captura-\(Self.timestamp()).png")
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Actions

    /// The annotated capture wrapped in the chosen export background.
    private func finalImage() -> NSImage {
        state.background.render(
            around: canvasView.renderFinalImage(),
            padding: CGFloat(state.backgroundPadding)
        )
    }

    /// User-invoked copy confirms via the global HUD and dismisses the editor
    /// (copy is the "I'm done" action). The silent variant runs on open.
    func copyToClipboard(showToast: Bool = true) {
        let image = finalImage()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        if showToast {
            HUD.show(icon: "doc.on.doc.fill", "Copied to Clipboard")
            window?.close()
        }
    }

    func saveToFile() {
        guard let window else { return }
        let panel = NSSavePanel()
        let format = preferences.imageFormat
        panel.allowedContentTypes = format == .png ? [.png] : [.jpeg]
        panel.nameFieldStringValue = "Captura-\(Self.timestamp()).\(format.rawValue)"
        panel.directoryURL = preferences.saveDirectory

        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            write(to: url, format: format)
        }
    }

    private func write(to url: URL, format: Preferences.ImageFormat) {
        let image = finalImage()
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return }

        let data: Data?
        switch format {
        case .png:
            data = bitmap.representation(using: .png, properties: [:])
        case .jpg:
            data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        }

        guard let data else { return }
        do {
            try data.write(to: url)
            state.showToast(icon: "checkmark.circle.fill", "Saved \(url.lastPathComponent)")
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't Save Image"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func share(from anchor: NSView? = nil) {
        let image = finalImage()
        let picker = NSSharingServicePicker(items: [image])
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
            let blocks = await ocrService.recognizeText(in: canvasView.image)
            if blocks.isEmpty {
                state.showToast(icon: "text.magnifyingglass", "No Text Found")
                return
            }
            canvasView.enterTextSelection(pixelBlocks: blocks)
            state.showToast(icon: "text.viewfinder", "Drag over text to copy it · Esc to exit")
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}

// MARK: - Pin to screen

/// Floating always-on-top panels showing pinned captures.
@MainActor
enum PinnedCapture {
    private static var panels: [NSPanel] = []

    static func pin(_ image: NSImage, near window: NSWindow?) {
        let screen = window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)

        var size = image.size
        let maxW = visible.width * 0.5
        let maxH = visible.height * 0.5
        let scale = min(1, maxW / max(size.width, 1), maxH / max(size.height, 1))
        size = NSSize(width: size.width * scale, height: size.height * scale)

        // Stagger pins so they don't stack exactly.
        let offset = CGFloat(panels.count % 5) * 24
        let origin = NSPoint(
            x: visible.maxX - size.width - 32 - offset,
            y: visible.maxY - size.height - 32 - offset
        )

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        let view = PinnedCaptureView(image: image) { [weak panel] in
            guard let panel else { return }
            panel.orderOut(nil)
            panels.removeAll { $0 === panel }
        }
        panel.contentView = NSHostingView(rootView: view)
        panel.orderFront(nil)
        panels.append(panel)
    }
}

private struct PinnedCaptureView: View {
    let image: NSImage
    let onClose: () -> Void

    @State private var isHovered = false

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.25), lineWidth: 1))
            .overlay(alignment: .topLeading) {
                if isHovered {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(.black.opacity(0.6)))
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) { isHovered = hovering }
            }
            .onTapGesture(count: 2, perform: onClose)
            .pointerStyle(.grabIdle)
            .help("Drag to move · Double-click to dismiss")
    }
}

enum Haptics {
    /// Subtle trackpad tick for mode changes and snaps.
    static func tap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }
}

extension EditorWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        Self.controllers.removeAll { $0 === self }
        if Self.controllers.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
