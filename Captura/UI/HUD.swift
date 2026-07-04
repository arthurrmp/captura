import AppKit
import SwiftUI

/// Small floating confirmation pill (non-activating, click-through) shown at
/// the bottom-center of the screen the cursor is on. Used for feedback outside
/// the editor: color picked, text copied, capture auto-saved.
@MainActor
enum HUD {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    static func show(icon: String, _ message: String, swatch: NSColor? = nil, duration: TimeInterval = 1.8) {
        dismissTask?.cancel()
        panel?.orderOut(nil)

        let content = HUDView(icon: icon, message: message, swatch: swatch.map(Color.init(nsColor:)))
        let hosting = NSHostingView(rootView: content)
        hosting.setFrameSize(hosting.fittingSize)

        let newPanel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.ignoresMouseEvents = true
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.isReleasedWhenClosed = false
        newPanel.contentView = hosting

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        newPanel.setFrameOrigin(NSPoint(
            x: visible.midX - hosting.fittingSize.width / 2,
            y: visible.minY + 110
        ))

        newPanel.alphaValue = 0
        newPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            newPanel.animator().alphaValue = 1
        }

        panel = newPanel
        dismissTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                newPanel.animator().alphaValue = 0
            }, completionHandler: {
                newPanel.orderOut(nil)
                if panel === newPanel { panel = nil }
            })
        }
    }
}

private struct HUDView: View {
    let icon: String
    let message: String
    var swatch: Color?

    var body: some View {
        HStack(spacing: 8) {
            if let swatch {
                RoundedRectangle(cornerRadius: 5)
                    .fill(swatch)
                    .frame(width: 18, height: 18)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.3), lineWidth: 1))
            } else {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(message)
                .font(.system(size: 13, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .fixedSize()
    }
}

// MARK: - Capture countdown

/// Fullscreen-independent countdown bubble for timed captures.
/// Click it to cancel; fires `onFire` when it reaches zero.
@MainActor
final class CountdownHUD {
    private static var current: CountdownHUD?

    private var panel: NSPanel?
    private var timer: Timer?
    private var remaining: Int
    private let onFire: () -> Void

    static func start(seconds: Int, onFire: @escaping () -> Void) {
        cancel()
        let hud = CountdownHUD(seconds: seconds, onFire: onFire)
        current = hud
        hud.show()
    }

    static func cancel() {
        current?.tearDown()
        current = nil
    }

    static var isRunning: Bool { current != nil }

    private init(seconds: Int, onFire: @escaping () -> Void) {
        self.remaining = seconds
        self.onFire = onFire
    }

    private func show() {
        let hosting = NSHostingView(rootView: CountdownView(seconds: remaining, onCancel: {
            Self.cancel()
            HUD.show(icon: "xmark.circle", "Capture Canceled")
        }))
        hosting.setFrameSize(hosting.fittingSize)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - hosting.fittingSize.width / 2,
            y: visible.minY + 110
        ))
        panel.orderFrontRegardless()
        self.panel = panel

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        remaining -= 1
        if remaining <= 0 {
            let fire = onFire
            tearDown()
            Self.current = nil
            // Give the panel a beat to disappear before capturing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: fire)
            return
        }
        panel?.contentView = NSHostingView(rootView: CountdownView(seconds: remaining, onCancel: {
            Self.cancel()
            HUD.show(icon: "xmark.circle", "Capture Canceled")
        }))
    }

    private func tearDown() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct CountdownView: View {
    let seconds: Int
    let onCancel: () -> Void

    var body: some View {
        Button(action: onCancel) {
            HStack(spacing: 10) {
                Text("\(seconds)")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .frame(width: 34)
                Text("Click to cancel")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .fixedSize()
        }
        .buttonStyle(.plain)
    }
}
