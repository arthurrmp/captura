import AppKit
import AVKit
import Combine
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
    /// What `ZoomStore` knows about this recording; nil when it has no clicks
    /// to offer, as with older ones.
    private var zoom: String?
    private var camera = ZoomCamera()
    /// The recording without the zoom. This is what plays: the zoom is only
    /// drawn over it, so switching it never interrupts anything.
    private var film: URL
    private var jobs: AnyCancellable?
    /// The file moved, changed or went away; keeps Recents in step.
    var onChange: ((URL, String?) -> Void)?

    /// `takesKeyboard` is off when nobody asked for the window right now.
    static func show(_ url: URL, zoom: String? = nil, takesKeyboard: Bool = true, onChange: @escaping (URL, String?) -> Void) {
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
            let controller = RecordingWindowController(url: url, zoom: zoom, videoSize: size)
            controller.onChange = onChange
            controllers.append(controller)
            AppPresence.opened(controller, takesKeyboard: takesKeyboard)
            if takesKeyboard { controller.showWindow(nil) } else { controller.window?.orderFrontRegardless() }
            controller.fitToVideo()
        }
    }

    private init(url: URL, zoom: String?, videoSize: CGSize) {
        self.url = url
        self.zoom = zoom
        film = url
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let factor = min(1, screen.width * 0.7 / videoSize.width, screen.height * 0.7 / videoSize.height)
        self.videoSize = CGSize(width: videoSize.width * factor, height: videoSize.height * factor)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(RecordingRoot.smallest.width, videoSize.width * factor), height: max(RecordingRoot.smallest.height, videoSize.height * factor)),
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
            zoom: { [weak self] in self?.setZoom($0) },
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
        jobs = ZoomStore.shared.$jobs.sink { [weak self] jobs in self?.follow(jobs) }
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
        // The window can be closed while a cut is made.
        guard jobs != nil else { return }
        let store = ZoomStore.shared
        let entry = zoom.flatMap { store.look($0, file: url) }
        if entry == nil, let zoom {
            store.open.remove(zoom)
            self.zoom = nil
        }
        camera = entry?.camera ?? ZoomCamera()
        model.hasZoom = entry != nil
        model.whyNoZoom = !camera.steps.isEmpty ? nil : entry?.isTooSmall == true ? "This video is too small to zoom in" : "Nothing to zoom in on here"
        model.isZoomed = !camera.steps.isEmpty && zoom.flatMap { store.jobs[$0]?.isOn } ?? entry?.isOn ?? false
        film = url
        if let zoom {
            store.open.insert(zoom)
            film = store.film(zoom, of: url)
        }
        let item = AVPlayerItem(url: film)
        playerView.player = AVPlayer(playerItem: item)
        showZoom()
        describe()
        window?.title = url.deletingPathExtension().lastPathComponent
        window?.representedURL = url
    }

    /// The line under the name: what the file is, or that it is being made.
    private func describe() {
        let url = url
        if let job = zoom.flatMap({ ZoomStore.shared.jobs[$0] }) {
            window?.subtitle = job.percent.map { "Saving \($0)%" } ?? "Saving\u{2026}"
            return
        }
        Task {
            let words = await Self.describe(url) + ", saved in \(url.deletingLastPathComponent().lastPathComponent)"
            guard self.url == url, zoom.flatMap({ ZoomStore.shared.jobs[$0] }) == nil else { return }
            window?.subtitle = words
            model.isTooLongForGIF = ((try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0) > GIFExporter.longestSeconds
        }
    }

    // MARK: - Zoom

    /// The published list arrives before it is stored.
    private func follow(_ jobs: [String: ZoomStore.Job]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let zoom else { return }
            let job = ZoomStore.shared.jobs[zoom], isSaving = job != nil
            if !isSaving, !model.isBusy {
                // It did not work: show what the file really is.
                let isOn = ZoomStore.shared.entry(zoom)?.isOn ?? model.isZoomed
                if isOn != model.isZoomed {
                    model.isZoomed = isOn
                    showZoom()
                }
            }
            if model.isSaving != isSaving { model.isSaving = isSaving }
            if !model.isBusy { describe() }
        }
    }

    private func setZoom(_ isOn: Bool) {
        guard let zoom, isOn != model.isZoomed, !camera.steps.isEmpty, !model.isTrimming, !model.isBusy else { return }
        let store = ZoomStore.shared
        guard store.jobs[zoom] != nil || store.entry(zoom)?.file.fits(url) == true else {
            return HUD.show(icon: "questionmark.folder", "The video was moved or changed", duration: 3)
        }
        model.isZoomed = isOn
        store.set(isOn, zoom, file: url)
        showZoom()
        guard isOn, let player = playerView.player, player.rate == 0 else { return }
        // Nothing would seem to happen on a picture where the zoom is not:
        // go to the next one. A moment inside a zoom only comes closer.
        let now = player.currentTime().seconds
        guard camera.view(at: now) == ZoomCamera.whole,
              let next = camera.steps.first(where: { $0.time > now && $0.view != ZoomCamera.whole }) ?? camera.steps.first else { return }
        player.seek(to: CMTime(seconds: max(0, next.time - 1), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            Task { @MainActor in player.play() }
        }
    }

    private func showZoom() {
        guard let item = playerView.player?.currentItem else { return }
        guard model.isZoomed, let zoom, let entry = ZoomStore.shared.entry(zoom) else { return item.videoComposition = nil }
        let camera = camera
        Task { [weak self] in
            let composition = try? await ZoomPreview.composition(for: item.asset, camera: camera, size: entry.size)
            if self?.model.isZoomed == true { item.videoComposition = composition }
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
        switch Self.action(event.modifierFlags, event.charactersIgnoringModifiers, isBusy: model.isBusy, isSaving: model.isSaving) {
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
    /// saving it then would give away what is being cut. While the zoom is
    /// being saved, copying waits by itself (`ZoomStore.copy`).
    static func action(_ modifiers: NSEvent.ModifierFlags, _ key: String?, isBusy: Bool, isSaving: Bool = false) -> KeyAction? {
        let action: KeyAction? = switch (modifiers.intersection([.command, .option, .control, .shift]), key?.lowercased()) {
        case (.command, "c"): .copy
        case (.command, "s"): .save
        case (.command, "t"): .trim
        case (.command, "\u{7F}"): .delete
        case (.command, "w"), (.command, "q"), ([], "\u{1B}"): .close
        default: nil
        }
        if isSaving, action == .save { return .wait }
        return isBusy && action != nil && action != .close ? .wait : action
    }

    // MARK: - Actions

    private func copyFile() {
        ZoomStore.shared.copy(url, zoom)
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
        let source = url, zoom = zoom, isZoomed = model.isZoomed, store = ZoomStore.shared
        Task {
            defer { model.isBusy = false; model.trimPercent = 0 }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            let waiting = zoom.flatMap { store.holdCopy($0) }
            do {
                if let zoom { await store.cancel(zoom) }
                // The one without the zoom is cut, and gets the zoom again. Asked
                // only now: until a moment ago it could still be the file itself.
                let film = zoom.map { store.film($0, of: source) } ?? source
                try await VideoTrimmer.trim(AVURLAsset(url: film), to: range, into: temporary) { [weak model] value in
                    let percent = Int(value * 100)
                    Task { @MainActor in if let model, model.isBusy, model.trimPercent != percent { model.trimPercent = percent } }
                }
                playerView.player = nil
                let entry = zoom.flatMap { store.entry($0) }
                // Trimming replaces the file, but the full version goes to
                // the Trash: a wrong cut must not cost the recording.
                guard await HistoryService.recycle(source) else { throw CocoaError(.fileWriteNoPermission) }
                // There, and nowhere else.
                if let zoom { store.forget(zoom); store.open.remove(zoom) }
                self.zoom = nil
                let result = source.deletingPathExtension().appendingPathExtension("mp4")
                try FileManager.default.moveItem(at: temporary, to: result)
                url = result
                if let entry {
                    let activity = entry.activity.cut(to: range.start.seconds...range.end.seconds)
                    let id = await store.add(result, activity: activity, size: entry.size, quality: RecordingQuality(rawValue: entry.quality) ?? .balanced)
                    self.zoom = id
                    if let id, isZoomed || entry.film != entry.size { store.set(isZoomed, id, file: result) }
                }
                store.goOn(waiting, result, self.zoom)
                onChange?(source, self.zoom)
                load()
                HUD.show(icon: "scissors", "Trimmed. The full version is in the Trash")
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                if FileManager.default.fileExists(atPath: source.path) {
                    // The work that was stopped for this goes on.
                    if let zoom, let entry = store.entry(zoom), entry.isOn != isZoomed { store.set(isZoomed, zoom, file: source) }
                    store.goOn(waiting, source, zoom)
                    load()
                } else { onChange?(source, nil) }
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
            if let zoom { await ZoomStore.shared.cancel(zoom) }
            guard await HistoryService.recycle(source) else {
                load()
                return HUD.show(icon: "exclamationmark.triangle", "The video could not be moved to the Trash", duration: 4)
            }
            if let zoom { ZoomStore.shared.forget(zoom) }
            onChange?(source, nil)
            HUD.show(icon: "trash", "Moved to the Trash")
            window?.close()
        }
    }

    #if DEBUG
    private static func test(_ url: URL) -> RecordingWindowController? { controllers.first { $0.url == url } }
    static func testPlayer(_ url: URL) -> AVPlayer? { test(url)?.playerView.player }
    static func testZoom(_ url: URL, _ isOn: Bool) { test(url)?.setZoom(isOn) }
    static func testTrim(_ url: URL, from start: Double, to end: Double) {
        test(url)?.applyTrim(CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600)))
    }
    #endif

    func windowWillClose(_ notification: Notification) {
        gifTask?.cancel()
        playerView.player?.pause()
        playerView.player = nil
        jobs = nil
        if let zoom {
            ZoomStore.shared.open.remove(zoom)
            ZoomStore.shared.tidy(zoom)
        }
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
    @Published var hasZoom = false
    @Published var isZoomed = false
    /// In words, when there is nothing to zoom in on.
    @Published var whyNoZoom: String?
    /// The file is being made with the zoom, or without it again.
    @Published var isSaving = false
    /// Stays at 0 when the cut needs no encoding.
    @Published var trimPercent = 0
    @Published var isTooLongForGIF = false
    @Published var gifProgress: Double?
}

private struct RecordingRoot: View {
    let playerView: AVPlayerView
    @ObservedObject var model: RecordingWindowModel
    let zoom: (Bool) -> Void
    let trim: () -> Void
    let copy: () -> Void
    let gif: () -> Void
    let save: () -> Void
    let share: (NSView?) -> Void
    let reveal: () -> Void
    let delete: () -> Void

    @State private var shareAnchor: NSView?
    private var isLocked: Bool { model.isTrimming || model.isBusy }
    /// Everything in the toolbar has to fit, Copy most of all.
    static let smallest = CGSize(width: 880, height: 420)

    var body: some View {
        Player(view: playerView).frame(minWidth: Self.smallest.width, minHeight: Self.smallest.height).toolbar { toolbar }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if model.hasZoom {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: Binding(get: { model.isZoomed }, set: { zoom($0) })) {
                    Label("Zoom", systemImage: "cursorarrow.click").labelStyle(.titleAndIcon)
                        .foregroundStyle(isLocked || model.whyNoZoom != nil ? AnyShapeStyle(.tertiary) : model.isZoomed ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                }
                // Lit, not filled: the filled one is Copy.
                .tint(.white.opacity(0.24))
                .disabled(isLocked || model.whyNoZoom != nil)
                .hint(model.whyNoZoom ?? "Zoom in on clicks")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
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
            .disabled(isLocked || model.isSaving || model.gifProgress != nil || model.isTooLongForGIF)
            .hint(model.isSaving ? Self.later : model.isTooLongForGIF ? "GIFs can be up to 1 minute. Trim first." : "Save a GIF next to the video and copy it")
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
                .disabled(isLocked || model.isSaving)
                .hint(model.isSaving ? Self.later : "Save a copy somewhere else", model.isSaving ? nil : "\u{2318}S")
            Button { share(shareAnchor) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .disabled(isLocked || model.isSaving)
                .hint(model.isSaving ? Self.later : "Share")
                .background(AnchorProvider(view: $shareAnchor))
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            CopyButton(hint: "Copy the video file", action: copy).disabled(isLocked)
        }
    }

    private static let later = "Ready when the video is saved"

    private struct Player: NSViewRepresentable {
        let view: AVPlayerView
        func makeNSView(context: Context) -> AVPlayerView { view }
        func updateNSView(_ view: AVPlayerView, context: Context) {}
    }
}
