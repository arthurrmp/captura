import AppKit
import SwiftUI

final class EditorWindowController: NSWindowController {
    private let canvasView: EditorCanvasView
    private let ocrService: OCRService
    private let preferences: Preferences
    private var hostingView: NSHostingView<EditorRootView>?

    private static var controllers: [EditorWindowController] = []

    init(image: NSImage, ocrService: OCRService, preferences: Preferences) {
        self.ocrService = ocrService
        self.preferences = preferences
        self.canvasView = EditorCanvasView(image: image)

        let windowSize = Self.windowSize(for: image.size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 520)

        super.init(window: window)

        Self.controllers.append(self)
        window.delegate = self
        setupUI()

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        if preferences.copyToClipboardAfterCapture {
            copyToClipboard()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func windowSize(for imageSize: CGSize) -> CGSize {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let maxW = screen.width * 0.85
        let maxH = screen.height * 0.85
        let chromeHorizontal: CGFloat = 80 // sidebar column
        let chromeVertical: CGFloat = 80 // titlebar + toolbar

        var w = imageSize.width + chromeHorizontal
        var h = imageSize.height + chromeVertical

        if w > maxW {
            let scale = maxW / w
            w = maxW
            h = imageSize.height * scale + chromeVertical
        }
        if h > maxH {
            let scale = (maxH - chromeVertical) / (h - chromeVertical)
            w *= scale
            h = maxH
        }

        return CGSize(width: max(w, 760), height: max(h, 520))
    }

    private func setupUI() {
        guard let window else { return }

        let rootView = EditorRootView(
            canvasView: canvasView,
            onToolSelected: { [weak self] tool in
                self?.canvasView.mode = .tool(tool)
            },
            onSelectMode: { [weak self] in
                self?.canvasView.mode = .select
            },
            onColorChanged: { [weak self] color in
                self?.canvasView.currentColor = color
            },
            onStrokeChanged: { [weak self] width in
                self?.canvasView.currentStrokeWidth = width
            },
            onUndo: { [weak self] in self?.canvasView.performUndo() },
            onRedo: { [weak self] in self?.canvasView.performRedo() },
            onCopy: { [weak self] in self?.copyToClipboard() },
            onSave: { [weak self] in self?.saveToFile() },
            onShare: { [weak self] in self?.share() },
            onOCR: { [weak self] in self?.performOCR() }
        )

        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = window.contentView!.bounds
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        hostingView = hosting
    }

    // MARK: - Actions

    func copyToClipboard() {
        let image = canvasView.renderFinalImage()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    func saveToFile() {
        let panel = NSSavePanel()
        let format = preferences.imageFormat
        panel.allowedContentTypes = format == .png ? [.png] : [.jpeg]
        panel.nameFieldStringValue = "Captura-\(Self.timestamp()).\(format.rawValue)"
        panel.directoryURL = preferences.saveDirectory

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let image = canvasView.renderFinalImage()
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return }

        let data: Data?
        switch format {
        case .png:
            data = bitmap.representation(using: .png, properties: [:])
        case .jpg:
            data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        }

        if let data {
            try? data.write(to: url)
        }
    }

    func share() {
        let image = canvasView.renderFinalImage()
        let picker = NSSharingServicePicker(items: [image])
        if let contentView = window?.contentView {
            picker.show(relativeTo: contentView.bounds, of: contentView, preferredEdge: .minY)
        }
    }

    func performOCR() {
        Task {
            let text = await ocrService.recognizeAllText(in: canvasView.image)
            await MainActor.run {
                if text.isEmpty { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)

                let alert = NSAlert()
                alert.messageText = "OCR Complete"
                alert.informativeText = "Recognized text copied to clipboard (\(text.count) characters)"
                alert.runModal()
            }
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}

extension EditorWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        Self.controllers.removeAll { $0 === self }
        if Self.controllers.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
