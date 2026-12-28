import AppIntents
import AppKit

// The actions of Captura in Apple's Shortcuts app. They press the same buttons
// as the keyboard shortcuts. No ready-made phrases: Siri must never take a
// picture by accident.

enum ScreenPart: String, AppEnum {
    case area, window, screen, same

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Part of the Screen"
    static let caseDisplayRepresentations: [ScreenPart: DisplayRepresentation] = [
        .area: "Area", .window: "Window", .screen: "Whole screen", .same: "The same area again",
    ]
}

struct TakeScreenshotIntent: AppIntent {
    static let title: LocalizedStringResource = "Take a Screenshot"
    static let description = IntentDescription("Takes a picture of an area, a window or the whole screen, and gives it back as a file.")
    static var parameterSummary: some ParameterSummary { Summary("Take a screenshot: \(\.$part)") }

    @Parameter(title: "What", default: .area) var part: ScreenPart

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        .result(value: IntentFile(fileURL: try await AppState.ready().screenshot(of: part)))
    }
}

struct CopyTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Text from the Screen"
    static let description = IntentDescription("Reads the text in an area you choose. It is copied, and given back.")

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await AppState.ready().screenText())
    }
}

struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Recording"
    static let description = IntentDescription("Asks what to record, and goes on when the recording is running.")

    @MainActor func perform() async throws -> some IntentResult {
        try await AppState.ready().beginRecording()
        return .result()
    }
}

struct StopRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription("Stops the recording and gives back the video.")

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        .result(value: IntentFile(fileURL: try await AppState.ready().endRecording()))
    }
}

enum ShortcutProblem: Error, CustomLocalizedStringResourceConvertible {
    case canceled, other, busy, failed, noPermission, noArea, noText, unreadable, recording, notRecording

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .canceled: "You canceled, so there is nothing to give back."
        case .other: "You chose something else, so there is nothing to give back."
        case .busy: "Captura is busy. Finish that first and try again."
        case .failed: "The picture could not be taken. Please try again."
        case .noPermission: "Captura may not see the screen yet. Allow it in the window of Captura and try again."
        case .noArea: "There is no earlier area yet. Take a screenshot of an area once, then this works."
        case .noText: "There is no text in that area."
        case .unreadable: "The text could not be read. Please try again."
        case .recording: "Captura is already recording."
        case .notRecording: "Captura is not recording."
        }
    }
}

/// Somebody waits for what comes out of a capture.
@MainActor
final class CaptureRequest {
    enum Answer { case picture(HistoryItem), text(String), problem(ShortcutProblem) }
    var answer: Answer?
    /// Between the choice and the answer nothing is on the screen.
    var isTaking = false
}

@MainActor
extension AppState {
    /// Shortcuts can start Captura just for this.
    static func ready() async throws -> AppState {
        for _ in 0..<50 where current == nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let current else { throw ShortcutProblem.failed }
        return current
    }

    func screenshot(of part: ScreenPart) async throws -> URL {
        if part == .same, captureService.lastRegion == nil { throw ShortcutProblem.noArea }
        let answer = try await ask {
            switch part {
            case .area: hotkeyCapture(.photo, \.areaHotkey)
            case .window: hotkeyCapture(.photo, \.windowHotkey)
            case .screen: startFullscreenCapture()
            case .same: repeatLastCapture()
            }
        }
        // The bar also offers the other kinds.
        guard case .picture(let item) = answer else { throw ShortcutProblem.other }
        guard let file = historyService.exportURL(for: item) else { throw ShortcutProblem.failed }
        return file
    }

    func screenText(to pasteboard: NSPasteboard = .general) async throws -> String {
        guard case .text(let text) = try await ask({ startOCRCapture(to: pasteboard) }) else { throw ShortcutProblem.other }
        return text
    }

    func endRecording() async throws -> URL {
        guard RecordingController.isRecording else { throw ShortcutProblem.notRecording }
        let before = Set(historyService.items.map(\.id))
        toggleRecording()
        while RecordingController.active != nil { try await Task.sleep(for: .milliseconds(100)) }
        // It is in Recents before the recording lets go.
        guard let video = historyService.items.first(where: { $0.isRecording && !before.contains($0.id) }) else { throw ShortcutProblem.failed }
        if let zoom = video.zoom {
            let store = ZoomStore.shared
            await store.finish(zoom)
            // Somebody is covering something in it meanwhile.
            while !store.isReady(zoom), !store.isStuck(zoom, video.url), store.editing.contains(zoom) || store.jobs[zoom] != nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let file = historyService.exportURL(for: video) else { throw ShortcutProblem.failed }
        return file
    }

    /// Asks what to record, and waits for the countdown too.
    func beginRecording() async throws {
        guard !RecordingController.isRecording else { throw ShortcutProblem.recording }
        guard RecordingController.active == nil else { throw ShortcutProblem.busy }
        let answer = try await ask({ self.startRecording() }, isBusy: { self.captureUIBusy || RecordingController.active != nil }, isDone: { RecordingController.isRecording })
        if answer != nil { throw ShortcutProblem.other }
    }

    /// Starts a capture and waits until the person is done with it. There are
    /// many ways to cancel, so that is what is left: nothing on the screen,
    /// and no answer.
    @discardableResult
    func ask(_ start: () -> Void, isBusy: (() -> Bool)? = nil, isDone: () -> Bool = { false }) async throws -> CaptureRequest.Answer? {
        guard request == nil, !captureUIBusy else { throw ShortcutProblem.busy }
        guard ScreenPermissions.hasAccess else {
            // Shows how to allow it.
            start()
            throw ShortcutProblem.noPermission
        }
        let request = CaptureRequest()
        self.request = request
        defer { self.request = nil }
        start()
        var still = 0
        while request.answer == nil, !isDone() {
            do { try await Task.sleep(for: .milliseconds(100)) } catch {
                // Stopped in Shortcuts.
                captureService.dismissSelectionUI()
                CaptureModePicker.hide()
                CountdownHUD.cancel()
                ScrollCaptureController.active?.cancel()
                RecordingController.cancelSetup()
                throw error
            }
            still = request.isTaking || isBusy?() ?? captureUIBusy ? 0 : still + 1
            if still > 8 { throw ShortcutProblem.canceled }
        }
        if case .problem(let problem) = request.answer { throw problem }
        return request.answer
    }
}
