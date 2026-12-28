#if DEBUG
import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import zlib

/// Copied text, opened pictures and the mark on files. Real pictures of text
/// go through the real reader; slow and broken readers are made up.
extension RegressionTests {
    static func textAndFiles(_ preferences: Preferences) async {
        await paragraphs()
        layout()
        languages()
        await reading()
        await codes()
        await openedPictures()
        await marks(preferences)
        actions()
        sameFiles()
        await smallCopies()
        await letGo()
    }

    // MARK: - Text

    /// A Retina picture of lines of text, black on white.
    private static func page(_ width: Int, _ height: Int, _ texts: [(String, CGRect)], size: CGFloat = 14, typed: Bool = false, hyphens: Float = 0) -> CGImage {
        canvas(width * 2, height * 2) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width * 2, height: height * 2))
            context.scaleBy(x: 2, y: 2)
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            style.hyphenationFactor = hyphens
            for (text, place) in texts {
                (text as NSString).draw(with: place, options: .usesLineFragmentOrigin, attributes: [
                    .font: typed ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size),
                    .foregroundColor: NSColor.black, .paragraphStyle: style,
                ])
            }
        }
    }

    private static func read(_ picture: CGImage) async -> String {
        let found = try? await OCRService().find(in: NSImage(cgImage: picture, size: NSSize(width: picture.width / 2, height: picture.height / 2)), patience: .seconds(120))
        return if case .text(let text) = found { text } else { "\(String(describing: found))" }
    }

    private final class Broken: @unchecked Sendable { var isBroken = true }

    private static func paragraphs() async {
        let harbour = "The harbour was quiet that morning, and nobody noticed the small boat until it had already passed the lighthouse. She put down her cup and walked to the window to see who was coming home so early."
        let town = "By noon the whole town knew about it. Some said it was the old captain, others that it was only a fisherman who had lost his way in the fog."
        func same(_ name: String, _ picture: CGImage, _ wanted: String) async {
            let text = await read(picture)
            check("copied text: \(name)", text == wanted, text == wanted ? "" : text.replacingOccurrences(of: "\n", with: " | ").replacingOccurrences(of: "\t", with: " > "))
        }
        await same("paragraphs", page(420, 260, [(harbour, CGRect(x: 20, y: 16, width: 380, height: 120)), (town, CGRect(x: 20, y: 140, width: 380, height: 120))]), "\(harbour)\n\(town)")
        await same("two columns", page(760, 220, [(harbour, CGRect(x: 20, y: 16, width: 330, height: 200)), (town, CGRect(x: 400, y: 16, width: 330, height: 200))]), "\(harbour)\n\(town)")
        let long = "The international organization published extraordinary recommendations concerning transportation infrastructure and environmental responsibilities."
        await same("split words", page(260, 260, [(long, CGRect(x: 20, y: 16, width: 170, height: 240))], hyphens: 1), long)
        func cell(_ text: String, _ column: CGFloat, _ row: CGFloat) -> RecognizedTextBlock { RecognizedTextBlock(text: text, bounds: CGRect(x: column * 340, y: row * 60, width: CGFloat(text.count) * 14, height: 30), confidence: 1) }
        let bank = [["Rent", "- 1200", "March"], ["Salary", "+ 3400", "March"], ["Food", "- 300", "April"]], towns = [["1. Lisbon", "4.80", "12 March"], ["2. Porto", "4.65", "14 March"], ["3. Braga", "4.40", "19 March"]]
        for (name, rows) in [("amounts", bank), ("numbered rows", towns)] {
            let text = OCRService.text(from: rows.enumerated().flatMap { y, row in row.enumerated().map { cell($1, CGFloat($0), CGFloat(y)) } })
            check("a table with \(name) stays one", text == rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"), text)
        }
        let lists = OCRService.text(from: [cell("1. Milk", 0, 0), cell("2. Bread", 0, 1), cell("1. Rope", 1, 0), cell("2. Nails", 1, 1)])
        check("two lists beside each other do not", !lists.contains("\t"), lists)
        let steps = OCRService.text(from: [cell("1. Milk", 0, 0), cell("2. Bread", 0, 1), cell("3. Eggs", 0, 2), cell("Home", 1, 0), cell("Lists", 1, 1), cell("Settings", 1, 2)])
        check("nor a list beside a menu", !steps.contains("\t"), steps)
        // A reader that leaves out lines, until it is built again.
        for (name, words, isGuess, left) in [("one line", 1, false, 0), ("three lines", 3, false, 1), ("a language the quick one does not know", 10, true, 2)] {
            let all = (0..<words).map { RecognizedTextBlock(text: "the harbour was quiet \($0)", bounds: CGRect(x: 0, y: $0 * 60, width: 300, height: 30), confidence: 1) }
            let state = Broken(), service = OCRService()
            service.reader = TextReader(codes: { _ in [] }, fast: isGuess ? nil : { _ in all }, accurate: { _ in state.isBroken ? Array(all.prefix(left)) : all }, isHealthy: { !state.isBroken }, repair: { _ in state.isBroken = false; return true })
            let found = try? await service.lines(in: SamplePicture.page)
            check("a broken reader is noticed with \(name)", found?.count == words && !state.isBroken, "\(found?.count ?? -1)")
        }
        // Nobody waits any more, for example because a code was found first.
        let kept = Broken()
        let reader = TextReader(accurate: { _ in throw CancellationError() }, isHealthy: { false }, repair: { _ in kept.isBroken = false; return true })
        for isLate in [false, true] {
            let reading = Task {
                while !Task.isCancelled { await Task.yield() }
                return try await reader.carefully(nil, { if !isLate { throw CancellationError() } }, lines: { _ in [] }).isWhole
            }
            reading.cancel()
            _ = await reading.result
        }
        check("a reading that is stopped does not throw the reader away", kept.isBroken)
        let columns = (0..<3).flatMap { [cell("The harbour was quiet that", 0, CGFloat($0) * 0.6)] } + (0..<3).flatMap { [cell("By noon the whole town", 1.5, CGFloat($0) * 0.6)] }
        let translated = EditorWindowController.groupIntoParagraphs(columns, imageSize: CGSize(width: 1000, height: 300), pixelSize: CGSize(width: 1000, height: 300))
        check("columns are translated one after the other", translated.map(\.lines.count) == [3, 3] && translated[0].text.hasPrefix("The harbour"), "\(translated.map(\.text))")
        let list = "Shopping for the weekend\n\u{2022} Two bottles of milk\n\u{2022} Bread from the corner bakery\n\u{2022} A dozen eggs\n\u{2022} Dark chocolate"
        await same("a list", page(420, 200, [(list, CGRect(x: 20, y: 16, width: 380, height: 180))]), list)
        // About as long as each other, and nothing starts with a capital.
        for (name, lines) in [
            ("things to do", ["buy bread and some milk", "call the bank about the card", "send the contract to Anna", "book the train to Berlin"]),
            ("messages of a program", ["fix the crash when a picture is gone", "add a check for the new text reader", "remove the old window and its button"]),
            ("a chat", ["what time does the train leave?", "around nine in the morning", "okay see you at the station"]),
            ("a chat with one capital", ["What time does the train leave?", "around nine in the morning", "okay see you at the station."]),
            ("files", ["meeting notes from last week.docx", "holiday photos from the lake.zip", "budget for the new kitchen.xlsx", "letter to the landlord in May.pdf"]),
            ("a poem", ["The evening settles on the lake", "And all the boats have gone to sleep", "The lights are burning by the shore", "For everyone who cannot sleep"]),
        ] {
            await same(name, page(420, 130, lines.enumerated().map { ($1, CGRect(x: 20, y: 14 + $0 * 24, width: 380, height: 24)) }, size: 15), lines.joined(separator: "\n"))
        }
        let warning = "Your changes could not be saved because the file is open in another app"
        await same("one sentence", page(420, 80, [(warning, CGRect(x: 20, y: 16, width: 300, height: 60))]), warning)
        let rows = [["Name", "Amount", "Date"], ["Rent", "1,200.00", "1 March"], ["Groceries", "342.50", "4 March"], ["Internet", "59.00", "12 March"]]
        await same("a table", page(520, 160, rows.enumerated().flatMap { y, row in
            row.enumerated().map { x, cell in (cell, CGRect(x: 20 + x * 170, y: 14 + y * 30, width: 160, height: 24)) }
        }), rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"))
        let commands = "$ git clone https://github.com/example/project.git\n$ cd project && npm install --save-dev typescript\n$ docker run -it --rm -v $(pwd):/app node:20 bash"
        await same("commands", page(620, 120, [(commands, CGRect(x: 20, y: 16, width: 590, height: 100))], size: 13, typed: true), commands)
        let log = "error: could not find the module named Lake\nwarning: the variable was never used here\nnote: build failed after three seconds"
        await same("a terminal", page(620, 120, [(log, CGRect(x: 20, y: 16, width: 590, height: 100))], size: 13, typed: true), log)
        for (name, text) in [
            ("Chinese and English", "今天早上港口很安静，没有人注意到那条小船已经过了灯塔。她放下手机走到窗边，想看看是谁这么早回家。她用 MacBook 写了一封信。"),
            ("Japanese", "今朝の港はとても静かで、小さな船が灯台を過ぎるまで誰も気づきませんでした。彼女は窓のところへ行きました。"),
            ("Russian and English", "Сегодня утром в порту было тихо, и никто не заметил лодку, пока она не прошла маяк. Она закрыла MacBook и подошла к окну, чтобы увидеть, кто вернулся домой."),
        ] {
            let result = await read(page(420, 160, [(text, CGRect(x: 20, y: 16, width: 380, height: 140))], size: 16))
            // Vision decides about the space next to a foreign word.
            check("copied text: \(name)", result.filter { $0 != " " } == text.filter { $0 != " " } && !result.contains("\n"), result.replacingOccurrences(of: "\n", with: " | "))
        }
    }

    /// Without the reader, so that only the layout is judged.
    private static func layout() {
        func text(_ lines: [String], x: CGFloat = 40, step: CGFloat = 42) -> String {
            OCRService.text(from: lines.enumerated().map { index, line in
                // A little uneven, like real letters.
                RecognizedTextBlock(text: line, bounds: CGRect(x: x, y: CGFloat(index) * step, width: CGFloat(line.count) * (index % 2 == 0 ? 13 : 13.6), height: 30), confidence: 1)
            })
        }
        let chinese = ["今天要去超市买牛奶和面包", "明天早上给银行打个电话", "把合同寄给公司里的安娜"]
        check("a Chinese list stays a list", text(chinese) == chinese.joined(separator: "\n"))
        let korean = ["오늘 아침 항구는 아주 조용했고, 작은 배가", "등대를 지날 때까지 아무도 알아차리지 못했다"]
        check("a Korean sentence is one line", text(korean) == korean.joined(separator: " "))
        let settings = ["General", "Appearance", "Privacy & Security", "Desktop & Dock", "Displays"]
        check("a menu stays a menu", text(settings) == settings.joined(separator: "\n"))
        let chat = ["Are you coming tonight?", "Yes, but a bit later", "I have to finish something first", "No problem, see you there"]
        check("messages stay apart", text(chat) == chat.joined(separator: "\n"))
        let numbers = ["C02XL0O1JGH5 and the rest of it", "88B-0O1l5S-77A"]
        check("serial numbers stay apart", text(numbers) == numbers.joined(separator: "\n"))
        check("a wide gap is a new paragraph", text(["the small boat had passed the old", "lighthouse before anybody saw it"], step: 80).contains("\n"))
        check("no text is no text", text([]) == "" && text([" "]) == "")
        check("code, links and commands are exact", ["https://example.com/a", "npm install react", "let a = 5", "sk_live_81", "A1B2-C3D4", "foo(); }"].allSatisfy(TextLayout.isExact))
        check("sentences are not", ["The rate was 4.5 percent in 2024.", "Make sure that it is closed", "Go to the harbour - it is close", "See you at 14:05, Anna"].allSatisfy { !TextLayout.isExact($0) })
        check("Russian letters in English words", TextLayout.untangled("3. \u{0422}\u{0443}\u{0440}\u{0435} the password") == "3. Type the password" && TextLayout.untangled("как она") == "как она")
    }

    private static func languages() {
        let known = ["en-US", "fr-FR", "pt-BR", "zh-Hans", "zh-Hant", "ko-KR", "ja-JP", "ru-RU"]
        func result(_ names: String...) -> [String] { OCRService.languages(for: names, known: known) }
        check("English comes last", result("en-NZ", "zh-Hans-CN", "pt-BR") == ["zh-Hans", "pt-BR", "en-US"])
        check("both kinds of Chinese", result("zh-Hant-TW") == ["zh-Hant", "en-US"] && result("zh-Hans-SG") == ["zh-Hans", "en-US"])
        check("an unknown language is left out", result("ka-GE") == ["en-US"])
    }

    private nonisolated static func block(_ text: String, _ confidence: Float = 0.5) -> RecognizedTextBlock {
        RecognizedTextBlock(text: text, bounds: CGRect(x: 0, y: 0, width: text.count * 13, height: 30), confidence: confidence)
    }

    private static func reading() async {
        struct Broken: Error {}
        let image = SamplePicture.page
        func service(
            fast: (@Sendable (CGImage) throws -> [RecognizedTextBlock])?, codes: [String] = [], slow: Double = 0, accurate: @escaping @Sendable () throws -> [RecognizedTextBlock]
        ) -> OCRService {
            let service = OCRService()
            let quick = fast
            service.reader = TextReader(codes: { _ in codes }, fast: quick.map { fast in { try fast($0.picture) } }, accurate: { _ in
                try await Task.sleep(for: .seconds(slow))
                return try accurate()
            }, isHealthy: { true }, repair: { _ in true })
            return service
        }
        func find(_ service: OCRService) async -> (OCRService.Found?, Double) {
            let start = Date(), found = try? await service.find(in: image, patience: .milliseconds(300))
            return (found, Date().timeIntervalSince(start))
        }
        let good: @Sendable () -> [RecognizedTextBlock] = { [block("the right words")] }
        check("nothing there is not a failure", await find(service(fast: { _ in [] }) { [] }).0 == .nothing)
        check("a failure is not nothing", await find(service(fast: { _ in [] }) { throw Broken() }).0 == nil)
        check("a quick answer is the accurate one", await find(service(fast: { _ in [block("the quick words")] }, accurate: good)).0 == .text("the right words"))
        let late = await find(service(fast: { _ in [block("the quick words")] }, slow: 1.5, accurate: good))
        check("the first time does not take long", late.0 == .text("the quick words") && late.1 < 1, "\(late.1) s")
        check("no guess in another alphabet", await find(service(fast: { _ in [block("3aMeTMll llOAKy noKa OHa He")] }, slow: 0.8, accurate: good)).0 == .text("the right words"))
        check("other languages wait", await find(service(fast: nil, slow: 0.8, accurate: good)).0 == .text("the right words"))
        check("nothing yet is not nothing", await find(service(fast: { _ in [] }, slow: 0.8, accurate: good)).0 == .text("the right words"))
        check("when only the accurate reading fails", await find(service(fast: { _ in [block("the quick words")] }) { throw Broken() }).0 == .text("the quick words"))
        check("a code without text", await find(service(fast: { _ in [block("Scan me")] }, codes: ["https://example.com"]) { throw Broken() }).0 == .codes(["https://example.com"]))
        let page = (0..<8).map { _ in block("a line of a page that also has a code on it") }
        if case .text = await find(service(fast: { _ in page }, codes: ["x"], accurate: { page })).0 { check("a page with a code is a page", true) } else { check("a page with a code is a page", false) }
    }

    static func code(_ text: String, side: Int = 260) -> CGImage {
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        let output = filter.outputImage!
        let picture = CIContext().createCGImage(output, from: output.extent)!
        return canvas(side + 120, side + 160) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: side + 120, height: side + 160))
            context.interpolationQuality = .none
            context.draw(picture, in: CGRect(x: 60, y: 110, width: side, height: side))
            ("Scan me for the menu" as NSString).draw(at: NSPoint(x: 60, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.black])
        }
    }

    private static func codes() async {
        check("another process can read a page", await TextHelper.isHealthy())
        let picture = code("https://example.com/menu")
        let found = try? await OCRService().find(in: NSImage(cgImage: picture, size: NSSize(width: 190, height: 210)))
        check("a QR code is read", found == .codes(["https://example.com/menu"]), "\(String(describing: found))")
    }

    // MARK: - Pictures from Finder

    private static func file(_ name: String, _ picture: CGImage, _ type: UTType, _ facts: [CFString: Any] = [:], copies: Int = 1) -> URL {
        let url = TestRun.folder.appendingPathComponent(name)
        let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, copies, nil)!
        for _ in 0..<copies { CGImageDestinationAddImage(writer, picture, facts as CFDictionary) }
        CGImageDestinationFinalize(writer)
        return url
    }

    private static func openedPictures() async {
        // Red on top, blue below.
        func halves(_ space: CGColorSpace, _ width: Int = 60, _ height: Int = 40) -> CGImage {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(colorSpace: space, components: [0.8, 0.1, 0.1, 1])!)
            context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
            context.setFillColor(CGColor(colorSpace: space, components: [0.1, 0.1, 0.8, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
            return context.makeImage()!
        }
        func picture(_ image: NSImage?) -> CGImage? { image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let plain = halves(ImageEncoder.sRGB)
        for (type, name) in [(UTType.png, "a.png"), (.jpeg, "a.jpg"), (.heic, "a.heic"), (.tiff, "a.tiff"), (.gif, "a.gif")] {
            let url = file("open-\(name)", plain, type, copies: type == .gif ? 3 : 1), before = try? Data(contentsOf: url)
            let read = picture(try? PictureFile.read(url))
            let color = read.map { Array(pixels($0)[0..<3]) } ?? []
            check("opens \(name)", read?.width == 60 && read?.height == 40 && color.count == 3 && color[0] > 180 && color[2] < 60 && (try? Data(contentsOf: url)) == before, "\(color)")
        }
        check("PNG keeps every pixel", picture(try? PictureFile.read(file("open-exact.png", plain, .png))).map { pixels($0) == pixels(plain) } == true)
        // Lying on its left side: the top of the photo is the right side of the file.
        let turned = picture(try? PictureFile.read(file("open-turned.jpg", plain, .jpeg, [kCGImagePropertyOrientation: 6])))
        let corner = turned.map { pixels($0) } ?? []
        check("a photo is turned the right way up", turned?.width == 40 && turned?.height == 60 && corner[0] < 60 && corner[(40 - 1) * 4] > 180)
        let wide = CGColorSpace(name: CGColorSpace.displayP3)!
        let normal = picture(try? PictureFile.read(file("open-wide.png", halves(wide), .png)))
        check("wide color becomes normal color", normal?.colorSpace?.name == CGColorSpace.sRGB && normal?.bitsPerComponent == 8 && normal.map { pixels($0)[0] > 210 } == true)
        let retina = try? PictureFile.read(file("open-retina.png", plain, .png, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]))
        check("a Retina screenshot has its real size", retina?.size == NSSize(width: 30, height: 20))
        check("a photo is about as large as a screen", (try? PictureFile.read(file("open-photo.png", canvas(4032, 3024) { _ in }, .png)))?.size == NSSize(width: 2016, height: 1512))

        func problem(_ url: URL) -> PictureFile.Problem? { do { _ = try PictureFile.read(url); return nil } catch { return error as? PictureFile.Problem } }
        let broken = TestRun.folder.appendingPathComponent("open-broken.png"), empty = TestRun.folder.appendingPathComponent("open-empty.jpg")
        try? Data("not a picture".utf8).write(to: broken)
        try? Data().write(to: empty)
        check("a broken file is refused", problem(broken) == .broken && problem(empty) == .broken && problem(TestRun.folder) == .broken)
        // One bit for each pixel, so that the test itself stays small.
        let wideRow = 12_000 / 8, large = CGImage(
            width: 12_000, height: 9_000, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: wideRow, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: CGDataProvider(data: Data(count: wideRow * 9_000) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        check("a huge picture is refused before it is unpacked", problem(file("open-large.png", large, .png)) == .tooLarge)

        let list = Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        check("Finder offers Captura, but nothing changes by itself", list?.count == 1 && list?[0]["LSHandlerRank"] as? String == "Alternate" && (list?[0]["LSItemContentTypes"] as? [String])?.count == 6)

        // Only by the kind of content.
        let board = CopiedPicture.board
        func isOffered(_ types: NSPasteboard.PasteboardType...) -> Bool {
            board.clearContents()
            board.declareTypes(types, owner: nil)
            for type in types { board.setData(Data([1]), forType: type) }
            return CopiedPicture.isThere
        }
        check("a copied picture is offered", isOffered(.png) && isOffered(.tiff) && isOffered(.init("public.heic"), .URL))
        check("words, cells and files are not", !isOffered(.string) && !isOffered(.string, .tiff) && !isOffered(.fileURL, .tiff) && !isOffered(.pdf))
        board.releaseGlobally()
    }

    // MARK: - The mark on files

    private static func marks(_ preferences: Preferences) async {
        let folder = TestRun.folder.appendingPathComponent("marks", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("a.png")
        // Like Finder and Spotlight: looks the moment the file is there.
        let seen = Task.detached { () -> Bool? in
            for _ in 0..<200_000 where FileManager.default.fileExists(atPath: url.path) { return ScreenshotMark.isOn(url) }
            return nil
        }
        try? await Task.sleep(for: .milliseconds(20))
        try? ScreenshotMark.write(Data(count: 5_000_000), to: url, isScreenshot: true, replaces: false)
        check("a file has the mark from the first moment", await seen.value == true)
        check("a file that is there is not replaced", (try? ScreenshotMark.write(Data([1]), to: url, isScreenshot: true, replaces: false)) == nil && (try? Data(contentsOf: url).count) == 5_000_000)
        try? Data([2]).write(to: url)
        try? ScreenshotMark.write(Data([1, 2, 3]), to: url, isScreenshot: true)
        check("Save can replace a file", (try? Data(contentsOf: url)) == Data([1, 2, 3]) && ScreenshotMark.isOn(url) && (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["a.png"])
        let size = getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0)
        var value = Data(count: max(size, 0))
        _ = value.withUnsafeMutableBytes { getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, size, 0, 0) }
        check("the mark is the one of macOS", (try? PropertyListSerialization.propertyList(from: value, format: nil)) as? Bool == true && value.starts(with: Data("bplist".utf8)))

        let box = RecentsBox(), history = box.history
        let shot = history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        let opened = history.record(Capture(image: RecentsBox.secret, title: "Lake", isScreenshot: false))!
        check("a picture keeps its own name", opened.id == "Lake.png" && history.record(Capture(image: RecentsBox.secret, title: "Lake", isScreenshot: false))?.id == "Lake 2.png")
        check("what is dragged out has the mark", history.exportURL(for: shot).map(ScreenshotMark.isOn) == true)
        check("a picture from Finder has none", history.exportURL(for: opened).map(ScreenshotMark.isOn) == false && opened.spokenName().hasPrefix("Picture, today"))
        let saved = await box.save(shot)!
        ScreenshotMark.put(on: saved)
        box.cover(shot)
        history.updateThumbnail(forCaptureAt: shot.url, from: history.finished(shot)!)
        await RunningWrites.finish()
        check("the mark stays when the file is updated", ScreenshotMark.isOn(saved) && RecentsBox.isReadable(saved) == false)
        let later = HistoryService(folder: box.folder)
        for _ in 0..<100 where later.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        check("it is still known after a restart", later.items.first { $0.id == opened.id }?.isScreenshot == false && later.items.first { $0.id == shot.id }?.isScreenshot == true)
    }

    // MARK: - Shortcuts

    /// What Shortcuts reads from the app: without this file it shows nothing.
    private static func actions() {
        let file = Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents")
        let all = file.flatMap { try? JSONSerialization.jsonObject(with: Data(contentsOf: $0)) } as? [String: Any]
        let names = ((all?["actions"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
        check("four actions for Shortcuts", names == ["CopyTextIntent", "StartRecordingIntent", "StopRecordingIntent", "TakeScreenshotIntent"], "\(names)")
        check("no phrases for Siri", ((all?["autoShortcuts"] as? [Any]) ?? []).isEmpty)
    }

    // MARK: - Light on memory

    /// Made of numbers only, so that no version of macOS draws it differently:
    /// flat fields, thin lines, a soft ramp that needs dithering, and noise.
    private static func numbers(_ width: Int, _ height: Int, isSeeThrough: Bool) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4), noise: UInt32 = 7
        for y in 0..<height {
            for x in 0..<width {
                var color = [(x / 90 * 40) % 256, (y / 70 * 30) % 256, (x / 90 + y / 70) * 11 % 256]
                if x % 45 == 0 || y % 31 == 0 { color = [30, 30, 34] }
                if x > width / 2, y > height / 2 { color = [90 + x / 9 % 80, 120 + y / 7 % 60, 160 + (x + y) / 16 % 50] }
                if x < 40, y < 24 {
                    noise = noise &* 1_103_515_245 &+ 12_345
                    color = [Int(noise >> 16 & 255), Int(noise >> 20 & 255), 90]
                }
                let alpha = isSeeThrough ? min(255, x * 2 + y / 2) : 255, i = (y * width + x) * 4
                for channel in 0..<3 { bytes[i + channel] = UInt8(color[channel] * alpha / 255) }
                bytes[i + 3] = UInt8(alpha)
            }
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: ImageEncoder.sRGB,
            bitmapInfo: CGBitmapInfo(rawValue: (isSeeThrough ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    /// The colors and the unpacked rows of a palette file, as one number. The
    /// packed bytes may change with a new macOS.
    private static func fingerprint(of file: Data?) -> UInt {
        guard let file else { return 0 }
        var at = 8, packed = Data(), sum = crc32(0, nil, 0)
        func add(_ data: Data) { sum = data.withUnsafeBytes { crc32(sum, $0.bindMemory(to: UInt8.self).baseAddress, uInt(data.count)) } }
        while at + 8 <= file.count {
            let size = file[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }, name = String(decoding: file[at + 4..<at + 8], as: UTF8.self), body = Data(file[at + 8..<at + 8 + size])
            if name == "IDAT" { packed += body } else { add(body) }
            at += size + 12
        }
        var rows = Data(count: 20_000_000), count = uLong(rows.count)
        let isUnpacked = rows.withUnsafeMutableBytes { out in packed.withUnsafeBytes { uncompress(out.bindMemory(to: UInt8.self).baseAddress, &count, $0.bindMemory(to: UInt8.self).baseAddress, uLong(packed.count)) } } == Z_OK
        add(rows.prefix(isUnpacked ? Int(count) : 0))
        return sum
    }

    /// The encoder works in pieces, and nobody may notice. The numbers come
    /// from the one before it, which had the whole picture in memory.
    private static func sameFiles() {
        for (name, width, height, isSeeThrough, wanted) in [
            ("a screen", 1200, 700, false, UInt(2_784_404_250)), ("see-through", 1200, 700, true, 352_122_544),
            ("an odd size", 333, 129, false, 1_466_401_580), ("one row more than a piece", 97, 65, true, 1_088_216_899),
        ] {
            let file = ImageEncoder.data(for: numbers(width, height, isSeeThrough: isSeeThrough), pointSize: CGSize(width: width / 2, height: height / 2), options: .init())
            check("the same file as ever: \(name)", file?[25] == 3 && fingerprint(of: file) == wanted, "\(fingerprint(of: file))")
        }
    }

    /// The small copy that a file carries for the menu may never show what
    /// somebody covered, and it stays inside Captura.
    private static func smallCopies() async {
        let box = RecentsBox(), history = box.history
        func record() async -> HistoryItem {
            let item = history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
            await RunningWrites.finish()
            return item
        }
        func again(_ item: HistoryItem) async -> NSImage? {
            let later = HistoryService(folder: box.folder)
            for _ in 0..<100 where later.items.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
            await later.loadThumbnail(of: item)
            await RunningWrites.finish()
            return later.items.first { $0.id == item.id }?.thumbnail
        }
        let plain = await record(), date = plain.date
        let fromFile = await again(plain)
        check("a new file carries its small copy", OriginalFile.hasSmall(plain.url) && RecentsBox.isReadable(fromFile) == true)
        OriginalFile.dropTraces(of: plain.url)
        let made = await again(plain)
        check("an older file gets one when somebody looks", OriginalFile.hasSmall(plain.url) && RecentsBox.isReadable(made) == true)
        let changed = (try? FileManager.default.attributesOfItem(atPath: plain.url.path))?[.modificationDate] as? Date
        check("that does not change its date", changed.map { abs($0.timeIntervalSince(date)) < 5 } == true)
        check("a tile is filled", (made?.size).map { $0.width == 208 && $0.height == 132 } == true, "\(made?.size ?? .zero)")

        let covered = await record()
        box.cover(covered)
        let hidden = await again(covered)
        check("once it is covered the small copy does not count", OriginalFile.hasSmall(covered.url) && RecentsBox.isReadable(hidden) == false)
        await history.loadThumbnail(of: covered)
        history.updateThumbnail(forCaptureAt: covered.url, from: history.finished(covered)!)
        check("the old tile goes at once", covered.thumbnail == nil && !OriginalFile.hasSmall(covered.url))
        await RunningWrites.finish()
        for _ in 0..<50 where covered.thumbnail == nil { try? await Task.sleep(for: .milliseconds(10)) }
        check("and the new one has the cover", RecentsBox.isReadable(covered.thumbnail) == false)

        let replaced = await record(), carried = box.folder.appendingPathComponent("carried.png")
        let open = OriginalFile(replaced.url)
        try? FileManager.default.copyItem(at: replaced.url, to: carried)
        check("a copy of the file has nothing to show", OriginalFile.hasSmall(carried) && OriginalFile(carried)?.small == nil && open?.small != nil)
        let other = ImageEncoder.losslessPNG(for: canvas(400, 200) { $0.fill(CGRect(x: 0, y: 0, width: 400, height: 200)) }, pointSize: CGSize(width: 400, height: 200))!
        let isReplaced = history.replacePicture(of: replaced, with: other, shadowMargin: 0)
        open?.small.map { open?.keep($0) }
        check("what is late never reaches a newer file", isReplaced && !OriginalFile.hasSmall(replaced.url))

        history.delete(plain)
        history.delete(covered)
        await RunningWrites.finish()
        check("the Trash gets no small copies", box.trash.count == 2 && !box.trash.contains(where: OriginalFile.hasSmall), "\(box.trash.count)")

        history.galleryItems((0..<30).map { HistoryItem(id: "\($0).png", url: box.folder.appendingPathComponent("\($0).png"), date: Date(), thumbnail: RecentsBox.secret) })
        history.items[20].small.isShown = true
        history.menuClosed()
        let left = history.items.indices.filter { history.items[$0].thumbnail != nil }
        check("a closed menu keeps a few small pictures", left == Array(0..<8) + [20], "\(left)")
    }

    /// Once a screenshot is on the disk nobody holds its pixels, and a file
    /// that was made early is only good for a picture without edits.
    private static func letGo() async {
        let box = RecentsBox(), history = box.history, options = history.exportOptions
        weak var held: NSImage?
        var made: EncodedPicture?
        let (item, card) = autoreleasepool { () -> (HistoryItem, CaptureCardModel) in
            let image = NSImage(cgImage: ImageEncoder.scaled(interface(3000, 2000), width: 3000, height: 2000), size: NSSize(width: 1500, height: 1000))
            held = image
            made = EncodedPicture(image.cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: image.size, options: options)
            let card = CaptureCardModel(image, isCopied: true, isSaving: false, folder: "Desktop")
            Task { await card.makePicture(from: image) }
            return (history.record(Capture(image: image, source: "Lake"))!, card)
        }
        await RunningWrites.finish()
        for _ in 0..<50 where held != nil { try? await Task.sleep(for: .milliseconds(20)) }
        let small = card.picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
        check("the picture is let go once it is on the disk", held == nil && card.picture.size == card.size && small?.width == 480)

        let file = history.exportURL(for: item, made: made)
        check("a file that is made already is used", file.flatMap { try? Data(contentsOf: $0) } == made?.wait() && file.map(ScreenshotMark.isOn) == true)
        let saved = await history.save(item, to: box.saves, made: made) { _, _ in nil }
        check("also in the folder", saved.flatMap { try? Data(contentsOf: $0) } == made?.wait() && saved?.lastPathComponent == item.id)

        // The clipboard, with the picture deleted before somebody pastes.
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)")), bytes = made?.wait(), document = history.documentURL(for: item)
        defer { board.releaseGlobally() }
        weak var copied: EncodedPicture?
        func copy() {
            autoreleasepool {
                let file = EncodedPicture(interface(600, 400), pointSize: CGSize(width: 300, height: 200), options: options)
                copied = file
                Clipboard.copy(file, of: document, to: board)
            }
        }
        Clipboard.copy(made!, of: document, to: board)
        history.delete(item)
        await RunningWrites.finish()
        check("what was copied outlives its picture", bytes != nil && board.data(forType: .png) == bytes && board.data(forType: .png) == bytes)
        copy()
        let isWaiting = copied != nil, pasted = board.data(forType: .png)
        try? await Task.sleep(for: .milliseconds(100))
        check("macOS has it once it was pasted", isWaiting && copied == nil && pasted != nil && board.data(forType: .png) == pasted)
        copy()
        board.clearContents()
        board.setString("something else", forType: .string)
        // It is still being packed, and that takes a while in a debug build.
        for _ in 0..<100 where copied != nil { try? await Task.sleep(for: .milliseconds(20)) }
        check("nobody needs it once something else is copied", copied == nil)

        let secret = history.record(Capture(image: RecentsBox.secret, source: "Bank"))!
        let early = EncodedPicture(RecentsBox.secret.cgImage(forProposedRect: nil, context: nil, hints: nil)!, pointSize: RecentsBox.secret.size, options: options)
        await RunningWrites.finish()
        box.cover(secret)
        check("but never once something is covered", history.usable(early, for: secret, options) == nil && RecentsBox.isReadable(history.exportURL(for: secret, made: early)) == false)
        var given: NSImage?
        _ = await history.save(secret, to: box.saves, made: early) { image, _ in given = image; return nil }
        check("nor in the folder", RecentsBox.isReadable(given) == false && !FileManager.default.fileExists(atPath: box.saves.appendingPathComponent(secret.id).path))
        history.clear()
        await RunningWrites.finish()
    }
}
#endif
