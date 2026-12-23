import AppKit
import AVFoundation
import SwiftUI

/// One recording from the options bar to the finished file.
///
/// Flow: pick a target, a bar appears with the options and a Record button,
/// an optional countdown, then the same bar shows the time with Pause and
/// Stop. Everything drawn here belongs to Captura and is left out of the video.
@MainActor
final class RecordingController {
    private(set) static var active: RecordingController?

    /// Options bar or countdown on screen, or the file is being finished.
    static var isPreparing: Bool {
        guard let phase = active?.model.phase else { return false }
        return phase == .setup || phase == .countdown
    }
    static var isRecording: Bool {
        guard let phase = active?.model.phase else { return false }
        return phase == .recording || phase == .paused
    }

    private let target: RecordingTarget
    private let screen: NSScreen
    private let preferences: Preferences
    private let onFinish: (URL) async -> Void
    private var lock: RecordingFiles.Lock?
    private var wasInterrupted = false
    private let model = RecordingModel()

    private var bar: NSPanel?
    private var border: NSPanel?
    private var statusItem: NSStatusItem?
    private var recorder: ScreenRecorder?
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

    static func begin(
        target: RecordingTarget, preferences: Preferences,
        onChangeTarget: @escaping () -> Void = {}, onFinish: @escaping (URL) async -> Void
    ) {
        guard active == nil else { return }
        let controller = RecordingController(target: target, preferences: preferences, onChangeTarget: onChangeTarget, onFinish: onFinish)
        active = controller
        controller.showBorder()
        controller.showBar()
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
        target: RecordingTarget, preferences: Preferences,
        onChangeTarget: @escaping () -> Void, onFinish: @escaping (URL) async -> Void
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
        model.target = switch target {
        case .region(let region): "\(Int(region.rect.width)) \u{00D7} \(Int(region.rect.height))"
        case .screen: "Whole screen"
        case .window(let id): Self.window(id)?.name ?? "Window"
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
            guard model.phase == .setup else { return }
            if preferences.recordCountdown {
                countdown()
            } else {
                await record()
            }
        }
    }

    private func countdown() {
        model.phase = .countdown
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
        lock = RecordingFiles.Lock(rawURL)
        let recorder = ScreenRecorder(rawURL: rawURL, settings: RecordingSettings(
            quality: preferences.recordQuality,
            fps: preferences.recordFPS,
            systemAudio: preferences.recordSystemAudio,
            microphone: preferences.recordMicrophone,
            showsCursor: preferences.recordCursor,
            showsClicks: preferences.recordClicks
        ))
        recorder.onInterrupted = { [weak self] error in
            MainActor.assumeIsolated {
                AppState.debugLog("recording interrupted: \(String(describing: error))")
                self?.wasInterrupted = true
                self?.stop()
            }
        }
        self.recorder = recorder
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Recording the screen"
        )
        do {
            try await recorder.start(target)
        } catch {
            AppState.debugLog("recording failed to start: \(error)")
            fail((error as? RecordingError)?.errorDescription ?? "Recording could not start, please try again")
            return
        }
        guard RecordingController.active === self else { await recorder.cancel(); return }
        Haptics.tap()
        model.start()
        model.phase = .recording
        showStatusItem()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.everySecond() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // The window closed, or writing failed, while it was starting.
        if wasInterrupted { stop() }
    }

    private func everySecond() {
        updateStatusItem()
        if RecordingFiles.freeSpace(at: RecordingFiles.workingDirectory) < Self.minimumFreeSpace {
            HUD.show(icon: "externaldrive.badge.exclamationmark", "Disk almost full, recording stopped and saved", duration: 5)
            stop()
        }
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
        active.model.phase == .setup ? active.startPressed() : active.stop()
    }

    func stop() {
        guard model.phase == .recording || model.phase == .paused, let recorder else { return }
        model.pause()
        model.phase = .finishing
        timer?.invalidate()
        hideBorder()
        removeStatusItem()
        let folder = preferences.saveDirectory
        Task {
            var saved: URL?
            do {
                _ = try await recorder.stop()
                saved = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder)
            } catch {
                AppState.debugLog("finishing the recording failed: \(error)")
                // Whatever reached the disk can still be opened.
                saved = await RecordingFiles.recover(recorder.rawURL, in: folder)
            }
            hidePanels()
            if let saved {
                // Before letting go: a quit waits for this, and the entry in
                // Recents has to be stored by then.
                await onFinish(saved)
                if saved.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL {
                    HUD.show(
                        icon: "folder.badge.questionmark",
                        "\(folder.lastPathComponent) is not available. Saved in \(saved.deletingLastPathComponent().lastPathComponent)",
                        duration: 6
                    )
                }
            } else {
                HUD.show(icon: "exclamationmark.triangle", "The recording could not be saved. Captura will try again when it restarts", duration: 5)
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
            removeStatusItem()
            Task {
                // To the Trash, not gone: the button sits near Stop.
                _ = try? await recorder.stop()
                let named = RecordingFiles.unusedURL(
                    RecordingFiles.workingDirectory, "Captura \(RecordingFiles.timestamp(Date())) (deleted)", "mov"
                )
                let moved = (try? FileManager.default.moveItem(at: recorder.rawURL, to: named)) != nil
                _ = try? await NSWorkspace.shared.recycle([moved ? named : recorder.rawURL])
                close()
                HUD.show(icon: "trash", "Recording moved to the Trash")
            }
        default:
            break
        }
    }

    private func fail(_ message: String) {
        HUD.show(icon: "exclamationmark.triangle", message, duration: 4)
        close()
    }

    private func close() {
        hidePanels()
        lock?.release()
        lock = nil
        if Self.active === self { Self.active = nil }
        finishWaiters.forEach { $0.resume() }
        finishWaiters.removeAll()
    }

    private func hidePanels() {
        countdownTask?.cancel()
        timer?.invalidate()
        timer = nil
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
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.toolTip = "Stop and save the recording"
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
            accessibilityDescription: paused ? "Recording paused" : "Recording"
        )?.withSymbolConfiguration(.init(paletteColors: [.white, paused ? .systemOrange : .systemRed]))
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
                guard let frame = self.targetFrame() else { border.alphaValue = 0; return }
                border.alphaValue = 1
                if border.frame != frame { border.setFrame(frame, display: true) }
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
        switch target {
        case .region(let region): return region.cocoaRect.insetBy(dx: -7, dy: -7)
        case .screen: return screen.frame.insetBy(dx: 2, dy: 2)
        case .window(let id):
            guard let frame = Self.window(id)?.frame else { return nil }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            return NSRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height).insetBy(dx: -7, dy: -7)
        }
    }

    /// Name and frame (top-left origin) of a visible window.
    private static func window(_ id: CGWindowID) -> (name: String, frame: CGRect)? {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
        guard let info, info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = info[kCGWindowBounds as String],
              let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary) else { return nil }
        return (info[kCGWindowOwnerName as String] as? String ?? "Window", frame)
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
    static func testPause() { active?.togglePause() }
    /// Looks like a running recording without recording, for the gallery.
    static func galleryRunning() {
        active?.model.start()
        active?.model.phase = .recording
    }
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
    /// What is being recorded, in words.
    var target = ""
    private var before: TimeInterval = 0
    private var since: Date?

    var elapsed: TimeInterval { before + (since.map { Date().timeIntervalSince($0) } ?? 0) }

    func start() { since = Date() }
    func pause() { before = elapsed; since = nil }

    static func clock(_ seconds: TimeInterval) -> String {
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
            color: model.phase == .recording ? Design.live : model.phase == .paused ? .orange : .white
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
            .contentTransition(.numericText(countsDown: true))
            .animation(.snappy, value: model.countdown)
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
        BarIcon(icon: "xmark", label: "Cancel (Esc)", action: onDiscard)
        Button(action: onChangeTarget) {
            Text(model.target)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .help("Choose something else")
        separator
        BarToggle(on: "mic.fill", off: "mic.slash.fill", text: "Microphone", isOn: $preferences.recordMicrophone)
            .help("Record your voice")
        BarToggle(on: "speaker.wave.2.fill", off: "speaker.slash.fill", text: "Mac sound", isOn: $preferences.recordSystemAudio)
            .help("Record what the Mac plays")
        separator
        Menu("Options") {
            Picker("Quality", selection: $preferences.recordQuality) {
                ForEach(RecordingQuality.allCases) { quality in
                    Text(quality.title).tag(quality)
                }
            }
            .pickerStyle(.inline)
            Picker("Smoothness", selection: $preferences.recordFPS) {
                Text("30 frames per second").tag(30)
                Text("60 frames per second").tag(60)
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Show the pointer", isOn: $preferences.recordCursor)
            Toggle("Highlight clicks", isOn: $preferences.recordClicks)
                .disabled(!preferences.recordCursor)
            Toggle("Countdown", isOn: $preferences.recordCountdown)
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 12, weight: .medium))
        .fixedSize()

        Button(action: onRecord) { Label("Record", systemImage: "circle.fill") }
            .buttonStyle(.ink(.live, height: Bar.control))
            .labelStyle(BarLabel())
            .help("Start recording (Return)")
    }

    @ViewBuilder private var countdown: some View {
        BarIcon(icon: "xmark", label: "Cancel (Esc)", action: onDiscard)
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
                Circle().fill(paused ? .orange : Design.live).frame(width: 9, height: 9)
                Text((paused ? "Paused " : "") + RecordingModel.clock(model.elapsed))
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(paused ? .orange : .white)
            }
        }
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
            .help(preferences.recordHotkey.map { "Stop and save (\($0.displayString))" } ?? "Stop and save")
    }

    private var separator: some View {
        Divider().frame(height: 20)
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
    let text: String
    @Binding var isOn: Bool
    @State private var hovered = false

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? on : off).font(.system(size: 12, weight: .semibold))
                Text("\(text) \(isOn ? "on" : "off")").font(.system(size: 12, weight: .medium))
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
