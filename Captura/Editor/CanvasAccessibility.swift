import AppKit

/// For VoiceOver: the marks and the buttons of the crop are only painted, so
/// they get elements that say what they are, where they are and what they can do.
extension EditorCanvasView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { isOverFilm ? String(localized: "Video") : String(localized: "Picture") }

    override func accessibilityChildren() -> [Any]? {
        if let buttons = cropButtons { return buttons }
        if let choices { return choices }
        let marks = reachable.map { mark -> PaintedElement in
            let known = markElements[mark.id]
            let element = known ?? PaintedElement(on: self)
            element.describe(mark, on: self)
            return element
        }
        markElements = Dictionary(uniqueKeysWithValues: zip(reachable.map(\.id), marks))
        return marks + subviews.filter { !$0.isHidden && !($0 is LayerView) }
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        (accessibilityChildren() ?? []).filter { ($0 as? PaintedElement)?.isAccessibilitySelected() == true }
    }

    /// What stays without its background, or which QR code to open.
    private var choices: [PaintedElement]? {
        pickTargets?.enumerated().map { index, target in
            let choice = PaintedElement(on: self)
            choice.setAccessibilityRole(target.mask == nil ? .button : .checkBox)
            choice.setAccessibilityLabel(target.label)
            if target.mask != nil { choice.setAccessibilityValue(isPicked(index)) }
            choice.place = { target.rect }
            choice.press = { [weak self] in self?.pick(index) }
            return choice
        }
    }

    private var cropButtons: [PaintedElement]? {
        guard case .crop = mode else { return nil }
        guard let rects = cropButtonRects() else { return [] }
        let whole = wholeButtonRect().map { [(String(localized: "Whole video"), $0, { [weak self] in
            guard let self else { return }
            setCropSelection(imageRect)
            onCropCommit?()
        })] } ?? []
        return (whole + [(String(localized: "Cancel"), rects.cancel, { [weak self] in self?.cancelCrop() }), (String(localized: "Crop"), rects.apply, { [weak self] in self?.onCropCommit?() })]).map { name, rect, press in
            let button = PaintedElement(on: self)
            button.setAccessibilityRole(.button)
            button.setAccessibilityLabel(name)
            button.place = { rect }
            button.press = press
            return button
        }
    }
}

final class PaintedElement: NSAccessibilityElement {
    var place: () -> CGRect = { .zero }
    var press: () -> Void = {}
    var delete: (() -> Void)?
    private weak var canvas: EditorCanvasView?

    init(on canvas: EditorCanvasView) {
        self.canvas = canvas
        super.init()
        setAccessibilityParent(canvas)
        setAccessibilityEnabled(true)
    }

    fileprivate func describe(_ mark: Annotation, on canvas: EditorCanvasView) {
        setAccessibilityRole(.layoutItem)
        setAccessibilityRoleDescription(String(localized: "mark"))
        setAccessibilityLabel(mark.spokenName)
        setAccessibilitySelected(mark.isSelected)
        place = { [weak mark] in mark?.inkBounds ?? .zero }
        press = { [weak canvas, weak mark] in
            guard let canvas, let mark, canvas.annotations.contains(where: { $0 === mark }) else { return }
            canvas.commitTextEditing()
            canvas.deselectAll()
            canvas.select(mark)
        }
        delete = { [weak canvas, weak mark] in
            guard let canvas, let mark, canvas.annotations.contains(where: { $0 === mark }) else { return }
            canvas.commitTextEditing()
            canvas.removeAnnotation(mark)
        }
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: String(localized: "Select")) { [weak self] in self?.accessibilityPerformPress() ?? false },
            NSAccessibilityCustomAction(name: String(localized: "Delete")) { [weak self] in self?.accessibilityPerformDelete() ?? false },
        ])
    }

    /// Asked for each time: the picture can be scrolled and zoomed.
    override func accessibilityFrame() -> NSRect {
        guard let canvas, let window = canvas.window else { return .zero }
        return window.convertToScreen(canvas.convert(place(), to: nil))
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    override func accessibilityPerformDelete() -> Bool {
        delete?()
        return delete != nil
    }
}

extension Annotation {
    var spokenName: String {
        switch self {
        case let text as TextAnnotation: String(localized: "Text: \(text.text.replacingOccurrences(of: "\n", with: " "))")
        case let patch as TranslationPatchAnnotation: String(localized: "Translation: \(patch.text)")
        case let number as NumberAnnotation: String(localized: "Number \(number.number)")
        case is BlurAnnotation: String(localized: "Cover")
        case is PenAnnotation: String(localized: "Drawing")
        default: tool?.displayName ?? String(localized: "Mark")
        }
    }
}
