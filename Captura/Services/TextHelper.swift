import AppKit
import IOKit.ps
import Vision

/// The careful reading of text, in a process of its own.
///
/// macOS builds the reader for every version of an app and throws it away when
/// the disk is nearly full. Building takes half a minute or more, and in that
/// time Vision answers nothing else in the same process, not even the quick
/// reading. It also stays in memory until the process ends. So another process
/// of Captura does it, and Captura itself stays quick and small.
enum TextHelper {
    enum Job: String {
        /// Text to copy, private details, whether it reads a page that is
        /// known, or only building the reader.
        case lines, details, check, prepare
    }
    /// Not the fault of the reader.
    struct Stopped: Error {}

    private static let argument = "--read-text"
    /// Before the answer: a framework can print something too.
    private static let mark = Data("captura-answer:".utf8)

    // MARK: - In the other process

    /// Reads one picture and ends. Before there is an app: no icon, no window,
    /// no settings.
    static func runIfAsked() {
        let words = CommandLine.arguments
        guard let index = words.firstIndex(of: argument), words.count > index + 1, let job = Job(rawValue: words[index + 1]) else { return }
        do {
            let answer: Data
            switch job {
            case .prepare, .check:
                // Words, code and Chinese each have their own reader.
                if job == .prepare { for text in ["func total(_ items: [Item]) -> Int {\n    return sum\n}", "今天早上港口很安静"] {
                    guard let picture = sample(text), try !OCRService.recognize(TextPage(picture), level: .accurate).isEmpty else { exit(1) }
                } }
                // A broken one leaves out most of the long lines.
                let lines = (1...30).map { row in "\(row) " + Array(repeating: "harbour lantern morning", count: row % 3 * 2 + 1).joined(separator: " ") }
                guard let page = sample(lines.joined(separator: "\n")), try OCRService.recognize(TextPage(page), level: .accurate).count >= 27 else { exit(1) }
                answer = Data()
            case .lines: answer = try JSONEncoder().encode(OCRService.recognize(received(words, index), level: .accurate))
            case .details: answer = try JSONEncoder().encode(PrivateDetails.text(in: received(words, index), level: .accurate))
            }
            try FileHandle.standardOutput.write(contentsOf: mark + answer)
            exit(0)
        } catch {
            exit(1)
        }
    }

    private static func received(_ words: [String], _ index: Int) throws -> TextPage {
        guard words.count > index + 3, let width = Int(words[index + 2]), let height = Int(words[index + 3]),
              let data = try FileHandle.standardInput.readToEnd(), data.count == width * height * 4, let provider = CGDataProvider(data: data as CFData),
              let picture = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw CocoaError(.fileReadCorruptFile) }
        return TextPage(picture, isSmall: words.last == "small")
    }

    // MARK: - In Captura

    static func lines(in page: TextPage) async throws -> [RecognizedTextBlock] { try JSONDecoder().decode([RecognizedTextBlock].self, from: await run(.lines, page)) }
    static func details(in page: TextPage) async throws -> PrivateDetails.Found { try JSONDecoder().decode(PrivateDetails.Found.self, from: await run(.details, page)) }
    static func isHealthy() async -> Bool { (try? await run(.check)) != nil }

    /// One after the other: two that build the reader at the same time only take longer.
    @MainActor private static var last: Task<Data, Error>?

    @MainActor private static func run(_ job: Job, _ page: TextPage? = nil) async throws -> Data {
        let before = last
        let task = Task.detached(priority: job == .prepare ? .utility : .userInitiated) {
            _ = await before?.result
            try Task.checkCancellation()
            return try await start(job, page)
        }
        last = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func start(_ job: Job, _ page: TextPage?) async throws -> Data {
        // The app can have been moved since it was opened.
        let places = [Bundle.main.executableURL, Bundle.main.executableURL.flatMap { old in
            NSRunningApplication.current.bundleURL?.appending(path: "Contents/MacOS/\(old.lastPathComponent)")
        }]
        guard let program = places.compactMap({ $0 }).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { throw Stopped() }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = program
        process.arguments = [argument, job.rawValue] + (page.map { ["\($0.picture.width)", "\($0.picture.height)", $0.isSmall ? "small" : "large"] } ?? [])
        process.qualityOfService = job == .prepare ? .utility : .userInitiated
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, FileHandle.nullDevice)
        do { try process.run() } catch { throw Stopped() }
        // Without this Captura would go down with a helper that ends early.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let limit = Task {
            try await Task.sleep(for: .seconds(300))
            process.terminate()
        }
        defer { limit.cancel() }
        // It goes on when nobody waits any more: stopped in the middle, the
        // reader would never be built.
        do {
            if let page, let pixels = pixels(of: page.picture) { try? input.fileHandleForWriting.write(contentsOf: pixels) }
            try? input.fileHandleForWriting.close()
            let answer = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard !Task.isCancelled, process.terminationReason == .exit else { throw Stopped() }
            guard process.terminationStatus == 0, let start = answer.range(of: mark) else { throw CocoaError(.featureUnsupported) }
            return answer[start.upperBound...]
        }
    }

    private static func pixels(of picture: CGImage) -> Data? {
        let (width, height) = (picture.width, picture.height)
        var data = Data(count: width * height * 4)
        let isDrawn = data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // See-through is white, not black: most text is dark.
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return isDrawn ? data : nil
    }

    // MARK: - The reader

    /// Where macOS keeps the reader for this app.
    private static let files = Bundle.main.bundleIdentifier.flatMap { name in
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "\(name)/com.apple.e5rt.e5bundlecache")
    }

    /// After a reading that failed. With only some of its files left the reader
    /// fails again and again, so they all go and it starts anew.
    ///
    /// Not again and again: on a full disk the new one can be gone in a minute,
    /// and building it is a lot of work.
    @MainActor static func repair(since start: Date) async -> Bool {
        guard !TestRun.isActive, let files else { return false }
        if let lastRepair, lastRepair > start { return true }
        guard lastRepair.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return false }
        lastRepair = Date()
        // In the same row as the readings: another one may be building it.
        let before = last
        let task = Task.detached {
            _ = await before?.result
            try? FileManager.default.removeItem(at: files)
            return Data()
        }
        last = Task { await task.value }
        _ = await task.value
        return true
    }
    @MainActor private static var lastRepair: Date?

    private static var isThere: Bool {
        guard let files, let all = FileManager.default.enumerator(at: files, includingPropertiesForKeys: nil) else { return false }
        return all.contains { ($0 as? URL)?.pathExtension == "e5" }
    }

    private static let version: String = {
        let built = (try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath ?? ""))?[.modificationDate] as? Date
        return "\(built?.timeIntervalSince1970 ?? 0) \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }()

    /// Builds the reader when it is not there, while somebody still chooses
    /// what to read.
    @MainActor static func prepare() {
        guard !TestRun.isActive, UserDefaults.captura.string(forKey: "preparedText") != version || !isThere else { return }
        Task {
            if (try? await run(.prepare)) != nil { UserDefaults.captura.set(version, forKey: "preparedText") }
        }
    }

    /// Once for every new version, and only when nobody hears a fan or loses
    /// battery. Never again on a clock: macOS may throw it away at any time.
    @MainActor static func prepareNewVersion() {
        guard UserDefaults.captura.string(forKey: "preparedText") != version else { return }
        Task {
            try? await Task.sleep(for: .seconds(90), tolerance: .seconds(20))
            let state = ProcessInfo.processInfo
            let power = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String?
            guard power == kIOPMACPowerKey, !state.isLowPowerModeEnabled, state.thermalState == .nominal || state.thermalState == .fair else { return }
            prepare()
        }
    }

    private static func sample(_ text: String) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: 1_300, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1_300, height: 900))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(in: NSRect(x: 30, y: 10, width: 1_250, height: 880), withAttributes: [.font: NSFont.systemFont(ofSize: 20)])
        return context.makeImage()
    }
}
