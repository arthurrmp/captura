import AppKit
import ScreenCaptureKit

final class WindowPickerOverlay {
    private var windows: [NSWindow] = []
    private let completion: (CGWindowID?) -> Void
    private var windowInfos: [WindowInfo] = []

    struct WindowInfo {
        let windowID: CGWindowID
        let frame: CGRect
        let title: String
        let appName: String
    }

    init(completion: @escaping (CGWindowID?) -> Void) {
        self.completion = completion
    }

    func beginSelection() {
        Task {
            await loadWindows()
            await MainActor.run { showOverlay() }
        }
    }

    private func loadWindows() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)

            // SCShareableContent's window order is unspecified; CGWindowList
            // is front-to-back. Rank by it so hover always picks the TOPMOST
            // window under the pointer, and drop non-normal layers.
            let ordered = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
            var rank: [CGWindowID: Int] = [:]
            for (index, info) in ordered.enumerated() {
                guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                      (info[kCGWindowLayer as String] as? Int) == 0 else { continue }
                rank[id] = index
            }

            let own = Bundle.main.bundleIdentifier
            windowInfos = content.windows
                .filter { $0.frame.width > 50 && $0.frame.height > 50 }
                .filter { rank[$0.windowID] != nil }
                .filter { $0.owningApplication?.bundleIdentifier != own }
                .map { WindowInfo(
                    windowID: $0.windowID,
                    frame: $0.frame,
                    title: $0.title ?? "",
                    appName: $0.owningApplication?.applicationName ?? ""
                )}
                .sorted { (rank[$0.windowID] ?? .max) < (rank[$1.windowID] ?? .max) }
        } catch {
            print("Failed to load windows: \(error)")
        }
    }

    private func showOverlay() {
        for screen in NSScreen.screens {
            let window = KeyableOverlayWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = false
            window.acceptsMouseMovedEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = WindowPickerView(frame: screen.frame, windowInfos: windowInfos, screen: screen)
            view.onSelect = { [weak self] windowID in
                self?.completion(windowID)
            }
            view.onCancel = { [weak self] in
                self?.completion(nil)
            }
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }
        NSCursor.pointingHand.push()
    }

    func close() {
        NSCursor.pop()
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
    }
}

private final class WindowPickerView: NSView {
    var onSelect: ((CGWindowID) -> Void)?
    var onCancel: (() -> Void)?

    private let windowInfos: [WindowPickerOverlay.WindowInfo]
    private let screen: NSScreen
    private var hoveredWindow: WindowPickerOverlay.WindowInfo?

    /// Height of the global Cocoa coordinate space (primary screen's top edge),
    /// used to flip between Cocoa (bottom-left) and CG/SCK (top-left) coordinates.
    private var primaryMaxY: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    override var acceptsFirstResponder: Bool { true }

    init(frame: NSRect, windowInfos: [WindowPickerOverlay.WindowInfo], screen: NSScreen) {
        self.windowInfos = windowInfos
        self.screen = screen
        super.init(frame: frame)

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.3).setFill()
        bounds.fill()

        if let hovered = hoveredWindow {
            // SCWindow frames are CG-global (top-left origin); map into this
            // overlay's local Cocoa space.
            let globalCocoaBottom = primaryMaxY - (hovered.frame.origin.y + hovered.frame.height)
            let windowRect = NSRect(
                x: hovered.frame.origin.x - screen.frame.origin.x,
                y: globalCocoaBottom - screen.frame.origin.y,
                width: hovered.frame.width,
                height: hovered.frame.height
            )

            // Trace the window's actual shape: macOS windows have rounded
            // corners, a square highlight ring reads as misaligned.
            let cornerRadius: CGFloat = 16
            let shape = NSBezierPath(roundedRect: windowRect, xRadius: cornerRadius, yRadius: cornerRadius)
            NSColor.white.withAlphaComponent(0.15).setFill()
            shape.fill()

            NSColor.controlAccentColor.setStroke()
            shape.lineWidth = 2
            shape.stroke()

            let text = hovered.appName.isEmpty ? hovered.title : hovered.appName
            if !text.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]
                let size = (text as NSString).size(withAttributes: attrs)
                let labelRect = NSRect(
                    x: windowRect.midX - size.width / 2 - 8,
                    y: windowRect.midY - size.height / 2 - 4,
                    width: size.width + 16,
                    height: size.height + 8
                )
                let bg = NSBezierPath(roundedRect: labelRect, xRadius: 6, yRadius: 6)
                NSColor.black.withAlphaComponent(0.8).setFill()
                bg.fill()
                (text as NSString).draw(
                    at: NSPoint(x: labelRect.origin.x + 8, y: labelRect.origin.y + 4),
                    withAttributes: attrs
                )
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        // Non-activating overlay: Captura stays inactive, so cursor rects
        // aren't honored; re-assert the cursor on every move.
        NSCursor.pointingHand.set()
        let point = convert(event.locationInWindow, from: nil)
        // Local Cocoa point → CG-global (top-left origin) to match SCWindow frames.
        let screenPoint = NSPoint(
            x: point.x + screen.frame.origin.x,
            y: primaryMaxY - (point.y + screen.frame.origin.y)
        )

        hoveredWindow = windowInfos.first { info in
            info.frame.contains(screenPoint)
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if let hovered = hoveredWindow {
            onSelect?(hovered.windowID)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        }
    }
}
