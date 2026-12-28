import AppKit
import SwiftUI

/// Small floating confirmation pill (non-activating, click-through) shown at
/// the bottom-center of the screen the cursor is on. Used for feedback outside
/// the editor: color picked, text copied, capture auto-saved.
@MainActor
enum HUD {
    private static var panel: NSPanel?
    private static var dismissTask: Task<Void, Never>?
    /// The last message, for tests.
    private(set) static var message = ""

    /// `untilSeen` keeps the message until the pointer moves after its time
    /// is up: for news that somebody who is away must not miss.
    static func show(icon: String, _ message: LocalizedStringResource, swatch: NSColor? = nil, duration: TimeInterval = 1.8, untilSeen: Bool = false) {
        dismissTask?.cancel()
        let message = String(localized: message)
        self.message = message
        // For VoiceOver: the message is only drawn.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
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
        // Above the selection, which can show a still of the screen.
        newPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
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
            if untilSeen { await screenIsBack() }
            let pointer = NSEvent.mouseLocation
            try? await Task.sleep(for: .seconds(duration))
            if untilSeen, !Task.isCancelled, NSEvent.mouseLocation == pointer {
                await pointerMoves()
                // The first move only wakes the display.
                try? await Task.sleep(for: .seconds(2))
            }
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

extension HUD {
    /// Locked or dark: nobody can read anything. Tests have their own.
    static var isAway: () -> Bool = {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool == true || CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }
    static let unlocked = Notification.Name("com.apple.screenIsUnlocked")

    private static func screenIsBack() async {
        let everywhere = DistributedNotificationCenter.default(), workspace = NSWorkspace.shared.notificationCenter
        while isAway(), !Task.isCancelled {
            var watchers: [(NotificationCenter, NSObjectProtocol)] = []
            let changes = AsyncStream<Void> { changed in
                for (center, name) in [(everywhere, unlocked), (workspace, NSWorkspace.screensDidWakeNotification), (workspace, NSWorkspace.sessionDidBecomeActiveNotification)] {
                    watchers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in changed.yield() }))
                }
            }
            for await _ in changes { break }
            watchers.forEach { $0.0.removeObserver($0.1) }
        }
    }

    /// Waits for the next move, without looking again and again.
    private static func pointerMoves() async {
        var monitors: [Any] = []
        let moves = AsyncStream<Void> { moved in
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged]
            if let everywhere = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in moved.yield() }) { monitors.append(everywhere) }
            if let here = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { moved.yield(); return $0 }) { monitors.append(here) }
        }
        for await _ in moves { break }
        monitors.forEach(NSEvent.removeMonitor)
    }
}

struct HUDView: View {
    let icon: String
    let message: String
    var swatch: Color?

    var body: some View {
        HStack(spacing: 8) {
            if let swatch {
                RoundedRectangle.small
                    .fill(swatch)
                    .frame(width: 18, height: 18)
                    .overlay(RoundedRectangle.small.strokeBorder(.white.opacity(0.3), lineWidth: 1))
            } else {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
            }
            Text(message)
                .font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 17)
        .frame(height: 40)
        .floatingBar()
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
            HUD.show(icon: "xmark.circle", "Canceled")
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
            HUD.show(icon: "xmark.circle", "Canceled")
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
                    .font(.system(size: 26, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 34)
                Text("Click to cancel")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: 52)
            .floatingBar()
            .fixedSize()
        }
        .buttonStyle(.plain)
    }
}
