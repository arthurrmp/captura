#if DEBUG
import AppKit
import AVFoundation
import Carbon
import ScreenCaptureKit
import SwiftUI

/// Each check here is a bug that shipped once. `--test-regressions` needs no
/// permissions; `--test-recording` records the real screen for a few seconds.
@MainActor
enum RegressionTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  (\(detail))")")
    }

    static func run(preferences: Preferences) async -> Bool {
        failures = 0
        await textRecognition()
        encoder()
        clipboard()
        blur()
        await editor(preferences)
        await covers(preferences)
        await editorEdges(preferences)
        await copyOnClose(preferences)
        backgrounds()
        await privateDetails(preferences)
        gifWriter()
        await recordingFiles()
        await soundMix()
        colors()
        names()
        keys()
        await isolation(preferences)
        print("regressions: \(failures) failed")
        return failures == 0
    }

    // MARK: - Small things

    private static func colors() {
        for hex in [0x4A90D9, 0x808080, 0x007AFF, 0x000000, 0xFFFFFF, 0xF03E2F] {
            let picture = canvas(4, 4) { context in
                context.setFillColor(Design.hex(hex).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
            let read = ColorPickerOverlay.color(in: picture, x: 2, y: 2)?.hexString ?? "none"
            check("the picked color is the color", read == String(format: "#%06X", hex), read)
        }
    }

    private static func names() {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let name = CaptureName.make("Safari", date: date)
        check("a name says the app and a plain date", name.hasPrefix("Safari 2026-12-") && !name.contains("/") && !name.contains(":"), name)
        check("no characters that break links", CaptureName.make("A/B: C#\u{200E}", date: date).hasPrefix("AB C 2026"))
        check("no app, no guess", CaptureName.make(nil, date: date).hasPrefix("Screenshot 2026") && CaptureName.make("///", date: date).hasPrefix("Screenshot 2026"))
        let taken = TestRun.folder.appendingPathComponent("a.png")
        FileManager.default.createFile(atPath: taken.path, contents: Data([1]))
        check("nothing is overwritten", CaptureName.unused("a", "png", in: TestRun.folder).lastPathComponent == "a 2.png")
    }

    /// Whatever keyboard is active while the tests run.
    private static func keys() {
        func latin(_ characters: String, _ code: Int) -> String {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
            ).map(KeyNames.latin) ?? ""
        }
        check("digits work without Shift on a French keyboard", latin("&", kVK_ANSI_1) == "1")
        check("letters work with a Russian keyboard", latin("\u{0444}", kVK_ANSI_A).unicodeScalars.allSatisfy { $0.isASCII } && !latin("\u{0444}", kVK_ANSI_A).isEmpty)
        check("the typed letter wins on Latin keyboards", latin("q", kVK_ANSI_A) == "q")
        check("Print Screen has a name", HotkeyCombo(keyCode: UInt32(kVK_F13), modifiers: 0).displayString == "F13")
        EscapeKey.take {}
        let taken = EscapeKey.isTaken
        EscapeKey.release()
        check("Escape is given back", taken && !EscapeKey.isTaken)
    }

    /// Tests share the app with the installed copy: they must not see or
    /// change its settings and pictures.
    private static func isolation(_ preferences: Preferences) async {
        let real = UserDefaults.standard.object(forKey: "backgroundPadding") as? Double
        preferences.backgroundPadding = 77
        check("tests keep their own settings", UserDefaults.captura.double(forKey: "backgroundPadding") == 77
            && UserDefaults.standard.object(forKey: "backgroundPadding") as? Double == real)
        preferences.backgroundPadding = 48
        let history = HistoryService()
        let item = history.record(Capture(image: SamplePicture.page, source: "Lake", shadowMargin: 40))
        check("tests keep their own Recents", item?.url.path.hasPrefix(TestRun.folder.path) == true)
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: item?.url.path ?? "") { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(200))
        check("a window shot remembers its margin", item.map(history.shadowMargin) == 40)
        let twin = history.record(Capture(image: SamplePicture.page, source: "Lake", date: item?.date ?? Date()))
        check("two in one second are two", twin?.url != item?.url)
    }

    // MARK: - Pictures

    private static func canvas(_ width: Int, _ height: Int, alpha: Bool = false, draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: ImageEncoder.sRGB,
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    private static func interface(_ width: Int = 1600, _ height: Int = 1000) -> CGImage {
        canvas(width, height) { context in
            context.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for row in 0..<(height / 50) {
                ("Row \(row): the quick brown fox, 0123456789" as NSString).draw(
                    at: NSPoint(x: 40, y: row * 50 + 12),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: row % 3 == 0 ? NSColor.systemBlue : .black]
                )
            }
        }
    }

    private static func pixels(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    private static func decode(_ data: Data?) -> (image: CGImage, dpi: Double)? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (image, properties?[kCGImagePropertyDPIWidth] as? Double ?? 0)
    }

    private static func meanError(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height else { return .infinity }
        let x = pixels(a), y = pixels(b)
        var sum = 0.0
        for i in x.indices { let d = Double(x[i]) - Double(y[i]); sum += d * d }
        return sum / Double(x.count)
    }

    // MARK: - Checks

    private static func textRecognition() async {
        for (width, height) in [(1, 1), (2, 2), (3, 40), (2000, 3), (40, 1)] {
            let image = canvas(width, height) { $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
            _ = await OCRService().recognizeText(in: NSImage(cgImage: image, size: NSSize(width: width, height: height)))
        }
        check("text recognition survives tiny selections", true)
        let text = await OCRService().recognizeAllText(in: NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500)))
        check("text recognition still reads", text.contains("quick brown fox"))
    }

    private static func encoder() {
        let size = CGSize(width: 800, height: 500)
        let source = interface()
        let plain = ImageEncoder.losslessPNG(for: source, pointSize: size)
        let compact = ImageEncoder.data(for: source, pointSize: size, options: .init())
        check("lossless PNG is exact", decode(plain).map { meanError($0.image, source) } == 0)
        check("PNG keeps the Retina density", abs((decode(compact)?.dpi ?? 0) - 144) < 1)
        check("compact PNG is much smaller", (compact?.count ?? .max) * 2 < (plain?.count ?? 0), "\(compact?.count ?? 0) of \(plain?.count ?? 0)")
        check("compact PNG looks the same", (decode(compact).map { meanError($0.image, source) } ?? .infinity) < 7)

        // What the screen sends while HDR content is visible.
        let deep = CGContext(
            data: nil, width: 1600, height: 1000, bitsPerComponent: 16, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        deep.draw(source, in: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        let normal = ImageEncoder.normalized(deep.makeImage()!)
        check("16-bit captures become 8-bit without alpha", normal.bitsPerComponent == 8 && normal.alphaInfo == .noneSkipLast)

        let window = canvas(700, 500, alpha: true) { context in
            context.setShadow(offset: .zero, blur: 40, color: CGColor(gray: 0, alpha: 0.5))
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.addPath(CGPath(roundedRect: CGRect(x: 60, y: 60, width: 580, height: 380), cornerWidth: 20, cornerHeight: 20, transform: nil))
            context.fillPath()
        }
        let shadow = decode(ImageEncoder.data(for: window, pointSize: CGSize(width: 350, height: 250), options: .init()))
        check("window shadows stay see-through", shadow.map { pixels($0.image)[3] < 10 && meanError($0.image, window) < 7 } ?? false)
        let jpeg = decode(ImageEncoder.data(for: window, pointSize: CGSize(width: 350, height: 250), options: .init(format: .jpg)))
        check("JPEG fills see-through with white", (jpeg.map { pixels($0.image)[0] } ?? 0) > 240)
        let small = decode(ImageEncoder.data(for: source, pointSize: size, options: .init(standardResolution: true)))
        check("standard resolution halves Retina", small?.image.width == 800 && small?.image.height == 500)
        for (width, height) in [(1, 1), (3, 200), (257, 1)] {
            let tiny = canvas(width, height) { $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
            let result = decode(ImageEncoder.data(for: tiny, pointSize: CGSize(width: width, height: height), options: .init()))
            check("\(width)x\(height) encodes", result?.image.width == width && result?.image.height == height)
        }
    }

    /// On a pasteboard of its own: tests must not touch what the user copied.
    private static func clipboard() {
        let board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        Clipboard.copy(NSImage(cgImage: interface(3000, 2000), size: NSSize(width: 1500, height: 1000)), options: .init(), to: board)
        let data = board.data(forType: .png)
        check("a pasted capture is a small PNG", (data?.count ?? .max) < 1_000_000 && decode(data)?.image.width == 3000, "\((data?.count ?? 0) / 1024) KB, was \(3000 * 2000 * 4 / 1024) KB")
        check("nothing uncompressed is offered", board.pasteboardItems?.first?.types == [.png], "\(board.pasteboardItems?.first?.types.map(\.rawValue) ?? [])")
        check("other apps can read it as an image", NSImage(pasteboard: board)?.size == NSSize(width: 1500, height: 1000))
    }

    private static func blur() {
        // Black and white stripes: any leak of the original shows at once.
        let stripes = canvas(400, 200) { context in
            for x in stride(from: 0, to: 400, by: 8) {
                context.setFillColor(CGColor(gray: x % 16 == 0 ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 8, height: 200))
            }
        }
        guard let hidden = EditorCanvasView.obscured(stripes, block: 20, isOpaque: true, context: CIContext()) else { check("blur renders", false); return }
        let data = pixels(hidden)
        check("blur is solid up to its edges", stride(from: 3, to: data.count, by: 4).allSatisfy { data[$0] == 255 })
        // The last block at either side takes the color of the outermost
        // stripe, which gives nothing away; the top edge is what leaked.
        let edge = (40..<360).map { data[$0 * 4] }
        check("blur hides detail at its edge", Int(edge.max()!) - Int(edge.min()!) < 70, "range \(edge.min()!)-\(edge.max()!)")
    }

    private static func editor(_ preferences: Preferences) async {
        let file = TestRun.folder.appendingPathComponent("captura-regression-\(UUID().uuidString).captura")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500))
        let before = NSPasteboard.general.changeCount
        func open() -> EditorWindowController {
            EditorWindowController(image: image, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        }

        let first = open()
        check("reopening leaves the clipboard alone", NSPasteboard.general.changeCount == before)
        let canvas = first.testCanvas
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 300, y: 200, width: 80, height: 40), color: .systemRed, strokeWidth: 3))
        canvas.addAnnotation(RectangleAnnotation(bounds: CGRect(x: 420, y: 200, width: 80, height: 40), color: .systemBlue, strokeWidth: 5))
        canvas.selectAll()
        check("Select All keeps every color", canvas.annotations[1].color == .systemBlue && canvas.annotations[1].strokeWidth == 5)

        canvas.applyColorToSelection(.systemGreen)
        check("recoloring applies to the selection", canvas.annotations.allSatisfy { $0.color == .systemGreen })
        canvas.performUndo()
        check("recoloring can be undone", canvas.annotations[0].color == .systemRed && canvas.annotations[1].color == .systemBlue)

        canvas.applyColorToSelection(.systemPink)
        canvas.nudgeSelection(dx: 5, dy: 0)
        canvas.applyColorToSelection(.systemTeal)
        canvas.performUndo()
        check("a move between two recolors keeps its own undo step", canvas.annotations[0].color == .systemPink && canvas.annotations[0].bounds.minX == 305)
        canvas.performUndo()
        canvas.performUndo()

        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 200, y: 100, width: 400, height: 300))
        canvas.applyCrop()
        first.window?.close()

        let second = open()
        let reopened = second.testCanvas
        check("a crop survives reopening", reopened.image.size == NSSize(width: 400, height: 300), "\(reopened.image.size)")
        check("annotations stay in place after a crop", reopened.annotations.first?.bounds.origin == CGPoint(x: 100, y: 100))
        // The left edge of the red rectangle, in the cropped picture.
        let shared = AnnotationStore.render(image, documentURL: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let color = shared.map { picture -> ArraySlice<UInt8> in
            let i = ((picture.height - 240) * picture.width + 200) * 4
            return pixels(picture)[i..<i + 3]
        }.map(Array.init) ?? [0, 0, 0]
        check("sharing a closed capture includes its edits", shared?.width == 800 && color[0] > 200 && color[2] < 130, "\(color)")
        reopened.performUndo()
        check("undo brings the full capture back", reopened.image.size == image.size && reopened.annotations.first?.bounds.origin == CGPoint(x: 300, y: 200))
        second.window?.close()

        // Closing used to free the editor while AppKit was still closing it.
        weak var last: EditorWindowController?
        for _ in 0..<15 {
            autoreleasepool {
                let editor = open()
                last = editor
                // Behind the desktop: someone may be working here.
                editor.window?.level = .init(Int(CGWindowLevelForKey(.minimumWindow)) + 10)
                editor.showWindow(nil)
                editor.window?.close()
            }
            try? await Task.sleep(for: .seconds(0.01))
        }
        check("opening and closing editors quickly", true)
        // Each open capture holds tens of megabytes.
        for _ in 0..<30 where last != nil { try? await Task.sleep(for: .seconds(0.1)) }
        check("a closed editor is freed", last == nil)
    }

    // MARK: - Covers

    private static func page(_ lines: [(text: String, y: CGFloat, size: CGFloat)], _ size: CGSize = CGSize(width: 800, height: 500)) -> NSImage {
        SamplePicture.draw(size) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            for line in lines {
                (line.text as NSString).draw(at: NSPoint(x: 40, y: line.y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: line.size, weight: .semibold), .foregroundColor: NSColor.black,
                ])
            }
        }
    }

    private static func cgImage(_ image: NSImage) -> CGImage { image.cgImage(forProposedRect: nil, context: nil, hints: nil)! }

    private static func wait(_ seconds: Double = 10, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 20) where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private static func covers(_ preferences: Preferences) async {
        // What is hidden stays hidden, whatever button comes next.
        let picture = page([("Client Maria Santos", 300, 24), ("Invoice total due", 180, 24)])
        let area = CGRect(x: 30, y: 290, width: 300, height: 50)
        let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        let canvas = editor.testCanvas
        canvas.addAnnotation(BlurAnnotation(bounds: area))
        let read = await OCRService().recognizeAllText(in: canvas.coveredImage())
        check("reading text leaves out what is covered", !read.contains("Maria") && read.contains("Invoice"), read)
        check("the covered picture keeps every pixel", cgImage(canvas.coveredImage()).width == 1600)

        func part(_ image: NSImage) -> CGImage { cgImage(image).cropping(to: CGRect(x: 60, y: 320, width: 600, height: 100))! }
        let before = part(canvas.renderFinalImage())
        editor.translateInPlace { $0.map { $0.uppercased() } }
        await wait { canvas.annotations.contains { $0 is TranslationPatchAnnotation } }
        let translated = Clipboard.pasteboard.string(forType: .string) ?? ""
        check("translating leaves out what is covered", translated.contains("INVOICE") && !translated.contains("MARIA"), translated)
        canvas.addAnnotation(TranslationPatchAnnotation(bounds: area, text: "CLIENTE MARIA", typography: TranslationTypography.analyze(
            lines: [ParagraphLine(rect: area, text: "Client Maria Santos")], in: cgImage(picture), imageSize: picture.size
        )))
        let after = part(canvas.renderFinalImage())
        check("a cover hides translated text too", meanError(after, before) == 0, "\(meanError(after, before))")
        canvas.addAnnotation(RectangleAnnotation(bounds: area.insetBy(dx: 60, dy: 15), color: .systemRed, strokeWidth: 4))
        check("a mark on a cover stays on top", meanError(part(canvas.renderFinalImage()), before) > 10)
        editor.window?.close()

        let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://example.com/ticket".utf8)])!.outputImage!
            .transformed(by: .init(scaleX: 12, y: 12))
        let square = CIContext().createCGImage(code, from: code.extent)!
        let ticket = SamplePicture.draw(NSSize(width: 500, height: 400)) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 500, height: 400))
            context.interpolationQuality = .none
            context.draw(square, in: CGRect(x: 150, y: 100, width: 200, height: 200))
        }
        let scanner = EditorWindowController(image: ticket, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        await wait { scanner.testState.qrPayload != nil }
        check("a QR code is found", scanner.testState.qrPayload != nil)
        scanner.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 140, y: 90, width: 220, height: 220)))
        await wait { scanner.testState.qrPayload == nil }
        check("a covered QR code is gone", scanner.testState.qrPayload == nil)
        scanner.window?.close()

        // Codes at every size, covered loosely and tightly.
        var seen: [(name: String, image: CGImage)] = []
        for size in [12, 16, 24, 32, 48, 64, 90, 120] as [CGFloat] {
            let code = ["482 915", "7F3K-92QX"][Int(size) / 4 % 2], font = NSFont.systemFont(ofSize: size, weight: .semibold)
            let box = (code as NSString).size(withAttributes: [.font: font])
            let picture = page([(code, 40, size)], CGSize(width: box.width + 80, height: box.height + 80))
            for area in [CGRect(x: 36, y: 38, width: box.width + 8, height: box.height + 4),
                         CGRect(x: 38, y: 38 - font.descender, width: box.width + 4, height: font.capHeight + 4)] {
                let canvas = EditorCanvasView(image: picture)
                canvas.addAnnotation(BlurAnnotation(bounds: area))
                let covered = cgImage(canvas.renderFinalImage())
                for factor in [1, 0.25] as [CGFloat] {
                    seen.append(("\(code) at \(Int(size))", ImageEncoder.scaled(covered, width: Int(CGFloat(covered.width) * factor), height: Int(CGFloat(covered.height) * factor))))
                }
            }
        }
        // One after the other: many at once wait for each other forever.
        var leaks: [String] = []
        for (name, image) in seen {
            let text = await OCRService().recognizeAllText(in: NSImage(cgImage: image, size: .zero))
            if !text.isEmpty { leaks.append("\(name): \(text)") }
        }
        check("nothing under a blur can be read", leaks.isEmpty, leaks.joined(separator: ", "))

        let old = #"{"backgroundID":"none","backgroundPadding":48,"annotations":[{"kind":"blur","bounds":[10,10,60,20],"blurRadius":30},{"kind":"blur","bounds":[10,60,300,200],"blurRadius":10}]}"#
        let opened = (try? JSONDecoder().decode(AnnotationDocument.self, from: Data(old.utf8)))?.annotations.compactMap(AnnotationStore.decode) as? [BlurAnnotation]
        check("blurs of older versions open and are not weaker", opened?.map(\.isSolid) == [false, false] && opened?.map(\.blockSize) == [30, 80])

        // Solid: one color, nothing else, also after saving. And in a picture
        // with see-through places, where a blur alone would let it shine through.
        let solid = BlurAnnotation(bounds: CGRect(x: 30.3, y: 290.7, width: 300, height: 50), color: .systemRed)
        let saved = AnnotationStore.encode(solid).flatMap(AnnotationStore.decode)
        let hidden = EditorCanvasView(image: picture)
        saved.map(hidden.addAnnotation)
        let inside = pixels(cgImage(hidden.renderFinalImage()).cropping(to: CGRect(x: 61, y: 319, width: 598, height: 98))!)
        check("a solid cover is one color", stride(from: 0, to: inside.count, by: 4).allSatisfy { inside[$0..<$0 + 4] == inside[0..<4] } && inside[3] == 255)
        let faint = NSImage(cgImage: Self.canvas(800, 400, alpha: true) { context in
            for x in stride(from: 0, to: 800, by: 16) { context.fill(CGRect(x: x, y: 0, width: 8, height: 400)) }
        }, size: NSSize(width: 400, height: 200))
        let see = EditorCanvasView(image: faint)
        see.addAnnotation(BlurAnnotation(bounds: CGRect(x: 0, y: 0, width: 400, height: 200)))
        let alphas = [see.renderFinalImage(), see.coveredImage()].map { image in
            let data = pixels(cgImage(image)); return (200..<600).map { Int(data[(400 * 400 / 2 + $0) * 4 + 3]) }
        }
        check("nothing shines through a see-through blur", alphas.allSatisfy { $0.max()! - $0.min()! < 40 }, "\(alphas.map { "\($0.min()!)-\($0.max()!)" })")

        // The dot in the palette.
        let first = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        check("covers start as a blur", first.testCanvas.currentCoverColor.alphaComponent == 0 && !first.testState.showsCover)
        first.testCanvas.addAnnotations([BlurAnnotation(bounds: CGRect(x: 100, y: 100, width: 80, height: 40)), RectangleAnnotation(bounds: CGRect(x: 300, y: 100, width: 80, height: 40), color: .systemRed, strokeWidth: 3)])
        first.testState.tool = .annotate(.blur)
        check("the dot is about covers with the Blur tool", first.testState.showsCover)
        first.testState.coverColor = .black
        drag(first, from: CGPoint(x: 100, y: 200), to: CGPoint(x: 180, y: 240))
        let made = first.testCanvas.annotations.last as? BlurAnnotation
        check("a color makes the next cover solid", made?.isSolid == true)
        drag(first, from: CGPoint(x: 140, y: 120), to: CGPoint(x: 141, y: 120))
        check("the dot shows the selected cover", first.testState.selectionIsCover == true && first.testState.coverColor == nil)
        drag(first, from: CGPoint(x: 300, y: 120), to: CGPoint(x: 301, y: 120))
        check("and goes back to the last choice", first.testState.selectionIsCover == false && first.testState.coverColor == .black)
        drag(first, from: CGPoint(x: 140, y: 120), to: CGPoint(x: 141, y: 120))
        first.testState.coverColor = .white
        check("a color makes the selected cover solid", (first.testCanvas.annotations.first as? BlurAnnotation)?.isSolid == true && made?.color.brightnessComponent == 0)
        first.window?.close()
        check("the last choice is kept", preferences.toolStyles["blur"]?.color == [1, 1, 1, 1], "\(preferences.toolStyles)")
        let second = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        check("also for the next picture", second.testCanvas.currentCoverColor.alphaComponent == 1)
        second.testState.coverColor = nil
        second.window?.close()
        check("a blur is kept as well", preferences.toolStyles["blur"] == ToolStyle())
    }

    /// Straight to the canvas: no real mouse, and the window is not shown.
    private static func drag(_ editor: EditorWindowController, from start: CGPoint, to end: CGPoint) {
        let canvas = editor.testCanvas
        func send(_ type: NSEvent.EventType, _ point: CGPoint, _ act: (NSEvent) -> Void) {
            NSEvent.mouseEvent(
                with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ).map(act)
        }
        send(.leftMouseDown, start, canvas.mouseDown)
        send(.leftMouseDragged, end, canvas.mouseDragged)
        send(.leftMouseUp, end, canvas.mouseUp)
    }

    private static func editorEdges(_ preferences: Preferences) async {
        let size = NSSize(width: 400, height: 300)
        let picture = page([], size)
        func result(_ mark: Annotation, on image: NSImage) -> NSImage {
            let canvas = EditorCanvasView(image: image)
            canvas.addAnnotation(mark)
            return canvas.renderFinalImage()
        }
        let edges = [CGRect(x: -20, y: 100, width: 60, height: 40), CGRect(x: 370, y: 100, width: 60, height: 40), CGRect(x: 100, y: -20, width: 60, height: 40), CGRect(x: 100, y: 280, width: 60, height: 40), CGRect(x: 5, y: 5, width: 60, height: 40)]
        check("covers and highlights never make the picture larger", edges.allSatisfy {
            result(BlurAnnotation(bounds: $0), on: picture).size == size && result(HighlightAnnotation(bounds: $0, color: .systemYellow), on: picture).size == size
        })
        check("a mark near the edge does not either", result(RectangleAnnotation(bounds: CGRect(x: 5, y: 5, width: 390, height: 290), color: .systemRed, strokeWidth: 3), on: picture).size == size)

        let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        for tool in [AnnotationTool.blur, .highlight] {
            editor.testState.tool = .annotate(tool)
            drag(editor, from: CGPoint(x: 350, y: 250), to: CGPoint(x: 460, y: 340))
            let mark = editor.testCanvas.annotations.last
            check("\(tool.rawValue) stops at the edge while drawing", mark?.bounds == CGRect(x: 350, y: 250, width: 50, height: 50), "\(mark?.bounds ?? .null)")
            drag(editor, from: CGPoint(x: 370, y: 270), to: CGPoint(x: 420, y: 200))
            check("\(tool.rawValue) stops at the edge while moving", mark?.bounds == CGRect(x: 350, y: 180, width: 50, height: 50), "\(mark?.bounds ?? .null)")
            drag(editor, from: CGPoint(x: 350, y: 180), to: CGPoint(x: -90, y: 100))
            check("\(tool.rawValue) stops at the edge while resizing", mark?.bounds == CGRect(x: 0, y: 100, width: 400, height: 130), "\(mark?.bounds ?? .null)")
            editor.testCanvas.deleteSelected()
        }
        editor.window?.close()

        // Everything a mark paints fits, and not much more. On a see-through
        // picture, so its outermost pixels can be counted.
        let empty = NSImage(cgImage: canvas(800, 600, alpha: true) { _ in }, size: size)
        let curved = ArrowAnnotation(start: CGPoint(x: 100, y: 20), end: CGPoint(x: 300, y: 20), color: .systemRed, strokeWidth: 6, headLength: 30)
        curved.midPoint = CGPoint(x: 200, y: -60)
        let marks: [(String, Annotation)] = [
            ("arrow", ArrowAnnotation(start: CGPoint(x: 200, y: 150), end: CGPoint(x: 430, y: -20), color: .systemRed, strokeWidth: 4, headLength: 30)),
            ("arrow head", ArrowAnnotation(start: CGPoint(x: 100, y: 4), end: CGPoint(x: 300, y: 4), color: .systemRed, strokeWidth: 2, headLength: 30)),
            ("curved arrow", curved),
            ("line", LineAnnotation(start: CGPoint(x: -10, y: 310), end: CGPoint(x: 200, y: 100), color: .systemRed, strokeWidth: 12)),
            ("ellipse", EllipseAnnotation(bounds: CGRect(x: 300, y: 200, width: 120, height: 120), color: .systemRed, strokeWidth: 8)),
            ("text", TextAnnotation(origin: CGPoint(x: 360, y: -8), text: "Outside", color: .systemRed, fontSize: 30)),
            ("number", NumberAnnotation(target: CGPoint(x: 200, y: -40), badgeCenter: CGPoint(x: 210, y: 20), number: 3, color: .systemRed)),
        ]
        for (name, mark) in marks {
            let image = cgImage(result(mark, on: empty)), data = pixels(image)
            func alpha(_ x: Int, _ y: Int) -> UInt8 { data[(y * image.width + x) * 4 + 3] }
            func most(_ inset: Int) -> UInt8 {
                let across = inset..<image.width - inset, down = inset..<image.height - inset
                return max(across.map { max(alpha($0, inset), alpha($0, image.height - 1 - inset)) }.max()!, down.map { max(alpha(inset, $0), alpha(image.width - 1 - inset, $0)) }.max()!)
            }
            check("\(name) over the edge makes room for itself", (image.width > 800 || image.height > 600) && most(0) < 12, "\(image.width)x\(image.height), \(most(0)) at the edge")
            check("\(name) takes no more than it needs", image.width <= 940 && image.height <= 760)
        }

        // A crop is the last word, also after reopening.
        let file = TestRun.folder.appendingPathComponent("crop-\(UUID().uuidString).captura")
        let first = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        let canvas = first.testCanvas
        let across = LineAnnotation(start: CGPoint(x: 150, y: 150), end: CGPoint(x: 390, y: 150), color: .systemRed, strokeWidth: 4)
        canvas.addAnnotations([across, LineAnnotation(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 60, y: 20), color: .systemRed, strokeWidth: 4)])
        canvas.mode = .crop
        canvas.setCropSelection(CGRect(x: 100, y: 100, width: 200, height: 100))
        canvas.applyCrop()
        check("marks that a crop cut off do not make it larger", canvas.renderFinalImage().size == NSSize(width: 200, height: 100))
        first.window?.close()
        check("not after closing either", AnnotationStore.render(picture, documentURL: file)?.size == NSSize(width: 200, height: 100))
        let second = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: file, copiesOnOpen: false)
        let reopened = second.testCanvas
        check("nor after reopening", reopened.renderFinalImage().size == NSSize(width: 200, height: 100))
        reopened.annotations[0].isSelected = true
        reopened.nudgeSelection(dx: 10, dy: 0)
        check("a mark that is moved afterwards counts again", reopened.renderFinalImage().size.width > 300, "\(reopened.renderFinalImage().size)")
        reopened.performUndo()
        reopened.performUndo()
        check("undoing the crop brings everything back", reopened.renderFinalImage().size == size, "\(reopened.renderFinalImage().size)")
        second.window?.close()
    }

    private static func copyOnClose(_ preferences: Preferences) async {
        let previous = Clipboard.pasteboard, board = NSPasteboard(name: .init("captura-test-\(UUID().uuidString)"))
        Clipboard.pasteboard = board
        defer { Clipboard.pasteboard = previous; board.releaseGlobally() }
        let picture = page([("Password hunter2", 200, 40)]), document = TestRun.folder.appendingPathComponent("close-\(UUID().uuidString).captura")
        func open() -> EditorWindowController {
            EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, documentURL: document, copiesOnOpen: false)
        }
        func isCovered() -> Bool {
            guard let image = decode(board.data(forType: .png))?.image, image.width == 1600 else { return false }
            let data = pixels(image.cropping(to: CGRect(x: 100, y: 500, width: 400, height: 80))!)
            return stride(from: 0, to: data.count, by: 4).allSatisfy { data[$0] < 3 }
        }
        Clipboard.copy(picture, of: document, options: .init())
        var count = board.changeCount
        open().window?.close()
        check("closing without changes leaves the clipboard alone", board.changeCount == count)
        let editor = open()
        editor.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 190, width: 500, height: 70), color: .black))
        check("the old picture waits until the editor closes", !isCovered())
        editor.window?.close()
        check("closing puts the finished picture on the clipboard", isCovered())

        Clipboard.copy("something else")
        count = board.changeCount
        let again = open()
        again.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 90, width: 50, height: 70)))
        again.window?.close()
        check("never over something else", board.changeCount == count && board.string(forType: .string) == "something else")
        Clipboard.copy(picture, of: document.appendingPathExtension("other"), options: .init())
        count = board.changeCount
        let other = open()
        other.testCanvas.performUndo()
        other.testCanvas.addAnnotation(BlurAnnotation(bounds: CGRect(x: 30, y: 90, width: 50, height: 70)))
        other.window?.close()
        check("never over another picture", board.changeCount == count)
    }

    // MARK: - Backgrounds

    private static func backgrounds() {
        // A window, with and without the shadow that macOS puts around it.
        func window(margin: CGFloat) -> NSImage {
            SamplePicture.draw(NSSize(width: 400 + margin * 2, height: 260 + margin * 2)) { context in
                let rect = CGRect(x: margin, y: margin, width: 400, height: 260)
                let shape = SamplePicture.draw(rect.size) { context in
                    context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: rect.size), cornerWidth: 22, cornerHeight: 22, transform: nil))
                    context.clip()
                    SamplePicture.page.draw(in: CGRect(origin: .zero, size: rect.size))
                }
                if margin > 0 { context.setShadow(offset: CGSize(width: 0, height: -24), blur: 60, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)) }
                context.draw(cgImage(shape), in: rect)
            }
        }
        func canvas(_ image: NSImage, margin: CGFloat = 0, _ name: String = "Paper") -> EditorCanvasView {
            let canvas = EditorCanvasView(image: image)
            canvas.shadowMargin = margin
            canvas.background = CaptureBackground.presets.first { $0.id == name }!
            canvas.backgroundPadding = 60
            return canvas
        }
        /// What the canvas shows, at the size of the file.
        func shown(_ view: EditorCanvasView, _ size: NSSize, at origin: CGPoint) -> CGImage {
            cgImage(SamplePicture.draw(size) { context in
                context.translateBy(x: -origin.x, y: -origin.y)
                view.draw(view.bounds)
            })
        }
        func worst(_ a: CGImage, _ b: CGImage) -> Int {
            guard a.width == b.width, a.height == b.height else { return 999 }
            return zip(pixels(a), pixels(b)).map { abs(Int($0) - Int($1)) }.max() ?? 999
        }

        let shot = window(margin: 40)
        check("a window with its shadow is see-through", EditorCanvasView.hasTransparency(shot) && EditorCanvasView.hasTransparency(window(margin: 0)))
        for (name, image, margin) in [("a plain picture", SamplePicture.page, 0), ("a window", window(margin: 0), 0), ("a window with its shadow", shot, 40)] as [(String, NSImage, CGFloat)] {
            let view = canvas(image, margin: margin, "Ocean")
            view.addAnnotations([
                BlurAnnotation(bounds: CGRect(x: 70, y: 60, width: 120, height: 60)),
                RectangleAnnotation(bounds: CGRect(x: image.size.width - margin - 60, y: 150, width: 90, height: 40), color: .systemRed, strokeWidth: 4),
            ])
            let file = view.renderFinalImage()
            let difference = worst(shown(view, file.size, at: CGPoint(x: margin - 60, y: margin - 60)), cgImage(file))
            check("the canvas shows \(name) on a background like the file", difference <= 2, "\(difference)")
        }

        let file = canvas(shot, margin: 40).renderFinalImage()
        check("a background replaces the margin of a window", file.size == NSSize(width: 520, height: 380), "\(file.size)")
        // The same window without any shadow gives the same picture, so
        // nothing of the old one is left beside the round corners.
        let clean = canvas(window(margin: 0)).renderFinalImage()
        let slivers = worst(cgImage(file), cgImage(clean))
        check("no slivers at round corners", slivers <= 14, "\(slivers)")
        let corner = pixels(cgImage(file).cropping(to: CGRect(x: 121, y: 121, width: 4, height: 4))!)
        check("no white card behind a window", corner[0] < 236 && corner[0] > 190, "\(corner[0])")
    }

    // MARK: - Private details

    private static func privateDetails(_ preferences: Preferences) async {
        func found(_ line: String) -> [String] { PrivateDetails.ranges(in: [line])[0].map { String(line[$0]) } }
        let hidden = [
            "Write to maria.santos+work@example.co.nz today": "maria.santos+work@example.co.nz",
            "Email: joao @ exemplo.com.br": "joao @ exemplo.com.br",
            "Call +64 21 123 4567": "+64 21 123 4567", "Tel +55 (11) 91234-5678": "+55 (11) 91234-5678",
            "Phone (555) 123-4567": "(555) 123-4567", "Phone 555-123-4567": "555-123-4567", "Mobile 021 123 4567": "021 123 4567",
            "06 12 34 56 78": "06 12 34 56 78", "555.123.4567": "555.123.4567",
            "Card 4242 4242 4242 4242 exp": "4242 4242 4242 4242", "4111-1111-1111-1111": "4111-1111-1111-1111", "Amex 378282246310005": "378282246310005",
            "OPENAI=sk-proj-Ab3dE5fGh1JkLmN0pQrS": "sk-proj-Ab3dE5fGh1JkLmN0pQrS", "aws AKIAIOSFODNN7EXAMPLE": "AKIAIOSFODNN7EXAMPLE",
            "ghp_16C7e42F292c6912E7710c838347Ae178B4a": "ghp_16C7e42F292c6912E7710c838347Ae178B4a",
            "id 550e8400-e29b-41d4-a716-446655440000": "550e8400-e29b-41d4-a716-446655440000",
            "Token: 9f86d081884c7d659a2feaa0c55ad015": "9f86d081884c7d659a2feaa0c55ad015",
        ]
        for (line, part) in hidden.sorted(by: { $0.key < $1.key }) where found(line) != [part] { check("finds \(part)", false, "\(found(line))") }
        check("finds emails, phones, cards and keys", hidden.allSatisfy { found($0.key) == [$0.value] })
        let stays = [
            "24/12/2026", "2026-12-24 10:15", "24.12.2026", "December 24, 2026", "Dec 24 2026 at 10.15", "12-24-2026", "2025-2026", "20261224T101530Z",
            "$1,299.00", "1.299,00 \u{20AC}", "R$ 12.345.678,90", "$1299 000", "1 299 000 kr", "\u{20AC}640 for 3 nights", "USD 1,250,000",
            "macOS 26.2.1 (25C56)", "Version 10.15.7", "Chrome 142.0.7444.176", "Build 2026.12.24", "v1.2.3-beta.4", "192.168.100.101",
            "Order 4242 4242 4242 4241", "1920 x 1080", "3024x1964", "10:00 - 12:00", "Booking code LK-4471-09", "EditorWindowController", "Screenshot 2026-12-24 at 10.15.30.png",
            "https://example.com/some-long-page-name-2026", "internationalization2026", "twitter @captura", "100% of 1500000",
        ]
        for line in stays where !found(line).isEmpty { check("leaves \(line)", false, "\(found(line))") }
        check("leaves dates, prices and versions", stays.allSatisfy { found($0).isEmpty })

        // The whole way, on a picture.
        let picture = page([
            ("Invoice 24.12.2026", 420, 20), ("maria@example.com", 360, 20), ("Phone +64 21 123 4567", 300, 20),
            ("Card 4242 4242 4242 4242", 240, 20), ("Key sk_live_51H8xYzAbC3dEfG7hJ", 180, 20), ("Total $1,299.00", 120, 20),
        ])
        let editor = EditorWindowController(image: picture, ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        let canvas = editor.testCanvas
        editor.hideDetails()
        await wait(60) { !canvas.annotations.isEmpty }
        let covers = canvas.annotations.compactMap { $0 as? BlurAnnotation }
        check("private details are covered, solid", covers.count == 4 && covers.allSatisfy(\.isSolid), "\(covers.count)")
        check("and it says so", editor.testState.toast?.message == "4 covered. Please check the rest.", editor.testState.toast?.message ?? "")
        let read = await OCRService().recognizeAllText(in: canvas.renderFinalImage())
        check("only they are gone", ["Invoice 24.12.2026", "Phone", "Card", "1,299"].allSatisfy(read.contains) && !["maria", "4567", "4242", "live"].contains(where: read.contains), read)
        editor.hideDetails()
        check("the second press takes them away", canvas.annotations.isEmpty)
        editor.window?.close()

        let plain = EditorWindowController(image: page([("Three nights in March", 200, 24)]), ocrService: OCRService(), preferences: preferences, copiesOnOpen: false)
        plain.hideDetails()
        await wait(60) { plain.testState.toast?.message.hasPrefix("Nothing") == true }
        check("nothing found asks to look", plain.testState.toast?.message == "Nothing found. Please check yourself.")
        plain.window?.close()
    }

    private static func recordingFiles() async {
        let manager = FileManager.default
        let folder = TestRun.folder.appendingPathComponent("captura-files", isDirectory: true)
        try? manager.removeItem(at: folder)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Clip.mp4"), other = folder.appendingPathComponent("Other.mp4")
        try? Data("video".utf8).write(to: video)
        try? Data("old".utf8).write(to: other)

        try? RecordingWindowController.copy(video, to: folder.appendingPathComponent("clip.MP4"))
        check("saving a recording onto itself keeps it", (try? Data(contentsOf: video)) == Data("video".utf8))
        try? RecordingWindowController.copy(video, to: other)
        check("saving a copy replaces the old file", (try? Data(contentsOf: other)) == Data("video".utf8))
        try? RecordingWindowController.copy(folder.appendingPathComponent("missing.mp4"), to: other)
        check("a failed copy keeps the old file", (try? Data(contentsOf: other)) == Data("video".utf8))

        let raw = folder.appendingPathComponent("live.mov")
        try? Data("not finished".utf8).write(to: raw)
        let lock = RecordingFiles.Lock(raw)
        check("a recording can be locked", lock != nil)
        let taken = await RecordingFiles.recoverLeftover(raw, in: folder)
        check("another Captura leaves a live recording alone", taken == nil && manager.fileExists(atPath: raw.path))
        lock?.release()

        let gone = URL(fileURLWithPath: "/Volumes/captura-not-mounted/Videos")
        let sample = folder.appendingPathComponent("raw.mov")
        try? Data("raw".utf8).write(to: sample)
        let saved = try? await RecordingFiles.finish(raw: sample, in: gone)
        check("an unplugged drive does not lose the recording", saved.map { manager.fileExists(atPath: $0.path) } ?? false, saved?.deletingLastPathComponent().lastPathComponent ?? "lost")
        if let saved { try? manager.removeItem(at: saved) }
    }

    private static func gifWriter() {
        let file = TestRun.folder.appendingPathComponent("captura-regression.gif")
        defer { try? FileManager.default.removeItem(at: file) }
        let width = 320, height = 200
        func frame(_ step: Int) -> CGImage {
            canvas(width, height) { context in
                NSGradient(colors: [.systemTeal, .systemPurple, .systemOrange])!.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: 30)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 20 + step * 30, y: 60, width: 40, height: 40))
            }
        }
        do {
            let writer = try GIFWriter(url: file, width: width, height: height)
            for step in 0..<8 {
                var data = pixels(frame(step))
                for i in stride(from: 0, to: data.count, by: 4) { data.swapAt(i, i + 2) }
                try writer.add(data, atHundredths: step * 10)
            }
            try writer.finish(atHundredths: 100)
        } catch { check("GIF writes", false, "\(error)"); return }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { check("GIF opens", false); return }
        check("GIF has every frame", CGImageSourceGetCount(source) == 8)
        let errors = (0..<8).compactMap { i in CGImageSourceCreateImageAtIndex(source, i, nil).map { meanError($0, frame(i)) } }
        check("GIF frames look right", errors.count == 8 && errors.max()! < 60, "worst \(Int(errors.max() ?? -1))")
    }

    /// Mac sound and voice arrive as two tracks and must leave as one.
    private static func soundMix() async {
        let folder = TestRun.folder.appendingPathComponent("captura-mix", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let raw = folder.appendingPathComponent("raw.mov")
            let writer = try AVAssetWriter(outputURL: raw, fileType: .mov)
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 200,
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 200,
            ])
            writer.add(video)
            let sounds = (0..<2).map { _ in
                AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
                ])
            }
            sounds.forEach(writer.add)
            for input in [video] + sounds { input.expectsMediaDataInRealTime = true }
            guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
            writer.startSession(atSourceTime: .zero)
            for step in 0..<20 {
                let time = CMTime(value: CMTimeValue(step), timescale: 10)
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                try await ready(video, writer)
                adaptor.append(buffer!, withPresentationTime: time)
                for (index, input) in sounds.enumerated() {
                    try await ready(input, writer)
                    input.append(try tone(index == 0 ? 440 : 1_000, at: time))
                }
            }
            video.markAsFinished()
            sounds.forEach { $0.markAsFinished() }
            await writer.finishWriting()
            let result = try await RecordingFiles.finish(raw: raw, in: folder)
            let asset = AVURLAsset(url: result)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let length = try await asset.load(.duration).seconds
            check("voice and Mac sound become one track", tracks.count == 1 && result.pathExtension == "mp4", "\(tracks.count) tracks, \(result.lastPathComponent)")
            check("mixing keeps the length", abs(length - 2) < 0.2, String(format: "%.2f s", length))
            check("the raw file is cleaned up", !FileManager.default.fileExists(atPath: raw.path))
        } catch { check("sound mix", false, "\(error)") }
    }

    private static func ready(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) async throws {
        for _ in 0..<400 {
            guard writer.status == .writing else { throw RecordingError.writer(writer.error) }
            if input.isReadyForMoreMediaData { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw RecordingError.writer(nil)
    }

    /// A tenth of a second of a sine wave.
    private static func tone(_ pitch: Double, at time: CMTime) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for i in 0..<4_800 { buffer.floatChannelData![0][i] = Float(sin(Double(i) / 48_000 * pitch * 2 * .pi) * 0.3) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: 4_800, presentationTimeStamp: time,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        CMSampleBufferSetDataBufferFromAudioBufferList(
            sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList
        )
        return sample!
    }

    // MARK: - Recording

    /// `part` runs one scenario, so they can run side by side.
    static func runRecording(_ part: String) async -> Bool {
        failures = 0
        guard let screen = NSScreen.main else { return false }
        let folder = TestRun.folder.appendingPathComponent("captura-recording-\(part)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        // Something that moves, so there are frames to record. In its own
        // process this window would be excluded, so the area is the display.
        let region = SelectedRegion(localRect: NSRect(x: 100, y: 100, width: 601, height: 401), on: screen)
        do {
            switch part {
            case "pause":
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                try await recorder.start(.region(region))
                try await Task.sleep(for: .seconds(2))
                recorder.pause()
                try await Task.sleep(for: .seconds(3))
                recorder.resume()
                try await Task.sleep(for: .seconds(2))
                let length = try await recorder.stop()
                check("pauses are left out", abs(length - 4) < 0.6, String(format: "%.2f s", length))
                let file = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder)
                try await inspect(file, length: length, sounds: 0)
            case "window":
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                let id = list.first { info in
                    info[kCGWindowLayer as String] as? Int == 0
                        && ((info[kCGWindowBounds as String] as? [String: CGFloat])?["Width"] ?? 0) > 300
                }?[kCGWindowNumber as String] as? CGWindowID
                guard let id else { check("a window to record", false); break }
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                try await recorder.start(.window(id))
                try await Task.sleep(for: .seconds(3))
                let length = try await recorder.stop()
                try await inspect(try await RecordingFiles.finish(raw: recorder.rawURL, in: folder), length: length, sounds: 0)
                let missing = ScreenRecorder(rawURL: try raw("missing"), settings: RecordingSettings())
                let refused = (try? await missing.start(.window(.max))) == nil
                check("a window that is gone is refused", refused)
            case "sound":
                var settings = RecordingSettings()
                settings.systemAudio = true
                settings.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: settings)
                try await recorder.start(.screen(screen.displayID))
                try await Task.sleep(for: .seconds(4))
                let length = try await recorder.stop()
                let file = try await RecordingFiles.finish(raw: recorder.rawURL, in: folder)
                try await inspect(file, length: length, sounds: 1)
                check("no sound is dropped", recorder.droppedSounds == 0, "\(recorder.droppedSounds) buffers")
                let gif = folder.appendingPathComponent("test.gif")
                try await GIFExporter.export(AVURLAsset(url: file), to: gif) { _ in }
                check("GIF export", (CGImageSourceCreateWithURL(gif as CFURL, nil).map(CGImageSourceGetCount) ?? 0) > 0,
                      "\(RecordingWindowController.fileSize(gif)) from \(RecordingWindowController.fileSize(file))")
            case "crash":
                // Never stopped: what is on disk now is what a crash leaves.
                // An area where nothing moves is the hard case: a few points
                // of the screen's corner.
                let recorder = ScreenRecorder(rawURL: try raw(part), settings: RecordingSettings())
                let still = SelectedRegion(localRect: NSRect(x: 0, y: 0, width: 40, height: 40), on: screen)
                try await recorder.start(.region(still))
                try await Task.sleep(for: .seconds(13))
                let copy = recorder.rawURL.deletingLastPathComponent().appendingPathComponent("test-crash-copy.mov")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: recorder.rawURL, to: copy)
                await recorder.cancel()
                let saved = await RecordingFiles.recover(copy, in: folder)
                check("a crashed recording can be recovered", saved != nil)
                if let saved {
                    let length = try await AVURLAsset(url: saved).load(.duration).seconds
                    check("most of it is there", length > 6, String(format: "%.1f of 13 s", length))
                }
                check("cancel deletes the file", !FileManager.default.fileExists(atPath: recorder.rawURL.path))
            default:
                return false
            }
        } catch {
            check("recording \(part)", false, "\(error)")
        }
        if !CommandLine.arguments.contains("--keep") { try? FileManager.default.removeItem(at: folder) }
        print("recording \(part): \(failures) failed")
        return failures == 0
    }

    /// The whole recording feature as a person would use it, driven from the
    /// inside: bar, countdown, pause, stop, player window, Trash. Pictures of
    /// each step go to `folder`.
    static func runFlow(_ state: AppState, folder: URL) async -> Bool {
        failures = 0
        guard let screen = NSScreen.main else { return false }
        let region = SelectedRegion(localRect: NSRect(x: 200, y: 300, width: 700, height: 420), on: screen)
        var saved: URL?
        func picture(_ name: String) async {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { return }
            // Only Captura's own windows: nobody else's screen content.
            let mine = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
            let config = CaptureService.screenshotConfiguration()
            config.width = display.width * 2
            config.height = display.height * 2
            config.backgroundColor = backdrop
            guard let image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, including: mine), configuration: config
            ) else { return }
            try? ImageEncoder.losslessPNG(for: image, pointSize: CGSize(width: display.width, height: display.height))?
                .write(to: folder.appendingPathComponent("\(name).png"))
        }
        func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        RecordingController.begin(target: .region(region), preferences: state.preferences) { saved = $0 }
        await wait(0.8); await picture("1-bar")
        check("captures wait while the bar is up", RecordingController.isPreparing)
        RecordingController.testRecord()
        await wait(1.2); await picture("2-countdown")
        await wait(3.5); await picture("3-recording")
        check("recording started", RecordingController.isRecording)
        RecordingController.testPause()
        await wait(1); await picture("4-paused")
        RecordingController.testPause()
        await wait(1)
        RecordingController.shortcutPressed()
        for _ in 0..<40 where saved == nil { await wait(0.1) }
        check("the recording was saved", saved.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        check("nothing is left running", RecordingController.active == nil)
        guard let saved else { return false }
        await state.historyService.addRecording(saved)
        check("it shows in Recents", state.historyService.items.first?.isRecording == true)
        state.openRecording(saved)
        await wait(1.5); await picture("5-player")
        if let item = state.historyService.items.first(where: { $0.url == saved }) { state.historyService.delete(item) }
        await wait(0.7)
        check("deleting moves it to the Trash", !FileManager.default.fileExists(atPath: saved.path))
        state.showPreferences()
        await wait(0.8); await picture("6-settings")
        RecordingController.begin(target: .screen(screen.displayID), preferences: preferencesWithoutCountdown(state.preferences)) { _ in }
        RecordingController.testRecord()
        await wait(1.5)
        RecordingController.testDiscard()
        for _ in 0..<40 where RecordingController.active != nil { await wait(0.1) }
        state.preferences.recordCountdown = true
        let left = (try? FileManager.default.contentsOfDirectory(atPath: RecordingFiles.workingDirectory.path)) ?? []
        check("a deleted recording goes to the Trash", !left.contains { $0.contains("(deleted)") } && RecordingController.active == nil)
        for window in NSApp.windows where window.styleMask.contains(.titled) { window.close() }
        await wait(0.5)

        // The menu panel, in a plain window, and the editor.
        let menu = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 272, height: 480), styleMask: .borderless, backing: .buffered, defer: false)
        menu.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: MenuBarView().environmentObject(state).background(.regularMaterial))
        menu.contentView = hosting
        menu.setContentSize(hosting.fittingSize)
        menu.orderFrontRegardless()
        await wait(0.6); await picture("7-menu")
        menu.orderOut(nil)

        let editor = EditorWindowController(
            image: NSImage(cgImage: interface(), size: NSSize(width: 800, height: 500)),
            ocrService: OCRService(), preferences: state.preferences, copiesOnOpen: false
        )
        editor.showWindow(nil)
        editor.testCanvas.addAnnotations([
            ArrowAnnotation(start: CGPoint(x: 600, y: 120), end: CGPoint(x: 420, y: 260), color: .systemRed, strokeWidth: 4),
            BlurAnnotation(bounds: CGRect(x: 60, y: 320, width: 260, height: 90)),
            NumberAnnotation(target: CGPoint(x: 300, y: 200), badgeCenter: CGPoint(x: 340, y: 240), number: 1, color: .systemRed),
        ])
        await wait(1); await picture("8-editor")
        editor.window?.close()
        state.startRecording()
        await wait(0.7); await picture("9-choose")
        CaptureModePicker.hide()
        state.captureService.dismissSelectionUI()
        print("flow: \(failures) failed")
        return failures == 0
    }

    private static func preferencesWithoutCountdown(_ preferences: Preferences) -> Preferences {
        preferences.recordCountdown = false
        return preferences
    }

    /// ScreenCaptureKit does not retain the color it is given.
    private static let backdrop = CGColor(gray: 0.55, alpha: 1)

    private static func raw(_ part: String) throws -> URL {
        let url = try RecordingFiles.newRawURL().deletingLastPathComponent().appendingPathComponent("test-\(part).mov")
        try? FileManager.default.removeItem(at: url)
        return url
    }

    private static func inspect(_ file: URL, length: TimeInterval, sounds: Int) async throws {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        check("the file has the full length", abs(duration - length) < 0.25, String(format: "%.2f of %.2f s", duration, length))
        check("it is an MP4", file.pathExtension == "mp4")
        let video = try await asset.loadTracks(withMediaType: .video)
        let size = try await video.first?.load(.naturalSize) ?? .zero
        check("size is even", Int(size.width) % 2 == 0 && Int(size.height) % 2 == 0 && size.width > 0, "\(Int(size.width))x\(Int(size.height)), \(RecordingWindowController.fileSize(file))")
        check("one sound track at most", try await asset.loadTracks(withMediaType: .audio).count == sounds)
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: CMTime(seconds: duration * 0.8, preferredTimescale: 600)).image
        check("frames can be read near the end", frame.width > 0)
    }
}
#endif
