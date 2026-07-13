import SwiftUI
import Carbon

// MARK: - Row

/// A shortcut row in the new design language: tinted icon tile, title, and
/// a keycap-based recorder. Used by Settings and onboarding.
struct ShortcutRow: View {
    var icon: String?
    var tint: Color = .accentColor
    let title: String
    @Binding var combo: HotkeyCombo?
    /// Combos owned by other actions; recording one of these is rejected.
    var others: [HotkeyCombo] = []

    var body: some View {
        HStack(spacing: 11) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 27, height: 27)
                    .background(RoundedRectangle(cornerRadius: 7).fill(tint.gradient))
            }

            Text(title)
                .font(.system(size: 13, weight: .medium))

            Spacer(minLength: 12)

            ShortcutRecorder(combo: $combo, others: others)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Recorder

/// Click to record: the field lights up, held modifiers appear live as
/// keycaps, Esc or clicking away cancels, and duplicates shake and stay
/// unaccepted. Hover shows a clear button.
struct ShortcutRecorder: View {
    @Binding var combo: HotkeyCombo?
    var others: [HotkeyCombo] = []

    @State private var isRecording = false
    @State private var heldModifiers: UInt32 = 0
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
                .help("Remove shortcut")
                .transition(.opacity)
            }

            capsField
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Keyboard shortcut")
        .accessibilityValue(combo?.displayString ?? "None")
        .accessibilityHint(isRecording ? "Recording, press the new shortcut now" : "Starts recording a new shortcut")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isRecording = true }
        .accessibilityAction(named: "Remove Shortcut") { combo = nil }
    }

    /// Global hotkeys need cmd, control, or option; bare keys or shift-only
    /// combos would steal ordinary typing. F-keys are allowed on their own.
    private static func isAcceptable(_ combo: HotkeyCombo) -> Bool {
        let functionKeys: Set<UInt32> = [
            UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
            UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
            UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        ]
        if functionKeys.contains(combo.keyCode) { return true }
        return combo.modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
    }

    private var capsField: some View {
        HStack(spacing: 3) {
            if isRecording {
                let held = HotkeyCombo.modifierParts(from: heldModifiers)
                if held.isEmpty {
                    Text("Type shortcut")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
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
                Text("Record")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
        }
        .padding(4)
        .frame(minWidth: 78, minHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    isRecording
                        ? AnyShapeStyle(Color.accentColor.opacity(0.14))
                        : fieldHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quinary)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isRecording
                        ? AnyShapeStyle(Color.accentColor)
                        : AnyShapeStyle(.white.opacity(fieldHovered ? 0.3 : 0.09)),
                    lineWidth: isRecording ? 1.5 : 1
                )
        )
        .scaleEffect(fieldHovered && !isRecording ? 1.04 : 1)
        .modifier(Shake(animatableData: shakePhase))
        .contentShape(RoundedRectangle(cornerRadius: 8))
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
                onModifiers: { heldModifiers = $0 },
                onAttempt: { attempt in
                    // Reject duplicates and combos without a real modifier
                    // (shift-only Shift+A would hijack typing "A" system-wide;
                    // F-keys are conventionally fine on their own).
                    guard Self.isAcceptable(attempt), !others.contains(attempt) else {
                        withAnimation(.linear(duration: 0.4)) { shakePhase += 1 }
                        return
                    }
                    combo = attempt
                    heldModifiers = 0
                    isRecording = false
                },
                onCancel: {
                    heldModifiers = 0
                    isRecording = false
                }
            )
            .frame(width: 0, height: 0)
        )
        .animation(.easeOut(duration: 0.15), value: isRecording)
        .help(isRecording ? "Press keys, Esc cancels" : "Click to record a shortcut")
    }
}

// MARK: - Keycap

private struct KeyCap: View {
    let symbol: String
    var active = false

    var body: some View {
        Text(symbol)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .frame(minWidth: 14)
            .padding(.horizontal, 4)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5.5)
                    .fill(active ? AnyShapeStyle(Color.accentColor.opacity(0.4)) : AnyShapeStyle(.quaternary))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5.5)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
            )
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
    var isRecording = false
    var onModifiers: ((UInt32) -> Void)?
    var onAttempt: ((HotkeyCombo) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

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
