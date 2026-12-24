import Accelerate
import AppKit
import ScreenCaptureKit
import SwiftUI

// MARK: - Stitcher (pure, testable)

/// Incrementally stitches frames of a scrolling region into one tall image.
///
/// Matching works on per-row "signatures": each frame is downsampled to
/// `buckets` grayscale columns at full row resolution. For a downward scroll
/// of `d` pixels, `current[y] ≈ previous[y + d]`, so the best `d` minimizes
/// the mean absolute difference over the overlap. Rows belonging to fixed
/// chrome (sticky headers/footers) are detected early, rows that stay
/// identical across scrolled pairs while carrying actual detail, and are
/// excluded from matching and from appended bands so they don't repeat.
struct ScrollStitcher {
    let width: Int
    let height: Int
    private let buckets = 32

    /// Composed bands so far (deep copies, source frames are not retained).
    private(set) var segments: [Segment] = []

    /// A class, so that a piece can be freed for every copy of the stitcher
    /// at once: joining a long page must not need the memory twice.
    final class Segment {
        fileprivate(set) var image: CGImage?
        let offset: Int, height: Int
        fileprivate init(_ image: CGImage, offset: Int) { self.image = image; self.offset = offset; height = image.height }
    }
    private(set) var totalHeight = 0
    private(set) var failStreak = 0

    private var prevSignature: [[Float]]?
    private var lastFrame: CGImage?

    // Frames are buffered until sticky-chrome detection locks, so fixed
    // footers never get baked into the first appended bands.
    private var pending: [(frame: CGImage, d: Int)] = []
    private var locked = false
    private var fixedMask: [Bool]?
    private var equalMask: [Bool]?
    private var candidateMask: [Bool]?
    private var candidateEqualMask: [Bool]?
    private var detectionPairs = 0
    private let detectionPairsNeeded = 2
    private let maxPendingFrames = 6

    /// Reject a match when the mean row difference exceeds this (0–255 scale).
    private let scoreThreshold: Float = 6.0
    /// Very tall captures cost memory by area: about 100 million pixels
    /// (400 MB) is where Macs with 8 GB start to struggle.
    private var maxTotalHeight: Int { min(30_000, 100_000_000 / max(width, 1)) }

    /// Rows of fixed bottom chrome (sticky footers). A trailing run of rows
    /// that stayed equal across scrolled pairs counts only when it contains
    /// detailed fixed rows, otherwise a blank page margin would qualify.
    var bottomSkip: Int {
        guard let equal = equalMask, let strong = fixedMask else { return 0 }
        var run = 0
        var hasDetail = false
        for y in stride(from: height - 1, through: 0, by: -1) {
            if equal[y] {
                run += 1
                if strong[y] { hasDetail = true }
            } else {
                break
            }
        }
        return hasDetail ? run : 0
    }

    var isFull: Bool { totalHeight >= maxTotalHeight }

    /// Height including buffered frames, for live UI feedback.
    var estimatedHeight: Int {
        guard !pending.isEmpty else { return totalHeight }
        return totalHeight + height + pending.dropFirst().reduce(0) { $0 + $1.d }
    }

    enum AddResult: Equatable {
        case appended(rows: Int)
        case unchanged
        /// Part of what is already there: the page was scrolled back.
        case back(rows: Int)
        case noMatch
        case rejected
    }

    mutating func add(_ frame: CGImage) -> AddResult {
        guard frame.width == width, frame.height == height,
              let signature = Self.signatures(of: frame, buckets: buckets)
        else { return .rejected }

        guard let prev = prevSignature else {
            pending.append((frame, 0))
            prevSignature = signature
            lastFrame = frame
            return .appended(rows: height)
        }

        guard let (d, score) = Self.bestOffset(prev: prev, cur: signature, fixedMask: fixedMask),
              score < scoreThreshold
        else {
            // Turned around, the same search finds a page that went back. The
            // last good frame stays the one to go on from.
            if let (rows, score) = Self.bestOffset(prev: signature, cur: prev, fixedMask: fixedMask), score < scoreThreshold {
                failStreak = 0
                return .back(rows: rows)
            }
            failStreak += 1
            return .noMatch
        }

        if d == 0 {
            failStreak = 0
            return .unchanged
        }

        failStreak = 0

        if locked {
            appendLocked(frame: frame, d: d)
        } else {
            pending.append((frame, d))
            updateFixedDetection(prev: prev, cur: signature, d: d)
            if detectionPairs >= detectionPairsNeeded || pending.count >= maxPendingFrames {
                lock()
            }
        }
        prevSignature = signature
        lastFrame = frame
        return .appended(rows: d)
    }

    /// Locks the fixed-row mask and flushes buffered frames into segments.
    private mutating func lock() {
        fixedMask = candidateMask
        equalMask = candidateEqualMask
        locked = true
        let skip = bottomSkip
        for (index, entry) in pending.enumerated() {
            if index == 0 {
                appendCopy(of: entry.frame, fromRow: 0, rows: height - skip)
            } else if entry.d > 0 {
                let band = min(entry.d, height - skip)
                appendCopy(of: entry.frame, fromRow: height - skip - band, rows: band)
            }
        }
        pending.removeAll()
    }

    /// Appends the new band, skipping fixed bottom chrome so it doesn't
    /// repeat mid-image; the final frame's strip is appended by `finish()`.
    private mutating func appendLocked(frame: CGImage, d: Int) {
        guard totalHeight < maxTotalHeight else { return }
        let skip = bottomSkip
        let band = min(d, height - skip)
        guard band > 0 else { return }
        appendCopy(of: frame, fromRow: height - skip - band, rows: band)
    }

    /// Flushes any buffered frames, appends the fixed bottom strip once, and
    /// composes the final image. The pieces are gone after that.
    mutating func finish() -> CGImage? {
        if !locked { lock() }
        let skip = bottomSkip
        if skip > 0, let frame = lastFrame {
            appendCopy(of: frame, fromRow: height - skip, rows: skip)
        }
        return compose()
    }

    private mutating func appendCopy(of frame: CGImage, fromRow: Int, rows: Int) {
        guard let copy = Self.copyBand(of: frame, fromRow: fromRow, rows: rows) else { return }
        segments.append(Segment(copy, offset: totalHeight))
        totalHeight += rows
    }

    private mutating func updateFixedDetection(prev: [[Float]], cur: [[Float]], d: Int) {
        guard !locked, d >= 8 else { return }

        var strong = [Bool](repeating: false, count: height)
        var equal = [Bool](repeating: false, count: height)
        for y in 0..<height {
            // Fixed = same pixels at the same screen row despite scrolling.
            // "Strong" additionally requires detail, so uniform rows (which
            // match anything) can't establish fixed chrome on their own.
            var sad: Float = 0
            var minV: Float = .greatestFiniteMagnitude
            var maxV: Float = -.greatestFiniteMagnitude
            for b in 0..<buckets {
                sad += abs(cur[y][b] - prev[y][b])
                minV = min(minV, cur[y][b])
                maxV = max(maxV, cur[y][b])
            }
            equal[y] = (sad / Float(buckets)) < 1.0
            strong[y] = equal[y] && (maxV - minV) > 6
        }

        if let candidate = candidateMask {
            for y in 0..<height { strong[y] = strong[y] && candidate[y] }
        }
        if let candidateEqual = candidateEqualMask {
            for y in 0..<height { equal[y] = equal[y] && candidateEqual[y] }
        }
        candidateMask = strong
        candidateEqualMask = equal
        detectionPairs += 1
    }

    /// Scaled-down render of everything stitched so far, for the live preview.
    /// Bounded on both axes, so the cost stays flat as the capture grows. Bands
    /// are drawn at fractional heights and abut exactly, so no seams appear.
    /// Before the fixed-row mask locks nothing is in `segments` yet, so the
    /// latest frame stands in and the preview is never blank mid-scroll.
    func composePreview(maxWidth: Int, maxHeight: Int) -> CGImage? {
        guard width > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        guard !segments.isEmpty, totalHeight > 0 else {
            guard let frame = lastFrame else { return nil }
            return Self.scaledCopy(of: frame, maxWidth: maxWidth, maxHeight: maxHeight)
        }

        let scale = min(
            CGFloat(maxWidth) / CGFloat(width),
            CGFloat(maxHeight) / CGFloat(totalHeight),
            1
        )
        let w = max(1, Int((CGFloat(width) * scale).rounded()))
        let h = max(1, Int((CGFloat(totalHeight) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low

        for segment in segments {
            guard let image = segment.image else { continue }
            let y = CGFloat(totalHeight - segment.offset - segment.height) * scale
            ctx.draw(image, in: CGRect(
                x: 0, y: y,
                width: CGFloat(w),
                height: CGFloat(segment.height) * scale
            ))
        }
        return ctx.makeImage()
    }

    private static func scaledCopy(of image: CGImage, maxWidth: Int, maxHeight: Int) -> CGImage? {
        let scale = min(
            CGFloat(maxWidth) / CGFloat(max(image.width, 1)),
            CGFloat(maxHeight) / CGFloat(max(image.height, 1)),
            1
        )
        let w = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Without an alpha channel, so nothing has to look for see-through
    /// pixels or copy the picture again afterwards.
    private mutating func compose() -> CGImage? {
        guard !segments.isEmpty, totalHeight > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: totalHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        for segment in segments {
            autoreleasepool {
                guard let image = segment.image else { return }
                // offset is top-down; CGContext origin is bottom-left.
                let y = totalHeight - segment.offset - segment.height
                ctx.draw(image, in: CGRect(x: 0, y: y, width: width, height: segment.height))
                segment.image = nil
            }
        }
        segments.removeAll()
        return ctx.makeImage()
    }

    // MARK: Signature math

    /// Downsamples to `buckets` grayscale columns, keeping full row resolution.
    static func signatures(of image: CGImage, buckets: Int) -> [[Float]]? {
        let h = image.height
        guard h > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: buckets, height: h,
            bitsPerComponent: 8, bytesPerRow: buckets,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: buckets, height: h))
        guard let data = ctx.data else { return nil }

        let ptr = data.bindMemory(to: UInt8.self, capacity: buckets * h)
        var rows = [[Float]](repeating: [Float](repeating: 0, count: buckets), count: h)
        for y in 0..<h {
            // Bitmap memory row 0 is the top scanline, already top-down,
            // matching CGImage row order.
            let src = y * buckets
            for b in 0..<buckets {
                rows[y][b] = Float(ptr[src + b])
            }
        }
        return rows
    }

    /// Finds the downward scroll `d` (in rows) that best aligns `cur` onto
    /// `prev`, coarse-to-fine. Returns nil when no candidate exists.
    static func bestOffset(prev: [[Float]], cur: [[Float]], fixedMask: [Bool]? = nil) -> (d: Int, score: Float)? {
        let h = min(prev.count, cur.count)
        guard h > 40, let buckets = prev.first?.count else { return nil }
        let maxD = Int(Double(h) * 0.85)
        let minOverlap = max(24, Int(Double(h) * 0.12))

        let before = prev.flatMap { $0 }, now = cur.flatMap { $0 }
        let difference = UnsafeMutablePointer<Float>.allocate(capacity: buckets)
        defer { difference.deallocate() }

        func score(d: Int, step: Int) -> Float {
            before.withUnsafeBufferPointer { a in now.withUnsafeBufferPointer { b in score(a.baseAddress!, b.baseAddress!, d: d, step: step) } }
        }
        func score(_ before: UnsafePointer<Float>, _ now: UnsafePointer<Float>, d: Int, step: Int) -> Float {
            var total: Float = 0
            var counted = 0
            var y = 0
            while y + d < h {
                if let mask = fixedMask, y < mask.count, y + d < mask.count, mask[y] || mask[y + d] {
                    y += step
                    continue
                }
                var sad: Float = 0
                vDSP_vsub(before + (y + d) * buckets, 1, now + y * buckets, 1, difference, 1, vDSP_Length(buckets))
                vDSP_svemg(difference, 1, &sad, vDSP_Length(buckets))
                // Cap each row's contribution: undetected fixed chrome
                // (sticky headers/footers) is a minority of rows and must not
                // sink an otherwise perfect alignment.
                total += min(sad / Float(buckets), 24)
                counted += 1
                y += step
            }
            guard counted * step >= minOverlap else { return .greatestFiniteMagnitude }
            return total / Float(counted)
        }

        // Every candidate offset is evaluated with sparse row sampling first.
        // Sampling can alias against periodic content (text line heights,
        // stripes), producing spurious zero scores at nearby offsets, so all
        // near-tied candidates are re-scored over every overlap row and the
        // best confirmed one wins.
        var sampled = [Float](repeating: .greatestFiniteMagnitude, count: maxD + 1)
        var bestSampled = Float.greatestFiniteMagnitude
        for d in 0...maxD {
            sampled[d] = score(d: d, step: 3)
            bestSampled = min(bestSampled, sampled[d])
        }
        guard bestSampled.isFinite else { return nil }

        var bestD = -1
        var bestConfirmed = Float.greatestFiniteMagnitude
        var candidates = 0
        for d in 0...maxD where sampled[d] <= bestSampled + 0.5 {
            candidates += 1
            if candidates > 48 { break }
            let confirmed = score(d: d, step: 1)
            if confirmed < bestConfirmed {
                bestConfirmed = confirmed
                bestD = d
            }
        }
        guard bestD >= 0, bestConfirmed.isFinite else { return nil }
        return (bestD, bestConfirmed)
    }

    /// Deep-copies `rows` rows starting at top-down row `fromRow` so the
    /// (large) source frame isn't retained by the crop.
    static func copyBand(of image: CGImage, fromRow: Int, rows: Int) -> CGImage? {
        guard rows > 0, fromRow >= 0, fromRow + rows <= image.height else { return nil }
        guard let cropped = image.cropping(to: CGRect(x: 0, y: fromRow, width: image.width, height: rows)),
              let ctx = CGContext(
                  data: nil, width: image.width, height: rows,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: ImageEncoder.sRGB,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: image.width, height: rows))
        return ctx.makeImage()
    }
}

// MARK: - Controller

/// Runs a scrolling capture session: the user picks a region, scrolls the
/// content underneath while frames are captured and stitched live, then
/// clicks Done (or the region border's chrome) to get one tall capture.
@MainActor
final class ScrollCaptureController {
    private(set) static var active: ScrollCaptureController?
    /// The app under the area, read when it was chosen: for the file name.
    private(set) static var source: String?

    private let region: SelectedRegion
    private let completion: (NSImage?) -> Void
    private let onStopped: ((NSImage) -> Void)?
    private let model = ScrollCaptureModel()

    private var borderWindow: NSWindow?
    private var controlPanel: NSPanel?
    private var previewPanel: NSPanel?
    private var holdsEscape = false
    /// Where the bar ends. Not read from the panel: it may already have grown.
    private var controlsRight: CGFloat?
    private var timer: Timer?
    private var autoScrollTimer: Timer?
    private var scroller: AutoScroller?
    private var failedPictures = 0
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var stitcher: ScrollStitcher?
    /// The frame that is being joined right now.
    private var joining: Task<(ScrollStitcher, ScrollStitcher.AddResult, CGImage?), Never>?
    private var pixelScale: CGFloat = 2
    private var capturing = false
    private var finished = false

    /// `completion` gets the finished picture, or nil when there is none.
    /// `onStopped` gets what was there when the person stopped with Escape: it
    /// belongs in Recents, and nothing should open. Only one of them is called.
    static func start(
        captureService: CaptureService, onStopped: ((NSImage) -> Void)? = nil, completion: @escaping (NSImage?) -> Void
    ) {
        guard active == nil else { return }
        captureService.selectRegion(afterFlash: false) { regionOrNil in
            // Selection phase is over (chosen or cancelled); the scroll
            // session has its own chrome, the mode picker would only overlap.
            CaptureModePicker.hide()
            guard let region = regionOrNil else {
                completion(nil)
                return
            }
            guard region.rect.width >= 120, region.rect.height >= 150 else {
                HUD.show(icon: "exclamationmark.triangle", "Choose a larger area to scroll")
                completion(nil)
                return
            }
            let controller = ScrollCaptureController(region: region, onStopped: onStopped, completion: completion)
            source = ScreenWindow.app(over: region)
            active = controller
            controller.begin()
        }
    }

    /// Starts directly on a given region (used by the --preview-scroll hook).
    /// `uiOnly` shows the border + control chrome without capturing, so the
    /// UI can be verified without Screen Recording permission.
    static func start(
        region: SelectedRegion, uiOnly: Bool = false, onStopped: ((NSImage) -> Void)? = nil, completion: @escaping (NSImage?) -> Void
    ) {
        guard active == nil else { return }
        let controller = ScrollCaptureController(region: region, onStopped: onStopped, completion: completion)
        active = controller
        if uiOnly {
            controller.showBorder()
            controller.showPreview()
            controller.showControls()
        } else {
            controller.begin()
        }
    }

    private init(region: SelectedRegion, onStopped: ((NSImage) -> Void)?, completion: @escaping (NSImage?) -> Void) {
        self.region = region
        self.onStopped = onStopped
        self.completion = completion
    }

    private func begin() {
        showBorder()
        showPreview()
        showControls()
        takeEscape()

        Task {
            do {
                let content = try await CaptureService.shareableContent()
                // No fallback: region.rect is display-local, another screen
                // would stitch the wrong content.
                guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
                    fail("Display not found")
                    return
                }
                guard !finished else { return }
                // Like a video: a notification in the middle would not match
                // the page, or stay in the picture.
                let filter = CaptureService.filter(display, in: content, video: true, hidesDesktopFiles: false)
                let scale = CGFloat(filter.pointPixelScale)
                let config = CaptureService.screenshotConfiguration()
                config.sourceRect = region.rect
                config.width = Int(region.rect.width * scale)
                config.height = Int(region.rect.height * scale)

                self.filter = filter
                self.config = config
                self.pixelScale = scale
                self.stitcher = ScrollStitcher(width: config.width, height: config.height)

                timer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.captureTick() }
                }
            } catch {
                cancel()
                AppState.current?.captureFailed(error)
            }
        }
    }

    private func captureTick() {
        guard !capturing, !finished, let filter, let config else { return }
        capturing = true
        scroller?.frameStarts()
        Task {
            defer { capturing = false }
            let frame: CGImage
            do { frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) } catch {
                // The display went away, or the permission.
                failedPictures += 1
                guard failedPictures == 10, !finished else { return }
                let isEmpty = !hasContent
                cancel()
                if isEmpty { AppState.current?.captureFailed(error) }
                return
            }
            failedPictures = 0
            await add(frame)
        }
    }

    private func add(_ frame: CGImage) async {
        guard !finished, let current = stitcher else { return }

        // Signature matching is heavy; keep it off the main thread so the
        // user's scrolling stays fluid. The live preview is rendered in the
        // same hop, and only when the frame actually added rows.
        let joining = Task.detached(priority: .userInitiated) { () -> (ScrollStitcher, ScrollStitcher.AddResult, CGImage?) in
            var stitcher = current
            let result = stitcher.add(frame)
            var preview: CGImage?
            if case .appended = result {
                preview = stitcher.composePreview(
                    maxWidth: Self.previewPixelWidth,
                    maxHeight: Self.previewPixelHeight
                )
            }
            return (stitcher, result, preview)
        }
        self.joining = joining
        let (updated, result, preview) = await joining.value

        guard !finished else { return }
        stitcher = updated
        model.capturedPoints = Int(CGFloat(updated.estimatedHeight) / pixelScale)
        if let preview {
            model.preview = NSImage(
                cgImage: preview,
                size: NSSize(width: preview.width, height: preview.height)
            )
        }
        if updated.isFull { return finish(saying: Self.fullMessage) }
        follow(result, isLost: updated.failStreak >= 3)
    }

    /// Says in the bar how it goes, and lets the automatic scrolling go on.
    private func follow(_ result: ScrollStitcher.AddResult, isLost: Bool) {
        guard model.autoScrolling else {
            // The last words of the automatic scrolling stay until the page
            // matches again.
            if isLost, model.line != .stopped { model.line = .lost }
            if result != .noMatch, result != .rejected { model.line = .scroll }
            return
        }
        guard pointerIsInside else { return }
        switch scroller?.frameEnded(result) {
        case .endOfPage: finish(saying: Self.endMessage)
        case .lost:
            stopAutoScroll()
            model.line = .stopped
        case nil:
            model.line = scroller?.isSearching == true ? .goingBack : scroller?.isWaiting == true ? .waiting : .scrolling
        }
    }

    static let fullMessage = "This is as long as one picture can be."
    static let endMessage = "End of the page."
    static let stoppedMessage = "Stopped. The picture is in Recents."

    // MARK: - Auto-scroll (requires Accessibility)

    func toggleAutoScroll() {
        if model.autoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    private func startAutoScroll() {
        guard ScreenPermissions.accessibilityTrusted else {
            ScreenPermissions.requestAccessibility()
            HUD.show(icon: "accessibility", "Allow Accessibility, then press Scroll for me again")
            return
        }
        scroller = AutoScroller(height: region.rect.height)
        model.autoScrolling = true
        model.line = .scrolling
        // Park the pointer inside the region so scroll events land on it.
        warpPointerIntoRegion()
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autoScrollTick() }
        }
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        scroller = nil
        model.autoScrolling = false
        model.line = .scroll
    }

    private var pointerIsInside: Bool { region.cocoaRect.contains(NSEvent.mouseLocation) }

    private func autoScrollTick() {
        guard !finished else {
            stopAutoScroll()
            return
        }
        // Moving the pointer out of the region pauses scrolling, so the
        // Done/Cancel buttons stay reachable; moving back resumes.
        guard pointerIsInside else {
            model.line = .paused
            return
        }
        if model.line == .paused { model.line = .scrolling }
        guard let points = scroller?.tick(), points != 0 else { return }
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-points), wheel2: 0, wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func warpPointerIntoRegion() {
        let cocoa = region.cocoaRect
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: cocoa.midX, y: primaryMaxY - cocoa.midY))
    }

    // MARK: - Ending

    /// More than the first frame: something a person would miss.
    private var hasContent: Bool { stitcher.map { $0.estimatedHeight > $0.height } ?? false }

    /// Done. `message` says why, when nobody pressed Done.
    func finish(saying message: String? = nil) {
        end { [completion] picture in
            completion(picture)
            if let message { HUD.show(icon: "arrow.up.and.down.text.horizontal", message, duration: 3.5) }
        }
    }

    /// Escape, or the cross. One key must not throw minutes of scrolling away,
    /// so what is there goes to Recents.
    func cancel() {
        guard hasContent, let onStopped else {
            stitcher = nil
            return end(completion)
        }
        end { [completion] picture in
            guard let picture else { return completion(nil) }
            onStopped(picture)
            HUD.show(icon: "clock.arrow.circlepath", Self.stoppedMessage, duration: 3)
        }
    }

    private func end(_ then: @escaping (NSImage?) -> Void) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        stopAutoScroll()
        tearDownUI()
        guard let current = stitcher else {
            Self.active = nil
            return then(nil)
        }
        stitcher = nil

        Task { [joining] in
            // It reads the same pieces that are freed below.
            _ = await joining?.value
            let composed = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                var stitcher = current
                // Already in its final form, so this gives the same picture back.
                return stitcher.finish().map(ImageEncoder.normalized)
            }.value
            Self.active = nil
            then(composed.map {
                NSImage(cgImage: $0, size: NSSize(width: CGFloat($0.width) / pixelScale, height: CGFloat($0.height) / pixelScale))
            })
        }
    }

    private func fail(_ message: String) {
        HUD.show(icon: "exclamationmark.triangle", message)
        cancel()
    }

    // MARK: UI

    private func showBorder() {
        let frame = region.cocoaRect.insetBy(dx: -7, dy: -7)
        let window = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ScrollBorderView())
        window.orderFrontRegardless()
        borderWindow = window
    }

    // Preview render budget, in pixels. Capping both axes keeps the per-tick
    // cost flat no matter how tall the capture grows.
    nonisolated private static let previewPixelWidth = 340
    nonisolated private static let previewPixelHeight = 1400

    fileprivate static let shadowRoom: CGFloat = 10
    /// Taller glass has a wider shadow. This panel lets clicks through, so its
    /// room may lie over the page.
    fileprivate static let previewShadowRoom: CGFloat = 44

    /// Live preview of the stitched image, parked beside the region (right when
    /// there is room, left otherwise) so it never covers the content being
    /// scrolled. Click-through: the region and the control panel stay usable.
    private func showPreview() {
        let regionRect = region.cocoaRect
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? regionRect.insetBy(dx: -200, dy: -200)

        let imageWidth: CGFloat = 172
        // With its edges and the line of text, as tall as the frame.
        let imageHeight = min(max(regionRect.height - 38, 240), 560)
        let view = ScrollPreviewPanel(model: model, imageWidth: imageWidth, imageHeight: imageHeight)
        let hosting = NSHostingView(rootView: view)
        hosting.setFrameSize(hosting.fittingSize)
        // What can be seen, without the room for the shadow.
        let room = Self.previewShadowRoom
        let size = NSSize(width: hosting.frame.width - 2 * room, height: hosting.frame.height - 2 * room)

        let panel = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting

        var origin = NSPoint(
            x: regionRect.maxX + 20,
            y: regionRect.midY - size.height / 2
        )
        if origin.x + size.width > bounds.maxX - 8 {
            origin.x = regionRect.minX - size.width - 20
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        origin.y = max(bounds.minY + 8, min(origin.y, bounds.maxY - size.height - 8))
        panel.setFrameOrigin(NSPoint(x: origin.x - room, y: origin.y - room))
        panel.orderFrontRegardless()
        previewPanel = panel
    }

    private func showControls() {
        let view = ScrollControlPanel(
            model: model,
            onToggleAuto: { [weak self] in self?.toggleAutoScroll() },
            onDone: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.cancel() },
            // Not from inside the layout pass that reported the size.
            onResize: { [weak self] size in DispatchQueue.main.async { self?.placeControls(size) } }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        hosting.setFrameSize(hosting.fittingSize)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting

        controlPanel = panel
        placeControls(hosting.fittingSize)
        panel.orderFrontRegardless()
    }

    /// Below the region when there's room, above it otherwise; clamped to the
    /// screen that hosts the region. The words change later; Done stays where
    /// it is.
    private func placeControls(_ size: CGSize) {
        guard let panel = controlPanel, size.width > 1, size.height > 1 else { return }
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? region.cocoaRect.insetBy(dx: -100, dy: -100)
        let right = controlsRight ?? region.cocoaRect.midX + size.width / 2
        var origin = NSPoint(
            x: right - size.width,
            y: region.cocoaRect.minY - size.height - 20 + Self.shadowRoom
        )
        if origin.y < bounds.minY + 8 {
            origin.y = region.cocoaRect.maxY + 20 - Self.shadowRoom
        }
        if origin.y + size.height > bounds.maxY - 8 {
            origin.y = region.cocoaRect.minY + 16
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        if controlsRight == nil { controlsRight = origin.x + size.width }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    /// Escape stops the session like every other capture. The person is in
    /// another app while scrolling, so the key is taken from there.
    private func takeEscape() {
        holdsEscape = true
        EscapeKey.take { [weak self] in self?.cancel() }
    }

    #if DEBUG
    /// A session with made-up pictures, for the gallery. Escape is only taken
    /// when asked: it belongs to the person at this Mac.
    func testAdd(_ frame: CGImage) async {
        if stitcher == nil { stitcher = ScrollStitcher(width: frame.width, height: frame.height) }
        await add(frame)
    }
    func testEscape() { takeEscape() }
    func testLine(_ index: Int) -> String? {
        guard ScrollCaptureModel.Line.allCases.indices.contains(index) else { return nil }
        model.line = ScrollCaptureModel.Line.allCases[index]
        model.autoScrolling = [.scrolling, .paused, .waiting, .goingBack].contains(model.line)
        return "\(model.line)"
    }
    #endif

    private func tearDownUI() {
        if holdsEscape { EscapeKey.release() }
        holdsEscape = false
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlPanel?.orderOut(nil)
        controlPanel = nil
        previewPanel?.orderOut(nil)
        previewPanel = nil
    }
}

@MainActor
private final class ScrollCaptureModel: ObservableObject {
    @Published var capturedPoints = 0
    @Published var line = Line.scroll
    @Published var autoScrolling = false
    @Published var preview: NSImage?

    /// The one line of words in the bar.
    enum Line: String, CaseIterable {
        case scroll = "Scroll down the page"
        case scrolling = "Scrolling, move the pointer away to pause"
        case paused = "Paused, move the pointer back to go on"
        case waiting = "Waiting for the page"
        case goingBack = "Lost the page, going back a little"
        case lost = "Lost the page, scroll back a little"
        case stopped = "The page stopped matching here. Everything above is saved."

        var isWarning: Bool { [.goingBack, .lost, .stopped].contains(self) }
    }
}

private struct ScrollBorderView: View {
    var body: some View {
        AreaFrame()
    }
}

private struct ScrollPreviewPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let imageWidth: CGFloat
    let imageHeight: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: Design.Radius.panel - 6, style: .continuous)
                    .fill(.white.opacity(0.07))

                if let preview = model.preview {
                    // Scaled to fit, so the whole capture stays visible and
                    // shrinks as it grows; bottom-anchored, so newly stitched
                    // rows arrive where the eye already is.
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .clipShape(.rect(cornerRadius: Design.Radius.panel - 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Design.Radius.panel - 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(4)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.up.and.down.text.horizontal")
                            .font(.system(size: 18, weight: .light))
                        Text("Your page grows\nhere as you scroll")
                            .font(.system(size: 12, weight: .medium))
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(width: imageWidth, height: imageHeight)
            .animation(Design.reducesMotion ? nil : .easeOut(duration: 0.18), value: model.capturedPoints)

            Text(model.capturedPoints == 0 ? "Nothing yet" : "\(model.capturedPoints) points tall")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding([.horizontal, .top], 6)
        .padding(.bottom, 9)
        .floatingPanel()
        // Room for the shadow of the glass, or the panel cuts it square.
        .padding(ScrollCaptureController.previewShadowRoom)
        .fixedSize()
    }
}

private struct ScrollControlPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let onToggleAuto: () -> Void
    let onDone: () -> Void
    let onCancel: () -> Void
    let onResize: (CGSize) -> Void

    var body: some View {
        HStack(spacing: 10) {
            BarIcon(icon: "xmark", label: "Cancel", keys: "Esc", action: onCancel)
            HStack(spacing: 7) {
                if model.line.isWarning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white)
                }
                Text(model.line.rawValue)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.trailing, 6)

            Button(action: onToggleAuto) {
                Label(model.autoScrolling ? "Pause" : "Scroll for me", systemImage: model.autoScrolling ? "pause.fill" : "arrow.down")
            }
            .buttonStyle(.ink(.plain, height: Bar.control))
            .hint(model.autoScrolling ? "Pause" : ScreenPermissions.accessibilityTrusted ? "Captura scrolls the page for you" : "Captura scrolls the page for you. macOS asks for Accessibility first")

            Button("Done", action: onDone)
                .buttonStyle(.ink(.filled, height: Bar.control))
                .hint("Finish the picture")
        }
        .padding(Bar.padding)
        .floatingBar()
        // Room for the shadow of the glass, or the panel cuts it square.
        .padding(ScrollCaptureController.shadowRoom)
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size) { onResize($0) }
    }
}
