#if DEBUG
import AppKit

/// Finding a screenshot by its words: `--test-regressions search`.
@MainActor
enum SearchTests {
    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") { RegressionTests.check("search: \(name)", passed, detail) }

    static func run() async {
        finding()
        await reading()
        await notReading()
        await forReal()
    }

    private static func finding() {
        let calendar = Calendar(identifier: .gregorian), now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12))!
        func page(_ name: String, _ words: String?, daysAgo: Int = 0) -> RecentPage {
            RecentPage(HistoryItem(id: name, url: URL(fileURLWithPath: "/tmp/\(name) 2026-12-28 at 12.00.00.png"), date: now.addingTimeInterval(-Double(daysAgo) * 86_400)), words, now: now)
        }
        let pages = [
            page("Safari", "Lake cabin\nThree nights for two people\nBooking code K-4471"),
            page("Mail", "Your invoice 2291 from Müller\nThank you for your order", daysAgo: 1),
            page("Notes", "Smart card for the gym\nCarla Müller", daysAgo: 4),
            page("Preview", "scar tissue", daysAgo: 5),
            page("Maps", "東京都渋谷区の地図", daysAgo: 40),
            page("Terminal", nil, daysAgo: 41),
        ]
        func found(_ query: String) -> [String] { RecentPage.find(query, in: pages).map(\.item.id) }
        check("a word", found("cabin") == ["Safari"], "\(found("cabin"))")
        check("without capitals and accents", found("muller") == ["Mail", "Notes"] && found("MÜLLER") == found("muller"))
        check("all the words, in any order", found("order invoice") == ["Mail"] && found("cabin invoice").isEmpty)
        check("the app and the day count too", found("mail yesterday") == ["Mail"] && found("safari k-4471") == ["Safari"] && found("24 december") == ["Notes"])
        let screenshots = Set(found("screenshot"))
        check("in the language of Captura too", found("mail \(String(localized: "yesterday"))") == ["Mail"] && Set(found(String(localized: "Screenshot"))) == screenshots && screenshots.count == pages.count)
        check("one that nobody read yet has its name", found("terminal") == ["Terminal"])
        check("words that begin so come first", found("car") == ["Notes", "Preview"], "\(found("car"))")
        check("part of a sentence without spaces", found("渋谷") == ["Maps"])
        check("nothing for nothing", found("  ").isEmpty && found("zebra").isEmpty)

        func line(_ query: String) -> [FoundPicture.Part]? { RecentPage.find(query, in: pages).first?.line }
        check("it says where", line("invoice")?.map(\.text) == ["Your ", "invoice", " 2291 from Müller"] && line("invoice")?.map(\.isFound) == [false, true, false], "\(line("invoice") ?? [])")
        check("the line with the most of the words", line("two nights")?.map(\.text).joined() == "Three nights for two people")
        check("only its name: no line", line("terminal") == nil && RecentPage.find("terminal", in: pages).count == 1)
        let long = RecentPage.marked(String(repeating: "before this ", count: 20) + "needle " + String(repeating: "after that ", count: 20), ["needle"])
        let text = long.map(\.text).joined()
        check("a long line is cut around the word", text.hasPrefix("\u{2026}") && text.hasSuffix("\u{2026}") && text.count < 100 && long.filter(\.isFound).map(\.text) == ["needle"], text)
        check("words that lie over each other", RecentPage.marked("football", ["foot", "ootb", "ball"]).map(\.text) == ["foot", "b", "all"], "\(RecentPage.marked("football", ["foot", "ootb", "ball"]))")
        let many = (0..<1_000).map { page("Page \($0)", (0..<80).map { "Line \($0) with some words on it" }.joined(separator: "\n") + ($0 % 100 == 0 ? "\nneedle" : "")) }
        let start = Date(), hits = RecentPage.find("needle", in: many).count, took = Date().timeIntervalSince(start)
        check("a thousand screenshots at once", hits == 10 && took < 0.25, String(format: "%.0f ms", took * 1000))
    }

    /// With words that are given, so that every moment can be tried.
    private static func reading() async {
        let box = RegressionTests.RecentsBox(), history = box.history, words = history.words
        let asked = Asked()
        words.reader = { files, each in
            for (index, file) in files.enumerated() {
                await asked.add(file)
                await each(index, await asked.answer)
            }
        }
        func settle(_ isDone: () async -> Bool) async { for _ in 0..<200 where await !isDone() { try? await Task.sleep(for: .milliseconds(20)) } }
        func ids(_ query: String) async -> [String] { await words.find(query).map(\.id) }

        let plain = history.record(Capture(image: RegressionTests.RecentsBox.secret, source: "Bank"))!, second = history.record(Capture(image: RegressionTests.RecentsBox.secret, source: "Notes"))!
        await RunningWrites.finish()
        await words.begin()
        await settle { await ids("password").count == 2 }
        let first = await ids("password"), files = await asked.files
        check("old ones are read when somebody searches", first == [second.id, plain.id] && files == [second.url, plain.url], "\(first) \(files.map(\.lastPathComponent))")
        await RunningWrites.finish()
        check("the words stay with the original", OriginalFile.hasWords(plain.url) && HistoryService.words(of: plain.url) == "my password")
        words.end()
        await words.begin()
        let again = await asked.files.count
        check("nothing is read twice", await ids("password").count == 2 && again == 2 && words.left == 0)

        // Covered: at once nobody can find it, and later by what is left.
        await asked.set("my \u{2588}\u{2588}\u{2588} secret garden")
        box.cover(plain)
        check("covered in the file: the old words do not count", HistoryService.words(of: plain.url) == nil)
        history.updateThumbnail(forCaptureAt: plain.url, from: history.finished(plain)!)
        let covered = await ids("password")
        check("what was covered cannot be found", covered == [second.id] && !OriginalFile.hasWords(plain.url), "\(covered)")
        await RunningWrites.finish()
        words.end()
        await words.begin()
        await settle { await ids("garden").count == 1 }
        let last = await asked.files.last
        check("the picture with its cover is read again", await ids("garden") == [plain.id] && last != plain.url, last?.lastPathComponent ?? "none")
        await RunningWrites.finish()

        // Covered while it is read.
        words.end()
        let third = history.record(Capture(image: RegressionTests.RecentsBox.secret, source: "Late"))!
        await RunningWrites.finish()
        await asked.set("late password")
        await asked.set { @MainActor in box.cover(third) }
        await words.begin()
        await settle { await asked.files.last == third.url }
        try? await Task.sleep(for: .milliseconds(100))
        await RunningWrites.finish()
        let late = await ids("late password")
        check("covered while it was read: these words are not kept", late.isEmpty && HistoryService.words(of: third.url) == nil && !OriginalFile.hasWords(third.url), "\(late)")
        await asked.set(nil as (@Sendable () async -> Void)?)

        history.delete(second)
        await RunningWrites.finish()
        check("a deleted one is gone", await !ids("password").contains(second.id))
        check("the Trash gets no words", box.trash.count == 1 && !box.trash.contains(where: OriginalFile.hasWords))
        words.end()
    }

    /// Without power, without a reader, and with a picture that ends it.
    private static func notReading() async {
        let box = RegressionTests.RecentsBox(), history = box.history, words = history.words
        let all = (0..<40).map { history.record(Capture(image: RegressionTests.RecentsBox.secret, source: "Page \($0)"))! }
        await RunningWrites.finish()
        let asked = Asked()
        var hasPower = false
        words.hasPowerToSpare = { hasPower }
        func settle(_ isDone: () async -> Bool) async { for _ in 0..<200 where await !isDone() { try? await Task.sleep(for: .milliseconds(20)) } }
        func rest() async {
            words.end()
            try? await Task.sleep(for: .milliseconds(100))
            await RunningWrites.finish()
        }

        words.reader = { files, each in
            for (index, file) in files.enumerated() {
                try? await Task.sleep(for: .milliseconds(10))
                await asked.add(file)
                await each(index, "my password")
            }
        }
        await words.begin()
        await settle { await asked.files.count > 2 }
        words.end()
        try? await Task.sleep(for: .milliseconds(700))
        let few = await asked.files.count
        check("on a battery it stops with the search", few == 16, "\(few) of 40")
        hasPower = true
        await words.begin()
        await settle { await asked.files.count > 18 }
        words.end()
        await settle { await asked.files.count == 40 }
        check("with power it reads on", await asked.files.count == 40, "\(await asked.files.count) of 40")
        await rest()

        // The reader does not work at all.
        for item in all { OriginalFile.dropTraces(of: item.url) }
        await asked.clear()
        words.reader = { files, _ in
            await asked.add(files[0])
            throw CocoaError(.featureUnsupported)
        }
        await words.begin()
        await settle { words.missing > 0 }
        check("without a reader it does not try for every group, and says so", await asked.files.count == 1 && words.left == 0 && words.missing == 40, "\(await asked.files.count) times, \(words.missing) missing")
        words.end()
        check("only to somebody who searches", words.missing == 0)
        await words.begin()
        await settle { words.missing > 0 }
        check("and not again at once", await asked.files.count == 1 && words.missing == 40)
        await rest()

        // Two of them end the other process.
        let other = RegressionTests.RecentsBox(), last = other.history.words
        let items = (0..<10).map { other.history.record(Capture(image: RegressionTests.RecentsBox.secret, source: "Page \($0)"))! }
        await RunningWrites.finish()
        await asked.clear()
        let bad = [items[3].url, items[7].url]
        last.reader = { files, each in
            await asked.add(files[0])
            for (index, file) in files.enumerated() {
                if bad.contains(file) { return }
                await each(index, "my password")
            }
        }
        await last.begin()
        await settle { last.missing == 2 }
        let found = await last.find("password").count
        check("a picture that ends the reader does not take the others with it", found == 8 && last.missing == 2 && last.left == 0, "\(found) found, \(last.missing) missing")
        check("and is left out", await asked.files.count == 3, "\(await asked.files.count) times")
        last.end()

        // The reader is there and reads nothing: that does not make them unreadable for ever.
        for item in items { OriginalFile.dropTraces(of: item.url) }
        await asked.clear()
        last.reader = { files, each in
            await asked.add(files[0])
            for index in files.indices { await each(index, nil) }
        }
        await last.begin()
        await settle { last.missing == 10 }
        last.end()
        await last.begin()
        let pause = await asked.files.count
        last.end()
        last.patience = (0, 0)
        last.reader = { files, each in for index in files.indices { await each(index, "my password") } }
        await last.begin()
        await settle { last.missing == 0 && last.left == 0 }
        let again = await last.find("password").count
        check("a reader that reads nothing gets a rest, and then another try", pause == 1 && again == 10, "\(pause) times, \(again) found")
        last.end()

        // On a full disk the cover is only in the memory.
        let held = items[0]
        await RunningWrites.finish()
        check("before the cover it is known", OriginalFile.hasWords(held.url))
        other.history.hold(held, SamplePicture.hills(NSSize(width: 400, height: 300)))
        let isDropped = !OriginalFile.hasWords(held.url)
        await last.begin()
        let after = await last.find("password").map(\.id)
        check("a cover that the disk did not take hides the words too", isDropped && !after.contains(held.id) && after.count == 9, "\(after.count) found")
        last.end()
        other.history.hold(held, nil)
    }

    private actor Asked {
        private(set) var files: [URL] = []
        private var words = "my password", before: (@Sendable () async -> Void)?
        var answer: String { get async { let now = words; await before?(); return now } }
        func add(_ file: URL) { files.append(file) }
        func clear() { files = [] }
        func set(_ words: String) { self.words = words }
        func set(_ before: (@Sendable () async -> Void)?) { self.before = before }
    }

    /// Three real files, in the other process.
    private static func forReal() async {
        let folder = TestRun.folder.appendingPathComponent("words", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = SamplePicture.page, source = page.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let files = ["one", "broken", "two"].map { folder.appendingPathComponent("\($0).png") }
        for file in [files[0], files[2]] { try? ImageEncoder.losslessPNG(for: source, pointSize: page.size)?.write(to: file) }
        try? Data("no picture".utf8).write(to: files[1])
        let answers = Answers(), start = Date()
        do { try await TextHelper.words(in: files) { await answers.add($0, $1) } } catch { check("it reads", false, "\(error)") }
        let read = await answers.all
        check("files are read one by one", read.map(\.0) == [0, 1, 2] && read[1].1 == nil, "\(read.map(\.0))")
        check("with all their words", read.first?.1?.contains("Lake cabin") == true && read.first?.1?.contains("4471") == true && read.last?.1 == read.first?.1, read.first?.1?.replacingOccurrences(of: "\n", with: " / ") ?? "nothing")
        print(String(format: "      %.1f s for two pages", Date().timeIntervalSince(start)))
    }

    private actor Answers {
        private(set) var all: [(Int, String?)] = []
        func add(_ index: Int, _ words: String?) { all.append((index, words)) }
    }
}
#endif
