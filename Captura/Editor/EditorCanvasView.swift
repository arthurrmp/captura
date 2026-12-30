import AppKit
import AVFoundation

enum EditorMode {
    case tool(AnnotationTool)
    case select
    case crop
    /// Takes away what is drawn, with a pen.
    case erase
}

final class EditorCanvasView: NSView {
    var image: NSImage
    var annotations: [Annotation] = []
    var currentColor: NSColor = .systemRed
    var currentStrokeWidth: CGFloat = 2
    var currentArrowHeadLength: CGFloat = 18
    /// `.clear` blurs, any other color is a solid cover.
    var currentCoverColor: NSColor = .clear
    var currentPointer = PointerAnnotation.Shape.arrow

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
    /// The dot under a mark was dragged: that is a choice for the next ones.
    var onStrokeWidthChosen: ((Annotation) -> Void)?
    /// Fired when the user selects recognized text (already joined with newlines).
    var onTextSelected: ((String) -> Void)?

    // OCR text-selection mode
    struct TextBlock {
        let rect: CGRect   // view coordinates
        let read: RecognizedTextBlock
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
        var label = ""
    }
    private(set) var pickTargets: [PickTarget]?
    private var pickAllowsMultiple = false
    private var pickedIndices: Set<Int> = []
    private var hoveredPickIndex: Int?
    private var onPickCommit: (([Int]) -> Void)?

    var isPickingActive: Bool { pickTargets != nil }
    var hasPicks: Bool { !pickedIndices.isEmpty }
    func isPicked(_ index: Int) -> Bool { pickedIndices.contains(index) }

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

    /// Chosen, or not wanted any more.
    var onPickingEnded: (() -> Void)?

    func exitPicking() {
        if isPickingActive { onPickingEnded?() }
        pickTargets = nil
        pickedIndices = []
        hoveredPickIndex = nil
        onPickCommit = nil
        needsDisplay = true
        refreshCursor()
    }

    /// A click on one of them.
    func pick(_ index: Int) {
        guard isPickingActive else { return }
        guard pickAllowsMultiple else {
            let commit = onPickCommit
            exitPicking()
            commit?([index])
            return
        }
        if pickedIndices.remove(index) == nil { pickedIndices.insert(index) }
        needsDisplay = true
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
    /// The box before somebody took hold of it.
    private var cropRectBefore: CGRect?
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
        case cancel, apply, whole
    }
    private var hoveredCropButton: CropBarButton?
    /// Fired by the Crop chip; the window controller applies the crop (it
    /// owns the toast and follow-up side effects).
    var onCropCommit: (() -> Void)?

    var mode: EditorMode = .tool(.arrow) {
        didSet {
            commitTextEditing()
            endStroke()
            switch mode {
            case .tool, .erase: deselectAll()
            case .select, .crop: break
            }
            if case .crop = mode { openCrop() } else {
                cropRect = nil
                dropCrop()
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
            switch entry {
            case .crop, .join: cropIndices.append(index)
            default: break
            }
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
    /// A number or a pointer that is there since the button went down.
    private var placed: Annotation?
    /// Of the pointer whose corner is pulled.
    private var sizeBefore: CGFloat = 1
    /// The mark under a press that is not yet a click or a drag.
    private var pressedMark: Annotation?
    /// Where the pen went. With Shift the line is straight from `straightFrom` on.
    private var penPoints: [CGPoint] = []
    /// How hard the pen pressed at each of them.
    private var penForces: [CGFloat] = []
    private var straightFrom: Int?
    /// See `PencilInput`.
    private(set) var pen = Pen()
    /// The button of the mouse is down, or a finger.
    private var isPressed = false
    /// A pen touched, or came near.
    var onPen: (() -> Void)?
    /// Two taps on the side of an Apple Pencil.
    var onPenTap: (() -> Void)?
    /// The marks that go when the eraser is lifted.
    private var rubbed = Set<UUID>()
    /// Where the eraser touched, where it was last, and if it never left that place.
    private var rub: (start: CGPoint, last: CGPoint, isTap: Bool)?
    /// Comes when the pen rests, and what it made of the line then.
    private var rest: (at: CGPoint, timer: Timer)?
    private var shape: (drawn: DrawnShape, at: CGPoint, isPulled: Bool)?
    private var pendingGeometryRestore: (() -> Void)?
    private var didDragSelection = false

    // Text editing
    private var typingView: TypingView?
    /// What is being typed, drawn like it will be, and where its top is.
    private var typedText: TextAnnotation?
    private var typedTop: CGFloat = 0
    private var editingTextAnnotation: TextAnnotation?
    /// True during the mouse-down that took focus away from `typingView`, because
    /// AppKit calls `resignFirstResponder` before `mouseDown`.
    private var justEndedTyping = false

    /// See `CanvasAccessibility`.
    var markElements: [UUID: PaintedElement] = [:]

    // Blur
    /// The blurs, small as they are made, by the id of their cover.
    private var blurs: [UUID: (bounds: CGRect, block: CGFloat, image: CGImage)] = [:]

    // Background
    private var windowPictureCache: CGImage?
    private var shadowCache: (card: CGRect, image: CGImage)?

    /// Where the current image sits inside the original capture (points):
    /// moves with every crop, so the crop can be saved with the annotations.
    private(set) var frameOrigin = CGPoint.zero
    /// The whole capture, as it is on the disk: without crops, but with a
    /// picture that was joined to it.
    private(set) var capture: NSImage
    private var fullSize: CGSize { capture.size }

    /// Marks that a crop cut off, with where they were in the full capture,
    /// for the frame it left. They must not make the picture grow back; one
    /// that is moved afterwards counts again.
    private var cutMarks: [(frame: CGRect, places: [UUID: CGRect])] = []

    // MARK: - Over a video

    /// The film plays in here, under the marks. Then only the marks are painted:
    /// what changes the film itself (covers and highlights) is painted into it by
    /// whoever plays it.
    private(set) var film: FilmView?
    var isOverFilm: Bool { film != nil }
    /// How much of a mark is there at the moment shown, from 0 to 1.
    var presence: ((Annotation) -> CGFloat)? { didSet { needsDisplay = true } }
    /// The film plays: no handles, and a press stops it first.
    var isPlaying = false { didSet { if isPlaying != oldValue { needsDisplay = true } } }
    var onPress: (() -> Void)?
    /// A mark changes under the pointer, also one that is not finished.
    var onDrag: (() -> Void)?
    /// The nearest frame that the video can have, and its size in pixels.
    var fitCrop: ((CGRect) -> CGRect)?
    var cropSize: ((CGRect) -> CGSize)?
    /// Marks whose time is shown on the line. Only they have handles.
    var focus: [Annotation] = [] { didSet { needsDisplay = true } }
    /// The crop from before, while somebody chooses another one.
    private var cropBefore: CGRect?

    /// For drawing on a film of this size, in points.
    convenience init(film size: CGSize, player: AVPlayer) {
        self.init(image: NSImage(size: size))
        let film = FilmView(player: player)
        addSubview(film, positioned: .above, relativeTo: below)
        self.film = film
        placeLayers()
    }

    /// The film between what is below the marks and the marks.
    private func placeLayers() {
        for view in [below, above] {
            view.frame = bounds
            view.setBoundsOrigin(bounds.origin)
        }
        film?.frame = imageRect
        film?.show(CGRect(origin: CGPoint(x: -frameOrigin.x, y: -frameOrigin.y), size: capture.size))
    }

    private func share(of mark: Annotation) -> CGFloat { (presence?(mark) ?? 1) * (rubbed.contains(mark.id) ? 0.25 : 1) }

    /// A point of the screen for what people take hold of, over a film.
    private var controlUnit: CGFloat { isOverFilm ? screenPoint : 1 }
    private func askHandles() {
        ResizeHandle.unit = screenPoint
        // The tip of a pen covers what it is about to take hold of.
        ResizeHandle.reach = pen.isNear ? 1.6 : 1
        ResizeHandle.room = isOverFilm ? imageRect : .infinite
    }

    private func hasHandles(_ mark: Annotation) -> Bool { mark.isSelected || focus.contains { $0 === mark } || !isOverFilm && !madeWithWords.contains(mark.id) }

    /// Many at once, and close to the text: with their handles nobody could read
    /// it. They get them with a click.
    var madeWithWords = Set<UUID>()

    /// What nobody sees now must not take a new color, or be doubled.
    func deselectHidden() {
        guard isOverFilm, annotations.contains(where: { $0.isSelected && !isThere($0) }) else { return }
        for mark in annotations where !isThere(mark) { mark.isSelected = false }
        onSelectionChanged?()
    }

    /// Escape with the button still down. False when nothing was drawn or moved.
    func cancelDrag() -> Bool {
        if rub != nil {
            stopRubbing()
            return true
        }
        guard dragStart != nil || cropDrag != nil else { return false }
        if let placed {
            annotations.removeAll { $0 === placed }
            undoActions.removeLast()
            onAnnotationsChanged?()
        }
        pendingGeometryRestore?()
        if cropDrag != nil { cropRect = cropRectBefore }
        (tempAnnotation, placed, pressedMark, activeAnnotation, activeHandle) = (nil, nil, nil, nil, nil)
        (pendingGeometryRestore, dragStart, cropDrag, cropDragBaseRect) = (nil, nil, nil, nil)
        didDragSelection = false
        endStroke()
        needsDisplay = true
        onDrag?()
        return true
    }

    /// What is painted into the film and not here, with what is just drawn.
    var marksInFilm: [Annotation] {
        let new = unfinished.flatMap { mark in annotations.contains { $0 === mark } ? nil : mark }
        return (annotations + [new].compactMap { $0 }).filter(\.staysInPicture)
    }

    /// The part that stays, in points of the film. Nil: all of it.
    var filmCrop: CGRect? {
        let frame = cropBefore ?? frameInCapture
        return Self.isSame(frame, CGRect(origin: .zero, size: capture.size)) ? nil : frame
    }

    /// The marks that are there now, each as much as it is.
    private var inkOverFilm: [Ink] {
        (inDrawingOrder + [unfinished].compactMap { $0 }).compactMap { mark in
            // What stays in the picture is in the film.
            let share = mark === unfinished ? 1 : share(of: mark)
            guard !mark.staysInPicture, share > 0 else { return nil }
            return Ink(area: imageRect) { [self] rect in
                // A crop changes how much of a mark is left, not the mark.
                mark.look(in: rect).map { .painted(Self.number($0, share, imageRect.intersection(rect))) } ?? .nothing
            } draw: { [self] ctx in
                ctx.clip(to: imageRect)
                if share < 1 {
                    ctx.setAlpha(share)
                    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                mark.draw(in: ctx, imageSize: image.size)
                if share < 1 { ctx.endTransparencyLayer() }
            }
        } + edgeInk
    }

    /// Over the film and not on it: the person who records, and shortcuts.
    var over: FilmOverlay?

    /// What the finished video shows at this moment, from 0 to 1 over the film as
    /// it is cropped, from the top left. It takes the place of all of it, and
    /// everything on the canvas goes along.
    var close = ZoomCamera.whole { didSet { if close != oldValue { (enclosingScrollView as? FittingScrollView)?.goClose() } } }

    /// Shows this part of the film. The marks keep their place on it.
    private func showPart(_ part: CGRect) {
        let shift = CGPoint(x: part.minX - frameOrigin.x, y: part.minY - frameOrigin.y)
        for mark in annotations { mark.move(by: CGSize(width: -shift.x, height: -shift.y)) }
        moveFrame(by: shift)
        replaceImage(with: NSImage(size: part.size))
    }

    /// Opens with a crop and marks from before, both in points of the whole film.
    func load(_ marks: [Annotation], crop: CGRect?) {
        loadAnnotations(marks)
        if let crop { showPart(crop) }
    }

    /// The whole film again, with the present crop as a box that can be pulled.
    private func openCrop() {
        guard isOverFilm, cropBefore == nil else { return }
        // Marks move while the whole film is shown, so nobody may change them.
        deselectAll()
        let before = frameInCapture, crop = filmCrop
        cropBefore = before
        if crop != nil { showPart(CGRect(origin: .zero, size: capture.size)) }
        cropRect = crop
    }

    /// Back to the crop from before.
    private func dropCrop() {
        (cropDrag, cropDragBaseRect) = (nil, nil)
        guard let before = cropBefore else { return }
        cropBefore = nil
        if !Self.isSame(before, frameInCapture) { showPart(before) }
    }

    private func cropFilm(to rect: CGRect) -> Bool {
        let whole = CGRect(origin: .zero, size: capture.size), before = cropBefore ?? frameInCapture
        var part = rect.offsetBy(dx: frameOrigin.x, dy: frameOrigin.y).intersection(whole)
        guard part.width >= 4, part.height >= 4 else { return false }
        part = fitCrop?(part) ?? part
        cropBefore = nil
        cropRect = nil
        showPart(part)
        guard !Self.isSame(part, before) else { return false }
        recordUndo(.edit(revert: { [weak self] in self?.showPart(before) }, reapply: { [weak self] in self?.showPart(part) }))
        onAnnotationsChanged?()
        return true
    }

    /// Something about the film that is not on the canvas, as one step to undo.
    func recordChange(revert: @escaping () -> Void, reapply: @escaping () -> Void) {
        recordUndo(.edit(revert: revert, reapply: reapply))
        onAnnotationsChanged?()
    }

    /// Another time for some marks, as one step to undo. `old` is how it was
    /// before the hand began to pull.
    func recordTimes(_ marks: [Annotation], from old: [ClosedRange<Double>?]) {
        let new = marks.map(\.time)
        guard new != old else { return }
        func set(_ times: [ClosedRange<Double>?]) { for (mark, time) in zip(marks, times) { mark.time = time } }
        recordUndo(.edit(revert: { set(old) }, reapply: { set(new) }))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Working margin around the image: annotations may overhang the capture
    /// (the export grows to include them) but can never escape the canvas.
    static let contentMargin: CGFloat = 200

    init(image: NSImage) {
        self.image = image
        self.capture = image
        pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let margin = Self.contentMargin
        super.init(frame: NSRect(
            x: 0, y: 0,
            width: image.size.width + margin * 2,
            height: image.size.height + margin * 2
        ))
        // Shift coordinates so (0,0) stays the image's bottom-left corner -
        // all annotation math remains in image space.
        setBoundsOrigin(NSPoint(x: -margin, y: -margin))
        for (view, layers) in [(below, [ground, paper.layer]), (above, [ink.layer])] {
            layers.forEach { view.layer?.addSublayer($0) }
            addSubview(view)
        }
        placeLayers()
    }

    /// The image's rect in canvas coordinates.
    var imageRect: CGRect {
        CGRect(origin: .zero, size: image.size)
    }

    /// One point of the screen, at the present zoom.
    var screenPoint: CGFloat { 1 / max(heldZoom ?? enclosingScrollView?.magnification ?? 1, 0.01) }

    /// Large pictures are seen from further away, so new marks are larger
    /// there. Not wider than fits a long, narrow page.
    var markScale: CGFloat {
        let sides = [image.size.width, image.size.height]
        return max(1, min(sides.max()! / 2000, sides.min()! / 400))
    }
    private static let thickest: CGFloat = 12
    var strokeWidths: ClosedRange<CGFloat> { 1...Self.thickest * markScale }

    /// The rect the viewport should try to keep visible: the image, plus the
    /// live background padding when a background is active. Kept off the
    /// annotation-driven `expandedContentRect` so the zoom is stable while
    /// drawing.
    var previewFitRect: CGRect {
        guard background != .none else { return imageRect }
        return pictureRect.insetBy(dx: -framePadding, dy: -framePadding)
    }

    /// The pixels of `image`. Nil over a film.
    private var pixels: CGImage?
    private lazy var pixelSpace = pixels.map(Self.space) ?? ImageEncoder.sRGB

    /// The picture made half as large, `half` times, while no more of it is shown.
    private var smaller: (image: CGImage, half: Int, edition: Int)?

    /// The colors of a picture, if 8 bits can hold them.
    private static func space(of image: CGImage) -> CGColorSpace {
        guard let own = image.colorSpace, own.model == .rgb, CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: own, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) != nil else { return ImageEncoder.sRGB }
        return own
    }
    /// Pixels per point.
    var pixelScale: CGFloat { pixels.map { CGFloat($0.width) / max(image.size.width, 1) } ?? 1 }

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
        guard let pixels, let window = pixels.cropping(to: CGRect(
            x: rect.minX * scale, y: CGFloat(pixels.height) - rect.maxY * scale, width: rect.width * scale, height: rect.height * scale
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
    private(set) lazy var imageHasTransparency: Bool = pixels.map { PictureStrips($0).hasTransparency } ?? false

    static func hasTransparency(_ image: NSImage) -> Bool {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { PictureStrips($0).hasTransparency } ?? false
    }

    /// Fill for canvas area exposed by overhanging annotations, the
    /// dominant color of the image's border, so the growth looks like the
    /// screenshot simply continues (a white page grows white).
    private(set) lazy var edgeFillColor: NSColor = pixels.map(Self.dominantEdgeColor) ?? .white

    /// The rect the export will cover: the picture plus the ink of marks that
    /// hang over its edge.
    func expandedContentRect(includeTemp: Bool = false) -> CGRect {
        guard !isOverFilm else { return imageRect }
        let picture = pictureRect, scale = pixelScale
        var rect = picture
        for mark in annotations + (includeTemp ? [unfinished].compactMap { $0 } : [])
        where !mark.endsAtEdge && !isCut(mark) {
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

    /// A mark that nobody sees cannot be found with the pointer, nor deleted.
    func isThere(_ mark: Annotation) -> Bool {
        !isOverFilm || !isPlaying && share(of: mark) > 0 && mark.inkBounds.intersects(imageRect)
    }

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
    /// The lights are first: with the pointer everything in them comes before them.
    private var inDrawingOrder: [Annotation] {
        annotations.filter { $0 is SpotlightAnnotation && !hasNothingLeft($0) } + annotations.filter { $0 is TranslationPatchAnnotation } + Self.covers(in: annotations)
            + annotations.filter { !$0.isInPaper && !hasNothingLeft($0) }
    }

    /// A crop took away the place that is in the light, or the one that is made larger: a
    /// light outside would only darken all of the picture.
    private func hasNothingLeft(_ mark: Annotation) -> Bool {
        (mark as? SpotlightAnnotation)?.bounds.isGone(in: imageRect) ?? (mark as? MagnifierAnnotation)?.detail.isGone(in: imageRect) ?? false
    }

    /// The strongest last, whatever was drawn last: a blur is made from the
    /// original, so on top of a stronger cover it would bring back what that
    /// one hides.
    static func covers(in marks: [Annotation]) -> [BlurAnnotation] {
        let covers = marks.compactMap { $0 as? BlurAnnotation }
        return covers.filter { !$0.isSolid }.sorted { $0.blockSize < $1.blockSize } + covers.filter(\.isSolid)
    }

    /// What the pointer can find: not the marks that a crop left outside.
    var reachable: [Annotation] {
        guard !isOverFilm else { return inDrawingOrder.filter(isThere) }
        guard !cutMarks.isEmpty else { return inDrawingOrder }
        let cut = cutMarks(in: frameInCapture)
        return inDrawingOrder.filter { !cut.contains($0.id) || ink(of: $0).intersects(imageRect) }
    }

    /// Dominant border color: histogram of a quantized 1-ring of edge pixels
    /// from a downscaled copy; the mode wins, and in it the most common color:
    /// an average beside a white page would not be quite white.
    static func dominantEdgeColor(of cgImage: CGImage) -> NSColor {
        let side = 64
        var buffer = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(
            data: &buffer, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .white }
        ctx.interpolationQuality = .low
        ctx.draw(ImageEncoder.tiny(cgImage, width: side, height: side, quality: .low), in: CGRect(x: 0, y: 0, width: side, height: side))

        var histogram: [UInt32: [UInt32: Int]] = [:]
        func sample(_ x: Int, _ y: Int) {
            let i = (y * side + x) * 4
            let r = UInt32(buffer[i]), g = UInt32(buffer[i + 1]), b = UInt32(buffer[i + 2]), a = buffer[i + 3]
            guard a > 200 else { return }
            // 4 bits per channel buckets similar colors together.
            histogram[(r >> 4) << 8 | (g >> 4) << 4 | (b >> 4), default: [:]][r << 16 | g << 8 | b, default: 0] += 1
        }
        for x in 0..<side {
            sample(x, 0); sample(x, side - 1)
        }
        for y in 1..<(side - 1) {
            sample(0, y); sample(side - 1, y)
        }

        let best = histogram.values.max { $0.values.reduce(0, +) < $1.values.reduce(0, +) }
        // The same picture always gives the same color.
        guard let color = best?.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key else { return .white }
        return Design.hex(Int(color))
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
        askHandles()
        if isPickingActive { return .pointingHand }
        if isTextSelectionActive { return .iBeam }

        if let typingView, typingView.frame.insetBy(dx: -6, dy: -4).contains(point) {
            return .iBeam
        }

        if case .crop = mode {
            if let buttons = cropButtonRects(),
               buttons.cancel.contains(point) || buttons.apply.contains(point) || wholeButtonRect()?.contains(point) == true {
                return .pointingHand
            }
            if let rect = cropRect {
                if let handle = cropHandle(at: point, rect: rect) { return cropCursor(for: handle) }
                if rect.contains(point) { return .openHand }
            }
            return .crosshair
        }
        if isErasing { return .eraser }
        if pen.isNear, pen.isWriting(at: ProcessInfo.processInfo.systemUptime), case .tool(.pen) = mode { return inkCursor }

        // Handles show how they resize, and a hand is for what a drag moves.
        // Everywhere else a drag draws.
        for annotation in reachable.reversed() where canGrabHandle(of: annotation) {
            if let handle = annotation.handleAtPoint(point) {
                return handle.cursor
            }
        }
        if reachable.contains(where: { ($0.isSelected || !drawsByDragging) && $0.hitTest(point) }) {
            return .openHand
        }

        switch mode {
        case .select:
            return .arrow
        case .tool(.text):
            return .iBeam
        case .tool(.pen) where pen.isNear:
            return inkCursor
        case .tool, .crop, .erase:
            return .crosshair
        }
    }

    /// The line that comes next. Kept, because it is asked for with every step.
    private var inkCursor: NSCursor {
        let width = currentStrokeWidth / screenPoint
        if let kept = keptInk, kept.color == currentColor, kept.width == width { return kept.cursor }
        let cursor = NSCursor.ink(currentColor, width: width)
        keptInk = (currentColor, width, cursor)
        return cursor
    }
    private var keptInk: (color: NSColor, width: CGFloat, cursor: NSCursor)?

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
    /// For the pictures of the README: only the marks.
    var hidesHandles: Bool { Gallery.isForReadme }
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
        // Nothing presses while it only moves, also if its end was never told.
        liftPen(at: event.timestamp, wrote: false)
        (pen.strays, isPressed) = (0, false)
        feel(event)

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
                else if wholeButtonRect()?.contains(point) == true { hovered = .whole }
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

    // MARK: - Showing

    /// What is on the canvas, in layers: the background, the picture with its
    /// covers, and the marks with everything that a hand takes hold of. The
    /// picture and the marks are on squares (see `TileSheet`). A film lies
    /// between the two.
    private let ground = CALayer(), paper = TileSheet(), ink = TileSheet()
    private let below = LayerView(), above = LayerView()

    override var wantsUpdateLayer: Bool { true }

    /// `needsDisplay` ends here, and so does every step of scrolling and zooming.
    override func updateLayer() {
        guard let window else { return }
        let density = window.backingScaleFactor, scale = convert(CGSize(width: 1, height: 1), to: nil).width * density
        let area = visibleRect.insetBy(dx: -1, dy: -1).intersection(bounds)
        guard scale > 0, !area.isNull else { return }
        let held = holdScale(scale)
        heldZoom = held / density
        defer { heldZoom = nil }
        ResizeHandle.unit = screenPoint
        prepare()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // On whole pixels of the screen, or letters get soft.
        // Not while a video plays: they would tremble against the film.
        let corner = convert(CGPoint.zero, to: nil), isStill = held == scale && !isPlaying
        let place = isStill ? CGPoint(x: ((corner.x * density).rounded() - corner.x * density) / scale, y: ((corner.y * density).rounded() - corner.y * density) / scale) : .zero
        for layer in [paper.layer, ink.layer] where layer.position != place { layer.position = place }

        let content = expandedContentRect(includeTemp: true)
        if !isOverFilm {
            showGround(content, at: place)
            // Half the size, a quarter and so on: smaller than that would lose
            // thin lines when the graphics chip shrinks it.
            let half = max(0, Int(floor(log2(pixelScale / scale))))
            if smaller?.half != half || smaller?.edition != edition {
                smaller = half == 0 ? nil : pixels.flatMap { PictureStrips($0, space: pixelSpace).halved(half) }.map { ($0, half, edition) }
            }
            paper.show([paperInk(content)], in: area.intersection(content), scale: pixelScale / CGFloat(1 << half), space: pixelSpace, appearance: effectiveAppearance)
        }
        ink.show(inks(content), in: area, scale: held, space: Self.wide, appearance: effectiveAppearance)
    }

    /// As much color as a screen has. Not the profile of this screen: macOS would
    /// read that again for each square.
    private static let wide = CGColorSpace(name: CGColorSpace.displayP3)!

    /// While it zooms, the marks are only shown larger or smaller, and painted
    /// again when that starts to show or when it is over.
    private func holdScale(_ scale: CGFloat) -> CGFloat {
        let now = CACurrentMediaTime()
        if let zoomed, abs(zoomed.scale / scale - 1) < 0.0001 {
            guard now - zoomed.time < 0.1 else { return scale }
        } else {
            let isFirst = zoomed == nil
            zoomed = (scale, isFirst ? 0 : now)
            guard !isFirst else { return scale }
        }
        guard ink.scale > 0, (0.8...1.25).contains(scale / ink.scale) else { return scale }
        settling?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.needsDisplay = true }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
        return ink.scale
    }
    /// The last zoom, and when it came.
    private var zoomed: (scale: CGFloat, time: CFTimeInterval)?
    private var settling: DispatchWorkItem?
    /// What the marks are painted for, while that is not the zoom.
    private var heldZoom: CGFloat?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard window != nil else {
            ground.contents = nil
            (groundLook, smaller) = (nil, nil)
            paper.clear()
            ink.clear()
            return
        }
        // Scrolling and zooming.
        if let clip = enclosingScrollView?.contentView {
            NotificationCenter.default.addObserver(self, selector: #selector(viewMoved), name: NSView.boundsDidChangeNotification, object: clip)
        }
        needsDisplay = true
    }

    @objc private func viewMoved() { needsDisplay = true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    /// Colors of macOS are others in a dark window.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paper.clear()
        ink.clear()
        needsDisplay = true
    }

    private static func number<each Part: Hashable>(_ parts: repeat each Part) -> Int {
        var hasher = Hasher()
        repeat hasher.combine(each parts)
        return hasher.finalize()
    }

    /// The background has no detail, so a small picture of it is enough.
    private func showGround(_ content: CGRect, at place: CGPoint) {
        guard background != .none else {
            (ground.contents, groundLook) = (nil, nil)
            return
        }
        let frame = content.insetBy(dx: -framePadding, dy: -framePadding), look = Self.number(background.id, content, frame, pictureLook)
        ground.frame = frame.offsetBy(dx: place.x, dy: place.y)
        guard look != groundLook else { return }
        groundLook = look
        let scale = min(0.5, 800 / max(frame.width, frame.height)), width = max(1, Int((frame.width * scale).rounded(.up))), height = max(1, Int((frame.height * scale).rounded(.up)))
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.scaleBy(x: CGFloat(width) / frame.width, y: CGFloat(height) / frame.height)
        ctx.translateBy(x: -frame.minX, y: -frame.minY)
        paintBackground(content, in: ctx)
        ground.contents = ctx.makeImage()
    }
    private var groundLook: Int?

    /// Another number for every other picture.
    private var pictureLook: Int { Self.number(edition, background == .none, shadowMargin, frameOrigin) }
    private var edition = 0

    private func paperInk(_ content: CGRect) -> Ink {
        let marks = inDrawingOrder + [unfinished].compactMap { $0 }, inPaper = marks.filter(\.isInPaper)
        let picture = pictureLook, radius: CGFloat = isCard ? 14 : 0, squares = hasSquares ? content.origin : nil
        return Ink(area: content) { rect in
            // Only near its edges it matters how large the whole is.
            .painted(Self.number(picture, content.intersection(rect.insetBy(dx: -radius, dy: -radius)), squares, inPaper.map { $0.look(in: rect) }))
        } draw: { [self] ctx in
            clipToCard(content, in: ctx)
            paintPicture(content, in: ctx, marks: marks, squares: true)
        }
    }

    /// Everything above the picture, the lowest first.
    private func inks(_ content: CGRect) -> [Ink] {
        (isOverFilm ? inkOverFilm : inkOverPicture(content)) + handleInk + overlayInk
    }

    private func inkOverPicture(_ content: CGRect) -> [Ink] {
        let all = inDrawingOrder + [unfinished].compactMap { $0 }, marks = all.filter { !$0.isInPaper }
        var inks: [Ink] = []
        // A highlight mixes with what is under it, so there the picture is
        // painted here as well.
        let highlights = marks.filter { $0 is HighlightAnnotation }.map { $0.bounds.intersection(pictureRect) }.filter { !$0.isEmpty }
        if let first = highlights.first {
            let paper = paperInk(content), background = Self.number(background.id, backgroundPadding, content)
            inks.append(Ink(area: highlights.dropFirst().reduce(first) { $0.union($1) }) { rect in
                let parts = highlights.map { $0.intersection(rect) }
                return parts.allSatisfy(\.isEmpty) ? .nothing : .painted(Self.number(parts, paper.look(rect), background))
            } draw: { [self] ctx in
                // Whole pixels, or their edge would be seen.
                let pixel = 1 / abs(ctx.ctm.a)
                ctx.clip(to: highlights.map { CGRect(x: ($0.minX / pixel).rounded(.down) * pixel, y: ($0.minY / pixel).rounded(.down) * pixel, width: (($0.maxX / pixel).rounded(.up) - ($0.minX / pixel).rounded(.down)) * pixel, height: (($0.maxY / pixel).rounded(.up) - ($0.minY / pixel).rounded(.down)) * pixel) })
                // The way the graphics chip shrinks the picture beside it.
                ctx.interpolationQuality = abs(ctx.ctm.a) >= pixelScale / 2 ? .low : .high
                paintBackground(content, in: ctx)
                paper.draw(ctx)
            })
        }
        for mark in marks {
            let seen = (mark as? MagnifierAnnotation).map(detailLook), isOnDark = (mark as? HighlightAnnotation).map(self.isOnDark)
            inks.append(Ink(area: content) { rect in
                mark.look(in: rect).map { .painted(Self.number($0, content.intersection(rect.insetBy(dx: -14, dy: -14)), self.isCard, seen, isOnDark, self.rubbed.contains(mark.id))) } ?? .nothing
            } draw: { [self] ctx in
                clipToCard(content, in: ctx)
                ctx.clip(to: content)
                let isLeaving = rubbed.contains(mark.id)
                if isLeaving {
                    ctx.setAlpha(share(of: mark))
                    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                paint(mark, in: ctx)
                if isLeaving { ctx.endTransparencyLayer() }
            })
        }
        return inks + edgeInk
    }

    /// The edge of a cover, while it is drawn.
    private var edgeInk: [Ink] {
        guard let cover = unfinished as? BlurAnnotation else { return [] }
        return [Ink(area: cover.bounds.insetBy(dx: -1, dy: -1)) { rect in
            cover.bounds.contains(rect.insetBy(dx: -1, dy: -1)) ? .nothing : .painted(Self.number(cover.bounds))
        } draw: { [self] in cover.draw(in: $0, imageSize: image.size) }]
    }

    /// Arrow/line handles are always visible (dimmed until selected); shape
    /// handles appear on selection. Hidden while cropping.
    private var handleInk: [Ink] {
        #if DEBUG
        if hidesHandles { return [] }
        #endif
        switch mode {
        case .crop, .erase: return []
        case .select, .tool: break
        }
        let unit = screenPoint, dot = ResizeHandle.unit
        // A word that was written has one frame, and not one for each letter.
        let letters = isOverFilm ? focus.filter { $0 is PenAnnotation && !$0.isSelected && isThere($0) } : []
        let word = letters.count > 1 ? CGRect(around: letters.flatMap { [$0.inkBounds.origin, CGPoint(x: $0.inkBounds.maxX, y: $0.inkBounds.maxY)] }).insetBy(dx: -4 * unit, dy: -4 * unit) : nil
        let around = word.map { word in
            Ink(area: word.insetBy(dx: -3 * unit, dy: -3 * unit)) { rect in
                word.edges(3 * unit).contains(where: rect.intersects) ? .painted(Self.number(word, unit)) : .nothing
            } draw: { $0.strokeThinFrame(word, radius: 5, alpha: 0.45, unit: unit) }
        }
        return [around].compactMap { $0 } + reachable.filter { hasHandles($0) && !(word != nil && $0 is PenAnnotation && !$0.isSelected) }.compactMap { mark in
            // What the line below is about. Arrows and lines have handles that say it.
            let frame = isOverFilm && !mark.isSelected && !(mark is ArrowAnnotation || mark is LineAnnotation)
                ? (mark.staysInPicture ? mark.bounds : mark.inkBounds).insetBy(dx: -4 * unit, dy: -4 * unit) : nil
            let spots = mark.handleSpots.map { $0.insetBy(dx: -dot, dy: -dot) } + (frame?.edges(3 * unit) ?? [])
            guard let first = spots.first else { return nil }
            return Ink(area: spots.reduce(first) { $0.union($1) }) { rect in
                let here = spots.filter(rect.intersects)
                return here.isEmpty ? .nothing : .painted(Self.number(here, mark.isSelected, unit))
            } draw: { ctx in
                if let frame { ctx.strokeThinFrame(frame, radius: 5, alpha: 0.45, unit: unit) }
                if !mark.isSelected { ctx.setAlpha(0.55) }
                mark.drawHandles(in: ctx)
            }
        }
    }

    /// Boxes, signs and shades for what somebody is doing now.
    private var overlayInk: [Ink] {
        var inks: [Ink] = []
        if case .crop = mode, let rect = cropRect { inks += cropInk(rect) }
        if isTextSelectionActive { inks += textSelectionInk }
        if activeHandle == .strokeControl, let annotation = activeAnnotation {
            let dot = annotation.strokeControlPoint
            inks.append(Ink(CGRect(x: dot.x, y: dot.y - 20, width: 120, height: 40), Self.number(dot, annotation.strokeWidth)) { [self] _ in drawStrokeWidthLabel(for: annotation) })
        }
        if let typedText {
            // Where the typing goes.
            let unit = screenPoint, frame = typedText.bounds.insetBy(dx: -6 * unit, dy: -4 * unit)
            inks.append(Ink(frame.insetBy(dx: -3 * unit, dy: -3 * unit), Self.number(frame, unit)) { $0.strokeThinFrame(frame, radius: 5, alpha: 0.6, unit: unit) })
        }
        if let landing, let frame = landingFrame(landing) {
            let unit = screenPoint
            inks.append(Ink(frame.insetBy(dx: -8 * unit, dy: -8 * unit), Self.number(frame, unit)) { [self] in drawLanding(frame, unit: unit, in: $0) })
        }
        if isPickingActive { inks += pickInk }
        return inks
    }

    /// All of it at once, for whoever asks for a drawing of the window.
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ResizeHandle.unit = screenPoint
        prepare()
        let content = expandedContentRect(includeTemp: true)
        if !isOverFilm { paint(content, in: ctx, temp: unfinished, squares: true) }
        for ink in (isOverFilm ? inkOverFilm : []) + handleInk + overlayInk {
            ctx.saveGState()
            ink.draw(ctx)
            ctx.restoreGState()
        }
    }

    #if DEBUG
    /// What is on the squares now, and what should be there.
    func testShown() -> (shown: CGImage, right: CGImage, area: CGRect)? {
        window?.displayIfNeeded()
        CATransaction.flush()
        // On whole pixels of the squares.
        let scale = ink.scale, seen = visibleRect.intersection(bounds).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let area = seen.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        func picture(_ draw: (CGContext) -> Void) -> CGImage? {
            guard let ctx = CGContext(
                data: nil, width: Int((area.width * scale).rounded()), height: Int((area.height * scale).rounded()), bitsPerComponent: 8, bytesPerRow: 0,
                space: ink.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            draw(ctx)
            return ctx.makeImage()
        }
        // Mixed in the colors of the screen, as macOS does it.
        guard let paper = paper.testPicture(area, scale: scale), let marks = ink.testPicture(area, scale: scale), let shown = picture({ ctx in
            ctx.interpolationQuality = .high
            if let contents = ground.contents { ctx.draw(contents as! CGImage, in: ground.frame) }
            ctx.interpolationQuality = .none
            ctx.draw(paper, in: area)
            ctx.draw(marks, in: area)
        }), let right = picture({ ctx in
            ctx.interpolationQuality = .high
            let before = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            effectiveAppearance.performAsCurrentDrawingAppearance { draw(bounds) }
            NSGraphicsContext.current = before
        }) else { return nil }
        return (shown, right, area)
    }
    var testTiles: (paper: Int, ink: Int) { (paper.testCount, ink.testCount) }
    var testInkScale: CGFloat { ink.scale }
    #endif

    // MARK: - Painting

    /// Everything a person gets: background, shadow, picture and marks. The
    /// canvas and the exported file both come from these steps, so they are the
    /// same. `squares` stand for what is see-through.
    private func paint(_ content: CGRect, in ctx: CGContext, temp: Annotation? = nil, squares: Bool = false) {
        let marks = inDrawingOrder + [temp].compactMap { $0 }
        ctx.saveGState()
        paintBackground(content, in: ctx)
        clipToCard(content, in: ctx)
        paintPicture(content, in: ctx, marks: marks, squares: squares)
        ctx.clip(to: content)
        for mark in marks where !mark.isInPaper { paint(mark, in: ctx) }
        if let temp = temp as? BlurAnnotation { temp.draw(in: ctx, imageSize: image.size) }
        ctx.restoreGState()
    }

    /// The picture is a card with round corners.
    private var isCard: Bool { background != .none && !imageHasTransparency }
    private var hasSquares: Bool { imageHasTransparency && background == .none }

    private func clipToCard(_ content: CGRect, in ctx: CGContext) {
        guard isCard else { return }
        ctx.addPath(CaptureBackground.cardPath(content))
        ctx.clip()
    }

    private func paintBackground(_ content: CGRect, in ctx: CGContext) {
        guard background != .none else { return }
        // The shadow of the card, or of the shape of a see-through picture.
        let card = isCard ? content : pictureRect
        background.fill(content.insetBy(dx: -framePadding, dy: -framePadding), shadow: shadow(of: card), of: card, in: ctx)
    }

    /// The picture with what hides a part of it: translations and covers. They
    /// are always painted together, so the original is never seen without them.
    private func paintPicture(_ content: CGRect, in ctx: CGContext, marks: [Annotation], squares: Bool = false) {
        let here = ctx.boundingBoxOfClipPath
        guard let pixels, !here.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if squares, hasSquares { drawCheckerboard(in: content, ctx: ctx) }
        if !imageHasTransparency, content != imageRect {
            ctx.setFillColor(edgeFillColor.cgColor)
            ctx.fill(content)
        }
        let covers = Self.covers(in: marks).filter { $0.look(in: here) != nil }
        // A cover replaces what is under it. In its own layer, or it would
        // take away the background as well.
        let lights = marks.compactMap { $0 as? SpotlightAnnotation }, isLayered = imageHasTransparency && !(covers.isEmpty && lights.isEmpty)
        if isLayered { ctx.beginTransparencyLayer(in: content, auxiliaryInfo: nil) }
        if background != .none, let window = windowPicture {
            ctx.draw(window, in: pictureRect)
        } else if let smaller, smaller.edition == edition, abs(abs(ctx.ctm.a) * CGFloat(1 << smaller.half) / pixelScale - 1) < 0.0001 {
            // Its last pixels can stand for a little more than the picture has.
            let step = CGFloat(1 << smaller.half) / pixelScale
            ctx.clip(to: imageRect)
            ctx.draw(smaller.image, in: CGRect(x: 0, y: 0, width: CGFloat(smaller.image.width) * step, height: CGFloat(smaller.image.height) * step))
        } else {
            ctx.draw(pixels, in: imageRect)
        }
        ctx.clip(to: content)
        for case let patch as TranslationPatchAnnotation in marks where patch.look(in: here) != nil { patch.draw(in: ctx, imageSize: image.size) }
        for cover in covers {
            inPicture(ctx) { draw(cover, in: ctx, replacing: isLayered) }
        }
        SpotlightAnnotation.darken(content, except: lights, onlyInk: isLayered, in: ctx)
        if isLayered { ctx.endTransparencyLayer() }
    }

    private func paint(_ mark: Annotation, in ctx: CGContext) {
        guard mark.endsAtEdge else { return mark.draw(in: ctx, imageSize: image.size) }
        inPicture(ctx) {
            if let highlight = mark as? HighlightAnnotation { return highlight.draw(in: ctx, isOnDark: isOnDark(highlight)) }
            guard let glass = mark as? MagnifierAnnotation else { return mark.draw(in: ctx, imageSize: image.size) }
            let seen = details[glass.id]
            glass.draw(in: ctx, seen?.picture, at: seen?.place ?? .zero)
        }
    }

    // MARK: What a highlight lies on

    /// Whether most of the page under it is dark. One answer for all of it: pixel
    /// by pixel, black letters on paper would count as a dark page.
    private func isOnDark(_ mark: HighlightAnnotation) -> Bool {
        let look = Self.number(edition, mark.bounds)
        if let known = shades[mark.id], known.look == look { return known.isDark }
        let isDark = isDark(in: mark.bounds.intersection(pictureRect))
        shades[mark.id] = (look, isDark)
        return isDark
    }
    private var shades: [UUID: (look: Int, isDark: Bool)] = [:]

    /// Some points of it are enough.
    private func isDark(in rect: CGRect) -> Bool {
        let side = 40
        guard let pixels, rect.width > 0, rect.height > 0, let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.interpolationQuality = .none
        ctx.scaleBy(x: CGFloat(side) / rect.width, y: CGFloat(side) / rect.height)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.draw(pixels, in: imageRect)
        guard let data = ctx.data else { return false }
        let points = UnsafeRawBufferPointer(start: data, count: side * side)
        return points.count { Double($0) < HighlightAnnotation.dark * 255 } * 2 > points.count
    }

    // MARK: What a magnifier shows

    /// Highlights belong to what is read, other marks would only be in the way.
    private func marks(in glass: MagnifierAnnotation) -> [Annotation] {
        // It is painted in whole pixels, so a little more of the page is in it.
        let seen = glass.detail.insetBy(dx: -1 / pixelScale, dy: -1 / pixelScale)
        return (inDrawingOrder + [unfinished].compactMap { $0 }).filter {
            ($0 is TranslationPatchAnnotation || $0 is BlurAnnotation || $0 is HighlightAnnotation) && $0.bounds.intersects(seen)
        }
    }

    /// Another number when something else is seen in it.
    private func detailLook(_ glass: MagnifierAnnotation) -> Int {
        Self.number(pictureLook, glass.detail, background.id, marks(in: glass).map { $0.look(in: $0.bounds) })
    }
    private var details: [UUID: (look: Int, picture: CGImage, place: CGRect)] = [:]

    /// The detail pixel by pixel, already without what is covered: made larger from the
    /// bare picture, the edge of a cover would show a little of what is under it.
    private func detail(of glass: MagnifierAnnotation) -> (picture: CGImage, place: CGRect)? {
        // Where a crop took a part of it the page goes on, as beside every picture.
        let scale = pixelScale, left = glass.detail.intersection(pictureRect), area = imageHasTransparency ? left : glass.detail
        guard !left.isNull, left.width > 0, left.height > 0 else { return nil }
        let place = CGRect(x: (area.minX * scale).rounded(.down) / scale, y: (area.minY * scale).rounded(.down) / scale, width: 0, height: 0)
            .union(CGRect(x: (area.maxX * scale).rounded(.up) / scale, y: (area.maxY * scale).rounded(.up) / scale, width: 0, height: 0))
        guard let ctx = CGContext(
            data: nil, width: max(1, Int((place.width * scale).rounded())), height: max(1, Int((place.height * scale).rounded())), bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -place.minX, y: -place.minY)
        let marks = marks(in: glass), content = expandedContentRect(includeTemp: true), before = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = before }
        if imageHasTransparency {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(place)
            paintBackground(content, in: ctx)
        } else {
            ctx.setFillColor(edgeFillColor.cgColor)
            ctx.fill(place)
        }
        paintPicture(content, in: ctx, marks: marks)
        for mark in marks where mark is HighlightAnnotation { paint(mark, in: ctx) }
        return ctx.makeImage().map { ($0, place) }
    }

    private func inPicture(_ ctx: CGContext, _ body: () -> Void) {
        ctx.saveGState()
        ctx.clip(to: pictureRect)
        body()
        ctx.restoreGState()
    }

    private func shadow(of card: CGRect) -> CGImage? {
        if let shadowCache, shadowCache.card == card { return shadowCache.image }
        let shape = imageHasTransparency ? windowPicture ?? pixels : nil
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
        let square: CGFloat = 8, here = ctx.boundingBoxOfClipPath
        var row = max(0, Int((here.minY - rect.minY) / square))
        var y = rect.minY + CGFloat(row) * square
        while y < min(rect.maxY, here.maxY) {
            var x = rect.minX + max(0, ((here.minX - rect.minX) / square / 2).rounded(.down)) * square * 2 + (row % 2 == 0 ? 0 : square)
            while x < min(rect.maxX, here.maxX) {
                ctx.fill(CGRect(x: x, y: y, width: square, height: square))
                x += square * 2
            }
            y += square
            row += 1
        }
        ctx.restoreGState()
    }

    private var pickInk: [Ink] {
        guard let targets = pickTargets else { return [] }
        let top = bounds.maxY, all = targets.enumerated().map { index, target in (target: target, isHovered: hoveredPickIndex == index, isPicked: pickedIndices.contains(index)) }
        let ground = targets.contains { $0.mask != nil } ? spotlight(all.compactMap { pick in
            pick.target.mask.map { ($0, pick.isPicked ? 1 : pick.isHovered ? 0.45 : 0) }
        }) : shade(0.4)
        return [ground] + all.enumerated().map { index, pick in
            Ink(pick.target.rect.insetBy(dx: -120, dy: -40), Self.number(index, pick.target.rect, pick.isHovered, pick.isPicked)) { [self] in
                drawPick(pick.target, pick.isHovered, pick.isPicked, below: top, in: $0)
            }
        }
    }

    /// Dark over all of the canvas. What is chosen stands in the light, and is
    /// seen as it will be.
    private func spotlight(_ shapes: [(mask: CGImage, light: CGFloat)]) -> Ink {
        Ink(bounds, Self.number(shapes.map(\.light), imageRect)) { [bounds, imageRect] ctx in
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.7))
            ctx.fill(bounds)
            ctx.setBlendMode(.destinationOut)
            for (mask, light) in shapes where light > 0 {
                ctx.saveGState()
                ctx.clip(to: imageRect, mask: mask)
                ctx.setFillColor(CGColor(gray: 0, alpha: light))
                ctx.fill(imageRect)
                ctx.restoreGState()
            }
            ctx.endTransparencyLayer()
        }
    }

    /// Dark over all of the canvas, except in `hole`.
    private func shade(_ alpha: CGFloat, around hole: CGRect = .null) -> Ink {
        let color = CGColor(gray: 0, alpha: alpha), area = isOverFilm && !hole.isNull ? imageRect : bounds
        return Ink(area: area) { rect in
            if hole.contains(rect) { return .nothing }
            return area.contains(rect) && !hole.intersects(rect) ? .plain(color) : .painted(Self.number(hole.intersection(rect), alpha))
        } draw: { ctx in
            ctx.setFillColor(color)
            ctx.addRect(area)
            if !hole.isNull { ctx.addRect(hole) }
            ctx.fillPath(using: .evenOdd)
        }
    }

    private func drawPick(_ target: PickTarget, _ isHovered: Bool, _ isPicked: Bool, below top: CGFloat, in ctx: CGContext) {
        let accent = NSColor.white

        if target.mask != nil {
            // Its shape stands in the light already: only whether it stays.
            let side: CGFloat = 24, spot = NSRect(x: target.rect.midX - side / 2, y: min(target.rect.maxY + 6, top - side - 6), width: side, height: side)
            ctx.setFillColor(isPicked ? CGColor(gray: 1, alpha: 1) : Design.hex(0x17181B, 0.7).cgColor)
            ctx.fillEllipse(in: spot)
            guard isPicked else {
                ctx.setStrokeColor(CGColor(gray: 1, alpha: isHovered ? 1 : 0.7))
                ctx.setLineWidth(1.5)
                return ctx.strokeEllipse(in: spot.insetBy(dx: 0.75, dy: 0.75))
            }
            ctx.setStrokeColor(Design.hex(0x17181B).cgColor)
            ctx.setLineWidth(2)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addLines(between: [CGPoint(x: spot.minX + 7, y: spot.midY), CGPoint(x: spot.minX + 10.5, y: spot.midY - 3.5), CGPoint(x: spot.minX + 17, y: spot.midY + 4)])
            return ctx.strokePath()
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
            y: min(target.rect.maxY + 6, top - size.height - 10),
            width: size.width + 14,
            height: size.height + 6
        )
        let bg = NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2)
        ((isHovered || isPicked) ? NSColor.white : Design.hex(0x17181B, 0.86)).setFill()
        bg.fill()
        (text as NSString).draw(at: NSPoint(x: badge.origin.x + 7, y: badge.origin.y + 3), withAttributes: attrs)
    }

    private func drawStrokeWidthLabel(for annotation: Annotation) {
        let text = String(localized: "\(Int(annotation.strokeWidth)) pt")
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

    private func cropInk(_ rect: CGRect) -> [Ink] {
        // Never trust the rect: CGRect.null or NaN dimensions reach AppKit
        // as non-finite bezier points, which throw and take the app down.
        guard !rect.isNull, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return [] }
        let unit = controlUnit, look = Self.number(rect, unit)
        // The lines of the box, and the two in each direction inside of it.
        let thirds = [1, 2].flatMap { i -> [CGRect] in [
            CGRect(x: rect.minX + rect.width * i / 3 - unit, y: rect.minY, width: 2 * unit, height: rect.height),
            CGRect(x: rect.minX, y: rect.minY + rect.height * i / 3 - unit, width: rect.width, height: 2 * unit),
        ] }
        let lines = rect.edges(6 * unit) + thirds
        // Everything outside the crop region is dark.
        var inks = [shade(0.5, around: rect), Ink(area: rect.insetBy(dx: -6 * unit, dy: -6 * unit)) { tile in
            lines.contains { $0.intersects(tile) } ? .painted(look) : .nothing
        } draw: { [self] in drawCropFrame(rect, in: $0) }]

        // Size label above the box (the action bar owns the space below).
        let shown = cropSize?(rect.offsetBy(dx: frameOrigin.x, dy: frameOrigin.y)) ?? rect.size
        let text = "\(Int(shown.width)) × \(Int(shown.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11 * unit, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        var labelY = rect.maxY + 14 * unit
        if labelY + size.height > controlRoom.maxY - 4 * unit { labelY = rect.maxY - size.height - 14 * unit }
        let labelRect = NSRect(
            x: max(bounds.minX + 4, min(rect.midX - size.width / 2 - 8 * unit, bounds.maxX - size.width - 20)),
            y: labelY,
            width: size.width + 16 * unit,
            height: size.height + 6 * unit
        )
        inks.append(Ink(labelRect.insetBy(dx: -unit, dy: -unit), Self.number(labelRect, text)) { _ in
            let bg = NSBezierPath(roundedRect: labelRect, xRadius: labelRect.height / 2, yRadius: labelRect.height / 2)
            NSColor.black.withAlphaComponent(0.75).setFill()
            bg.fill()
            (text as NSString).draw(
                at: NSPoint(x: labelRect.origin.x + 8 * unit, y: labelRect.origin.y + 3 * unit),
                withAttributes: attrs
            )
        })
        if let buttons = cropButtonRects() {
            let all = buttons.cancel.union(buttons.apply), hovered = hoveredCropButton
            inks.append(Ink(all.insetBy(dx: -2 * unit, dy: -2 * unit), Self.number(all, hovered, canShowWhole), hasSymbols: true) { [self] _ in drawCropButtons() })
        }
        return inks
    }

    private func drawCropFrame(_ rect: CGRect, in ctx: CGContext) {
        // Border + rule-of-thirds grid.
        let unit = controlUnit
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5 * unit)
        ctx.stroke(rect)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.5 * unit)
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
        let arm = min(18 * unit, min(rect.width, rect.height) / 3)
        if arm >= 6 * unit {
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(4 * unit)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let o = 1.25 * unit // sit just outside the hairline border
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
                ctx.setLineWidth(6 * unit)
                ctx.strokePath()
                ctx.addPath(handles)
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(4 * unit)
            }
            ctx.strokePath()
        }
    }

    /// Where the covers are. When this changes, what was read before from the
    /// picture may show something that is hidden now.
    var coveredAreas: [CGRect] { annotations.filter { $0 is BlurAnnotation }.map(\.bounds) }

    /// The picture with only the covers on it, at full pixel size. Everything
    /// that reads the picture reads this one, or it gives away what is hidden.
    func coveredImage(translated: Bool = false) -> NSImage {
        let covers = Self.covers(in: annotations), patches = translated ? annotations.filter { $0 is TranslationPatchAnnotation } : []
        guard !covers.isEmpty || !patches.isEmpty, let cgImage = pixels,
              let ctx = CGContext(
                  data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }
        prepare()
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        ctx.scaleBy(x: CGFloat(cgImage.width) / image.size.width, y: CGFloat(cgImage.height) / image.size.height)
        let before = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for patch in patches { patch.draw(in: ctx, imageSize: image.size) }
        NSGraphicsContext.current = before
        for cover in covers { draw(cover, in: ctx, replacing: true) }
        return ctx.makeImage().map { NSImage(cgImage: $0, size: image.size) } ?? image
    }

    /// The whole pixels that a cover hides, from the top as in a CGImage.
    private func hiddenPixels(_ cover: BlurAnnotation, in cgImage: CGImage) -> CGRect? {
        let scaleX = CGFloat(cgImage.width) / image.size.width
        let scaleY = CGFloat(cgImage.height) / image.size.height
        let rect = CGRect(
            x: cover.bounds.origin.x * scaleX,
            y: CGFloat(cgImage.height) - (cover.bounds.origin.y + cover.bounds.height) * scaleY,
            width: cover.bounds.width * scaleX,
            height: cover.bounds.height * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        return rect.width > 0 && rect.height > 0 ? rect : nil
    }

    /// Everything that is slow to make is kept until it changes. It has to be
    /// there before anything is painted: the squares of the canvas are painted
    /// at the same time, and all of them read it.
    private func prepare() {
        guard let pixels else { return }
        _ = (imageHasTransparency, edgeFillColor)
        if background != .none { _ = (windowPicture, shadow(of: isCard ? expandedContentRect(includeTemp: true) : pictureRect)) }
        for case let patch as TranslationPatchAnnotation in annotations { patch.fit() }
        let covers = Self.covers(in: annotations + [unfinished].compactMap { $0 }).filter { !$0.isSolid }
        for cover in covers where blur(of: cover) == nil {
            blurs[cover.id] = hiddenPixels(cover, in: pixels).flatMap { part in
                Self.obscured(pixels, part, block: cover.blockSize * pixelScale, isOpaque: !imageHasTransparency)
            }.map { (cover.bounds, cover.blockSize, $0) }
        }
        if blurs.count > covers.count { blurs = blurs.filter { id, _ in covers.contains { $0.id == id } } }
        // After the blurs, which are in them.
        let glasses = annotations.compactMap { $0 as? MagnifierAnnotation }
        for glass in glasses {
            let look = detailLook(glass)
            if details[glass.id]?.look != look { details[glass.id] = detail(of: glass).map { (look, $0.picture, $0.place) } }
        }
        if details.count > glasses.count { details = details.filter { id, _ in glasses.contains { $0.id == id } } }
    }

    private func blur(of cover: BlurAnnotation) -> CGImage? {
        blurs[cover.id].flatMap { $0.bounds == cover.bounds && $0.block == cover.blockSize ? $0.image : nil }
    }

    private func draw(_ cover: BlurAnnotation, in ctx: CGContext, replacing: Bool) {
        guard let pixels, let hidden = hiddenPixels(cover, in: pixels) else { return }
        // The pixels and not the bounds: for a region straddling the image
        // edge, drawing into those would stretch the in-image part.
        let scaleX = CGFloat(pixels.width) / image.size.width, scaleY = CGFloat(pixels.height) / image.size.height
        var drawRect = CGRect(
            x: hidden.minX / scaleX,
            y: (CGFloat(pixels.height) - hidden.maxY) / scaleY,
            width: hidden.width / scaleX,
            height: hidden.height / scaleY
        )
        // Where a pixel stands for several of the picture, it counts when one
        // of those is hidden.
        if abs(ctx.ctm.a) < scaleX * 0.9 { drawRect = ctx.convertToUserSpace(ctx.convertToDeviceSpace(drawRect).integral) }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // See-through places have a see-through blur, and the original must
        // not show through that.
        if replacing { ctx.setBlendMode(.copy) }

        // A blur that cannot be made must hide all the same.
        guard !cover.isSolid, let blur = blur(of: cover) else {
            // No soft edge: that would mix in what is under it.
            ctx.setShouldAntialias(false)
            ctx.setFillColor((cover.isSolid ? cover.color.withAlphaComponent(1) : .gray).cgColor)
            ctx.fill(drawRect)
            return
        }
        ctx.draw(blur, in: drawRect)
    }

    /// Hides what is in `image` well enough that it cannot be read. It is
    /// still made from the original, so secrets are for a solid cover. Blocks
    /// are averaged first and then smoothed: a plain blur of this size leaves
    /// large text readable and is easier to undo. Edges are extended outward,
    /// because a blur that fades to transparent there let the original show
    /// through.
    ///
    /// It has no detail, so it comes back as small as it was made. It looks the
    /// same when it is drawn as large as `image`.
    static func obscured(_ image: CGImage, _ part: CGRect? = nil, block: CGFloat, isOpaque: Bool) -> CGImage? {
        // Large blocks are made on a small copy, where they are 8 pixels: it
        // looks the same, and a blur over the whole screen is as fast as one
        // over a word.
        let part = part ?? CGRect(x: 0, y: 0, width: image.width, height: image.height), shrink = min(1, 8 / max(4, block))
        let width = Int((part.width * shrink).rounded(.up)), height = Int((part.height * shrink).rounded(.up))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.scaleBy(x: CGFloat(width) / part.width, y: CGFloat(height) / part.height)
        // Most of the way in halves, which is much faster.
        let times = Int(log2(1 / shrink)) - 1
        if times > 0, let half = PictureStrips(image, part: part).halved(times) {
            context.draw(half, in: CGRect(x: 0, y: 0, width: half.width << times, height: half.height << times))
        } else if let own = image.cropping(to: part) {
            context.draw(own, in: CGRect(origin: .zero, size: part.size))
        }
        return context.makeImage().flatMap { CoverBlur.blocks($0, side: max(4, block) * shrink, isOpaque: isOpaque) }
    }

    // MARK: - Mouse Events

    /// A pen draws at once, also when another app was in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { event?.isFromPen == true }

    override func mouseDown(with event: NSEvent) {
        guard touches(event) else { return }
        var point = convert(event.locationInWindow, from: nil)
        let wasTyping = isEditingText || justEndedTyping
        justEndedTyping = false
        askHandles()
        onPress?()
        commitTextEditing()
        if isErasing, !isPickingActive, !isTextSelectionActive { return startRubbing(at: point) }
        // Nothing hangs over the edge of a video.
        if isOverFilm, case .tool = mode, !reachable.contains(where: { canGrabHandle(of: $0) && $0.handleAtPoint(point) != nil }) {
            guard imageRect.insetBy(dx: -16 * screenPoint, dy: -16 * screenPoint).contains(point) else {
                deselectAll()
                needsDisplay = true
                return
            }
            point = clamped(point, to: imageRect)
        }

        if isPickingActive {
            guard let targets = pickTargets,
                  let index = targets.indices.last(where: { targets[$0].rect.insetBy(dx: -6, dy: -6).contains(point) })
            else { return }
            return pick(index)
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
            handleToolMouseDown(tool: tool, at: point, clickCount: event.clickCount, endsTyping: wasTyping)
        case .erase:
            break
        case .crop:
            if let buttons = cropButtonRects() {
                if buttons.cancel.contains(point) {
                    cancelCrop()
                    return
                }
                if wholeButtonRect()?.contains(point) == true {
                    cropRect = imageRect
                    onCropCommit?()
                    return
                }
                if buttons.apply.contains(point) {
                    onCropCommit?()
                    return
                }
            }
            dragStart = point
            cropRectBefore = cropRect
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
        let isPen = event.isFromPen
        guard isPen || pen.strays == 0 && !(pen.isDown && pen.isDrawn) else { return }
        if isPen { pen.isDrawn = true }
        feel(event)
        let point = convert(event.locationInWindow, from: nil)
        if rub != nil { return keepRubbing(to: point) }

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
            case .erase:
                break
            }
        }

        needsDisplay = true
        onDrag?()
    }

    override func mouseUp(with event: NSEvent) {
        guard lifts(event) else { return }
        let point = convert(event.locationInWindow, from: nil)
        // Not a dot: who taps on their own ink again and again wants to move it.
        let wrote = !penPoints.isEmpty && tempAnnotation != nil
        defer { liftPen(at: event.timestamp, wrote: wrote) }
        if rub != nil { return finishRubbing(at: point) }
        defer {
            // Whatever the tool is by now.
            tempAnnotation = nil
            endStroke()
        }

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
        case .erase:
            break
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
    private func grabAnnotation(at point: CGPoint, onlySelected: Bool = false) -> Bool {
        // Handles win over bodies; topmost annotation wins.
        for annotation in reachable.reversed() where canGrabHandle(of: annotation) {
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

        if let hit = reachable.last(where: { ($0.isSelected || !onlySelected) && $0.hitTest(point) }) {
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
        mark.staysInPicture || isOverFilm ? imageRect.union(mark.bounds) : drawingRoom
    }

    /// Where a new mark can go.
    private var drawingRoom: CGRect { isOverFilm ? imageRect : bounds }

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
        // Only the tip of a pointer has to be in the picture.
        let tip = (mark as? PointerAnnotation).map { CGRect(origin: $0.tip, size: .zero) }
        let rect = tip ?? (mark as? MagnifierAnnotation)?.outline ?? mark.bounds, room = tip?.union(imageRect) ?? room(for: mark)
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
            if let pointer = annotation as? PointerAnnotation {
                if !didDragSelection { sizeBefore = pointer.size }
                pointer.pull(from: start, to: point, before: sizeBefore)
                didDragSelection = true
                return
            }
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

            let delta = CGSize(width: target.x - start.x, height: target.y - start.y), glass = annotation as? MagnifierAnnotation
            glass?.room = room
            annotation.applyResize(handle: handle, delta: delta)
            if handle == .strokeControl { annotation.strokeWidth = min(annotation.strokeWidth, strokeWidths.upperBound) }
            // The handle is held a few points beside the edge.
            let inside = annotation.bounds.intersection(room)
            if annotation.staysInPicture, glass == nil, !inside.isNull { annotation.bounds = inside }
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
            annotation.carry(by: delta)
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
                onStrokeWidthChosen?(annotation)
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
    private func numberBadgeCenter(for target: CGPoint, of own: NumberAnnotation? = nil) -> CGPoint {
        let scale = markScale, radius = 14 * scale
        // Keep the badge at least this far from the target so the balloon
        // pointer always draws (it is suppressed below radius + 2).
        let minGap = radius + 20 * scale
        let others = annotations.compactMap { $0 === own ? nil : ($0 as? NumberAnnotation)?.badgeRect }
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
        while distance <= 240 * scale {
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
            distance += 22 * scale
        }
        if let fallback { return fallback }
        // The picture is too small for it: then it hangs over the edge, and
        // still points.
        return CGPoint(x: target.x + minGap * 0.7, y: target.y + minGap * 0.7)
    }

    // MARK: - OCR text selection

    /// Enters text-selection mode with blocks given in image-pixel coordinates
    /// (top-left origin), as produced by OCRService.
    func enterTextSelection(pixelBlocks: [RecognizedTextBlock]) {
        // Symmetric with enterPicking (which exits text selection): the two
        // overlay modes fight over mouseDown if both are active.
        exitPicking()
        guard let cgImage = pixels else { return }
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
                read: block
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

        // Paragraphs, lists and columns the way Copy text gives them.
        onTextSelected?(OCRService.text(from: selectedTextIndices.sorted().map { blocks[$0].read }))
        needsDisplay = true
    }

    private var textSelectionInk: [Ink] {
        guard let blocks = textBlocks else { return [] }
        let chosen = selectedTextIndices, areas = blocks.map { $0.rect.insetBy(dx: -2, dy: -2) }
        var inks = [shade(0.35), Ink(area: bounds) { rect in
            let here = areas.indices.filter { areas[$0].intersects(rect) }
            return here.isEmpty ? .nothing : .painted(Self.number(here, here.map(chosen.contains)))
        } draw: { ctx in
            let here = ctx.boundingBoxOfClipPath
            for (index, rect) in areas.enumerated() where rect.intersects(here) {
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: min(3, rect.width / 2, rect.height / 2), cornerHeight: min(3, rect.width / 2, rect.height / 2), transform: nil))
                ctx.setFillColor((chosen.contains(index) ? NSColor.controlAccentColor.withAlphaComponent(0.45) : NSColor.white.withAlphaComponent(0.18)).cgColor)
                ctx.fillPath()
            }
        }]
        if let rect = textSelectionRect {
            let lines = rect.edges(1)
            inks.append(Ink(area: rect.insetBy(dx: -1, dy: -1)) { tile in
                lines.contains { $0.intersects(tile) } ? .painted(Self.number(rect)) : .nothing
            } draw: { ctx in
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
                ctx.setLineWidth(1)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.stroke(rect)
            })
        }
        return inks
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
        let tolerance = 10 * controlUnit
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
    func cropButtonRects() -> (cancel: CGRect, apply: CGRect)? {
        guard case .crop = mode, cropDrag == nil, let rect = cropRect,
              rect.width >= 4, rect.height >= 4 else { return nil }
        let unit = controlUnit
        let height = 32 * unit, applyWidth = 88 * unit, gap = 8 * unit
        let whole = canShowWhole ? Self.wholeWidth * unit + gap : 0
        let total = height + gap + whole + applyWidth
        var y = rect.minY - height - 12 * unit
        if y < controlRoom.minY + 4 * unit { y = rect.minY + 12 * unit }
        var x = rect.midX - total / 2
        x = min(max(x, bounds.minX + 4), max(bounds.minX + 4, bounds.maxX - total - 4))
        return (
            CGRect(x: x, y: y, width: height, height: height),
            CGRect(x: x + height + gap + whole, y: y, width: applyWidth, height: height)
        )
    }

    /// Where the buttons and the size of a crop can be seen. The bars lie close
    /// under a film.
    private var controlRoom: CGRect { isOverFilm ? imageRect.insetBy(dx: -16 * screenPoint, dy: -16 * screenPoint) : bounds }

    private static let wholeWidth: CGFloat = 104
    private var canShowWhole: Bool { isOverFilm && cropBefore.map { !Self.isSame($0, CGRect(origin: .zero, size: capture.size)) } ?? false }

    /// When there is a crop already: the way back to all of it.
    func wholeButtonRect() -> CGRect? {
        guard canShowWhole, let buttons = cropButtonRects() else { return nil }
        return CGRect(x: buttons.cancel.maxX + 8 * controlUnit, y: buttons.cancel.minY, width: Self.wholeWidth * controlUnit, height: buttons.cancel.height)
    }

    private func drawWholeButton() {
        guard let rect = wholeButtonRect() else { return }
        NSColor.black.withAlphaComponent(hoveredCropButton == .whole ? 0.8 : 0.65).setFill()
        NSBezierPath(smooth: rect, radius: rect.height / 2).fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let ring = NSBezierPath(smooth: rect.insetBy(dx: 0.5 * controlUnit, dy: 0.5 * controlUnit), radius: rect.height / 2)
        ring.lineWidth = controlUnit
        ring.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13 * controlUnit, weight: .medium), .foregroundColor: NSColor.white]
        let title = String(localized: "Whole video") as NSString, size = title.size(withAttributes: attrs)
        title.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
    }

    private func drawCropButtons() {
        guard let buttons = cropButtonRects() else { return }
        let unit = controlUnit
        drawWholeButton()

        func drawSymbol(_ name: String, centeredIn rect: CGRect, offsetX: CGFloat = 0, color: NSColor = .white) {
            let config = NSImage.SymbolConfiguration(pointSize: 12 * unit, weight: .bold)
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

        let title = String(localized: "Crop")
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13 * unit, weight: .semibold),
            .foregroundColor: Design.hex(0x17181B),
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let iconWidth = 15 * unit
        let spacing = 5 * unit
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
        dropCrop()
        if isOverFilm { onCropLeft?() }
        needsDisplay = true
    }

    /// Crops the image (and shifts annotations) to the current crop rect.
    /// Returns true when a crop was applied.
    @discardableResult
    func applyCrop() -> Bool {
        if isOverFilm { return cropRect.map(cropFilm) ?? false }
        guard let rect = cropRect?.intersection(imageRect).integral,
              rect.width >= 4, rect.height >= 4, let cgImage = pixels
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
        guard !rect.isNull, let cgImage = pixels else { return }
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
        let isAsLarge = image.size == newImage.size
        image = newImage
        edition += 1
        // The blurs were made from the old pixels.
        blurs = [:]
        landing = nil
        windowPictureCache = nil
        shadowCache = nil
        if !isOverFilm {
            pixels = newImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
            pixelSpace = pixels.map(Self.space) ?? ImageEncoder.sRGB
            edgeFillColor = pixels.map(Self.dominantEdgeColor) ?? .white
            imageHasTransparency = pixels.map { PictureStrips($0).hasTransparency } ?? false
        }
        let margin = Self.contentMargin
        setFrameSize(NSSize(
            width: newImage.size.width + margin * 2,
            height: newImage.size.height + margin * 2
        ))
        setBoundsOrigin(NSPoint(x: -margin, y: -margin))
        placeLayers()
        needsDisplay = true
        // Cropped or cut out: it goes back to the middle.
        if !isAsLarge { onFitRequested?() }
        onImageChanged?(newImage)
    }

    // MARK: - Joining a picture

    enum Side { case left, right, top, bottom }

    /// What is on the canvas apart from the zoom, before and after another
    /// picture took the place of this one.
    struct Page {
        let image: NSImage, capture: NSImage, origin: CGPoint, shadowMargin: CGFloat
        let marks: [Annotation]
        fileprivate let cutMarks: [(frame: CGRect, places: [UUID: CGRect])]
    }

    struct Join {
        let before: Page, after: Page
        /// Marks that are on both pages, and how far they move with the picture.
        let moving: [Annotation], shift: CGSize
    }

    private var page: Page {
        Page(image: image, capture: capture, origin: frameOrigin, shadowMargin: shadowMargin, marks: annotations, cutMarks: cutMarks)
    }

    private func show(_ page: Page, moving join: Join, by shift: CGSize) {
        for mark in join.moving { mark.move(by: shift) }
        annotations = page.marks
        capture = page.capture
        frameOrigin = page.origin
        shadowMargin = page.shadowMargin
        cutMarks = page.cutMarks
        replaceImage(with: page.image)
    }

    /// Where `size` lands beside the picture, in the same points. Tops, or
    /// left edges, are in line: that is where reading starts.
    private func place(for size: CGSize, at side: Side) -> CGRect {
        let gap: CGFloat = 16, own = image.size
        switch side {
        case .right: return CGRect(origin: CGPoint(x: own.width + gap, y: own.height - size.height), size: size)
        case .left: return CGRect(origin: CGPoint(x: -gap - size.width, y: own.height - size.height), size: size)
        case .top: return CGRect(origin: CGPoint(x: 0, y: own.height + gap), size: size)
        case .bottom: return CGRect(origin: CGPoint(x: 0, y: -gap - size.height), size: size)
        }
    }

    /// Puts `other` beside the picture and makes one flat picture of the two,
    /// so crops and covers work on it like on any other. The marks stay marks.
    /// One undo step. False when it would be too large.
    func join(_ other: NSImage, at side: Side) -> Bool {
        commitTextEditing()
        deselectAll()
        exitPicking()
        exitTextSelection()
        cropRect = nil

        // The sharper of the two decides, so neither loses anything.
        let scale = image.size == .zero ? 1 : max(pixelScale, min(3, Self.density(of: other))).rounded(.up)
        func whole(_ value: CGFloat) -> CGFloat { max(1, (value * scale).rounded()) / scale }
        let place = place(for: CGSize(width: whole(other.size.width), height: whole(other.size.height)), at: side)
        let all = imageRect.union(place), width = Int((all.width * scale).rounded()), height = Int((all.height * scale).rounded())
        guard max(width, height) <= 32_000, width * height <= 300_000_000, let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.setFillColor(edgeFillColor.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -all.minX, y: -all.minY)
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: imageRect)
        other.draw(in: place)
        NSGraphicsContext.restoreGraphicsState()
        guard let joined = ctx.makeImage() else { return false }

        become(NSImage(cgImage: joined, size: CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)), shift: CGSize(width: -all.minX, height: -all.minY))
        return true
    }

    /// The same picture, but something on it was changed by somebody else. The
    /// marks stay marks. One undo step.
    func replace(with picture: NSImage, hasShadow: Bool) {
        commitTextEditing()
        exitPicking()
        exitTextSelection()
        become(picture, shift: .zero, shadowMargin: hasShadow && frameInCapture == CGRect(origin: .zero, size: capture.size) ? shadowMargin : 0)
    }

    /// The last step was a whole new picture.
    var canUndoJoin: Bool { if case .join? = undoActions.last { true } else { false } }
    /// It is about to come back with redo.
    var onBeforeJoinAgain: (() -> Void)?

    /// From now on `picture` is all there is: not only what is shown, also the
    /// capture behind it. The marks move by `shift`.
    private func become(_ picture: NSImage, shift: CGSize, shadowMargin: CGFloat = 0) {
        // What a crop cut off is gone, it must not come back on top of the
        // new picture. The same for the part of a cover beside the old one.
        let before = page, seen = Set(reachable.map(\.id)), cut = cutMarks(in: frameInCapture)
        var moving: [Annotation] = [], marks: [Annotation] = []
        for mark in annotations where seen.contains(mark.id) {
            if let glass = mark as? MagnifierAnnotation, let part = glass.cut(to: imageRect) {
                part.move(by: shift)
                marks.append(part)
            } else if mark.staysInPicture, !(mark is MagnifierAnnotation), !imageRect.contains(mark.bounds) {
                // Its blocks go with its size, and must not get smaller now.
                let part = (mark as? BlurAnnotation).map { BlurAnnotation(bounds: $0.bounds, blurRadius: $0.blockSize, color: $0.color) } ?? mark.duplicated()
                part.bounds = mark.bounds.intersection(imageRect).offsetBy(dx: shift.width, dy: shift.height)
                marks.append(part)
            } else {
                moving.append(mark)
                marks.append(mark)
            }
        }
        let places = marks.filter { cut.contains($0.id) }.map { ($0.id, $0.bounds.offsetBy(dx: shift.width, dy: shift.height)) }
        let after = Page(
            image: picture, capture: picture, origin: .zero, shadowMargin: shadowMargin, marks: marks,
            cutMarks: places.isEmpty ? [] : [(CGRect(origin: .zero, size: picture.size), Dictionary(uniqueKeysWithValues: places))]
        )
        let join = Join(before: before, after: after, moving: moving, shift: shift)
        recordUndo(.join(join))
        show(after, moving: join, by: shift)
        onAnnotationsChanged?()
    }

    /// Pixels per point, also for a photo that is stored on its side.
    private static func density(of image: NSImage) -> CGFloat {
        let pixels = image.representations.map { max($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
        return max(1, CGFloat(pixels) / max(image.size.width, image.size.height, 1))
    }

    /// The marks that were cut off before the picture was joined.
    func restoreCut(_ cut: [Int]) { rememberCut(cut.filter(annotations.indices.contains).map { annotations[$0] }) }

    /// A picture that is held over the canvas, and the side it would go to.
    var landing: (size: CGSize, side: Side)? {
        didSet { if landing?.side != oldValue?.side { needsDisplay = true } }
    }

    /// The nearest edge, and in the middle the right side.
    func side(at point: CGPoint) -> Side {
        let x = point.x / max(image.size.width, 1), y = point.y / max(image.size.height, 1)
        let nearest = [(Side.right, 1 - x), (.left, x), (.top, 1 - y), (.bottom, y)].min { $0.1 < $1.1 }!
        return nearest.1 < 0.25 ? nearest.0 : .right
    }

    /// The frame that shows where a picture will land. There is often no room
    /// beside the picture, so it is only as deep as fits, and lies over the
    /// edge if it has to.
    private func landingFrame(_ landing: (size: CGSize, side: Side)) -> CGRect? {
        let unit = screenPoint, insets = enclosingScrollView?.safeAreaInsets ?? NSEdgeInsets()
        var room = visibleRect.insetBy(dx: 14 * unit, dy: 14 * unit)
        room.origin.y += insets.bottom * unit
        room.size.height -= (insets.bottom + insets.top) * unit
        var frame = place(for: landing.size, at: landing.side)
        let least = 120 * unit
        switch landing.side {
        case .right:
            frame.origin.x = min(frame.minX, room.maxX - least)
            frame.size.width = min(frame.width, room.maxX - frame.minX)
        case .left:
            let end = max(frame.maxX, room.minX + least)
            frame = CGRect(x: max(room.minX, end - frame.width), y: frame.minY, width: min(frame.width, end - room.minX), height: frame.height)
        case .top:
            frame.origin.y = min(frame.minY, room.maxY - least)
            frame.size.height = min(frame.height, room.maxY - frame.minY)
        case .bottom:
            let end = max(frame.maxY, room.minY + least)
            frame = CGRect(x: frame.minX, y: max(room.minY, end - frame.height), width: frame.width, height: min(frame.height, end - room.minY))
        }
        frame = frame.intersection(room)
        return frame.isNull || frame.width <= 0 || frame.height <= 0 ? nil : frame
    }

    private func drawLanding(_ frame: CGRect, unit: CGFloat, in ctx: CGContext) {
        // The same size at every zoom.
        let shown = CGRect(x: frame.minX / unit, y: frame.minY / unit, width: frame.width / unit, height: frame.height / unit)
        ctx.scaleBy(x: unit, y: unit)
        ctx.addPath(CGPath(roundedRect: shown, cornerWidth: min(10, shown.width / 2, shown.height / 2), cornerHeight: min(10, shown.width / 2, shown.height / 2), transform: nil))
        ctx.setFillColor(Design.hex(0x17181B, 0.5).cgColor)
        ctx.fillPath()
        OverlayLabel.frame(around: shown)
        if shown.width >= 100, shown.height >= 40 { OverlayLabel.draw([.text(String(localized: "Add here"))], center: CGPoint(x: shown.midX, y: shown.midY)) }
    }

    // MARK: - Tool Mode

    /// Text is put down with a click, everything else can be drawn.
    private var drawsByDragging: Bool {
        if case .tool(let tool) = mode { return tool != .text }
        return false
    }

    /// A drag always draws, also on top of other marks. A click selects the
    /// mark under it, and what is selected can be moved and resized, like
    /// everything that has a handle.
    private func handleToolMouseDown(tool: AnnotationTool, at point: CGPoint, clickCount: Int, endsTyping: Bool) {
        // Between two letters every touch is a part of the writing.
        if tool == .pen, pen.isDown, pen.isWriting(at: pen.touched) {
            dragStart = point
            deselectAll()
            return beginDrawing(tool, at: point)
        }
        if clickCount == 2, let text = reachable.last(where: { $0.hitTest(point) }) as? TextAnnotation {
            beginTextEditing(at: point, existing: text)
            return
        }
        if grabAnnotation(at: point, onlySelected: drawsByDragging) { return }

        dragStart = point
        // A pointer is always put on something: only another one is meant by the click.
        pressedMark = drawsByDragging ? reachable.last { (tool != .pointer || $0 is PointerAnnotation) && (($0 as? PenAnnotation).map { $0.hitTest(point) && (tool != .pen || $0.isOnInk(point)) } ?? $0.hitTest(point)) } : nil
        // A drag shows which of the two it is.
        guard pressedMark == nil else { return }
        // This click was for ending something: no new mark from a plain click.
        if endsTyping || hasSelection {
            switch tool {
            case .text, .number, .pointer:
                deselectAll()
                needsDisplay = true
                dragStart = nil
                return
            case .pen:
                isDotUnwanted = true
            default:
                break
            }
        }
        if hasSelection {
            deselectAll()
            needsDisplay = true
        }
        beginDrawing(tool, at: point)
    }

    private var isDotUnwanted = false

    /// Also when another tool was chosen in the middle of it: the setting of
    /// the mouse counts for the whole app.
    private func endStroke() {
        NSEvent.isMouseCoalescingEnabled = true
        (penPoints, penForces) = ([], [])
        isDotUnwanted = false
        rest?.timer.invalidate()
        (rest, shape) = (nil, nil)
    }

    private func beginDrawing(_ tool: AnnotationTool, at point: CGPoint) {
        switch tool {
        case .text:
            beginTextEditing(at: point)
        case .number:
            let annotation = NumberAnnotation(
                target: point,
                badgeCenter: numberBadgeCenter(for: point),
                number: nextNumber,
                color: currentColor,
                size: 28 * markScale
            )
            addAnnotation(annotation)
            placed = annotation
            needsDisplay = true
        case .pointer:
            // As large as the last one in this picture.
            let last = annotations.last { $0 is PointerAnnotation } as? PointerAnnotation
            let annotation = PointerAnnotation(tip: clamped(point, to: imageRect), shape: currentPointer, size: last?.size ?? PointerAnnotation.usual)
            addAnnotation(annotation)
            placed = annotation
            needsDisplay = true
        case .pen:
            (penPoints, penForces) = ([point], [pen.force])
            straightFrom = nil
            // Every point of a hand counts, or a fast circle gets edges.
            NSEvent.isMouseCoalescingEnabled = false
        default:
            break
        }
    }

    private func handleToolMouseDrag(to rawPoint: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard let start = dragStart, case .tool(let tool) = mode else { return }
        if pressedMark != nil {
            guard hypot(rawPoint.x - start.x, rawPoint.y - start.y) >= (pen.isDown ? 6 : 4) * screenPoint else { return }
            pressedMark = nil
            deselectAll()
            beginDrawing(tool, at: start)
        }
        let shift = modifiers.contains(.shift)
        var point = clamped(rawPoint, to: drawingRoom)
        if tool == .pen { return drawPen(to: point, straight: shift) }

        // Shift: 45-degree lock for line-based tools, squares for box tools.
        if shift {
            switch tool {
            case .arrow, .line:
                point = clamped(Self.snapped45(from: start, to: point), to: drawingRoom)
            default:
                let w = point.x - start.x
                let h = point.y - start.y
                let side = max(abs(w), abs(h))
                point = clamped(CGPoint(
                    x: start.x + (w < 0 ? -side : side),
                    y: start.y + (h < 0 ? -side : side)
                ), to: drawingRoom)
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
        case .spotlight:
            tempAnnotation = inside.isEmpty ? nil : SpotlightAnnotation(bounds: inside, radius: 8 * markScale)
        case .magnifier:
            // Only a frame until somebody lets go: the glass would hide what they draw around.
            tempAnnotation = inside.isEmpty ? nil : MagnifierAnnotation(detail: inside, color: currentColor, strokeWidth: 3 * markScale)
        case .number:
            // It always points at something: a circle on that place would hide
            // it, and a hand always moves a little while it clicks.
            guard let number = placed as? NumberAnnotation, let target = number.tailPoint else { break }
            let isAside = hypot(point.x - target.x, point.y - target.y) > max(number.badgeRect.width / 2 + 8 * markScale, 4 * screenPoint)
            number.moveBadge(to: isAside ? point : numberBadgeCenter(for: target, of: number))
        case .pointer:
            (placed as? PointerAnnotation)?.point(at: clamped(point, to: imageRect))
        case .text, .pen:
            break
        }
    }

    private func drawPen(to point: CGPoint, straight: Bool) {
        guard let start = penPoints.first else { return }
        if shape != nil { return pullShape(to: point) }
        // The first small step is still a click. A pen is quieter than a mouse,
        // and the letters it writes are smaller.
        let fine: CGFloat = pen.isDown ? 0.5 : 1
        guard tempAnnotation != nil || hypot(point.x - start.x, point.y - start.y) >= 3 * fine * screenPoint else {
            // As thick as it was pressed, for a dot.
            if penForces.count == 1 { penForces[0] = max(penForces[0], pen.force) }
            return
        }
        waitForRest(at: point)
        var points: [CGPoint]
        if straight {
            straightFrom = straightFrom ?? penPoints.count
            penPoints = Array(penPoints.prefix(straightFrom!))
            penForces = Array(penForces.prefix(straightFrom!))
            let from = penPoints.last!, end = clamped(Self.straightened(from: from, to: point), to: drawingRoom)
            points = penPoints
            // Straight from the first point on, whatever was drawn before it.
            let length = hypot(end.x - from.x, end.y - from.y), step = 4 * screenPoint
            if points.count > 1, length > step * 2 {
                points.append(CGPoint(x: from.x + (end.x - from.x) * step / length, y: from.y + (end.y - from.y) * step / length))
            }
            points.append(end)
        } else {
            straightFrom = nil
            if let last = penPoints.last, hypot(point.x - last.x, point.y - last.y) >= 3 * fine * screenPoint {
                penPoints.append(point)
                penForces.append(pen.force)
            }
            points = penPoints
            if points.last != point { points.append(point) }
        }
        let forces = penForces + Array(repeating: pen.force, count: points.count - penForces.count)
        tempAnnotation = PenAnnotation(
            points: PenAnnotation.steadied(points, reach: 1.5 * fine * screenPoint), color: currentColor, strokeWidth: currentStrokeWidth,
            widths: pen.isDown ? Pen.widths(for: forces) : nil
        )
    }

    // MARK: A shape

    /// The pen stays where it is at the end of a line: then the line becomes
    /// the shape that was meant.
    private func waitForRest(at point: CGPoint) {
        guard pen.isDown else { return }
        if let rest, hypot(point.x - rest.at.x, point.y - rest.at.y) < 2.5 * screenPoint { return }
        rest?.timer.invalidate()
        let timer = Timer(timeInterval: 0.55, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.makeShape() } }
        RunLoop.main.add(timer, forMode: .common)
        rest = (point, timer)
    }

    private func makeShape() {
        guard case .tool(.pen) = mode, pen.isDown, shape == nil, let rest, tempAnnotation is PenAnnotation else { return }
        let size = CGRect(around: penPoints).size
        guard hypot(size.width, size.height) >= 32 * screenPoint, let drawn = DrawnShape(penPoints, unit: screenPoint) else { return }
        shape = (drawn, rest.at, false)
        tempAnnotation = mark(for: drawn)
        Haptics.tap()
        needsDisplay = true
        onDrag?()
    }

    private func pullShape(to point: CGPoint) {
        guard let shape else { return }
        // The hand that lifts the pen moves it a little.
        guard shape.isPulled || hypot(point.x - shape.at.x, point.y - shape.at.y) >= 5 * screenPoint else { return }
        self.shape?.isPulled = true
        tempAnnotation = mark(for: shape.drawn.pulled(from: shape.at, to: point))
    }

    private func mark(for shape: DrawnShape) -> Annotation {
        func end(_ start: CGPoint, _ end: CGPoint) -> CGPoint { clamped(Self.straightened(from: start, to: end), to: drawingRoom) }
        switch shape {
        case .line(let from, let to): return LineAnnotation(start: from, end: end(from, to), color: currentColor, strokeWidth: currentStrokeWidth)
        case .arrow(let from, let to): return ArrowAnnotation(start: from, end: end(from, to), color: currentColor, strokeWidth: currentStrokeWidth, headLength: currentArrowHeadLength)
        case .rectangle(let area): return RectangleAnnotation(bounds: area.intersection(drawingRoom), color: currentColor, strokeWidth: currentStrokeWidth)
        case .ellipse(let area): return EllipseAnnotation(bounds: area.intersection(drawingRoom), color: currentColor, strokeWidth: currentStrokeWidth)
        }
    }

    // MARK: A pen

    /// The eraser, or the other end of a pen that has one.
    private var isErasing: Bool {
        if case .erase = mode { return true }
        guard pen.isTurned, case .tool = mode else { return false }
        return true
    }

    /// A pen draws over the ends of arrows, unless somebody chose that arrow.
    private func canGrabHandle(of mark: Annotation) -> Bool {
        guard hasHandles(mark) else { return false }
        if pen.isNear, case .tool(.pen) = mode { return mark.isSelected }
        return true
    }

    /// Which hand moves here, and how hard it presses.
    private func feel(_ event: NSEvent) {
        let isPen = event.isFromPen
        if pen.isNear != isPen {
            pen.isNear = isPen
            if isPen { onPen?() }
        }
        guard isPen else { return }
        pen.force = CGFloat(event.pressure)
        pen.most = max(pen.most, pen.force)
    }

    /// False for the hand that rests on the glass while the pen draws.
    private func touches(_ event: NSEvent) -> Bool {
        guard event.isFromPen || !pen.isBusy(at: event.timestamp) else {
            pen.strays += 1
            return false
        }
        feel(event)
        guard event.isFromPen else {
            isPressed = true
            return true
        }
        // The hand often lands before the tip. Then it was only the hand.
        if isPressed {
            giveUp()
            pen.strays = 1
        }
        onPen?()
        (pen.isDown, pen.isDrawn, pen.touched, pen.most) = (true, false, event.timestamp, pen.force)
        holdPage(true)
        return true
    }

    private func lifts(_ event: NSEvent) -> Bool {
        guard event.isFromPen || pen.strays == 0 else {
            pen.strays -= 1
            return false
        }
        isPressed = false
        return true
    }

    /// A press that somebody else takes over, as a finger that scrolls: it was
    /// never meant for the canvas.
    override func mouseCancelled(with event: NSEvent) {
        guard lifts(event) else { return }
        giveUp()
        liftPen(at: event.timestamp, wrote: false)
    }

    private func giveUp() {
        isPressed = false
        _ = cancelDrag()
        tempAnnotation = nil
        endStroke()
        // A box for text that was opened just now.
        if editingTextAnnotation == nil, typedText?.text.isEmpty == true { cancelTextEditing() }
        needsDisplay = true
    }

    func isHeldByPen(at time: TimeInterval) -> Bool { pen.isBusy(at: time) }

    /// After everything it drew is done.
    private func liftPen(at time: TimeInterval, wrote: Bool) {
        guard pen.isDown else { return }
        (pen.isDown, pen.lifted) = (false, time)
        if wrote { pen.wrote = time }
        Pen.log.notice("touch of \(time - self.pen.touched, format: .fixed(precision: 2)) s, pressed up to \(self.pen.most, format: .fixed(precision: 2))")
        DispatchQueue.main.asyncAfter(deadline: .now() + Pen.handLeaves + 0.05) { [weak self] in
            // The next line has begun: then it does this.
            if let self, !pen.isDown, pen.lifted == time { holdPage(false) }
        }
    }

    /// Fingers scroll and zoom. Not while the pen draws: a hand lies there.
    private func holdPage(_ isHeld: Bool) {
        if #available(macOS 27.0, *) { enclosingScrollView?.isTouchScrollingEnabled = !isHeld }
    }

    override func changeMode(with event: NSEvent) { onPenTap?() }

    override func tabletProximity(with event: NSEvent) {
        pen.isTurned = event.isEnteringProximity && event.pointingDeviceType == .eraser
        refreshCursor()
    }

    // MARK: The eraser

    private func startRubbing(at point: CGPoint) {
        rub = (point, point, true)
        rubbed = []
        touch(point)
    }

    private func keepRubbing(to point: CGPoint) {
        guard let (start, last, _) = rub else { return }
        if hypot(point.x - start.x, point.y - start.y) >= 6 * screenPoint { rub?.isTap = false }
        // A fast hand jumps, and nothing on the way may stay.
        let steps = max(1, Int(hypot(point.x - last.x, point.y - last.y) / (4 * screenPoint)))
        for step in 1...steps {
            let part = CGFloat(step) / CGFloat(steps)
            touch(CGPoint(x: last.x + (point.x - last.x) * part, y: last.y + (point.y - last.y) * part))
        }
        rub?.last = point
    }

    private func touch(_ point: CGPoint) {
        let new = reachable.filter { !$0.isArea && !rubbed.contains($0.id) && $0.isRubbed(at: point, reach: 8 * screenPoint) }
        guard !new.isEmpty else { return }
        rubbed.formUnion(new.map(\.id))
        Haptics.tap()
        needsDisplay = true
        onDrag?()
    }

    private func finishRubbing(at point: CGPoint) {
        keepRubbing(to: point)
        guard let rub else { return }
        var gone = rubbed
        // A tap takes one mark: the one on top of those that went pale. Where
        // nothing is drawn, what lies over the picture.
        if rub.isTap { gone = Set([reachable.last { rubbed.isEmpty ? $0.isArea && $0.hitTest(rub.start) : rubbed.contains($0.id) }?.id].compactMap { $0 }) }
        stopRubbing()
        removeAnnotations(ids: gone)
    }

    private func stopRubbing() {
        (rub, rubbed) = (nil, [])
        needsDisplay = true
        onDrag?()
    }

    /// Any direction, but level, upright and 45 degrees are easy to hit.
    static func straightened(from start: CGPoint, to point: CGPoint) -> CGPoint {
        let exact = snapped45(from: start, to: point)
        let length = hypot(point.x - start.x, point.y - start.y)
        return hypot(point.x - exact.x, point.y - exact.y) < length * 0.07 ? exact : point
    }

    private func handleToolMouseUp(tool: AnnotationTool, at point: CGPoint) {
        placed = nil
        if let pressedMark {
            self.pressedMark = nil
            deselectAll()
            select(pressedMark)
            return
        }
        if tool == .pen {
            if tempAnnotation == nil, let place = penPoints.first, !isDotUnwanted {
                tempAnnotation = PenAnnotation(points: [place], color: currentColor, strokeWidth: currentStrokeWidth, widths: pen.isDown ? Pen.widths(for: penForces)?.map { max(1, $0) } : nil)
            }
        }
        guard let temp = tempAnnotation else { return }
        defer { tempAnnotation = nil }

        // Discard degenerate shapes from stray clicks / 1px drags.
        let keep: Bool
        switch temp {
        case let arrow as ArrowAnnotation:
            keep = hypot(arrow.endPoint.x - arrow.startPoint.x, arrow.endPoint.y - arrow.startPoint.y) > 8
        case let line as LineAnnotation:
            keep = hypot(line.endPoint.x - line.startPoint.x, line.endPoint.y - line.startPoint.y) > 8
        case is PenAnnotation:
            keep = true
        default:
            keep = temp.bounds.width > 3 || temp.bounds.height > 3
        }
        if keep, let glass = temp as? MagnifierAnnotation {
            // Selected, because the next wish is mostly to pull it aside.
            guard glass.detail.width > 3, glass.detail.height > 3 else { return }
            glass.open(in: pictureRect, scale: markScale)
            addAnnotation(glass)
            deselectAll()
            select(glass)
        } else if keep {
            addAnnotation(temp)
        }
    }

    // MARK: - Text Editing

    /// What is drawn as if it was there already.
    private var unfinished: Annotation? { tempAnnotation ?? typedText }
    /// The text that somebody is typing.
    var typed: Annotation? { typedText }

    private func beginTextEditing(at point: CGPoint, existing: TextAnnotation? = nil) {
        let typed = TextAnnotation(
            origin: existing?.bounds.origin ?? point, text: existing?.text ?? "",
            color: existing?.color ?? currentColor, fontSize: existing?.fontSize ?? 16 * markScale
        )
        typed.time = existing?.time
        let height = TextAnnotation.size(of: typed.text, fontSize: typed.fontSize).height
        // A click puts the caret where the pointer is, not a line below it.
        typedTop = existing == nil ? point.y + height / 2 : typed.bounds.minY + height
        let view = TypingView(text: typed.text, fontSize: typed.fontSize, caret: typed.color)
        view.onChange = { [weak self] in self?.showTyping() }
        view.onFinish = { [weak self] in self?.commitTextEditing() }
        view.onResign = { [weak self] in self?.resignTextEditing() }
        typedText = typed
        typingView = view
        if let existing {
            deselectAll()
            editingTextAnnotation = existing
            // Lift the annotation out WITHOUT touching undo/redo history:
            // the commit records the whole re-edit as one step, and a
            // cancelled edit must leave both stacks exactly as they were.
            annotations.removeAll { $0.id == existing.id }
            onAnnotationsChanged?()
        }
        addSubview(view)
        showTyping()
        window?.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: (typed.text as NSString).length, length: 0))
        if isOverFilm { onSelectionChanged?() }
    }

    /// The first line stays where it is, more lines go below it.
    private func showTyping() {
        guard let view = typingView, let typed = typedText else { return }
        typed.text = view.string
        place(typed)
        let size = TextAnnotation.size(of: typed.text, fontSize: typed.fontSize)
        // Room for the caret behind the last letter.
        view.frame = CGRect(x: typed.bounds.minX, y: typed.bounds.minY, width: size.width + typed.fontSize, height: size.height)
        needsDisplay = true
    }

    private func place(_ typed: TextAnnotation) {
        typed.updateSize()
        typed.bounds.origin.y = typedTop - TextAnnotation.size(of: typed.text, fontSize: typed.fontSize).height
    }

    /// Focus left the typing box: commit what was written, and remember it for
    /// the click that is on its way to `mouseDown`.
    private func resignTextEditing() {
        guard isEditingText else { return }
        commitTextEditing(restoreFocus: false)
        justEndedTyping = true
        DispatchQueue.main.async { [weak self] in self?.justEndedTyping = false }
    }

    /// The keys go back to the canvas.
    private func endTyping(restoreFocus: Bool = true) {
        guard let view = typingView else { return }
        typingView = nil
        typedText = nil
        editingTextAnnotation = nil
        if restoreFocus, window?.firstResponder === view { window?.makeFirstResponder(self) }
        // It may be in the middle of telling us that it is done.
        view.isHidden = true
        DispatchQueue.main.async { view.removeFromSuperview() }
        needsDisplay = true
        // The palette showed the look of this text.
        onSelectionChanged?()
    }

    func commitTextEditing(restoreFocus: Bool = true) {
        guard let view = typingView, let typed = typedText else { return }
        let editing = editingTextAnnotation
        // Empty lines at the end are not seen.
        typed.text = view.string.replacingOccurrences(of: "\\n+$", with: "", options: .regularExpression)
        place(typed)
        let isEmpty = typed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let editing, typed.text == editing.text, typed.color == editing.color { return cancelTextEditing(restoreFocus: restoreFocus) }
        endTyping(restoreFocus: restoreFocus)
        if let editing, !isEmpty {
            // Re-edit is ONE undo step: revert swaps the new text back
            // out for the original, instead of remove+add (which took
            // two undos and exposed an empty intermediate state).
            annotations.append(typed)
            recordUndo(.edit(
                revert: { [weak self] in
                    self?.annotations.removeAll { $0.id == typed.id }
                    self?.annotations.append(editing)
                },
                reapply: { [weak self] in
                    self?.annotations.removeAll { $0.id == editing.id }
                    self?.annotations.append(typed)
                }
            ))
            onAnnotationsChanged?()
        } else if let editing {
            // Text cleared: the edit IS the removal (the annotation was
            // already lifted out by beginTextEditing).
            recordUndo(.remove(editing))
            onAnnotationsChanged?()
        } else if !isEmpty {
            addAnnotation(typed)
        }
    }

    func cancelTextEditing(restoreFocus: Bool = true) {
        // If we were re-editing an existing annotation, restore it untouched.
        // beginTextEditing left history alone, so there's nothing to unwind.
        let editing = editingTextAnnotation
        endTyping(restoreFocus: restoreFocus)
        guard let editing else { return }
        annotations.append(editing)
        onAnnotationsChanged?()
    }

    #if DEBUG
    var testTyping: TypingView? { typingView }
    var testTextBlocks: [TextBlock] { textBlocks ?? [] }
    var testTypedText: TextAnnotation? { typedText }
    #endif

    // MARK: - Annotation Management

    func addAnnotation(_ annotation: Annotation) {
        annotations.append(annotation)
        recordUndo(.add(annotation))
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Counted from what is there, so it is right after undo, too.
    var nextNumber: Int { (annotations.compactMap { ($0 as? NumberAnnotation)?.number }.max() ?? 0) + 1 }

    /// Replaces the annotation set with restored ones (from a saved document),
    /// as the editor's clean baseline, without an undo entry.
    func loadAnnotations(_ restored: [Annotation]) {
        annotations = restored
        undoActions.removeAll()
        redoActions.removeAll()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Adds several annotations as ONE undoable step (face blur batch).
    func addAnnotations(_ marks: [Annotation]) { add(marks, to: MarkBatch()) }

    /// Marks that belong together, also when some of them come later: one undo
    /// takes them all away.
    final class MarkBatch { fileprivate(set) var marks: [Annotation] = [] }

    func add(_ marks: [Annotation], to batch: MarkBatch) {
        guard !marks.isEmpty else { return }
        let isNew = batch.marks.isEmpty
        batch.marks += marks
        annotations.append(contentsOf: marks)
        if isNew {
            recordUndo(.edit(
                revert: { [weak self] in self?.annotations.removeAll { mark in batch.marks.contains { $0.id == mark.id } } },
                reapply: { [weak self] in self?.annotations.append(contentsOf: batch.marks) }
            ))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Without a step of its own: the mark is as new as the change.
    func grow(_ mark: Annotation, to bounds: CGRect) {
        mark.bounds = bounds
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
        let numbersBefore = badgeNumbers()
        annotations.removeAll { ids.contains($0.id) }
        if renumber { renumberBadges() }
        let numbersAfter = badgeNumbers()
        recordUndo(.edit(
            revert: { [weak self] in
                self?.annotations.append(contentsOf: removed)
                if renumber { self?.applyBadgeNumbers(numbersBefore) }
            },
            reapply: { [weak self] in
                self?.annotations.removeAll { ids.contains($0.id) }
                if renumber { self?.applyBadgeNumbers(numbersAfter) }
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

    /// Reassigns number badges 1..N in their current draw order.
    private func renumberBadges() {
        var next = 1
        for case let badge as NumberAnnotation in annotations {
            badge.number = next
            next += 1
        }
    }

    /// Captures every badge's value (keyed by id), so a delete can be
    /// undone/redone without the numbers drifting.
    private func badgeNumbers() -> [UUID: Int] {
        var map: [UUID: Int] = [:]
        for case let badge as NumberAnnotation in annotations {
            map[badge.id] = badge.number
        }
        return map
    }

    private func applyBadgeNumbers(_ snapshot: [UUID: Int]) {
        for case let badge as NumberAnnotation in annotations {
            if let value = snapshot[badge.id] { badge.number = value }
        }
    }

    func select(_ mark: Annotation) {
        mark.isSelected = true
        needsDisplay = true
        onSelectionChanged?()
    }

    func deselectAll() {
        guard hasSelection else { return }
        for a in annotations { a.isSelected = false }
        onSelectionChanged?()
    }

    func selectAll() {
        guard !annotations.isEmpty else { return }
        for a in annotations where isThere(a) { a.isSelected = true }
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
        guard delta != .zero else { return }
        let restores = selected.map { $0.captureGeometry() }
        for annotation in selected {
            annotation.carry(by: delta)
        }
        let reapplies = selected.map { $0.captureGeometry() }, reapply = { for reapply in reapplies { reapply() } }
        // A key that is held is one step, or it would push everything else out.
        let key = "nudge" + selected.map(\.id.uuidString).joined()
        if let last = lastStyleEdit, last.key == key, Date().timeIntervalSince(last.time) < 1, case .edit(let revert, _)? = undoActions.last {
            undoActions[undoActions.count - 1] = .edit(revert: revert, reapply: reapply)
        } else {
            recordUndo(.edit(revert: { for restore in restores { restore() } }, reapply: reapply))
        }
        lastStyleEdit = (key, Date())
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

    /// Another color or size for marks that somebody named in words. One undo.
    func restyle(_ marks: [Annotation], color: NSColor?, by factor: CGFloat) -> Bool {
        let marks = factor == 1 ? marks.filter { $0 is BlurAnnotation || $0.takesColor } : marks
        guard !marks.isEmpty, color != nil || factor != 1 else { return false }
        func looks() -> [() -> Void] {
            marks.map { mark in
                let color = mark.color, geometry = mark.captureGeometry()
                return { mark.color = color; geometry() }
            }
        }
        let before = looks()
        for mark in marks {
            if let color { mark.color = color }
            guard factor != 1 else { continue }
            switch mark {
            case let text as TextAnnotation:
                let top = text.bounds.maxY
                text.fontSize *= factor
                text.updateSize()
                text.bounds.origin.y = top - text.bounds.height
            case let badge as NumberAnnotation: badge.grow(by: factor)
            case let pointer as PointerAnnotation: pointer.grow(by: factor)
            case let glass as MagnifierAnnotation:
                glass.room = imageRect
                glass.grow(by: factor)
            case is BlurAnnotation, is HighlightAnnotation, is SpotlightAnnotation: break
            default:
                mark.strokeWidth = min(strokeWidths.upperBound, max(strokeWidths.lowerBound, mark.strokeWidth * factor))
                if let arrow = mark as? ArrowAnnotation { arrow.headLength *= factor > 1 ? 1.4 : 0.75 }
            }
        }
        let after = looks()
        recordUndo(.edit(revert: { before.forEach { $0() } }, reapply: { after.forEach { $0() } }))
        onAnnotationsChanged?()
        needsDisplay = true
        return true
    }

    func applyColorToSelection(_ color: NSColor) {
        if let typedText {
            typedText.color = color
            typingView?.insertionPointColor = color
            needsDisplay = true
            return
        }
        restyle("color", selectedAnnotations.filter(\.takesColor), to: color,
                get: { $0.color }, set: { $0.color = $1 })
    }

    /// `.clear` makes the selected covers a blur, any other color solid.
    func applyCoverToSelection(_ color: NSColor) {
        restyle("cover", selectedAnnotations.filter { $0 is BlurAnnotation }, to: color,
                get: { $0.color }, set: { $0.color = $1 })
    }

    func applyPointerToSelection(_ shape: PointerAnnotation.Shape) {
        restyle("pointer", selectedAnnotations.filter { $0 is PointerAnnotation }, to: shape,
                get: { ($0 as? PointerAnnotation)?.shape ?? shape }, set: { ($0 as? PointerAnnotation)?.shape = $1 })
    }

    func applyStrokeWidthToSelection(_ width: CGFloat) {
        restyle("stroke", selectedAnnotations.filter { $0.strokeWidth > 0 && !($0 is HighlightAnnotation || $0 is MagnifierAnnotation) }, to: width,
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
        var clones: [Annotation] = [], number = nextNumber
        for annotation in selected {
            let clone = annotation.copied()
            if let badge = clone as? NumberAnnotation {
                badge.number = number
                number += 1
            }
            clone.carry(by: clampedMoveDelta(CGSize(width: 16, height: -16), for: clone))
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
        removeAnnotations(ids: Set(annotations.filter { $0.isSelected && isThere($0) }.map(\.id)))
    }

    func performUndo() {
        commitTextEditing()
        leaveCrop()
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
        case .join(let join):
            show(join.before, moving: join, by: CGSize(width: -join.shift.width, height: -join.shift.height))
            redoActions.append(.join(join))
        case .edit(let revert, let reapply):
            revert()
            redoActions.append(.edit(revert: revert, reapply: reapply))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func performRedo() {
        commitTextEditing()
        leaveCrop()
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
        case .join(let join):
            onBeforeJoinAgain?()
            show(join.after, moving: join, by: join.shift)
            undoActions.append(.join(join))
        case .edit(let revert, let reapply):
            reapply()
            undoActions.append(.edit(revert: revert, reapply: reapply))
        }
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Undo is about what is there, not about a box that is being pulled.
    private func leaveCrop() {
        guard cropBefore != nil else { return }
        dropCrop()
        onCropLeft?()
    }
    var onCropLeft: (() -> Void)?

    // MARK: - Zoom

    /// Option+scroll adjusts stroke width in place (+1 / -1 per tick).
    var onAdjustStrokeWidth: ((Double) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option), abs(event.scrollingDeltaY) > 0.5 {
            onAdjustStrokeWidth?(event.scrollingDeltaY > 0 ? 1 : -1)
            return
        }
        if isHeldByPen(at: event.timestamp) { return }
        super.scrollWheel(with: event)
    }

    var hasSelection: Bool {
        annotations.contains(where: \.isSelected)
    }

    var isEditingText: Bool {
        typingView != nil
    }

    func zoomIn() { zoom(by: 1.25) }
    func zoomOut() { zoom(by: 0.8) }

    func zoomActualSize() {
        (enclosingScrollView as? FittingScrollView)?.takeInHand()
        enclosingScrollView?.animator().magnification = 1
    }

    private func zoom(by factor: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        (scrollView as? FittingScrollView)?.takeInHand()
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
        return picture()
    }

    /// The same, without disturbing somebody who is still working on it.
    func picture() -> NSImage {
        let content = expandedContentRect()
        let frame = background == .none ? content : content.insetBy(dx: -framePadding, dy: -framePadding)

        guard let cgImage = pixels else { return image }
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
        prepare()
        paint(content, in: ctx)
        NSGraphicsContext.restoreGraphicsState()

        guard let output = ctx.makeImage() else { return image }
        return NSImage(cgImage: output, size: frame.size)
    }
}

/// The film under the marks. The mouse goes through it.
final class FilmView: NSView {
    private let film: AVPlayerLayer
    /// What was there before, over the film while that has no picture yet.
    private var still: CALayer?

    init(player: AVPlayer) {
        film = AVPlayerLayer(player: player)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        film.videoGravity = .resize
        layer?.addSublayer(film)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isReady: Bool { film.isReadyForDisplay }
    #if DEBUG
    /// There is a picture, of the film or of what was there before.
    var isCovered: Bool { film.isReadyForDisplay || still != nil }
    #endif

    /// The whole film, in here. What is outside is cropped away.
    func show(_ rect: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        film.frame = rect
        still?.frame = rect
        CATransaction.commit()
    }

    /// The player gets another film: it would be black for a moment.
    func hold() {
        guard let picture = film.displayedPixelBuffer() else { return }
        still?.removeFromSuperlayer()
        let still = CALayer()
        still.contentsGravity = .resize
        still.contents = picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.frame = film.frame
        layer?.addSublayer(still)
        CATransaction.commit()
        self.still = still
    }

    /// The new film is where it should be.
    func release(tries: Int = 150) {
        guard let still else { return }
        guard film.isReadyForDisplay || tries == 0 else { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.release(tries: tries - 1) } }
        // One more picture of the screen, and it is there for sure.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.still === still else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            still.removeFromSuperlayer()
            CATransaction.commit()
            self.still = nil
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Holds layers of the canvas, in its points. The mouse goes through it.
final class LayerView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

enum UndoAction {
    case add(Annotation)
    case remove(Annotation)
    case crop(previous: NSImage, current: NSImage, origin: CGPoint)
    case join(EditorCanvasView.Join)
    case edit(revert: () -> Void, reapply: () -> Void)
}
