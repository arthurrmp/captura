import AppKit
import Combine
import SwiftUI

/// Keeps the bar with the tools and the canvas in step, and remembers how each
/// tool was used last. The same for a picture and for a video.
@MainActor
final class EditorTools {
    let state: EditorState
    let canvas: EditorCanvasView
    private let preferences: Preferences
    private var cancellables = Set<AnyCancellable>()

    init(state: EditorState, canvas: EditorCanvasView, preferences: Preferences) {
        self.state = state
        self.canvas = canvas
        self.preferences = preferences
    }

    func bind() {
        canvas.onStrokeWidthChosen = { [weak self] mark in
            guard let self, let tool = mark.tool else { return }
            let width = Double(mark.strokeWidth / canvas.markScale)
            remember(tool) { $0.strokeWidth = width }
        }
        canvas.onSelectionChanged = { [weak self] in self?.showSelection() }
        canvas.onAdjustStrokeWidth = { [weak self] delta in
            guard let self else { return }
            let widths = canvas.strokeWidths, newWidth = min(widths.upperBound, max(widths.lowerBound, state.strokeWidth + delta))
            guard newWidth != state.strokeWidth else { return }
            state.strokeWidth = newWidth
            state.showToast(icon: "lineweight", "Thickness \(Int(newWidth))")
        }

        canvas.onPen = { [weak self] in self?.penCame() }
        canvas.onPenTap = { [weak self] in
            guard let self else { return }
            wish(state.tapWish)
        }
        state.penWish.sink { [weak self] in self?.wish($0) }.store(in: &cancellables)

        // The first values are what was remembered, not a choice.
        isShowingSelection = true
        defer { isShowingSelection = false }
        state.$tool
            .removeDuplicates()
            .sink { [weak self] tool in
                guard let self else { return }
                // Until now it is still the old one.
                if state.tool != tool, state.tool != .crop { previous = state.tool }
                if canvas.isTextSelectionActive { canvas.exitTextSelection() }
                if case .annotate(let annotationTool) = tool { styledTool = annotationTool }
                defer { showStyle() }
                switch tool {
                case .select: canvas.mode = .select
                case .crop: canvas.mode = .crop
                case .erase: canvas.mode = .erase
                case .annotate(let annotationTool): canvas.mode = .tool(annotationTool)
                }
                // Keep keyboard shortcuts live after palette clicks.
                canvas.window?.makeFirstResponder(canvas)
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
                canvas.currentColor = NSColor(color)
                guard !isShowingSelection else { return }
                let tool = chosenKind
                canvas.applyColorToSelection(NSColor(color))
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
                canvas.currentCoverColor = cover
                guard !isShowingSelection, color != chosenCover else { return }
                chosenCover = color
                canvas.applyCoverToSelection(cover)
                remember(.blur) { $0 = ToolStyle(color: color.map { AnnotationStore.rgba(NSColor($0)) }) }
            }
            .store(in: &cancellables)

        state.$pointer
            .sink { [weak self] shape in
                guard let self else { return }
                canvas.currentPointer = shape
                guard !isShowingSelection else { return }
                canvas.applyPointerToSelection(shape)
                remember(.pointer) { $0.shape = shape }
            }
            .store(in: &cancellables)

        state.$strokeWidth
            .sink { [weak self] width in
                guard let self else { return }
                canvas.currentStrokeWidth = CGFloat(width)
                guard !isShowingSelection else { return }
                canvas.applyStrokeWidthToSelection(CGFloat(width))
                let share = width / Double(canvas.markScale)
                if let tool = chosenKind { remember(tool) { $0.strokeWidth = share } }
            }
            .store(in: &cancellables)

        state.$arrowHeadLength
            .sink { [weak self] length in
                guard let self else { return }
                canvas.currentArrowHeadLength = CGFloat(length)
                guard !isShowingSelection else { return }
                canvas.applyArrowHeadLengthToSelection(CGFloat(length))
            }
            .store(in: &cancellables)
    }

    // MARK: - What is selected

    /// Showing a style in the palette must not apply it: with several marks
    /// selected, all of them took the first one's color.
    private var isShowingSelection = false

    /// How the covers and the pointers look that are selected, also after an undo.
    func showSelectedCover() {
        let wasShowing = isShowingSelection
        isShowingSelection = true
        defer { isShowingSelection = wasShowing }
        let isCover = canvas.hasSelection ? canvas.selectedAnnotations.allSatisfy { $0 is BlurAnnotation } : nil
        if state.selectionIsCover != isCover { state.selectionIsCover = isCover }
        // Looking at an old blur must not turn the next cover into one.
        let shown = isCover == true ? canvas.selectedAnnotations.first as? BlurAnnotation : nil
        let cover = shown.map { $0.isSolid ? Color(nsColor: $0.color) : nil } ?? chosenCover
        if state.coverColor != cover { state.coverColor = cover }
        let pointers = canvas.selectedAnnotations.compactMap { $0 as? PointerAnnotation }
        show(canvas.hasSelection ? pointers.count == canvas.selectedAnnotations.count : styledTool == .pointer, \.showsPointer)
        show(pointers.first?.shape ?? style(of: .pointer).shape ?? .arrow, \.pointer)
    }

    /// One fixed, opaque value: nothing may shine through.
    static func cover(_ color: Color?) -> NSColor {
        color.map { NSColor($0) }.map { ($0.usingColorSpace(.sRGB) ?? $0).withAlphaComponent(1) } ?? .clear
    }

    /// The last choice for covers, kept for the next ones.
    private(set) var chosenCover: Color?

    private func showSelection() {
        isShowingSelection = true
        defer { isShowingSelection = false }
        showSelectedCover()
        guard let selected = canvas.selectedAnnotations.first else { return showStyle() }
        show(canvas.selectedAnnotations.allSatisfy { $0 is SpotlightAnnotation }, \.isColorless)
        if selected.takesColor { show(Color(nsColor: selected.color), \.color) }
        if selected.supportsStrokeControl { show(Double(selected.strokeWidth), \.strokeWidth) }
        if let arrow = selected as? ArrowAnnotation { show(Double(arrow.headLength), \.arrowHeadLength) }
    }

    // MARK: - What each tool remembers

    /// The tool whose color and thickness are shown, also while cropping.
    private(set) var styledTool = AnnotationTool.arrow
    /// Choices that are not in the settings yet.
    private var newStyles: [String: ToolStyle] = [:]
    private var lateSave: DispatchWorkItem?

    private func style(of tool: AnnotationTool) -> ToolStyle {
        newStyles[tool.rawValue] ?? preferences.toolStyles[tool.rawValue] ?? ToolStyle()
    }

    /// What a new color or thickness is for: the kind of mark that is
    /// selected or typed, or else the tool. Nil when several kinds are
    /// selected: then it is only for those marks.
    private var chosenKind: AnnotationTool? {
        if canvas.isEditingText { return .text }
        let kinds = Set(canvas.selectedAnnotations.map(\.tool))
        return kinds.isEmpty ? styledTool : kinds.count == 1 ? kinds.first! : nil
    }

    private func remember(_ tool: AnnotationTool, _ change: (inout ToolStyle) -> Void) {
        var style = style(of: tool)
        change(&style)
        newStyles[tool.rawValue] = style
        // Not at once: the color wheel and the slider send dozens of values.
        lateSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.save() }
        lateSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: save)
    }

    func save() {
        lateSave?.cancel()
        lateSave = nil
        if !newStyles.isEmpty { preferences.toolStyles.merge(newStyles) { $1 } }
        newStyles = [:]
    }

    /// The look of the tool, when no mark is selected that has its own.
    func showStyle() {
        guard !canvas.hasSelection, !canvas.isEditingText else { return }
        let wasShowing = isShowingSelection
        isShowingSelection = true
        defer { isShowingSelection = wasShowing }
        let look = look(of: styledTool)
        show(styledTool == .spotlight, \.isColorless)
        showSelectedCover()
        if ![.blur, .pointer].contains(styledTool) { show(Color(nsColor: look.color), \.color) }
        show(Double(look.width), \.strokeWidth)
        show(18 * Double(canvas.markScale), \.arrowHeadLength)
    }

    /// How the tool was used last. Not for covers: `chosenCover`.
    func look(of tool: AnnotationTool) -> (color: NSColor, width: CGFloat) {
        let style = style(of: tool)
        return (style.color.map(AnnotationStore.color) ?? (tool == .highlight ? .systemYellow : .systemRed), CGFloat(min(12, max(1, style.strokeWidth ?? 3))) * canvas.markScale)
    }

    /// Only what is new: every value that is set draws the bar again.
    private func show<Value: Equatable>(_ value: Value, _ place: ReferenceWritableKeyPath<EditorState, Value>) {
        if state[keyPath: place] != value { state[keyPath: place] = value }
    }

    // MARK: - Keys

    /// What the keys do to marks, wherever they are. True when it was one of
    /// them.
    func handle(_ key: String, _ event: NSEvent) -> Bool {
        // Only these four: the arrow keys and Forward Delete bring marks of their own.
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.contains(.command) {
            guard mods.subtracting([.command, .shift]).isEmpty else { return false }
            switch key {
            case "z": mods.contains(.shift) ? canvas.performRedo() : canvas.performUndo()
            case "a": canvas.selectAll()
            case "d": canvas.duplicateSelected()
            default: return false
            }
            return true
        }
        guard mods.subtracting(.shift).isEmpty else { return false }
        let step: CGFloat = mods.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 51, 117: // Delete, Forward Delete
            canvas.deleteSelected()
            return true
        case 123, 124, 125, 126: // The arrow keys. The canvas has its zero at the bottom.
            // Nobody sees what is selected then.
            if case .crop = canvas.mode { return false }
            guard canvas.selectedAnnotations.contains(where: canvas.isThere) else { return false }
            let ways: [UInt16: (CGFloat, CGFloat)] = [123: (-1, 0), 124: (1, 0), 125: (0, -1), 126: (0, 1)]
            let way = ways[event.keyCode]!
            canvas.nudgeSelection(dx: way.0 * step, dy: way.1 * step)
            return true
        default: return false
        }
    }

    /// The letters of the tools, after everything else had its turn.
    func choose(_ key: String) -> Bool {
        if key == "c" {
            state.pick(.crop)
        } else if key == "e", state.hasPen {
            state.pick(.erase)
        } else if let tool = AnnotationTool.tool(forKey: key), !canvas.isOverFilm || AnnotationTool.forVideo.contains(tool) {
            state.pick(.annotate(tool))
        } else { return false }
        return true
    }

    // MARK: - A pen

    /// The tool before this one.
    private var previous: EditorTool?
    private var lastWish = -TimeInterval.infinity
    private var palette: NSPopover?

    /// Who takes a pen wants to draw, and with its first touch. Not when they
    /// chose something else in this window.
    private func penCame() {
        if !state.hasPen { state.hasPen = true }
        if !state.isPicked, case .annotate = state.tool, state.tool != .annotate(.pen) { state.tool = .annotate(.pen) }
    }

    private func wish(_ wish: Pen.Wish) {
        // macOS can tell it twice: to the canvas and to the bar with the tools.
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastWish > 0.3 else { return }
        lastWish = now
        Pen.log.notice("wish: \(String(describing: wish))")
        if !state.hasPen { state.hasPen = true }
        // A hand that holds the pen tighter while it draws did not ask for anything.
        guard state.tool != .crop, !canvas.pen.isDown else { return }
        switch wish {
        case .eraser: state.pick(state.tool == .erase ? previous ?? .annotate(.pen) : .erase)
        case .previous: state.pick(previous ?? (state.tool == .annotate(.pen) ? .erase : .annotate(.pen)))
        case .palette: showPalette()
        case .nothing: break
        }
    }

    /// Beside the tip, so the hand can stay where it draws.
    private func showPalette() {
        if let palette, palette.isShown { return palette.close() }
        guard let window = canvas.window else { return }
        let place = canvas.convert(window.mouseLocationOutsideOfEventStream, from: nil), seen = canvas.visibleRect
        let point = CGPoint(x: min(max(place.x, seen.minX), seen.maxX - 1), y: min(max(place.y, seen.minY), seen.maxY - 1))
        let popover = NSPopover()
        let content = NSHostingController(rootView: PenPalette(state: state, scale: canvas.markScale, undo: canvas.performUndo) { [weak popover] in popover?.close() }
            .background(Design.graphite.opacity(0.75).ignoresSafeArea()))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.behavior = .transient
        popover.show(relativeTo: CGRect(origin: point, size: CGSize(width: 1, height: 1)), of: canvas, preferredEdge: .maxY)
        palette = popover
    }
}
