import AppKit

/// Synthetic-image validation for `ScrollStitcher`, run via `--test-stitch`.
/// Not a unit-test framework, the app links no test bundle, but exercises
/// the exact shipping algorithm and exits nonzero on failure.
enum ScrollStitcherTests {
    static func run() -> Bool {
        var passed = true
        passed = check("plain scroll, exact reconstruction", testPlainScroll()) && passed
        passed = check("duplicate frames are ignored", testDuplicates()) && passed
        passed = check("sticky footer appears exactly once", testStickyFooter([0, 170, 350, 520, 730, 950, 1160, 1400])) && passed
        passed = check("a sticky footer is known after a slow start too", testStickyFooter([0, 1, 7, 13, 16, 22, 28, 170, 350, 520, 730])) && passed
        passed = check("fling past overlap is rejected", testFling()) && passed
        passed = check("a gap is never closed quietly", testGap()) && passed
        passed = check("scrolling back is known, and adds nothing", testStepsBack()) && passed
        passed = check("the joined picture needs no second copy", testNoSecondCopy()) && passed
        passed = check("the preview grows with the page", testPreview()) && passed
        passed = check("a jump in a list, a chat, code or a log is noticed", testJumps()) && passed
        passed = check("what comes after a jump is not joined either", testAfterJump()) && passed
        passed = check("lines that differ only in a number are complete", testWholeLines([2, 4, 8, 10, 12, 16, 1, 5]) && testWholeLines([10, 10, 10, 12, 1, 5], ink: 0.75)) && passed
        passed = check("a page under a sticky header is complete", testKinds(under: 120)) && passed
        passed = check("a page beside a fixed side column is complete", testKinds(beside: 180, ink: 0.9)) && passed
        passed = check("a page that is short beside its side column is complete", testShortPage()) && passed
        passed = check("one small sign on a white page moves", testOneSign()) && passed
        passed = check("a jump under a large part that stands still is noticed", testSmallPart()) && passed
        passed = check("small steps and faint text are complete", testKinds(step: 23, ink: 0.72)) && passed
        passed = check("large smooth photos are complete", testPage(makePhotos(width: 640, height: 2600), step: 170)) && passed
        passed = check("a film over the page does not matter", testFilm(.chat, width: 200, height: 140) && testFilm(.log, width: 40, height: 40)) && passed
        passed = check("a small change is not a move", testSmallChange()) && passed
        passed = check("the next part of a list comes in", testNextPart()) && passed
        passed = check("a compressed picture is found", testCompressed()) && passed
        passed = check("a page drawn a part of a pixel lower is found", testPartOfPixel()) && passed
        passed = check("by itself: a whole page", testAuto(.init(), covers: 2400)) && passed
        passed = check("by itself: a page that glides behind", testAuto(.init(lag: 0.55), covers: 2400)) && passed
        passed = check("by itself: a jump is found again", testAuto(.init(jump: 900), covers: 2400)) && passed
        passed = check("by itself: a slow page is waited for", testAuto(.init(loaded: 1100, loadsAfter: 9), covers: 2000)) && passed
        passed = check("by itself: it stops where the page stops matching", testAuto(.init(changesAt: 1300), covers: nil)) && passed
        passed = check("by itself: lines that differ only in a number", testAuto(.init(), of: makePage(.log, width: 640, height: 2400), covers: 2400, height: 560)) && passed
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

    private static func testStickyFooter(_ offsets: [Int]) -> Bool {
        let content = makeContent(width: 640, height: 3000)
        let frameH = 560
        let footerH = 48
        let footer = makeFooter(width: 640, height: footerH)
        var stitcher = ScrollStitcher(width: 640, height: frameH)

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

    /// No alpha channel, so nothing copies it again, and a page that grows is
    /// not in memory: 60 MB here, and none of them count.
    private static func testNoSecondCopy() -> Bool {
        let content = makeContent(width: 1_600, height: 10_000)
        var stitcher = ScrollStitcher(width: 1_600, height: 560), whole: CGImage?
        // Read once: a new picture only counts when somebody looks at it.
        _ = ScrollStitcher.signatures(of: content, buckets: 32)
        #if DEBUG
        let before = SpeedTests.memory()
        #endif
        for y in stride(from: 0, through: 9_440, by: 295) { autoreleasepool { _ = crop(content, y: y, height: 560).map { stitcher.add($0) } } }
        autoreleasepool { whole = stitcher.finish() }
        #if DEBUG
        guard SpeedTests.memory() - before < 30 else { print("  \(SpeedTests.memory() - before) MB"); return false }
        #endif
        guard let whole, ImageEncoder.normalized(whole) === whole else { return false }
        return maxDifference(whole, content) == 0
    }

    /// The small picture beside the area grows with the page, and is the same as
    /// one that is made at once.
    private static func testPreview() -> Bool {
        let content = makeContent(width: 640, height: 6_000)
        var stitcher = ScrollStitcher(width: 640, height: 560), once = stitcher
        for y in stride(from: 0, through: 5_440, by: 170) {
            guard let frame = crop(content, y: y, height: 560) else { return false }
            _ = stitcher.add(frame)
            _ = once.add(frame)
            _ = stitcher.composePreview(maxWidth: 160, maxHeight: 900)
        }
        guard let grown = stitcher.composePreview(maxWidth: 160, maxHeight: 900), let whole = once.composePreview(maxWidth: 160, maxHeight: 900) else { return false }
        return grown.height == 900 && maxDifference(grown, whole) == 0
    }

    // MARK: Pages as they are

    /// Mostly empty rows at equal distances, so much of them fits anywhere.
    private enum Kind { case list, chat, code, log, cards; static let texts = [list, chat, code, log] }

    /// Everything between two frames went past: that must never be joined.
    private static func testJumps() -> Bool {
        let frameH = 560
        var noticed = 0, all = 0
        for kind in Kind.texts { for ink in [0.13, 0.9] {
            let content = makePage(kind, width: 640, height: 4600, ink: ink)
            for start in [0, 1850] {
                var stitcher = ScrollStitcher(width: 640, height: frameH)
                for y in [0, 150, 300] { _ = crop(content, y: start + y, height: frameH).map { stitcher.add($0) } }
                for jump in [560, 625, 841, 1405] {
                    var copy = stitcher
                    all += 1
                    if crop(content, y: start + 300 + jump, height: frameH).map({ copy.add($0) }) == .noMatch { noticed += 1 }
                }
            }
        } }
        if noticed < all { print("  \(noticed) of \(all) jumps noticed") }
        return noticed == all
    }

    /// Lost already, and the next frames are far away too. Where some cards are
    /// all the same, or lines are just a hundred lines away, another place can
    /// fit by chance, but hardly ever.
    private static func testAfterJump() -> Bool {
        let frameH = 560
        return [Kind.list, .log, .cards].allSatisfy { kind in
            let content = makePage(kind, width: 640, height: 9000)
            var joined = 0, all = 0
            for start in stride(from: 0, to: 2400, by: 340) {
                var stitcher = ScrollStitcher(width: 640, height: frameH)
                guard let first = crop(content, y: start, height: frameH) else { return false }
                _ = stitcher.add(first)
                _ = stitcher.add(noise(first, from: 0, seed: 1))
                for y in stride(from: start + 600, to: 8000, by: 670) {
                    var copy = stitcher
                    all += 1
                    if case .appended = crop(content, y: y, height: frameH).map({ copy.add($0) }) { joined += 1 }
                }
            }
            let isRight = joined * 100 <= (kind == .cards || kind == .log ? all * 2 : 0)
            if !isRight { print("  \(kind): \(joined) of \(all) joined") }
            return isRight
        }
    }

    private static func testKinds(under header: Int = 0, beside column: Int = 0, step: Int = 170, ink: Double = 0.13) -> Bool {
        Kind.texts.reduce(true) { good, kind in
            testPage(makePage(kind, width: 640 - column, height: 3000, ink: ink), under: header, beside: column, step: step) && good
        }
    }

    /// Scrolls through `page`, partly covered by things that stand still, and
    /// compares the picture with it row by row.
    private static func testPage(_ page: CGImage, under header: Int = 0, beside column: Int = 0, step: Int) -> Bool {
        let frameH = 560
        var stitcher = ScrollStitcher(width: page.width + column, height: frameH), y = 0, lost = 0
        for frame in 0..<12 {
            guard let shown = cover(crop(page, y: y, height: frameH), under: header, beside: column) else { return false }
            if stitcher.add(shown) == .noMatch { lost += 1 }
            if frame < 11 { y += step + frame % 3 * 7 }
        }
        guard let composed = stitcher.finish() else { return false }
        let right = composed.cropping(to: CGRect(x: column, y: 0, width: page.width, height: composed.height))
        let wrong = (header..<(y + frameH)).filter { row in
            guard let a = crop(right, y: row, height: 1), let b = crop(page, y: row, height: 1) else { return true }
            return maxDifference(a, b) > 0
        }.count
        guard composed.height == y + frameH, wrong == 0 else {
            print("  \(composed.height) of \(y + frameH) rows, \(wrong) wrong or missing, \(lost) frames did not match")
            return false
        }
        return true
    }

    /// Moved by whole lines, only the numbers are not where they were. That
    /// must not look like a bar, a blinking cursor or a page that stands still.
    private static func testWholeLines(_ moves: [Int], ink: Double = 0.13) -> Bool {
        let content = makePage(.log, width: 640, height: 4600, ink: ink), frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH), y = 0
        for lines in [0] + moves {
            y += lines * lineHeight
            guard let shown = crop(content, y: y, height: frameH), stitcher.add(shown) == .appended(rows: lines == 0 ? frameH : lines * lineHeight) else {
                print("  \(lines) lines are not found")
                return false
            }
        }
        guard let composed = stitcher.finish(), let expected = crop(content, y: 0, height: y + frameH) else { return false }
        return maxDifference(composed, expected) == 0
    }

    /// White beside a column that stands still looks like a bar. Later the page
    /// moves by more than what is above that.
    private static func testShortPage() -> Bool {
        let frameH = 560, column = 180
        let page = draw(makePage(.list, width: 640 - column, height: 3000)) {
            $0.setFillColor(CGColor(gray: 1, alpha: 1))
            $0.fill(CGRect(x: 0, y: 3000 - 660, width: 640, height: 400))
        }
        var stitcher = ScrollStitcher(width: 640, height: frameH), last = 0
        for y in [0, 40, 80, 200, 320, 440, 750, 1060, 1370] {
            guard let shown = cover(crop(page, y: y, height: frameH), under: 0, beside: column), stitcher.add(shown) != .noMatch else {
                print("  lost at \(y)")
                return false
            }
            last = y
        }
        guard let composed = stitcher.finish(), composed.height == last + frameH,
              let right = composed.cropping(to: CGRect(x: column, y: 0, width: 640 - column, height: composed.height)),
              let expected = crop(page, y: 0, height: last + frameH) else { return false }
        return maxDifference(right, expected) == 0
    }

    private static func testOneSign() -> Bool {
        let page = draw(makePage(.list, width: 640, height: 1600)) {
            $0.setFillColor(CGColor(gray: 1, alpha: 1))
            $0.fill(CGRect(x: 0, y: 0, width: 640, height: 1600))
            $0.setFillColor(CGColor(gray: 0.2, alpha: 1))
            $0.fill(CGRect(x: 300, y: 1600 - 490, width: 40, height: 40))
        }
        var stitcher = ScrollStitcher(width: 640, height: 560)
        return (0..<8).allSatisfy { stitcher.add(crop(page, y: $0 * 60, height: 560)!) == .appended(rows: $0 == 0 ? 560 : 60) }
    }

    /// Like a paused film with a list below it: what stands still says nothing
    /// about the list.
    private static func testSmallPart() -> Bool {
        let list = makePage(.list, width: 640, height: 2000), still = makePage(.code, width: 640, height: 336)
        var stitcher = ScrollStitcher(width: 640, height: 560)
        let results = [0, 60, 120, 568].map { y in
            stitcher.add(draw(crop(makePage(.code, width: 640, height: 560), y: 0, height: 560)!) {
                $0.draw(still, in: CGRect(x: 0, y: 224, width: 640, height: 336))
                $0.draw(crop(list, y: y, height: 224)!, in: CGRect(x: 0, y: 0, width: 640, height: 224))
            })
        }
        guard results == [.appended(rows: 560), .appended(rows: 60), .appended(rows: 60), .noMatch] else {
            print("  \(results)")
            return false
        }
        return true
    }

    /// A few rows in the middle that are different, like a clock: too few to
    /// look for a page in them.
    private static func testSmallChange() -> Bool {
        let content = makePage(.log, width: 640, height: 560)
        let blank = draw(content) { $0.setFillColor(CGColor(gray: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 640, height: 560)) }
        // Without any rows: also a page with nothing at all on it.
        return [(content, 1), (content, 4), (content, 30), (content, 90), (blank, 0)].allSatisfy { page, rows in
            var stitcher = ScrollStitcher(width: 640, height: 560)
            _ = stitcher.add(page)
            guard rows > 0 else { return stitcher.add(page) == .unchanged }
            guard let other = noise(page, from: 0, seed: 3).cropping(to: CGRect(x: 0, y: 0, width: 640, height: rows)) else { return false }
            return stitcher.add(draw(page) { $0.draw(other, in: CGRect(x: 0, y: 260, width: 640, height: rows)) }) == .unchanged
        }
    }

    /// At the end of what is loaded there is a sign that turns. Then the rows
    /// come in there, while the page stands still.
    private static func testNextPart() -> Bool {
        Kind.texts.allSatisfy { kind in
            let content = makePage(kind, width: 640, height: 2400), frameH = 560
            var stitcher = ScrollStitcher(width: 640, height: frameH)
            let results = [(0, false), (170, true), (170, true), (170, false), (340, false), (510, false)].enumerated().map { frame, shown -> ScrollStitcher.AddResult? in
                guard let page = crop(content, y: shown.0, height: frameH) else { return nil }
                return stitcher.add(!shown.1 ? page : draw(page) { context in
                    context.setFillColor(CGColor(gray: 1, alpha: 1))
                    context.fill(CGRect(x: 0, y: 0, width: 640, height: 90))
                    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
                    context.fill(CGRect(x: 300 + frame * 8, y: 30, width: 12, height: 24))
                })
            }
            let isRight = results == [.appended(rows: frameH), .appended(rows: 170), .unchanged, .unchanged, .appended(rows: 170), .appended(rows: 170)]
            if !isRight { print("  \(kind): \(results.map { $0.map { "\($0)" } ?? "none" })") }
            return isRight
        }
    }

    /// Like a mirrored iPhone: every frame has its own small errors.
    private static func testCompressed() -> Bool {
        [Kind.list, .chat, .code].allSatisfy { kind in
            let content = makePage(kind, width: 640, height: 2600)
            var stitcher = ScrollStitcher(width: 640, height: 560)
            return (0..<10).allSatisfy { frame in
                guard let shown = crop(content, y: frame * 170, height: 560),
                      let data = NSBitmapImageRep(cgImage: shown).representation(using: .jpeg, properties: [.compressionFactor: 0.8]),
                      let compressed = NSBitmapImageRep(data: data)?.cgImage else { return false }
                let result = stitcher.add(compressed)
                if result != .appended(rows: frame == 0 ? 560 : 170) { print("  \(kind), frame \(frame): \(result)") }
                return result == .appended(rows: frame == 0 ? 560 : 170)
            }
        }
    }

    /// Something in a corner that is different in every frame: the page is
    /// still found, and it still stands still when it does.
    private static func testFilm(_ kind: Kind, width: Int, height: Int) -> Bool {
        let content = makePage(kind, width: 640, height: 3000), frameH = 560
        var stitcher = ScrollStitcher(width: 640, height: frameH)
        let results = [0, 0, 170, 340, 340, 520].enumerated().map { frame, y -> ScrollStitcher.AddResult? in
            guard let shown = crop(content, y: y, height: frameH), let film = noise(shown, from: 0, seed: frame + 1).cropping(to: CGRect(x: 0, y: 0, width: width, height: height)) else { return nil }
            return stitcher.add(draw(shown) { $0.draw(film, in: CGRect(x: 400, y: 40, width: width, height: height)) })
        }
        return results == [.appended(rows: frameH), .unchanged, .appended(rows: 170), .appended(rows: 170), .unchanged, .appended(rows: 180)]
    }

    /// Then no row is quite the same as before.
    private static func testPartOfPixel() -> Bool {
        Kind.texts.allSatisfy { kind in
            let pages = [0, 0.5].map { makePage(kind, width: 640, height: 2600, lower: $0) }
            var stitcher = ScrollStitcher(width: 640, height: 560)
            return (0..<10).allSatisfy { frame in
                guard let shown = crop(pages[frame % 2], y: frame * 170, height: 560), case .appended(let rows) = stitcher.add(shown) else { return false }
                return frame == 0 || abs(rows - 170) <= 1
            }
        }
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
    private static func testAuto(_ page: Page, of picture: CGImage? = nil, covers: Int?, height: Int = 280) -> Bool {
        let content = picture ?? makeContent(width: 640, height: covers ?? 2400)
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

    private static let lineHeight = 26

    /// Text in the gray `ink`, on white or, when that is light, on black.
    /// `lower` moves everything down by a part of a pixel.
    private static func makePage(_ kind: Kind, width: Int, height: Int, ink: Double = 0.13, lower: Double = 0) -> CGImage {
        let back = ink < 0.8 ? 1 : 0.12, words = "the old harbor was quiet that summer and nobody knew when a boat would leave for the island".split(separator: " ")
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(gray: back, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height) - lower)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.current = nil }

        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rand(_ below: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % below
        }
        func text(_ count: Int, x: Int, y: Int, _ font: NSFont) {
            let line = (0..<count).map { _ in words[rand(words.count)] }.joined(separator: " ")
            line.draw(at: NSPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: NSColor(white: ink, alpha: 1)])
        }
        func box(_ x: Int, _ y: Int, _ width: Int, _ height: Int) {
            context.setFillColor(CGColor(gray: back * 0.9 + ink * 0.1, alpha: 1))
            context.fill(CGRect(x: x, y: y, width: width, height: height))
        }
        var y = 12
        while y < height {
            switch kind {
            case .list:
                text(2, x: 20, y: y + 14, .systemFont(ofSize: 24))
                text(1, x: width - 130, y: y + 14, .systemFont(ofSize: 24))
                box(0, y + 62, width, 2)
                y += 64
            case .chat:
                let mine = rand(2) * (width - 330), lines = 1 + rand(3)
                box(mine + 10, y, 310, lines * 32 + 24)
                for line in 0..<lines { text(2 + rand(2), x: mine + 26, y: y + 12 + line * 32, .systemFont(ofSize: 24)) }
                y += lines * 32 + 36 + rand(3) * 18
            case .code:
                text(1 + rand(4), x: 20 + rand(4) * 40, y: y, .monospacedSystemFont(ofSize: 20, weight: .regular))
                y += 30
            case .cards:
                // Some are not loaded yet: three times the same gray card.
                for _ in 0..<(rand(3) == 0 ? 3 : 0) {
                    box(16, y, 40, 40)
                    box(70, y + 4, 380, 12)
                    box(70, y + 24, 250, 12)
                    y += 60
                }
                text(2, x: 70, y: y, .boldSystemFont(ofSize: 14))
                text(6, x: 70, y: y + 20, .systemFont(ofSize: 12))
                y += 60
            case .log:
                "\(1000 + y / lineHeight)  worker: queue empty, nothing to do".draw(at: NSPoint(x: 12, y: y), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: NSColor(white: ink, alpha: 1)])
                y += lineHeight
            }
        }
        return context.makeImage()!
    }

    /// Nothing sharp inside, and each is higher than a frame.
    private static func makePhotos(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for (index, y) in stride(from: 0, to: height, by: 700).enumerated() {
            let colors = [CGColor(gray: 0.15, alpha: 1), CGColor(gray: 0.85, alpha: 1)], rect = CGRect(x: 0, y: y, width: width, height: 690)
            context.saveGState()
            context.clip(to: rect)
            context.drawLinearGradient(
                CGGradient(colorsSpace: nil, colors: (index % 2 == 0 ? colors : colors.reversed()) as CFArray, locations: nil)!,
                start: rect.origin, end: CGPoint(x: rect.maxX * 0.7, y: rect.maxY), options: [.drawsAfterEndLocation]
            )
            context.restoreGState()
        }
        return context.makeImage()!
    }

    /// `frame` moved to the right of a column, under a bar, both with something in them.
    private static func cover(_ frame: CGImage?, under header: Int, beside column: Int) -> CGImage? {
        guard let frame else { return nil }
        let height = frame.height
        return draw(frame, width: frame.width + column, x: column) { context in
            for part in [CGRect(x: 0, y: height - header, width: frame.width + column, height: header), CGRect(x: 0, y: 0, width: column, height: height)] where !part.isEmpty {
                context.setFillColor(CGColor(gray: 0.93, alpha: 1))
                context.fill(part)
                context.setFillColor(CGColor(gray: 0.3, alpha: 1))
                for y in stride(from: part.minY + 44, to: part.maxY - 40, by: 58) { context.fill(CGRect(x: 24, y: y, width: 90 + y.truncatingRemainder(dividingBy: 5) * 10, height: 18)) }
            }
        }
    }

    private static func draw(_ frame: CGImage, width: Int? = nil, x: Int = 0, _ more: (CGContext) -> Void) -> CGImage {
        let context = CGContext(
            data: nil, width: width ?? frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(frame, in: CGRect(x: x, y: 0, width: frame.width, height: frame.height))
        more(context)
        return context.makeImage()!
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
