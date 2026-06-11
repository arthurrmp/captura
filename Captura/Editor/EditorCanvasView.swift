import AppKit
import CoreImage

enum EditorMode {
    case tool(AnnotationTool)
    case select
    case crop
}

final class EditorCanvasView: NSView {
    var image: NSImage
    var annotations: [Annotation] = []
    var currentColor: NSColor = .systemRed
    var currentStrokeWidth: CGFloat = 2
    var currentArrowHeadLength: CGFloat = 18
    var numberCounter = 1
    var onAnnotationsChanged: (() -> Void)?
    var onImageChanged: ((NSImage) -> Void)?
    var onSelectionChanged: (() -> Void)?
    /// Asks the owner to switch the UI to the Select tool (click-through selection).
    var onRequestSelectMode: (() -> Void)?
    /// Fired when the user selects recognized text (already joined with newlines).
    var onTextSelected: ((String) -> Void)?

    // OCR text-selection mode
    struct TextBlock {
        let rect: CGRect   // view coordinates
        let text: String
    }
    private var textBlocks: [TextBlock]?
    private var textSelectionStart: CGPoint?
    private var textSelectionRect: CGRect?
    private var selectedTextIndices: Set<Int> = []

    var isTextSelectionActive: Bool { textBlocks != nil }

    private(set) var cropRect: CGRect?

    var mode: EditorMode = .tool(.arrow) {
        didSet {
            if case .tool = mode {
                deselectAll()
            }
            if case .crop = mode {} else {
                cropRect = nil
            }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    // Undo
    private(set) var undoActions: [UndoAction] = []
    private(set) var redoActions: [UndoAction] = []

    // Interaction state
    private var dragStart: CGPoint?
    private var activeAnnotation: Annotation?
    private var activeHandle: ResizeHandle?
    private var dragOffset: CGSize = .zero
    private var tempAnnotation: Annotation?
    private var pendingGeometryRestore: (() -> Void)?
    private var didDragSelection = false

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

    override func resetCursorRects() {
        if isTextSelectionActive {
            addCursorRect(bounds, cursor: .iBeam)
            return
        }
        switch mode {
        case .select:
            addCursorRect(bounds, cursor: .arrow)
        case .tool, .crop:
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        image.draw(in: bounds)
        renderAnnotations(in: ctx)

        if let temp = tempAnnotation {
            temp.draw(in: ctx, imageSize: image.size)
        }

        // Arrow/line handles are always visible (dimmed until selected);
        // shape handles appear on selection. Hidden while cropping.
        if case .crop = mode {} else {
            for annotation in annotations {
                ctx.saveGState()
                if !annotation.isSelected { ctx.setAlpha(0.55) }
                annotation.drawHandles(in: ctx)
                ctx.restoreGState()
            }
        }

        if case .crop = mode, let rect = cropRect {
            drawCropOverlay(rect, in: ctx)
        }

        if isTextSelectionActive {
            drawTextSelectionOverlay(in: ctx)
        }
    }

    private func drawCropOverlay(_ rect: CGRect, in ctx: CGContext) {
        // Dim everything outside the crop region.
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        ctx.addRect(bounds)
        ctx.addRect(rect)
        ctx.fillPath(using: .evenOdd)

        // Border + rule-of-thirds grid.
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(rect)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.5)
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3
            let y = rect.minY + rect.height * CGFloat(i) / 3
            ctx.move(to: CGPoint(x: x, y: rect.minY))
            ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
            ctx.move(to: CGPoint(x: rect.minX, y: y))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Size + hint label.
        let text = "\(Int(rect.width)) × \(Int(rect.height))  —  ⏎ to crop"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        var labelY = rect.minY - size.height - 12
        if labelY < bounds.minY + 4 { labelY = rect.minY + 8 }
        let labelRect = NSRect(
            x: max(bounds.minX + 4, min(rect.midX - size.width / 2 - 8, bounds.maxX - size.width - 20)),
            y: labelY,
            width: size.width + 16,
            height: size.height + 6
        )
        let bg = NSBezierPath(roundedRect: labelRect, xRadius: 5, yRadius: 5)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        (text as NSString).draw(
            at: NSPoint(x: labelRect.origin.x + 8, y: labelRect.origin.y + 3),
            withAttributes: attrs
        )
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

        if isTextSelectionActive {
            textSelectionStart = point
            textSelectionRect = nil
            selectedTextIndices = []
            needsDisplay = true
            return
        }

        switch mode {
        case .select:
            handleSelectionMouseDown(at: point, clickCount: event.clickCount)
        case .tool(let tool):
            handleToolMouseDown(tool: tool, at: point)
        case .crop:
            dragStart = point
            cropRect = nil
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        if isTextSelectionActive {
            guard let start = textSelectionStart, let blocks = textBlocks else { return }
            let rect = CGRect(
                x: min(start.x, point.x), y: min(start.y, point.y),
                width: abs(point.x - start.x), height: abs(point.y - start.y)
            )
            textSelectionRect = rect
            selectedTextIndices = Set(blocks.indices.filter { blocks[$0].rect.intersects(rect) })
            needsDisplay = true
            return
        }

        switch mode {
        case .select:
            handleSelectionMouseDrag(to: point)
        case .tool:
            handleToolMouseDrag(to: point)
        case .crop:
            handleCropMouseDrag(to: point)
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        if isTextSelectionActive {
            finishTextSelection(at: point)
            return
        }

        switch mode {
        case .select:
            handleSelectionMouseUp()
        case .tool(let tool):
            handleToolMouseUp(tool: tool, at: point)
        case .crop:
            if let rect = cropRect, rect.width < 4 || rect.height < 4 {
                cropRect = nil
            }
        }

        dragStart = nil
        activeHandle = nil
        needsDisplay = true
    }

    // MARK: - Selection Mode

    private func handleSelectionMouseDown(at point: CGPoint, clickCount: Int) {
        if clickCount == 2,
           let textAnnotation = annotations.last(where: { $0.hitTest(point) }) as? TextAnnotation {
            beginTextEditing(at: point, existing: textAnnotation)
            return
        }

        if grabAnnotation(at: point) { return }

        deselectAll()
        needsDisplay = true
        onSelectionChanged?()
    }

    /// Grabs a handle or an annotation body at `point`, selecting it and
    /// starting a geometry edit. Returns false when nothing is there.
    private func grabAnnotation(at point: CGPoint) -> Bool {
        // Handles win over bodies; topmost annotation wins.
        for annotation in annotations.reversed() {
            if let handle = annotation.handleAtPoint(point) {
                deselectAll()
                annotation.isSelected = true
                activeHandle = handle
                activeAnnotation = annotation
                dragStart = point
                beginGeometryEdit(of: annotation)
                needsDisplay = true
                onSelectionChanged?()
                return true
            }
        }

        if let hit = annotations.last(where: { $0.hitTest(point) }) {
            deselectAll()
            hit.isSelected = true
            activeAnnotation = hit
            dragStart = point
            beginGeometryEdit(of: hit)
            needsDisplay = true
            onSelectionChanged?()
            return true
        }
        return false
    }

    private func beginGeometryEdit(of annotation: Annotation) {
        pendingGeometryRestore = annotation.captureGeometry()
        didDragSelection = false
    }

    private func handleSelectionMouseDrag(to point: CGPoint) {
        guard let annotation = activeAnnotation, let start = dragStart else { return }

        let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
        if let handle = activeHandle {
            annotation.applyResize(handle: handle, delta: delta)
        } else {
            annotation.move(by: delta)
        }
        didDragSelection = true
        dragStart = point
    }

    private func handleSelectionMouseUp() {
        if didDragSelection, let annotation = activeAnnotation, let restore = pendingGeometryRestore {
            undoActions.append(.edit(revert: restore, reapply: annotation.captureGeometry()))
            redoActions.removeAll()
            onAnnotationsChanged?()
        }
        pendingGeometryRestore = nil
        didDragSelection = false
        activeAnnotation = nil
        activeHandle = nil
    }

    // MARK: - OCR text selection

    /// Enters text-selection mode with blocks given in image-pixel coordinates
    /// (top-left origin), as produced by OCRService.
    func enterTextSelection(pixelBlocks: [RecognizedTextBlock]) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let scaleX = image.size.width / CGFloat(cgImage.width)
        let scaleY = image.size.height / CGFloat(cgImage.height)
        textBlocks = pixelBlocks.map { block in
            TextBlock(
                rect: CGRect(
                    x: block.bounds.minX * scaleX,
                    y: image.size.height - (block.bounds.minY + block.bounds.height) * scaleY,
                    width: block.bounds.width * scaleX,
                    height: block.bounds.height * scaleY
                ),
                text: block.text
            )
        }
        deselectAll()
        textSelectionRect = nil
        selectedTextIndices = []
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func exitTextSelection() {
        textBlocks = nil
        textSelectionStart = nil
        textSelectionRect = nil
        selectedTextIndices = []
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func finishTextSelection(at point: CGPoint) {
        guard let blocks = textBlocks else { return }

        // A plain click selects the block under the cursor.
        if selectedTextIndices.isEmpty {
            if let index = blocks.firstIndex(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }) {
                selectedTextIndices = [index]
            }
        }

        textSelectionStart = nil
        textSelectionRect = nil
        guard !selectedTextIndices.isEmpty else {
            needsDisplay = true
            return
        }

        // Reading order: top to bottom, then left to right.
        let chosen = selectedTextIndices
            .map { blocks[$0] }
            .sorted {
                if abs($0.rect.midY - $1.rect.midY) > 4 { return $0.rect.midY > $1.rect.midY }
                return $0.rect.minX < $1.rect.minX
            }
        onTextSelected?(chosen.map(\.text).joined(separator: "\n"))
        needsDisplay = true
    }

    private func drawTextSelectionOverlay(in ctx: CGContext) {
        guard let blocks = textBlocks else { return }

        ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.fill(bounds)

        for (index, block) in blocks.enumerated() {
            let rect = block.rect.insetBy(dx: -2, dy: -2)
            let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.addPath(path)
            if selectedTextIndices.contains(index) {
                ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor)
            } else {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.18).cgColor)
            }
            ctx.fillPath()
        }

        if let rect = textSelectionRect {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(rect)
            ctx.setLineDash(phase: 0, lengths: [])
        }
    }

    // MARK: - Crop

    private func handleCropMouseDrag(to point: CGPoint) {
        guard let start = dragStart else { return }
        let rect = CGRect(
            x: min(start.x, point.x),
            y: min(start.y, point.y),
            width: abs(point.x - start.x),
            height: abs(point.y - start.y)
        )
        cropRect = rect.intersection(bounds)
    }

    var hasCropSelection: Bool {
        cropRect != nil
    }

    func cancelCrop() {
        cropRect = nil
        needsDisplay = true
    }

    /// Crops the image (and shifts annotations) to the current crop rect.
    /// Returns true when a crop was applied.
    @discardableResult
    func applyCrop() -> Bool {
        guard let rect = cropRect?.intersection(bounds).integral,
              rect.width >= 4, rect.height >= 4,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return false }

        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height
        // View space is bottom-left origin; CGImage is top-left.
        let pixelRect = CGRect(
            x: rect.minX * scaleX,
            y: (image.size.height - rect.maxY) * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        ).intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))

        guard pixelRect.width > 0, pixelRect.height > 0,
              let croppedCG = cgImage.cropping(to: pixelRect) else { return false }

        let newImage = NSImage(cgImage: croppedCG, size: rect.size)
        undoActions.append(.crop(previous: image, current: newImage, origin: rect.origin))
        redoActions.removeAll()

        for annotation in annotations {
            annotation.move(by: CGSize(width: -rect.minX, height: -rect.minY))
        }
        replaceImage(with: newImage)
        cropRect = nil
        onAnnotationsChanged?()
        return true
    }

    private func replaceImage(with newImage: NSImage) {
        image = newImage
        setFrameSize(newImage.size)
        needsDisplay = true
        onImageChanged?(newImage)
    }

    // MARK: - Tool Mode

    private func handleToolMouseDown(tool: AnnotationTool, at point: CGPoint) {
        // Click-through: clicking an existing annotation (or one of its
        // always-visible handles) edits it instead of drawing a new one on
        // top. Drawing over an annotation still works by starting the drag
        // from empty space.
        if grabAnnotation(at: point) {
            onRequestSelectMode?()
            return
        }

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
            tempAnnotation = ArrowAnnotation(
                start: start, end: point,
                color: currentColor, strokeWidth: currentStrokeWidth,
                headLength: currentArrowHeadLength
            )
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
        defer { tempAnnotation = nil }

        // Discard degenerate shapes from stray clicks / 1px drags.
        let keep: Bool
        switch temp {
        case let arrow as ArrowAnnotation:
            keep = hypot(arrow.endPoint.x - arrow.startPoint.x, arrow.endPoint.y - arrow.startPoint.y) > 5
        case let line as LineAnnotation:
            keep = hypot(line.endPoint.x - line.startPoint.x, line.endPoint.y - line.startPoint.y) > 5
        default:
            keep = temp.bounds.width > 3 || temp.bounds.height > 3
        }
        if keep {
            addAnnotation(temp)
        }
    }

    // MARK: - Text Editing

    private func beginTextEditing(at point: CGPoint, existing: TextAnnotation? = nil) {
        let origin = existing?.bounds.origin ?? CGPoint(x: point.x, y: point.y - 24)
        let width = max(200, (existing?.bounds.width ?? 0) + 40)
        let field = NSTextField(frame: NSRect(x: origin.x, y: origin.y, width: width, height: 24))
        field.isEditable = true
        field.isBordered = false
        field.backgroundColor = NSColor.white.withAlphaComponent(0.9)
        field.font = NSFont.systemFont(ofSize: existing?.fontSize ?? 16, weight: .medium)
        field.textColor = existing?.color ?? currentColor
        field.stringValue = existing?.text ?? ""
        field.focusRingType = .none
        field.target = self
        field.action = #selector(textFieldAction)
        addSubview(field)
        field.becomeFirstResponder()
        textField = field

        if let existing {
            editingTextAnnotation = existing
            removeAnnotation(existing)
        }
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
                color: editingTextAnnotation?.color ?? currentColor,
                fontSize: editingTextAnnotation?.fontSize ?? 16
            )
            addAnnotation(annotation)
        }
        editingTextAnnotation = nil
        field.removeFromSuperview()
        textField = nil
        needsDisplay = true
    }

    func cancelTextEditing() {
        // If we were re-editing an existing annotation, restore it untouched
        // (and drop the .remove entry that beginTextEditing pushed).
        if let editing = editingTextAnnotation {
            annotations.append(editing)
            if case .remove(let removed)? = undoActions.last, removed.id == editing.id {
                undoActions.removeLast()
            }
            editingTextAnnotation = nil
            onAnnotationsChanged?()
        }
        textField?.removeFromSuperview()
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

    var selectedAnnotations: [Annotation] {
        annotations.filter(\.isSelected)
    }

    // MARK: - Styling the selection

    func applyColorToSelection(_ color: NSColor) {
        for annotation in selectedAnnotations where !(annotation is BlurAnnotation) {
            annotation.color = color
        }
        needsDisplay = true
    }

    func applyStrokeWidthToSelection(_ width: CGFloat) {
        for annotation in selectedAnnotations where annotation.strokeWidth > 0 {
            annotation.strokeWidth = width
        }
        needsDisplay = true
    }

    func applyArrowHeadLengthToSelection(_ length: CGFloat) {
        for case let arrow as ArrowAnnotation in selectedAnnotations {
            arrow.headLength = length
        }
        needsDisplay = true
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
        case .crop(let previous, let current, let origin):
            for annotation in annotations {
                annotation.move(by: CGSize(width: origin.x, height: origin.y))
            }
            replaceImage(with: previous)
            redoActions.append(.crop(previous: previous, current: current, origin: origin))
        case .edit(let revert, let reapply):
            revert()
            redoActions.append(.edit(revert: revert, reapply: reapply))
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
        case .crop(let previous, let current, let origin):
            for annotation in annotations {
                annotation.move(by: CGSize(width: -origin.x, height: -origin.y))
            }
            replaceImage(with: current)
            undoActions.append(.crop(previous: previous, current: current, origin: origin))
        case .edit(let revert, let reapply):
            reapply()
            undoActions.append(.edit(revert: revert, reapply: reapply))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    // MARK: - Zoom

    var hasSelection: Bool {
        annotations.contains(where: \.isSelected)
    }

    var isEditingText: Bool {
        textField != nil
    }

    func zoomIn() { zoom(by: 1.25) }
    func zoomOut() { zoom(by: 0.8) }

    func zoomActualSize() {
        enclosingScrollView?.animator().magnification = 1
    }

    private func zoom(by factor: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let target = min(max(scrollView.magnification * factor, scrollView.minMagnification), scrollView.maxMagnification)
        let visible = scrollView.contentView.bounds
        let center = CGPoint(x: visible.midX, y: visible.midY)
        scrollView.animator().setMagnification(target, centeredAt: center)
    }

    // MARK: - Export

    /// Renders the image with annotations at the full pixel resolution of the
    /// source capture (annotations are in point coordinates, so the context is
    /// scaled up to preserve retina detail).
    func renderFinalImage() -> NSImage {
        commitTextEditing()
        deselectAll()

        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(
                  data: nil,
                  width: cgImage.width,
                  height: cgImage.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return image }

        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height
        ctx.scaleBy(x: scaleX, y: scaleY)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        image.draw(in: NSRect(origin: .zero, size: image.size))
        renderAnnotations(in: ctx)

        NSGraphicsContext.restoreGraphicsState()

        guard let output = ctx.makeImage() else { return image }
        return NSImage(cgImage: output, size: image.size)
    }
}

enum UndoAction {
    case add(Annotation)
    case remove(Annotation)
    case crop(previous: NSImage, current: NSImage, origin: CGPoint)
    case edit(revert: () -> Void, reapply: () -> Void)
}
