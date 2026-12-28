import AppKit
import IOKit.ps
import Vision

/// Reading text, in a process of its own.
///
/// macOS builds the careful reader for every version of an app and throws it
/// away when the disk is nearly full. Building takes half a minute or more, and
/// in that time Vision answers nothing else in the same process, not even the
/// quick reading. What Vision loads, also for the quick one, stays in memory
/// until the process ends: 50 MB and more. So other processes of Captura do it,
/// one for each question, and Captura itself stays quick and small.
enum TextHelper {
    enum Job: String {
        /// Text to copy, private details, whether it reads a page that is
        /// known, or only building the reader.
        case lines, details, check, prepare
        /// These answer at once. `places` is where the QR codes are, for the
        /// editor, and `things` what its background can be taken away from.
        case quickLines, quickDetails, codes, places, faces, things
        /// The words of many files, for the search in Recents.
        case files
    }
    /// Not the fault of the reader.
    struct Stopped: Error { var hasStarted = true }

    private static let argument = "--read-text"
    /// Before the answer: a framework can print something too.
    private static let mark = Data("captura-answer:".utf8)

    // MARK: - In the other process

    /// Reads one picture and ends. Before there is an app: no icon, no window,
    /// no settings.
    static func runIfAsked() {
        let words = CommandLine.arguments
        guard let index = words.firstIndex(of: argument), words.count > index + 1, let job = Job(rawValue: words[index + 1]) else { return }
        // No longer than Captura waits, also when Captura itself is gone.
        alarm(300)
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
            case .lines, .quickLines: answer = try JSONEncoder().encode(OCRService.recognize(received(words, index), level: job == .lines ? .accurate : .fast))
            case .details, .quickDetails: answer = try JSONEncoder().encode(PrivateDetails.text(in: received(words, index), level: job == .details ? .accurate : .fast))
            case .codes: answer = try JSONEncoder().encode(OCRService.codes(in: received(words, index).picture))
            case .places: answer = try JSONEncoder().encode(OCRService.places(ofCodesIn: received(words, index).picture))
            case .faces: answer = try JSONEncoder().encode(PrivateDetails.faces(in: received(words, index).picture))
            case .things: answer = try PropertyListEncoder.binary.encode(PictureThings.look(at: received(words, index).picture))
            case .files:
                let files = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readToEnd() ?? Data())
                for (index, file) in files.enumerated() {
                    alarm(120)
                    let text = autoreleasepool { NSImage(contentsOfFile: file).flatMap { TextPage($0) }.flatMap { try? OCRService.words(in: $0) } }
                    try FileHandle.standardOutput.write(contentsOf: mark + JSONEncoder().encode(FileWords(index: index, text: text)) + Data("\n".utf8))
                }
                exit(0)
            }
            try FileHandle.standardOutput.write(contentsOf: mark + answer)
            exit(0)
        } catch {
            exit(1)
        }
    }

    private static func received(_ words: [String], _ index: Int) throws -> TextPage {
        guard words.count > index + 3, let width = Int(words[index + 2]), let height = Int(words[index + 3]),
              let picture = SharedPicture.picture(in: STDIN_FILENO, width: width, height: height) else { throw CocoaError(.fileReadCorruptFile) }
        return TextPage(picture, isSmall: words.last == "small")
    }

    // MARK: - In Captura

    static func lines(in page: TextPage) async throws -> [RecognizedTextBlock] { try JSONDecoder().decode([RecognizedTextBlock].self, from: await run(.lines, page)) }
    static func details(in page: TextPage) async throws -> PrivateDetails.Found { try JSONDecoder().decode(PrivateDetails.Found.self, from: await run(.details, page)) }
    static func places(ofCodesIn page: TextPage) async throws -> [FoundCode] {
        try await Task.detached(priority: .utility) { try now(.places, page) { try OCRService.places(ofCodesIn: page.picture) } }.value
    }
    static func things(in page: TextPage) async throws -> PictureThings {
        try await Task.detached(priority: .userInitiated) {
            do { return try PropertyListDecoder().decode(PictureThings.self, from: answer(.things, page)) } catch let problem as Stopped where !problem.hasStarted { return try PictureThings.look(at: page.picture) }
        }.value
    }
    static func isHealthy() async -> Bool { (try? await run(.check)) != nil }

    /// Not in the row with the careful ones, which can take a minute. When no
    /// other process starts, Captura looks by itself.
    static func now<Answer: Decodable>(_ job: Job, _ page: TextPage, orHere here: () throws -> Answer) throws -> Answer {
        do { return try JSONDecoder().decode(Answer.self, from: answer(job, page)) } catch let problem as Stopped where !problem.hasStarted { return try here() }
    }

    private struct FileWords: Codable { let index: Int; let text: String? }

    /// All in one process, quietly. `each` gets the words of a file as soon as
    /// they are there, nil when it could not be read.
    static func words(in files: [URL], each: @escaping @Sendable (Int, String?) async -> Void) async throws {
        // Stopped while it builds, the reader would never be there.
        if !isBuilt {
            _ = try await run(.prepare)
            UserDefaults.captura.set(version, forKey: "preparedText")
        }
        guard let program else { throw Stopped(hasStarted: false) }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = program
        process.arguments = [argument, Job.files.rawValue]
        process.qualityOfService = .utility
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, FileHandle.nullDevice)
        do { try process.run() } catch { throw Stopped(hasStarted: false) }
        // When the other process is gone already, writing to it must not end Captura.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try await withTaskCancellationHandler {
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(files.map(\.path)))
            try input.fileHandleForWriting.close()
            for try await line in output.fileHandleForReading.bytes.lines {
                guard let start = line.range(of: String(decoding: mark, as: UTF8.self)),
                      let words = try? JSONDecoder().decode(FileWords.self, from: Data(line[start.upperBound...].utf8)) else { continue }
                await each(words.index, words.text)
            }
            try Task.checkCancellation()
        } onCancel: { process.terminate() }
    }

    /// The app can have been moved since it was opened.
    private static var program: URL? {
        [Bundle.main.executableURL, Bundle.main.executableURL.flatMap { old in
            NSRunningApplication.current.bundleURL?.appending(path: "Contents/MacOS/\(old.lastPathComponent)")
        }].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// One after the other: two that build the reader at the same time only take longer.
    @MainActor private static var last: Task<Data, Error>?

    @MainActor private static func run(_ job: Job, _ page: TextPage? = nil) async throws -> Data {
        let before = last
        let task = Task.detached(priority: job == .prepare ? .utility : .userInitiated) {
            _ = await before?.result
            try Task.checkCancellation()
            return try answer(job, page)
        }
        last = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func answer(_ job: Job, _ page: TextPage?) throws -> Data {
        guard let program else { throw Stopped(hasStarted: false) }
        let process = Process(), output = Pipe()
        process.executableURL = program
        process.arguments = [argument, job.rawValue] + (page.map { ["\($0.picture.width)", "\($0.picture.height)", $0.isSmall ? "small" : "large"] } ?? [])
        process.qualityOfService = job == .prepare ? .utility : .userInitiated
        process.standardInput = FileHandle.nullDevice
        if let page {
            guard let shared = page.shared.file else { throw Stopped(hasStarted: false) }
            process.standardInput = shared
        }
        (process.standardOutput, process.standardError) = (output, FileHandle.nullDevice)
        do { try process.run() } catch { throw Stopped(hasStarted: false) }
        let limit = DispatchWorkItem { [weak process] in process?.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 300, execute: limit)
        defer { limit.cancel() }
        // It goes on when nobody waits any more: stopped in the middle, the
        // reader would never be built.
        let answer = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard !Task.isCancelled, process.terminationReason == .exit else { throw Stopped() }
        guard process.terminationStatus == 0, let start = answer.range(of: mark) else { throw CocoaError(.featureUnsupported) }
        return answer[start.upperBound...]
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

    static var isBuilt: Bool { UserDefaults.captura.string(forKey: "preparedText") == version && isThere }

    /// Builds the reader when it is not there, while somebody still chooses
    /// what to read.
    @MainActor static func prepare() {
        guard !TestRun.isActive, !isBuilt else { return }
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
            if hasPowerToSpare { prepare() }
        }
    }

    /// Nobody hears a fan or loses battery.
    static var hasPowerToSpare: Bool {
        let state = ProcessInfo.processInfo
        let power = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String?
        return power == kIOPMACPowerKey && !state.isLowPowerModeEnabled && (state.thermalState == .nominal || state.thermalState == .fair)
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

private extension PropertyListEncoder {
    /// For what is mostly bytes: JSON would write them as text.
    static var binary: PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }
}

/// A picture that other processes of Captura can read, without a copy for each.
/// It lies in memory that has no name, so nobody else can open it, never on the
/// disk, and it is gone with the last one who has it.
final class SharedPicture: @unchecked Sendable {
    private let picture: CGImage
    private let lock = NSLock()
    private var made: FileHandle?

    init(_ picture: CGImage) { self.picture = picture }

    /// Made when the first one asks. Nil when there is no memory for it.
    var file: FileHandle? {
        lock.lock()
        defer { lock.unlock() }
        if made == nil { made = Self.share(picture) }
        return made
    }

    private static func share(_ picture: CGImage) -> FileHandle? {
        let (width, height) = (picture.width, picture.height), bytes = width * height * 4
        // The system function takes any number of arguments, which Swift cannot
        // call by its name.
        typealias Open = @convention(c) (UnsafePointer<CChar>, Int32, mode_t) -> Int32
        guard bytes > 0, let open = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open").map({ unsafeBitCast($0, to: Open.self) }) else { return nil }
        let name = "/captura-\(UUID().uuidString.prefix(18))", file = open(name, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard file >= 0 else { return nil }
        shm_unlink(name)
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard ftruncate(file, off_t(bytes)) == 0 else { return nil }
        // A few rows at a time, and each lets go of its memory: a long page would
        // take 400 MB here, which Captura itself never needs.
        let rows = 256
        for top in stride(from: 0, to: height, by: rows) {
            let part = min(rows, height - top), start = top * width * 4, page = start / Int(getpagesize()) * Int(getpagesize()), size = start - page + part * width * 4
            guard let memory = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, file, off_t(page)), memory != MAP_FAILED else { return nil }
            defer { munmap(memory, size) }
            guard let context = CGContext(
                data: memory + (start - page), width: width, height: part, bitsPerComponent: 8, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            // See-through is white, not black: most text is dark.
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: part))
            context.draw(picture, in: CGRect(x: 0, y: top + part - height, width: width, height: height))
        }
        return handle
    }

    /// In the other process, which ends after it has read the picture.
    static func picture(in file: Int32, width: Int, height: Int) -> CGImage? {
        let bytes = width * height * 4
        var about = stat()
        guard bytes > 0, fstat(file, &about) == 0, about.st_size >= bytes, let memory = mmap(nil, bytes, PROT_READ, MAP_SHARED, file, 0), memory != MAP_FAILED,
              let provider = CGDataProvider(dataInfo: nil, data: memory, size: bytes, releaseData: { _, _, _ in }) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}
