import AppKit
import SwiftUI

extension View {
    /// The hint of a control: its name, and the key that does the same. Looks
    /// the same everywhere, also in the window toolbar and while another app
    /// is active.
    /// `onPoint` is for who shows the name somewhere else.
    func hint(_ text: LocalizedStringResource, _ keys: String? = nil, onPoint: ((Bool) -> Void)? = nil) -> some View {
        background(HintArea(text: String(localized: text), keys: keys, onPoint: onPoint))
    }
}

private struct HintArea: NSViewRepresentable {
    let text: String
    let keys: String?
    let onPoint: ((Bool) -> Void)?

    func makeNSView(context: Context) -> HintView { HintView() }
    func updateNSView(_ view: HintView, context: Context) {
        view.text = text
        view.keys = keys
        view.onPoint = onPoint
    }
}

/// Notices the pointer behind a control. It never takes a click.
final class HintView: NSView {
    var text = ""
    var keys: String?
    var onPoint: ((Bool) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        // A normal window may be behind another app's; bars float on top.
        guard let window, NSApp.isActive || window.level > .normal else { return }
        if let onPoint { onPoint(true) } else { HintPanel.shared.enter(self) }
    }

    override func mouseExited(with event: NSEvent) {
        if let onPoint { onPoint(false) } else { HintPanel.shared.leave(self) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window { HintPanel.shared.leave(self) }
    }
}

/// One small window for all hints, because a toolbar would cut off anything
/// drawn outside its buttons.
@MainActor
final class HintPanel {
    static let shared = HintPanel()

    private weak var owner: HintView?
    private var panel: NSPanel?
    private var pending: Task<Void, Never>?
    private var monitor: Any?
    private var lastSeen = Date.distantPast
    /// Room for the shadow.
    private let room: CGFloat = 10

    var isVisible: Bool { panel != nil }

    fileprivate func enter(_ view: HintView) {
        hide()
        owner = view
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.hide()
            return event
        }
        // Moving along a bar: the next hint comes at once.
        let delay = Date().timeIntervalSince(lastSeen) < 0.4 ? 0.05 : 0.6
        pending = Task { [weak self, weak view] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let view else { return }
            show(view)
        }
    }

    fileprivate func leave(_ view: HintView) {
        if owner === view { hide() }
    }

    func hide() {
        pending?.cancel()
        pending = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        owner = nil
        guard let panel else { return }
        self.panel = nil
        lastSeen = Date()
        panel.orderOut(nil)
    }

    func show(_ view: HintView) {
        guard let window = view.window, window.isVisible, !view.text.isEmpty else { return }
        let hosting = NSHostingView(rootView: HintLabel(text: view.text, keys: view.keys).padding(room))
        hosting.setFrameSize(hosting.fittingSize)
        let size = hosting.fittingSize
        let control = window.convertToScreen(view.convert(view.bounds, to: nil))

        // Above the control, but below it for a toolbar and at the top of the
        // screen.
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        let gap: CGFloat = 10
        var y = control.maxY + gap - room
        let isToolbar = window.styleMask.contains(.titled) && window.frame.maxY - control.midY < 52
        if isToolbar || y + size.height > screen.maxY { y = control.minY - gap - size.height + room }
        let x = min(max(control.midX - size.width / 2, screen.minX), screen.maxX - size.width)

        let panel = NSPanel(
            contentRect: NSRect(origin: NSPoint(x: x, y: y), size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.level = NSWindow.Level(window.level.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = hosting
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
        self.panel = panel
    }
}

private struct HintLabel: View {
    let text: String
    let keys: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
            if let keys {
                Text(keys)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle.small.fill(.white.opacity(0.16)))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, keys == nil ? 10 : 6)
        .frame(height: 26)
        .background(Capsule().fill(Design.graphite))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .fixedSize()
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
    }
}
