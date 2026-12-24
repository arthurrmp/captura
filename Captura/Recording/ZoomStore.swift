import AppKit
import AVFoundation

/// Adds the zoom to finished recordings, and takes it away again.
///
/// The video in the person's folder is always what the player shows. Where it
/// has the zoom, the film without it is kept here for as long as the recording
/// is in Recents. One rule makes every file: the film, seen by the camera (or
/// by none), in the size that was chosen.
@MainActor
final class ZoomStore: ObservableObject {
    static let shared = ZoomStore()

    struct Entry: Codable {
        var activity: RecordingActivity
        /// Seconds.
        var length: Double
        /// Pixels of the film, and of the file made from it.
        var film: CGSize
        var size: CGSize
        var quality: String
        /// What the file is, not what somebody wished: after a crash nothing
        /// is pretended.
        var isOn = false
        var file: FileStamp

        var camera: ZoomCamera {
            ZoomCamera(activity, length: length, most: ZoomCamera.most(points: activity.points, film: film, file: size))
        }
        /// Clicks, but in a picture that is too small to go closer.
        var isTooSmall: Bool { !activity.items.isEmpty && ZoomCamera.most(points: activity.points, film: film, file: size) < ZoomCamera.least }
    }

    /// Whether a file is still the one Captura wrote.
    struct FileStamp: Codable, Equatable {
        var bytes: Int, date: Date

        init?(_ url: URL) {
            guard let now = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let bytes = now[.size] as? Int, let date = now[.modificationDate] as? Date else { return nil }
            (self.bytes, self.date) = (bytes, date)
        }

        func fits(_ url: URL) -> Bool {
            FileStamp(url).map { $0.bytes == bytes && abs($0.date.timeIntervalSince(date)) < 0.01 } ?? false
        }
    }

    struct Job {
        let number: Int
        let isOn: Bool
        /// Nil until the first picture is done.
        var percent: Int?
        fileprivate let task: Task<Void, Never>
    }

    @Published private(set) var jobs: [String: Job] = [:]
    /// Players that show a recording: its film stays.
    var open: Set<String> = []
    /// The file changed; for the picture in Recents.
    var onChange: ((URL, String) -> Void)?

    private let folder: URL
    private var count = 0
    private var copies: [String: (pasteboard: NSPasteboard, change: Int, file: URL)] = [:]
    private var left: Set<String> = []
    /// Quiet limit; the oldest go first.
    var mostBytes = 5_000_000_000

    init(folder: URL? = nil) {
        let base = folder ?? (TestRun.isActive ? TestRun.folder : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        self.folder = base.appendingPathComponent("Captura/Zoom", isDirectory: true)
    }

    // MARK: - What is known about a recording

    private func note(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }
    private func kept(_ id: String) -> URL { folder.appendingPathComponent("\(id).mp4") }

    func entry(_ id: String) -> Entry? {
        (try? Data(contentsOf: note(id))).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }

    /// The recording without the zoom.
    func film(_ id: String, of file: URL) -> URL {
        FileManager.default.fileExists(atPath: kept(id).path) ? kept(id) : file
    }

    /// Remembers the clicks of a new recording. `file` is the film itself.
    func add(_ file: URL, activity: RecordingActivity, size: CGSize, quality: RecordingQuality) async -> String? {
        guard ZoomPainter.shared != nil, file.pathExtension == "mp4", let stamp = FileStamp(file) else { return nil }
        let asset = AVURLAsset(url: file)
        guard let length = try? await asset.load(.duration).seconds,
              let film = try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) else { return nil }
        let id = UUID().uuidString
        let entry = Entry(activity: activity, length: length, film: film, size: size, quality: quality.rawValue, file: stamp)
        return write(entry, id) ? id : nil
    }

    private func write(_ entry: Entry, _ id: String) -> Bool {
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // These can be made again; a backup of them is only large.
            var folder = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
        return (try? JSONEncoder().encode(entry).write(to: note(id), options: .atomic)) != nil
    }

    /// For the player: nil when there is nothing to switch, also because
    /// another app has changed the file since.
    func look(_ id: String, file: URL) -> Entry? {
        guard let entry = entry(id) else { return nil }
        guard jobs[id] != nil || entry.file.fits(file) else {
            // A missing one can be on a disk that is away.
            if FileManager.default.fileExists(atPath: file.path) { forget(id) }
            return nil
        }
        return entry
    }

    // MARK: - Making the file

    /// Makes the file as wished. A newer wish replaces an older one.
    func set(_ isOn: Bool, _ id: String, file: URL) {
        let before = jobs[id]?.task
        before?.cancel()
        count += 1
        let number = count
        let task = Task { [weak self] in
            await before?.value
            // One after the other. It asks again and again, because a cancel
            // must not have to wait for the recording in front.
            while let self, !Task.isCancelled, self.jobs.values.contains(where: { $0.number < number }) { try? await Task.sleep(for: .milliseconds(50)) }
            await self?.work(isOn, id, file, number)
        }
        jobs[id] = Job(number: number, isOn: isOn, task: task)
    }

    /// Until the file of a recording is ready.
    func finish(_ id: String) async {
        while let job = jobs[id] { await job.task.value }
    }

    /// Stops the work on a recording; its file stays as it is.
    func cancel(_ id: String) async {
        guard let job = jobs[id] else { return }
        job.task.cancel()
        await job.task.value
    }

    /// When Captura quits.
    func cancelAll() async {
        for job in jobs.values { job.task.cancel() }
        for id in jobs.keys { await cancel(id) }
    }

    private enum Result { case done, canceled, changed, failed }

    private func work(_ isOn: Bool, _ id: String, _ file: URL, _ number: Int) async {
        var result = Result.canceled
        if !Task.isCancelled {
            do { result = try await make(isOn, id, file, number) } catch {
                if !Task.isCancelled {
                    AppState.debugLog("the zoom could not be made: \(error)")
                    result = .failed
                }
            }
        }
        // Somebody has changed their mind already.
        guard jobs[id]?.number == number else { return }
        jobs[id] = nil
        if let copy = copies.removeValue(forKey: id) { deliver(copy) }
        if result == .done { onChange?(file, id) }
        if result == .failed {
            HUD.show(
                icon: "exclamationmark.triangle",
                isOn ? "The zoom could not be added. The video is saved without it" : "The zoom could not be removed. The video is still saved with it",
                duration: 5, untilSeen: true
            )
        }
        tidy(id)
    }

    private func make(_ isOn: Bool, _ id: String, _ file: URL, _ number: Int) async throws -> Result {
        guard var entry = entry(id) else { return .changed }
        guard entry.file.fits(file) else { return .changed }
        let film = film(id, of: file), camera = isOn ? entry.camera : ZoomCamera()
        let isFilm = camera.steps.isEmpty && entry.film == entry.size
        // It already is what it should be.
        if film == file, isFilm { return .done }
        if film != file, entry.isOn == isOn { return .done }

        let manager = FileManager.default
        let bytes = FileStamp(film)?.bytes ?? 0
        guard RecordingFiles.freeSpace(at: file.deletingLastPathComponent()) > Int64(bytes) + 500_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
        let place = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { try? manager.removeItem(at: place) }
        let made = place.appendingPathComponent(file.lastPathComponent)
        if isFilm {
            try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: film, to: made) }.value
        } else {
            guard let painter = ZoomPainter.shared else { throw RecordingError.noFrames }
            let zoom = VideoTrimmer.Zoom(camera: camera, size: entry.size, bitRate: Self.bitRate(entry, camera, filmBytes: bytes), painter: painter) {
                // A recording needs the Mac more.
                while await RecordingController.isRecording, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
            }
            try await Task.detached(priority: .userInitiated) { [weak self] in
                try await VideoTrimmer.zoom(AVURLAsset(url: film), zoom, into: made) { value in
                    let percent = min(99, Int(value * 100))
                    Task { @MainActor in self?.show(percent, id, number) }
                }
            }.valueWithCancellation
        }
        try Task.checkCancellation()
        // Deleted, renamed or edited meanwhile: then it is not ours to bring back.
        guard entry.file.fits(file) else { return .changed }

        // The film goes to a safe place before the file loses it.
        let needsFilm = !entry.camera.steps.isEmpty, kept = kept(id)
        var isReplaced = false
        defer { if !isReplaced, film == file { try? manager.removeItem(at: kept) } }
        if film == file, needsFilm {
            // Under its name only when it is complete: between two disks this
            // takes a while.
            try? manager.removeItem(at: kept)
            try await Task.detached(priority: .userInitiated) {
                let manager = FileManager.default
                let room = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: kept, create: true)
                defer { try? manager.removeItem(at: room) }
                let part = room.appendingPathComponent(kept.lastPathComponent)
                try manager.copyItem(at: file, to: part)
                try manager.moveItem(at: part, to: kept)
            }.value
        }
        guard let stamp = FileStamp(made), !Task.isCancelled, entry.file.fits(file) else { return .changed }
        let old = entry
        entry.isOn = isOn && needsFilm
        entry.file = stamp
        if !needsFilm { entry.film = entry.size }
        guard write(entry, id) else { throw CocoaError(.fileWriteUnknown) }
        do { _ = try manager.replaceItemAt(file, withItemAt: made) } catch {
            _ = write(old, id)
            throw error
        }
        isReplaced = true
        return .done
    }

    /// What the film itself needs, and more only for the time the camera moves.
    /// Measured on a film of half a minute: 8 MB instead of 14, and even the
    /// worst picture looks the same.
    static func bitRate(_ entry: Entry, _ camera: ZoomCamera, filmBytes: Int) -> Int {
        let quality = RecordingQuality(rawValue: entry.quality) ?? .balanced, length = max(entry.length, 0.1)
        let most = Double(quality.bitRate(size: entry.size, fps: 60)), least = Double(RecordingQuality.small.bitRate(size: entry.size, fps: 30)) / 4
        let film = Double(filmBytes) * 8 / length * min(1, entry.size.width * entry.size.height / max(entry.film.width * entry.film.height, 1))
        return Int(min(most, max(least, film * 1.3 + most * min(1, camera.steps.reduce(0) { $0 + $1.length } / length))))
    }

    private func show(_ percent: Int, _ id: String, _ number: Int) {
        guard let job = jobs[id], job.number == number, job.percent != percent else { return }
        jobs[id]?.percent = percent
    }

    // MARK: - Copying

    /// Copies the video. While its file is still being made the clipboard is
    /// emptied and gets it later: nobody has to wait and press again.
    func copy(_ file: URL, _ id: String?, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        let copy = (pasteboard, pasteboard.changeCount, file)
        guard let id, jobs[id] != nil else { return deliver(copy) }
        copies[id] = copy
        Task {
            try? await Task.sleep(for: .seconds(1))
            if copies[id] != nil { HUD.show(icon: "doc.on.doc", "The video will be copied as soon as it is saved", duration: 3) }
        }
    }

    /// While a cut is made the uncut video must not reach the clipboard. The
    /// waiting copy is taken out for that time, and goes on with the new file.
    func holdCopy(_ id: String) -> (pasteboard: NSPasteboard, change: Int, file: URL)? { copies.removeValue(forKey: id) }

    func goOn(_ copy: (pasteboard: NSPasteboard, change: Int, file: URL)?, _ file: URL, _ id: String?) {
        guard var copy else { return }
        copy.file = file
        if let id, jobs[id] != nil { copies[id] = copy } else { deliver(copy) }
    }

    private func deliver(_ copy: (pasteboard: NSPasteboard, change: Int, file: URL)) {
        // Something else was copied meanwhile.
        guard copy.pasteboard.changeCount == copy.change, FileManager.default.fileExists(atPath: copy.file.path) else { return }
        copy.pasteboard.writeObjects([copy.file as NSURL])
        HUD.show(icon: "doc.on.doc.fill", "Video copied, paste it anywhere")
    }

    // MARK: - Cleaning up

    /// A film that is the same as the file is not needed twice.
    func tidy(_ id: String) {
        guard !open.contains(id), jobs[id] == nil else { return }
        if left.remove(id) != nil { return forget(id) }
        guard let entry = entry(id), !entry.isOn, entry.film == entry.size || entry.camera.steps.isEmpty else { return }
        try? FileManager.default.removeItem(at: kept(id))
    }

    /// The recording is gone, or left Recents.
    func forget(_ id: String) {
        jobs[id]?.task.cancel()
        jobs[id] = nil
        copies[id] = nil
        for file in [kept(id), note(id)] { try? FileManager.default.removeItem(at: file) }
    }

    /// It left Recents, but its file stays. Work that is running is finished,
    /// and an open player goes on.
    func leave(_ id: String) {
        guard !open.contains(id), jobs[id] == nil else { left.insert(id); return }
        forget(id)
    }

    /// Takes away what belongs to no recording in Recents, and the oldest when
    /// it is too much. The newest film always stays.
    func clean(keeping ids: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        func isBusy(_ id: String) -> Bool { open.contains(id) || jobs[id] != nil }
        for file in files {
            let id = file.deletingPathExtension().lastPathComponent
            // A recording that has just ended is not in the list yet.
            if !ids.contains(id), !isBusy(id), Date().timeIntervalSince(date(note(id))) > 600 { forget(id); try? FileManager.default.removeItem(at: file) }
        }
        var bytes = 0
        for film in files.filter({ $0.pathExtension == "mp4" }).sorted(by: { date($0) > date($1) }).dropFirst() {
            bytes += (try? film.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let id = film.deletingPathExtension().lastPathComponent
            if bytes > mostBytes, !isBusy(id) { forget(id) }
        }
    }

    func usedBytes() -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }
}

extension Task where Failure == Error {
    /// A detached task does not notice when its caller is canceled.
    var valueWithCancellation: Success {
        get async throws { try await withTaskCancellationHandler { try await value } onCancel: { cancel() } }
    }
}
