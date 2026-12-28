import AppKit
import AVFoundation

/// Makes the files of recordings that were changed after they ended: with the
/// zoom, cropped, or with marks. And takes all of that away again.
///
/// The video in the person's folder is always what the player shows. Where it
/// was changed, the untouched film is kept here for as long as the recording is
/// in Recents. One rule makes every file: the film, as a `VideoLook` shows it, in
/// the size that was chosen.
@MainActor
final class ZoomStore: ObservableObject {
    static let shared = ZoomStore()

    struct Entry: Sendable {
        var activity: RecordingActivity
        /// Seconds.
        var length: Double
        /// Pixels of the film, and of the file made from it, before a crop.
        var film: CGSize
        var size: CGSize
        var quality: String
        /// What the file has, not what somebody wished: after a crash nothing
        /// is pretended.
        var look = VideoLook()
        /// What it should have. Work that was stopped goes on with this.
        var wanted = VideoLook()
        var file: FileStamp
        /// The file that is just taking the place of the old one. After a crash
        /// one of the two is there.
        var next: Next?
        /// Where the file was when it was last wanted another way, and how to find
        /// it when somebody gives it a new name meanwhile.
        var path: String?
        var place: Data?
        /// Older recordings do not know where somebody clicked.
        var knowsClicks = true
        /// How the file was drawn, see `VideoPieces.version`. Nil: by an older Captura.
        var maker: Int?
        /// Where the person was while it was filmed. Nil: nobody was filmed.
        var face: Face?

        struct Next: Codable { var file: FileStamp, look: VideoLook, film: CGSize; var maker: Int? = nil }

        /// The zoom on the whole picture.
        var camera: ZoomCamera { camera(ZoomCamera.whole, size) }
        /// Clicks, but in a picture that is too small to go closer.
        func isTooSmall(_ part: CGRect, _ size: CGSize) -> Bool { !activity.inside(part).items.isEmpty && most(part, size) < ZoomCamera.least }
        /// The changes are in the file. Until then it can show what somebody
        /// has covered.
        var isReady: Bool { look.edits == wanted.edits }
        /// Only what Captura adds by itself is not in the file: the person, the shortcuts
        /// and the zoom. Nobody would see too much in it.
        var lacksOnlyExtras: Bool {
            var rest = wanted.edits
            (rest.face, rest.keys) = (look.edits.face, look.edits.keys)
            return look.edits == rest && (look.edits.face == nil || look.edits.face == wanted.edits.face) && (wanted.edits.keys || !look.edits.keys)
        }

        private func most(_ part: CGRect, _ size: CGSize, closer: Double? = nil) -> Double {
            ZoomCamera.most(
                points: CGSize(width: activity.points.width * part.width, height: activity.points.height * part.height),
                film: CGSize(width: film.width * part.width, height: film.height * part.height), file: size,
                wish: closer ?? ZoomCamera.usual
            )
        }

        /// The zoom inside a part of the picture. `marks` stay in the view for as
        /// long as they are there. Its times are those of the video.
        func camera(_ part: CGRect, _ size: CGSize, closer: Double? = nil, keeping marks: [ZoomCamera.Guest] = [], cut: ClosedRange<Double>? = nil, time: VideoTime = .film) -> ZoomCamera {
            ZoomCamera(
                activity.inside(part).timed(time), from: time.clock(cut?.lowerBound ?? 0), length: time.clock(min(length, cut?.upperBound ?? length)),
                most: most(part, size, closer: closer), keeping: marks.map { ZoomCamera.Guest(box: $0.box, start: time.clock($0.start), end: time.clock($0.end)) }
            )
        }

        /// As close as the zoom can come in this part.
        func closest(_ part: CGRect, _ size: CGSize) -> Double { most(part, size, closer: ZoomCamera.choices.upperBound) }
    }

    /// Whether a file is still the one Captura wrote.
    struct FileStamp: Codable, Equatable {
        var bytes: Int, date: Date

        init?(_ url: URL) {
            guard let now = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let bytes = now[.size] as? Int, let date = now[.modificationDate] as? Date else { return nil }
            (self.bytes, self.date) = (bytes, date)
        }

        /// Some external disks know the time only to two seconds.
        func fits(_ url: URL) -> Bool {
            FileStamp(url).map { $0.bytes == bytes && abs($0.date.timeIntervalSince(date)) < 2.1 } ?? false
        }
    }

    struct Job {
        let number: Int
        let look: VideoLook
        /// Nil until the first picture is done.
        var percent: Int?
        fileprivate let task: Task<Void, Never>
    }

    @Published private(set) var jobs: [String: Job] = [:]
    /// Players that show a recording: its film stays.
    var open: Set<String> = []
    /// Somebody is changing them right now, so nobody else begins.
    var editing: Set<String> = []
    /// The file changed; for the picture in Recents.
    var onChange: ((URL, String) -> Void)?
    /// Somebody gave the file another name or place while it was made.
    var onMove: ((_ from: URL, _ to: URL, String) -> Void)?

    /// Somebody copied a file that is not finished: something has to show how far it is.
    var onWait: ((URL, String) -> Void)?

    /// Made while it was recorded. Used once.
    private var ahead: [String: ZoomAhead.Made] = [:]
    /// The last file came from pieces, for the tests.
    private(set) var usedPieces = false

    private let folder: URL
    /// What the camera filmed. Not beside the films: whatever is there and belongs to
    /// nobody is taken away.
    private let faces: URL
    private var count = 0
    private var copies: [String: (pasteboard: NSPasteboard, change: Int, file: URL)] = [:]
    private var left: Set<String> = []
    /// Work that did not succeed. Only a person starts it again, or the next
    /// start of Captura.
    private(set) var failed: Set<String> = []
    /// Of those: not because the disk was full. Trying again would not help.
    private var hopeless: Set<String> = []
    /// The disk became full while they were made.
    private var wasFull: Set<String> = []
    /// Files in somebody's folder that still show what was covered or cut off.
    private(set) var uncovered: Set<String> = []
    /// Wishes that the disk did not take. Forgotten ones would make an uncovered
    /// file look finished.
    private var unsaved: [String: VideoLook] = [:]
    /// What was copied last: it is the address of a file that can change.
    private var lastCopy: (pasteboard: NSPasteboard, change: Int, file: URL)?
    /// Has to stay free on the disk. Tests make it full.
    var room: Int64 = 500_000_000
    /// Quiet limit; the oldest go first.
    var mostBytes = 5_000_000_000

    init(folder: URL? = nil) {
        let base = folder ?? (TestRun.isActive ? TestRun.folder : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        self.folder = base.appendingPathComponent("Captura/Zoom", isDirectory: true)
        faces = base.appendingPathComponent("Captura/Camera", isDirectory: true)
    }

    // MARK: - What is known about a recording

    private func note(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }
    private func kept(_ id: String) -> URL { folder.appendingPathComponent("\(id).mp4") }
    private func filmed(_ id: String) -> URL { faces.appendingPathComponent("\(id).mov") }

    func entry(_ id: String) -> Entry? {
        var entry = (try? Data(contentsOf: note(id))).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        if let wish = unsaved[id] { entry?.wanted = wish }
        return entry
    }

    /// The recording as it was filmed.
    func film(_ id: String, of file: URL) -> URL {
        FileManager.default.fileExists(atPath: kept(id).path) ? kept(id) : file
    }

    /// What the camera filmed beside it. Nil: nobody was filmed.
    func face(_ id: String) -> URL? { FileManager.default.fileExists(atPath: filmed(id).path) ? filmed(id) : nil }

    /// The recording for a player: with the person beside it, for a composition.
    func reel(_ id: String?, of file: URL) async -> AVAsset {
        let film = AVURLAsset(url: id.map { self.film($0, of: file) } ?? file)
        guard let id, let face = face(id), let person = try? await Self.track(face), let picture = try? await film.loadTracks(withMediaType: .video).first,
              (try? await picture.load(.timeRange)) != nil else { return film }
        return withExtendedLifetime(person.asset) { try? VideoTime.film.asset(picture: picture, sounds: [], face: person.track).asset } ?? film
    }

    /// What the camera filmed. A track does not keep its asset, and is worth nothing
    /// without it: whoever uses one holds on to both.
    static func track(_ face: URL) async throws -> (asset: AVAsset, track: AVAssetTrack)? {
        let asset = AVURLAsset(url: face)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        _ = try await track.load(.timeRange)
        return (asset, track)
    }

    /// Also one that was cut short: every few seconds of it are on the disk.
    static func isReadable(_ face: URL) async -> Bool { (try? await track(face)).flatMap { $0 }.map { $0.track.timeRange.duration.seconds > 0.1 } ?? false }

    /// Remembers a new recording and its clicks. `file` is the film itself. `person`: what
    /// the camera filmed, and where it was; the file comes here.
    func add(_ file: URL, activity: RecordingActivity, size: CGSize, quality: RecordingQuality, person: (film: URL, face: Face)? = nil) async -> String? {
        guard ZoomPainter.shared != nil, ["mp4", "mov"].contains(file.pathExtension.lowercased()), let stamp = FileStamp(file) else { return nil }
        let asset = AVURLAsset(url: file)
        guard let length = try? await asset.load(.duration).seconds,
              let film = try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) else { return nil }
        let id = UUID().uuidString
        var entry = Entry(activity: activity, length: length, film: film, size: size, quality: quality.rawValue, file: stamp, path: file.path, place: try? file.bookmarkData())
        if let person, take(person.film, id) { entry.face = person.face }
        guard write(entry, id) else {
            // Nobody would find it here.
            if let person { try? FileManager.default.moveItem(at: filmed(id), to: person.film) }
            unsaved[id] = nil
            return nil
        }
        return id
    }

    private func take(_ film: URL, _ id: String) -> Bool {
        let manager = FileManager.default
        if !manager.fileExists(atPath: faces.path) {
            try? manager.createDirectory(at: faces, withIntermediateDirectories: true)
            var faces = faces, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? faces.setResourceValues(values)
        }
        return (try? manager.moveItem(at: film, to: filmed(id))) != nil
    }

    /// The same for an older recording, when somebody wants to change it.
    func adopt(_ file: URL, person: (film: URL, face: Face)? = nil) async -> String? {
        guard let film = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first?.load(.naturalSize), film.width > 0, film.height > 0 else { return nil }
        // How large its points were is not known. This is for the size of marks.
        let scale = max(1, max(film.width, film.height) / 1512)
        let activity = RecordingActivity(points: CGSize(width: film.width / scale, height: film.height / scale))
        guard let id = await add(file, activity: activity, size: film, quality: .balanced, person: person), var entry = entry(id) else { return nil }
        entry.knowsClicks = false
        // Known already, also when the disk is full now: only this is not.
        _ = write(entry, id)
        return id
    }

    /// A recording that ended with the app, or could not be finished: with the person, if
    /// their film can be read. Nil: nothing to add.
    func addRecovered(_ file: URL, _ film: URL, _ face: Face?) async -> String? {
        guard FileManager.default.fileExists(atPath: film.path) else { return nil }
        guard await Self.isReadable(film) else {
            try? FileManager.default.removeItem(at: film)
            return nil
        }
        guard let id = await adopt(file, person: (film, face ?? Face())) else {
            _ = await RecordingFiles.keep(face: film, beside: file)
            return nil
        }
        begin(id, file: file, zooms: false, closer: 1, keys: false)
        return id
    }

    private func write(_ entry: Entry, _ id: String) -> Bool {
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // These can be made again; a backup of them is only large.
            var folder = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
        let isWritten = (try? JSONEncoder().encode(entry).write(to: note(id), options: .atomic)) != nil
        unsaved[id] = isWritten ? nil : entry.wanted
        return isWritten
    }

    /// For the player: nil when nothing is known, also because another app has
    /// changed the file since.
    func look(_ id: String, file: URL) -> Entry? {
        guard let entry = settled(id, file) else { return nil }
        guard jobs[id] != nil || entry.file.fits(file) else {
            // A missing one can be on a disk that is away.
            if FileManager.default.fileExists(atPath: file.path) { forget(id) }
            return nil
        }
        return entry
    }

    /// After a crash in the moment the file was replaced.
    private func settled(_ id: String, _ file: URL) -> Entry? {
        guard var entry = entry(id) else { return nil }
        guard let next = entry.next, jobs[id] == nil else { return entry }
        if next.file.fits(file) { (entry.file, entry.look, entry.film, entry.maker) = (next.file, next.look, next.film, next.maker) }
        entry.next = nil
        _ = write(entry, id)
        return entry
    }

    /// Whether the file may leave the app: a cover that is not in it yet would
    /// give away what is under it.
    func isReady(_ id: String?) -> Bool { id.flatMap(entry)?.isReady ?? true }

    /// The file is just as somebody wants it, the zoom too.
    private func isCurrent(_ id: String) -> Bool { entry(id).map { $0.look == $0.wanted } ?? true }

    /// The file, or a message that it has to wait.
    func handOut(_ file: URL, _ id: String?) -> URL? {
        guard let id, jobs[id] != nil || !isCurrent(id) else { return isThere(file) ? file : nil }
        guard !isStuck(id, file) else {
            guard isThere(file) else { return nil }
            sayWhatIsMissing(id)
            return file
        }
        tryAgain(id, file)
        HUD.show(icon: "hourglass", editing.contains(id) ? "This video is still open in the editor" : jobs[id]?.percent.map { "Saving \($0)%. One moment" } ?? "Saving. One moment", duration: 2)
        return nil
    }

    /// The person or the shortcuts could not be added, and cannot be now. Better a video
    /// without them than none.
    func isStuck(_ id: String, _ file: URL) -> Bool {
        jobs[id] == nil && failed.contains(id) && entry(id)?.lacksOnlyExtras == true && (hopeless.contains(id) || !hasRoom(id, file))
    }

    func hasRoom(_ id: String, _ file: URL) -> Bool {
        RecordingFiles.freeSpace(at: file.deletingLastPathComponent()) > Int64(FileStamp(film(id, of: file))?.bytes ?? 0) + room
    }

    private func sayWhatIsMissing(_ id: String) {
        guard let entry = entry(id) else { return }
        let isFace = entry.wanted.edits.face != nil && entry.look.edits.face == nil
        HUD.show(
            icon: isFace ? "person.crop.circle" : "exclamationmark.triangle",
            isFace ? "The video is saved, but without the camera" : entry.wanted.edits.keys && !entry.look.edits.keys ? "The video is saved, but without the shortcuts" : "The changes are not in the video. It could not be saved",
            duration: 6, untilSeen: true
        )
    }

    /// After work that did not succeed: a person wants the file now.
    func tryAgain(_ id: String, _ file: URL) {
        guard jobs[id] == nil, !editing.contains(id), let entry = settled(id, file), entry.look != entry.wanted else { return }
        want(entry.wanted, id, file: file)
    }

    /// The last try, before Captura quits.
    func tryAllAgain() {
        for id in failed { entry(id)?.path.map { tryAgain(id, URL(fileURLWithPath: $0)) } }
    }

    // MARK: - Making the file

    /// Only remembers the wish, while somebody is still working on it.
    @discardableResult
    func note(_ look: VideoLook, _ id: String, file: URL) -> Bool {
        guard var entry = settled(id, file) else { return false }
        // Also when nothing is new: after a restart nobody knows it yet.
        if entry.look.edits != look.edits, look.edits.hides(from: entry.look.edits) { uncovered.insert(id) } else { uncovered.remove(id) }
        guard entry.wanted != look || entry.path != file.path || unsaved[id] != nil else { return true }
        entry.wanted = look
        entry.path = file.path
        entry.place = (try? file.bookmarkData()) ?? entry.place
        let isWritten = write(entry, id)
        if !entry.isReady { takeBackCopy(of: file, id) }
        return isWritten
    }

    /// The zoom on or off, and how close; everything else stays as it is wished.
    func set(_ isOn: Bool, closer: Double? = nil, _ id: String, file: URL) {
        guard var look = entry(id)?.wanted else { return }
        look.zooms = isOn
        look.closer = isOn ? closer ?? look.closer : nil
        want(look, id, file: file)
    }

    /// How a new recording begins: with everything that was switched on for it.
    func begin(_ id: String, file: URL, zooms: Bool, closer: Double, keys: Bool) {
        guard let entry = entry(id) else { return }
        var look = VideoLook(zooms: zooms, closer: zooms ? closer : nil)
        look.edits.face = entry.face
        look.edits.keys = keys && !entry.activity.keys.isEmpty
        want(look, id, file: file)
    }

    /// Makes the file as wished. A newer wish replaces an older one.
    func want(_ look: VideoLook, _ id: String, file: URL) {
        note(look, id, file: file)
        failed.remove(id)
        hopeless.remove(id)
        let before = jobs[id]?.task
        before?.cancel()
        count += 1
        let number = count
        let task = Task { [weak self] in
            await before?.value
            // One after the other. It asks again and again, because a cancel
            // must not have to wait for the recording in front.
            while let self, !Task.isCancelled, self.jobs.values.contains(where: { $0.number < number }) { try? await Task.sleep(for: .milliseconds(50)) }
            await self?.work(look, id, file, number)
        }
        jobs[id] = Job(number: number, look: look, task: task)
    }

    /// Goes on with what was stopped by quitting or a crash.
    func resume() {
        // What a crash left behind. Not what another Captura works on now.
        let place = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [] where name.hasPrefix("captura-ahead-") || name.hasPrefix("captura-film-") {
            let file = place.appendingPathComponent(name)
            if let date = FileStamp(file)?.date, Date().timeIntervalSince(date) > 86_400 { try? FileManager.default.removeItem(at: file) }
        }
        for note in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where note.pathExtension == "json" {
            let id = note.deletingPathExtension().lastPathComponent
            guard jobs[id] == nil, !editing.contains(id), !failed.contains(id), let known = entry(id), known.look != known.wanted, let path = known.path else { continue }
            let file = URL(fileURLWithPath: path)
            guard let entry = settled(id, file), entry.look != entry.wanted else { continue }
            if entry.file.fits(file) { want(entry.wanted, id, file: file) } else if let moved = find(entry, file) {
                onMove?(file, moved, id)
                want(entry.wanted, id, file: moved)
            }
        }
    }

    private func whereabouts(_ entry: Entry) -> URL? {
        var isOld = false
        return entry.place.flatMap { try? URL(resolvingBookmarkData: $0, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isOld) }
    }

    /// The file under its new name. Nil when it is in the Trash, or gone.
    private func find(_ entry: Entry, _ file: URL) -> URL? {
        guard !FileManager.default.fileExists(atPath: file.path), let now = whereabouts(entry), !isInTrash(now), entry.file.fits(now) else { return nil }
        return now
    }

    private func isInTrash(_ file: URL) -> Bool { file.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" } }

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

    private func work(_ look: VideoLook, _ id: String, _ file: URL, _ number: Int) async {
        var result = Result.canceled, isFull = false
        if !Task.isCancelled {
            do { result = try await make(look, id, file, number) } catch {
                if !Task.isCancelled {
                    AppState.debugLog("the video could not be made: \(error)")
                    result = .failed
                    isFull = StopReason.isDiskFull(error)
                }
            }
        }
        // Somebody has changed their mind already.
        guard jobs[id]?.number == number else { return }
        jobs[id] = nil
        let isReady = isReady(id)
        if isReady { uncovered.remove(id); wasFull.remove(id) }
        if result == .changed, let entry = entry(id), entry.look != entry.wanted, let moved = find(entry, file) {
            // It only has another name now: the work goes on there.
            copies[id]?.file = moved
            onMove?(file, moved, id)
            return want(entry.wanted, id, file: moved)
        }
        if result == .failed, !isReady {
            failed.insert(id)
            // There can be room again later. Twice it seemed to be enough, and was not.
            if !isFull || hasRoom(id, file) && !wasFull.insert(id).inserted { hopeless.insert(id) }
        }
        if isReady || result == .failed && entry(id)?.lacksOnlyExtras == true {
            if let copy = copies.removeValue(forKey: id) { deliver(copy, waited: true, isQuiet: editing.contains(id)) }
        } else if result != .done {
            // Better nothing on the clipboard than what somebody has covered.
            copies[id] = nil
        }
        if result == .done { onChange?(file, id) }
        if result == .failed, isReady {
            // Only the zoom is missing: the file is what it was.
            if var entry = entry(id) {
                (entry.wanted.zooms, entry.wanted.closer) = (entry.look.zooms, entry.look.closer)
                _ = write(entry, id)
            }
            HUD.show(
                icon: "exclamationmark.triangle",
                look.zooms ? "The zoom could not be added. The video is saved without it" : "The zoom could not be removed. The video is still saved with it",
                duration: 5, untilSeen: true
            )
        } else if result == .changed, !isReady, !FileManager.default.fileExists(atPath: file.path) {
            // Thrown away is thrown away. But somewhere else it can still show it.
            uncovered.remove(id)
            if entry(id).flatMap(whereabouts).map(isInTrash) != true {
                HUD.show(icon: "exclamationmark.triangle", "The video was moved, so the changes are not in it", duration: 6, untilSeen: true)
            }
        } else if result == .failed, entry(id)?.lacksOnlyExtras == true {
            sayWhatIsMissing(id)
        } else if result == .failed || result == .changed && !isReady {
            failed.insert(id)
            HUD.show(
                icon: "exclamationmark.triangle",
                look.edits.hides(from: entry(id)?.look.edits ?? VideoEdits()) ? "The changes are not in the video yet. The file still shows what you covered or took out" : "The changes are not in the video. It could not be saved",
                duration: 6, untilSeen: true
            )
        }
        tidy(id)
        restSoon()
    }

    /// When nobody plays or saves a video any more. The last picture of a player
    /// can still be on its way when its window has closed.
    func restSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in if jobs.isEmpty, open.isEmpty { ZoomPainter.shared?.rest() } }
    }

    /// The film as `look` shows it, at `made`. False when that is the film
    /// itself, copied.
    private func draw(_ look: VideoLook, _ entry: Entry, _ id: String, film: URL, file: URL, into made: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let plan = try VideoPlan(entry, look), range = plan.cut.map { CMTimeRange(start: CMTime(film: $0.lowerBound), end: CMTime(film: $0.upperBound)) }
        usedPieces = false
        if try await fromPieces(look, plan, range, entry, id, film: film, file: file, into: made, progress: progress) { return usedPieces = true }
        guard !plan.isPlain || entry.film != plan.size else {
            return try await Task.detached(priority: .userInitiated) {
                guard let range else { return try FileManager.default.copyItem(at: film, to: made) }
                // Only shorter: often without encoding it again.
                try await VideoTrimmer.trim(AVURLAsset(url: film), to: range, into: made, progress: progress)
            }.valueWithCancellation
        }
        guard let painter = ZoomPainter.shared else { throw RecordingError.noFrames }
        let zoom = VideoTrimmer.Zoom(plan: plan, bitRate: Self.bitRate(entry, plan, filmBytes: FileStamp(film)?.bytes ?? 0), painter: painter, face: face(id), pause: Self.waitForRecording)
        try await Task.detached(priority: .userInitiated) {
            try await VideoTrimmer.zoom(AVURLAsset(url: film), zoom, only: range, into: made, progress: progress)
        }.valueWithCancellation
    }

    /// A recording needs the Mac more.
    @Sendable private static func waitForRecording() async {
        while await RecordingController.isRecording, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
    }

    /// Only what is different is drawn; the rest is taken from the file as it was,
    /// from the film, and from what was made during the recording.
    private func fromPieces(
        _ look: VideoLook, _ plan: VideoPlan, _ range: CMTimeRange?, _ entry: Entry, _ id: String, film: URL, file: URL, into made: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        guard let painter = ZoomPainter.shared, !(plan.isPlain && range == nil && entry.film == plan.size) else { return false }
        let whole = 0...max(entry.length, 0.1)
        // `start`: where a file without cuts of its own begins in the film.
        var before: [(url: URL, start: CMTime?, look: VideoLook, plan: VideoPlan, range: ClosedRange<Double>)] = []
        for piece in ahead[id]?.pieces ?? [] {
            before.append((piece.url, piece.start, VideoLook(), piece.plan, piece.start.seconds...piece.end.seconds))
        }
        if film != file, entry.maker == VideoPieces.version, let old = try? VideoPlan(entry, entry.look) {
            before.append((file, nil, entry.look, old, whole))
        }
        if entry.film == plan.size { before.append((film, .zero, VideoLook(), VideoPlan(size: entry.film, film: entry.film), whole)) }
        guard !before.isEmpty else { return false }
        let bytes = FileStamp(film)?.bytes ?? 0, zoom = VideoTrimmer.Zoom(plan: plan, bitRate: 0, painter: painter, face: face(id), pause: Self.waitForRecording), olds = before
        return try await Task.detached(priority: .userInitiated) {
            let sources = olds.flatMap { old -> [VideoPieces.Source] in
                guard let changes = VideoPlan.changes(old.look, old.plan, look, plan, in: old.range) else { return [] }
                return old.start.map { [VideoPieces.Source(url: old.url, start: $0, changes: changes)] } ?? old.plan.sources(old.url, changes)
            }
            guard !sources.isEmpty else { return false }
            return try await VideoPieces.make(AVURLAsset(url: film), zoom, from: sources, range: range, bitRate: { Self.bitRate(entry, plan, filmBytes: bytes, in: $0) }, into: made, progress: progress)
        }.valueWithCancellation
    }

    /// What was made while it was recorded.
    func take(_ made: ZoomAhead.Made, for id: String) {
        dropAhead(id)
        ahead[id] = made
    }

    private func dropAhead(_ id: String) {
        guard let made = ahead.removeValue(forKey: id) else { return }
        try? FileManager.default.removeItem(at: made.folder)
    }

    private func make(_ look: VideoLook, _ id: String, _ file: URL, _ number: Int) async throws -> Result {
        guard var entry = settled(id, file), entry.file.fits(file) else { return .changed }
        let film = film(id, of: file)
        // Not from the note: every place is counted in pixels of the film.
        if let real = try await AVURLAsset(url: film).loadTracks(withMediaType: .video).first?.load(.naturalSize) { entry.film = real }
        let plan = try VideoPlan(entry, look), isFilm = plan.isPlain && plan.cut == nil && entry.film == plan.size
        // It already is what it should be.
        if film == file ? isFilm : entry.look == look {
            entry.look = look
            return write(entry, id) ? .done : .failed
        }

        let manager = FileManager.default
        guard hasRoom(id, file) else { throw CocoaError(.fileWriteOutOfSpace) }
        let place = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { try? manager.removeItem(at: place) }
        let made = place.appendingPathComponent(file.lastPathComponent)
        try await draw(look, entry, id, film: film, file: file, into: made) { [weak self] value in
            let percent = min(99, Int(value * 100))
            Task { @MainActor in self?.show(percent, id, number) }
        }
        try Task.checkCancellation()
        // Deleted, renamed or edited meanwhile: then it is not ours to bring back.
        guard entry.file.fits(file) else { return .changed }

        // The film goes to a safe place before the file loses it.
        let needsFilm = !look.edits.isEmpty || !entry.camera.steps.isEmpty, kept = kept(id)
        var isReplaced = false
        defer { if !isReplaced, film == file { try? manager.removeItem(at: kept) } }
        if film == file, needsFilm {
            // Under its name only when it is complete: between two disks this
            // takes a while.
            try? manager.removeItem(at: kept)
            try await Self.keep(file, as: kept)
        }
        // Asked again: somebody can have changed the wish meanwhile.
        guard let stamp = FileStamp(made), !Task.isCancelled, entry.file.fits(file), var now = self.entry(id) else { return .changed }
        let size = needsFilm ? entry.film : entry.size
        now.next = Entry.Next(file: stamp, look: look, film: size, maker: VideoPieces.version)
        guard write(now, id) else { throw CocoaError(.fileWriteUnknown) }
        do { _ = try manager.replaceItemAt(file, withItemAt: made) } catch {
            now.next = nil
            _ = write(now, id)
            throw error
        }
        isReplaced = true
        (now.look, now.file, now.next, now.film, now.maker) = (look, stamp, nil, size, VideoPieces.version)
        now.place = (try? file.bookmarkData()) ?? now.place
        dropAhead(id)
        // The file is the film from now on.
        if !needsFilm { try? manager.removeItem(at: kept) }
        // When this fails, `next` still says what happened.
        _ = write(now, id)
        return .done
    }

    private static func keep(_ film: URL, as kept: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let room = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: kept, create: true)
            defer { try? manager.removeItem(at: room) }
            let part = room.appendingPathComponent(kept.lastPathComponent)
            try manager.copyItem(at: film, to: part)
            try manager.moveItem(at: part, to: kept)
        }.value
    }

    /// What the film itself needs, and more only for the time something moves.
    /// Measured on a film of half a minute: 8 MB instead of 14, and even the
    /// worst picture looks the same.
    nonisolated static func bitRate(_ entry: Entry, _ plan: VideoPlan, filmBytes: Int, in range: ClosedRange<Double>? = nil) -> Int {
        let quality = RecordingQuality(rawValue: entry.quality) ?? .balanced, length = max(entry.length, 0.1)
        // Faster, a second has more of the film.
        let part = range ?? plan.cut ?? 0...length, out = max(plan.time.length(part), 0.1), kept = plan.time.pieces(in: part).reduce(0) { $0 + $1.film.upperBound - $1.film.lowerBound }
        // Without a zoom a still picture takes hardly any, whatever is allowed, and
        // it is the first one that people look at longest.
        let most = Double(quality.bitRate(size: plan.size, fps: 60))
        let least = plan.camera.steps.isEmpty ? Double(quality.bitRate(size: plan.size, fps: 30)) / 2 : Double(RecordingQuality.small.bitRate(size: plan.size, fps: 30)) / 4
        // A part has more going on than the rest: that is why somebody kept it.
        let share = min(1, plan.size.width * plan.size.height / max(entry.film.width * entry.film.height * plan.part.width * plan.part.height, 1)) * (plan.part.width * plan.part.height).squareRoot()
        let film = Double(filmBytes) * 8 / length * share * (plan.time.isPlain ? 1 : kept / out)
        // A person never stands still, in one place of the picture.
        let person = plan.faceBox(at: 0).map { Double(quality.bitRate(size: $0.size, fps: 30)) * 1.5 } ?? 0
        return Int(person + min(most, max(least, film * 1.3 + most * min(1, range.map { plan.movingLength(in: $0) / max($0.upperBound - $0.lowerBound, 0.1) } ?? plan.movingLength / length))))
    }

    private func show(_ percent: Int, _ id: String, _ number: Int) {
        guard let job = jobs[id], job.number == number, job.percent != percent else { return }
        jobs[id]?.percent = percent
    }

    // MARK: - Copying

    /// Copies the video. While its file is still being made the clipboard is
    /// emptied and gets it later: nobody has to wait and press again. `showsWait`
    /// is off when the video is on the screen anyway.
    func copy(_ file: URL, _ id: String?, to pasteboard: NSPasteboard = .general, showsWait: Bool = true) {
        // One that is still worked on is followed when it gets a new name.
        guard id.map({ jobs[$0] != nil || !isCurrent($0) }) == true || isThere(file) else { return }
        pasteboard.clearContents()
        let copy = (pasteboard, pasteboard.changeCount, file)
        if let id, isStuck(id, file) {
            deliver(copy)
            return sayWhatIsMissing(id)
        }
        if let id, !isCurrent(id) { tryAgain(id, file) }
        guard let id, jobs[id] != nil || !isCurrent(id) else { return deliver(copy) }
        copies[id] = copy
        guard jobs[id] != nil || !editing.contains(id) else {
            return HUD.show(icon: "doc.on.doc", "This video is still open in the editor. You can paste it when you close that", duration: 4)
        }
        guard showsWait else { return }
        Task {
            // Most are there in a moment.
            try? await Task.sleep(for: .milliseconds(300))
            guard let copy = copies[id] else { return }
            onWait?(copy.file, id)
        }
    }

    func isWaitingForCopy(_ id: String) -> Bool { copies[id] != nil }

    /// Says so when somebody moved or deleted it in Finder.
    private func isThere(_ file: URL) -> Bool {
        guard !FileManager.default.fileExists(atPath: file.path) else { return true }
        HUD.show(icon: "exclamationmark.triangle", "The video was moved or deleted")
        Task { await AppState.current?.historyService.refreshRecording(file) }
        return false
    }

    /// It was copied before it was changed, and what is on the clipboard is the
    /// address of the file: pasting now would give what was just covered.
    private func takeBackCopy(of file: URL, _ id: String) {
        guard let last = lastCopy, last.file == file, last.pasteboard.changeCount == last.change else { return }
        last.pasteboard.clearContents()
        lastCopy = nil
        copies[id] = (last.pasteboard, last.pasteboard.changeCount, file)
    }

    /// Everything was undone: the file is right as it is, and so is the copy.
    func deliverWaiting(_ id: String) {
        if jobs[id] == nil, isReady(id), let copy = copies.removeValue(forKey: id) { deliver(copy, waited: true) }
    }

    private func deliver(_ copy: (pasteboard: NSPasteboard, change: Int, file: URL), waited: Bool = false, isQuiet: Bool = false) {
        guard isThere(copy.file) else { return }
        // Something else was copied meanwhile.
        guard copy.pasteboard.changeCount == copy.change else {
            if waited { HUD.show(icon: "checkmark.circle.fill", "The video is saved. You can copy it again from Recents", duration: 4) }
            return
        }
        copy.pasteboard.writeObjects([copy.file as NSURL])
        // Writing counts as a change on some versions of macOS, on others not.
        lastCopy = (copy.pasteboard, copy.pasteboard.changeCount, copy.file)
        // The card in the corner says it, when it is there.
        guard !isQuiet, CaptureCard.current?.copied(copy.file) != true else { return }
        // Who had to wait is in another app by now.
        HUD.show(icon: "doc.on.doc.fill", "Video copied, paste it anywhere", untilSeen: waited)
    }

    // MARK: - Cleaning up

    /// A film that is the same as the file is not needed twice.
    func tidy(_ id: String) {
        guard !open.contains(id), jobs[id] == nil else { return }
        if left.contains(id) {
            guard isReady(id) else { return }
            left.remove(id)
            return forget(id)
        }
        guard let entry = entry(id), entry.look.isPlain, entry.wanted.isPlain, entry.film == entry.size || entry.camera.steps.isEmpty else { return }
        try? FileManager.default.removeItem(at: kept(id))
    }

    /// The recording is gone, or left Recents.
    func forget(_ id: String) {
        jobs[id]?.task.cancel()
        jobs[id] = nil
        copies[id] = nil
        failed.remove(id)
        hopeless.remove(id)
        wasFull.remove(id)
        uncovered.remove(id)
        unsaved[id] = nil
        dropAhead(id)
        for file in [kept(id), filmed(id), note(id)] { try? FileManager.default.removeItem(at: file) }
    }

    /// The file is in the Trash.
    func thrownAway(_ id: String?) {
        let isUncovered = id.map { uncovered.contains($0) } ?? false
        if let id { forget(id) }
        if isUncovered {
            HUD.show(icon: "trash", "Moved to the Trash. The video there still shows what you covered", duration: 5, untilSeen: true)
        } else { HUD.show(icon: "trash", "Moved to the Trash") }
    }

    /// It left Recents, but its file stays. Work that is running is finished,
    /// and an open player goes on.
    func leave(_ id: String) {
        guard !open.contains(id), jobs[id] == nil, isReady(id) else { left.insert(id); return }
        forget(id)
    }

    /// Takes away what belongs to no recording in Recents, and the oldest when
    /// it is too much. The newest film always stays.
    func clean(keeping ids: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        func isBusy(_ id: String) -> Bool {
            // Changes that are not in the file yet are nowhere else.
            open.contains(id) || jobs[id] != nil || entry(id).map { !$0.isReady && FileManager.default.fileExists(atPath: $0.path ?? "") } ?? false
        }
        for file in files {
            let id = file.deletingPathExtension().lastPathComponent
            // A recording that has just ended is not in the list yet.
            if !ids.contains(id), !isBusy(id), Date().timeIntervalSince(date(note(id))) > 600 { forget(id); try? FileManager.default.removeItem(at: file) }
        }
        let people = (try? FileManager.default.contentsOfDirectory(at: faces, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        for file in people {
            let id = file.deletingPathExtension().lastPathComponent
            if !ids.contains(id), !isBusy(id), Date().timeIntervalSince(max(date(file), date(note(id)))) > 600 { try? FileManager.default.removeItem(at: file) }
        }
        var bytes = 0
        let mine = Dictionary(grouping: files.filter { $0.pathExtension == "mp4" } + people) { $0.deletingPathExtension().lastPathComponent }
        // By the last change, not by the age of the film.
        func used(_ id: String) -> Date { ((mine[id] ?? []) + [note(id)]).map(date).max() ?? .distantPast }
        for id in mine.keys.sorted(by: { used($0) > used($1) }).dropFirst() {
            bytes += (mine[id] ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
            if bytes > mostBytes, !isBusy(id) { forget(id) }
        }
    }

    func usedBytes() -> Int {
        [folder, faces].flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? [] }
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }
}

extension Task where Failure == Error {
    /// A detached task does not notice when its caller is canceled.
    var valueWithCancellation: Success {
        get async throws { try await withTaskCancellationHandler { try await value } onCancel: { cancel() } }
    }
}

// MARK: - On the disk

extension ZoomStore.Entry: Codable {
    private enum Key: String, CodingKey { case activity, length, film, size, quality, isOn, look, wanted, file, next, path, place, knowsClicks, maker, face }

    var isOn: Bool { look.zooms && !camera.steps.isEmpty }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        activity = try values.decode(RecordingActivity.self, forKey: .activity)
        length = try values.decode(Double.self, forKey: .length)
        film = try values.decode(CGSize.self, forKey: .film)
        size = try values.decode(CGSize.self, forKey: .size)
        quality = try values.decode(String.self, forKey: .quality)
        file = try values.decode(ZoomStore.FileStamp.self, forKey: .file)
        // Before there were crops and marks, a file had the zoom or not.
        look = try values.decodeIfPresent(VideoLook.self, forKey: .look) ?? VideoLook(zooms: values.decodeIfPresent(Bool.self, forKey: .isOn) ?? false)
        wanted = try values.decodeIfPresent(VideoLook.self, forKey: .wanted) ?? look
        next = try values.decodeIfPresent(Next.self, forKey: .next)
        path = try values.decodeIfPresent(String.self, forKey: .path)
        place = try values.decodeIfPresent(Data.self, forKey: .place)
        knowsClicks = try values.decodeIfPresent(Bool.self, forKey: .knowsClicks) ?? true
        maker = try values.decodeIfPresent(Int.self, forKey: .maker)
        face = try values.decodeIfPresent(Face.self, forKey: .face)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(activity, forKey: .activity)
        try values.encode(length, forKey: .length)
        try values.encode(film, forKey: .film)
        try values.encode(size, forKey: .size)
        try values.encode(quality, forKey: .quality)
        try values.encode(file, forKey: .file)
        try values.encode(look, forKey: .look)
        try values.encode(wanted, forKey: .wanted)
        try values.encodeIfPresent(next, forKey: .next)
        try values.encodeIfPresent(path, forKey: .path)
        try values.encodeIfPresent(place, forKey: .place)
        try values.encode(knowsClicks, forKey: .knowsClicks)
        try values.encodeIfPresent(maker, forKey: .maker)
        try values.encodeIfPresent(face, forKey: .face)
        // An older Captura needs this one. Without it, it plays the finished
        // file and changes nothing: it knows no covers, and would put the bare
        // film in its place.
        if look.edits.isEmpty, wanted.edits.isEmpty { try values.encode(isOn, forKey: .isOn) }
    }
}
