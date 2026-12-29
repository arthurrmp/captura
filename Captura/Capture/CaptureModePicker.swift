import AppKit
import SwiftUI

/// What the user wants to get. Where it comes from (an area, a window, the
/// whole screen) is not a mode: the pointer shows that.
enum CaptureMode: CaseIterable, Identifiable {
    case photo, video, scroll, text

    var id: Self { self }

    var title: String {
        switch self {
        case .photo: String(localized: "Photo")
        case .video: String(localized: "Video")
        case .scroll: String(localized: "Scroll")
        case .text: String(localized: "Text")
        }
    }

    var icon: String {
        switch self {
        case .photo: "camera"
        case .video: "video"
        case .scroll: "arrow.up.and.down.text.horizontal"
        case .text: "text.viewfinder"
        }
    }
}

/// Floating glass bar shown at the bottom edge of the screen while a capture
/// selection overlay is up, with one question: what do you want to get? The
/// user can hop between the answers without cancelling and re-triggering a hotkey.
///
/// Non-activating like every capture surface: taking focus would deactivate
/// the app being captured. Sits one level above the selection overlays so it
/// receives clicks through them, and fades out of the way while a selection
/// drag is in progress.
@MainActor
final class CaptureModePicker {
    private static var current: CaptureModePicker?

    private static let restingAlpha: CGFloat = 0.94

    private var panel: NSPanel?
    private let model: ModePickerModel
    private var mouseMonitor: Any?
    private var keyMonitor: Any?

    /// Shows the picker, or, when already visible, animates the thumb to the
    /// new mode and swaps the handlers in place (no flicker when one capture
    /// mode replaces another).
    static func show(
        selected: CaptureMode,
        canRecord: Bool = true,
        onSelect: @escaping (CaptureMode) -> Void,
        onDrag: @escaping (SelectionDragPhase, NSPoint, NSEvent.ModifierFlags) -> Void
    ) {
        if let current {
            current.model.onSelect = onSelect
            current.model.onDrag = onDrag
            current.model.canRecord = canRecord
            current.model.selected = selected
            return
        }
        let picker = CaptureModePicker(model: ModePickerModel(
            selected: selected, canRecord: canRecord, onSelect: onSelect, onDrag: onDrag
        ))
        current = picker
        picker.present()
    }

    static func hide() {
        current?.tearDown()
        current = nil
        shortcut = nil
    }

    /// The bar lies over what people choose from.
    static var frame: NSRect? { current?.panel?.frame }
    static func covers(_ point: NSPoint) -> Bool { frame?.contains(point) ?? false }

    /// The shortcut used last while choosing. Nil after the menu.
    static var shortcut: KeyPath<Preferences, HotkeyCombo?>?

    /// The mode the visible bar has selected, nil when the bar is hidden.
    /// Lets hotkey handling tell "switch the live mode" from "re-trigger the
    /// mode that is already up".
    static var selectedMode: CaptureMode? { current?.model.selected }

    #if DEBUG
    static func isBar(_ window: NSWindow) -> Bool { window === current?.panel }
    #endif

    private init(model: ModePickerModel) { self.model = model }

    private func present() {
        let hosting = NSHostingView(rootView: ModePickerView(model: model))
        let size = hosting.fittingSize
        hosting.setFrameSize(size)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // The selection overlays live at .screenSaver; one above them keeps
        // the picker clickable while they cover every screen.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.contentView = hosting

        // Bottom center, where the recording bar appears next. A drag may start
        // on the bar too, so it takes no place away.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        panel.setFrameOrigin(NSPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: visible.minY + 16
        ))

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = Self.restingAlpha
        }
        self.panel = panel

        // A selection drag elsewhere on screen shouldn't have to fight the
        // picker for pixels: fade it out for the duration of any mouse-down
        // outside the panel. Drags that START on a bar segment are handled by
        // the segments' own DragGesture (an event monitor never sees them:
        // control tracking pulls those events off the queue directly).
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            if let self, event.window !== self.panel {
                setPanelAlpha(event.type == .leftMouseDown ? 0.12 : Self.restingAlpha)
            }
            return event
        }

        // Keyboard switching: the numbers jump straight to a mode, Tab cycles. The
        // key overlay window owns keyDown (Esc), so intercept before dispatch
        // and swallow only what the picker handles.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [model] event in
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                return event
            }
            // A mode that is not possible now is passed over.
            let modes = CaptureMode.allCases
            if event.keyCode == 48 { // Tab
                let index = modes.firstIndex(of: model.selected) ?? 0
                let next = (1...modes.count).map { modes[(index + $0) % modes.count] }.first(where: model.isEnabled)
                if let next { model.choose(next) }
                return nil
            }
            // A French keyboard has other signs on the number keys.
            if let digit = Int(KeyNames.latin(event)),
               (1...modes.count).contains(digit) {
                model.choose(modes[digit - 1])
                return nil
            }
            return event
        }
    }

    /// Video can be chosen again in a bar that is open.
    static func recordingEnded() { current?.model.canRecord = true }

    /// Pointer over the bar: bring it to full opacity while it's being used,
    /// back to resting translucency when left alone.
    fileprivate static func setBarHovered(_ hovered: Bool) {
        current?.setPanelAlpha(hovered ? 1 : restingAlpha)
        // Below it there is none: Captura paints a cross there.
        if hovered, NSEvent.pressedMouseButtons == 0 { NSCursor.arrow.set() }
    }

    /// A drag that started on a bar segment: fade the bar while it lives and
    /// forward each phase to the active handler.
    fileprivate static func barDrag(_ phase: SelectionDragPhase, at point: NSPoint) {
        guard let current else { return }
        if phase == .began {
            current.setPanelAlpha(0.12)
        }
        current.model.onDrag(phase, point, NSEvent.modifierFlags)
        // A completed selection tears the picker down inside onDrag; only
        // restore the bar when it survived (e.g. an aborted micro-drag).
        if phase == .ended {
            Self.current?.setPanelAlpha(restingAlpha)
        }
    }

    private func setPanelAlpha(_ alpha: CGFloat) {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = alpha
        }
    }

    private func tearDown() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        guard let panel else { return }
        self.panel = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }
}

@MainActor
private final class ModePickerModel: ObservableObject {
    @Published var selected: CaptureMode
    /// False while a recording runs: there is only one at a time.
    @Published var canRecord: Bool
    var onSelect: (CaptureMode) -> Void
    var onDrag: (SelectionDragPhase, NSPoint, NSEvent.ModifierFlags) -> Void

    init(
        selected: CaptureMode,
        canRecord: Bool,
        onSelect: @escaping (CaptureMode) -> Void,
        onDrag: @escaping (SelectionDragPhase, NSPoint, NSEvent.ModifierFlags) -> Void
    ) {
        self.selected = selected
        self.canRecord = canRecord
        self.onSelect = onSelect
        self.onDrag = onDrag
    }

    func isEnabled(_ mode: CaptureMode) -> Bool { mode != .video || canRecord }

    func choose(_ mode: CaptureMode) {
        if mode != selected, isEnabled(mode) { onSelect(mode) }
    }
}

private struct ModePickerView: View {
    @ObservedObject var model: ModePickerModel
    @Namespace private var thumbNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(CaptureMode.allCases.enumerated()), id: \.element) { index, mode in
                SegmentButton(
                    mode: mode, key: "\(index + 1)",
                    isSelected: mode == model.selected, isEnabled: model.isEnabled(mode), namespace: thumbNamespace
                ) {
                    model.choose(mode)
                }
            }
        }
        .padding(Bar.padding)
        .floatingBar()
        .animation(Design.reducesMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85), value: model.selected)
        .fixedSize()
        .onHover { CaptureModePicker.setBarHovered($0) }
    }
}

private struct SegmentButton: View {
    let mode: CaptureMode
    let key: String
    let isSelected: Bool
    let isEnabled: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false
    @State private var pressed = false
    @State private var draggingOut = false
    @State private var pressStart: NSPoint?

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: mode.icon)
                .font(.system(size: 14, weight: .medium))
                .frame(height: 17)
            Text(mode.title)
                .font(.system(size: 11, weight: .semibold))
        }
            .foregroundStyle(isSelected ? Design.graphite : .white.opacity(isEnabled ? 1 : 0.4))
            .frame(width: 62, height: Bar.control)
            .background {
                let shape = Capsule()
                if isSelected {
                    shape.fill(.white).matchedGeometryEffect(id: "thumb", in: namespace)
                } else if isEnabled, hovering || pressed {
                    shape.fill(.white.opacity(pressed ? 0.24 : 0.14))
                }
            }
            .contentShape(Rectangle())
            .hint(isEnabled ? .plain(mode.title) : "Already recording", isEnabled ? key : nil)
            .accessibilityElement()
            .accessibilityLabel(mode.title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { action() }
            .scaleEffect(pressed && !draggingOut && !Design.reducesMotion ? 0.92 : 1)
            .animation(Design.reducesMotion ? nil : .spring(response: 0.2, dampingFraction: 0.7), value: pressed)
        // Not a Button: control tracking would swallow the drag events this
        // gesture needs. Release without real movement = click (switch mode);
        // any real movement = draw an area selection immediately, anchored at
        // the press point, in one continuous motion.
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    pressed = true
                    let point = NSEvent.mouseLocation
                    if pressStart == nil { pressStart = point }
                    if draggingOut {
                        CaptureModePicker.barDrag(.moved, at: point)
                    } else if let start = pressStart,
                              hypot(point.x - start.x, point.y - start.y) > 5 {
                        draggingOut = true
                        CaptureModePicker.barDrag(.began, at: start)
                        CaptureModePicker.barDrag(.moved, at: point)
                    }
                }
                .onEnded { _ in
                    if draggingOut {
                        CaptureModePicker.barDrag(.ended, at: NSEvent.mouseLocation)
                    } else {
                        action()
                    }
                    pressed = false
                    draggingOut = false
                    pressStart = nil
                }
        )
        .onHover { inside in
            hovering = inside
        }
    }
}
