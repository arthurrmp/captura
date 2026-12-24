import AppKit
import IOKit.ps

/// The first time a new version of an app reads text, macOS builds the reader
/// for it. On macOS 27 that takes half a minute or more, and until it is done
/// Vision answers nothing else in the same process, not even the fast reading.
///
/// So another process of Captura does it. macOS keeps the result for the app,
/// and Captura itself can go on with the fast reading.
enum TextPreparation {
    private static let argument = "--prepare-text"

    /// Reads a small picture and ends. Before there is an app: no icon, no
    /// window, no settings.
    static func runIfAsked() {
        guard CommandLine.arguments.contains(argument) else { return }
        var isRead = false
        // Words, code and Chinese each have their own reader.
        for text in ["The quick brown fox jumps over the lazy dog", "func total(_ items: [Item]) -> Int {\n    return sum\n}", "今天早上港口很安静"] {
            guard let picture = picture(of: text) else { continue }
            isRead = (try? OCRService.recognize(picture, level: .accurate))?.isEmpty == false || isRead
        }
        exit(isRead ? 0 : 1)
    }

    @MainActor private static var running: Task<Void, Never>?
    /// In this run, or by this version on this macOS before.
    @MainActor private static var isDone = UserDefaults.captura.string(forKey: "preparedText") == version
    private static let version: String = {
        let built = (try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath ?? ""))?[.modificationDate] as? Date
        return "\(built?.timeIntervalSince1970 ?? 0) \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }()

    /// Returns when text can be read quickly. At once when it was prepared.
    @MainActor static func run(quietly: Bool = false) async {
        if let running { return await running.value }
        guard !TestRun.isActive, quietly || !isDone else { return }
        let task = Task {
            let isPrepared = await inAnotherProcess(quietly ? .utility : .userInitiated)
            isDone = isPrepared
            UserDefaults.captura.set(isPrepared ? version : nil, forKey: "preparedText")
        }
        running = task
        await task.value
        running = nil
    }

    static func inAnotherProcess(_ quality: QualityOfService) async -> Bool {
        guard let program = Bundle.main.executableURL else { return false }
        return await withCheckedContinuation { answer in
            let process = Process()
            process.executableURL = program
            process.arguments = [argument]
            process.qualityOfService = quality
            process.terminationHandler = { answer.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { answer.resume(returning: false) }
        }
    }

    /// Once after each start: macOS can throw the result away. It takes a
    /// second when it is still there.
    @MainActor static func startQuietly() {
        Task {
            var pause = 90.0
            while true {
                try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 5))
                if isGoodMoment { return await run(quietly: true) }
                pause = 900
            }
        }
    }

    /// Nobody waits for this, so nobody should hear a fan or lose battery.
    private static var isGoodMoment: Bool {
        let state = ProcessInfo.processInfo
        guard !state.isLowPowerModeEnabled, state.thermalState == .nominal || state.thermalState == .fair else { return false }
        let power = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String?
        let quiet = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return power == kIOPMACPowerKey || quiet > 120
    }

    private static func picture(of text: String) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: 900, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 200))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(in: NSRect(x: 30, y: 10, width: 840, height: 170), withAttributes: [.font: NSFont.systemFont(ofSize: 32)])
        return context.makeImage()
    }
}
