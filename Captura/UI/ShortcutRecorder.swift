import SwiftUI
import Carbon

// MARK: - Row

/// One action and its shortcut. Used by Settings and the welcome window.
struct ShortcutRow: View {
    let action: ShortcutAction
    @ObservedObject var preferences: Preferences
    /// In place of the one of the action.
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: action.icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title).font(.system(size: 13))
                if let detail = detail ?? action.detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Design.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            ShortcutRecorder(
                combo: Binding(get: { preferences[keyPath: action.path] }, set: { preferences[keyPath: action.path] = $0 }),
                user: { preferences.action(with: $0, except: action.path)?.title }, name: action.title
            )
            // The keys end where the line under them ends.
            .padding(.trailing, -4)
        }
        .padding(.vertical, 5)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }
}

// MARK: - Recorder

/// Click to record: the field lights up, held modifiers appear live as
/// keycaps, Esc or clicking away cancels, and keys that cannot be used shake
/// and say why. Keys of macOS and other apps arrive too (`KeyGrab`). Hover
/// shows a clear button.
struct ShortcutRecorder: View {
    @Binding var combo: HotkeyCombo?
    /// The action that already has these keys.
    var user: (HotkeyCombo) -> String? = { _ in nil }
    var name = String(localized: "Keyboard shortcut")

    @State private var isRecording = false
    @State private var heldModifiers: UInt32 = 0
    /// Why the last keys were not taken.
    @State private var refusal: String?
    @State private var shakePhase: CGFloat = 0
    @State private var isHovered = false
    @State private var fieldHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if isHovered, combo != nil, !isRecording {
                Button {
                    combo = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .hint("Remove shortcut")
                .transition(.opacity)
            }

            capsField
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Shortcut for \(name)")
        .accessibilityValue(combo?.displayString ?? String(localized: "None"))
        .accessibilityHint(isRecording ? "Recording, press the new shortcut now" : "Starts recording a new shortcut")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isRecording = true }
        .accessibilityAction(named: "Remove Shortcut") { combo = nil }
    }

    /// Global hotkeys need cmd, control, or option; bare keys or shift-only
    /// combos would steal ordinary typing. F-keys are allowed on their own.
    private func problem(_ combo: HotkeyCombo) -> String? {
        if !HotkeyCombo.functionKeys.contains(combo.keyCode), combo.modifiers & UInt32(cmdKey | controlKey | optionKey) == 0 {
            return String(localized: "Hold \u{2318}, \u{2325} or \u{2303} too")
        }
        return user(combo).map { String(localized: "\u{201C}\($0)\u{201D} uses these keys") }
    }

    private var capsField: some View {
        HStack(spacing: 3) {
            if isRecording {
                let held = HotkeyCombo.modifierParts(from: heldModifiers)
                if held.isEmpty || refusal != nil {
                    Text(refusal ?? String(localized: "Press the keys"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(refusal == nil ? Design.quiet : Design.ink)
                        .padding(.horizontal, 6)
                } else {
                    ForEach(Array(held.enumerated()), id: \.offset) { _, symbol in
                        KeyCap(symbol: symbol, active: true)
                    }
                }
            } else if let combo {
                ForEach(Array(combo.displayParts.enumerated()), id: \.offset) { _, symbol in
                    KeyCap(symbol: symbol)
                }
            } else {
                Text("Add")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Design.quiet)
                    .padding(.horizontal, 6)
            }
        }
        .padding(4)
        .frame(minWidth: 78, minHeight: 30, alignment: .trailing)
        .background(RoundedRectangle.item.fill(isRecording || fieldHovered ? Design.fill : .clear))
        .overlay(RoundedRectangle.item.strokeBorder(isRecording ? Design.ink : .clear, lineWidth: 1.5))
        .modifier(Shake(animatableData: shakePhase))
        .contentShape(.item)
        .pointerStyle(.link)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { fieldHovered = hovering }
        }
        .onTapGesture {
            isRecording = true
        }
        // Keyboard path to the recorder (the tap gesture is mouse-only).
        .focusable()
        .onKeyPress(.space) {
            isRecording = true
            return .handled
        }
        .onKeyPress(.return) {
            isRecording = true
            return .handled
        }
        .background(
            RecorderProxy(
                isRecording: $isRecording,
                onModifiers: {
                    // The words stay while the person lets go of the keys.
                    if $0 & ~heldModifiers != 0 { refusal = nil }
                    heldModifiers = $0
                },
                onAttempt: { attempt in
                    if let problem = problem(attempt) {
                        refusal = problem
                        AccessibilityNotification.Announcement(problem).post()
                        withAnimation(.linear(duration: 0.4)) { shakePhase += 1 }
                        return
                    }
                    combo = attempt
                    stop()
                },
                onCancel: stop
            )
            .frame(width: 0, height: 0)
        )
        .animation(.easeOut(duration: 0.15), value: isRecording)
        .hint(isRecording ? "Press the keys, or Esc to cancel" : "Click to change")
    }

    private func stop() {
        heldModifiers = 0
        refusal = nil
        isRecording = false
    }
}

// MARK: - Shake

private struct Shake: GeometryEffect {
    var travel: CGFloat = 5
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: travel * sin(animatableData * .pi * 6),
            y: 0
        ))
    }
}

// MARK: - AppKit key capture

private struct RecorderProxy: NSViewRepresentable {
    @Binding var isRecording: Bool
    let onModifiers: (UInt32) -> Void
    let onAttempt: (HotkeyCombo) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> RecorderNSView {
        let view = RecorderNSView()
        view.onModifiers = onModifiers
        view.onAttempt = onAttempt
        view.onCancel = onCancel
        return view
    }

    func updateNSView(_ nsView: RecorderNSView, context: Context) {
        nsView.isRecording = isRecording
        if isRecording {
            if nsView.window?.firstResponder !== nsView {
                nsView.window?.makeFirstResponder(nsView)
            }
        } else if nsView.window?.firstResponder === nsView {
            nsView.window?.makeFirstResponder(nil)
        }
    }
}

final class RecorderNSView: NSView {
    var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            if isRecording {
                KeyGrab.begin(self) { [weak self] in self?.onAttempt?($0) }
            } else {
                KeyGrab.end(ObjectIdentifier(self))
            }
        }
    }
    var onModifiers: ((UInt32) -> Void)?
    var onAttempt: ((HotkeyCombo) -> Void)?
    var onCancel: (() -> Void)?

    private var watch: NSObjectProtocol?

    override var acceptsFirstResponder: Bool { true }

    /// Another window or app comes to the front, or the page is gone.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch.map(NotificationCenter.default.removeObserver)
        watch = window.map {
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: $0, queue: nil) { [weak self] _ in
                self?.cancel()
            }
        }
        if window == nil { cancel() }
    }

    deinit {
        watch.map(NotificationCenter.default.removeObserver)
        KeyGrab.end(ObjectIdentifier(self))
    }

    private func cancel() {
        guard isRecording else { return }
        isRecording = false
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { return }
        if event.keyCode == 53 { // Escape backs out without changes
            onCancel?()
            return
        }
        onAttempt?(HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: event.modifierFlags.carbonFlags))
    }

    override func flagsChanged(with event: NSEvent) {
        guard isRecording else { return }
        KeyGrab.hold(event.modifierFlags.carbonFlags)
        onModifiers?(event.modifierFlags.carbonFlags)
    }

    /// While recording, key equivalents belong to the recorder: without this,
    /// pressing cmd+W to record it closes the Settings window and cmd+Q quits.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            onCancel?()
        }
        return super.resignFirstResponder()
    }
}

extension NSEvent.ModifierFlags {
    var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= UInt32(cmdKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        if contains(.control) { flags |= UInt32(controlKey) }
        return flags
    }
}
