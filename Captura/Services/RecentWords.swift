import AppKit

/// The words in the pictures of Recents, so that one can be found again.
///
/// A picture is read once, a few seconds after it was taken, in a process of its
/// own that lets everything else go first. Its words stay with its original, like
/// its small copy, so they are gone when the picture is. They are the words of the
/// picture as the person knows it: an edit throws them away, because it may have
/// covered them, and the picture is read again.
@MainActor
final class RecentWords: ObservableObject {
    /// Pictures that somebody who searches now cannot find by their words yet.
    @Published private(set) var left = 0
    /// Pictures whose words nobody could read: nothing found does not mean that it
    /// is not there.
    @Published private(set) var missing = 0
    /// Goes up when there is more to find.
    @Published private(set) var version = 0

    private unowned let history: HistoryService
    /// Only while somebody searches: a year of words is some megabytes.
    private var pages: [String: RecentPage] = [:]
    private var isSearching = false
    /// To read, the newest first.
    private var waiting: [HistoryItem] = []
    /// Taken or edited now. They are read on a battery too, the old ones are not.
    private var fresh: Set<String> = []
    /// Could not be read, and how often. A few times are enough until the next start.
    private var tries: [String: Int] = [:]
    /// So many could not be read one after the other. Soon it is not the pictures.
    private var doubts = 0
    /// The last time the reader itself did not work, as on a full disk. Trying is half a
    /// minute of work, so not for every screenshot.
    private var failed: Date?
    private var reading: Task<Void, Never>?
    private var catchingUp: Task<Void, Never>?

    /// Tests read by themselves.
    var reader: ([URL], @escaping @Sendable (Int, String?) async -> Void) async throws -> Void = { try await TextHelper.words(in: $0, each: $1) }
    /// Without a battery to save. Tests never start by themselves.
    var isAllowed: () -> Bool = { !TestRun.isActive && !ProcessInfo.processInfo.isLowPowerModeEnabled }
    var hasPowerToSpare: () -> Bool = { TextHelper.hasPowerToSpare }
    /// After the reader failed: while somebody searches, and otherwise.
    var patience = (searching: 300.0, quiet: 3_600.0)

    init(_ history: HistoryService) { self.history = history }

    // MARK: - Reading

    /// Right after a screenshot nobody searches for it, and something else may
    /// still be at work.
    func read(_ item: HistoryItem, after seconds: Double) {
        guard isAllowed() || isSearching else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(1))
            self?.fresh.insert(item.id)
            self?.add([item])
        }
    }

    /// Somebody edited it: what is known about it may be covered now.
    func changed(_ item: HistoryItem) {
        if pages.removeValue(forKey: item.id) != nil { version += 1 }
        tries[item.id] = nil
        read(item, after: 8)
    }

    /// What is not read yet, from before this was there or from a day without a
    /// charger. While the Mac has power to spare, so that nobody waits later.
    func catchUp() {
        guard !TestRun.isActive else { return }
        catchingUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(180), tolerance: .seconds(60))
            guard !Task.isCancelled, let self, hasPowerToSpare() else { return }
            await add(unread())
        }
    }

    private func unread() async -> [HistoryItem] {
        let items = history.items.filter { !$0.isRecording && canRead($0) }
        return await Task.detached(priority: .utility) { items.filter { HistoryService.words(of: $0.url) == nil } }.value
    }

    private func canRead(_ item: HistoryItem) -> Bool { tries[item.id, default: 0] < 3 }

    private func add(_ items: [HistoryItem]) {
        guard failed.map({ Date().timeIntervalSince($0) > (isSearching ? patience.searching : patience.quiet) }) ?? true else { return count() }
        let known = Set(waiting.map(\.id))
        waiting += items.filter { !known.contains($0.id) && canRead($0) && history.isKept($0) }
        waiting.sort { $0.date > $1.date }
        count()
        guard reading == nil, !waiting.isEmpty else { return }
        reading = Task { [weak self] in
            while let self {
                // They go on another day, or when somebody searches.
                if !isSearching, !hasPowerToSpare() { waiting.removeAll { !self.fresh.contains($0.id) } }
                guard !waiting.isEmpty else { break }
                // Not too many: a newer one goes before the rest of them.
                let some = Array(waiting.prefix(16))
                waiting.removeFirst(some.count)
                await read(some)
                fresh.subtract(some.map(\.id))
                count()
            }
            self?.reading = nil
            self?.count()
        }
    }

    private func count(plus more: Int = 0) {
        let now = isSearching ? waiting.count + more : 0
        if left != now { left = now }
        let lost = isSearching && now == 0 ? history.items.count { !$0.isRecording && pages[$0.id]?.isRead != true } : 0
        if missing != lost { missing = lost }
    }

    private func read(_ items: [HistoryItem]) async {
        var files: [(item: HistoryItem, file: URL, marks: Date?)] = []
        for item in items where history.isKept(item) {
            switch history.page(of: item) {
            case nil: break
            case (.file(let file), let marks)?: files.append((item, file, marks))
            case (.picture(let page), let marks)?:
                // Its finished picture is not on the disk, which is rare.
                guard !TestRun.isActive else { continue }
                guard let lines = try? await TextHelper.lines(in: page) else { return rest() }
                took(lines.map(\.text).joined(separator: "\n"), marks, of: item)
            }
        }
        guard !files.isEmpty else { return }
        count(plus: files.count)
        let list = files
        answers = 0
        do {
            try await reader(list.map(\.file)) { [weak self] index, words in
                guard list.indices.contains(index) else { return }
                await self?.took(words, list[index].marks, of: list[index].item)
                await self?.answered(index + 1, of: list.count)
            }
        } catch { return rest() }
        // It ended in the middle of one: that one is left out, and the others go on.
        guard answers < list.count, isPicture(list[answers].item) else { return }
        waiting = list[(answers + 1)...].map(\.item).filter(history.isKept) + waiting
    }

    /// This one could not be read. False when it seems to be the reader: macOS throws
    /// parts of it away on a full disk.
    @discardableResult
    private func isPicture(_ item: HistoryItem) -> Bool {
        tries[item.id, default: 0] += 1
        doubts += 1
        guard doubts >= 3 else { return true }
        rest()
        return false
    }

    private func rest() { (failed, waiting, fresh, doubts) = (Date(), [], [], 0) }

    /// How many of those that are read now are done.
    private var answers = 0
    private func answered(_ done: Int, of all: Int) {
        answers = done
        count(plus: all - done)
    }

    private func took(_ words: String?, _ marks: Date?, of item: HistoryItem) {
        guard let words else { return _ = isPicture(item) }
        (failed, doubts) = (nil, 0)
        // Edited while it was read: these are the words from before.
        guard history.isKept(item), history.isAsRead(item, marks) else { return read(item, after: 4) }
        history.keep(words: words, marks: marks, of: item)
        guard isSearching else { return }
        pages[item.id] = RecentPage(item, words)
        version += 1
    }

    // MARK: - Searching

    /// Somebody wants to search: everything that is known, and the rest is read
    /// now.
    func begin() async {
        guard !isSearching else { return }
        isSearching = true
        let items = history.items, held = Set(items.filter(history.isHeld).map(\.id))
        let known = await Task.detached(priority: .userInitiated) {
            items.map { RecentPage($0, $0.isRecording ? "" : held.contains($0.id) ? nil : HistoryService.words(of: $0.url)) }
        }.value
        guard isSearching else { return }
        for page in known where pages[page.item.id] == nil { pages[page.item.id] = page }
        version += 1
        catchingUp?.cancel()
        add(known.filter { !$0.isRead }.map(\.item))
    }

    func end() {
        isSearching = false
        pages = [:]
        count()
    }

    func find(_ words: String) async -> [FoundPicture] {
        let items = history.items, pages = pages
        return await Task.detached(priority: .userInitiated) {
            // Taken since the search began, or edited: by its name at least.
            RecentPage.find(words, in: items.map { pages[$0.id] ?? RecentPage($0, nil) })
        }.value
    }
}

/// What can be found of one picture or video.
struct RecentPage: @unchecked Sendable {
    let item: HistoryItem
    let isRead: Bool
    fileprivate let words: String
    /// The same without capitals and accents, line for line.
    private let plain: [UInt8]
    /// The app and the day: "safari thursday 24 december 2026 today".
    private let about: [UInt8]

    init(_ item: HistoryItem, _ words: String?, now: Date = Date()) {
        (self.item, self.words, isRead) = (item, words ?? "", words != nil)
        plain = Array(Self.plain(self.words).utf8)
        about = Array(Self.plain("\(item.source) \(item.day(now: now)) \(item.date.formatted(Self.day)) \(item.isRecording ? Self.video : Self.screenshot)").utf8)
    }

    /// In English too: people know the English word, or changed the language.
    private static let video = "video recording \(String(localized: "Video")) \(String(localized: "Recording"))", screenshot = "screenshot \(String(localized: "Screenshot"))"
    private static let day = Date.FormatStyle(locale: .words).weekday(.wide).day().month(.wide).year()

    static func plain(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    // MARK: - Finding

    /// All the words, anywhere in the picture, its app or its day. Where they are
    /// whole words or their beginnings comes first, then the newest.
    static func find(_ query: String, in pages: [RecentPage]) -> [FoundPicture] {
        let typed = query.split(whereSeparator: \.isWhitespace).map(String.init), words = typed.map { Array(plain($0).utf8) }
        guard !words.isEmpty else { return [] }
        var good: [FoundPicture] = [], other: [FoundPicture] = []
        for page in pages {
            guard !Task.isCancelled else { return [] }
            var isGood = true, isThere = true
            for word in words {
                let inPage = page.place(of: word, in: page.plain), inAbout = page.place(of: word, in: page.about)
                guard inPage != nil || inAbout != nil else { isThere = false; break }
                isGood = isGood && (inPage?.isStart == true || inAbout?.isStart == true)
            }
            guard isThere else { continue }
            let found = FoundPicture(item: page.item, line: page.line(with: words, typed))
            if isGood { good.append(found) } else { other.append(found) }
        }
        return good + other
    }

    /// The first place where a word begins with it, or any place.
    private func place(of word: [UInt8], in text: [UInt8]) -> (index: Int, isStart: Bool)? {
        var first: Int?, from = 0
        while let index = Self.search(word, in: text, from: from) {
            // Chinese and Japanese have no spaces: there every place is good.
            if index == 0 || !Self.isLetter(text[index - 1]) || word[0] >= 0x80 { return (index, true) }
            first = first ?? index
            from = index + 1
        }
        return first.map { ($0, false) }
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (97...122).contains(byte) || byte >= 0x80 }

    private static func search(_ word: [UInt8], in text: [UInt8], from: Int) -> Int? {
        guard text.count - from >= word.count else { return nil }
        return text.withUnsafeBytes { all in
            word.withUnsafeBytes { part in
                memmem(all.baseAddress! + from, all.count - from, part.baseAddress!, part.count).map { UnsafeRawPointer($0) - all.baseAddress! }
            }
        }
    }

    /// The line that has the most of the words, with them marked. Nil when they
    /// are only in the name.
    private func line(with words: [[UInt8]], _ typed: [String]) -> [FoundPicture.Part]? {
        let lines = plain.split(separator: 10, omittingEmptySubsequences: false).map(Array.init)
        var best: (index: Int, score: Int)?
        for (index, line) in lines.enumerated() {
            let score = words.reduce(0) { sum, word in sum + (place(of: word, in: line).map { $0.isStart ? 3 : 2 } ?? 0) }
            if score > best?.score ?? 0 { best = (index, score) }
        }
        let whole = self.words.split(separator: "\n", omittingEmptySubsequences: false)
        guard let best, whole.indices.contains(best.index) else { return nil }
        return Self.marked(String(whole[best.index]), typed)
    }

    /// Long lines are cut around the first word, at a space.
    static func marked(_ line: String, _ words: [String], most: Int = 90) -> [FoundPicture.Part] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.count > most, let first = words.compactMap({ text.range(of: $0, options: options)?.lowerBound }).min() {
            let before = text.distance(from: text.startIndex, to: first)
            if before > 30 {
                let near = text.index(first, offsetBy: -24)
                let start = text[near..<first].firstIndex(of: " ").map(text.index(after:)) ?? near
                text = "\u{2026}" + text[start...]
            }
            if text.count > most { text = String(text.prefix(most)).trimmingCharacters(in: .whitespaces) + "\u{2026}" }
        }
        var places: [Range<String.Index>] = []
        for word in words {
            var from = text.startIndex
            while from < text.endIndex, let place = text.range(of: word, options: options, range: from..<text.endIndex), !place.isEmpty {
                places.append(place)
                from = place.upperBound
            }
        }
        var parts: [FoundPicture.Part] = [], end = text.startIndex
        for place in places.sorted(by: { $0.lowerBound < $1.lowerBound }) where place.upperBound > end {
            let start = max(place.lowerBound, end)
            if start > end { parts.append(.init(text: String(text[end..<start]), isFound: false)) }
            parts.append(.init(text: String(text[start..<place.upperBound]), isFound: true))
            end = place.upperBound
        }
        if end < text.endIndex { parts.append(.init(text: String(text[end...]), isFound: false)) }
        return parts
    }
}

struct FoundPicture: Identifiable, @unchecked Sendable {
    struct Part: Equatable { let text: String; let isFound: Bool }
    let item: HistoryItem
    /// The line that has the words. Nil when only its name has them.
    let line: [Part]?
    var id: String { item.id }
}

extension HistoryItem {
    /// The app it shows: "Safari 2026-12-24 at 14.05.12.png" is "Safari". The
    /// word in the middle can be of any language.
    var source: String {
        let name = url.deletingPathExtension().lastPathComponent
        return name.range(of: #" \d{4}-\d{2}-\d{2} [^\d]{0,8}\d{2}\.\d{2}\.\d{2}"#, options: .regularExpression).map { String(name[..<$0.lowerBound]) } ?? name
    }

    /// "today", "yesterday" or "24 December".
    func day(now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return String(localized: "today") }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: before) { return String(localized: "yesterday") }
        let style = Date.FormatStyle(locale: .words).day().month(.wide)
        return date.formatted(isThisYear(now) ? style : style.year())
    }

    /// "today, 14:05". After a year nobody asks for the hour.
    func when(now: Date = Date()) -> String {
        isThisYear(now) ? String(localized: "\(day(now: now)), \(date.formatted(date: .omitted, time: .shortened))") : day(now: now)
    }

    private func isThisYear(_ now: Date) -> Bool { Calendar.current.isDate(date, equalTo: now, toGranularity: .year) || now.timeIntervalSince(date) < 7 * 86_400 }
}
