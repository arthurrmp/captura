import AppKit
import AVKit
import Combine
import SwiftUI

/// Plays a finished recording and offers what people do next with it: trim,
/// crop, draw, copy, GIF, share. The file is already saved; closing the window keeps it.
@MainActor
final class RecordingWindowController: NSWindowController, NSWindowDelegate {
    private static var controllers: [RecordingWindowController] = []

    private var url: URL
    /// As shown when the window opens, or gets another shape.
    private var videoSize: CGSize
    private let playerView = AVPlayerView()
    /// What the window shows, until it is in there.
    private var hosting: NSView?
    private let model = RecordingWindowModel()
    private var keyMonitor: Any?
    private var gifTask: Task<Void, Never>?
    /// What `ZoomStore` knows about this recording; nil when it has no clicks
    /// to offer, as with older ones.
    private var zoom: String?
    /// How the recording should be: the zoom, the crop and the marks.
    private var look = VideoLook()
    private var camera = ZoomCamera()
    /// The recording as it was filmed. This is what plays: everything else is
    /// only drawn over it, so switching it never interrupts anything.
    private var film: URL
    private let preferences: Preferences
    private var isOpeningEditor = false
    /// The size of the window before it had to be larger for the tools.
    private var frameBefore: NSRect?
    private var jobs: AnyCancellable?
    /// The file moved, changed or went away; keeps Recents in step.
    var onChange: ((URL, String?) -> Void)?

    /// `takesKeyboard` is off when nobody asked for the window right now.
    static func show(_ url: URL, zoom: String? = nil, preferences: Preferences, takesKeyboard: Bool = true, onChange: @escaping (URL, String?) -> Void) {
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
            let controller = RecordingWindowController(url: url, zoom: zoom, videoSize: size, preferences: preferences)
            controller.onChange = onChange
            controllers.append(controller)
            await controller.prepare()
            // Captura quit meanwhile.
            guard controllers.contains(where: { $0 === controller }) else { return }
            AppPresence.opened(controller, takesKeyboard: takesKeyboard)
            if takesKeyboard { controller.showWindow(nil) } else { controller.window?.orderFrontRegardless() }
        }
    }

    /// The toolbar, the controls of the player and the window itself take a while
    /// each. With a rest in between, nothing else stands still for long.
    private func prepare() async {
        func rest() async { try? await Task.sleep(for: .milliseconds(1)) }
        await rest()
        window?.contentView = hosting
        hosting = nil
        await rest()
        fitToVideo()
        await rest()
        window?.layoutIfNeeded()
        await rest()
    }

    /// Quitting closes no windows. What somebody is drawing is kept.
    static func closeAll() { controllers.forEach { $0.window?.close() } }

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
        film = url
        self.videoSize = Self.shown(videoSize)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(RecordingRoot.smallest.width, self.videoSize.width), height: max(RecordingRoot.smallest.height, self.videoSize.height)),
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
            edit: { [weak self] in self?.edit() },
            done: { [weak self] in self?.endEditing() },
            trim: { [weak self] in self?.trim() },
            copy: { [weak self] in self?.copyFile() },
            gif: { [weak self] in self?.makeGIF() },
            save: { [weak self] in self?.saveAs() },
            share: { [weak self] anchor in self?.share(from: anchor) },
            reveal: { [weak self] in
                guard let self, let file = ZoomStore.shared.handOut(url, zoom) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([file])
            },
            delete: { [weak self] in self?.delete() }
        ))
        hosting.sceneBridgingOptions = [.toolbars]
        hosting.sizingOptions = .minSize
        hosting.frame = window.contentView!.bounds
        self.hosting = hosting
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
        window.setFrame(frame, display: window.isVisible)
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
        if let zoom {
            store.open.insert(zoom)
            // Work that did not succeed before: somebody wants this video now.
            store.tryAgain(zoom, url)
        }
        look = entry?.wanted ?? VideoLook()
        play()
        readZoom(entry)
        describe()
        window?.title = url.deletingPathExtension().lastPathComponent
    }

    /// Gives the film to the player, at the moment that was shown.
    private func play(at time: CMTime = .zero, showsLook: Bool = true) {
        film = zoom.map { ZoomStore.shared.film($0, of: url) } ?? url
        let player = AVPlayer(playerItem: AVPlayerItem(url: film))
        if time > .zero { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
        playerView.player = player
        if showsLook { showLook() }
    }

    /// The track that plays, when it is the film that `entry` is about. A file
    /// that was replaced goes on playing as it was, and can have another size
    /// then: covers would be beside what they hide.
    private func track(_ player: AVPlayer?, _ entry: ZoomStore.Entry) async -> AVAssetTrack? {
        guard let track = try? await player?.currentItem?.asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize), size == entry.film else { return nil }
        return track
    }

    /// Whether there is a zoom for this video, as it is cropped now.
    private func readZoom(_ entry: ZoomStore.Entry?) {
        var wish = look
        wish.zooms = true
        let plan = entry.flatMap { try? VideoPlan($0, wish, marks: .inPicture) }
        camera = plan?.camera ?? ZoomCamera()
        tell(\.hasZoom, entry?.knowsClicks == true)
        let isTooSmall = plan.map { plan in entry?.isTooSmall(plan.part, plan.size) == true } ?? false
        tell(\.whyNoZoom, !camera.steps.isEmpty ? nil : isTooSmall
            ? look.edits.crop == nil ? "This video is too small to zoom in" : "This part is too small to zoom in" : "Nothing to zoom in on here")
        tell(\.isZoomed, look.zooms && !camera.steps.isEmpty)
    }

    /// The whole toolbar is made again after every word, also when it is the same.
    private func tell<Value: Equatable>(_ place: ReferenceWritableKeyPath<RecordingWindowModel, Value>, _ value: Value) {
        if model[keyPath: place] != value { model[keyPath: place] = value }
    }

    /// The line under the name: what the file is, or that it is being made.
    private func describe() {
        let url = url, store = ZoomStore.shared
        let job = zoom.flatMap { store.jobs[$0] }, isReady = store.isReady(zoom)
        tell(\.isSaving, job != nil || !isReady)
        // The small sign in the title bar can be dragged out too.
        window?.representedURL = job == nil && isReady ? url : nil
        guard job == nil, isReady else {
            window?.subtitle = job.map { $0.percent.map { "Saving \($0)%" } ?? "Saving\u{2026}" }
                ?? (look.edits.hides ? "Not saved yet, the file still shows everything" : "Not saved yet")
            return
        }
        Task {
            let asset = AVURLAsset(url: url), words = await Self.describe(asset) + ", saved in \(url.deletingLastPathComponent().lastPathComponent)"
            guard self.url == url, zoom.flatMap({ store.jobs[$0] }) == nil else { return }
            window?.subtitle = words
            tell(\.isTooLongForGIF, ((try? await asset.load(.duration))?.seconds ?? 0) > GIFExporter.longestSeconds)
        }
    }

    // MARK: - Zoom

    /// The published list arrives before it is stored.
    private func follow(_ jobs: [String: ZoomStore.Job]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let zoom, !model.isBusy, model.editor == nil else { return }
            if let path = ZoomStore.shared.entry(zoom)?.path, path != url.path, !FileManager.default.fileExists(atPath: url.path) {
                // Somebody gave it another name in Finder, and the work goes on there.
                url = URL(fileURLWithPath: path)
                window?.title = url.deletingPathExtension().lastPathComponent
            }
            if ZoomStore.shared.jobs[zoom] == nil, let entry = ZoomStore.shared.entry(zoom), entry.wanted.zooms != look.zooms {
                // It did not work: show what the file really is.
                look.zooms = entry.wanted.zooms
                readZoom(entry)
                showLook()
            }
            describe()
        }
    }

    private func setZoom(_ isOn: Bool) {
        guard let zoom, isOn != model.isZoomed, !camera.steps.isEmpty, !model.isTrimming, !model.isBusy else { return }
        guard canChange(zoom) else { return }
        model.isZoomed = isOn
        look.zooms = isOn
        ZoomStore.shared.want(look, zoom, file: url)
        showLook()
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

    private func canChange(_ id: String) -> Bool {
        let store = ZoomStore.shared
        guard store.jobs[id] == nil, store.entry(id)?.file.fits(url) != true else { return true }
        HUD.show(icon: "questionmark.folder", "The video was moved or changed", duration: 3)
        return false
    }

    /// Draws the zoom, the crop and the marks over the film.
    private func showLook(isRetry: Bool = false) {
        guard let player = playerView.player, let item = player.currentItem else { return }
        guard let zoom, !look.isPlain, let entry = ZoomStore.shared.entry(zoom), let plan = try? VideoPlan(entry, look), !plan.isPlain else { return item.videoComposition = nil }
        let shown = look
        Task { [weak self] in
            guard let track = await self?.track(player, entry) else {
                guard let self, !isRetry, look == shown, playerView.player === player else { return }
                play(at: player.currentTime(), showsLook: false)
                return showLook(isRetry: true)
            }
            if self?.look == shown, self?.model.editor == nil { item.videoComposition = ZoomPreview.composition(track: track.trackID, plan) }
        }
    }

    // MARK: - Crop and marks

    private func edit() {
        guard model.editor == nil, !isOpeningEditor, !model.isTrimming, !model.isBusy, gifTask == nil, playerView.player != nil else { return }
        let store = ZoomStore.shared
        isOpeningEditor = true
        Task {
            defer { isOpeningEditor = false }
            if zoom == nil {
                // An older recording, of which nothing is known yet.
                guard let id = await store.adopt(url) else { return HUD.show(icon: "exclamationmark.triangle", "This video cannot be changed", duration: 3) }
                guard jobs != nil else { return store.forget(id) }
                zoom = id
                store.open.insert(id)
                onChange?(url, id)
            }
            guard jobs != nil, let zoom, canChange(zoom), let entry = store.entry(zoom) else { return }
            // Its film can have another place or size since the file was made.
            var track = await track(playerView.player, entry)
            if track == nil || store.film(zoom, of: url) != film {
                play(at: playerView.player?.currentTime() ?? .zero, showsLook: false)
                track = await self.track(playerView.player, entry)
            }
            guard let player = playerView.player, jobs != nil, !model.isTrimming, !model.isBusy else { return }
            guard let track else { return HUD.show(icon: "exclamationmark.triangle", "This video cannot be changed", duration: 3) }
            begin(RecordingEditor(entry, look.edits, track: track.trackID, player: player, preferences: preferences), zoom)
        }
    }

    private func begin(_ editor: RecordingEditor, _ id: String) {
        editor.onChange = { [weak self] edits in
            guard let self else { return }
            let wish = VideoLook(zooms: look.zooms, edits: edits)
            if !ZoomStore.shared.note(wish, id, file: url) {
                editor.state.showToast(icon: "externaldrive.badge.exclamationmark", "The changes could not be kept. Is the disk full?", stays: true)
            }
        }
        editor.onDone = { [weak self] in self?.endEditing() }
        ZoomStore.shared.editing.insert(id)
        playerView.player = nil
        model.editor = editor
        window?.titleVisibility = .hidden
        window?.subtitle = ""
        window?.representedURL = nil
        makeRoom()
        // Once SwiftUI has put it into the window.
        DispatchQueue.main.async { [weak self] in _ = self?.window?.makeFirstResponder(editor.canvas) }
        if model.isZoomed { editor.state.showToast(icon: "cursorarrow.click", "The zoom comes back when you are done") }
    }

    /// Two bars and a toolbar take a lot from a small window.
    private func makeRoom() {
        guard let window, window.contentLayoutRect.height < RecordingRoot.roomy else { return }
        frameBefore = window.frame
        var frame = window.frame
        let missing = RecordingRoot.roomy - window.contentLayoutRect.height
        frame.origin.y -= missing / 2
        frame.size.height += missing
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    /// Back to the player. The file is made again when something is different.
    private func endEditing() {
        guard let editor = model.editor, let zoom else { return }
        let edits = editor.finish(), isNewShape = edits.crop != look.edits.crop, player = editor.player
        ZoomStore.shared.editing.remove(zoom)
        look.edits = edits
        model.editor = nil
        window?.titleVisibility = .visible
        playerView.player = player
        window?.makeFirstResponder(playerView)
        let entry = ZoomStore.shared.entry(zoom)
        readZoom(entry)
        showLook()
        if let entry, entry.look != look || ZoomStore.shared.jobs[zoom] != nil { ZoomStore.shared.want(look, zoom, file: url) } else {
            ZoomStore.shared.note(look, zoom, file: url)
            ZoomStore.shared.deliverWaiting(zoom)
        }
        describe()
        let before = frameBefore
        frameBefore = nil
        guard let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
        if isNewShape, let entry {
            // The new shape, in the same place.
            videoSize = Self.shown(VideoPlan.part(edits.crop, points: entry.activity.points, size: entry.size).size)
            let middle = NSPoint(x: window.frame.midX, y: window.frame.midY)
            window.setContentSize(NSSize(width: max(RecordingRoot.smallest.width, videoSize.width), height: max(RecordingRoot.smallest.height, videoSize.height)))
            window.setFrameOrigin(NSPoint(x: middle.x - window.frame.width / 2, y: middle.y - window.frame.height / 2))
            window.setFrame(window.constrainFrameRect(window.frame, to: window.screen), display: true)
            fitToVideo()
        } else if let before { window.setFrame(before, display: true) }
    }

    private static func describe(_ asset: AVURLAsset) async -> String {
        var parts: [String] = []
        if let length = try? await asset.load(.duration) { parts.append(RecordingModel.clock(length.seconds.rounded())) }
        if let track = try? await asset.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize) {
            parts.append("\(Int(size.width)) \u{00D7} \(Int(size.height))")
        }
        parts.append(fileSize(asset.url))
        return parts.joined(separator: ", ")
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
        guard !model.isTrimming, model.gifProgress == nil else { return false }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, KeyNames.latin(event) == "e", model.editor == nil {
            edit()
            return true
        }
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

    /// The last thing people do here, so the window goes, as with a picture. Work
    /// on the file goes on without it.
    private func copyFile() {
        endEditing()
        ZoomStore.shared.copy(url, zoom, to: Clipboard.pasteboard)
        // That one is not on the clipboard yet, and would be lost.
        if gifTask == nil { window?.close() }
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
        let source = url, zoom = zoom, store = ZoomStore.shared, cutSeconds = range.start.seconds...range.end.seconds
        let wish = VideoLook(zooms: look.zooms, edits: look.edits.cut(to: cutSeconds))
        Task {
            defer { model.isBusy = false; model.trimPercent = 0 }
            let manager = FileManager.default
            let temporary = manager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            defer { try? manager.removeItem(at: temporary) }
            let waiting = zoom.flatMap { store.holdCopy($0) }
            var made: String?
            do {
                if let zoom {
                    // The full version goes to the Trash, and has to be covered there
                    // too. The zoom is not worth the wait.
                    if store.uncovered.contains(zoom) { store.tryAgain(zoom, source); await store.finish(zoom) }
                    await store.cancel(zoom)
                }
                // The one without the zoom is cut, and gets the zoom again. Asked
                // only now: until a moment ago it could still be the file itself.
                let film = zoom.map { store.film($0, of: source) } ?? source, entry = zoom.flatMap { store.entry($0) }
                let first = wish.edits.isEmpty ? 1 : 0.5
                @Sendable func show(_ value: Double) {
                    let percent = Int(value * 100)
                    Task { @MainActor [weak model] in if let model, model.isBusy, model.trimPercent != percent { model.trimPercent = percent } }
                }
                try await VideoTrimmer.trim(AVURLAsset(url: film), to: range, into: temporary) { show($0 * first) }
                // Ready on the same disk, so that at the end only names change.
                let place = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: source, create: true)
                defer { try? manager.removeItem(at: place) }
                let finished = place.appendingPathComponent("trimmed.mp4")
                if !wish.edits.isEmpty, let entry {
                    // With a crop or covers the bare cut never gets into the
                    // folder: the finished one is made first.
                    made = try await store.add(temporary, like: entry, activity: entry.activity.cut(to: cutSeconds), look: wish, made: finished) { show(first + $0 * (1 - first)) }
                } else { try manager.moveItem(at: temporary, to: finished) }
                playerView.player = nil
                // Trimming replaces the file, but the full version goes to
                // the Trash: a wrong cut must not cost the recording.
                guard await HistoryService.recycle(source) else { throw CocoaError(.fileWriteNoPermission) }
                let result = source.deletingPathExtension().appendingPathExtension("mp4")
                try manager.moveItem(at: finished, to: result)
                // There, and nowhere else.
                if let zoom { store.forget(zoom); store.open.remove(zoom) }
                self.zoom = nil
                url = result
                if let made {
                    store.settle(made, at: result)
                    self.zoom = made
                } else if let entry {
                    let id = await store.add(result, activity: entry.activity.cut(to: cutSeconds), size: entry.size, quality: RecordingQuality(rawValue: entry.quality) ?? .balanced)
                    self.zoom = id
                    if let id, wish.zooms || entry.film != entry.size { store.want(wish, id, file: result) }
                }
                store.goOn(waiting, result, self.zoom)
                onChange?(source, self.zoom)
                load()
                HUD.show(icon: "scissors", "Trimmed. The full version is in the Trash")
            } catch {
                if manager.fileExists(atPath: source.path) {
                    if let made { store.forget(made) }
                    // The work that was stopped for this goes on.
                    if let zoom, let entry = store.entry(zoom), entry.look != entry.wanted { store.want(entry.wanted, zoom, file: source) }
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
            ZoomStore.shared.thrownAway(zoom)
            onChange?(source, nil)
            window?.close()
        }
    }

    #if DEBUG
    private static func test(_ url: URL) -> RecordingWindowController? { controllers.first { $0.url == url } }
    static func testPlayer(_ url: URL) -> AVPlayer? { test(url)?.playerView.player }
    static func testZoom(_ url: URL, _ isOn: Bool) { test(url)?.setZoom(isOn) }
    static func testEdit(_ url: URL) { test(url)?.edit() }
    static func testEditor(_ url: URL) -> RecordingEditor? { test(url)?.model.editor }
    static func testDone(_ url: URL) { test(url)?.endEditing() }
    static func testCopy(_ url: URL) { test(url)?.copyFile() }
    static func testTrim(_ url: URL, from start: Double, to end: Double) {
        test(url)?.applyTrim(CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600)))
    }
    #endif

    func windowWillClose(_ notification: Notification) {
        gifTask?.cancel()
        // What somebody drew counts, also without Done.
        endEditing()
        playerView.player?.pause()
        playerView.player = nil
        jobs = nil
        if let zoom {
            ZoomStore.shared.open.remove(zoom)
            ZoomStore.shared.tidy(zoom)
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
    /// Somebody crops or draws. The player is hidden then.
    @Published var editor: RecordingEditor?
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
    let edit: () -> Void
    let done: () -> Void
    let trim: () -> Void
    let copy: () -> Void
    let gif: () -> Void
    let save: () -> Void
    let share: (NSView?) -> Void
    let reveal: () -> Void
    let delete: () -> Void

    /// Not the view itself: the whole toolbar would be made again for it.
    @State private var shareAnchor = Anchor()
    private final class Anchor { weak var view: NSView? }
    private var isLocked: Bool { model.isTrimming || model.isBusy }
    /// Everything in the toolbar has to fit, Copy most of all.
    static let smallest = CGSize(width: 960, height: 420)
    /// The height for the time line and the tools.
    static let roomy: CGFloat = 560

    var body: some View {
        ZStack {
            // It stays, or the player would begin again.
            Player(view: playerView)
            if let editor = model.editor { RecordingEditorView(editor: editor) }
        }
        .frame(minWidth: Self.smallest.width, minHeight: model.editor == nil ? Self.smallest.height : Self.roomy)
        .toolbar { if let editor = model.editor { EditingToolbar(state: editor.state, canvas: editor.canvas, done: done, copy: copy) } else { toolbar } }
    }

    /// While somebody crops or draws. Everything about the finished video waits.
    private struct EditingToolbar: ToolbarContent {
        @ObservedObject var state: EditorState
        let canvas: EditorCanvasView
        let done: () -> Void
        let copy: () -> Void

        var body: some ToolbarContent {
            ToolbarItemGroup(placement: .navigation) {
                Button { canvas.performUndo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.hint("Undo", "\u{2318}Z").disabled(!state.canUndo)
                Button { canvas.performRedo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }.hint("Redo", "\u{21E7}\u{2318}Z").disabled(!state.canRedo)
            }
            // Here nothing of the film is hidden.
            ToolbarItem(placement: .principal) {
                if let toast = state.toast {
                    Label(toast.message, systemImage: toast.icon).labelStyle(.titleAndIcon)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.white).lineLimit(1).fixedSize()
                        .transition(.opacity)
                }
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button(action: done) { Text("Done").padding(.horizontal, 4) }.hint("Back to the video", "Esc")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { CopyButton(hint: "Copy the video file", isQuiet: state.tool == .crop, action: copy) }
        }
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
            // Words, because nobody expects these behind an icon.
            Button(action: edit) { Label("Edit", systemImage: "pencil.tip.crop.circle").labelStyle(.titleAndIcon) }
                .disabled(isLocked || model.gifProgress != nil)
                .hint("Crop, draw or cover something", "E")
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
                .disabled(isLocked || model.isSaving)
                .hint(model.isSaving ? Self.later : "Show in Finder")
            Button(action: save) { Label("Save a copy\u{2026}", systemImage: "square.and.arrow.down") }
                .disabled(isLocked || model.isSaving)
                .hint(model.isSaving ? Self.later : "Save a copy somewhere else", model.isSaving ? nil : "\u{2318}S")
            Button { share(shareAnchor.view) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .disabled(isLocked || model.isSaving)
                .hint(model.isSaving ? Self.later : "Share")
                .background(AnchorProvider(view: Binding(get: { [shareAnchor] in shareAnchor.view }, set: { [shareAnchor] in shareAnchor.view = $0 })))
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
        /// It takes all there is. Asking the view itself lays out all its controls.
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVPlayerView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
    }
}
