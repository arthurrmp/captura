import AppKit
import CoreImage

enum EditorMode {
    case tool(AnnotationTool)
    case select
}

final class EditorCanvasView: NSView {
    var image: NSImage
    var annotations: [Annotation] = []
    var currentColor: NSColor = .systemRed
    var currentStrokeWidth: CGFloat = 2
    var mode: EditorMode = .tool(.arrow)
    var numberCounter = 1
    var onAnnotationsChanged: (() -> Void)?

    // Undo
    private(set) var undoActions: [UndoAction] = []
    private(set) var redoActions: [UndoAction] = []

    // Interaction state
    private var dragStart: CGPoint?
    private var activeAnnotation: Annotation?
    private var activeHandle: ResizeHandle?
    private var dragOffset: CGSize = .zero
    private var tempAnnotation: Annotation?

    // Text editing
    private var textField: NSTextField?
    private var editingTextAnnotation: TextAnnotation?

    // Blur
    private let ciContext = CIContext()

    init(image: NSImage) {
        self.image = image
        super.init(frame: NSRect(origin: .zero, size: image.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        image.draw(in: bounds)
        renderAnnotations(in: ctx)

        if let temp = tempAnnotation {
            temp.draw(in: ctx, imageSize: image.size)
        }

        for annotation in annotations where annotation.isSelected {
            annotation.drawHandles(in: ctx)
        }
    }

    private func renderAnnotations(in ctx: CGContext) {
        for annotation in annotations {
            if let blur = annotation as? BlurAnnotation {
                drawBlurRegion(blur, in: ctx)
            }
        }
        for annotation in annotations where !(annotation is BlurAnnotation) {
            annotation.draw(in: ctx, imageSize: image.size)
        }
    }

    private func drawBlurRegion(_ blur: BlurAnnotation, in ctx: CGContext) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height

        let imgRect = CGRect(
            x: blur.bounds.origin.x * scaleX,
            y: CGFloat(cgImage.height) - (blur.bounds.origin.y + blur.bounds.height) * scaleY,
            width: blur.bounds.width * scaleX,
            height: blur.bounds.height * scaleY
        )

        let clampedRect = imgRect.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard clampedRect.width > 0, clampedRect.height > 0,
              let cropped = cgImage.cropping(to: clampedRect) else { return }

        let ciImage = CIImage(cgImage: cropped)
        let blurred = ciImage.applyingGaussianBlur(sigma: Double(blur.blurRadius))
            .cropped(to: ciImage.extent)

        if let output = ciContext.createCGImage(blurred, from: blurred.extent) {
            ctx.saveGState()
            ctx.draw(output, in: blur.bounds)
            ctx.restoreGState()
        }
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        commitTextEditing()

        switch mode {
        case .select:
            handleSelectionMouseDown(at: point)
        case .tool(let tool):
            handleToolMouseDown(tool: tool, at: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch mode {
        case .select:
            handleSelectionMouseDrag(to: point, delta: CGSize(width: event.deltaX, height: -event.deltaY))
        case .tool:
            handleToolMouseDrag(to: point)
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch mode {
        case .select:
            handleSelectionMouseUp()
        case .tool(let tool):
            handleToolMouseUp(tool: tool, at: point)
        }

        dragStart = nil
        activeHandle = nil
        needsDisplay = true
    }

    // MARK: - Selection Mode

    private func handleSelectionMouseDown(at point: CGPoint) {
        for annotation in annotations where annotation.isSelected {
            if let handle = annotation.handleAtPoint(point) {
                activeHandle = handle
                activeAnnotation = annotation
                dragStart = point
                return
            }
        }

        if let hit = annotations.last(where: { $0.hitTest(point) }) {
            deselectAll()
            hit.isSelected = true
            activeAnnotation = hit
            dragStart = point
            needsDisplay = true
            return
        }

        deselectAll()
        needsDisplay = true
    }

    private func handleSelectionMouseDrag(to point: CGPoint, delta: CGSize) {
        guard let annotation = activeAnnotation, let start = dragStart else { return }

        if let handle = activeHandle {
            annotation.applyResize(handle: handle, delta: delta)
        } else {
            let dx = point.x - start.x
            let dy = point.y - start.y
            annotation.move(by: CGSize(width: dx, height: dy))
        }
        dragStart = point
    }

    private func handleSelectionMouseUp() {
        activeAnnotation = nil
        activeHandle = nil
    }

    // MARK: - Tool Mode

    private func handleToolMouseDown(tool: AnnotationTool, at point: CGPoint) {
        dragStart = point

        switch tool {
        case .text:
            beginTextEditing(at: point)
        case .number:
            let annotation = NumberAnnotation(center: point, number: numberCounter, color: currentColor)
            numberCounter += 1
            addAnnotation(annotation)
            needsDisplay = true
        default:
            break
        }
    }

    private func handleToolMouseDrag(to point: CGPoint) {
        guard let start = dragStart, case .tool(let tool) = mode else { return }

        let rect = CGRect(
            x: min(start.x, point.x),
            y: min(start.y, point.y),
            width: abs(point.x - start.x),
            height: abs(point.y - start.y)
        )

        switch tool {
        case .arrow:
            tempAnnotation = ArrowAnnotation(start: start, end: point, color: currentColor, strokeWidth: currentStrokeWidth)
        case .line:
            tempAnnotation = LineAnnotation(start: start, end: point, color: currentColor, strokeWidth: currentStrokeWidth)
        case .rectangle:
            tempAnnotation = RectangleAnnotation(bounds: rect, color: currentColor, strokeWidth: currentStrokeWidth)
        case .ellipse:
            tempAnnotation = EllipseAnnotation(bounds: rect, color: currentColor, strokeWidth: currentStrokeWidth)
        case .blur:
            tempAnnotation = BlurAnnotation(bounds: rect)
        case .highlight:
            tempAnnotation = HighlightAnnotation(bounds: rect, color: currentColor)
        case .text, .number:
            break
        }
    }

    private func handleToolMouseUp(tool: AnnotationTool, at point: CGPoint) {
        guard let temp = tempAnnotation else { return }
        let minSize: CGFloat = 3
        if temp.bounds.width > minSize || temp.bounds.height > minSize ||
           temp is ArrowAnnotation || temp is LineAnnotation {
            addAnnotation(temp)
        }
        tempAnnotation = nil
    }

    // MARK: - Text Editing

    private func beginTextEditing(at point: CGPoint) {
        let field = NSTextField(frame: NSRect(x: point.x, y: point.y - 24, width: 200, height: 24))
        field.isEditable = true
        field.isBordered = false
        field.backgroundColor = NSColor.white.withAlphaComponent(0.9)
        field.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        field.textColor = currentColor
        field.focusRingType = .none
        field.target = self
        field.action = #selector(textFieldAction)
        addSubview(field)
        field.becomeFirstResponder()
        textField = field
    }

    @objc private func textFieldAction(_ sender: NSTextField) {
        commitTextEditing()
    }

    func commitTextEditing() {
        guard let field = textField else { return }
        let text = field.stringValue
        if !text.isEmpty {
            let annotation = TextAnnotation(
                origin: CGPoint(x: field.frame.origin.x, y: field.frame.origin.y),
                text: text,
                color: currentColor,
                fontSize: 16
            )
            addAnnotation(annotation)
        }
        field.removeFromSuperview()
        textField = nil
        needsDisplay = true
    }

    // MARK: - Annotation Management

    func addAnnotation(_ annotation: Annotation) {
        annotations.append(annotation)
        undoActions.append(.add(annotation))
        redoActions.removeAll()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func removeAnnotation(_ annotation: Annotation) {
        annotations.removeAll { $0.id == annotation.id }
        undoActions.append(.remove(annotation))
        redoActions.removeAll()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func deselectAll() {
        for a in annotations { a.isSelected = false }
    }

    func deleteSelected() {
        let selected = annotations.filter(\.isSelected)
        for annotation in selected {
            removeAnnotation(annotation)
        }
    }

    func performUndo() {
        guard let action = undoActions.popLast() else { return }
        switch action {
        case .add(let annotation):
            annotations.removeAll { $0.id == annotation.id }
            redoActions.append(.add(annotation))
        case .remove(let annotation):
            annotations.append(annotation)
            redoActions.append(.remove(annotation))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func performRedo() {
        guard let action = redoActions.popLast() else { return }
        switch action {
        case .add(let annotation):
            annotations.append(annotation)
            undoActions.append(.add(annotation))
        case .remove(let annotation):
            annotations.removeAll { $0.id == annotation.id }
            undoActions.append(.remove(annotation))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 { // Delete
            deleteSelected()
        } else if event.modifierFlags.contains(.command) && event.keyCode == 6 { // Cmd+Z
            if event.modifierFlags.contains(.shift) {
                performRedo()
            } else {
                performUndo()
            }
        } else {
            super.keyDown(with: event)
        }
    }

    // MARK: - Export

    func renderFinalImage() -> NSImage {
        commitTextEditing()
        deselectAll()

        let result = NSImage(size: image.size)
        result.lockFocus()
        guard let ctx = NSGraphicsContext.current?.cgContext else {
            result.unlockFocus()
            return image
        }

        image.draw(in: NSRect(origin: .zero, size: image.size))
        renderAnnotations(in: ctx)

        result.unlockFocus()
        return result
    }
}

enum UndoAction {
    case add(Annotation)
    case remove(Annotation)
}
