import AppKit
import CoreText

/// One OCR line inside a paragraph (canvas coordinates, bottom-left origin).
struct ParagraphLine {
    var rect: CGRect
    var text: String
}

/// One line's erase payload. Preferred path: `patch`, a reconstructed
/// background image covering `patchRect` that is transparent everywhere
/// except over the (dilated, feathered) glyph ink, so every pixel the
/// original text didn't touch stays byte-identical (gradients, textures and
/// JPEG grain survive). Fallback when reconstruction wasn't possible: fill
/// the strip with the sampled top-to-bottom gradient.
struct EraseStrip {
    var rect: CGRect
    var top: NSColor
    var bottom: NSColor
    /// Canvas rect the reconstruction covers (the line box plus the same
    /// padding the gradient fallback paints).
    var patchRect: CGRect
    var patch: CGImage?
}

/// A paragraph's measured visual voice: face (design/weight/italic), metrics,
/// ink color and the original line grid, plus the per-line boxes (with the
/// background sampled behind each) that the patch must erase. Everything a
/// TranslationPatchAnnotation needs to repaint the translation looking like
/// the original text.
struct ParagraphTypography {
    var pointSize: CGFloat
    var weight: NSFont.Weight
    var design: NSFontDescriptor.SystemDesign
    var isItalic: Bool
    var textColor: NSColor
    var alignment: NSTextAlignment
    /// Baseline-to-baseline distance of the original lines (canvas points).
    var linePitch: CGFloat
    /// Measured baseline of the top line (canvas y), when it could be read
    /// from the pixels. Nil falls back to box-centering.
    var firstBaselineY: CGFloat?
    /// Original line boxes, top line first (see EraseStrip).
    var eraseStrips: [EraseStrip]

    /// The matched font at a given size.
    func font(ofSize size: CGFloat) -> NSFont {
        TranslationTypography.resolveFont(size: size, weight: weight, design: design, italic: isItalic)
    }
}

/// Estimates the font (system design + weight + italic), size, ink color,
/// alignment and line grid of OCR'd text straight from the pixels.
///
/// The pipeline: binarize each line into an ink mask; take colors from
/// stroke/gap medians; get a weight prior from the measured stroke width;
/// detect slant by shear search; then settle design/weight by ANALYSIS BY
/// SYNTHESIS: render the same OCR'd string in each candidate font at its own
/// width-fitted size and keep the one whose shape (chamfer distance on the
/// ink masks, after profile alignment) matches the observed pixels best.
enum TranslationTypography {

    /// Candidate system designs. Rounded is omitted: it loses to SF on
    /// nearly all screenshots and doubles the search space.
    private static let candidateDesigns: [NSFontDescriptor.SystemDesign] = [.default, .serif, .monospaced]

    private static let allWeights: [NSFont.Weight] = [
        .light, .regular, .medium, .semibold, .bold, .heavy,
    ]

    // MARK: - Entry point

    static func analyze(
        lines rawLines: [ParagraphLine],
        in cgImage: CGImage,
        imageSize: CGSize,
        alignmentHint: NSTextAlignment? = nil
    ) -> ParagraphTypography {
        let lines = rawLines.sorted { $0.rect.midY > $1.rect.midY } // top first
        let samples = lines.map { sampleLine($0, in: cgImage, imageSize: imageSize) }

        // Probe lines: the longest usable ones carry the most shape signal.
        let probes = zip(lines.indices, lines)
            .filter { samples[$0.0]?.mask != nil && $0.1.text.count >= 4 }
            .sorted { $0.1.text.count > $1.1.text.count }
            .prefix(2)
            .map(\.0)

        // Slant, measured on the best probe (shear that maximizes the
        // vertical-projection variance).
        var italic = false
        if let probe = probes.first, let sample = samples[probe] {
            let angle = slantAngle(of: sample)
            italic = abs(angle) > 7 * .pi / 180
        }

        // Weight prior from stroke width: prunes the candidate set to the
        // measured weight and its neighbors.
        var weightCandidates: [NSFont.Weight] = [.regular, .medium, .semibold, .bold]
        if let probe = probes.first, let sample = samples[probe] {
            let size = fittedSize(lines: lines, font: resolveFont(size: 64, weight: .regular, design: .default, italic: italic))
            let sizePx = size * sample.scale
            if sizePx > 4, let stroke = strokeWidth(of: sample.mask!, width: sample.maskWidth, height: sample.maskHeight) {
                let ratio = stroke / sizePx
                let nearest = nearestWeight(toStrokeRatio: ratio)
                let index = allWeights.firstIndex(of: nearest) ?? 1
                weightCandidates = [Int(index) - 1, Int(index), Int(index) + 1]
                    .filter { allWeights.indices.contains($0) }
                    .map { allWeights[$0] }
            }
        }

        // Serif evidence from stroke contrast, folded into the shape score:
        // cross-family matches (Georgia vs New York) are coin flips on shape
        // alone.
        // Measured on a 2x-upsampled mask: at UI sizes the hairline/stem
        // difference lives in anti-aliased sub-pixels that a native-res
        // binary mask rounds away (Times at 20pt reads 1.33 binary vs ~1.75
        // real, squarely in "not serif" territory).
        var serifEvidence: CGFloat = 0.5
        if let probe = probes.first, let sample = samples[probe], let fine = fineMask(of: sample) {
            let contrast = strokeContrast(of: fine.mask, width: fine.width, height: fine.height)
            let foot = footSerifRatio(mask: fine.mask, width: fine.width, height: fine.height)
            // Two independent cues, either one may saturate at UI sizes:
            // hairline/stem contrast, and the baseline ink spike from foot
            // serifs. Take the stronger.
            // Calibrated on the golden set: sans foot ratios top out at 1.10
            // (monos at 1.27, harmless), serif faces measure 1.40+.
            let contrastEvidence = contrast.map { min(1, max(0, ($0 - 1.2) / 0.6)) }
            let footEvidence = foot.map { min(1, max(0, ($0 - 1.2) / 0.25)) }
            serifEvidence = max(contrastEvidence ?? 0, footEvidence ?? 0)
            if contrastEvidence == nil, footEvidence == nil { serifEvidence = 0.5 }
            if ProcessInfo.processInfo.environment["CAPTURA_TYPO_DEBUG"] != nil {
                print(String(format: "    stroke contrast %.2f, foot ratio %.2f -> serif evidence %.2f",
                             contrast ?? -1, foot ?? -1, serifEvidence))
            }
        }

        // Analysis by synthesis over design x weight.
        var best: (design: NSFontDescriptor.SystemDesign, weight: NSFont.Weight, size: CGFloat, score: CGFloat)
            = (.default, .regular, fittedSize(lines: lines, font: NSFont.systemFont(ofSize: 64)), .infinity)
        if !probes.isEmpty {
            for design in candidateDesigns {
                for weight in weightCandidates {
                    let font = resolveFont(size: 64, weight: weight, design: design, italic: italic)
                    let size = fittedSize(lines: lines, font: font)
                    var score: CGFloat = 0
                    var scored = 0
                    for probe in probes {
                        guard let sample = samples[probe] else { continue }
                        if let s = chamferScore(
                            line: lines[probe], sample: sample,
                            font: resolveFont(size: size, weight: weight, design: design, italic: italic)
                        ) {
                            score += s
                            scored += 1
                        }
                    }
                    guard scored > 0 else { continue }
                    score /= CGFloat(scored)
                    score += 0.025 * (design == .serif ? 1 - serifEvidence : serifEvidence)
                    if ProcessInfo.processInfo.environment["CAPTURA_TYPO_DEBUG"] != nil {
                        print(String(format: "    candidate %@ w%.2f size %.1f -> %.4f", designLabel(design), weight.rawValue, size, score))
                    }
                    if score < best.score {
                        best = (design, weight, size, score)
                    }
                }
            }
        }

        // Ink color: median over stroke pixels pooled across probe lines.
        let textColor = inkColor(samples: probes.compactMap { samples[$0] })
            ?? contrastingColor(for: samples.compactMap { $0?.background }.first ?? .white)

        let pitch: CGFloat
        if lines.count >= 2 {
            let span = lines[0].rect.midY - lines[lines.count - 1].rect.midY
            pitch = span > 1 ? span / CGFloat(lines.count - 1) : best.size * 1.3
        } else {
            pitch = best.size * 1.3
        }

        // Baseline of the top line, read from its ink-mask row profile.
        var firstBaselineY: CGFloat?
        if let top = samples.first ?? nil, let mask = top.mask,
           let row = baselineRow(mask: mask, width: top.maskWidth, height: top.maskHeight) {
            let rect = lines[0].rect
            firstBaselineY = rect.maxY - (CGFloat(row) + 0.5) * rect.height / CGFloat(top.maskHeight)
        }

        let fallbackStrip = NSColor.white
        return ParagraphTypography(
            pointSize: best.size,
            weight: best.weight,
            design: best.design,
            isItalic: italic,
            textColor: textColor,
            alignment: alignmentHint ?? detectAlignment(of: lines),
            linePitch: pitch,
            firstBaselineY: firstBaselineY,
            eraseStrips: zip(lines, samples).map { line, sample in
                let reconstruction = reconstructBackground(line: line, in: cgImage, imageSize: imageSize)
                return EraseStrip(
                    rect: line.rect,
                    top: sample?.backgroundTop ?? fallbackStrip,
                    bottom: sample?.backgroundBottom ?? fallbackStrip,
                    patchRect: reconstruction?.rect ?? line.rect,
                    patch: reconstruction?.image
                )
            }
        )
    }

    // MARK: - Font resolution

    /// System font for a design/weight/italic combination. `withDesign`
    /// silently drops the weight, so the weight trait is re-applied after
    /// the design switch.
    static func resolveFont(size: CGFloat, weight: NSFont.Weight, design: NSFontDescriptor.SystemDesign, italic: Bool) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        var descriptor = base.fontDescriptor
        if design != .default, let designed = descriptor.withDesign(design) {
            descriptor = designed.addingAttributes([
                .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue]
            ])
        }
        if italic {
            descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.italic))
        }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    // MARK: - Size fitting

    private static func widthPerPoint(_ text: String, font: NSFont) -> CGFloat {
        let sized = NSFont(descriptor: font.fontDescriptor, size: 64) ?? font
        return (text as NSString).size(withAttributes: [.font: sized]).width / 64
    }

    /// The size at which the original words, set in `font`, span the same
    /// width their OCR boxes do (median across lines). Far more stable than
    /// height guessing: an OCR box hugs whatever ascenders/descenders happen
    /// to be present.
    private static func fittedSize(lines: [ParagraphLine], font: NSFont) -> CGFloat {
        var sizes: [CGFloat] = []
        for line in lines where line.text.count >= 3 {
            let perPoint = widthPerPoint(line.text, font: font)
            if perPoint > 0 { sizes.append(line.rect.width / perPoint) }
        }
        let heights = lines.map(\.rect.height).sorted()
        let medianHeight = heights[heights.count / 2]
        guard !sizes.isEmpty else { return medianHeight * 0.85 }
        sizes.sort()
        let size = sizes[sizes.count / 2]
        let maxHeight = heights.last ?? size
        return min(max(size, maxHeight * 0.7), maxHeight * 1.5)
    }

    // MARK: - Line sampling (RGBA buffer + ink mask)

    struct LineSample {
        var background: NSColor
        var backgroundTop: NSColor
        var backgroundBottom: NSColor
        /// RGBA pixels of the line box (sRGB, top row first).
        var buffer: [UInt8]
        var maskWidth: Int
        var maskHeight: Int
        /// Pixels per canvas point inside the buffer.
        var scale: CGFloat
        /// 1 = ink, 0 = background. Nil when the line is too low-contrast.
        var mask: [UInt8]?
    }

    static func sampleLine(_ line: ParagraphLine, in cgImage: CGImage, imageSize: CGSize) -> LineSample? {
        let canvasRect = line.rect
        let sx = CGFloat(cgImage.width) / imageSize.width
        let sy = CGFloat(cgImage.height) / imageSize.height
        let pixelRect = CGRect(
            x: canvasRect.minX * sx,
            y: (imageSize.height - canvasRect.maxY) * sy,
            width: canvasRect.width * sx,
            height: canvasRect.height * sy
        ).integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard pixelRect.width > 1, pixelRect.height > 1,
              let crop = cgImage.cropping(to: pixelRect) else { return nil }

        // Near-native resolution (capped) in sRGB: the strips must repaint
        // exact pixel values, and the mask needs real edges (serifs die in
        // downsampled thumbnails).
        let scaleFactor = min(1, 1152 / pixelRect.width, 192 / pixelRect.height)
        let width = max(8, Int(pixelRect.width * scaleFactor))
        let height = max(4, Int(pixelRect.height * scaleFactor))
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = scaleFactor < 1 ? .high : .none
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let bg = dominantColor(in: buffer, width: width, rows: 0..<height) else { return nil }
        let background = NSColor(srgbRed: bg.0, green: bg.1, blue: bg.2, alpha: 1)
        let third = max(1, height / 3)
        let topBand = dominantColor(in: buffer, width: width, rows: 0..<third)
        let bottomBand = dominantColor(in: buffer, width: width, rows: (height - third)..<height)

        // Ink mask: pixels beyond half the peak contrast from the background.
        var maxDistance: CGFloat = 0
        for i in stride(from: 0, to: buffer.count, by: 4) {
            maxDistance = max(maxDistance, colorDistance(buffer, i, bg))
        }
        var mask: [UInt8]?
        if maxDistance > 0.4 {
            var bits = [UInt8](repeating: 0, count: width * height)
            // Slightly inclusive threshold so thin serifs and hairlines,
            // which live mostly in anti-aliased pixels, stay in the mask.
            let threshold = maxDistance * 0.45
            for p in 0..<(width * height) {
                if colorDistance(buffer, p * 4, bg) > threshold { bits[p] = 1 }
            }
            mask = bits
        }

        let scale = CGFloat(width) / canvasRect.width
        return LineSample(
            background: background,
            backgroundTop: topBand.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) } ?? background,
            backgroundBottom: bottomBand.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) } ?? background,
            buffer: buffer,
            maskWidth: width,
            maskHeight: height,
            scale: scale,
            mask: mask
        )
    }

    private static func colorDistance(_ buffer: [UInt8], _ index: Int, _ bg: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
        abs(CGFloat(buffer[index]) / 255 - bg.0)
            + abs(CGFloat(buffer[index + 1]) / 255 - bg.1)
            + abs(CGFloat(buffer[index + 2]) / 255 - bg.2)
    }

    /// Dominant color of the given rows: the most common coarse bucket,
    /// refined to the per-channel MEDIAN of its pixels. Averages are skewed
    /// by resampling overshoot around glyph edges; medians are not.
    private static func dominantColor(in buffer: [UInt8], width: Int, rows: Range<Int>) -> (CGFloat, CGFloat, CGFloat)? {
        var counts: [UInt16: Int] = [:]
        let start = rows.lowerBound * width * 4
        let end = rows.upperBound * width * 4
        guard start < end, end <= buffer.count else { return nil }
        func key(_ i: Int) -> UInt16 {
            UInt16((Int(buffer[i]) >> 4) << 8 | (Int(buffer[i + 1]) >> 4) << 4 | (Int(buffer[i + 2]) >> 4))
        }
        for i in stride(from: start, to: end, by: 4) {
            counts[key(i), default: 0] += 1
        }
        guard let dominant = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        var rs: [UInt8] = [], gs: [UInt8] = [], bs: [UInt8] = []
        for i in stride(from: start, to: end, by: 4) where key(i) == dominant {
            rs.append(buffer[i]); gs.append(buffer[i + 1]); bs.append(buffer[i + 2])
        }
        guard !rs.isEmpty else { return nil }
        rs.sort(); gs.sort(); bs.sort()
        let mid = rs.count / 2
        return (CGFloat(rs[mid]) / 255, CGFloat(gs[mid]) / 255, CGFloat(bs[mid]) / 255)
    }

    /// Ink color: per-channel median over stroke pixels pooled across lines.
    /// Medians on the mask beat histogram extremes: anti-aliased edge pixels
    /// are a minority of the mask and cannot wash the color out.
    private static func inkColor(samples: [LineSample]) -> NSColor? {
        var rs: [UInt8] = [], gs: [UInt8] = [], bs: [UInt8] = []
        for sample in samples {
            guard let mask = sample.mask else { continue }
            for p in 0..<mask.count where mask[p] == 1 {
                rs.append(sample.buffer[p * 4])
                gs.append(sample.buffer[p * 4 + 1])
                bs.append(sample.buffer[p * 4 + 2])
            }
        }
        guard rs.count >= 16 else { return nil }
        rs.sort(); gs.sort(); bs.sort()
        let mid = rs.count / 2
        return NSColor(
            srgbRed: CGFloat(rs[mid]) / 255,
            green: CGFloat(gs[mid]) / 255,
            blue: CGFloat(bs[mid]) / 255,
            alpha: 1
        )
    }

    // MARK: - Stroke width (weight prior)

    /// Median over ink pixels of min(horizontal run, vertical run) through
    /// each pixel: a cheap, robust stroke-width transform for axis-aligned
    /// text.
    static func strokeWidth(of mask: [UInt8], width: Int, height: Int) -> CGFloat? {
        var horizontal = [Int](repeating: 0, count: width * height)
        for row in 0..<height {
            var x = 0
            while x < width {
                let start = x
                while x < width, mask[row * width + x] == 1 { x += 1 }
                if x > start {
                    for fill in start..<x { horizontal[row * width + fill] = x - start }
                }
                x += 1
            }
        }
        var widths: [Int] = []
        for column in 0..<width {
            var y = 0
            while y < height {
                let start = y
                while y < height, mask[y * width + column] == 1 { y += 1 }
                if y > start {
                    for fill in start..<y {
                        widths.append(min(horizontal[fill * width + column], y - start))
                    }
                }
                y += 1
            }
        }
        guard widths.count >= 32 else { return nil }
        widths.sort()
        return CGFloat(widths[widths.count / 2])
    }

    /// Vertical-to-horizontal stroke width ratio. Monoline sans faces sit
    /// near 1; serif faces (Times, Georgia) run 1.4-2.5 because their
    /// horizontal strokes are hairlines. Used as serif evidence when the
    /// shape match alone is a coin flip across families.
    static func strokeContrast(of mask: [UInt8], width: Int, height: Int) -> CGFloat? {
        var horizontal = [Int](repeating: 0, count: width * height)
        for row in 0..<height {
            var x = 0
            while x < width {
                let start = x
                while x < width, mask[row * width + x] == 1 { x += 1 }
                if x > start {
                    for fill in start..<x { horizontal[row * width + fill] = x - start }
                }
                x += 1
            }
        }
        var verticalStroke: [Int] = []   // widths of vertical-ish strokes
        var horizontalStroke: [Int] = [] // widths of horizontal-ish strokes
        for column in 0..<width {
            var y = 0
            while y < height {
                let start = y
                while y < height, mask[y * width + column] == 1 { y += 1 }
                if y > start {
                    let verticalRun = y - start
                    for fill in start..<y {
                        let horizontalRun = horizontal[fill * width + column]
                        if horizontalRun < verticalRun {
                            verticalStroke.append(horizontalRun)
                        } else if verticalRun < horizontalRun {
                            horizontalStroke.append(verticalRun)
                        }
                    }
                }
                y += 1
            }
        }
        guard verticalStroke.count >= 16, horizontalStroke.count >= 16 else { return nil }
        verticalStroke.sort(); horizontalStroke.sort()
        let v = CGFloat(verticalStroke[verticalStroke.count / 2])
        let h = CGFloat(horizontalStroke[horizontalStroke.count / 2])
        guard h > 0 else { return nil }
        return v / h
    }

    /// Baseline ink spike: foot serifs widen every stem at the baseline, so
    /// the row-projection there overshoots the letter-body rows. Sans faces
    /// with flat terminals stay near 1.
    static func footSerifRatio(mask: [UInt8], width: Int, height: Int) -> CGFloat? {
        guard let baseline = baselineRow(mask: mask, width: width, height: height), baseline >= 8 else { return nil }
        var rows = [CGFloat](repeating: 0, count: height)
        for row in 0..<height {
            for x in 0..<width where mask[row * width + x] == 1 { rows[row] += 1 }
        }
        let bodyLow = Int(CGFloat(baseline) * 0.40)
        let bodyHigh = Int(CGFloat(baseline) * 0.78)
        guard bodyHigh > bodyLow, bodyHigh < height else { return nil }
        let body = rows[bodyLow...bodyHigh].reduce(0, +) / CGFloat(bodyHigh - bodyLow + 1)
        guard body > 0 else { return nil }
        let foot = max(rows[baseline], rows[max(0, baseline - 1)])
        return foot / body
    }

    /// The line's ink mask re-thresholded from a 2x bilinear upsample of the
    /// sampled pixels. Anti-aliased edges carry sub-pixel stroke geometry;
    /// upsampling before binarizing recovers it, which stroke-contrast
    /// measurement needs at UI point sizes.
    private static func fineMask(of sample: LineSample) -> (mask: [UInt8], width: Int, height: Int)? {
        guard sample.mask != nil else { return nil }
        let width = sample.maskWidth * 2
        let height = sample.maskHeight * 2
        var source = sample.buffer
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let sourceCtx = CGContext(
                  data: &source, width: sample.maskWidth, height: sample.maskHeight,
                  bitsPerComponent: 8, bytesPerRow: sample.maskWidth * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let image = sourceCtx.makeImage() else { return nil }

        var scaled = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &scaled, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let bg = dominantColor(in: scaled, width: width, rows: 0..<height) else { return nil }
        var maxDistance: CGFloat = 0
        for i in stride(from: 0, to: scaled.count, by: 4) {
            maxDistance = max(maxDistance, colorDistance(scaled, i, bg))
        }
        guard maxDistance > 0.4 else { return nil }
        let threshold = maxDistance * 0.45
        var mask = [UInt8](repeating: 0, count: width * height)
        for p in 0..<(width * height) where colorDistance(scaled, p * 4, bg) > threshold {
            mask[p] = 1
        }
        return (mask, width, height)
    }

    /// Stroke-width/point-size ratios for the SF weights, measured once by
    /// rendering a calibration string through the same mask + estimator.
    private static let strokeRatioTable: [(weight: NSFont.Weight, ratio: CGFloat)] = {
        allWeights.compactMap { weight in
            let font = NSFont.systemFont(ofSize: 64, weight: weight)
            guard let render = renderMask(text: "Handgloves misture 123", font: font, widthPx: 900, heightPx: 96, baselineRow: 72),
                  let stroke = strokeWidth(of: render.mask, width: render.width, height: render.height)
            else { return nil }
            return (weight, stroke / 64)
        }
    }()

    private static func nearestWeight(toStrokeRatio ratio: CGFloat) -> NSFont.Weight {
        strokeRatioTable.min { abs($0.ratio - ratio) < abs($1.ratio - ratio) }?.weight ?? .regular
    }

    // MARK: - Slant detection

    /// Shear angle (radians) that maximizes the variance of the vertical
    /// projection profile: upright stems snap into columns at the negative
    /// of the italic angle. Coarse 3-degree sweep, then 1-degree refinement.
    static func slantAngle(of sample: LineSample) -> CGFloat {
        guard let mask = sample.mask else { return 0 }
        let width = sample.maskWidth, height = sample.maskHeight

        func profileVariance(shear: CGFloat) -> CGFloat {
            var columns = [Int](repeating: 0, count: width + height)
            for row in 0..<height {
                let offset = CGFloat(height - 1 - row) * shear
                for x in 0..<width where mask[row * width + x] == 1 {
                    let shifted = Int((CGFloat(x) - offset).rounded()) + height / 2
                    if columns.indices.contains(shifted) { columns[shifted] += 1 }
                }
            }
            let total = columns.reduce(0, +)
            guard total > 0 else { return 0 }
            let mean = CGFloat(total) / CGFloat(columns.count)
            return columns.reduce(0) { $0 + (CGFloat($1) - mean) * (CGFloat($1) - mean) }
        }

        func degrees(_ d: CGFloat) -> CGFloat { d * .pi / 180 }
        var bestAngle: CGFloat = 0
        var bestVariance: CGFloat = -1
        for step in stride(from: -18.0, through: 18.0, by: 3.0) {
            let variance = profileVariance(shear: tan(degrees(step)))
            if variance > bestVariance { bestVariance = variance; bestAngle = step }
        }
        for step in stride(from: bestAngle - 2, through: bestAngle + 2, by: 1.0) {
            let variance = profileVariance(shear: tan(degrees(step)))
            if variance > bestVariance { bestVariance = variance; bestAngle = step }
        }
        return degrees(bestAngle)
    }

    // MARK: - Analysis by synthesis (chamfer)

    /// Renders the line's original text in `font` at the observed pixel
    /// scale, aligns it to the observed mask by projection profiles, and
    /// returns the symmetric chamfer distance (lower = closer shape).
    static func chamferScore(line: ParagraphLine, sample: LineSample, font: NSFont) -> CGFloat? {
        guard let observed = sample.mask else { return nil }
        let width = sample.maskWidth, height = sample.maskHeight
        let fontPx = font.pointSize * sample.scale
        guard fontPx > 4 else { return nil }

        let scaled = NSFont(descriptor: font.fontDescriptor, size: fontPx) ?? font
        // Baseline placed from the observed mask so vertical alignment
        // starts close; profile alignment fixes the residual.
        let baseline = baselineRow(mask: observed, width: width, height: height) ?? Int(CGFloat(height) * 0.8)
        guard let render = renderMask(
            text: line.text, font: scaled,
            widthPx: width, heightPx: height,
            baselineRow: baseline
        ) else { return nil }

        var candidate = render.mask
        align(&candidate, width: width, height: height, to: observed)

        // Chamfer alone favors bolder faces (fat strokes cover the observed
        // ink for free and their excess ring is nearby); make candidates pay
        // for spending a different amount of ink than the original.
        let observedInk = observed.reduce(0) { $0 + Int($1) }
        let candidateInk = candidate.reduce(0) { $0 + Int($1) }
        let inkPenalty = 0.15 * abs(CGFloat(candidateInk - observedInk)) / CGFloat(max(observedInk, 1))

        // Word-by-word comparison with per-word horizontal realignment:
        // whole-line scoring lets small advance differences accumulate into
        // drift that drowns the letterform signal (serifs especially).
        let wordCount = line.text.split(separator: " ").count
        let gap = max(3, Int(fontPx * 0.2))
        let observedWords = wordSpans(observed, width: width, height: height, minimumGap: gap)
        let candidateWords = wordSpans(candidate, width: width, height: height, minimumGap: gap)
        if wordCount >= 2, observedWords.count == wordCount, candidateWords.count == wordCount {
            var total: CGFloat = 0
            var weightSum: CGFloat = 0
            for (observedSpan, candidateSpan) in zip(observedWords, candidateWords) {
                let observedWord = submask(observed, width: width, height: height, columns: observedSpan)
                var candidateWord = submask(candidate, width: width, height: height, columns: candidateSpan)
                padToWidth(&candidateWord, height: height, from: candidateSpan.count, to: observedSpan.count)
                align(&candidateWord, width: observedSpan.count, height: height, to: observedWord)
                let score = symmetricChamfer(observedWord, candidateWord, width: observedSpan.count, height: height)
                let ink = CGFloat(observedWord.reduce(0) { $0 + Int($1) })
                total += score * ink
                weightSum += ink
            }
            if weightSum > 0 { return total / weightSum + inkPenalty }
        }
        return symmetricChamfer(observed, candidate, width: width, height: height) + inkPenalty
    }

    /// Column ranges of ink runs separated by gaps of at least `minimumGap`
    /// empty columns (word boundaries).
    private static func wordSpans(_ mask: [UInt8], width: Int, height: Int, minimumGap: Int) -> [Range<Int>] {
        var columns = [Bool](repeating: false, count: width)
        for row in 0..<height {
            for x in 0..<width where mask[row * width + x] == 1 { columns[x] = true }
        }
        var spans: [Range<Int>] = []
        var start: Int?
        var gapRun = 0
        for x in 0..<width {
            if columns[x] {
                if start == nil { start = x }
                gapRun = 0
            } else if let s = start {
                gapRun += 1
                if gapRun >= minimumGap {
                    spans.append(s..<(x - gapRun + 1))
                    start = nil
                    gapRun = 0
                }
            }
        }
        if let s = start { spans.append(s..<width) }
        return spans
    }

    private static func submask(_ mask: [UInt8], width: Int, height: Int, columns: Range<Int>) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: columns.count * height)
        for row in 0..<height {
            for (i, x) in columns.enumerated() {
                out[row * columns.count + i] = mask[row * width + x]
            }
        }
        return out
    }

    /// Pads or crops a submask horizontally so both word masks share a width.
    private static func padToWidth(_ mask: inout [UInt8], height: Int, from: Int, to: Int) {
        guard from != to else { return }
        var out = [UInt8](repeating: 0, count: to * height)
        for row in 0..<height {
            for x in 0..<min(from, to) {
                out[row * to + x] = mask[row * from + x]
            }
        }
        mask = out
    }

    /// Renders text black-on-white into a binary mask.
    private static func renderMask(text: String, font: NSFont, widthPx: Int, heightPx: Int, baselineRow: Int) -> (mask: [UInt8], width: Int, height: Int)? {
        guard widthPx > 0, heightPx > 0 else { return nil }
        var gray = [UInt8](repeating: 255, count: widthPx * heightPx)
        guard let ctx = CGContext(
            data: &gray, width: widthPx, height: heightPx,
            bitsPerComponent: 8, bytesPerRow: widthPx,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor.black,
        ])
        let ctLine = CTLineCreateWithAttributedString(attributed)
        // Buffer row 0 is the TOP scanline; CG coordinates are bottom-up.
        ctx.textPosition = CGPoint(x: 0, y: CGFloat(heightPx - 1 - baselineRow))
        CTLineDraw(ctLine, ctx)
        // 140 = the same 0.45-of-contrast threshold the observed masks use;
        // asymmetric thresholds bias the match a full weight step.
        var mask = [UInt8](repeating: 0, count: widthPx * heightPx)
        for i in 0..<gray.count where gray[i] < 140 { mask[i] = 1 }
        return (mask, widthPx, heightPx)
    }

    /// Shifts `candidate` by the (dx, dy) that best correlates its row and
    /// column ink profiles with the target's.
    private static func align(_ candidate: inout [UInt8], width: Int, height: Int, to target: [UInt8]) {
        func profiles(_ mask: [UInt8]) -> (rows: [Int], columns: [Int]) {
            var rows = [Int](repeating: 0, count: height)
            var columns = [Int](repeating: 0, count: width)
            for row in 0..<height {
                for x in 0..<width where mask[row * width + x] == 1 {
                    rows[row] += 1
                    columns[x] += 1
                }
            }
            return (rows, columns)
        }
        func bestShift(_ a: [Int], _ b: [Int], range: Int) -> Int {
            var best = 0
            var bestScore = Int.min
            for shift in -range...range {
                var score = 0
                for i in 0..<a.count {
                    let j = i + shift
                    if j >= 0, j < b.count { score += a[j] * b[i] }
                }
                if score > bestScore { bestScore = score; best = shift }
            }
            return best
        }
        let candidateProfiles = profiles(candidate)
        let targetProfiles = profiles(target)
        let dy = bestShift(candidateProfiles.rows, targetProfiles.rows, range: max(2, height / 4))
        let dx = bestShift(candidateProfiles.columns, targetProfiles.columns, range: max(2, width / 8))
        guard dx != 0 || dy != 0 else { return }
        var shifted = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let sourceRow = row + dy
            guard sourceRow >= 0, sourceRow < height else { continue }
            for x in 0..<width {
                let sourceX = x + dx
                guard sourceX >= 0, sourceX < width else { continue }
                shifted[row * width + x] = candidate[sourceRow * width + sourceX]
            }
        }
        candidate = shifted
    }

    /// Mean distance from each mask's ink to the other's nearest ink,
    /// via a two-pass 3-4 chamfer distance transform. Scale-normalized by
    /// the mask height.
    private static func symmetricChamfer(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> CGFloat {
        func distanceTransform(_ mask: [UInt8]) -> [Int] {
            let infinity = 1 << 20
            var dt = mask.map { $0 == 1 ? 0 : infinity }
            for row in 0..<height {
                for x in 0..<width {
                    let i = row * width + x
                    if dt[i] == 0 { continue }
                    var best = dt[i]
                    if x > 0 { best = min(best, dt[i - 1] + 3) }
                    if row > 0 {
                        best = min(best, dt[i - width] + 3)
                        if x > 0 { best = min(best, dt[i - width - 1] + 4) }
                        if x < width - 1 { best = min(best, dt[i - width + 1] + 4) }
                    }
                    dt[i] = best
                }
            }
            for row in stride(from: height - 1, through: 0, by: -1) {
                for x in stride(from: width - 1, through: 0, by: -1) {
                    let i = row * width + x
                    if dt[i] == 0 { continue }
                    var best = dt[i]
                    if x < width - 1 { best = min(best, dt[i + 1] + 3) }
                    if row < height - 1 {
                        best = min(best, dt[i + width] + 3)
                        if x < width - 1 { best = min(best, dt[i + width + 1] + 4) }
                        if x > 0 { best = min(best, dt[i + width - 1] + 4) }
                    }
                    dt[i] = best
                }
            }
            return dt
        }

        func directed(_ from: [UInt8], _ dt: [Int]) -> CGFloat {
            var distances: [Int] = []
            for i in 0..<from.count where from[i] == 1 {
                distances.append(dt[i])
            }
            guard !distances.isEmpty else { return .infinity }
            distances.sort()
            // Mean catches overall fit; the 90th percentile catches small
            // distinctive features (serifs, terminals) that a mean would
            // average away. The 3-4 chamfer overestimates unit distance 3x.
            let mean = CGFloat(distances.reduce(0, +)) / CGFloat(distances.count)
            let p90 = CGFloat(distances[min(distances.count - 1, distances.count * 9 / 10)])
            return (mean + 0.4 * p90) / 3
        }

        let ab = directed(a, distanceTransform(b))
        let ba = directed(b, distanceTransform(a))
        return (ab + ba) / 2 / CGFloat(max(height, 1))
    }

    // MARK: - Background reconstruction (mask-keyed erase)

    /// Rebuilds the background behind a line by inpainting ONLY the glyph
    /// ink (dilated and edge-feathered). The returned image is transparent
    /// everywhere else, so compositing it over the original leaves every
    /// pixel the text didn't touch byte-identical: gradients, textures and
    /// JPEG grain survive the erase. Nil when the line has no usable
    /// contrast; callers fall back to the sampled gradient fill.
    static func reconstructBackground(
        line: ParagraphLine, in cgImage: CGImage, imageSize: CGSize
    ) -> (rect: CGRect, image: CGImage)? {
        // Same padding the gradient fallback paints: anti-aliased halos leak
        // a couple of pixels past the tight OCR box.
        let canvasRect = line.rect.insetBy(
            dx: -max(2, line.rect.height * 0.16),
            dy: -max(2, line.rect.height * 0.12)
        )
        let sx = CGFloat(cgImage.width) / imageSize.width
        let sy = CGFloat(cgImage.height) / imageSize.height
        let pixelRect = CGRect(
            x: canvasRect.minX * sx,
            y: (imageSize.height - canvasRect.maxY) * sy,
            width: canvasRect.width * sx,
            height: canvasRect.height * sy
        ).integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard pixelRect.width > 2, pixelRect.height > 2,
              let crop = cgImage.cropping(to: pixelRect) else { return nil }

        // Native resolution (sanity-capped): the whole point is repainting
        // exact neighborhood pixels.
        let scaleFactor = min(1, 4096 / pixelRect.width, 512 / pixelRect.height)
        let width = max(8, Int(pixelRect.width * scaleFactor))
        let height = max(4, Int(pixelRect.height * scaleFactor))
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = scaleFactor < 1 ? .high : .none
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let bg = dominantColor(in: buffer, width: width, rows: 0..<height) else { return nil }
        var maxDistance: CGFloat = 0
        for i in stride(from: 0, to: buffer.count, by: 4) {
            maxDistance = max(maxDistance, colorDistance(buffer, i, bg))
        }
        guard maxDistance > 0.4 else { return nil }

        // Ink mask, more inclusive than the analysis mask (ghosts of missed
        // anti-aliasing are exactly what an erase must not leave behind),
        // then dilated to swallow the remaining halo.
        let threshold = max(0.2, maxDistance * 0.35)
        var ink = [Bool](repeating: false, count: width * height)
        for p in 0..<(width * height) where colorDistance(buffer, p * 4, bg) > threshold {
            ink[p] = true
        }
        var unknown = ink
        for _ in 0..<2 { unknown = dilate(unknown, width: width, height: height) }

        // Inpaint: nearest known pixel along each of the four scanline rays,
        // blended with 1/d^2 weights. Text-sized holes are narrow, so this
        // cheap smear reads as the true background.
        var reconstructed = buffer
        inpaint(&reconstructed, unknown: unknown, width: width, height: height, fallback: bg)

        // A couple of box-blur passes inside the hole soften the ray cross
        // pattern; known edge pixels anchor the result.
        for _ in 0..<2 {
            smooth(&reconstructed, where: unknown, width: width, height: height)
        }

        // Compose: transparent base, opaque reconstruction over the dilated
        // ink, half-alpha on the outermost ring so the seam feathers away.
        let core = erode(unknown, width: width, height: height)
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for p in 0..<(width * height) where unknown[p] {
            let alpha: CGFloat = core[p] ? 1 : 0.55
            out[p * 4] = UInt8(CGFloat(reconstructed[p * 4]) * alpha)
            out[p * 4 + 1] = UInt8(CGFloat(reconstructed[p * 4 + 1]) * alpha)
            out[p * 4 + 2] = UInt8(CGFloat(reconstructed[p * 4 + 2]) * alpha)
            out[p * 4 + 3] = UInt8(255 * alpha)
        }
        guard let outCtx = CGContext(
            data: &out, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = outCtx.makeImage() else { return nil }

        // The intersection may have clipped the padding at image edges; map
        // the rect actually sampled back to canvas coordinates.
        let actualRect = CGRect(
            x: pixelRect.minX / sx,
            y: imageSize.height - pixelRect.maxY / sy,
            width: pixelRect.width / sx,
            height: pixelRect.height / sy
        )
        return (actualRect, image)
    }

    private static func dilate(_ mask: [Bool], width: Int, height: Int) -> [Bool] {
        var out = mask
        for row in 0..<height {
            for x in 0..<width {
                let i = row * width + x
                guard !mask[i] else { continue }
                if (x > 0 && mask[i - 1]) || (x < width - 1 && mask[i + 1])
                    || (row > 0 && mask[i - width]) || (row < height - 1 && mask[i + width])
                    || (x > 0 && row > 0 && mask[i - width - 1])
                    || (x < width - 1 && row > 0 && mask[i - width + 1])
                    || (x > 0 && row < height - 1 && mask[i + width - 1])
                    || (x < width - 1 && row < height - 1 && mask[i + width + 1]) {
                    out[i] = true
                }
            }
        }
        return out
    }

    private static func erode(_ mask: [Bool], width: Int, height: Int) -> [Bool] {
        var out = mask
        for row in 0..<height {
            for x in 0..<width {
                let i = row * width + x
                guard mask[i] else { continue }
                if x == 0 || x == width - 1 || row == 0 || row == height - 1
                    || !mask[i - 1] || !mask[i + 1] || !mask[i - width] || !mask[i + width] {
                    out[i] = false
                }
            }
        }
        return out
    }

    /// Fills `unknown` pixels from the nearest known pixel along each row and
    /// column direction, 1/d^2 weighted.
    private static func inpaint(
        _ buffer: inout [UInt8], unknown: [Bool], width: Int, height: Int,
        fallback: (CGFloat, CGFloat, CGFloat)
    ) {
        let source = buffer
        // nearest[i] = (index of known pixel, distance) per direction.
        var left = [Int32](repeating: -1, count: width * height)
        var right = [Int32](repeating: -1, count: width * height)
        var up = [Int32](repeating: -1, count: width * height)
        var down = [Int32](repeating: -1, count: width * height)
        for row in 0..<height {
            var lastKnown: Int32 = -1
            for x in 0..<width {
                let i = row * width + x
                if !unknown[i] { lastKnown = Int32(i) }
                left[i] = lastKnown
            }
            lastKnown = -1
            for x in stride(from: width - 1, through: 0, by: -1) {
                let i = row * width + x
                if !unknown[i] { lastKnown = Int32(i) }
                right[i] = lastKnown
            }
        }
        for x in 0..<width {
            var lastKnown: Int32 = -1
            for row in 0..<height {
                let i = row * width + x
                if !unknown[i] { lastKnown = Int32(i) }
                up[i] = lastKnown
            }
            lastKnown = -1
            for row in stride(from: height - 1, through: 0, by: -1) {
                let i = row * width + x
                if !unknown[i] { lastKnown = Int32(i) }
                down[i] = lastKnown
            }
        }

        for row in 0..<height {
            for x in 0..<width {
                let i = row * width + x
                guard unknown[i] else { continue }
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, weightSum: CGFloat = 0
                func accumulate(_ known: Int32, distance: Int) {
                    guard known >= 0, distance > 0 else { return }
                    let weight = 1 / CGFloat(distance * distance)
                    let k = Int(known) * 4
                    r += CGFloat(source[k]) * weight
                    g += CGFloat(source[k + 1]) * weight
                    b += CGFloat(source[k + 2]) * weight
                    weightSum += weight
                }
                accumulate(left[i], distance: left[i] >= 0 ? i - Int(left[i]) : 0)
                accumulate(right[i], distance: right[i] >= 0 ? Int(right[i]) - i : 0)
                accumulate(up[i], distance: up[i] >= 0 ? (i - Int(up[i])) / width : 0)
                accumulate(down[i], distance: down[i] >= 0 ? (Int(down[i]) - i) / width : 0)
                if weightSum > 0 {
                    buffer[i * 4] = UInt8(max(0, min(255, r / weightSum)))
                    buffer[i * 4 + 1] = UInt8(max(0, min(255, g / weightSum)))
                    buffer[i * 4 + 2] = UInt8(max(0, min(255, b / weightSum)))
                } else {
                    buffer[i * 4] = UInt8(fallback.0 * 255)
                    buffer[i * 4 + 1] = UInt8(fallback.1 * 255)
                    buffer[i * 4 + 2] = UInt8(fallback.2 * 255)
                }
            }
        }
    }

    /// One 3x3 box-blur pass applied only to `selected` pixels; all nine
    /// neighbors contribute, so surrounding known pixels anchor the blur.
    private static func smooth(_ buffer: inout [UInt8], where selected: [Bool], width: Int, height: Int) {
        let source = buffer
        for row in 0..<height {
            for x in 0..<width {
                let i = row * width + x
                guard selected[i] else { continue }
                var r = 0, g = 0, b = 0, n = 0
                for dy in -1...1 {
                    let ny = row + dy
                    guard ny >= 0, ny < height else { continue }
                    for dx in -1...1 {
                        let nx = x + dx
                        guard nx >= 0, nx < width else { continue }
                        let k = (ny * width + nx) * 4
                        r += Int(source[k]); g += Int(source[k + 1]); b += Int(source[k + 2])
                        n += 1
                    }
                }
                buffer[i * 4] = UInt8(r / n)
                buffer[i * 4 + 1] = UInt8(g / n)
                buffer[i * 4 + 2] = UInt8(b / n)
            }
        }
    }

    // MARK: - Baseline

    /// Baseline row inside a line mask: the lowest row still carrying a
    /// meaningful share of the peak ink (descenders fall well below that
    /// share).
    static func baselineRow(mask: [UInt8], width: Int, height: Int) -> Int? {
        var rows = [Int](repeating: 0, count: height)
        for row in 0..<height {
            for x in 0..<width where mask[row * width + x] == 1 { rows[row] += 1 }
        }
        guard let peak = rows.max(), peak > 0 else { return nil }
        let threshold = max(1, Int(CGFloat(peak) * 0.25))
        for row in stride(from: height - 1, through: 0, by: -1) where rows[row] >= threshold {
            return row
        }
        return nil
    }

    // MARK: - Layout

    /// Which edge (or the center) the original lines share. Single lines and
    /// ragged paragraphs read as left-aligned.
    static func detectAlignment(of lines: [ParagraphLine]) -> NSTextAlignment {
        guard lines.count >= 2 else { return .left }
        func spread(_ values: [CGFloat]) -> CGFloat {
            (values.max() ?? 0) - (values.min() ?? 0)
        }
        let left = spread(lines.map(\.rect.minX))
        let center = spread(lines.map(\.rect.midX))
        let right = spread(lines.map(\.rect.maxX))
        let tolerance = (lines.map(\.rect.height).max() ?? 12) * 0.7
        let best = min(left, center, right)
        guard best <= tolerance else { return .left }
        if left <= best + 0.5 { return .left }
        return center <= right ? .center : .right
    }

    private static func designLabel(_ design: NSFontDescriptor.SystemDesign) -> String {
        switch design {
        case .serif: return "serif"
        case .monospaced: return "mono"
        case .rounded: return "rounded"
        default: return "sans"
        }
    }

    // MARK: - Color helpers

    private static func contrastingColor(for background: NSColor) -> NSColor {
        let rgb = background.usingColorSpace(.sRGB) ?? .white
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return luminance > 0.5 ? .black : .white
    }
}
