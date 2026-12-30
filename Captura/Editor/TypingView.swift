import AppKit

/// Where text for a picture is typed. It only has the caret, the selection
/// and the keys: the canvas draws the words, as the mark they will be. So
/// nothing jumps or changes when the typing is done.
final class TypingView: NSTextView {
    var onChange: () -> Void = {}
    /// Return was pressed.
    var onFinish: () -> Void = {}
    /// Focus moved somewhere else (such as a click on the canvas).
    var onResign: () -> Void = {}
    /// Nobody else keeps it.
    private let storage: NSTextStorage
    /// Undo for typing. The marks have their own.
    private let typingUndo = UndoManager()

    init(text: String, fontSize: CGFloat, caret: NSColor) {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        self.storage = storage
        super.init(frame: .zero, textContainer: container)
        textContainerInset = .zero
        isRichText = false
        allowsUndo = true
        drawsBackground = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isContinuousSpellCheckingEnabled = false
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        let look: [NSAttributedString.Key: Any] = [
            .font: TextAnnotation.font(ofSize: fontSize), .foregroundColor: NSColor.clear, .paragraphStyle: style,
        ]
        typingAttributes = look
        storage.setAttributedString(NSAttributedString(string: text, attributes: look))
        insertionPointColor = caret
        selectedTextAttributes = [.backgroundColor: Design.hex(0x8A8F98, 0.45)]
        setAccessibilityLabel(String(localized: "Text on the picture"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var undoManager: UndoManager? { typingUndo }

    override func didChangeText() {
        super.didChangeText()
        onChange()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onChange()
    }

    override func keyDown(with event: NSEvent) {
        // While a Japanese or Chinese word is chosen, Return belongs to that.
        guard [36, 76].contains(event.keyCode), !hasMarkedText() else { return super.keyDown(with: event) }
        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
            insertText("\n", replacementRange: selectedRange())
        } else {
            onFinish()
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigns = super.resignFirstResponder()
        if resigns { onResign() }
        return resigns
    }
}
