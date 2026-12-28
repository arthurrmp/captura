import AppKit
import AVFoundation
import Combine
import SwiftUI

/// One recording from the options bar to the finished file.
///
/// Flow: pick a target, a bar appears with the options and a Record button,
/// an optional countdown, then the same bar shows the time with Pause and
/// Stop. Everything drawn here belongs to Captura and is left out of the video.
@MainActor
final class RecordingController {
    private(set) static var active: RecordingController?

    /// Options bar or countdown on screen, or it is just starting.
    static var isPreparing: Bool {
        guard let phase = active?.model.phase else { return false }
        return phase == .setup || phase == .countdown || phase == .starting
    }
    static var isRecording: Bool {
        guard let phase = active?.model.phase else { return false }
        return phase == .recording || phase == .paused
    }

    private let target: CaptureTarget
    private let screen: NSScreen
    private let preferences: Preferences
    private let onFinish: Finish
    private var lock: RecordingFiles.Lock?
    /// The app of the recorded window, for the name of the file.
    private let source: String?
    /// It ended by itself: what macOS said, and whether the Mac slept then.
    private var interruption: (error: Error?, sleptNearby: Bool)?
    private let model = RecordingModel()

    private var bar: NSPanel?
    private var border: NSPanel?
    private var statusItem: NSStatusItem?
    private var recorder: ScreenRecorder?
    private var clicks: ClickListener?
    private var keys: KeyListener?
    /// The person, when they want to be in the video.
    private var camera: CameraFeed?
    private var bubble: FaceBubble?
    private var cameraChoice: AnyCancellable?
    /// Adds the zoom meanwhile.
    private var ahead: ZoomAhead?
    private var timer: Timer?
    private var keyMonitor: Any?
    private var activity: NSObjectProtocol?
    private var countdownTask: Task<Void, Never>?
    private var countdownPanel: NSPanel?
    private var followTimer: Timer?
    private let onChangeTarget: () -> Void
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    /// Below this the recording ends by itself, while it can still be saved.
    private static let minimumFreeSpace: Int64 = 400_000_000

    /// The finished file, and whether the recording ended by itself: then the
    /// person may be in the middle of something else.
    /// `zoom` is what `ZoomStore` knows about it.
    typealias Finish = (_ file: URL, _ zoom: String?, _ endedByItself: Bool) async -> Void

    private var holdsEscape = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var isAsleep = false, wokeAt = Date.distantPast
    private var preview: MicrophonePreview?
    private var previewChoice: AnyCancellable?
    /// The microphone being recorded, by `uniqueID`.
    private var microphoneInUse: String?

    /// `startsAtOnce` does not wait for the Record button.
    static func begin(
        target: CaptureTarget, preferences: Preferences, startsAtOnce: Bool = false,
        onChangeTarget: @escaping () -> Void = {}, onFinish: @escaping Finish
    ) {
        guard active == nil else { return }
        let controller = RecordingController(target: target, preferences: preferences, onChangeTarget: onChangeTarget, onFinish: onFinish)
        active = controller
        controller.showBorder()
        controller.showBar()
        controller.watchMac()
        controller.watchMicrophone()
        controller.watchCamera()
        if startsAtOnce { controller.startPressed() }
    }

    /// Finishes a running recording and waits until its file is safe. Used
    /// when the app quits.
    static func finishBeforeQuit() async {
        guard let active else { return }
        if active.model.phase != .finishing {
            guard isRecording else { active.close(); return }
            active.stop()
        }
        await withCheckedContinuation { active.finishWaiters.append($0) }
    }

    private init(
        target: CaptureTarget, preferences: Preferences,
        onChangeTarget: @escaping () -> Void, onFinish: @escaping Finish
    ) {
        self.onChangeTarget = onChangeTarget
        self.target = target
        self.preferences = preferences
        self.onFinish = onFinish
        let mouse = NSEvent.mouseLocation
        let underMouse = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        switch target {
        case .region(let region): screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? underMouse
        case .screen(let id): screen = NSScreen.screens.first { $0.displayID == id } ?? underMouse
        case .window: screen = underMouse
        }
        source = switch target {
        case .window(let id): Self.window(id)?.name
        case .region(let region): ScreenWindow.app(over: region)
        case .screen: nil
        }
        model.target = switch target {
        case .region(let region): AreaRules.label(region.rect.size)
        case .screen: String(localized: "Whole screen")
        case .window: source ?? String(localized: "Window")
        }
    }

    // MARK: - Steps

    private func startPressed() {
        guard model.phase == .setup else { return }
        guard RecordingFiles.freeSpace(at: FileManager.default.homeDirectoryForCurrentUser) > Self.minimumFreeSpace * 2 else {
            HUD.show(icon: "externaldrive.badge.exclamationmark", "Not enough free disk space to record", duration: 4)
            return
        }
        Task {
            if preferences.recordMicrophone, !(await Self.microphoneAllowed()) {
                preferences.recordMicrophone = false
                HUD.show(icon: "mic.slash", "Microphone is off for Captura in System Settings", duration: 4)
                return
            }
            // The person is asked at the switch; here only what they did since.
            if preferences.recordKeys, !ScreenPermissions.accessibilityTrusted, !TestRun.isActive {
                preferences.recordKeys = false
                HUD.show(icon: "command", "To show shortcuts, allow Captura under Accessibility in System Settings", duration: 5)
                return
            }
            // Canceled while macOS asked.
            guard model.phase == .setup, Self.active === self else { return }
            if preferences.recordCountdown {
                countdown()
            } else {
                await record()
            }
        }
    }

    private func countdown() {
        model.phase = .countdown
        closePreview()
        takeEscape()
        showCountdown()
        countdownTask = Task {
            for second in [3, 2, 1] {
                model.countdown = second
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            countdownPanel?.orderOut(nil)
            countdownPanel = nil
            await record()
        }
    }

    private func record() async {
        guard let rawURL = try? RecordingFiles.newRawURL() else {
            fail("Captura could not create the video file")
            return
        }
        model.phase = .starting
        takeEscape()
        lock = RecordingFiles.Lock(rawURL)
        closePreview()
        await preview?.close()
        guard Self.active === self else { return }
        let microphoneID = Microphones.usable(preferences.microphoneID)
        if preferences.recordMicrophone { microphoneInUse = microphoneID ?? AVCaptureDevice.default(for: .audio)?.uniqueID }
        let recorder = ScreenRecorder(rawURL: rawURL, settings: RecordingSettings(
            quality: preferences.recordQuality,
            fps: preferences.recordFPS,
            systemAudio: preferences.recordSystemAudio,
            microphone: preferences.recordMicrophone,
            microphoneID: microphoneID,
            showsCursor: preferences.recordCursor,
            showsClicks: preferences.recordClicks,
            hidesDesktopFiles: preferences.hidesDesktopFiles,
            face: bubble.map { Face(place: preferences.recordFacePlace, size: $0.size) },
            zooms: preferences.recordZoom
        ))
        recorder.onInterrupted = { [weak self] error in MainActor.assumeIsolated { self?.interrupted(error) } }
        recorder.onLevel = { [weak self] level, soundAt in
            MainActor.assumeIsolated { if Self.isRecording { self?.model.microphone.hear(level, soundAt: soundAt) } }
        }
        recorder.onVoiceLost = { [weak self] in
            MainActor.assumeIsolated { self?.model.microphone.lose(at: CACurrentMediaTime()) }
        }
        recorder.onHearsNothing = { [weak self] nothing in
            MainActor.assumeIsolated { self?.model.microphone.hearsNothing = nothing }
        }
        self.recorder = recorder
        // From now on: the video begins with a picture of the person.
        camera?.record { [weak recorder] in recorder?.receive(face: $0, at: $1) }
        cameraChoice = nil
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Recording the screen"
        )
        do {
            try await recorder.start(target)
        } catch {
            AppState.debugLog("recording failed to start: \(error)")
            // Canceled meanwhile: nothing to say.
            guard RecordingController.active === self else { return }
            if let known = (error as? RecordingError)?.errorDescription { return fail(.plain(known)) }
            close()
            AppState.current?.captureFailed(error, "Recording could not start. Please try again")
            return
        }
        guard RecordingController.active === self else { await recorder.cancel(); return }
        // From here on Escape belongs to what is being recorded.
        releaseEscape()
        observers.append((.default, NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noticeWindows() }
        }))
        Haptics.tap()
        // A test must not hear what the person at this Mac does.
        if !TestRun.isActive || ClickListener.isForReal { clicks = ClickListener(target, recorder: recorder) }
        if preferences.recordKeys, !TestRun.isActive { keys = KeyListener(target, area: { [weak self] in self?.area() }, recorder: recorder) }
        model.hasMicrophone = preferences.recordMicrophone
        model.start()
        model.phase = .recording
        if recorder.settings.zooms || recorder.settings.face != nil {
            let ahead = ZoomAhead(recorder, closer: recorder.settings.zooms ? preferences.recordCloseness : nil)
            self.ahead = ahead
            Task { await ahead.start() }
        }
        showStatusItem()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.everySecond() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // The window closed, or writing failed, while it was starting.
        if interruption != nil { stop() }
    }

    private var shownWindows: Set<CGWindowID> = []

    /// A new window of Captura that belongs in the video.
    private func noticeWindows() {
        guard Self.isRecording, let recorder else { return }
        let now = CaptureService.documentWindows(), isNew = !now.isSubset(of: shownWindows)
        shownWindows = now
        if isNew { Task { await recorder.lookAgain() } }
    }

    private func everySecond() {
        updateStatusItem()
        noticeWindows()
        // macOS goes on recording the last picture of a closed window.
        if case .window = target, StopReason.isGone(target) { return interrupted(nil) }
        if RecordingFiles.freeSpace(at: RecordingFiles.workingDirectory) < Self.minimumFreeSpace {
            interrupted(CocoaError(.fileWriteOutOfSpace))
        }
    }

    /// Nobody pressed Stop. The reason is looked for after saving: a window
    /// that is closing can still be listed now.
    private func interrupted(_ error: Error?) {
        guard interruption == nil else { return }
        AppState.debugLog("recording interrupted: \(String(describing: error))")
        interruption = (error, isAsleep || Date().timeIntervalSince(wokeAt) < 10)
        stop()
    }

    private func togglePause() {
        switch model.phase {
        case .recording:
            recorder?.pause()
            model.pause()
            model.phase = .paused
        case .paused:
            recorder?.resume()
            model.start()
            model.phase = .recording
        default:
            return
        }
        Haptics.tap()
        updateStatusItem()
    }

    /// The Record shortcut while a recording is up: start it, or stop it.
    static func shortcutPressed() {
        guard let active else { return }
        switch active.model.phase {
        case .setup: active.startPressed()
        case .countdown, .starting: active.close()
        default: active.stop()
        }
    }

    /// Only before it records.
    static func cancelSetup() {
        if isPreparing { active?.close() }
    }

    func stop() {
        guard model.phase == .recording || model.phase == .paused, let recorder else { return }
        model.pause()
        model.phase = .finishing
        timer?.invalidate()
        hideBorder()
        closeBubble()
        removeStatusItem()
        let folder = preferences.saveDirectory, zooms = preferences.recordZoom, closer = preferences.recordCloseness, wasFilmed = recorder.settings.face != nil
        Task {
            var saved: URL?, zoom: String?, problem = ""
            do {
                let filmed = try await recorder.stop()
                closeCamera()
                let person = await recorder.finishedFace(), face = recorder.face
                let made = await ahead?.finish()
                let file = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder, source: source)
                saved = file
                // The last click is often the one that ends it, such as closing
                // the recorded window.
                let activity = recorder.finishedActivity.cut(to: 0...max(0, filmed - 1.2))
                zoom = await ZoomStore.shared.add(
                    file, activity: activity, size: recorder.fileSize, quality: recorder.settings.quality, person: person.flatMap { film in face.map { (film, $0) } }
                )
                if let made, let zoom { ZoomStore.shared.take(made, for: zoom) }
                // The video is safe; the zoom comes on top. A film that was made
                // for it still needs its chosen size when it was switched off.
                let hasRoom = zoom.map { ZoomStore.shared.hasRoom($0, file) } ?? true
                if zooms || recorder.settings.zooms || person != nil || !activity.keys.isEmpty, let zoom {
                    ZoomStore.shared.begin(zoom, file: file, zooms: zooms, closer: closer, keys: true)
                    // It says so at once. Why the recording stopped is said after that.
                    // Not when it has to wait for another video.
                    if !hasRoom, ZoomStore.shared.jobs.count == 1 { await ZoomStore.shared.finish(zoom) }
                }
                if let person, zoom == nil, await RecordingFiles.keep(face: person, beside: file) {
                    problem = String(localized: "The camera is saved as a video of its own")
                } else if wasFilmed, person == nil || zoom == nil || !hasRoom {
                    problem = String(localized: "The video is saved, but without the camera")
                }
            } catch {
                AppState.debugLog("finishing the recording failed: \(error)")
                await ahead?.throwAway()
                closeCamera()
                _ = await recorder.finishedFace()
                // Whatever reached the disk can still be opened.
                saved = await RecordingFiles.recover(recorder.rawURL, in: folder, source: source)
                if let file = saved { zoom = await ZoomStore.shared.addRecovered(file, RecordingFiles.face(of: recorder.rawURL), recorder.face) }
                problem = if saved != nil { wasFilmed && zoom == nil ? String(localized: "The video is saved, but without the camera") : "" } else if FileManager.default.fileExists(atPath: recorder.rawURL.path) {
                    String(localized: "The recording could not be saved. Captura will try again when it restarts")
                } else if case RecordingError.noFrames = error {
                    String(localized: "There was nothing to save: no picture came from the screen")
                } else {
                    String(localized: "The recording could not be saved. What there was is in the Trash")
                }
            }
            hidePanels()
            if let saved {
                // Before letting go: a quit waits for this, and the entry in
                // Recents has to be stored by then.
                let reason = interruption.map {
                    StopReason(error: $0.error, targetIsGone: StopReason.isGone(target), target: target, sleptNearby: $0.sleptNearby)
                }
                let length = (try? await AVURLAsset(url: saved).load(.duration).seconds) ?? model.elapsed
                let savedFolder = saved.deletingLastPathComponent()
                let isElsewhere = savedFolder.standardizedFileURL != folder.standardizedFileURL
                await onFinish(saved, zoom, reason.map { $0 != .person } ?? false)
                if let message = reason?.message(saved: length, elsewhere: isElsewhere ? savedFolder.folderName : nil) {
                    let more = problem.isEmpty ? "" : Locale.betweenSentences + String(localized: "The camera is not in it.")
                    HUD.show(icon: "stop.circle", .plain(message + more), duration: 6, untilSeen: true)
                } else if isElsewhere {
                    HUD.show(
                        icon: "folder.badge.questionmark",
                        "\(folder.folderName) is not available. Saved in \(savedFolder.folderName)",
                        duration: 6
                    )
                } else if !problem.isEmpty {
                    HUD.show(icon: "person.crop.circle", .plain(problem), duration: 5, untilSeen: true)
                }
            } else {
                HUD.show(icon: "exclamationmark.triangle", .plain(problem), duration: 5, untilSeen: true)
            }
            close()
        }
    }

    private func discard() {
        switch model.phase {
        case .setup, .countdown, .starting:
            // `record` cancels a capture that is just starting.
            close()
        case .recording, .paused:
            guard let recorder else { return }
            model.pause()
            model.phase = .finishing
            timer?.invalidate()
            hideBorder()
            closeBubble()
            removeStatusItem()
            Task {
                // To the Trash, not gone: the button sits near Stop.
                await ahead?.throwAway()
                _ = try? await recorder.stop()
                closeCamera()
                let films = [(recorder.rawURL, String(localized: "deleted")), (await recorder.finishedFace(), String(localized: "deleted, camera"))].compactMap { film, words in film.map { ($0, words) } }
                _ = try? await NSWorkspace.shared.recycle(films.map { film, words in
                    let named = RecordingFiles.unusedURL(RecordingFiles.workingDirectory, CaptureName.make(source, fallback: String(localized: "Recording")) + " (\(words))", "mov")
                    return (try? FileManager.default.moveItem(at: film, to: named)) != nil ? named : film
                })
                close()
                HUD.show(icon: "trash", "Recording moved to the Trash")
            }
        default:
            break
        }
    }

    private func fail(_ message: LocalizedStringResource) {
        HUD.show(icon: "exclamationmark.triangle", message, duration: 4)
        close()
    }

    private func close() {
        hidePanels()
        lock?.release()
        lock = nil
        if Self.active === self { Self.active = nil }
        CaptureModePicker.recordingEnded()
        finishWaiters.forEach { $0.resume() }
        finishWaiters.removeAll()
    }

    private func hidePanels() {
        countdownTask?.cancel()
        releaseEscape()
        closePreview()
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        timer?.invalidate()
        timer = nil
        clicks?.stop()
        clicks = nil
        keys?.stop()
        keys = nil
        cameraChoice = nil
        closeBubble()
        closeCamera()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        bar?.orderOut(nil)
        bar = nil
        hideBorder()
        countdownPanel?.orderOut(nil)
        countdownPanel = nil
        removeStatusItem()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: - Watching the Mac

    /// Escape cancels while Captura counts down, whatever app is in front.
    private func takeEscape() {
        guard !holdsEscape else { return }
        holdsEscape = true
        EscapeKey.take { [weak self] in self?.close() }
    }

    private func releaseEscape() {
        if holdsEscape { EscapeKey.release() }
        holdsEscape = false
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ act: @escaping @MainActor (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { act(note) }
        }))
    }

    private func watchMac() {
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { [weak self] _ in self?.isAsleep = true }
        observe(workspace, NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.isAsleep = false
            self?.wokeAt = Date()
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            guard let self, Self.isRecording, StopReason.isGone(target) else { return }
            if case .window = target { return }
            // Displays can leave for a moment while macOS arranges them.
            Task {
                try? await Task.sleep(for: .seconds(1))
                if Self.isRecording, Self.active === self, StopReason.isGone(self.target) { self.interrupted(nil) }
            }
        }
    }

    // MARK: - Microphone

    /// The level in the bar before recording, and the list in Options.
    private func watchMicrophone() {
        model.microphone.devices = Microphones.all()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observe(.default, name) { [weak self] note in
                guard let self, let device = note.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
                model.microphone.devices = Microphones.all()
                if name == AVCaptureDevice.wasDisconnectedNotification { microphoneLeft(device.uniqueID) }
                // Still choosing: the level follows the microphone in use.
                if previewChoice != nil { preview?.update(isOn: preferences.recordMicrophone, id: preferences.microphoneID) }
            }
        }
        let preview = MicrophonePreview { [weak self] level in
            guard let self, model.phase == .setup || level == nil else { return }
            model.microphone.level = level
        }
        self.preview = preview
        previewChoice = preferences.$recordMicrophone.combineLatest(preferences.$microphoneID).sink { preview.update(isOn: $0, id: $1) }
    }

    /// The recording opens the microphone itself.
    private func closePreview() {
        previewChoice = nil
        preview?.update(isOn: false, id: "")
    }

    /// The headset came off. Going on with the Mac's own microphone is better
    /// than a video without a voice, but nobody should have to guess.
    private func microphoneLeft(_ id: String) {
        guard Self.isRecording, model.hasMicrophone, id == microphoneInUse, let recorder else { return }
        let microphone = model.microphone
        guard let next = Microphones.replacement(for: id) else { return microphone.lose(at: CACurrentMediaTime()) }
        microphoneInUse = next.id
        Task {
            do { try await recorder.useMicrophone(next.id) } catch {
                AppState.debugLog("changing the microphone failed: \(error)")
                return microphone.lose(at: CACurrentMediaTime())
            }
            microphone.news = next.isBuiltIn ? MicrophoneModel.switched : String(localized: "Now using \(next.name)")
            // Only believe it when sound arrives.
            try? await Task.sleep(for: .seconds(6))
            guard microphoneInUse == next.id, Self.isRecording else { return }
            if recorder.voiceIsAway > 2 { microphone.lose(at: CACurrentMediaTime()) } else { microphone.news = nil }
        }
    }

    // MARK: - Camera

    /// The person on the screen as soon as the switch is on, so that they can see
    /// themselves and move the round window before it starts.
    private func watchCamera() {
        model.cameras = Cameras.all()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observe(.default, name) { [weak self] note in
                guard let self, let device = note.object as? AVCaptureDevice, device.hasMediaType(.video) else { return }
                model.cameras = Cameras.all()
                if name == AVCaptureDevice.wasDisconnectedNotification { cameraLeft(device.uniqueID) }
            }
        }
        cameraChoice = preferences.$recordCamera.combineLatest(preferences.$cameraID).sink { [weak self] isOn, id in self?.showPerson(isOn, id) }
    }

    private func showPerson(_ isOn: Bool, _ id: String) {
        // Permission is asked for at the switch, which comes here again.
        guard isOn, let area = area(), TestRun.isActive || Cameras.isAllowed && Cameras.device(id) != nil else {
            closeBubble()
            closeCamera()
            if isOn, !TestRun.isActive, !Cameras.isAllowed { askForCamera(id) }
            return
        }
        if !TestRun.isActive {
            let feed = camera ?? CameraFeed()
            camera = feed
            feed.start(id) { [weak self] in self?.bubble?.isReady() }
        }
        guard bubble == nil else { return }
        let bubble = FaceBubble(camera, area: area, place: preferences.recordFacePlace, size: preferences.recordFaceSize)
        bubble.onMove = { [weak self] place in
            self?.preferences.recordFacePlace = place
            self?.recorder?.moveFace(to: place)
        }
        self.bubble = bubble
        // The bar with the buttons stays on top.
        bar?.orderFrontRegardless()
        #if DEBUG
        if let picture = Self.testPerson { bubble.testShow(picture) }
        #endif
    }

    private func askForCamera(_ id: String) {
        Task {
            guard await Cameras.ask() else {
                preferences.recordCamera = false
                return HUD.show(icon: "person.crop.circle", "The camera is off for Captura in System Settings", duration: 4)
            }
            if model.phase == .setup, Self.active === self, cameraChoice != nil { showPerson(preferences.recordCamera, id) }
        }
    }

    private func cameraLeft(_ id: String) {
        guard let camera, camera.deviceID == id else { return }
        guard Self.isRecording else { return showPerson(preferences.recordCamera, preferences.cameraID) }
        // What was filmed until now stays in the video.
        closeBubble()
        closeCamera()
        recorder?.endFace()
        HUD.show(icon: "person.crop.circle", "The camera is gone. The recording goes on without it", duration: 5, untilSeen: true)
    }

    private func closeBubble() {
        bubble?.close()
        bubble = nil
    }

    private func closeCamera() {
        camera?.stop()
        camera = nil
    }

    static func microphoneAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    // MARK: - Menu bar item

    /// Always reachable, even when the bar sits behind a full screen app.
    private func showStatusItem() {
        // Not in the menu bar of whoever uses this Mac during a test.
        guard !TestRun.isActive else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.toolTip = String(localized: "Stop and save the recording")
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        statusItem = item
        updateStatusItem()
    }

    private func updateStatusItem() {
        let paused = model.phase == .paused
        statusItem?.button?.title = " " + RecordingModel.clock(model.elapsed)
        statusItem?.button?.image = NSImage(
            systemSymbolName: paused ? "pause.circle.fill" : "stop.circle.fill",
            accessibilityDescription: paused ? String(localized: "Recording paused") : String(localized: "Recording")
        )?.withSymbolConfiguration(.init(paletteColors: [.white, paused ? .systemGray : .systemRed]))
    }

    private func removeStatusItem() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    @objc private func statusItemClicked() { stop() }

    // MARK: - Panels

    /// Marks what is being recorded, before and during.
    private func showBorder() {
        guard let frame = targetFrame() else { return }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        Self.float(panel)
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RecordingBorder(model: model))
        panel.orderFrontRegardless()
        border = panel

        // Windows move; keep the frame on them.
        guard case .window = target else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let border = self.border else { return }
                guard let frame = self.targetFrame() else { border.alphaValue = 0; self.bubble?.follow(nil); return }
                border.alphaValue = 1
                if border.frame != frame { border.setFrame(frame, display: true) }
                self.bubble?.follow(self.area())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        followTimer = timer
    }

    private func hideBorder() {
        followTimer?.invalidate()
        followTimer = nil
        border?.orderOut(nil)
        border = nil
    }

    /// The border's frame, or nil when the window is not on screen.
    private func targetFrame() -> NSRect? {
        if case .screen = target { return screen.frame.insetBy(dx: 2, dy: 2) }
        return area()?.insetBy(dx: -7, dy: -7)
    }

    /// What is recorded, on the screen. Nil when the window is not there.
    private func area() -> NSRect? {
        switch target {
        case .region(let region): return region.cocoaRect
        case .screen: return screen.frame
        case .window(let id):
            guard let frame = Self.window(id)?.frame else { return nil }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            return NSRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
        }
    }

    /// Name and frame (top-left origin) of a visible window.
    private static func window(_ id: CGWindowID) -> (name: String, frame: CGRect)? {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
        guard let info, info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = info[kCGWindowBounds as String],
              let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary) else { return nil }
        return (info[kCGWindowOwnerName as String] as? String ?? String(localized: "Window"), frame)
    }

    /// The big number goes where people are looking: on what gets recorded.
    private func showCountdown() {
        let area = targetFrame() ?? screen.frame
        let side: CGFloat = min(220, max(120, min(area.width, area.height) * 0.6))
        let panel = NSPanel(
            contentRect: NSRect(x: area.midX - side / 2, y: area.midY - side / 2, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        Self.float(panel)
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: CountdownNumber(model: model, side: side))
        panel.orderFrontRegardless()
        countdownPanel = panel
    }

    private func showBar() {
        let view = RecordingBar(
            model: model, preferences: preferences,
            onRecord: { [weak self] in self?.startPressed() },
            onPause: { [weak self] in self?.togglePause() },
            onStop: { [weak self] in self?.stop() },
            onDiscard: { [weak self] in self?.discard() },
            // Not from inside the layout pass that reported the size.
            onChangeTarget: { [weak self] in
                guard let self, model.phase == .setup else { return }
                close()
                onChangeTarget()
            },
            onResize: { [weak self] size in DispatchQueue.main.async { self?.placeBar(size) } }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        let panel = KeyableOverlayWindow(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        Self.float(panel)
        panel.isMovableByWindowBackground = true
        // Captura is never the active app here, and macOS hides tooltips of
        // inactive apps unless told otherwise.
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.contentView = hosting
        bar = panel
        placeBar(hosting.fittingSize)
        panel.makeKeyAndOrderFront(nil)

        // Return records and Esc cancels, but only before recording starts:
        // after that the keyboard belongs to whatever is being recorded.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === bar else { return event }
            switch (event.keyCode, model.phase) {
            case (36, .setup), (76, .setup): startPressed(); return nil
            case (53, .setup), (53, .countdown): close(); return nil
            default: return event
            }
        }
    }

    private var barWidth: CGFloat?

    /// Under the area when there is room, else above it, else inside its
    /// bottom edge; bottom center for whole screens and windows. Later size
    /// changes keep the center, wherever the user dragged it.
    private func placeBar(_ size: CGSize) {
        guard let bar, size.width > 1, size.height > 1 else { return }
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        var origin: NSPoint
        if let barWidth {
            // From the last width we set: the panel may already have grown.
            origin = NSPoint(x: bar.frame.minX + (barWidth - size.width) / 2, y: bar.frame.minY)
        } else if case .region(let region) = target {
            let area = region.cocoaRect
            // The bar brings 10 points of its own air.
            origin = NSPoint(x: area.midX - size.width / 2, y: area.minY - size.height - 10)
            if origin.y < bounds.minY { origin.y = area.maxY + 16 }
            if origin.y + size.height > bounds.maxY { origin.y = area.minY + 20 }
        } else {
            origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.minY + 48)
        }
        barWidth = size.width
        origin.x = min(max(origin.x, bounds.minX), bounds.maxX - size.width)
        origin.y = min(max(origin.y, bounds.minY), bounds.maxY - size.height)
        bar.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    #if DEBUG
    /// Drives the bar without mouse or keyboard, for `--test-flow`.
    static func testRecord() { active?.startPressed() }
    static func testDiscard() { active?.discard() }
    static func testClose() { active?.close() }
    static func testChangeTarget() {
        let change = active?.onChangeTarget
        active?.close()
        change?()
    }
    static func testPause() { active?.togglePause() }
    /// Instead of a camera.
    static var testPerson: CGImage?
    static var testBubble: FaceBubble? { active?.bubble }
    static func testFace(_ picture: CVPixelBuffer) { active?.recorder?.receive(face: picture, at: CMClockGetTime(CMClockGetHostTimeClock())) }
    static func testPress(_ keys: String) { active?.recorder?.notePress(keys, ago: 0) }
    /// `point` is in points over all displays, from the top left.
    static func testClick(at point: CGPoint) { active?.recorder?.noteClick(at: point, ago: 0) }
    /// Looks like a running recording without recording, for the gallery.
    static func galleryRunning(line: String? = nil) {
        guard let model = active?.model else { return }
        active?.releaseEscape()
        model.hasMicrophone = active?.preferences.recordMicrophone ?? false
        model.microphone.level = line == nil ? 0.62 : 0
        model.microphone.news = line
        if model.phase != .recording { model.start() }
        model.phase = .recording
    }
    static var testIsCounting: Bool { active?.model.phase == .countdown }
    static var testTarget: String? { active?.model.target }
    static func testInterrupt(_ error: Error?) { active?.interrupted(error) }
    static func testLevel(_ level: Double?) { active?.model.microphone.level = level }
    #endif

    private static func float(_ panel: NSPanel) {
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false
    }
}

// MARK: - Model

@MainActor
final class RecordingModel: ObservableObject {
    enum Phase { case setup, countdown, starting, recording, paused, finishing }

    @Published var phase = Phase.setup
    @Published var countdown = 3
    /// The voice is in this recording.
    var hasMicrophone = false
    let microphone = MicrophoneModel()
    @Published var cameras: [Microphones.Device] = []
    /// What is being recorded, in words.
    var target = ""
    private var before: TimeInterval = 0
    private var since: Date?

    var elapsed: TimeInterval { before + (since.map { Date().timeIntervalSince($0) } ?? 0) }

    func start() { since = Date() }
    func pause() { before = elapsed; since = nil }

    nonisolated static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Views

private struct RecordingBorder: View {
    @ObservedObject var model: RecordingModel

    var body: some View {
        AreaFrame(
            color: model.phase == .recording ? Design.live : .white
        )
    }
}

private struct CountdownNumber: View {
    @ObservedObject var model: RecordingModel
    let side: CGFloat

    var body: some View {
        Text("\(model.countdown)")
            .font(.system(size: side * 0.42, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .contentTransition(Design.reducesMotion ? .identity : .numericText(countsDown: true))
            .animation(Design.reducesMotion ? nil : .snappy, value: model.countdown)
            .frame(width: side * 0.8, height: side * 0.8)
            .background(Circle().fill(Design.graphite.opacity(0.82)))
            .frame(width: side, height: side)
    }
}

private struct RecordingBar: View {
    @ObservedObject var model: RecordingModel
    @ObservedObject var preferences: Preferences
    let onRecord: () -> Void
    let onPause: () -> Void
    let onStop: () -> Void
    let onDiscard: () -> Void
    let onChangeTarget: () -> Void
    let onResize: (CGSize) -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .setup: setup
            case .countdown, .starting: countdown
            case .recording, .paused: running
            case .finishing:
                ProgressView().controlSize(.small).padding(.leading, 8)
                Text("Saving\u{2026}").font(.system(size: 13, weight: .medium)).padding(.trailing, 10)
            }
        }
        .padding(Bar.padding)
        .frame(height: Bar.height)
        .floatingBar(hasShadow: true)
        .padding(10)
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size) { onResize($0) }
    }

    @ViewBuilder private var setup: some View {
        BarIcon(icon: "xmark", label: "Cancel", keys: "Esc", action: onDiscard)
        Button(action: onChangeTarget) {
            Text(model.target)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Design.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .hint("Choose something else")
        separator
        BarToggle(
            on: "mic.fill", off: "mic.slash.fill", text: "Microphone", onWords: "Microphone on", offWords: "Microphone off", microphone: model.microphone, isOn: $preferences.recordMicrophone
        )
            .hint("Record your voice")
        BarToggle(on: "person.crop.circle.fill", off: "person.crop.circle", text: "Camera", onWords: "Camera on", offWords: "Camera off", isOn: Binding(
            get: { preferences.recordCamera }, set: { RecordingWishes.camera($0, preferences) }
        ))
            .hint("Show yourself in the video")
        BarToggle(on: "speaker.wave.2.fill", off: "speaker.slash.fill", text: "Mac sound", onWords: "Mac sound on", offWords: "Mac sound off", isOn: $preferences.recordSystemAudio)
            .hint("Record what the Mac plays")
        separator
        Menu("Options") {
            Picker("Quality", selection: $preferences.recordQuality) {
                ForEach(RecordingQuality.allCases) { quality in
                    Text(quality.title).tag(quality)
                }
            }
            .pickerStyle(.inline)
            Divider()
            MicrophoneMenu(model: model.microphone, chosen: $preferences.microphoneID)
            DeviceMenu(title: "Camera", devices: model.cameras, chosen: $preferences.cameraID)
            Divider()
            Toggle("Show the pointer", isOn: $preferences.recordCursor)
            Toggle("Highlight clicks", isOn: $preferences.recordClicks)
                .disabled(!preferences.recordCursor)
            Toggle("Zoom in on clicks", isOn: $preferences.recordZoom)
            Toggle("Show shortcuts", isOn: Binding(get: { preferences.recordKeys }, set: { RecordingWishes.keys($0, preferences) }))
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 12, weight: .medium))
        .fixedSize()

        Button(action: onRecord) { Label("Record", systemImage: "circle.fill") }
            .buttonStyle(.ink(.live, height: Bar.control))
            .labelStyle(BarLabel())
            .hint("Start recording", String(localized: "Return"))
    }

    @ViewBuilder private var countdown: some View {
        BarIcon(icon: "xmark", label: "Cancel", keys: "Esc", action: onDiscard)
        Text(model.phase == .countdown ? "Starting in \(model.countdown)" : "Starting\u{2026}")
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
        Text("Esc to cancel")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.trailing, 6)
    }

    @ViewBuilder private var running: some View {
        let paused = model.phase == .paused
        BarIcon(icon: "trash", label: "Stop and move to the Trash", action: onDiscard)
        separator
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            HStack(spacing: 7) {
                Circle().fill(paused ? .white : Design.live).frame(width: 9, height: 9)
                Text(paused ? "Paused \(RecordingModel.clock(model.elapsed))" : .plain(RecordingModel.clock(model.elapsed)))
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
        }
        if model.hasMicrophone { MicrophoneState(model: model.microphone, isPaused: paused) }
        if paused {
            Button(action: onPause) { Label("Resume", systemImage: "play.fill") }
                .buttonStyle(.ink(.filled, height: Bar.control))
                .labelStyle(BarLabel())
        } else {
            BarIcon(icon: "pause.fill", label: "Pause", action: onPause)
        }
        // At the end, where Record was.
        Button(action: onStop) { Label("Stop", systemImage: "square.fill") }
            .buttonStyle(.ink(paused ? .plain : .live, height: Bar.control))
            .labelStyle(BarLabel())
            .hint("Stop and save", preferences.recordHotkey?.displayString)
    }

    private var separator: some View {
        Divider().frame(height: 20)
    }
}

/// The devices, in Options. One that is not connected counts as not chosen,
/// and is back when it returns.
private struct MicrophoneMenu: View {
    @ObservedObject var model: MicrophoneModel
    @Binding var chosen: String

    var body: some View { DeviceMenu(title: "Microphone", devices: model.devices, chosen: $chosen) }
}

private struct DeviceMenu: View {
    let title: LocalizedStringResource
    let devices: [Microphones.Device]
    @Binding var chosen: String

    var body: some View {
        Menu(title) {
            Picker(title, selection: Binding(
                get: { Microphones.usable(chosen, among: devices) ?? "" }, set: { chosen = $0 }
            )) {
                Text("The one macOS uses").tag("")
                ForEach(devices) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

/// Beside the time: that the voice arrives, or in words that it does not.
private struct MicrophoneState: View {
    @ObservedObject var model: MicrophoneModel
    let isPaused: Bool

    var body: some View {
        HStack(spacing: 7) {
            MicrophoneIcon(model: model, size: 13).opacity(isPaused ? 0.4 : 1)
            if let line = model.line, !isPaused {
                Text(line).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.line.map { .plain($0) } ?? "The microphone is on")
    }
}

private struct BarLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 9, weight: .bold))
            configuration.title
        }
    }
}

/// Says in words what is on: a demo recorded without sound by accident is
/// not something you can fix afterwards.
private struct BarToggle: View {
    let on: String
    let off: String
    let text: LocalizedStringResource
    /// Whole, because "on" is not the same word for everything in every language.
    let onWords: LocalizedStringResource, offWords: LocalizedStringResource
    var microphone: MicrophoneModel?
    @Binding var isOn: Bool
    @State private var hovered = false

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 5) {
                if isOn, let microphone {
                    MicrophoneIcon(model: microphone)
                } else {
                    Image(systemName: isOn ? on : off).font(.system(size: 12, weight: .semibold))
                }
                Text(isOn ? onWords : offWords).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.white.opacity(isOn ? 1 : 0.85))
            .padding(.horizontal, 10)
            .frame(height: Bar.control)
            .background(Capsule().fill(.white.opacity(isOn ? 0.22 : hovered ? 0.12 : 0)))
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(text)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}
