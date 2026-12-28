import AppKit
import AVFoundation
import Combine
import ImageIO
import UniformTypeIdentifiers

struct HistoryItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let date: Date
    let small: SmallPicture
    var thumbnail: NSImage? { small.image }
    /// Length in seconds; set for screen recordings, nil for captures.
    var duration: TimeInterval?
    var isRecording: Bool { duration != nil }
    /// What `ZoomStore` knows about a recording.
    var zoom: String?
    /// False for a picture that was opened from Finder or the clipboard.
    var isScreenshot = true

    init(id: String, url: URL, date: Date, thumbnail: NSImage? = nil, duration: TimeInterval? = nil, zoom: String? = nil, isScreenshot: Bool = true) {
        (self.id, self.url, self.date, self.duration, self.zoom, self.isScreenshot) = (id, url, date, duration, zoom, isScreenshot)
        small = SmallPicture(thumbnail)
    }

    /// For VoiceOver: "Screenshot, today 14:05", "Recording, 0:12, yesterday 9:30".
    @MainActor func spokenName(now: Date = Date()) -> String {
        let kind = duration.map { String(localized: "Recording, \(RecordingModel.clock($0.rounded()))") } ?? (isScreenshot ? String(localized: "Screenshot") : String(localized: "Picture"))
        return String(localized: "\(kind), \(day(now: now)) \(date.formatted(date: .omitted, time: .shortened))")
    }

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.small === rhs.small
    }
}

/// Keeps every capture on disk (Application Support/Captura/History) so
/// nothing is lost even when a capture was only copied to the clipboard.
@MainActor
final class HistoryService: ObservableObject {
    @Published private(set) var items: [HistoryItem] = []

    /// How long a picture stays, chosen in the settings.
    var keepsDays = 30 {
        // Later, not at once: a wrong click in a menu must not cost pictures.
        didSet { if keepsDays != oldValue { cleanSoon(after: 60) } }
    }
    /// Quiet limits, so that a month never fills the disk.
    var mostPictures = 1_000
    var mostBytes = 2_000_000_000
    var now: () -> Date = Date.init

    private let directory: URL
    /// Ready-to-share versions (small, with the edits) for dragging out.
    private let exportDirectory: URL
    /// Captures whose file is still being written, with their shadow margin.
    private var unsaved: [String: (image: NSImage, shadowMargin: CGFloat)] = [:]
    /// Finished pictures whose edits are not on the disk: still being written,
    /// or the disk did not take them. They stand in for the file, which would
    /// show what was covered.
    private var held: [String: NSImage] = [:]
    var hasUnstored: Bool { !held.isEmpty }
    /// Of these the marks are stored, but there was no room for the picture.
    private var lacksRoom: Set<String> = []
    private var retry: Task<Void, Never>?
    /// The last picture that the disk did not take.
    private var unkept: String?
    /// The last thing that happens to the files of each picture.
    private var queue: [String: Task<Void, Never>] = [:]
    /// Pictures with a thumbnail in memory, the oldest first.
    private var pictured: [String] = []
    private var nextClean: Task<Void, Never>?
    /// When it looked for old pictures the last time, and when the date had
    /// jumped. Tests jump in time.
    private var looks: [Date] {
        get { TestRun.isActive ? testLooks : UserDefaults.captura.array(forKey: "looks") as? [Date] ?? [] }
        set { if TestRun.isActive { if !testLooks.isEmpty { testLooks = newValue } } else { UserDefaults.captura.set(newValue, forKey: "looks") } }
    }
    var testLooks: [Date] = []

    /// With a wrong date on the Mac everything would look too old. So after a
    /// jump in time nothing goes by its age, until a day has passed on the same
    /// clock. A holiday is a jump too.
    static func trust(_ today: Date, after looks: [Date]) -> (isSure: Bool, looks: [Date]) {
        guard let last = looks.first else { return (true, [today]) }
        let isJump = abs(today.timeIntervalSince(last)) >= 5 * 86_400
        guard let jump = looks.dropFirst().first else { return isJump ? (false, [today, today]) : (true, [today]) }
        if today.timeIntervalSince(jump) >= 20 * 3_600 { return (true, [today]) }
        return (false, [today, today < jump ? today : jump])
    }
    private var isLoaded = false

    /// What dragging out of Recents produces. Changing it drops the cache.
    var exportOptions = ImageEncoder.Options() {
        didSet {
            // Remembered across launches: the cache is only stale when the
            // settings really changed, or the way edits are drawn (the end).
            let key = "\(exportOptions.format.rawValue)-\(exportOptions.compact)-\(exportOptions.standardResolution)-covers3"
            guard UserDefaults.captura.string(forKey: "exportCacheOptions") != key else { return }
            UserDefaults.captura.set(key, forKey: "exportCacheOptions")
            try? FileManager.default.removeItem(at: exportDirectory)
        }
    }

    #if DEBUG
    func galleryItems(_ made: [HistoryItem]) { items = made }
    #endif

    init(folder: URL? = nil) {
        let base = folder ?? (TestRun.isActive ? TestRun.folder : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!)
        directory = base.appendingPathComponent("Captura/History", isDirectory: true)
        exportDirectory = directory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        away = UserDefaults.captura.data(forKey: "recordings").flatMap { try? JSONDecoder().decode([SavedRecording].self, from: $0) } ?? []
        load()
        if !TestRun.isActive { keepClean() }
    }

    /// What happens to the files of one picture happens one after the other,
    /// and quitting waits for it.
    @discardableResult
    private func inOrder<Result>(_ id: String, _ work: @escaping () async -> Result) -> Task<Result, Never> {
        let before = queue[id]
        RunningWrites.count += 1
        let task = Task {
            await before?.value
            defer { RunningWrites.count -= 1 }
            return await work()
        }
        queue[id] = Task { _ = await task.value }
        return task
    }

    /// Saves a capture into history. The published list updates IMMEDIATELY;
    /// the small picture, the expensive PNG encode and the disk write run in
    /// the background. After that nothing here holds the picture any more.
    @discardableResult
    func record(_ capture: Capture) -> HistoryItem? {
        let image = capture.image, margin = capture.shadowMargin, isScreenshot = capture.isScreenshot
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        // Two in one second: the first may not be on the disk yet.
        var name = "\(capture.name).png", counter = 2
        // Most disks do not tell "Lake" from "lake".
        func isTaken(_ id: String) -> Bool { id.caseInsensitiveCompare(name) == .orderedSame }
        while items.contains(where: { isTaken($0.id) }) || unsaved.keys.contains(where: isTaken) || FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "\(capture.name) \(counter).png"
            counter += 1
        }
        let url = directory.appendingPathComponent(name)

        let item = HistoryItem(id: name, url: url, date: Date(), isScreenshot: isScreenshot)
        let small = item.small.make(from: cgImage)
        items.insert(item, at: 0)
        remember(thumbnailOf: name)
        if let unkept { unsaved[unkept] = nil }
        unkept = nil
        unsaved[name] = (image, margin)
        // Marks of an older picture with this name are not for this one.
        for file in [documentURL(for: item), wholeFile(for: item), exportFile(for: item)] { try? FileManager.default.removeItem(at: file) }

        let pointSize = image.size
        // At once and quickly: until it is written, the picture can be lost.
        let writing = Task.detached(priority: .userInitiated) {
            // Full quality here: edits always start from the original.
            guard let data = ImageEncoder.losslessPNG(for: cgImage, pointSize: pointSize) else { return false }
            let (isNew, file) = Self.writeNew(data, to: url)
            guard isNew else { return false }
            Self.rememberShadowMargin(margin, of: url)
            if !isScreenshot { setxattr(url.path, Self.openedKey, "1", 1, 0, 0) }
            // The picture is safe now. The rest is only for the menu.
            if let file, let small = await small.value { file.keep(small) }
            return true
        }
        inOrder(name) { [weak self] in
            // Or the editor wrote a joined picture there meanwhile.
            let isWritten = await writing.value, isSaved = isWritten || self?.unsaved[name] == nil
            guard !isSaved else {
                self?.unsaved[name] = nil
                self?.words.read(item, after: 4)
                return
            }
            // Its card still offers to copy it, or to save it on another disk.
            self?.unkept = name
            self?.items.removeAll { $0.id == name }
            HUD.show(icon: "externaldrive.badge.exclamationmark", "The picture could not be kept in Recents. Is the disk full?", duration: 4)
        }
        return item
    }

    /// Never over a picture that the editor made meanwhile (`replacePicture`).
    /// `file` is this very one, whatever takes its place later.
    nonisolated private static func writeNew(_ data: Data, to url: URL) -> (isNew: Bool, file: OriginalFile?) {
        let draft = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: draft) }
        guard (try? data.write(to: draft)) != nil else { return (false, nil) }
        let file = OriginalFile(draft)
        return ((try? FileManager.default.moveItem(at: draft, to: url)) != nil, file)
    }

    /// In the editor another picture was joined to this one: `data` is the
    /// capture now. It keeps its place in Recents, which goes by the date.
    func replacePicture(of item: HistoryItem, with data: Data, shadowMargin: CGFloat) -> Bool {
        // Thrown away meanwhile: writing it would bring it back.
        guard items.contains(where: { $0.id == item.id }) else { return false }
        let date = (try? FileManager.default.attributesOfItem(atPath: item.url.path))?[.modificationDate] as? Date ?? item.date
        // A new file: what is known about the old one has to come along.
        let known = [Self.savedKey, Self.openedKey].compactMap { key in Self.attribute(key, of: item.url).map { (key, $0) } }
        OriginalFile.dropTraces(of: item.url)
        guard (try? data.write(to: item.url, options: .atomic)) != nil else { return false }
        for (key, value) in known { _ = value.withUnsafeBytes { setxattr(item.url.path, key, $0.baseAddress, value.count, 0, 0) } }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.url.path)
        removexattr(item.url.path, Self.marginKey, 0)
        Self.rememberShadowMargin(shadowMargin, of: item.url)
        var joined = Date().timeIntervalSinceReferenceDate
        setxattr(item.url.path, Self.joinedKey, &joined, MemoryLayout<Double>.size, 0, 0)
        unsaved[item.id] = nil
        try? FileManager.default.removeItem(at: exportFile(for: item))
        words.changed(item)
        return true
    }

    /// Sidecar path holding a capture's editable annotations (see
    /// `AnnotationStore`). Sits beside the PNG with a `.captura` extension, so
    /// `load()`'s PNG filter never mistakes it for a capture.
    func documentURL(for item: HistoryItem) -> URL {
        item.url.deletingPathExtension().appendingPathExtension("captura")
    }

    func image(for item: HistoryItem) -> NSImage? {
        unsaved[item.id]?.image ?? NSImage(contentsOf: item.url)
    }

    // MARK: - Sharing

    /// The file to drag out: compressed like every other export, and with the
    /// annotations when the capture was edited. Made on first use.
    ///
    /// Never falls back to the original file: that one has no blur on it, and
    /// people drag captures out after hiding something. Nil means no drag.
    ///
    /// `made` is the picture as it was captured, when somebody needed that file
    /// already.
    func exportURL(for item: HistoryItem, made: EncodedPicture? = nil) -> URL? {
        guard !item.isRecording else {
            return ZoomStore.shared.handOut(item.url, item.zoom)
        }
        let url = exportFile(for: item)
        if held[item.id] == nil, isFresh(url, for: item) { return url }
        try? FileManager.default.removeItem(at: url)
        if let made = usable(made, for: item, exportOptions)?.wait() { return writeExport(made, of: item) ? url : nil }
        guard let picture = finished(item) else { return nil }
        return writeExport(picture, of: item) ? url : nil
    }

    /// `made` is only good for a picture that nobody has edited since.
    func usable(_ made: EncodedPicture?, for item: HistoryItem, _ options: ImageEncoder.Options) -> EncodedPicture? {
        made?.options == options && held[item.id] == nil && version(of: item) == nil ? made : nil
    }

    /// The picture as the person knows it, with every edit. Nil when that
    /// cannot be made: then nothing may leave the app, least of all the
    /// original.
    func finished(_ item: HistoryItem) -> NSImage? {
        if let held = held[item.id] { return held }
        guard let original = image(for: item) else { return nil }
        let document = documentURL(for: item)
        guard Self.changed(document) != nil else { return original }
        if AnnotationStore.isIncomplete(document) {
            // Only these have what cannot be edited again, like a translation.
            return [wholeFile(for: item), exportFile(for: item)].first { isFresh($0, for: item) }.flatMap { NSImage(contentsOf: $0) }
        }
        return AnnotationStore.render(original, documentURL: document, shadowMargin: shadowMargin(of: item))
    }

    /// What happens in the editor also happens to the picture in Recents.
    func follow(_ editor: EditorWindowController, of item: HistoryItem) {
        editor.onExportPreview = { [weak self] in self?.updateThumbnail(forCaptureAt: item.url, from: $0) }
        editor.onCaptureChanged = { [weak self] data, margin in self?.replacePicture(of: item, with: data, shadowMargin: margin) ?? false }
        editor.isKept = { [weak self] in self?.items.contains { $0.id == item.id } ?? false }
        editor.onDelete = { [weak self] in self?.delete(item) }
        editor.onHold = { [weak self] in self?.hold(item, $0) }
        editor.onWhole = { [weak self] in self?.keepWhole(item, $0) }
        var original: (item: HistoryItem, marks: Date?)?
        editor.onRemade = { [weak self] isRemade in
            guard let self else { return false }
            guard isRemade else {
                if let original { forget(original.item, marks: original.marks) }
                original = nil
                return true
            }
            original = keepAsItWas(item).map { ($0, self.version(of: $0)) }
            return original != nil
        }
        editor.onWrite = { [weak self] file in
            // Saved over the file that Captura made: it still gets later edits.
            guard let self, savedFiles(of: item).contains(where: { $0.url.standardizedFileURL == file.standardizedFileURL }) else { return nil }
            return { self.remember(SavedFile(file, marks: self.version(of: item)), of: item) }
        }
    }

    /// Somebody else is about to change this picture for good. As it is on the
    /// disk now, with its marks, it becomes an entry of its own beside it. Nil
    /// when that did not work. The editor makes sure that the marks are there.
    private func keepAsItWas(_ item: HistoryItem) -> HistoryItem? {
        guard let place = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        let manager = FileManager.default, base = item.url.deletingPathExtension().lastPathComponent
        var name = "\(base) original.png", counter = 2
        while items.contains(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) || manager.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "\(base) original \(counter).png"
            counter += 1
        }
        let copy = HistoryItem(id: name, url: directory.appendingPathComponent(name), date: item.date.addingTimeInterval(-0.001), isScreenshot: item.isScreenshot)
        // Of an older picture with this name.
        for file in [documentURL(for: copy), wholeFile(for: copy), exportFile(for: copy)] { try? manager.removeItem(at: file) }
        do {
            if let waiting = unsaved[item.id] {
                guard let picture = waiting.image.cgImage(forProposedRect: nil, context: nil, hints: nil), let data = ImageEncoder.losslessPNG(for: picture, pointSize: waiting.image.size) else { return nil }
                try data.write(to: copy.url)
                Self.rememberShadowMargin(waiting.shadowMargin, of: copy.url)
                if !item.isScreenshot { setxattr(copy.url.path, Self.openedKey, "1", 1, 0, 0) }
            } else {
                try manager.copyItem(at: item.url, to: copy.url)
                // The files in the person's folder belong to the other one.
                removexattr(copy.url.path, Self.savedKey, 0)
            }
            for (old, new) in [(documentURL(for: item), documentURL(for: copy)), (wholeFile(for: item), wholeFile(for: copy))] where manager.fileExists(atPath: old.path) { try manager.copyItem(at: old, to: new) }
        } catch {
            erase(copy)
            return nil
        }
        try? manager.setAttributes([.modificationDate: copy.date], ofItemAtPath: copy.url.path)
        items.insert(copy, at: place + 1)
        return copy
    }

    /// The change was undone, so there would be two of the same. Not when
    /// somebody did something with this one meanwhile.
    private func forget(_ copy: HistoryItem, marks: Date?) {
        let document = documentURL(for: copy)
        guard items.contains(where: { $0.id == copy.id }), !EditorWindowController.isOpen(documentURL: document), !EditorWindowController.isStoring(documentURL: document),
              version(of: copy) == marks, held[copy.id] == nil, savedFiles(of: copy).isEmpty else { return }
        PinnedPicture.close(copy.id)
        items.removeAll { $0.id == copy.id }
        inOrder(copy.id) { [self] in erase(copy) }
    }

    /// Until its edits are stored, `image` is what this picture is. Nil: they
    /// are stored now.
    func hold(_ item: HistoryItem, _ image: NSImage?) {
        held[item.id] = image
        if image == nil { lacksRoom.remove(item.id) }
        guard image != nil else { return }
        try? FileManager.default.removeItem(at: exportFile(for: item))
        // On a full disk nothing says that what is known about it is old.
        OriginalFile.dropTraces(of: item.url)
        words.changed(item)
        guard retry == nil else { return }
        retry = Task { [weak self] in
            while self?.held.isEmpty == false {
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(20))
                await self?.storeHeld()
            }
            self?.retry = nil
        }
    }

    /// Edits that did not fit on the disk, once there is room again, and when
    /// Captura quits: after that the original would be back, without its covers.
    /// They cannot be changed any more; the picture itself has them now.
    func storeHeld() async {
        for item in items where held[item.id] != nil {
            let document = documentURL(for: item)
            guard !EditorWindowController.isOpen(documentURL: document), !EditorWindowController.isStoring(documentURL: document) else { continue }
            if lacksRoom.contains(item.id), let image = held[item.id] {
                updateThumbnail(forCaptureAt: item.url, from: image)
                await queue[item.id]?.value
                continue
            }
            await inOrder(item.id) { [self] in
                guard let image = held[item.id], let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                let points = image.size
                let data = await Task.detached(priority: .userInitiated) { ImageEncoder.losslessPNG(for: source, pointSize: points) }.value
                guard held[item.id] === image, let data, replacePicture(of: item, with: data, shadowMargin: 0) else { return }
                for file in [document, wholeFile(for: item)] { try? FileManager.default.removeItem(at: file) }
                hold(item, nil)
                updateThumbnail(forCaptureAt: item.url, from: image)
            }.value
        }
    }

    /// The finished picture, for edits that the marks cannot bring back. Right
    /// after the marks, so that a crash does not cost them.
    func keepWhole(_ item: HistoryItem, _ image: NSImage) {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let whole = wholeFile(for: item), points = image.size
        inOrder(item.id) {
            await Task.detached(priority: .userInitiated) {
                _ = try? ImageEncoder.losslessPNG(for: source, pointSize: points)?.write(to: whole, options: .atomic)
            }.value
        }
    }

    /// The finished picture in full quality, only when the marks alone cannot
    /// make it again. The files to drag out go when the settings change.
    private func wholeFile(for item: HistoryItem) -> URL {
        item.url.deletingPathExtension().appendingPathExtension("finished")
    }

    private func isFresh(_ export: URL, for item: HistoryItem) -> Bool {
        Self.changed(export).map { $0 >= version(of: item) ?? .distantPast } ?? false
    }

    /// When this picture was edited last: its marks, or a picture joined to
    /// it. Nil when it is still as it was captured.
    private func version(of item: HistoryItem) -> Date? { Self.version(of: item.url) }

    nonisolated private static func version(of url: URL) -> Date? {
        let joined = attribute(joinedKey, of: url).map { $0.withUnsafeBytes { Date(timeIntervalSinceReferenceDate: $0.loadUnaligned(as: Double.self)) } }
        return [changed(url.deletingPathExtension().appendingPathExtension("captura")), joined].compactMap { $0 }.max()
    }

    nonisolated private static func changed(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Makes the file to drag out early, so a drag starts without a wait. Only
    /// for a picture nobody edited: a slow one must never replace the version
    /// with the blur on it.
    func prepareExport(_ item: HistoryItem, made: EncodedPicture? = nil) {
        let url = exportFile(for: item), document = documentURL(for: item), options = exportOptions
        func isNeeded() -> Bool {
            held[item.id] == nil && !FileManager.default.fileExists(atPath: url.path) && !FileManager.default.fileExists(atPath: document.path)
                && options == exportOptions && items.contains { $0.id == item.id }
        }
        guard !item.isRecording, isNeeded() else { return }
        var file = usable(made, for: item, options)
        if file == nil, let image = image(for: item), let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            file = EncodedPicture(source, pointSize: image.size, options: options)
        }
        guard let file else { return }
        Task {
            guard let data = await file.file, isNeeded() else { return }
            _ = writeExport(data, of: item)
        }
    }

    private func exportFile(for item: HistoryItem) -> URL {
        exportDirectory.appendingPathComponent(item.url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(exportOptions.format.rawValue)
    }

    private func writeExport(_ image: NSImage, of item: HistoryItem) -> Bool {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = ImageEncoder.data(for: source, pointSize: image.size, options: exportOptions) else { return false }
        return writeExport(data, of: item)
    }

    private func writeExport(_ data: Data, of item: HistoryItem) -> Bool {
        try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        return (try? ScreenshotMark.write(data, to: exportFile(for: item), isScreenshot: item.isScreenshot)) != nil
    }

    // MARK: - Recordings

    private struct SavedRecording: Codable { var path: String; var date: Date; var duration: TimeInterval; var zoom: String? }

    /// Recordings that are not listed: their disk is not connected, or nobody
    /// has looked yet.
    private var away: [SavedRecording]
    /// Whether the disk of a file is there.
    var isConnected: @Sendable (String) -> Bool = { HistoryService.isDiskConnected($0) }

    /// Adds a recording. The file belongs to the user and stays where it is:
    /// falling off the end of Recents never deletes a video.
    func addRecording(_ url: URL, zoom: String? = nil) async {
        guard let item = await Self.recordingItem(url, date: Date(), zoom: zoom) else { return }
        items.removeAll { $0.url == url }
        items.insert(item, at: 0)
        saveRecordings()
    }

    /// The file at `url` was trimmed, moved or deleted. A trimmed one has a
    /// new `zoom`.
    func refreshRecording(_ url: URL, zoom: String? = nil, onlyListed: Bool = false) async {
        func isListed() -> Bool { items.contains { $0.url == url } }
        guard !onlyListed || isListed() else { return }
        let candidates = [url, url.deletingPathExtension().appendingPathExtension("mp4")]
        let old = items.first { $0.url == url }
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            let item = await Self.recordingItem(found, date: old?.date ?? Date(), zoom: zoom ?? old?.zoom)
            guard !onlyListed || isListed() else { return }
            items.removeAll { $0.url == url || $0.url == found }
            if let item {
                items.append(item)
                items.sort { $0.date > $1.date }
            }
        } else {
            items.removeAll { $0.url == url }
            if let old {
                // Changes that are not in the file yet are kept: it can have a new
                // name, and the work goes on there.
                if !isConnected(url.path) { away.append(Self.saved(old)) } else if let zoom = old.zoom, ZoomStore.shared.isReady(zoom) { ZoomStore.shared.leave(zoom) }
            }
        }
        saveRecordings()
    }

    /// Shows the recordings that can be opened and hides those on a disk that
    /// is not connected. Forgets one only when its disk is there and the file
    /// is gone.
    func checkRecordings() async {
        // Also when a disk came back that was away, and when Recents is empty.
        defer { ZoomStore.shared.resume() }
        let list = away + items.filter(\.isRecording).map(Self.saved), isConnected = isConnected
        guard !list.isEmpty else { return }
        // A slow network disk must not hold up anything else.
        let (there, waiting) = await Task.detached(priority: .utility) {
            let there = Set(list.map(\.path).filter { FileManager.default.fileExists(atPath: $0) })
            return (there, Set(list.map(\.path).filter { !there.contains($0) && !isConnected($0) }))
        }.value
        let checked = Set(list.map(\.path))
        away.removeAll { checked.contains($0.path) }
        away += list.filter { waiting.contains($0.path) }
        let kept = Set(away.compactMap(\.zoom))
        for item in items where item.isRecording && checked.contains(item.id) && !there.contains(item.id) {
            // Deleted in Finder: the film without the zoom goes too.
            if let zoom = item.zoom, !kept.contains(zoom), ZoomStore.shared.isReady(zoom) { ZoomStore.shared.leave(zoom) }
        }
        items.removeAll { $0.isRecording && checked.contains($0.id) && !there.contains($0.id) }
        let shown = Set(items.map(\.id))
        items += list.filter { there.contains($0.path) && !shown.contains($0.path) }.map {
            HistoryItem(id: $0.path, url: URL(fileURLWithPath: $0.path), date: $0.date, duration: $0.duration, zoom: $0.zoom)
        }
        items.sort { $0.date > $1.date }
        saveRecordings()
    }

    /// Somebody renamed or moved a video while Captura was working on it.
    func moveRecording(_ old: URL, to new: URL, zoom: String) async {
        let date = items.first { $0.url == old }?.date ?? Date()
        guard let item = await Self.recordingItem(new, date: date, zoom: zoom) else { return }
        items.removeAll { $0.url == old || $0.url == new }
        items.append(item)
        items.sort { $0.date > $1.date }
        saveRecordings()
    }

    nonisolated static func isDiskConnected(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count > 1, parts[0] == "Volumes" else { return true }
        let root = "/Volumes/\(parts[1])"
        // The disk of the Mac itself has a link there. A plain folder is only
        // what a disk left behind.
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: root)) != nil
            || FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.contains { $0.path == root } == true
    }

    private static func saved(_ item: HistoryItem) -> SavedRecording {
        SavedRecording(path: item.url.path, date: item.date, duration: item.duration ?? 0, zoom: item.zoom)
    }

    private func saveRecordings() {
        // Not for ever: some disks never come back.
        away = Array(away.sorted { $0.date > $1.date }.prefix(100))
        UserDefaults.captura.set(try? JSONEncoder().encode(items.filter(\.isRecording).map(Self.saved) + away), forKey: "recordings")
    }

    nonisolated private static func recordingItem(_ url: URL, date: Date, zoom: String?) async -> HistoryItem? {
        guard let duration = try? await AVURLAsset(url: url).load(.duration), let frame = await frame(of: url, duration: duration.seconds) else { return nil }
        let small = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        return HistoryItem(id: url.path, url: url, date: date, thumbnail: small, duration: duration.seconds, zoom: zoom)
    }

    nonisolated private static func frame(of url: URL, duration: TimeInterval) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let frame = try? await generator.image(at: CMTime(seconds: min(1, duration / 2), preferredTimescale: 600)).image else { return nil }
        return SmallPicture.tile(of: frame)
    }

    /// Refreshes a capture's Recents thumbnail from an edited render (annotations
    /// + framing), so the menu reflects the tools the user applied. The capture
    /// file on disk stays the untouched original; only the in-memory thumbnail
    /// changes.
    func updateThumbnail(forCaptureAt url: URL, from image: NSImage) {
        guard let item = items.first(where: { $0.url == url }), let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        item.small.make(from: cgImage)
        OriginalFile.dropTraces(of: url)
        words.changed(item)
        // Dragging it out must give the edited version from now on.
        let export = exportFile(for: item), options = exportOptions
        // What stands in for it is never older than the last cover.
        if held[item.id] != nil { held[item.id] = image }
        try? FileManager.default.removeItem(at: export)
        PinnedPicture.refresh(item.id, image)
        let document = documentURL(for: item), marks = version(of: item)
        let whole = wholeFile(for: item), needsWhole = AnnotationStore.isIncomplete(document), points = image.size
        inOrder(item.id) { [self] in
            let data = await Task.detached(priority: .userInitiated) { ImageEncoder.data(for: cgImage, pointSize: points, options: options) }.value
            // Edited again meanwhile: this would be the old picture with a new date.
            @MainActor func isMissing() -> Bool { held[item.id] == nil || lacksRoom.contains(item.id) }
            if let data, version(of: item) == marks, isMissing(), options == exportOptions {
                try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
                try? ScreenshotMark.write(data, to: export, isScreenshot: item.isScreenshot)
            }
            await Task.detached(priority: .userInitiated) {
                guard needsWhole else { return _ = try? FileManager.default.removeItem(at: whole) }
                try? ImageEncoder.losslessPNG(for: cgImage, pointSize: points)?.write(to: whole, options: .atomic)
            }.value
            if version(of: item) == marks, isMissing() {
                if !needsWhole || isFresh(whole, for: item) || isFresh(export, for: item) {
                    hold(item, nil)
                } else {
                    // Without the finished picture the translation in it is gone.
                    if lacksRoom.insert(item.id).inserted {
                        HUD.show(icon: "externaldrive.badge.exclamationmark", "The changes could not be kept. Is the disk full?", duration: 5, untilSeen: true)
                    }
                    hold(item, image)
                }
            }
            for file in savedFiles(of: item) where !(await replace(file, with: image, made: options == exportOptions ? data : nil, marks: marks, of: item)) && file.isUntouched {
                // Somebody may have covered a password.
                HUD.show(icon: "exclamationmark.triangle", "The file in \(file.url.deletingLastPathComponent().folderName) still shows the old picture", duration: 5, untilSeen: true)
            }
        }
    }

    // MARK: - Small pictures

    /// Loads the small picture of an item the menu shows.
    func loadThumbnail(of item: HistoryItem) async {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let item = items[index], next = items[(index + 1)...].prefix(4)
        if await !loadKept(item) {
            // Not for what only flies past.
            if index >= Self.first { try? await Task.sleep(for: .milliseconds(150)) }
            if Task.isCancelled {
            } else if item.isRecording {
                // Quick, and a disk in the network that does not answer must not
                // hold up the others.
                await makeSmall(of: item)
            } else {
                await SmallPicture.inTurn { await self.makeSmall(of: item) }
            }
        }
        // A tile should not come in empty when its picture is ready.
        for item in next where !Task.isCancelled { _ = await loadKept(item) }
    }

    private func isEdited(_ item: HistoryItem) -> Bool { held[item.id] != nil || Self.changed(documentURL(for: item)) != nil }

    /// The small copy that the file carries. True when there is nothing left
    /// to do.
    private func loadKept(_ item: HistoryItem) async -> Bool {
        guard item.thumbnail == nil, !item.small.isComing else { return true }
        guard !item.isRecording, !isEdited(item) else { return false }
        let url = item.url, version = item.small.version
        guard let small = await Task.detached(priority: .userInitiated, operation: { OriginalFile(url)?.small }).value, !isEdited(item) else { return false }
        show(small, of: item, version)
        return true
    }

    private func makeSmall(of item: HistoryItem) async {
        guard item.thumbnail == nil, !item.small.isComing else { return }
        let url = item.url, version = item.small.version, isEdited = isEdited(item)
        var small: CGImage?, original: OriginalFile?
        if let duration = item.duration {
            small = await Self.frame(of: url, duration: duration)
        } else if isEdited {
            // With the edits: a covered password stays covered here too. Only
            // drawing them needs the main thread, and the menu waits for that.
            let made = exportFile(for: item)
            if isFresh(made, for: item) {
                small = await Task.detached(priority: .userInitiated) { (try? Data(contentsOf: made)).flatMap(SmallPicture.tile(of:)) }.value
            } else if let picture = finished(item)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                small = await Task.detached(priority: .userInitiated) { SmallPicture.tile(of: picture) }.value
            }
        } else {
            (small, original) = await Task.detached(priority: .userInitiated) {
                let file = OriginalFile(url)
                return (file?.makeSmall(), file)
            }.value
        }
        // Covered meanwhile: this one still shows what is under it.
        guard isEdited == self.isEdited(item) else { return await makeSmall(of: item) }
        guard let small, items.contains(where: { $0.id == item.id }) else { return }
        show(small, of: item, version)
        // In order, so that nothing gets a small copy on its way to the Trash.
        if let original { inOrder(item.id) { await Task.detached(priority: .utility) { original.keep(small) }.value } }
    }

    private func show(_ small: CGImage, of item: HistoryItem, _ version: Int) {
        item.small.show(small, version)
        remember(thumbnailOf: item.id)
    }

    /// More at a time than anyone looks at, and about 12 MB.
    private func remember(thumbnailOf id: String) {
        pictured.removeAll { $0 == id }
        pictured.append(id)
        guard pictured.count > 120, let old = pictured.firstIndex(where: { id in items.first { $0.id == id }?.small.isShown != true }) else { return }
        let id = pictured.remove(at: old)
        items.first { $0.id == id }?.small.forget()
    }

    /// What the menu shows when it opens, and a little more.
    private static let first = 8

    /// The menu closed. The first pictures stay for the next look, and where
    /// somebody had stopped; the others are quick to get again.
    func menuClosed() {
        for (index, item) in items.enumerated() where index >= Self.first && !item.small.isShown { item.small.forget() }
        let left = Set(items.filter { $0.thumbnail != nil }.map(\.id))
        pictured.removeAll { !left.contains($0) }
    }

    // MARK: - Words

    /// What is in the pictures, to find one again.
    private(set) lazy var words = RecentWords(self)

    /// What to read, and which edits are in it. Never the original of a picture
    /// that somebody edited: its words may be covered. Nil while there is
    /// nothing good to read.
    enum Page { case file(URL), picture(TextPage) }
    func page(of item: HistoryItem) -> (page: Page, marks: Date?)? {
        guard !item.isRecording, held[item.id] == nil, unsaved[item.id] == nil, !EditorWindowController.isStoring(documentURL: documentURL(for: item)) else { return nil }
        guard let marks = version(of: item) else { return (.file(item.url), nil) }
        let made = exportFile(for: item)
        if isFresh(made, for: item) { return (.file(made), marks) }
        return finished(item).flatMap { TextPage($0) }.map { (.picture($0), marks) }
    }

    /// Not when it was edited meanwhile.
    func keep(words: String, marks: Date?, of item: HistoryItem) {
        inOrder(item.id) { [self] in
            guard isKept(item), isAsRead(item, marks) else { return }
            let url = item.url
            await Task.detached(priority: .utility) { OriginalFile(url)?.keep(words: words, marks: marks) }.value
        }
    }

    /// Nobody edited it since then.
    func isAsRead(_ item: HistoryItem, _ marks: Date?) -> Bool { held[item.id] == nil && version(of: item) == marks }
    func isKept(_ item: HistoryItem) -> Bool { items.contains { $0.id == item.id } }
    /// Its last edits are not on the disk.
    func isHeld(_ item: HistoryItem) -> Bool { held[item.id] != nil }

    /// What was read in this picture as it is now.
    nonisolated static func words(of url: URL) -> String? { OriginalFile(url)?.words(marks: version(of: url)) }

    // MARK: - The person's folder

    /// A file Captura wrote to the person's folder. The list is kept with the
    /// original, so it goes when the picture goes.
    private struct SavedFile: Codable {
        var path: String
        var bytes: Int
        var date: Date
        /// When the edits in it were made.
        var marks: Date?

        var url: URL { URL(fileURLWithPath: path) }
        /// Not moved, and not changed by anybody else.
        var isUntouched: Bool {
            let now = try? FileManager.default.attributesOfItem(atPath: path)
            return now?[.size] as? Int == bytes && (now?[.modificationDate] as? Date).map { abs($0.timeIntervalSince(date)) < 0.01 } == true
        }

        init?(_ url: URL, marks: Date?) {
            guard let now = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let bytes = now[.size] as? Int, let date = now[.modificationDate] as? Date else { return nil }
            (path, self.bytes, self.date, self.marks) = (url.path, bytes, date, marks)
        }
    }

    nonisolated private static let savedKey = "dev.arthurmachado.Captura.savedFiles"

    /// Files in the person's folder that are still as Captura wrote them.
    private func savedFiles(of item: HistoryItem) -> [SavedFile] {
        let list = Self.attribute(Self.savedKey, of: item.url).flatMap { try? JSONDecoder().decode([SavedFile].self, from: $0) } ?? []
        return list.filter(\.isUntouched)
    }

    nonisolated private static func attribute(_ key: String, of url: URL) -> Data? {
        let size = getxattr(url.path, key, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, key, $0.baseAddress, size, 0, 0) }
        return read == size ? data : nil
    }

    private func remember(_ file: SavedFile?, of item: HistoryItem) {
        guard let file, let data = try? JSONEncoder().encode(savedFiles(of: item).filter { $0.path != file.path } + [file]) else { return }
        _ = data.withUnsafeBytes { setxattr(item.url.path, Self.savedKey, $0.baseAddress, data.count, 0, 0) }
    }

    /// Puts the finished picture in `folder` with `write`, or gives the file
    /// that is there already.
    ///
    /// `made` is the picture as it was captured, when somebody needed that file
    /// already.
    func save(_ item: HistoryItem, to folder: URL, made: EncodedPicture? = nil, write: @escaping (NSImage, String) async -> URL?) async -> URL? {
        await inOrder(item.id) { [self] in
            let marks = version(of: item)
            let there = savedFiles(of: item).last { $0.url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }
            if let there, there.marks == marks, held[item.id] == nil { return there.url }
            let name = item.url.deletingPathExtension().lastPathComponent, format = exportOptions.format
            if there == nil, let data = await usable(made, for: item, exportOptions)?.file, version(of: item) == marks, held[item.id] == nil,
               let url = await Self.write(data, name, format, in: folder, isScreenshot: item.isScreenshot) {
                remember(SavedFile(url, marks: marks), of: item)
                return url
            }
            guard let image = finished(item) else {
                HUD.show(icon: "exclamationmark.triangle", "The picture could not be made ready")
                return nil
            }
            if let there {
                if await replace(there, with: image, marks: marks, of: item) { return there.url }
                HUD.show(icon: "exclamationmark.triangle", "Could not save to \(folder.folderName)", duration: 3)
                return nil
            }
            guard let url = await write(image, name) else { return nil }
            remember(SavedFile(url, marks: marks), of: item)
            return url
        }.value
    }

    /// A new file with a name that is free. Nil when that failed.
    nonisolated static func write(_ data: Data, _ name: String, _ format: Preferences.ImageFormat, in folder: URL, isScreenshot: Bool) async -> URL? {
        await Task.detached(priority: .utility) {
            let url = CaptureName.unused(name, format.rawValue, in: folder)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (try? ScreenshotMark.write(data, to: url, isScreenshot: isScreenshot, replaces: false)) == nil ? nil : url
        }.value
    }

    /// Same name, same format, new picture. `made` is that picture as an
    /// export, when it is there already.
    @discardableResult
    private func replace(_ file: SavedFile, with image: NSImage, made: Data? = nil, marks: Date?, of item: HistoryItem) async -> Bool {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let format = Preferences.ImageFormat(rawValue: file.url.pathExtension) else { return false }
        var options = exportOptions
        options.format = format
        let made = options == exportOptions ? made : nil
        let points = image.size
        let isReplaced = await Task.detached(priority: .utility) { [options] in
            let manager = FileManager.default
            guard let data = made ?? ImageEncoder.data(for: source, pointSize: points, options: options),
                  let room = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file.url, create: true) else { return false }
            defer { try? manager.removeItem(at: room) }
            let new = room.appendingPathComponent(file.url.lastPathComponent)
            // Keeps the tags and the place on the desktop.
            guard (try? data.write(to: new)) != nil, file.isUntouched else { return false }
            if item.isScreenshot { ScreenshotMark.put(on: new) }
            return (try? manager.replaceItemAt(file.url, withItemAt: new)) != nil
        }.value
        if isReplaced { remember(SavedFile(file.url, marks: marks), of: item) }
        return isReplaced
    }

    // MARK: - Deleting

    /// Tests have their own.
    var moveToTrash: (URL) async -> Bool = { await HistoryService.recycle($0) }

    /// A test run has a Trash of its own.
    static func recycle(_ url: URL) async -> Bool {
        guard TestRun.isActive else { return (try? await NSWorkspace.shared.recycle([url])) != nil }
        let trash = TestRun.folder.appendingPathComponent("Trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let place = CaptureName.unused(url.deletingPathExtension().lastPathComponent, url.pathExtension, in: trash)
        return (try? FileManager.default.moveItem(at: url, to: place)) != nil
    }

    /// To the Trash, with the file Captura saved for it. An edited picture goes
    /// there as the person knows it: a covered password must not come back.
    func delete(_ item: HistoryItem) {
        guard item.isRecording else { return throwAway(item, withSavedFiles: true) }
        items.removeAll { $0.id == item.id }
        saveRecordings()
        inOrder(item.id) { [self] in
            RecordingWindowController.leave(item.url)
            if let zoom = item.zoom { await ZoomStore.shared.cancel(zoom) }
            guard await moveToTrash(item.url) else {
                guard !FileManager.default.fileExists(atPath: item.url.path) else { return bringBack(item) }
                // Not there any more, so nothing went to the Trash. What is not in the
                // file yet goes on when it only has a new name.
                HUD.show(icon: "exclamationmark.triangle", "The video was moved or deleted")
                if let zoom = item.zoom, ZoomStore.shared.isReady(zoom) { ZoomStore.shared.leave(zoom) }
                return ZoomStore.shared.resume()
            }
            ZoomStore.shared.thrownAway(item.zoom)
        }
    }

    /// What did not reach the Trash is not lost.
    private func bringBack(_ item: HistoryItem, isDiskFull: Bool = false) {
        if !items.contains(where: { $0.id == item.id }) {
            items.append(item)
            items.sort { $0.date > $1.date }
            if item.isRecording { saveRecordings() }
        }
        if let zoom = item.zoom { ZoomStore.shared.tryAgain(zoom, item.url) }
        HUD.show(icon: "exclamationmark.triangle", item.isRecording ? "The video could not be moved to the Trash" : isDiskFull ? "The picture could not be moved to the Trash. Is the disk full?" : "The picture could not be moved to the Trash", duration: 3)
    }

    /// Everything in Recents. Files in the person's folder stay, and so do
    /// videos: they are only forgotten.
    func clear() {
        for item in items where !item.isRecording { throwAway(item, withSavedFiles: false) }
        (items.compactMap(\.zoom) + away.compactMap(\.zoom)).forEach(ZoomStore.shared.leave)
        items.removeAll()
        away.removeAll()
        saveRecordings()
    }

    private func throwAway(_ item: HistoryItem, withSavedFiles: Bool) {
        // An open editor would write its marks again, for a picture that is gone.
        EditorWindowController.window(documentURL: documentURL(for: item))?.close()
        if CaptureCard.current?.item == item.id { CaptureCard.close() }
        items.removeAll { $0.id == item.id }
        PinnedPicture.close(item.id)
        inOrder(item.id) { [self] in
            let files = withSavedFiles ? savedFiles(of: item) : []
            var left: URL?
            for file in files where !(await moveToTrash(file.url)) { left = file.url }
            // Right after each other: a new picture can take over the name.
            guard await flatten(item) else { return bringBack(item, isDiskFull: true) }
            OriginalFile.dropTraces(of: item.url)
            guard await moveToTrash(item.url) else { return bringBack(item) }
            erase(item)
            held[item.id] = nil
            if let left, FileManager.default.fileExists(atPath: left.path) {
                HUD.show(icon: "exclamationmark.triangle", "The file in \(left.deletingLastPathComponent().folderName) could not be moved to the Trash", duration: 5, untilSeen: true)
            } else if withSavedFiles { HUD.show(icon: "trash", "Moved to the Trash") }
        }
    }

    /// The finished picture takes the place of the original, so that only this
    /// one can be in the Trash. False when it cannot be made.
    private func flatten(_ item: HistoryItem) async -> Bool {
        let document = documentURL(for: item), url = item.url
        guard held[item.id] != nil || Self.changed(document) != nil else { return true }
        // After a crash a translation can be lost; the covers never are.
        let picture = finished(item) ?? image(for: item).flatMap { AnnotationStore.render($0, documentURL: document, shadowMargin: shadowMargin(of: item), anyway: true) }
        guard let picture, let source = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        // On a full disk this makes the room that the finished picture needs.
        try? FileManager.default.removeItem(at: exportFile(for: item))
        let points = picture.size
        OriginalFile.dropTraces(of: url)
        let isWritten = await Task.detached(priority: .utility) {
            (try? ImageEncoder.losslessPNG(for: source, pointSize: points)?.write(to: url, options: .atomic)) != nil
        }.value
        if isWritten {
            try? FileManager.default.removeItem(at: document)
        } else if AnnotationStore.isIncomplete(document), !isFresh(wholeFile(for: item), for: item) {
            // The file it came from is the one that went.
            lacksRoom.insert(item.id)
            hold(item, picture)
        }
        return isWritten
    }

    private func erase(_ item: HistoryItem) {
        for file in [item.url, documentURL(for: item), wholeFile(for: item), exportFile(for: item)] { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: - Cleaning up

    /// Once a day, and when the Mac wakes up: the app runs for weeks.
    private func keepClean() {
        let day = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.cleanSoon(after: 0) }
        }
        day.tolerance = 7_200
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cleanSoon(after: 60) }
        }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { await self?.checkRecordings() }
            }
        }
    }

    private func cleanSoon(after seconds: Double) {
        guard isLoaded else { return }
        nextClean?.cancel()
        nextClean = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.checkRecordings()
            await self?.clean()
        }
    }

    /// Takes out what is too old or too much, and files whose picture is gone.
    func clean() async {
        let directory = directory, exportDirectory = exportDirectory
        let (files, exports) = await Task.detached(priority: .utility) { (Self.sizes(in: directory), Self.sizes(in: exportDirectory)) }.value
        let today = now(), (isDateSure, looks) = Self.trust(today, after: looks)
        self.looks = looks
        func isOld(_ item: HistoryItem) -> Bool { isDateSure && today.timeIntervalSince(item.date) > Double(keepsDays) * 86_400 }

        var bytes = 0
        for (index, item) in items.filter({ !$0.isRecording }).enumerated() {
            let document = documentURL(for: item), isEdited = files[document.lastPathComponent] != nil
            bytes += (files[item.id] ?? 0) + (files[document.lastPathComponent] ?? 0) + (files[wholeFile(for: item).lastPathComponent] ?? 0) + (exports[exportFile(for: item).lastPathComponent] ?? 0)
            guard !EditorWindowController.isOpen(documentURL: document), !PinnedPicture.isShowing(item.id) else { continue }
            if isOld(item) || index >= mostPictures || bytes > mostBytes {
                await inOrder(item.id) { [self] in
                    // Work that cannot be put in the Trash is not lost.
                    if isEdited {
                        guard await flatten(item), await moveToTrash(item.url) else { return }
                    }
                    erase(item)
                    items.removeAll { $0.id == item.id }
                }.value
            } else if let marks = version(of: item) {
                // The app or the Mac went down before the editor was closed,
                // so these edits never reached the person's folder.
                let late = savedFiles(of: item).filter { $0.marks != marks }
                guard !late.isEmpty, let image = finished(item) else { continue }
                await inOrder(item.id) { [self] in
                    for file in late { await replace(file, with: image, marks: marks, of: item) }
                }.value
            }
        }
        if items.contains(where: { $0.isRecording && isOld($0) }) {
            items.filter { $0.isRecording && isOld($0) }.compactMap(\.zoom).forEach(ZoomStore.shared.leave)
            items.removeAll { $0.isRecording && isOld($0) }
            saveRecordings()
        }
        ZoomStore.shared.clean(keeping: Set(items.compactMap(\.zoom) + away.compactMap(\.zoom)))

        let known = Set((files.keys.filter { $0.lowercased().hasSuffix(".png") } + items.map(\.id)).map { ($0 as NSString).deletingPathExtension })
        func isLeft(_ name: String) -> Bool { !known.contains((name as NSString).deletingPathExtension) }
        for name in files.keys where (name.hasSuffix(".captura") || name.hasSuffix(".finished")) && isLeft(name) {
            let file = directory.appendingPathComponent(name)
            if !EditorWindowController.isOpen(documentURL: file) { try? FileManager.default.removeItem(at: file) }
        }
        for name in exports.keys where isLeft(name) { try? FileManager.default.removeItem(at: exportDirectory.appendingPathComponent(name)) }
    }

    /// What Recents takes on the disk.
    func usedBytes() async -> Int {
        let directory = directory, exportDirectory = exportDirectory
        return await Task.detached(priority: .utility) {
            Self.sizes(in: directory).values.reduce(0, +) + Self.sizes(in: exportDirectory).values.reduce(0, +)
        }.value + ZoomStore.shared.usedBytes()
    }

    nonisolated private static func sizes(in folder: URL) -> [String: Int] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)) ?? []
        return Dictionary(files.compactMap { url in
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { (url.lastPathComponent, $0) }
        }) { first, _ in first }
    }

    // MARK: - Internals

    private func load() {
        let directory = directory
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { () -> [HistoryItem] in
                let urls = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
                )) ?? []
                return urls.filter { $0.pathExtension.lowercased() == "png" }.compactMap { url in
                    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate.map {
                        HistoryItem(
                            id: url.lastPathComponent, url: directory.appendingPathComponent(url.lastPathComponent), date: $0,
                            isScreenshot: getxattr(url.path, Self.openedKey, nil, 0, 0, 0) < 0
                        )
                    }
                }
            }.value
            guard let self else { return }
            // Captures taken while this was loading are already listed, or
            // deleted again.
            let known = Set(items.map(\.id)).union(queue.keys)
            items = (items + found.filter { !known.contains($0.id) }).sorted { $0.date > $1.date }
            isLoaded = true
            await checkRecordings()
            if !TestRun.isActive { await clean() }
        }
    }

    nonisolated private static let joinedKey = "dev.arthurmachado.Captura.joined"
    nonisolated private static let openedKey = "dev.arthurmachado.Captura.opened"

    // MARK: - Window shots

    /// The see-through room around the picture of a window, kept with its
    /// file: a background replaces it.
    func shadowMargin(of item: HistoryItem) -> CGFloat {
        if let unsaved = unsaved[item.id] { return unsaved.shadowMargin }
        var value: Double = 0
        let read = getxattr(item.url.path, Self.marginKey, &value, MemoryLayout<Double>.size, 0, 0)
        return read == MemoryLayout<Double>.size ? CGFloat(value) : 0
    }

    nonisolated private static let marginKey = "dev.arthurmachado.Captura.shadowMargin"

    nonisolated private static func rememberShadowMargin(_ margin: CGFloat, of url: URL) {
        guard margin > 0 else { return }
        var value = Double(margin)
        setxattr(url.path, marginKey, &value, MemoryLayout<Double>.size, 0, 0)
    }
}
