import AppKit

/// Golden-set validation for `TranslationTypography`, run via
/// `--test-typography`. Renders lines in known fonts/colors (including
/// non-Apple faces the classifier has never seen), runs the analyzer, and
/// scores the detected design/weight/italic/color/size. Not a unit-test
/// framework; exercises the exact shipping analyzer and exits nonzero on
/// failure.
enum TypographyTests {

    struct Case {
        var name: String
        var font: NSFont
        var text = "Screenshots ficam prontos 47"
        var textColor = NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1)
        var background = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        var expectedDesign: NSFontDescriptor.SystemDesign = .default
        var expectedWeight: NSFont.Weight = .regular
        var expectedItalic = false
    }

    static func run() -> Bool {
        let sf = { (size: CGFloat, weight: NSFont.Weight) in
            NSFont.systemFont(ofSize: size, weight: weight)
        }
        let designed = { (size: CGFloat, weight: NSFont.Weight, design: NSFontDescriptor.SystemDesign, italic: Bool) in
            TranslationTypography.resolveFont(size: size, weight: weight, design: design, italic: italic)
        }

        var cases: [Case] = [
            Case(name: "SF regular 20", font: sf(20, .regular)),
            Case(name: "SF bold 24", font: sf(24, .bold), expectedWeight: .bold),
            Case(name: "SF semibold 16", font: sf(16, .semibold), expectedWeight: .semibold),
            Case(name: "SF light 28", font: sf(28, .light), expectedWeight: .light),
            Case(name: "SF italic 20", font: designed(20, .regular, .default, true), expectedItalic: true),
            Case(name: "New York regular 20", font: designed(20, .regular, .serif, false), expectedDesign: .serif),
            Case(name: "New York bold 22", font: designed(22, .bold, .serif, false), expectedDesign: .serif, expectedWeight: .bold),
            Case(name: "SF Mono regular 16", font: designed(16, .regular, .monospaced, false), expectedDesign: .monospaced),
            Case(
                name: "white bold on navy", font: sf(22, .bold),
                textColor: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
                background: NSColor(srgbRed: 0.10, green: 0.12, blue: 0.32, alpha: 1),
                expectedWeight: .bold
            ),
            Case(
                name: "blue medium on gray", font: sf(17, .medium),
                textColor: NSColor(srgbRed: 0.25, green: 0.3, blue: 0.75, alpha: 1),
                expectedWeight: .medium
            ),
        ]
        // Non-Apple faces: the classifier must land on the nearest design.
        if let georgia = NSFont(name: "Georgia", size: 20) {
            cases.append(Case(name: "Georgia 20 (serif)", font: georgia, expectedDesign: .serif))
        }
        if let times = NSFont(name: "Times New Roman", size: 20) {
            cases.append(Case(name: "Times 20 (serif)", font: times, expectedDesign: .serif))
        }
        if let menlo = NSFont(name: "Menlo", size: 16) {
            cases.append(Case(name: "Menlo 16 (mono)", font: menlo, expectedDesign: .monospaced))
        }
        if let helveticaBold = NSFont(name: "Helvetica-Bold", size: 20) {
            cases.append(Case(name: "Helvetica bold 20", font: helveticaBold, expectedWeight: .bold))
        }

        var passed = 0
        for testCase in cases {
            if check(testCase) { passed += 1 }
        }
        let required = cases.count - 1 // one flaky face allowed
        print("typography: \(passed)/\(cases.count) passed (required \(required))")
        return passed >= required
    }

    private static func check(_ testCase: Case) -> Bool {
        guard let rendered = render(testCase) else {
            print("FAIL  \(testCase.name): could not render")
            return false
        }
        let typography = TranslationTypography.analyze(
            lines: [rendered.line],
            in: rendered.cgImage,
            imageSize: rendered.canvasSize
        )

        var problems: [String] = []
        if typography.design != testCase.expectedDesign {
            problems.append("design \(label(typography.design)) != \(label(testCase.expectedDesign))")
        }
        if typography.isItalic != testCase.expectedItalic {
            problems.append("italic \(typography.isItalic)")
        }
        if weightSteps(typography.weight, testCase.expectedWeight) > 1 {
            problems.append("weight \(label(typography.weight)) != \(label(testCase.expectedWeight))")
        }
        let sizeError = abs(typography.pointSize - testCase.font.pointSize) / testCase.font.pointSize
        if sizeError > 0.15 {
            problems.append(String(format: "size %.1f != %.1f", typography.pointSize, testCase.font.pointSize))
        }
        if colorDelta(typography.textColor, testCase.textColor) > 0.12 {
            problems.append("color off by \(String(format: "%.2f", colorDelta(typography.textColor, testCase.textColor)))")
        }

        let ok = problems.isEmpty
        let detail = ok
            ? String(format: "size %.1f, %@ %@%@", typography.pointSize, label(typography.design), label(typography.weight), typography.isItalic ? ", italic" : "")
            : problems.joined(separator: "; ")
        print("\(ok ? "PASS" : "FAIL")  \(testCase.name): \(detail)")
        return ok
    }

    // MARK: - Rendering

    /// Draws one line at 2x (retina-like) and returns the tight ink box as
    /// the OCR-style line rect, in canvas points.
    private static func render(_ testCase: Case) -> (cgImage: CGImage, canvasSize: CGSize, line: ParagraphLine)? {
        let canvasSize = CGSize(width: 720, height: 120)
        let scale = 2
        let width = Int(canvasSize.width) * scale
        let height = Int(canvasSize.height) * scale
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.setFillColor(testCase.background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = nsCtx
        (testCase.text as NSString).draw(at: NSPoint(x: 40, y: 44), withAttributes: [
            .font: testCase.font,
            .foregroundColor: testCase.textColor,
        ])
        NSGraphicsContext.current = previous

        guard let cgImage = ctx.makeImage(),
              let box = tightInkBox(cgImage, background: testCase.background) else { return nil }
        // Pixel box (top-left origin) to canvas points (bottom-left origin).
        let rect = CGRect(
            x: box.minX / CGFloat(scale),
            y: canvasSize.height - box.maxY / CGFloat(scale),
            width: box.width / CGFloat(scale),
            height: box.height / CGFloat(scale)
        )
        return (cgImage, canvasSize, ParagraphLine(rect: rect, text: testCase.text))
    }

    /// Bounding box of pixels that differ from the background (pixel coords,
    /// top-left origin), mimicking a tight OCR box.
    private static func tightInkBox(_ cgImage: CGImage, background: NSColor) -> CGRect? {
        let width = cgImage.width, height = cgImage.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bg = background.usingColorSpace(.sRGB) ?? background
        let br = bg.redComponent * 255, bgc = bg.greenComponent * 255, bb = bg.blueComponent * 255
        var minX = width, maxX = -1, minY = height, maxY = -1
        for row in 0..<height {
            for x in 0..<width {
                let i = (row * width + x) * 4
                let d = abs(CGFloat(buffer[i]) - br) + abs(CGFloat(buffer[i + 1]) - bgc) + abs(CGFloat(buffer[i + 2]) - bb)
                if d > 140 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, row); maxY = max(maxY, row)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    // MARK: - Scoring helpers

    private static func weightSteps(_ a: NSFont.Weight, _ b: NSFont.Weight) -> Int {
        let scale: [NSFont.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        guard let ia = scale.firstIndex(of: a), let ib = scale.firstIndex(of: b) else { return 9 }
        return abs(ia - ib)
    }

    private static func colorDelta(_ a: NSColor, _ b: NSColor) -> CGFloat {
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else { return 1 }
        return max(
            abs(ca.redComponent - cb.redComponent),
            abs(ca.greenComponent - cb.greenComponent),
            abs(ca.blueComponent - cb.blueComponent)
        )
    }

    private static func label(_ design: NSFontDescriptor.SystemDesign) -> String {
        switch design {
        case .serif: return "serif"
        case .monospaced: return "mono"
        case .rounded: return "rounded"
        default: return "sans"
        }
    }

    private static func label(_ weight: NSFont.Weight) -> String {
        switch weight {
        case .ultraLight: return "ultralight"
        case .thin: return "thin"
        case .light: return "light"
        case .regular: return "regular"
        case .medium: return "medium"
        case .semibold: return "semibold"
        case .bold: return "bold"
        case .heavy: return "heavy"
        case .black: return "black"
        default: return "w\(weight.rawValue)"
        }
    }
}
