import AppKit
import AVKit
import SwiftUI

/// Plays a finished recording and offers what people do next with it: trim,
/// copy, GIF, share. The file is already saved; closing the window keeps it.
@MainActor
final class RecordingWindowController: NSWindowController, NSWindowDelegate {
    private static var controllers: [RecordingWindowController] = []

    private var url: URL
    /// As shown when the window opens.
    private let videoSize: CGSize
    private let playerView = AVPlayerView()
    private let model = RecordingWindowModel()
    private var keyMonitor: Any?
    private var gifTask: Task<Void, Never>?
    /// The file moved, changed or went away; keeps Recents in step.
    var onChange: ((URL) -> Void)?

    /// `takesKeyboard` is off when nobody asked for the window right now.
    static func show(_ url: URL, takesKeyboard: Bool = true, onChange: @escaping (URL) -> Void) {
        if let open = controllers.first(where: { $0.url == url }) {
            open.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        Task {
            let asset = AVURLAsset(url: url)
            var size = CGSize(width: 1280, height: 800)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize), natural.width > 0 {
                size = natural
            }
            let controller = RecordingWindowController(url: url, videoSize: size)
            controller.onChange = onChange
            controllers.append(controller)
            AppPresence.opened(controller, takesKeyboard: takesKeyboard)
            if takesKeyboard { controller.showWindow(nil) } else { controller.window?.orderFrontRegardless() }
            controller.fitToVideo()
        }
    }

    private init(url: URL, videoSize: CGSize) {
        self.url = url
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let factor = min(1, screen.width * 0.7 / videoSize.width, screen.height * 0.7 / videoSize.height)
        self.videoSize = CGSize(width: videoSize.width * factor, height: videoSize.height * factor)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(760, videoSize.width * factor), height: max(420, videoSize.height * factor)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Design.hex(0x17181B)
        window.center()
        super.init(window: window)
        window.delegate = self

        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = true
        playerView.videoGravity = .resizeAspect

        let hosting = NSHostingView(rootView: RecordingRoot(
            playerView: playerView,
            model: model,
            trim: { [weak self] in self?.trim() },
            copy: { [weak self] in self?.copyFile() },
            gif: { [weak self] in self?.makeGIF() },
            save: { [weak self] in self?.saveAs() },
            share: { [weak self] anchor in self?.share(from: anchor) },
            reveal: { [weak self] in self.map { NSWorkspace.shared.activateFileViewerSelecting([$0.url]) } },
            delete: { [weak self] in self?.delete() }
        ))
        hosting.sceneBridgingOptions = [.toolbars]
        hosting.sizingOptions = .minSize
        hosting.frame = window.contentView!.bounds
        window.contentView = hosting
        load()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return handleKey(event) ? nil : event
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The toolbar takes its height from the content when it appears; give it
    /// back, so the video has no black edges.
    private func fitToVideo() {
        guard let window, videoSize.width >= window.contentLayoutRect.width - 1 else { return }
        var frame = window.frame
        let missing = videoSize.height - window.contentLayoutRect.height
        frame.origin.y -= missing / 2
        frame.size.height += missing
        window.setFrame(frame, display: true)
    }

    private func load() {
        playerView.player = AVPlayer(url: url)
        window?.title = url.deletingPathExtension().lastPathComponent
        window?.representedURL = url
        let folder = url.deletingLastPathComponent().lastPathComponent
        Task {
            window?.subtitle = (await Self.describe(url)) + ", saved in \(folder)"
            model.isTooLongForGIF = ((try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0) > GIFExporter.longestSeconds
        }
    }

    static func describe(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        var parts: [String] = []
        if let length = try? await asset.load(.duration) { parts.append(RecordingModel.clock(length.seconds.rounded())) }
        if let track = try? await asset.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize) {
            parts.append("\(Int(size.width)) \u{00D7} \(Int(size.height))")
        }
        parts.append(fileSize(url))
        return parts.joined(separator: ", ")
    }

    static func fileSize(_ url: URL) -> String {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard !model.isTrimming, model.gifProgress == nil else { return false }
        switch Self.action(event.modifierFlags, event.charactersIgnoringModifiers, isBusy: model.isBusy) {
        case .copy: copyFile()
        case .save: saveAs()
        case .trim: trim()
        case .delete: delete()
        case .close: window?.close()
        case .wait: break
        case nil: return false
        }
        return true
    }

    enum KeyAction { case copy, save, trim, delete, close, wait }

    /// While a cut is being made the file is still the uncut one: sending or
    /// saving it then would give away what is being cut.
    static func action(_ modifiers: NSEvent.ModifierFlags, _ key: String?, isBusy: Bool) -> KeyAction? {
        let action: KeyAction? = switch (modifiers.intersection([.command, .option, .control, .shift]), key?.lowercased()) {
        case (.command, "c"): .copy
        case (.command, "s"): .save
        case (.command, "t"): .trim
        case (.command, "\u{7F}"): .delete
        case (.command, "w"), (.command, "q"), ([], "\u{1B}"): .close
        default: nil
        }
        return isBusy && action != nil && action != .close ? .wait : action
    }

    // MARK: - Actions

    private func copyFile() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
        HUD.show(icon: "doc.on.doc.fill", "Video copied, paste it anywhere")
    }

    private func trim() {
        guard playerView.canBeginTrimming else { return }
        model.isTrimming = true
        playerView.beginTrimming { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.isTrimming = false
                guard result == .okButton, let item = self.playerView.player?.currentItem else { return }
                let start = item.reversePlaybackEndTime.isNumeric ? item.reversePlaybackEndTime : .zero
                let end = item.forwardPlaybackEndTime.isNumeric ? item.forwardPlaybackEndTime : item.duration
                self.applyTrim(CMTimeRange(start: start, end: end))
            }
        }
    }

    private func applyTrim(_ range: CMTimeRange) {
        guard range.duration.seconds > 0.1 else { return }
        model.isBusy = true
        let source = url
        Task {
            defer { model.isBusy = false; model.trimPercent = 0 }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            do {
                try await VideoTrimmer.trim(AVURLAsset(url: source), to: range, into: temporary) { [weak model] value in
                    let percent = Int(value * 100)
                    Task { @MainActor in if let model, model.isBusy, model.trimPercent != percent { model.trimPercent = percent } }
                }
                playerView.player = nil
                // Trimming replaces the file, but the full version goes to
                // the Trash: a wrong cut must not cost the recording.
                try await NSWorkspace.shared.recycle([source])
                let result = source.deletingPathExtension().appendingPathExtension("mp4")
                try FileManager.default.moveItem(at: temporary, to: result)
                url = result
                onChange?(source)
                load()
                HUD.show(icon: "scissors", "Trimmed. The full version is in the Trash")
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                if FileManager.default.fileExists(atPath: source.path) { load() } else { onChange?(source) }
                HUD.show(icon: "exclamationmark.triangle", "Trimming failed: \(error.localizedDescription)", duration: 4)
            }
        }
    }

    private func makeGIF() {
        guard gifTask == nil else { return }
        let source = url
        gifTask = Task {
            defer { gifTask = nil; model.gifProgress = nil }
            let asset = AVURLAsset(url: source)
            let length = (try? await asset.load(.duration))?.seconds ?? 0
            guard length <= GIFExporter.longestSeconds else {
                HUD.show(icon: "scissors", "GIFs can be up to 1 minute. Trim the video first", duration: 3.5)
                return
            }
            model.gifProgress = 0
            do {
                let name = source.deletingPathExtension().lastPathComponent
                let result = try await GIFExporter.export(asset, named: name, in: source.deletingLastPathComponent()) { [weak model] value in
                    Task { @MainActor in if model?.gifProgress != nil { model?.gifProgress = value } }
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([result as NSURL])
                HUD.show(icon: "photo.stack", "GIF saved and copied (\(Self.fileSize(result)))", duration: 3)
            } catch {
                guard !(error is CancellationError) else { return }
                HUD.show(icon: "exclamationmark.triangle", "The GIF could not be made", duration: 3)
            }
        }
    }

    private func saveAs() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.directoryURL = url.deletingLastPathComponent()
        let source = url
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                try Self.copy(source, to: destination)
                HUD.show(icon: "checkmark.circle.fill", "Saved \(destination.lastPathComponent)")
            } catch {
                HUD.show(icon: "exclamationmark.triangle", error.localizedDescription, duration: 4)
            }
        }
    }

    /// Copies first and replaces after, so a failed copy never costs the file
    /// that was there. Saving onto itself, also under another spelling of the
    /// same path, does nothing.
    static func copy(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        func identity(_ url: URL) -> NSObject? {
            (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject
        }
        if let from = identity(source), from == identity(destination) { return }
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(destination.lastPathComponent)
        try manager.copyItem(at: source, to: temporary)
        _ = try manager.replaceItemAt(destination, withItemAt: temporary)
    }

    private func share(from anchor: NSView?) {
        guard let view = anchor ?? window?.contentView else { return }
        NSSharingServicePicker(items: [url]).show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }

    private func delete() {
        playerView.player = nil
        let source = url
        Task {
            do {
                try await NSWorkspace.shared.recycle([source])
                onChange?(source)
                HUD.show(icon: "trash", "Moved to the Trash")
                window?.close()
            } catch {
                load()
                HUD.show(icon: "exclamationmark.triangle", error.localizedDescription, duration: 4)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        gifTask?.cancel()
        playerView.player?.pause()
        playerView.player = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        AppPresence.closed(self)
        // Not inside AppKit's own close: this may be the last reference.
        DispatchQueue.main.async { Self.controllers.removeAll { $0 === self } }
    }
}

@MainActor
private final class RecordingWindowModel: ObservableObject {
    @Published var isTrimming = false
    @Published var isBusy = false
    /// Stays at 0 when the cut needs no encoding.
    @Published var trimPercent = 0
    @Published var isTooLongForGIF = false
    @Published var gifProgress: Double?
}

private struct RecordingRoot: View {
    let playerView: AVPlayerView
    @ObservedObject var model: RecordingWindowModel
    let trim: () -> Void
    let copy: () -> Void
    let gif: () -> Void
    let save: () -> Void
    let share: (NSView?) -> Void
    let reveal: () -> Void
    let delete: () -> Void

    @State private var shareAnchor: NSView?
    private var isLocked: Bool { model.isTrimming || model.isBusy }

    var body: some View {
        Player(view: playerView).frame(minWidth: 760, minHeight: 420).toolbar { toolbar }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            // Words, because nobody expects these two behind an icon.
            Button(action: trim) {
                Label(!model.isBusy ? "Trim" : model.trimPercent > 0 ? "Trimming \(model.trimPercent)%" : "Trimming\u{2026}", systemImage: "scissors")
                    .labelStyle(.titleAndIcon)
                    .monospacedDigit()
            }
            .disabled(isLocked)
            .hint("Cut the start and the end", "\u{2318}T")
            Button(action: gif) {
                Label(model.gifProgress.map { "GIF \(Int($0 * 100))%" } ?? "Make GIF", systemImage: "photo.stack")
                    .labelStyle(.titleAndIcon)
                    .monospacedDigit()
            }
            .disabled(isLocked || model.gifProgress != nil || model.isTooLongForGIF)
            .hint(model.isTooLongForGIF ? "GIFs can be up to 1 minute. Trim first." : "Save a GIF next to the video and copy it")
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: delete) { Label("Move to the Trash", systemImage: "trash") }
                .disabled(isLocked)
                .hint("Move to the Trash", "\u{2318}\u{232B}")
            Button(action: reveal) { Label("Show in Finder", systemImage: "folder") }
                .disabled(isLocked)
                .hint("Show in Finder")
            Button(action: save) { Label("Save a copy\u{2026}", systemImage: "square.and.arrow.down") }
                .disabled(isLocked)
                .hint("Save a copy somewhere else", "\u{2318}S")
            Button { share(shareAnchor) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .disabled(isLocked)
                .hint("Share")
                .background(AnchorProvider(view: $shareAnchor))
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            CopyButton(hint: "Copy the video file", action: copy).disabled(isLocked)
        }
    }

    private struct Player: NSViewRepresentable {
        let view: AVPlayerView
        func makeNSView(context: Context) -> AVPlayerView { view }
        func updateNSView(_ view: AVPlayerView, context: Context) {}
    }
}
