import AppKit
import AVKit
import Combine
import SwiftUI

/// A finished recording, with everything that people do next with it: the zoom,
/// cut, crop, draw, copy, GIF, share. There is one screen for all of it, as for a
/// picture. The file is already saved; closing the window keeps it.
///
/// The player of macOS is only there for a video that cannot be changed.
@MainActor
final class RecordingWindowController: NSWindowController, NSWindowDelegate {
    private static var controllers: [RecordingWindowController] = []
    private static var isQuitting = false

    private var url: URL
    private let playerView = AVPlayerView()
    /// What the window shows, until it is in there.
    private var hosting: NSView?
    private let model = RecordingWindowModel()
    private var keyMonitor: Any?
    private var gifTask: Task<Void, Never>?
    /// What `ZoomStore` knows about this recording. Nil when it cannot be changed.
    private var zoom: String?
    private let preferences: Preferences
    /// How the video was when the window opened: as the window reads it, and as it
    /// is written down.
    private var opened: (look: VideoLook, wanted: VideoLook)?
    /// Somebody wants the file, and it is still being made.
    private var waiting: Task<Void, Never>?
    private var isCopying = false
    private var jobs: AnyCancellable?
    /// The file moved, changed or went away; keeps Recents in step.
    var onChange: ((URL, String?) -> Void)?
    /// The window closed, and the file is still being made.
    var onLeave: ((URL, String) -> Void)?
    private var early: Task<Void, Never>?
    private var playedFilm: URL?

    /// `takesKeyboard` is off when nobody asked for the window right now.
    static func show(
        _ url: URL, zoom: String? = nil, preferences: Preferences, takesKeyboard: Bool = true,
        onLeave: @escaping (URL, String) -> Void = { _, _ in }, onChange: @escaping (URL, String?) -> Void
    ) {
        func isOpen() -> Bool {
            guard let open = controllers.first(where: { $0.url == url }) else { return false }
            guard let window = open.window, window.isVisible || window.isMiniaturized else { return true }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        guard !isOpen() else { return }
        Task {
            let asset = AVURLAsset(url: url)
            var size = CGSize(width: 1280, height: 800)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize), natural.width > 0 {
                size = natural
            }
            // Asked for twice: two windows would undo each other's work.
            guard !isOpen() else { return }
            let controller = RecordingWindowController(url: url, zoom: zoom, videoSize: size, preferences: preferences)
            controller.onChange = onChange
            controller.onLeave = onLeave
            controllers.append(controller)
            await controller.prepare()
            // Captura quit meanwhile.
            guard controllers.contains(where: { $0 === controller }) else { return }
            AppPresence.opened(controller, takesKeyboard: takesKeyboard)
            if takesKeyboard { controller.showWindow(nil) } else { controller.window?.orderFrontRegardless() }
        }
    }

    /// The toolbar, the canvas and the window itself take a while each. With a rest
    /// in between, nothing else stands still for long.
    private func prepare() async {
        func rest() async { try? await Task.sleep(for: .milliseconds(1)) }
        await rest()
        window?.contentView = hosting
        hosting = nil
        await rest()
        await open()
        await rest()
        window?.layoutIfNeeded()
        await rest()
    }

    /// Its recording goes to the Trash.
    static func leave(_ url: URL) {
        guard let open = controllers.first(where: { $0.url == url }) else { return }
        open.endEditing(makesFile: false)
        open.window?.close()
    }

    /// Quitting closes no windows. What somebody is drawing is kept.
    static func closeAll() {
        isQuitting = true
        controllers.forEach { $0.window?.close() }
    }

    /// How large a video is shown at first.
    private static func shown(_ size: CGSize) -> CGSize {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let factor = min(1, screen.width * 0.7 / size.width, screen.height * 0.7 / size.height)
        return CGSize(width: size.width * factor, height: size.height * factor)
    }

    private init(url: URL, zoom: String?, videoSize: CGSize, preferences: Preferences) {
        self.url = url
        self.zoom = zoom
        self.preferences = preferences
        // The film with air around it, and the time line and the tools below.
        let shown = Self.shown(videoSize), air = 2 * ScrollRange.air
        let window = NSWindow(
            contentRect: NSRect(
                x: 0, y: 0, width: max(RecordingRoot.smallest.width, shown.width + air), height: max(RecordingRoot.smallest.height, shown.height + air + RecordingEditorView.bars)
            ),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Design.hex(0x17181B)
        window.title = url.deletingPathExtension().lastPathComponent
        window.center()
        super.init(window: window)
        window.delegate = self

        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = true
        playerView.videoGravity = .resizeAspect

        let hosting = NSHostingView(rootView: RecordingRoot(
            playerView: playerView,
            model: model,
            copy: { [weak self] in self?.copyFile() },
            gif: { [weak self] in self?.whenReady { self?.makeGIF() } },
            save: { [weak self] in self?.whenReady { self?.saveAs() } },
            share: { [weak self] anchor in self?.whenReady { self?.share(from: anchor) } },
            reveal: { [weak self] in self?.whenReady { if let self { NSWorkspace.shared.activateFileViewerSelecting([self.url]) } } },
            delete: { [weak self] in self?.delete() }
        ))
        hosting.sceneBridgingOptions = [.toolbars]
        hosting.sizingOptions = .minSize
        hosting.frame = window.contentView!.bounds
        self.hosting = hosting
        nameFile()
        jobs = ZoomStore.shared.$jobs.sink { [weak self] jobs in self?.follow(jobs) }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return handleKey(event) ? nil : event
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func nameFile() {
        window?.title = url.deletingPathExtension().lastPathComponent
        model.name = String(localized: "\(url.deletingPathExtension().lastPathComponent), in \(url.deletingLastPathComponent().folderName)")
    }

    // MARK: - Opening

    /// Puts the tools over the film. Where that is not possible, the finished file
    /// is in the player.
    private func open() async {
        if await !openEditor(), jobs != nil {
            playerView.player = AVPlayer(url: url)
            window?.representedURL = url
            let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            model.isTooLongForGIF = seconds > GIFExporter.longestSeconds
        }
    }

    private func openEditor() async -> Bool {
        let store = ZoomStore.shared
        // An older recording, or one that another app changed: nothing is known yet.
        if zoom.flatMap({ store.look($0, file: url) }) == nil {
            zoom = await store.adopt(url)
            if let zoom { onChange?(url, zoom) }
        }
        guard jobs != nil, let zoom else { return false }
        store.open.insert(zoom)
        // Work that did not succeed before: somebody wants this video now.
        store.tryAgain(zoom, url)
        // Its film can move while the file is made.
        for _ in 0..<3 {
            guard let entry = store.look(zoom, file: url) else { return false }
            let film = store.film(zoom, of: url), player = AVPlayer(playerItem: AVPlayerItem(url: ownFilm(film)))
            guard let track = try? await player.currentItem?.asset.loadTracks(withMediaType: .video).first,
                  let size = try? await track.load(.naturalSize), let asset = player.currentItem?.asset else { return false }
            let sounds = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            for one in [track] + sounds { _ = try? await one.load(.timeRange) }
            guard jobs != nil else { return false }
            // Covers would be beside what they hide on a film of another size.
            guard size == entry.film, store.film(zoom, of: url) == film else { continue }
            var shown = RecordingEditor.Film(asset: asset, picture: track, sounds: sounds)
            if let file = store.face(zoom), let face = try? await ZoomStore.track(file), let both = try? VideoTime.film.asset(picture: track, sounds: sounds, face: face.track).asset {
                (shown.asset, shown.face, shown.sources) = (both, face.track, [asset, face.asset])
                player.replaceCurrentItem(with: AVPlayerItem(asset: both))
            }
            guard jobs != nil else { return false }
            begin(RecordingEditor(entry, entry.wanted, film: shown, player: player, preferences: preferences), zoom)
            return true
        }
        return false
    }

    /// The file is made while somebody edits, and the film can be moved or replaced
    /// then. The player gets a copy of its own, which takes no room on the same disk.
    private func ownFilm(_ film: URL) -> URL {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("captura-film-\(UUID().uuidString).mp4")
        func disk(_ url: URL) -> NSObject? { (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
        guard let here = disk(film), here == disk(copy.deletingLastPathComponent()), (try? FileManager.default.copyItem(at: film, to: copy)) != nil else { return film }
        dropFilm()
        // It has the date of the film, and what is old is tidied away.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
        playedFilm = copy
        return copy
    }

    private func dropFilm() {
        if let playedFilm { try? FileManager.default.removeItem(at: playedFilm) }
        playedFilm = nil
    }

    /// Makes the file as soon as the hand rests, so that Copy finds it ready.
    private func makeSoon(_ id: String) {
        early?.cancel()
        // On another disk the player has no film of its own.
        guard playedFilm != nil else { return }
        early = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, waiting == nil, let editor = model.editor, !ZoomStore.shared.failed.contains(id) else { return }
            makeFile(wish(editor.look, isTaken: false), id)
        }
    }

    /// What to write down for what the window shows. Somebody who only looked has
    /// changed nothing, also when the window reads it a little differently.
    private func wish(_ look: VideoLook, isTaken: Bool) -> VideoLook {
        guard let opened, look == opened.look else { return look }
        // In a video of an older Captura the zoom did not follow the pointer. Who
        // takes the file gets what the window shows.
        guard isTaken, opened.wanted.zooms, opened.wanted.closer == nil else { return opened.wanted }
        self.opened = nil
        return look
    }

    private func begin(_ editor: RecordingEditor, _ id: String) {
        opened = ZoomStore.shared.entry(id).map { (editor.look, $0.wanted) }
        editor.onChange = { [weak self] look in
            guard let self else { return }
            if !ZoomStore.shared.note(wish(look, isTaken: false), id, file: url) {
                editor.state.showToast(icon: "externaldrive.badge.exclamationmark", "The changes could not be kept. Is the disk full?", stays: true)
            } else { makeSoon(id) }
        }
        editor.onDone = { [weak self] in
            // A GIF would be lost without a word.
            guard let self, gifTask == nil else { return }
            window?.close()
        }
        ZoomStore.shared.editing.insert(id)
        model.editor = editor
        window?.titleVisibility = .hidden
        // Once SwiftUI has put it into the window.
        DispatchQueue.main.async { [weak self] in _ = self?.window?.makeFirstResponder(editor.canvas) }
    }

    // MARK: - The file is made

    /// The published list arrives before it is stored.
    private func follow(_ jobs: [String: ZoomStore.Job]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let zoom else { return }
            if let path = ZoomStore.shared.entry(zoom)?.path, path != url.path, !FileManager.default.fileExists(atPath: url.path) {
                // Somebody gave it another name in Finder, and the work goes on there.
                url = URL(fileURLWithPath: path)
                nameFile()
            }
            guard let editor = model.editor, waiting != nil, let job = ZoomStore.shared.jobs[zoom] else { return }
            let toast = EditorState.Toast(icon: "hourglass", message: job.percent.map { String(localized: "Saving \($0)%") } ?? String(localized: "Saving\u{2026}"))
            guard editor.state.standing != toast else { return }
            editor.state.standing = toast
            editor.state.hideToast()
        }
    }

    /// The file is only made when somebody wants it, or leaves: after every change
    /// it would be a lot of work. Then `act` waits for it. It never gets a file
    /// that shows something else than the window.
    private func whenReady(_ act: @escaping () -> Void) {
        let store = ZoomStore.shared
        guard let zoom, let editor = model.editor else {
            if store.handOut(url, zoom) != nil { act() }
            return
        }
        editor.settle()
        waiting?.cancel()
        var now = wish(editor.look, isTaken: true)
        makeFile(now, zoom)
        waiting = Task { [weak self] in
            while true {
                self?.follow(store.jobs)
                await store.finish(zoom)
                guard let self, !Task.isCancelled, jobs != nil else { return }
                // When it did not work, the store has said so.
                let isMade = store.entry(zoom)?.look == now
                guard isMade || store.isStuck(zoom, url) else { return stopWaiting(editor) }
                let new = wish(editor.look, isTaken: true)
                guard new != now else { break }
                // Somebody went on drawing meanwhile.
                now = new
                makeFile(now, zoom)
            }
            guard let self else { return }
            stopWaiting(editor)
            if store.handOut(url, zoom) != nil { act() }
        }
    }

    private func stopWaiting(_ editor: RecordingEditor) {
        waiting = nil
        editor.state.standing = nil
        editor.state.hideToast()
    }

    private func makeFile(_ wish: VideoLook, _ id: String) {
        let store = ZoomStore.shared
        store.note(wish, id, file: url)
        // It is being made like this already.
        if let job = store.jobs[id], job.look == wish { return }
        if let entry = store.entry(id), entry.look != wish || store.jobs[id] != nil { store.want(wish, id, file: url) } else { store.deliverWaiting(id) }
    }

    /// `makesFile`: with everything that is different now.
    private func endEditing(makesFile: Bool = true, isTaken: Bool = false) {
        guard let editor = model.editor, let zoom else { return }
        waiting?.cancel()
        waiting = nil
        early?.cancel()
        let wish = wish(editor.finish(), isTaken: isTaken)
        editor.player.replaceCurrentItem(with: nil)
        ZoomStore.shared.editing.remove(zoom)
        model.editor = nil
        if makesFile { makeFile(wish, zoom) }
    }

    static func fileSize(_ url: URL) -> String {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if let editor = model.editor {
            if editor.handle(event) { return true }
            // Somebody types: these keys are for the text.
            guard !(window?.firstResponder is NSTextView) else { return false }
        }
        guard model.gifProgress == nil else { return false }
        switch Self.action(event.modifierFlags, event.charactersIgnoringModifiers) {
        case .copy: copyFile()
        case .save: whenReady { [weak self] in self?.saveAs() }
        case .trim: model.editor?.beginCut()
        case .delete: delete()
        case .close: window?.close()
        case nil: return false
        }
        return true
    }

    enum KeyAction { case copy, save, trim, delete, close }

    static func action(_ modifiers: NSEvent.ModifierFlags, _ key: String?) -> KeyAction? {
        switch (modifiers.intersection([.command, .option, .control, .shift]), key?.lowercased()) {
        case (.command, "c"): .copy
        case (.command, "s"): .save
        case (.command, "t"): .trim
        case (.command, "\u{7F}"): .delete
        case (.command, "w"), (.command, "q"), ([], "\u{1B}"): .close
        default: nil
        }
    }

    // MARK: - Actions

    /// The last thing people do here, so the window goes, as with a picture. Work
    /// on the file goes on without it.
    private func copyFile() {
        // Nobody knows any more what is covered in it.
        guard zoom.map({ ZoomStore.shared.entry($0) != nil }) ?? true else { return HUD.show(icon: "exclamationmark.triangle", "The video was moved or deleted") }
        // A GIF is still made in here, and would be lost.
        let stays = gifTask != nil
        if stays, let editor = model.editor, let zoom {
            editor.settle()
            makeFile(wish(editor.look, isTaken: true), zoom)
        } else { endEditing(isTaken: true) }
        ZoomStore.shared.copy(url, zoom, to: Clipboard.pasteboard)
        guard !stays else { return }
        isCopying = true
        window?.close()
    }

    private func makeGIF() {
        guard gifTask == nil else { return }
        let source = url, shown = model.editor?.look.edits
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
                // It would show what somebody has covered since.
                if let now = model.editor?.look.edits, now != shown, now.hides(from: shown ?? VideoEdits()) {
                    try? FileManager.default.removeItem(at: result)
                    HUD.show(icon: "photo.stack", "You changed the video, so the GIF was not kept. Make it once more", duration: 4)
                    return
                }
                Clipboard.pasteboard.clearContents()
                Clipboard.pasteboard.writeObjects([result as NSURL])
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
                HUD.show(icon: "exclamationmark.triangle", .plain(error.localizedDescription), duration: 4)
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
        let source = url
        waiting?.cancel()
        early?.cancel()
        if let editor = model.editor { stopWaiting(editor) }
        Task {
            if let zoom { await ZoomStore.shared.cancel(zoom) }
            guard await HistoryService.recycle(source) else {
                return HUD.show(icon: "exclamationmark.triangle", "The video could not be moved to the Trash", duration: 4)
            }
            endEditing(makesFile: false)
            ZoomStore.shared.thrownAway(zoom)
            onChange?(source, nil)
            window?.close()
        }
    }

    #if DEBUG
    private static func test(_ url: URL) -> RecordingWindowController? { controllers.first { $0.url == url } }
    static func testEditor(_ url: URL) -> RecordingEditor? { test(url)?.model.editor }
    /// With the tools: they come a moment after the window was asked for.
    static func testOpened(_ url: URL) async -> (editor: RecordingEditor, window: NSWindow)? {
        for _ in 0..<200 {
            if let now = test(url), let editor = now.model.editor, let window = now.window, window.isVisible, editor.canvas.window != nil { return (editor, window) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }
    static func testFile(_ url: URL, _ act: @escaping () -> Void = {}) { test(url)?.whenReady(act) }
    static func testCopy(_ url: URL) { test(url)?.copyFile() }
    static func testKey(_ url: URL, _ event: NSEvent) -> Bool { test(url)?.handleKey(event) ?? false }
    #endif

    func windowWillClose(_ notification: Notification) {
        gifTask?.cancel()
        // What somebody drew counts.
        endEditing()
        playerView.player?.pause()
        playerView.player = nil
        dropFilm()
        jobs = nil
        if let zoom {
            ZoomStore.shared.open.remove(zoom)
            ZoomStore.shared.tidy(zoom)
            // Who copied gets the card from the store.
            if ZoomStore.shared.jobs[zoom] != nil, !isCopying, !Self.isQuitting { onLeave?(url, zoom) }
        }
        ZoomStore.shared.restSoon()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        AppPresence.closed(self)
        SpareMemory.giveBackSoon()
        // Not inside AppKit's own close: this may be the last reference.
        DispatchQueue.main.async { Self.controllers.removeAll { $0 === self } }
    }
}

@MainActor
private final class RecordingWindowModel: ObservableObject {
    /// The tools and the film. Without it the player is there.
    @Published var editor: RecordingEditor?
    /// The name of the file, and where it is.
    @Published var name = ""
    @Published var isTooLongForGIF = false
    @Published var gifProgress: Double?
    /// Not all of the toolbar has room for its words.
    @Published var isNarrow = false
}

private struct RecordingRoot: View {
    let playerView: AVPlayerView
    @ObservedObject var model: RecordingWindowModel
    let copy: () -> Void
    let gif: () -> Void
    let save: () -> Void
    let share: (NSView?) -> Void
    let reveal: () -> Void
    let delete: () -> Void

    /// Not the view itself: the whole toolbar would be made again for it.
    @State private var shareAnchor = Anchor()
    private final class Anchor { weak var view: NSView? }
    /// Everything in the toolbar has to fit, Copy most of all, and the time line
    /// and the tools under a film that can still be seen.
    static let smallest = CGSize(width: 820, height: 560)

    var body: some View {
        ZStack {
            if let editor = model.editor { RecordingEditorView(editor: editor) } else { Player(view: playerView) }
        }
        .frame(minWidth: Self.smallest.width, minHeight: Self.smallest.height)
        .onGeometryChange(for: Bool.self) { $0.size.width < 980 } action: { model.isNarrow = $0 }
        .toolbar { toolbar }
    }

    /// First what changes the video, then the ways out.
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if let editor = model.editor { UndoItems(state: editor.state, editor: editor) }
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if let editor = model.editor {
            ChangeItems(editor: editor, isNarrow: model.isNarrow)
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let editor = model.editor { GIFButton(editor: editor, progress: model.gifProgress, action: gif) } else {
                GIFButton.button(progress: model.gifProgress, isTooLong: model.isTooLongForGIF, action: gif)
            }
            Button(action: save) { Label("Save a copy\u{2026}", systemImage: "square.and.arrow.down") }
                .hint("Save a copy somewhere else", "\u{2318}S")
            Button { share(shareAnchor.view) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .hint("Share")
                .background(AnchorProvider(view: Binding(get: { [shareAnchor] in shareAnchor.view }, set: { [shareAnchor] in shareAnchor.view = $0 })))
            Menu {
                Section(model.name) {
                    Button("Show in Finder", systemImage: "folder", action: reveal)
                    Button("Move to the Trash", systemImage: "trash", action: delete)
                }
            } label: { Label("More", systemImage: "ellipsis") }
                .menuIndicator(.hidden)
                .hint("Where the file is, and more")
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) { CopyButton(hint: "Copy the video file", action: copy) }
    }

    private struct UndoItems: ToolbarContent {
        @ObservedObject var state: EditorState
        let editor: RecordingEditor

        var body: some ToolbarContent {
            ToolbarItemGroup(placement: .navigation) {
                Button { editor.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.hint("Undo", "\u{2318}Z").disabled(!state.canUndo)
                Button { editor.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }.hint("Redo", "\u{21E7}\u{2318}Z").disabled(!state.canRedo)
            }
        }
    }

    private struct GIFButton: View {
        @ObservedObject var editor: RecordingEditor
        let progress: Double?
        let action: () -> Void

        var body: some View { Self.button(progress: progress, isTooLong: editor.videoLength > GIFExporter.longestSeconds, action: action) }

        static func button(progress: Double?, isTooLong: Bool, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Label(progress.map { "GIF \(Int($0 * 100))%" } ?? "GIF", systemImage: "photo.stack").labelStyle(.titleAndIcon).monospacedDigit()
            }
            .disabled(progress != nil || isTooLong)
            .hint(isTooLong ? "GIFs can be up to 1 minute. Trim first." : "Save a GIF next to the video and copy it")
        }
    }

    /// Words, because nobody expects these behind an icon.
    private struct ChangeItems: ToolbarContent {
        @ObservedObject var editor: RecordingEditor
        let isNarrow: Bool
        @State private var isShown = false

        var body: some ToolbarContent {
            ToolbarItemGroup(placement: .primaryAction) {
                if editor.knowsClicks {
                    Toggle(isOn: Binding(get: { editor.zooms && editor.whyNoZoom == nil }, set: { editor.setZoom($0) })) {
                        Label("Zoom", systemImage: "cursorarrow.click").labelStyle(.titleAndIcon)
                            .foregroundStyle(Lit.words(isOn: editor.zooms, isResting: editor.whyNoZoom != nil || editor.cutting != nil))
                    }
                    .tint(Lit.fill(isResting: editor.cutting != nil))
                    .disabled(editor.whyNoZoom != nil || editor.cutting != nil)
                    .hint(editor.whyNoZoom ?? (editor.zooms ? "Without the zoom on clicks" : "Zoom in on clicks"))
                    Button { isShown.toggle() } label: { Label("How close", systemImage: "chevron.down").imageScale(.small) }
                        // Nearer to the zoom, which it belongs to, than to the scissors.
                        .padding(.leading, -8)
                        .disabled(!editor.zooms || editor.whyNoZoom != nil || editor.cutting != nil)
                        .hint("How close")
                        .popover(isPresented: $isShown, arrowEdge: .bottom) { ZoomPopover(editor: editor) }
                }
                if editor.hasFace {
                    ShownToggle(title: "Camera", icon: "person.crop.circle", isOn: editor.showsFace, isResting: editor.cutting != nil, isNarrow: isNarrow, set: editor.setFace)
                        .hint(editor.showsFace ? "Without you in it" : "Show yourself")
                }
                if editor.hasKeys {
                    ShownToggle(title: "Shortcuts", icon: "command", isOn: editor.showsKeys, isResting: editor.cutting != nil, isNarrow: isNarrow, set: editor.setKeys)
                        .hint(editor.showsKeys ? "Without the shortcuts you pressed" : "Show the shortcuts you pressed")
                }
                Toggle(isOn: Binding(get: { editor.cutting != nil }, set: { $0 ? editor.beginCut() : editor.applyCut() })) {
                    Label("Trim", systemImage: "scissors").labelStyle(.titleAndIcon).foregroundStyle(Lit.words(isOn: editor.cutting != nil))
                }
                .tint(Lit.fill())
                .hint(editor.cutting == nil ? "Shorter, or parts of it faster" : "Done", editor.cutting == nil ? "\u{2318}T" : "\u{21A9}")
            }
        }
    }

    /// Lit, not filled: the filled one is Copy. macOS makes the words of a lit button black
    /// when it is switched off, so all of them say themselves how they look.
    private enum Lit {
        static func words(isOn: Bool, isResting: Bool = false) -> AnyShapeStyle {
            isResting ? AnyShapeStyle(.white.opacity(0.35)) : isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary)
        }
        static func fill(isResting: Bool = false) -> Color { .white.opacity(isResting ? 0.1 : 0.24) }
    }

    /// Something that is in the video or not.
    private struct ShownToggle: View {
        let title: LocalizedStringResource, icon: String
        let isOn: Bool, isResting: Bool, isNarrow: Bool
        let set: (Bool) -> Void

        var body: some View {
            Toggle(isOn: Binding(get: { isOn }, set: set)) {
                Group {
                    if isNarrow { Label(title, systemImage: icon).labelStyle(.iconOnly) } else { Label(title, systemImage: icon).labelStyle(.titleAndIcon) }
                }
                .foregroundStyle(Lit.words(isOn: isOn, isResting: isResting))
            }
            .tint(Lit.fill(isResting: isResting))
            .disabled(isResting)
        }
    }

    private struct Player: NSViewRepresentable {
        let view: AVPlayerView
        func makeNSView(context: Context) -> AVPlayerView { view }
        func updateNSView(_ view: AVPlayerView, context: Context) {}
        /// It takes all there is. Asking the view itself lays out all its controls.
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVPlayerView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
    }
}
