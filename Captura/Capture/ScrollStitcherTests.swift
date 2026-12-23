import AppKit

/// Synthetic-image validation for `ScrollStitcher`, run via `--test-stitch`.
/// Not a unit-test framework, the app links no test bundle, but exercises
/// the exact shipping algorithm and exits nonzero on failure.
enum ScrollStitcherTests {
    static func run() -> Bool {
        var passed = true
        passed = check("plain scroll, exact reconstruction", testPlainScroll()) && passed
        passed = check("duplicate frames are ignored", testDuplicates()) && passed
        passed = check("sticky footer appears exactly once", testStickyFooter()) && passed
        passed = check("fling past overlap is rejected", testFling()) && passed
        passed = check("a gap is never closed quietly", testGap()) && passed
        passed = check("scrolling back is known, and adds nothing", testStepsBack()) && passed
        passed = check("the joined picture needs no second copy", testNoSecondCopy()) && passed
        passed = check("by itself: a whole page", testAuto(.init(), covers: 2400)) && passed
        passed = check("by itself: a page that glides behind", testAuto(.init(lag: 0.55), covers: 2400)) && passed
        passed = check("by itself: a jump is found again", testAuto(.init(jump: 900), covers: 2400)) && passed
        passed = check("by itself: a slow page is waited for", testAuto(.init(loaded: 1100, loadsAfter: 9), covers: 2000)) && passed
        passed = check("by itself: it stops where the page stops matching", testAuto(.init(changesAt: 1300), covers: nil)) && passed
        passed = check("by itself: small and large areas", testAuto(.init(), covers: 900, height: 150) && testAuto(.init(), covers: 1500, height: 600)) && passed
        return passed
    }

    private static func check(_ name: String, _ ok: Bool) -> Bool {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        return ok
    }

    // MARK: Cases

    private static func testPlainScroll() -> Bool {
        let content = makeContent(width: 640, height: 3000)
        let frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)

        let offsets = [0, 150, 310, 430, 660, 900, 1080, 1300, 1490, 1700, 1940, 2150, 2380, 2440]
        var previous: [[Float]]?
        for offset in offsets {
            guard let frame = crop(content, y: offset, height: frameH) else { return false }
            let signature = ScrollStitcher.signatures(of: frame, buckets: 32)
            let result = stitcher.add(frame)
            if case .noMatch = result {
                print("  unexpected noMatch at offset \(offset)")
                if let previous, let signature, let (d, score) = ScrollStitcher.bestOffset(prev: previous, cur: signature) {
                    print("  bestOffset returned d=\(d) score=\(score)")
                }
                return false
            }
            previous = signature
        }

        guard let composed = stitcher.finish() else { return false }
        let expectedH = offsets.last! + frameH
        guard composed.height == expectedH else {
            print("  height \(composed.height), expected \(expectedH)")
            return false
        }
        guard let expected = crop(content, y: 0, height: expectedH) else { return false }
        let diff = maxDifference(composed, expected)
        if diff > 0 {
            print("  pixel mismatch (max channel diff \(diff))")
            return false
        }
        return true
    }

    private static func testDuplicates() -> Bool {
        let content = makeContent(width: 640, height: 2000)
        let frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)

        guard let f0 = crop(content, y: 0, height: frameH),
              let f1 = crop(content, y: 200, height: frameH) else { return false }
        _ = stitcher.add(f0)
        guard stitcher.add(f0) == .unchanged else { return false }
        _ = stitcher.add(f1)
        guard stitcher.add(f1) == .unchanged else { return false }
        guard let composed = stitcher.finish() else { return false }
        return composed.height == 200 + frameH
    }

    private static func testStickyFooter() -> Bool {
        let content = makeContent(width: 640, height: 3000)
        let frameH = 560
        let footerH = 48
        let footer = makeFooter(width: 640, height: footerH)
        var stitcher = ScrollStitcher(width: 640, height: frameH)

        let offsets = [0, 170, 350, 520, 730, 950, 1160, 1400]
        for offset in offsets {
            guard let frame = compositeFooter(crop(content, y: offset, height: frameH), footer: footer) else { return false }
            let result = stitcher.add(frame)
            if case .noMatch = result {
                print("  unexpected noMatch at offset \(offset)")
                return false
            }
        }
        guard let composed = stitcher.finish() else { return false }

        // The footer must appear exactly once, at the very bottom.
        let expectedH = offsets.last! + frameH
        guard composed.height == expectedH else {
            print("  height \(composed.height), expected \(expectedH)")
            return false
        }
        guard let bottomStrip = crop(composed, y: composed.height - footerH, height: footerH) else { return false }
        if maxDifference(bottomStrip, footer) > 0 {
            print("  bottom strip is not the footer")
            return false
        }
        // Everything above the final strip should be pure content: compare a
        // band that a naive stitcher would have polluted with footer copies.
        guard let midComposed = crop(composed, y: frameH - footerH, height: 400),
              let midExpected = crop(content, y: frameH - footerH, height: 400) else { return false }
        if maxDifference(midComposed, midExpected) > 0 {
            print("  footer leaked into the content")
            return false
        }
        return true
    }

    private static func testFling() -> Bool {
        let content = makeContent(width: 640, height: 3000)
        let frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)
        guard let f0 = crop(content, y: 0, height: frameH),
              let f1 = crop(content, y: 550, height: frameH) else { return false }
        _ = stitcher.add(f0)
        // 550 of 560 rows scrolled, under 15% overlap must be rejected.
        return stitcher.add(f1) == .noMatch && stitcher.failStreak == 1
    }

    private static func testGap() -> Bool {
        let content = makeContent(width: 640, height: 3000), frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)
        // 1200 shares nothing with 400; then back to a place that does.
        let results = [0, 200, 400, 1200, 1250, 600, 850, 1100].map { crop(content, y: $0, height: frameH).map { stitcher.add($0) } }
        guard results[3] == .noMatch, results[4] == .noMatch, results[5] == .appended(rows: 200),
              let composed = stitcher.finish(), let expected = crop(content, y: 0, height: 1100 + frameH) else { return false }
        return maxDifference(composed, expected) == 0
    }

    private static func testStepsBack() -> Bool {
        let content = makeContent(width: 640, height: 3000), frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)
        let results = [0, 200, 400, 600, 450, 300, 500, 600, 800].map { crop(content, y: $0, height: frameH).map { stitcher.add($0) } }
        guard results[4] == .back(rows: 150), results[5] == .back(rows: 300), results[6] == .back(rows: 100), results[7] == .unchanged,
              results[8] == .appended(rows: 200), stitcher.failStreak == 0,
              let composed = stitcher.finish(), let expected = crop(content, y: 0, height: 800 + frameH) else { return false }
        return maxDifference(composed, expected) == 0
    }

    /// No alpha channel, so nothing copies it again, and the pieces are freed
    /// while they are joined, also those of another copy of the stitcher.
    private static func testNoSecondCopy() -> Bool {
        let content = makeContent(width: 640, height: 1200)
        var stitcher = ScrollStitcher(width: 640, height: 560)
        for y in [0, 200, 400, 600] { _ = crop(content, y: y, height: 560).map { stitcher.add($0) } }
        let copy = stitcher
        guard let composed = stitcher.finish() else { return false }
        return ImageEncoder.normalized(composed) === composed && copy.segments.allSatisfy { $0.image == nil }
    }

    // MARK: Scrolling by itself

    /// A made-up page that `AutoScroller` moves, without any real scrolling.
    private struct Page {
        /// How much of the way it still has to go when a frame is taken.
        var lag = 0.0
        /// Once, somewhere here, it moves much further than it was told.
        var jump: Int?
        /// The page ends here at first; the rest comes after some still frames.
        var loaded: Int?
        var loadsAfter = 0
        /// From here on it looks different in every frame, like a video.
        var changesAt: Int?
    }

    /// `covers` is how far the picture must reach; nil: up to the change.
    private static func testAuto(_ page: Page, covers: Int?, height: Int = 280) -> Bool {
        let content = makeContent(width: 640, height: covers ?? 2400)
        var stitcher = ScrollStitcher(width: 640, height: height)
        var scroller = AutoScroller(height: CGFloat(height))
        var wanted = 0.0, shown = 0.0, stillFrames = 0, jumped = false, ending: AutoScroller.Ending?
        var frames = 0
        while ending == nil, frames < 400 {
            frames += 1
            scroller.frameStarts()
            guard let frame = crop(content, y: Int(shown.rounded()), height: height) else { return false }
            let isStill = page.loaded.map { Int(shown.rounded()) + height == $0 } ?? false
            stillFrames += isStill ? 1 : 0
            let picture = page.changesAt.map { change in noise(frame, from: change - Int(shown.rounded()), seed: frames) } ?? frame
            // Taking and comparing the picture takes a while: it scrolls on.
            func move(_ ticks: Int) {
                for _ in 0..<ticks {
                    wanted += scroller.tick()
                    let end = Double(stillFrames >= page.loadsAfter ? content.height : page.loaded ?? content.height)
                    wanted = min(max(wanted, 0), end - Double(height))
                }
                if let jump = page.jump, !jumped, Int(wanted) > jump { jumped = true; wanted += Double(height) }
                shown += (wanted - shown) * (1 - page.lag)
            }
            move(3)
            ending = scroller.frameEnded(stitcher.add(picture))
            move(5)
        }
        guard let composed = stitcher.finish() else { return false }
        let expected = covers ?? page.changesAt!
        // Where the page changes, what is above it must all be there, and
        // nothing after it except the rest of that frame.
        let isRight = covers == nil ? ending == .lost && composed.height > expected - height && composed.height < expected + height
            : ending == .endOfPage && composed.height == expected
        let good = min(expected, composed.height)
        guard isRight, let a = crop(composed, y: 0, height: good), let b = crop(content, y: 0, height: good), maxDifference(a, b) == 0 else {
            print("  ended \(ending.map { "\($0)" } ?? "never") after \(frames) frames, \(composed.height) of \(expected) rows")
            return false
        }
        return true
    }

    /// `frame` with something else in it from `row` on.
    private static func noise(_ frame: CGImage, from row: Int, seed: Int) -> CGImage {
        guard row < frame.height else { return frame }
        let context = CGContext(
            data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
        for y in stride(from: max(0, row), to: frame.height, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let gray = CGFloat((state >> 33) & 0xFFFF) / 65535
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.fill(CGRect(x: 0, y: frame.height - y - 4, width: frame.width, height: 4))
        }
        return context.makeImage()!
    }

    // MARK: Synthetic content

    /// Non-repeating detailed content: colored stripes + deterministic blocks.
    private static func makeContent(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rand() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) & 0xFFFF) / 65535
        }
        for y in stride(from: 0, to: height, by: 6) {
            ctx.setFillColor(CGColor(red: rand(), green: rand(), blue: rand(), alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: width, height: 6))
            let blocks = 2 + Int(rand() * 3)
            for _ in 0..<blocks {
                ctx.setFillColor(CGColor(red: rand(), green: rand(), blue: rand(), alpha: 1))
                ctx.fill(CGRect(x: Int(rand() * CGFloat(width - 60)), y: y, width: 20 + Int(rand() * 40), height: 6))
            }
        }
        return ctx.makeImage()!
    }

    private static func makeFooter(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.6, blue: 0.1, alpha: 1))
        for x in stride(from: 8, to: width, by: 48) {
            ctx.fill(CGRect(x: x, y: height / 2 - 6, width: 28, height: 12))
        }
        return ctx.makeImage()!
    }

    /// Crops `rows` starting at top-down row `y`.
    private static func crop(_ image: CGImage?, y: Int, height rows: Int) -> CGImage? {
        guard let image, y >= 0, y + rows <= image.height else { return nil }
        return ScrollStitcher.copyBand(of: image, fromRow: y, rows: rows)
    }

    private static func compositeFooter(_ frame: CGImage?, footer: CGImage) -> CGImage? {
        guard let frame else { return nil }
        let ctx = CGContext(
            data: nil, width: frame.width, height: frame.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        ctx.draw(footer, in: CGRect(x: 0, y: 0, width: footer.width, height: footer.height))
        return ctx.makeImage()
    }

    /// Max per-channel difference between two images (0 = identical).
    private static func maxDifference(_ a: CGImage, _ b: CGImage) -> Int {
        guard a.width == b.width, a.height == b.height else { return 255 }
        func bytes(_ image: CGImage) -> [UInt8]? {
            let count = image.width * image.height * 4
            var buffer = [UInt8](repeating: 0, count: count)
            guard let ctx = CGContext(
                data: &buffer, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: ImageEncoder.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return buffer
        }
        guard let ba = bytes(a), let bb = bytes(b) else { return 255 }
        var maxDiff = 0
        for i in 0..<ba.count {
            maxDiff = max(maxDiff, abs(Int(ba[i]) - Int(bb[i])))
            if maxDiff == 255 { break }
        }
        return maxDiff
    }
}
