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
    /// `.clear` blurs, any other color is a solid cover.
    var currentCoverColor: NSColor = .clear
    var numberCounter = 1

    /// Export background drawn live around the capture, so the editor matches
    /// what a copy/save produces. `.none` keeps the classic edge-to-edge view.
    var background: CaptureBackground = .none {
        didSet {
            guard background != oldValue else { return }
            needsDisplay = true
            onFitRequested?()
        }
    }
    /// Padding around the capture inside `background`, in image points.
    var backgroundPadding: CGFloat = 48 {
        didSet {
            guard backgroundPadding != oldValue, background != .none else { return }
            needsDisplay = true
            onFitRequested?()
        }
    }
    /// See-through room for the shadow around the picture of a window. A
    /// background brings its own border and shadow, so this goes away then.
    var shadowMargin: CGFloat = 0 {
        didSet { windowPictureCache = nil }
    }
    /// Fired when the framing (background/padding) changes so the host scroll
    /// view can re-fit the padded content into the viewport.
    var onFitRequested: (() -> Void)?

    var onAnnotationsChanged: (() -> Void)?
    var onImageChanged: ((NSImage) -> Void)?
    var onSelectionChanged: (() -> Void)?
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

    // Pick mode: interactive choice among detected subjects / QR codes.
    struct PickTarget {
        let rect: CGRect        // canvas coordinates
        let mask: CGImage?      // optional silhouette (subjects)
        let label: String
    }
    private var pickTargets: [PickTarget]?
    private var pickAllowsMultiple = false
    private var pickedIndices: Set<Int> = []
    private var hoveredPickIndex: Int?
    private var onPickCommit: (([Int]) -> Void)?

    var isPickingActive: Bool { pickTargets != nil }

    /// Enters pick mode. Single mode commits on click; multiple mode toggles
    /// on click and commits on Return (via `commitPicking`).
    func enterPicking(_ targets: [PickTarget], allowsMultiple: Bool, initialSelection: [Int] = [], commit: @escaping ([Int]) -> Void) {
        exitTextSelection()
        deselectAll()
        pickTargets = targets
        pickAllowsMultiple = allowsMultiple
        pickedIndices = Set(initialSelection.filter { targets.indices.contains($0) })
        hoveredPickIndex = nil
        onPickCommit = commit
        needsDisplay = true
        refreshCursor()
    }

    func exitPicking() {
        pickTargets = nil
        pickedIndices = []
        hoveredPickIndex = nil
        onPickCommit = nil
        needsDisplay = true
        refreshCursor()
    }

    /// Commits the current multi-selection (Return key).
    func commitPicking() {
        guard isPickingActive, pickAllowsMultiple, !pickedIndices.isEmpty else { return }
        let chosen = pickedIndices.sorted()
        let commit = onPickCommit
        exitPicking()
        commit?(chosen)
    }

    private(set) var cropRect: CGRect?

    /// How the current crop-mode drag started: rubber-banding a new box,
    /// moving the existing one, or resizing it by one of its handles.
    private enum CropDrag {
        case new
        case move(grab: CGSize)
        case resize(CropHandle)
    }
    private var cropDrag: CropDrag?
    /// The crop rect as it stood when a resize drag began; the moved edges
    /// are recomputed from here so crossing over an edge flips naturally.
    private var cropDragBaseRect: CGRect?

    private enum CropHandle {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    /// The floating Cancel/Crop chips drawn with the overlay. Drawn (not
    /// hosted views): a nested NSHostingView inside the canvas blanks the
    /// whole layer in offscreen renders, and manual drawing keeps hit
    /// testing and hover in one coordinate space anyway.
    private enum CropBarButton {
        case cancel, apply
    }
    private var hoveredCropButton: CropBarButton?
    /// Fired by the Crop chip; the window controller applies the crop (it
    /// owns the toast and follow-up side effects).
    var onCropCommit: (() -> Void)?

    var mode: EditorMode = .tool(.arrow) {
        didSet {
            if case .tool = mode {
                deselectAll()
            }
            if case .crop = mode {} else {
                cropRect = nil
            }
            needsDisplay = true
            refreshCursor()
        }
    }

    // Undo
    private(set) var undoActions: [UndoAction] = []
    private(set) var redoActions: [UndoAction] = []

    /// History caps. Entries are only ever dropped from the BOTTOM of the
    /// stack (oldest history), never the middle, dropping a middle .crop
    /// would desync annotation offsets from the image on deep undo. Image
    /// transitions get a much tighter cap: each .crop retains a full-res
    /// bitmap, so toggling subject-lift on a 6K capture would otherwise
    /// accumulate gigabytes.
    private static let maxUndoDepth = 60
    private static let maxImageUndoDepth = 10

    /// Every user-initiated mutation funnels through here: push, clear redo,
    /// trim to the caps.
    private func recordUndo(_ action: UndoAction) {
        undoActions.append(action)
        redoActions.removeAll()
        lastStyleEdit = nil
        if undoActions.count > Self.maxUndoDepth {
            undoActions.removeFirst(undoActions.count - Self.maxUndoDepth)
        }
        var cropIndices: [Int] = []
        for (index, entry) in undoActions.enumerated() {
            if case .crop = entry { cropIndices.append(index) }
        }
        let excess = cropIndices.count - Self.maxImageUndoDepth
        if excess > 0 {
            // Truncate history up to and including the oldest over-cap crop.
            undoActions.removeFirst(cropIndices[excess - 1] + 1)
        }
    }

    // Interaction state
    private var dragStart: CGPoint?
    private var activeAnnotation: Annotation?
    private var activeHandle: ResizeHandle?
    private var dragOffset: CGSize = .zero
    private var tempAnnotation: Annotation?
    /// Number badge being placed; dragging pulls out its leader-line tail.
    private var pendingNumber: NumberAnnotation?
    private var pendingGeometryRestore: (() -> Void)?
    private var didDragSelection = false

    // Text editing
    private var textField: NSTextField?
    private var editingTextAnnotation: TextAnnotation?

    // Blur
    private let ciContext = CIContext()
    /// Rendered blur tiles keyed by annotation id; see drawBlurRegion.
    private var blurRenderCache: [UUID: (bounds: CGRect, block: CGFloat, image: CGImage)] = [:]

    // Background
    private var windowPictureCache: CGImage?
    private var shadowCache: (card: CGRect, image: CGImage)?

    /// Where the current image sits inside the original capture (points):
    /// moves with every crop, so the crop can be saved with the annotations.
    private(set) var frameOrigin = CGPoint.zero
    private let fullSize: CGSize

    /// Marks that a crop cut off, with where they were in the full capture,
    /// for the frame it left. They must not make the picture grow back; one
    /// that is moved afterwards counts again.
    private var cutMarks: [(frame: CGRect, places: [UUID: CGRect])] = []

    /// Working margin around the image: annotations may overhang the capture
    /// (the export grows to include them) but can never escape the canvas.
    static let contentMargin: CGFloat = 200

    init(image: NSImage) {
        self.image = image
        self.fullSize = image.size
        let margin = Self.contentMargin
        super.init(frame: NSRect(
            x: 0, y: 0,
            width: image.size.width + margin * 2,
            height: image.size.height + margin * 2
        ))
        // Shift coordinates so (0,0) stays the image's bottom-left corner -
        // all annotation math remains in image space.
        setBoundsOrigin(NSPoint(x: -margin, y: -margin))
    }

    /// The image's rect in canvas coordinates.
    var imageRect: CGRect {
        CGRect(origin: .zero, size: image.size)
    }

    /// The rect the viewport should try to keep visible: the image, plus the
    /// live background padding when a background is active. Kept off the
    /// annotation-driven `expandedContentRect` so the zoom is stable while
    /// drawing.
    var previewFitRect: CGRect {
        guard background != .none else { return imageRect }
        return pictureRect.insetBy(dx: -framePadding, dy: -framePadding)
    }

    /// Pixels per point.
    private lazy var pixelScale = Self.pixelScale(of: image)

    private static func pixelScale(of image: NSImage) -> CGFloat {
        guard image.size.width > 0, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 1 }
        return CGFloat(cgImage.width) / image.size.width
    }

    /// Whole pixels, or the picture would land between them and get soft.
    private var framePadding: CGFloat {
        let scale = pixelScale
        return (backgroundPadding * scale).rounded() / scale
    }

    /// The window itself, when the picture has room for a shadow around it.
    private var windowRect: CGRect? {
        guard shadowMargin > 0 else { return nil }
        let window = CGRect(origin: .zero, size: fullSize).insetBy(dx: shadowMargin, dy: shadowMargin)
            .offsetBy(dx: -frameOrigin.x, dy: -frameOrigin.y).intersection(imageRect)
        let scale = pixelScale
        let pixels = CGRect(x: (window.minX * scale).rounded(), y: (window.minY * scale).rounded(), width: (window.width * scale).rounded(), height: (window.height * scale).rounded())
        guard !window.isNull, pixels.width >= 1, pixels.height >= 1 else { return nil }
        return CGRect(x: pixels.minX / scale, y: pixels.minY / scale, width: pixels.width / scale, height: pixels.height / scale)
    }

    /// The part of the picture that is shown.
    private var pictureRect: CGRect {
        background == .none ? imageRect : windowRect ?? imageRect
    }

    /// Only the window, without the old shadow. Nil for every other picture.
    private var windowPicture: CGImage? {
        guard let rect = windowRect else { return nil }
        if let windowPictureCache { return windowPictureCache }
        let scale = pixelScale
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let window = cgImage.cropping(to: CGRect(
                  x: rect.minX * scale, y: CGFloat(cgImage.height) - rect.maxY * scale, width: rect.width * scale, height: rect.height * scale
              )) else { return nil }
        windowPictureCache = CaptureBackground.withoutShadow(window)
        return windowPictureCache
    }

    /// What a background is put around, for the small preview.
    var pictureForBackground: NSImage {
        guard let rect = windowRect, let picture = windowPicture else { return image }
        return NSImage(cgImage: picture, size: rect.size)
    }

    /// True when any pixel is see-through: a removed background, a window with
    /// its shadow or only its round corners. Drawn over a checkerboard, and
    /// growth fill is skipped.
    private(set) lazy var imageHasTransparency: Bool = Self.hasTransparency(image)

    static func hasTransparency(_ image: NSImage) -> Bool {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).map(ImageEncoder.hasTransparency) ?? false
    }

    /// Fill for canvas area exposed by overhanging annotations, the
    /// dominant color of the image's border, so the growth looks like the
    /// screenshot simply continues (a white page grows white).
    private lazy var edgeFillColor: NSColor = Self.dominantEdgeColor(of: image)

    /// The rect the export will cover: the picture plus the ink of marks that
    /// hang over its edge.
    func expandedContentRect(includeTemp: Bool = false) -> CGRect {
        let picture = pictureRect, scale = pixelScale
        var rect = picture
        for mark in annotations + (includeTemp ? [tempAnnotation].compactMap { $0 } : [])
        where !mark.staysInPicture && !isCut(mark) {
            rect = rect.union(ink(of: mark))
        }
        guard rect != picture else { return picture }
        rect = rect.intersection(bounds.union(picture))
        // Whole pixels, and exactly the edge of the picture where nothing hangs over.
        let minX = min(picture.minX, (rect.minX * scale).rounded(.down) / scale), maxX = max(picture.maxX, (rect.maxX * scale).rounded(.up) / scale)
        let minY = min(picture.minY, (rect.minY * scale).rounded(.down) / scale), maxY = max(picture.maxY, (rect.maxY * scale).rounded(.up) / scale)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Everything a mark paints, with its shadow (see `withAnnotationShadow`),
    /// which has the same size in pixels at every density.
    private func ink(of mark: Annotation) -> CGRect {
        guard !(mark is TranslationPatchAnnotation) else { return mark.inkBounds }
        let pixel = 1 / pixelScale, ink = mark.inkBounds.insetBy(dx: -4 * pixel, dy: -4 * pixel)
        return CGRect(x: ink.minX, y: ink.minY - 1.5 * pixel, width: ink.width, height: ink.height + 1.5 * pixel)
    }

    // MARK: - Marks and crops

    private static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// The marks that the crop to `frame` (in the full capture) cut off and
    /// that are still where they were.
    func cutMarks(in frame: CGRect) -> Set<UUID> {
        guard let places = cutMarks.last(where: { Self.isSame($0.frame, frame) })?.places else { return [] }
        return Set(annotations.filter { mark in
            places[mark.id].map { Self.isSame($0, mark.bounds.offsetBy(dx: frameOrigin.x, dy: frameOrigin.y)) } ?? false
        }.map(\.id))
    }

    private var frameInCapture: CGRect { CGRect(origin: frameOrigin, size: image.size) }

    private func isCut(_ mark: Annotation) -> Bool {
        !cutMarks.isEmpty && cutMarks(in: frameInCapture).contains(mark.id)
    }

    private func rememberCut(_ marks: [Annotation]) {
        let frame = frameInCapture
        cutMarks.removeAll { Self.isSame($0.frame, frame) }
        cutMarks.append((frame, Dictionary(uniqueKeysWithValues: marks.map { ($0.id, $0.bounds.offsetBy(dx: frameOrigin.x, dy: frameOrigin.y)) })))
    }

    /// Bottom first. A cover hides translated text too, but an arrow or a word
    /// that someone puts on a cover stays on top of it.
    private var inDrawingOrder: [Annotation] {
        func layer(_ mark: Annotation) -> Int { mark is TranslationPatchAnnotation ? 0 : mark is BlurAnnotation ? 1 : 2 }
        return (0...2).flatMap { index in annotations.filter { layer($0) == index } }
    }

    /// What the pointer can find: not the marks that a crop left outside.
    private var reachable: [Annotation] {
        guard !cutMarks.isEmpty else { return inDrawingOrder }
        let cut = cutMarks(in: frameInCapture)
        return inDrawingOrder.filter { !cut.contains($0.id) || ink(of: $0).intersects(imageRect) }
    }

    /// Dominant border color: histogram of a quantized 1-ring of edge pixels
    /// from a downscaled copy; the mode wins, refined by averaging its bucket.
    static func dominantEdgeColor(of image: NSImage) -> NSColor {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .white }
        let side = 64
        var buffer = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(
            data: &buffer, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .white }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        var histogram: [UInt32: (count: Int, r: Int, g: Int, b: Int)] = [:]
        func sample(_ x: Int, _ y: Int) {
            let i = (y * side + x) * 4
            let r = Int(buffer[i]), g = Int(buffer[i + 1]), b = Int(buffer[i + 2]), a = Int(buffer[i + 3])
            guard a > 200 else { return }
            // 4 bits per channel buckets similar colors together.
            let key = UInt32((r >> 4) << 8 | (g >> 4) << 4 | (b >> 4))
            var entry = histogram[key] ?? (0, 0, 0, 0)
            entry = (entry.count + 1, entry.r + r, entry.g + g, entry.b + b)
            histogram[key] = entry
        }
        for x in 0..<side {
            sample(x, 0); sample(x, side - 1)
        }
        for y in 1..<(side - 1) {
            sample(0, y); sample(side - 1, y)
        }

        guard let best = histogram.values.max(by: { $0.count < $1.count }), best.count > 0 else { return .white }
        return NSColor(
            red: CGFloat(best.r) / CGFloat(best.count) / 255,
            green: CGFloat(best.g) / CGFloat(best.count) / 255,
            blue: CGFloat(best.b) / CGFloat(best.count) / 255,
            alpha: 1
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - Cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    /// The cursor that makes sense for whatever is under the pointer.
    private func cursor(at point: CGPoint) -> NSCursor {
        if isPickingActive { return .pointingHand }
        if isTextSelectionActive { return .iBeam }

        if let field = textField, field.frame.insetBy(dx: -2, dy: -2).contains(point) {
            return .iBeam
        }

        if case .crop = mode {
            if let buttons = cropButtonRects(),
               buttons.cancel.contains(point) || buttons.apply.contains(point) {
                return .pointingHand
            }
            if let rect = cropRect {
                if let handle = cropHandle(at: point, rect: rect) { return cropCursor(for: handle) }
                if rect.contains(point) { return .openHand }
            }
            return .crosshair
        }

        // Grabbable geometry wins in every mode (click-through editing):
        // handles show directional resize, bodies show a hand.
        for annotation in reachable.reversed() {
            if let handle = annotation.handleAtPoint(point) {
                return handle.cursor
            }
        }
        if reachable.contains(where: { $0.hitTest(point) }) {
            return .openHand
        }

        switch mode {
        case .select:
            return .arrow
        case .tool(.text):
            return .iBeam
        case .tool:
            return .crosshair
        case .crop:
            return .crosshair
        }
    }

    /// Re-evaluates the cursor for the current pointer position, used when
    /// state changes without a mouse move (tool switch, drag end, OCR mode).
    func refreshCursor() {
        guard let window else { return }
        let locationInWindow = window.mouseLocationOutsideOfEventStream
        guard !pointerIsOverChrome(locationInWindow: locationInWindow) else { return }
        let point = convert(locationInWindow, from: nil)
        guard bounds.contains(point), visibleRect.contains(point) else { return }
        cursor(at: point).set()
    }

    /// True when the pointer is over the floating chrome (palettes, action
    /// bar) that overlays the canvas, the canvas must not manage the cursor
    /// there, or it stomps the chrome's own cursor and hover treatment.
    private func pointerIsOverChrome(locationInWindow: NSPoint) -> Bool {
        guard let window, let contentView = window.contentView, let container = contentView.superview else { return false }
        // The canvas runs on under the toolbar, which is not in the content
        // view, so a hit test there would still find the canvas.
        if locationInWindow.y >= window.contentLayoutRect.maxY { return true }
        // hitTest expects the SUPERVIEW's coordinate space. The hosting
        // content view is flipped, so converting into it first would mirror Y
        // and probe the wrong edge of the window.
        let hit = contentView.hitTest(container.convert(locationInWindow, from: nil))
        guard let hit else { return false }
        return hit !== self && !hit.isDescendant(of: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard !pointerIsOverChrome(locationInWindow: event.locationInWindow) else {
            NSCursor.arrow.set()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        cursor(at: point).set()
    }

    #if DEBUG
    func testIsOverChrome(_ point: NSPoint) -> Bool { pointerIsOverChrome(locationInWindow: point) }
    #endif

    private var wasOverChrome = false

    override func mouseMoved(with event: NSEvent) {
        guard !pointerIsOverChrome(locationInWindow: event.locationInWindow) else {
            // Set the arrow once on entry; re-setting it every move would
            // keep resetting tooltip idle timers in the chrome.
            if !wasOverChrome {
                wasOverChrome = true
                NSCursor.arrow.set()
            }
            return
        }
        wasOverChrome = false
        let point = convert(event.locationInWindow, from: nil)

        if isPickingActive, let targets = pickTargets {
            let hovered = targets.indices.last { targets[$0].rect.insetBy(dx: -6, dy: -6).contains(point) }
            if hovered != hoveredPickIndex {
                hoveredPickIndex = hovered
                needsDisplay = true
            }
        }

        if case .crop = mode {
            var hovered: CropBarButton?
            if let buttons = cropButtonRects() {
                if buttons.cancel.contains(point) { hovered = .cancel }
                else if buttons.apply.contains(point) { hovered = .apply }
            }
            if hovered != hoveredCropButton {
                hoveredCropButton = hovered
                needsDisplay = true
            }
        }

        cursor(at: point).set()
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Live preview of the grown canvas: overhanging annotations extend
        // the image with its own border color, Shottr-style. Transparent
        // images get a checkerboard instead, and no color fill.
        let content = expandedContentRect(includeTemp: true)
        if imageHasTransparency, background == .none { drawCheckerboard(in: content, ctx: ctx) }
        paint(content, in: ctx, temp: tempAnnotation)

        // Arrow/line handles are always visible (dimmed until selected);
        // shape handles appear on selection. Hidden while cropping.
        if case .crop = mode {} else {
            for annotation in reachable {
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

        if activeHandle == .strokeControl, let annotation = activeAnnotation {
            drawStrokeWidthLabel(for: annotation)
        }

        if isPickingActive {
            drawPickOverlay(in: ctx)
        }
    }

    /// Everything a person gets: background, shadow, picture and marks. The
    /// canvas and the exported file both come from here, so they are the same.
    private func paint(_ content: CGRect, in ctx: CGContext, temp: Annotation? = nil) {
        let isCard = background != .none && !imageHasTransparency
        ctx.saveGState()
        if background != .none {
            // The shadow of the card, or of the shape of a see-through picture.
            let card = isCard ? content : pictureRect
            background.fill(content.insetBy(dx: -framePadding, dy: -framePadding), shadow: shadow(of: card), of: card, in: ctx)
            if isCard {
                ctx.addPath(CaptureBackground.cardPath(content))
                ctx.clip()
            }
        }
        if !imageHasTransparency, content != imageRect {
            ctx.setFillColor(edgeFillColor.cgColor)
            ctx.fill(content)
        }

        let marks = inDrawingOrder + [temp].compactMap { $0 }
        let covers = marks.compactMap { $0 as? BlurAnnotation }
        // A cover replaces what is under it. In its own layer, or it would
        // take away the background as well.
        let isLayered = imageHasTransparency && !covers.isEmpty
        if isLayered { ctx.beginTransparencyLayer(in: content, auxiliaryInfo: nil) }
        if background != .none, let window = windowPicture {
            ctx.draw(window, in: pictureRect)
        } else {
            image.draw(in: imageRect)
        }
        ctx.clip(to: content)
        for case let patch as TranslationPatchAnnotation in marks { patch.draw(in: ctx, imageSize: image.size) }
        for cover in covers {
            inPicture(ctx) { draw(cover, in: ctx, replacing: isLayered, cached: cover !== temp) }
        }
        if isLayered {
            ctx.endTransparencyLayer()
            ctx.clip(to: content)
        }

        for mark in marks where !(mark is BlurAnnotation || mark is TranslationPatchAnnotation) {
            guard mark.staysInPicture else { mark.draw(in: ctx, imageSize: image.size); continue }
            inPicture(ctx) { mark.draw(in: ctx, imageSize: image.size) }
        }
        if let temp = temp as? BlurAnnotation { temp.draw(in: ctx, imageSize: image.size) }
        ctx.restoreGState()
    }

    private func inPicture(_ ctx: CGContext, _ body: () -> Void) {
        ctx.saveGState()
        ctx.clip(to: pictureRect)
        body()
        ctx.restoreGState()
    }

    private func shadow(of card: CGRect) -> CGImage? {
        if let shadowCache, shadowCache.card == card { return shadowCache.image }
        let shape = imageHasTransparency ? windowPicture ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil) : nil
        shadowCache = CaptureBackground.shadow(of: shape, size: card.size).map { (card, $0) }
        return shadowCache?.image
    }

    /// The classic transparency checkerboard, drawn behind see-through images.
    private func drawCheckerboard(in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(NSColor(white: 0.16, alpha: 1).cgColor)
        ctx.fill(rect)
        ctx.setFillColor(NSColor(white: 0.22, alpha: 1).cgColor)
        let square: CGFloat = 8
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX + (row % 2 == 0 ? 0 : square)
            while x < rect.maxX {
                ctx.fill(CGRect(x: x, y: y, width: square, height: square))
                x += square * 2
            }
            y += square
            row += 1
        }
        ctx.restoreGState()
    }

    private func drawPickOverlay(in ctx: CGContext) {
        guard let targets = pickTargets else { return }

        ctx.setFillColor(NSColor.black.withAlphaComponent(0.4).cgColor)
        ctx.fill(bounds)

        for (index, target) in targets.enumerated() {
            let isHovered = hoveredPickIndex == index
            let isPicked = pickedIndices.contains(index)
            let accent = NSColor.white

            if let mask = target.mask {
                // Silhouette highlight: tint exactly the subject's pixels.
                ctx.saveGState()
                ctx.clip(to: imageRect, mask: mask)
                if isPicked || isHovered {
                    ctx.setFillColor(accent.withAlphaComponent(isPicked ? 0.5 : 0.35).cgColor)
                } else {
                    ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
                }
                ctx.fill(imageRect)
                ctx.restoreGState()
            } else {
                let rect = target.rect.insetBy(dx: -4, dy: -4)
                let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.addPath(path)
                ctx.setFillColor(
                    (isPicked || isHovered ? accent.withAlphaComponent(0.3) : NSColor.white.withAlphaComponent(0.15)).cgColor
                )
                ctx.fillPath()
                ctx.addPath(path)
                ctx.setStrokeColor((isHovered || isPicked ? accent : NSColor.white.withAlphaComponent(0.6)).cgColor)
                ctx.setLineWidth(isHovered ? 2.5 : 1.5)
                ctx.strokePath()
            }

            // Label badge above the target.
            let text = target.label
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: isHovered || isPicked ? Design.hex(0x17181B) : NSColor.white,
            ]
            let size = (text as NSString).size(withAttributes: attrs)
            let badge = NSRect(
                x: target.rect.midX - size.width / 2 - 7,
                y: min(target.rect.maxY + 6, bounds.maxY - size.height - 10),
                width: size.width + 14,
                height: size.height + 6
            )
            let bg = NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2)
            ((isHovered || isPicked) ? NSColor.white : Design.hex(0x17181B, 0.86)).setFill()
            bg.fill()
            (text as NSString).draw(at: NSPoint(x: badge.origin.x + 7, y: badge.origin.y + 3), withAttributes: attrs)
        }
    }

    private func drawStrokeWidthLabel(for annotation: Annotation) {
        let text = "\(Int(annotation.strokeWidth)) pt"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let dot = annotation.strokeControlPoint
        let labelRect = NSRect(x: dot.x + 12, y: dot.y - size.height / 2 - 3, width: size.width + 12, height: size.height + 6)
        let bg = NSBezierPath(roundedRect: labelRect, xRadius: labelRect.height / 2, yRadius: labelRect.height / 2)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        (text as NSString).draw(at: NSPoint(x: labelRect.origin.x + 6, y: labelRect.origin.y + 3), withAttributes: attrs)
    }

    private func drawCropOverlay(_ rect: CGRect, in ctx: CGContext) {
        // Never trust the rect: CGRect.null or NaN dimensions reach AppKit
        // as non-finite bezier points, which throw and take the app down.
        guard !rect.isNull, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return }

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

        // Grab handles: rounded white arms at the corners plus ticks at the
        // edge midpoints, the system screenshot UI's visual language for
        // "this box is adjustable".
        let arm = min(18, min(rect.width, rect.height) / 3)
        if arm >= 6 {
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(4)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let o: CGFloat = 1.25 // sit just outside the hairline border
            let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (rect.minX - o, rect.maxY + o, 1, -1),
                (rect.maxX + o, rect.maxY + o, -1, -1),
                (rect.minX - o, rect.minY - o, 1, 1),
                (rect.maxX + o, rect.minY - o, -1, 1),
            ]
            for (x, y, dx, dy) in corners {
                ctx.move(to: CGPoint(x: x + arm * dx, y: y))
                ctx.addLine(to: CGPoint(x: x, y: y))
                ctx.addLine(to: CGPoint(x: x, y: y + arm * dy))
            }
            let tick = arm * 0.9
            ctx.move(to: CGPoint(x: rect.midX - tick / 2, y: rect.maxY + o))
            ctx.addLine(to: CGPoint(x: rect.midX + tick / 2, y: rect.maxY + o))
            ctx.move(to: CGPoint(x: rect.midX - tick / 2, y: rect.minY - o))
            ctx.addLine(to: CGPoint(x: rect.midX + tick / 2, y: rect.minY - o))
            ctx.move(to: CGPoint(x: rect.minX - o, y: rect.midY - tick / 2))
            ctx.addLine(to: CGPoint(x: rect.minX - o, y: rect.midY + tick / 2))
            ctx.move(to: CGPoint(x: rect.maxX + o, y: rect.midY - tick / 2))
            ctx.addLine(to: CGPoint(x: rect.maxX + o, y: rect.midY + tick / 2))
            // A dark edge, or they vanish on white pages.
            if let handles = ctx.path {
                ctx.setStrokeColor(Design.hex(0x17181B, 0.55).cgColor)
                ctx.setLineWidth(6)
                ctx.strokePath()
                ctx.addPath(handles)
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(4)
            }
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Size label above the box (the action bar owns the space below).
        let text = "\(Int(rect.width)) × \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        var labelY = rect.maxY + 14
        if labelY + size.height > bounds.maxY - 4 { labelY = rect.maxY - size.height - 14 }
        let labelRect = NSRect(
            x: max(bounds.minX + 4, min(rect.midX - size.width / 2 - 8, bounds.maxX - size.width - 20)),
            y: labelY,
            width: size.width + 16,
            height: size.height + 6
        )
        let bg = NSBezierPath(roundedRect: labelRect, xRadius: labelRect.height / 2, yRadius: labelRect.height / 2)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        (text as NSString).draw(
            at: NSPoint(x: labelRect.origin.x + 8, y: labelRect.origin.y + 3),
            withAttributes: attrs
        )

        drawCropButtons()
    }

    /// Where the covers are. When this changes, what was read before from the
    /// picture may show something that is hidden now.
    var coveredAreas: [CGRect] { annotations.filter { $0 is BlurAnnotation }.map(\.bounds) }

    /// The picture with only the covers on it, at full pixel size. Everything
    /// that reads the picture reads this one, or it gives away what is hidden.
    func coveredImage() -> NSImage {
        let covers = annotations.compactMap { $0 as? BlurAnnotation }
        guard !covers.isEmpty, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(
                  data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        ctx.scaleBy(x: CGFloat(cgImage.width) / image.size.width, y: CGFloat(cgImage.height) / image.size.height)
        for cover in covers { draw(cover, in: ctx, replacing: true) }
        return ctx.makeImage().map { NSImage(cgImage: $0, size: image.size) } ?? image
    }

    private func draw(_ blur: BlurAnnotation, in ctx: CGContext, replacing: Bool, cached useCache: Bool = true) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height

        let imgRect = CGRect(
            x: blur.bounds.origin.x * scaleX,
            y: CGFloat(cgImage.height) - (blur.bounds.origin.y + blur.bounds.height) * scaleY,
            width: blur.bounds.width * scaleX,
            height: blur.bounds.height * scaleY
        )

        let clampedRect = imgRect.integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard clampedRect.width > 0, clampedRect.height > 0 else { return }

        // Draw into the view-space equivalent of the CLAMPED rect: for a
        // region straddling the image edge, drawing into blur.bounds would
        // stretch the in-image crop across the whole region.
        let drawRect = CGRect(
            x: clampedRect.minX / scaleX,
            y: (CGFloat(cgImage.height) - clampedRect.maxY) / scaleY,
            width: clampedRect.width / scaleX,
            height: clampedRect.height / scaleY
        )
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // See-through places have a see-through blur, and the original must
        // not show through that.
        if replacing { ctx.setBlendMode(.copy) }

        if blur.isSolid {
            // No soft edge: that would mix in what is under it.
            ctx.setShouldAntialias(false)
            ctx.setFillColor(blur.color.withAlphaComponent(1).cgColor)
            ctx.fill(drawRect)
            return
        }

        // The Gaussian blur is far too slow to re-run on every needsDisplay
        // (each drag frame re-blurs every region); cache per annotation and
        // invalidate on geometry/strength/base-image change.
        let output: CGImage
        if let cached = blurRenderCache[blur.id],
           cached.bounds == blur.bounds, cached.block == blur.blockSize {
            output = cached.image
        } else {
            guard let cropped = cgImage.cropping(to: clampedRect) else { return }
            guard let rendered = Self.obscured(cropped, block: blur.blockSize * scaleX, isOpaque: !imageHasTransparency, context: ciContext) else { return }
            if useCache { blurRenderCache[blur.id] = (bounds: blur.bounds, block: blur.blockSize, image: rendered) }
            output = rendered
        }
        ctx.draw(output, in: drawRect)
    }

    /// Hides what is in `image` well enough that it cannot be read. It is
    /// still made from the original, so secrets are for a solid cover. Blocks
    /// are averaged first and then smoothed: a plain blur of this size leaves
    /// large text readable and is easier to undo. Edges are extended outward,
    /// because a blur that fades to transparent there let the original show
    /// through.
    static func obscured(_ image: CGImage, block: CGFloat, isOpaque: Bool, context: CIContext) -> CGImage? {
        let source = CIImage(cgImage: image)
        let extent = source.extent
        let block = max(4, block)
        // CIPixellate samples rather than averages, so smooth before it too.
        let result = source.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(block * 0.5))
            .applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: block,
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
            ])
            .applyingGaussianBlur(sigma: Double(block * 0.6))
            .cropped(to: extent)
        // Rounding leaves some of it at 254 of 255: a trace of the original.
        return context.createCGImage(isOpaque ? result.settingAlphaOne(in: extent) : result, from: extent, format: .RGBA8, colorSpace: ImageEncoder.sRGB)
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        commitTextEditing()

        if isPickingActive {
            guard let targets = pickTargets,
                  let index = targets.indices.last(where: { targets[$0].rect.insetBy(dx: -6, dy: -6).contains(point) })
            else { return }
            if pickAllowsMultiple {
                if pickedIndices.contains(index) {
                    pickedIndices.remove(index)
                } else {
                    pickedIndices.insert(index)
                }
                needsDisplay = true
            } else {
                let commit = onPickCommit
                exitPicking()
                commit?([index])
            }
            return
        }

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
            if let buttons = cropButtonRects() {
                if buttons.cancel.contains(point) {
                    cancelCrop()
                    return
                }
                if buttons.apply.contains(point) {
                    onCropCommit?()
                    return
                }
            }
            dragStart = point
            if let rect = cropRect, let handle = cropHandle(at: point, rect: rect) {
                cropDrag = .resize(handle)
                cropDragBaseRect = rect
            } else if let rect = cropRect, rect.contains(point) {
                cropDrag = .move(grab: CGSize(width: point.x - rect.minX, height: point.y - rect.minY))
            } else {
                cropDrag = .new
                cropRect = nil
            }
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

        // A grabbed annotation moves/resizes the same way from every tool.
        let modifiers = event.modifierFlags
        if activeAnnotation != nil {
            handleSelectionMouseDrag(to: point, modifiers: modifiers)
        } else {
            switch mode {
            case .select:
                handleSelectionMouseDrag(to: point, modifiers: modifiers)
            case .tool:
                handleToolMouseDrag(to: point, modifiers: modifiers)
            case .crop:
                handleCropMouseDrag(to: point, modifiers: modifiers)
            }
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
            if activeAnnotation != nil {
                handleSelectionMouseUp()
            }
            handleToolMouseUp(tool: tool, at: point)
        case .crop:
            if let rect = cropRect, rect.width < 4 || rect.height < 4 {
                cropRect = nil
            }
            cropDrag = nil
            cropDragBaseRect = nil
        }

        dragStart = nil
        activeHandle = nil
        needsDisplay = true
        refreshCursor()
    }

    // MARK: - Selection Mode

    private func handleSelectionMouseDown(at point: CGPoint, clickCount: Int) {
        if clickCount == 2,
           let textAnnotation = reachable.last(where: { $0.hitTest(point) }) as? TextAnnotation {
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
        for annotation in reachable.reversed() {
            if let handle = annotation.handleAtPoint(point) {
                deselectAll()
                annotation.isSelected = true
                activeHandle = handle
                activeAnnotation = annotation
                dragStart = point
                beginGeometryEdit(of: annotation)
                handle.cursor.set()
                needsDisplay = true
                onSelectionChanged?()
                return true
            }
        }

        if let hit = reachable.last(where: { $0.hitTest(point) }) {
            deselectAll()
            hit.isSelected = true
            activeAnnotation = hit
            dragStart = point
            beginGeometryEdit(of: hit)
            NSCursor.closedHand.set()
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

    /// Where a mark can go: the canvas, so it can never be pushed fully
    /// outside it (where it would become unclickable), or for covers and
    /// highlights the picture. What a crop left outside may stay there.
    private func room(for mark: Annotation) -> CGRect {
        mark.staysInPicture ? imageRect.union(mark.bounds) : bounds
    }

    private func clamped(_ point: CGPoint, to room: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, room.minX), room.maxX),
            y: min(max(point.y, room.minY), room.maxY)
        )
    }

    /// Restricts a move delta so `mark` stays inside its room. Axes where
    /// it is larger than the room are left free (clamping would invert and
    /// force movement).
    private func clampedMoveDelta(_ delta: CGSize, for mark: Annotation) -> CGSize {
        let rect = mark.bounds, room = room(for: mark)
        var dx = delta.width
        var dy = delta.height
        if rect.width <= room.width {
            dx = min(max(dx, room.minX - rect.minX), room.maxX - rect.maxX)
        }
        if rect.height <= room.height {
            dy = min(max(dy, room.minY - rect.minY), room.maxY - rect.maxY)
        }
        return CGSize(width: dx, height: dy)
    }

    private func handleSelectionMouseDrag(to point: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard let annotation = activeAnnotation, let start = dragStart else { return }
        let shift = modifiers.contains(.shift)

        if let handle = activeHandle {
            // Handles follow the cursor, but never past the edge.
            let room = room(for: annotation)
            let target = clamped(point, to: room)

            // Shift on a line/arrow endpoint locks it to 45-degree steps
            // around the opposite endpoint.
            if shift, handle == .lineStart || handle == .lineEnd {
                var anchor: CGPoint?
                var current: CGPoint?
                if let line = annotation as? LineAnnotation {
                    anchor = handle == .lineStart ? line.endPoint : line.startPoint
                    current = handle == .lineStart ? line.startPoint : line.endPoint
                } else if let arrow = annotation as? ArrowAnnotation {
                    anchor = handle == .lineStart ? arrow.endPoint : arrow.startPoint
                    current = handle == .lineStart ? arrow.startPoint : arrow.endPoint
                }
                if let anchor, let current {
                    let desired = Self.snapped45(from: anchor, to: target)
                    annotation.applyResize(handle: handle, delta: CGSize(
                        width: desired.x - current.x,
                        height: desired.y - current.y
                    ))
                    dragStart = target
                    didDragSelection = true
                    return
                }
            }

            let delta = CGSize(width: target.x - start.x, height: target.y - start.y)
            annotation.applyResize(handle: handle, delta: delta)
            // The handle is held a few points beside the edge.
            let inside = annotation.bounds.intersection(room)
            if annotation.staysInPicture, !inside.isNull { annotation.bounds = inside }
            dragStart = target
        } else {
            var raw = CGSize(width: point.x - start.x, height: point.y - start.y)
            if shift {
                // Axis-locked move.
                if abs(raw.width) >= abs(raw.height) {
                    raw.height = 0
                } else {
                    raw.width = 0
                }
            }
            let delta = clampedMoveDelta(raw, for: annotation)
            annotation.move(by: delta)
            // Advance the reference by what was actually applied, so the
            // annotation unsticks exactly when the cursor comes back.
            dragStart = CGPoint(x: start.x + delta.width, y: start.y + delta.height)
        }
        didDragSelection = true
    }

    /// Locks `point` to the nearest 45-degree direction around `anchor`.
    static func snapped45(from anchor: CGPoint, to point: CGPoint) -> CGPoint {
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        let step = CGFloat.pi / 4
        let angle = round(atan2(dy, dx) / step) * step
        let length = hypot(dx, dy)
        return CGPoint(x: anchor.x + cos(angle) * length, y: anchor.y + sin(angle) * length)
    }

    private func handleSelectionMouseUp() {
        if didDragSelection, let annotation = activeAnnotation, let restore = pendingGeometryRestore {
            recordUndo(.edit(revert: restore, reapply: annotation.captureGeometry()))
            onAnnotationsChanged?()
            // Stroke-dot edits become the default for the next annotations.
            if activeHandle == .strokeControl {
                onSelectionChanged?()
            }
        }
        pendingGeometryRestore = nil
        didDragSelection = false
        activeAnnotation = nil
        activeHandle = nil
    }

    /// Picks a badge spot near the target: inside the image and clear of other
    /// number badges, preferring up-right. Searches outward in rings so a
    /// crowded or edge click still lands the badge in open space with a visible
    /// leader, instead of dropping it on the click point where it is useless.
    private func numberBadgeCenter(for target: CGPoint) -> CGPoint {
        let radius: CGFloat = 14
        // Keep the badge at least this far from the target so the balloon
        // pointer always draws (it is suppressed below radius + 2).
        let minGap = radius + 20
        let others = annotations.compactMap { ($0 as? NumberAnnotation)?.badgeRect }
        let room = imageRect.insetBy(dx: radius + 6, dy: radius + 6) // with its shadow

        func badgeRect(_ center: CGPoint) -> CGRect {
            CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        }
        func isClear(_ center: CGPoint) -> Bool {
            !others.contains { $0.insetBy(dx: -4, dy: -4).intersects(badgeRect(center)) }
        }

        // Angles sweep out from up-right (image y grows upward, so +y is up).
        let angles: [CGFloat] = [45, 0, 90, -45, 135, -90, 180, -135].map { $0 * .pi / 180 }
        var fallback: CGPoint?
        var distance = minGap
        while distance <= 240 {
            for angle in angles {
                let center = CGPoint(
                    x: target.x + cos(angle) * distance,
                    y: target.y + sin(angle) * distance
                )
                guard room.contains(center) else { continue }
                if isClear(center) { return center }
                // First in-room-but-crowded spot: used only if nothing is clear.
                if fallback == nil { fallback = center }
            }
            distance += 22
        }
        if let fallback { return fallback }
        // Image too small for any offset: clamp a preferred up-right spot in,
        // keeping the gap so the pointer still shows.
        return CGPoint(
            x: min(max(target.x + minGap * 0.7, room.minX), room.maxX),
            y: min(max(target.y + minGap * 0.7, room.minY), room.maxY)
        )
    }

    // MARK: - OCR text selection

    /// Enters text-selection mode with blocks given in image-pixel coordinates
    /// (top-left origin), as produced by OCRService.
    func enterTextSelection(pixelBlocks: [RecognizedTextBlock]) {
        // Symmetric with enterPicking (which exits text selection): the two
        // overlay modes fight over mouseDown if both are active.
        exitPicking()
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
        refreshCursor()
    }

    func exitTextSelection() {
        textBlocks = nil
        textSelectionStart = nil
        textSelectionRect = nil
        selectedTextIndices = []
        needsDisplay = true
        refreshCursor()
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

    private func handleCropMouseDrag(to rawPoint: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        switch cropDrag {
        case .move(let grab):
            guard let rect = cropRect else { return }
            let origin = CGPoint(
                x: min(max(rawPoint.x - grab.width, imageRect.minX), max(imageRect.minX, imageRect.maxX - rect.width)),
                y: min(max(rawPoint.y - grab.height, imageRect.minY), max(imageRect.minY, imageRect.maxY - rect.height))
            )
            cropRect = CGRect(origin: origin, size: rect.size)

        case .resize(let handle):
            guard let base = cropDragBaseRect else { return }
            let point = CGPoint(
                x: min(max(rawPoint.x, imageRect.minX), imageRect.maxX),
                y: min(max(rawPoint.y, imageRect.minY), imageRect.maxY)
            )
            var minX = base.minX, maxX = base.maxX
            var minY = base.minY, maxY = base.maxY
            switch handle {
            case .topLeft: minX = point.x; maxY = point.y
            case .top: maxY = point.y
            case .topRight: maxX = point.x; maxY = point.y
            case .right: maxX = point.x
            case .bottomRight: maxX = point.x; minY = point.y
            case .bottom: minY = point.y
            case .bottomLeft: minX = point.x; minY = point.y
            case .left: minX = point.x
            }
            cropRect = CGRect(
                x: min(minX, maxX), y: min(minY, maxY),
                width: abs(maxX - minX), height: abs(maxY - minY)
            )

        case .new, nil:
            guard let start = dragStart else { return }
            var point = rawPoint
            if modifiers.contains(.shift) {
                let w = point.x - start.x
                let h = point.y - start.y
                let side = max(abs(w), abs(h))
                point = CGPoint(
                    x: start.x + (w < 0 ? -side : side),
                    y: start.y + (h < 0 ? -side : side)
                )
            }
            let rect = CGRect(
                x: min(start.x, point.x),
                y: min(start.y, point.y),
                width: abs(point.x - start.x),
                height: abs(point.y - start.y)
            )
            // Cropping only makes sense within the image itself. A drag
            // entirely outside the image intersects to CGRect.null (infinite
            // origin!), which must never be stored: the crop overlay draws
            // this rect and NSBezierPath throws on non-finite coordinates.
            let clipped = rect.intersection(imageRect)
            cropRect = clipped.isNull ? nil : clipped
        }
    }

    /// The handle (corner or edge band, ~10pt tolerance) under `point`.
    private func cropHandle(at point: CGPoint, rect: CGRect) -> CropHandle? {
        let tolerance: CGFloat = 10
        guard point.x >= rect.minX - tolerance, point.x <= rect.maxX + tolerance,
              point.y >= rect.minY - tolerance, point.y <= rect.maxY + tolerance else { return nil }
        let nearLeft = abs(point.x - rect.minX) <= tolerance
        let nearRight = abs(point.x - rect.maxX) <= tolerance
        let nearBottom = abs(point.y - rect.minY) <= tolerance
        let nearTop = abs(point.y - rect.maxY) <= tolerance
        switch (nearLeft, nearRight, nearBottom, nearTop) {
        case (true, _, _, true): return .topLeft
        case (_, true, _, true): return .topRight
        case (true, _, true, _): return .bottomLeft
        case (_, true, true, _): return .bottomRight
        case (_, _, _, true): return .top
        case (_, _, true, _): return .bottom
        case (true, _, _, _): return .left
        case (_, true, _, _): return .right
        default: return nil
        }
    }

    /// Same inverted frameResize mapping the annotation handles use (the
    /// canvas is unflipped; the cursor API speaks flipped positions).
    private func cropCursor(for handle: CropHandle) -> NSCursor {
        switch handle {
        case .topLeft: return .frameResize(position: .bottomLeft, directions: .all)
        case .top: return .frameResize(position: .bottom, directions: .all)
        case .topRight: return .frameResize(position: .bottomRight, directions: .all)
        case .right: return .frameResize(position: .right, directions: .all)
        case .bottomRight: return .frameResize(position: .topRight, directions: .all)
        case .bottom: return .frameResize(position: .top, directions: .all)
        case .bottomLeft: return .frameResize(position: .topLeft, directions: .all)
        case .left: return .frameResize(position: .left, directions: .all)
        }
    }

    /// Layout of the floating Cancel/Crop chips: below the selection,
    /// floated inside its bottom edge when there is no room, clamped to the
    /// canvas. Nil while dragging or when the selection is too small to act
    /// on (the chips only exist for settled, croppable boxes).
    private func cropButtonRects() -> (cancel: CGRect, apply: CGRect)? {
        guard case .crop = mode, cropDrag == nil, let rect = cropRect,
              rect.width >= 4, rect.height >= 4 else { return nil }
        let height: CGFloat = 32
        let applyWidth: CGFloat = 88
        let gap: CGFloat = 8
        let total = height + gap + applyWidth
        var y = rect.minY - height - 12
        if y < bounds.minY + 4 { y = rect.minY + 12 }
        var x = rect.midX - total / 2
        x = min(max(x, bounds.minX + 4), max(bounds.minX + 4, bounds.maxX - total - 4))
        return (
            CGRect(x: x, y: y, width: height, height: height),
            CGRect(x: x + height + gap, y: y, width: applyWidth, height: height)
        )
    }

    private func drawCropButtons() {
        guard let buttons = cropButtonRects() else { return }

        func drawSymbol(_ name: String, centeredIn rect: CGRect, offsetX: CGFloat = 0, color: NSColor = .white) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
                .applying(.init(paletteColors: [color]))
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
            let size = symbol.size
            symbol.draw(in: CGRect(
                x: rect.midX - size.width / 2 + offsetX,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }

        // Cancel: dark circular chip, same language as the size label.
        let cancelHovered = hoveredCropButton == .cancel
        NSColor.black.withAlphaComponent(cancelHovered ? 0.8 : 0.65).setFill()
        NSBezierPath(ovalIn: buttons.cancel).fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let cancelRing = NSBezierPath(ovalIn: buttons.cancel.insetBy(dx: 0.5, dy: 0.5))
        cancelRing.lineWidth = 1
        cancelRing.stroke()
        drawSymbol("xmark", centeredIn: buttons.cancel)

        // Apply: the one filled button.
        let applyHovered = hoveredCropButton == .apply
        NSColor(white: applyHovered ? 0.88 : 1, alpha: 1).setFill()
        NSBezierPath(smooth: buttons.apply, radius: buttons.apply.height / 2).fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        let applyRing = NSBezierPath(smooth: buttons.apply.insetBy(dx: 0.5, dy: 0.5), radius: buttons.apply.height / 2)
        applyRing.lineWidth = 1
        applyRing.stroke()

        let title = "Crop"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: Design.hex(0x17181B),
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let iconWidth: CGFloat = 15
        let spacing: CGFloat = 5
        let contentWidth = iconWidth + spacing + textSize.width
        let contentX = buttons.apply.midX - contentWidth / 2
        drawSymbol("crop", centeredIn: CGRect(
            x: contentX, y: buttons.apply.minY,
            width: iconWidth, height: buttons.apply.height
        ), color: Design.hex(0x17181B))
        (title as NSString).draw(
            at: NSPoint(
                x: contentX + iconWidth + spacing,
                y: buttons.apply.midY - textSize.height / 2
            ),
            withAttributes: attrs
        )
    }

    var hasCropSelection: Bool {
        cropRect != nil
    }

    /// Dev/preview hook: seeds a crop selection without mouse input so the
    /// overlay chrome (handles, action bar) can be snapshot-verified.
    func setCropSelection(_ rect: CGRect) {
        let clipped = rect.intersection(imageRect)
        cropRect = clipped.isNull ? nil : clipped
        needsDisplay = true
    }

    func cancelCrop() {
        cropRect = nil
        needsDisplay = true
    }

    /// Crops the image (and shifts annotations) to the current crop rect.
    /// Returns true when a crop was applied.
    @discardableResult
    func applyCrop() -> Bool {
        guard let rect = cropRect?.intersection(imageRect).integral,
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
        recordUndo(.crop(previous: image, current: newImage, origin: rect.origin))
        moveFrame(by: rect.origin)

        for annotation in annotations {
            annotation.move(by: CGSize(width: -rect.minX, height: -rect.minY))
        }
        replaceImage(with: newImage)
        rememberCut(annotations.filter { !imageRect.contains(ink(of: $0)) })
        cropRect = nil
        onAnnotationsChanged?()
        return true
    }

    private func moveFrame(by delta: CGPoint) {
        frameOrigin = CGPoint(x: frameOrigin.x + delta.x, y: frameOrigin.y + delta.y)
    }

    /// Reapplies a saved crop. The annotations are already relative to it,
    /// and undo brings the full capture back. `cut` are the marks that the crop
    /// had cut off; older versions did not save them.
    func restoreCrop(_ saved: CGRect, cut: [Int]? = nil) {
        let rect = saved.intersection(imageRect)
        guard !rect.isNull, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height
        let pixels = CGRect(
            x: rect.minX * scaleX, y: (image.size.height - rect.maxY) * scaleY,
            width: rect.width * scaleX, height: rect.height * scaleY
        ).intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard pixels.width >= 1, pixels.height >= 1, let cropped = cgImage.cropping(to: pixels) else { return }
        let newImage = NSImage(cgImage: cropped, size: rect.size)
        recordUndo(.crop(previous: image, current: newImage, origin: rect.origin))
        moveFrame(by: rect.origin)
        replaceImage(with: newImage)
        rememberCut(cut?.filter(annotations.indices.contains).map { annotations[$0] } ?? annotations.filter { !ink(of: $0).intersects(imageRect) })
        onAnnotationsChanged?()
    }

    /// Replaces the base image in place (same size, annotations untouched)
    /// as a single undoable step.
    func applyImageEdit(_ newImage: NSImage) {
        applyImageTransition(to: newImage, shiftingAnnotationsBy: .zero)
    }

    /// Replaces the image AND shifts annotations by -origin (crop semantics)
    /// in one undoable step. Subject lift uses it for its auto-trim and for
    /// restoring the untrimmed original.
    func applyImageTransition(to newImage: NSImage, shiftingAnnotationsBy origin: CGPoint) {
        recordUndo(.crop(previous: image, current: newImage, origin: origin))
        moveFrame(by: origin)
        for annotation in annotations {
            annotation.move(by: CGSize(width: -origin.x, height: -origin.y))
        }
        replaceImage(with: newImage)
        onAnnotationsChanged?()
    }

    private func replaceImage(with newImage: NSImage) {
        image = newImage
        // Blur tiles were rendered from the old pixels.
        blurRenderCache.removeAll()
        windowPictureCache = nil
        shadowCache = nil
        pixelScale = Self.pixelScale(of: newImage)
        edgeFillColor = Self.dominantEdgeColor(of: newImage)
        imageHasTransparency = Self.hasTransparency(newImage)
        let margin = Self.contentMargin
        setFrameSize(NSSize(
            width: newImage.size.width + margin * 2,
            height: newImage.size.height + margin * 2
        ))
        setBoundsOrigin(NSPoint(x: -margin, y: -margin))
        needsDisplay = true
        onImageChanged?(newImage)
    }

    // MARK: - Tool Mode

    private func handleToolMouseDown(tool: AnnotationTool, at point: CGPoint) {
        // Click-through: clicking an existing annotation (or one of its
        // always-visible handles) edits it instead of drawing a new one on
        // top, without leaving the current tool. Drawing over an annotation
        // still works by starting the drag from empty space.
        if grabAnnotation(at: point) {
            return
        }
        deselectAll()

        dragStart = point

        switch tool {
        case .text:
            beginTextEditing(at: point)
        case .number:
            let annotation = NumberAnnotation(
                target: point,
                badgeCenter: numberBadgeCenter(for: point),
                number: numberCounter,
                color: currentColor
            )
            numberCounter += 1
            addAnnotation(annotation)
            pendingNumber = annotation
            needsDisplay = true
        default:
            break
        }
    }

    private func handleToolMouseDrag(to rawPoint: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard let start = dragStart, case .tool(let tool) = mode else { return }
        let shift = modifiers.contains(.shift)
        var point = clamped(rawPoint, to: bounds)

        // Shift: 45-degree lock for line-based tools, squares for box tools.
        if shift {
            switch tool {
            case .arrow, .line:
                point = clamped(Self.snapped45(from: start, to: point), to: bounds)
            default:
                let w = point.x - start.x
                let h = point.y - start.y
                let side = max(abs(w), abs(h))
                point = clamped(CGPoint(
                    x: start.x + (w < 0 ? -side : side),
                    y: start.y + (h < 0 ? -side : side)
                ), to: bounds)
            }
        }

        let rect = CGRect(
            x: min(start.x, point.x),
            y: min(start.y, point.y),
            width: abs(point.x - start.x),
            height: abs(point.y - start.y)
        )
        let inside = rect.intersection(imageRect)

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
            tempAnnotation = inside.isEmpty ? nil : BlurAnnotation(bounds: inside, color: currentCoverColor)
        case .highlight:
            tempAnnotation = inside.isEmpty ? nil : HighlightAnnotation(bounds: inside, color: currentColor)
        case .number:
            pendingNumber?.moveBadge(to: point)
        case .text:
            break
        }
    }

    private func handleToolMouseUp(tool: AnnotationTool, at point: CGPoint) {
        pendingNumber = nil
        guard let temp = tempAnnotation else { return }
        defer { tempAnnotation = nil }

        // Discard degenerate shapes from stray clicks / 1px drags.
        let keep: Bool
        switch temp {
        case let arrow as ArrowAnnotation:
            keep = hypot(arrow.endPoint.x - arrow.startPoint.x, arrow.endPoint.y - arrow.startPoint.y) > 8
        case let line as LineAnnotation:
            keep = hypot(line.endPoint.x - line.startPoint.x, line.endPoint.y - line.startPoint.y) > 8
        default:
            keep = temp.bounds.width > 3 || temp.bounds.height > 3
        }
        if keep {
            addAnnotation(temp)
        }
    }

    // MARK: - Text Editing

    private func beginTextEditing(at point: CGPoint, existing: TextAnnotation? = nil) {
        let fontSize = existing?.fontSize ?? 16
        let fieldHeight = max(24, fontSize * 1.4)
        let origin = existing?.bounds.origin ?? CGPoint(x: point.x, y: point.y - fieldHeight)
        let width = max(200, (existing?.bounds.width ?? 0) + 40)
        let field = NSTextField(frame: NSRect(x: origin.x, y: origin.y, width: width, height: fieldHeight))
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        field.textColor = existing?.color ?? currentColor
        field.stringValue = existing?.text ?? ""
        field.focusRingType = .none
        field.target = self
        field.action = #selector(textFieldAction)
        // A hairline accent frame marks the edit area without covering the image.
        field.wantsLayer = true
        field.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
        field.layer?.borderWidth = 1
        field.layer?.cornerRadius = 4
        addSubview(field)
        field.becomeFirstResponder()
        // The field editor would otherwise paint its own white background.
        if let editor = field.currentEditor() as? NSTextView {
            editor.drawsBackground = false
            editor.insertionPointColor = existing?.color ?? currentColor
        }
        textField = field

        if let existing {
            editingTextAnnotation = existing
            // Lift the annotation out WITHOUT touching undo/redo history:
            // the commit records the whole re-edit as one step, and a
            // cancelled edit must leave both stacks exactly as they were.
            annotations.removeAll { $0.id == existing.id }
            onAnnotationsChanged?()
            needsDisplay = true
        }
    }

    @objc private func textFieldAction(_ sender: NSTextField) {
        commitTextEditing()
    }

    func commitTextEditing() {
        guard let field = textField else { return }
        let text = field.stringValue
        let editing = editingTextAnnotation
        if !text.isEmpty {
            let annotation = TextAnnotation(
                origin: CGPoint(x: field.frame.origin.x, y: field.frame.origin.y),
                text: text,
                color: editing?.color ?? currentColor,
                fontSize: editing?.fontSize ?? 16
            )
            if let editing {
                // Re-edit is ONE undo step: revert swaps the new text back
                // out for the original, instead of remove+add (which took
                // two undos and exposed an empty intermediate state).
                annotations.append(annotation)
                recordUndo(.edit(
                    revert: { [weak self] in
                        self?.annotations.removeAll { $0.id == annotation.id }
                        self?.annotations.append(editing)
                    },
                    reapply: { [weak self] in
                        self?.annotations.removeAll { $0.id == editing.id }
                        self?.annotations.append(annotation)
                    }
                ))
                onAnnotationsChanged?()
            } else {
                addAnnotation(annotation)
            }
        } else if let editing {
            // Text cleared: the edit IS the removal (the annotation was
            // already lifted out by beginTextEditing).
            recordUndo(.remove(editing))
            onAnnotationsChanged?()
        }
        editingTextAnnotation = nil
        field.removeFromSuperview()
        textField = nil
        needsDisplay = true
    }

    func cancelTextEditing() {
        // If we were re-editing an existing annotation, restore it untouched.
        // beginTextEditing left history alone, so there's nothing to unwind.
        if let editing = editingTextAnnotation {
            annotations.append(editing)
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
        recordUndo(.add(annotation))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Replaces the annotation set with restored ones (from a saved document),
    /// as the editor's clean baseline: no undo entry, and the number counter is
    /// advanced past the highest restored badge so new badges keep counting up.
    func loadAnnotations(_ restored: [Annotation]) {
        annotations = restored
        undoActions.removeAll()
        redoActions.removeAll()
        let highestBadge = restored.compactMap { ($0 as? NumberAnnotation)?.number }.max() ?? 0
        numberCounter = highestBadge + 1
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Adds several annotations as ONE undoable step (face blur batch).
    func addAnnotations(_ batch: [Annotation]) {
        guard !batch.isEmpty else { return }
        annotations.append(contentsOf: batch)
        let ids = Set(batch.map(\.id))
        recordUndo(.edit(
            revert: { [weak self] in self?.annotations.removeAll { ids.contains($0.id) } },
            reapply: { [weak self] in self?.annotations.append(contentsOf: batch) }
        ))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Removes annotations by id as ONE undoable step. Returns the removed.
    /// Deleting a numbered badge renumbers the survivors so the sequence stays
    /// 1..N; undo/redo restore the exact numbers on either side.
    @discardableResult
    func removeAnnotations(ids: Set<UUID>) -> [Annotation] {
        let removed = annotations.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return [] }
        let renumber = removed.contains { $0 is NumberAnnotation }
        let (numbersBefore, counterBefore) = badgeNumberSnapshot()
        annotations.removeAll { ids.contains($0.id) }
        if renumber { renumberBadges() }
        let (numbersAfter, counterAfter) = badgeNumberSnapshot()
        recordUndo(.edit(
            revert: { [weak self] in
                self?.annotations.append(contentsOf: removed)
                if renumber { self?.applyBadgeNumbers(numbersBefore, counter: counterBefore) }
            },
            reapply: { [weak self] in
                self?.annotations.removeAll { ids.contains($0.id) }
                if renumber { self?.applyBadgeNumbers(numbersAfter, counter: counterAfter) }
            }
        ))
        onAnnotationsChanged?()
        needsDisplay = true
        return removed
    }

    func removeAnnotation(_ annotation: Annotation) {
        if annotation is NumberAnnotation {
            removeAnnotations(ids: [annotation.id])
            return
        }
        annotations.removeAll { $0.id == annotation.id }
        recordUndo(.remove(annotation))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Reassigns number badges 1..N in their current draw order, and points the
    /// counter at the next free value so new badges keep counting up.
    private func renumberBadges() {
        var next = 1
        for case let badge as NumberAnnotation in annotations {
            badge.number = next
            next += 1
        }
        numberCounter = next
    }

    /// Captures every badge's value (keyed by id) plus the counter, so a delete
    /// can be undone/redone without the numbers drifting.
    private func badgeNumberSnapshot() -> ([UUID: Int], Int) {
        var map: [UUID: Int] = [:]
        for case let badge as NumberAnnotation in annotations {
            map[badge.id] = badge.number
        }
        return (map, numberCounter)
    }

    private func applyBadgeNumbers(_ snapshot: [UUID: Int], counter: Int) {
        for case let badge as NumberAnnotation in annotations {
            if let value = snapshot[badge.id] { badge.number = value }
        }
        numberCounter = counter
    }

    func deselectAll() {
        guard hasSelection else { return }
        for a in annotations { a.isSelected = false }
        onSelectionChanged?()
    }

    func selectAll() {
        guard !annotations.isEmpty else { return }
        for a in annotations { a.isSelected = true }
        needsDisplay = true
        onSelectionChanged?()
    }

    /// Moves the selection by a keyboard step, as a single undoable edit.
    /// The step shrinks as needed so nothing leaves the canvas.
    func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        let selected = selectedAnnotations
        guard !selected.isEmpty else { return }
        var delta = CGSize(width: dx, height: dy)
        for annotation in selected {
            delta = clampedMoveDelta(delta, for: annotation)
        }
        let restores = selected.map { $0.captureGeometry() }
        for annotation in selected {
            annotation.move(by: delta)
        }
        let reapplies = selected.map { $0.captureGeometry() }
        recordUndo(.edit(
            revert: { for restore in restores { restore() } },
            reapply: { for reapply in reapplies { reapply() } }
        ))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    var selectedAnnotations: [Annotation] {
        annotations.filter(\.isSelected)
    }

    // MARK: - Styling the selection

    private var lastStyleEdit: (key: String, time: Date)?

    /// Changes one style of `targets` as an undoable step. Dragging through
    /// the color wheel sends dozens of values; those collapse into one step.
    private func restyle<Value: Equatable>(
        _ name: String, _ targets: [Annotation], to value: Value,
        get: (Annotation) -> Value, set: @escaping (Annotation, Value) -> Void
    ) {
        let before = targets.map { ($0, get($0)) }
        guard before.contains(where: { $0.1 != value }) else { return }
        let reapply = { for target in targets { set(target, value) } }
        reapply()

        let key = name + targets.map(\.id.uuidString).joined()
        if let last = lastStyleEdit, last.key == key, Date().timeIntervalSince(last.time) < 1,
           case .edit(let revert, _)? = undoActions.last {
            undoActions[undoActions.count - 1] = .edit(revert: revert, reapply: reapply)
        } else {
            recordUndo(.edit(revert: { for (target, old) in before { set(target, old) } }, reapply: reapply))
        }
        lastStyleEdit = (key, Date())
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func applyColorToSelection(_ color: NSColor) {
        restyle("color", selectedAnnotations.filter { !($0 is BlurAnnotation) }, to: color,
                get: { $0.color }, set: { $0.color = $1 })
    }

    /// `.clear` makes the selected covers a blur, any other color solid.
    func applyCoverToSelection(_ color: NSColor) {
        restyle("cover", selectedAnnotations.filter { $0 is BlurAnnotation }, to: color,
                get: { $0.color }, set: { $0.color = $1 })
    }

    func applyStrokeWidthToSelection(_ width: CGFloat) {
        restyle("stroke", selectedAnnotations.filter { $0.strokeWidth > 0 && !($0 is HighlightAnnotation) }, to: width,
                get: { $0.strokeWidth }, set: { $0.strokeWidth = $1 })
    }

    func applyArrowHeadLengthToSelection(_ length: CGFloat) {
        restyle("head", selectedAnnotations.filter { $0 is ArrowAnnotation }, to: length,
                get: { ($0 as? ArrowAnnotation)?.headLength ?? length },
                set: { ($0 as? ArrowAnnotation)?.headLength = $1 })
    }

    /// Duplicates the selection with a small offset; clones become the new
    /// selection. Numbered badges get the next number.
    func duplicateSelected() {
        let selected = selectedAnnotations
        guard !selected.isEmpty else { return }
        deselectAll()
        var clones: [Annotation] = []
        for annotation in selected {
            let clone = annotation.duplicated()
            if let number = clone as? NumberAnnotation {
                number.number = numberCounter
                numberCounter += 1
            }
            clone.move(by: clampedMoveDelta(CGSize(width: 16, height: -16), for: clone))
            clone.isSelected = true
            clones.append(clone)
        }
        // One undoable step for the whole batch, not one per clone.
        annotations.append(contentsOf: clones)
        let ids = Set(clones.map(\.id))
        recordUndo(.edit(
            revert: { [weak self] in self?.annotations.removeAll { ids.contains($0.id) } },
            reapply: { [weak self] in self?.annotations.append(contentsOf: clones) }
        ))
        onAnnotationsChanged?()
        onSelectionChanged?()
        needsDisplay = true
    }

    func deleteSelected() {
        // One undoable step for the whole selection.
        removeAnnotations(ids: Set(annotations.filter(\.isSelected).map(\.id)))
    }

    func performUndo() {
        guard let action = undoActions.popLast() else { return }
        lastStyleEdit = nil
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
            moveFrame(by: CGPoint(x: -origin.x, y: -origin.y))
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
        lastStyleEdit = nil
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
            moveFrame(by: origin)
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

    /// Option+scroll adjusts stroke width in place (+1 / -1 per tick).
    var onAdjustStrokeWidth: ((Double) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option), abs(event.scrollingDeltaY) > 0.5 {
            onAdjustStrokeWidth?(event.scrollingDeltaY > 0 ? 1 : -1)
            return
        }
        super.scrollWheel(with: event)
    }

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

    /// The finished picture at the full pixel resolution of the source capture
    /// (annotations are in point coordinates, so the context is scaled up to
    /// preserve retina detail). It is larger than the capture when marks hang
    /// over its edges, or with a background.
    func renderFinalImage() -> NSImage {
        commitTextEditing()
        deselectAll()

        let content = expandedContentRect()
        let frame = background == .none ? content : content.insetBy(dx: -framePadding, dy: -framePadding)

        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let scaleX = CGFloat(cgImage.width) / max(image.size.width, 1)
        let scaleY = CGFloat(cgImage.height) / max(image.size.height, 1)

        guard let ctx = CGContext(
            data: nil,
            width: Int((frame.width * scaleX).rounded()),
            height: Int((frame.height * scaleY).rounded()),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        ctx.scaleBy(x: scaleX, y: scaleY)
        ctx.translateBy(x: -frame.minX, y: -frame.minY)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        paint(content, in: ctx)
        NSGraphicsContext.restoreGraphicsState()

        guard let output = ctx.makeImage() else { return image }
        return NSImage(cgImage: output, size: frame.size)
    }
}

enum UndoAction {
    case add(Annotation)
    case remove(Annotation)
    case crop(previous: NSImage, current: NSImage, origin: CGPoint)
    case edit(revert: () -> Void, reapply: () -> Void)
}
