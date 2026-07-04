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
            self?.state.backdropImage = image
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
            openQR: { [weak self] in self?.openQR() }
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
        case 36, 76: // Return, Enter, apply pending crop
            if case .crop = canvasView.mode, canvasView.hasCropSelection {
                applyCrop()
                return true
            }
            return false
        case 53: // Escape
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

    /// Cuts the subject out of the capture (Vision foreground instance
    /// masking, fully on-device), leaving a transparent background. The image
    /// keeps its size so annotations stay aligned; undo restores the original.
    func liftSubject() {
        state.showToast(icon: "person.and.background.dotted", "Removing background\u{2026}")
        let original = canvasView.image
        guard let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        Task { [weak self] in
            let lifted = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let request = VNGenerateForegroundInstanceMaskRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    return nil
                }
                guard let observation = request.results?.first,
                      !observation.allInstances.isEmpty,
                      let buffer = try? observation.generateMaskedImage(
                          ofInstances: observation.allInstances,
                          from: handler,
                          croppedToInstancesExtent: false
                      )
                else { return nil }
                let ciImage = CIImage(cvPixelBuffer: buffer)
                return CIContext().createCGImage(ciImage, from: ciImage.extent)
            }.value

            guard let self else { return }
            guard let lifted else {
                state.showToast(icon: "person.slash", "No subject found")
                return
            }
            canvasView.applyImageEdit(NSImage(cgImage: lifted, size: original.size))
            Haptics.tap()
            state.showToast(icon: "person.and.background.dotted", "Background removed")
        }
    }

    /// Detects a QR code in the capture; the action bar shows an Open button
    /// when one is present.
    private func detectQRCode() {
        let image = canvasView.image
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        Task { [weak self] in
            let payload = await Task.detached(priority: .utility) { () -> String? in
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try? handler.perform([request])
                return request.results?.compactMap(\.payloadStringValue).first
            }.value
            guard let self, let payload else { return }
            state.qrPayload = payload
            state.showToast(icon: "qrcode", "QR code detected. Q opens it")
        }
    }

    func openQR() {
        guard let payload = state.qrPayload else { return }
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
