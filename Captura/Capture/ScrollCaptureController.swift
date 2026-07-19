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
    private(set) var segments: [(image: CGImage, offset: Int)] = []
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
    private let maxTotalHeight = 30_000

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
    /// composes the final image.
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
        segments.append((copy, totalHeight))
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
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low

        for (image, offset) in segments {
            let y = CGFloat(totalHeight - offset - image.height) * scale
            ctx.draw(image, in: CGRect(
                x: 0, y: y,
                width: CGFloat(w),
                height: CGFloat(image.height) * scale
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
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    func compose() -> CGImage? {
        guard !segments.isEmpty, totalHeight > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: totalHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        for (image, offset) in segments {
            // offset is top-down; CGContext origin is bottom-left.
            let y = totalHeight - offset - image.height
            ctx.draw(image, in: CGRect(x: 0, y: y, width: image.width, height: image.height))
        }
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

        func score(d: Int, step: Int) -> Float {
            var total: Float = 0
            var counted = 0
            var y = 0
            while y + d < h {
                if let mask = fixedMask, y < mask.count, y + d < mask.count, mask[y] || mask[y + d] {
                    y += step
                    continue
                }
                var sad: Float = 0
                for b in 0..<buckets {
                    sad += abs(cur[y][b] - prev[y + d][b])
                }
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
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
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

    private let region: SelectedRegion
    private let completion: (NSImage?) -> Void
    private let model = ScrollCaptureModel()

    private var borderWindow: NSWindow?
    private var controlPanel: NSPanel?
    private var previewPanel: NSPanel?
    private var escapeMonitors: [Any] = []
    private var timer: Timer?
    private var autoScrollTimer: Timer?
    private var unchangedStreak = 0
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var stitcher: ScrollStitcher?
    private var pixelScale: CGFloat = 2
    private var capturing = false
    private var finished = false

    static func start(captureService: CaptureService, completion: @escaping (NSImage?) -> Void) {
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
                HUD.show(icon: "exclamationmark.triangle", "Select a larger region for scrolling capture")
                completion(nil)
                return
            }
            let controller = ScrollCaptureController(region: region, completion: completion)
            active = controller
            controller.begin()
        }
    }

    /// Starts directly on a given region (used by the --preview-scroll hook).
    /// `uiOnly` shows the border + control chrome without capturing, so the
    /// UI can be verified without Screen Recording permission.
    static func start(region: SelectedRegion, uiOnly: Bool = false, completion: @escaping (NSImage?) -> Void) {
        guard active == nil else { return }
        let controller = ScrollCaptureController(region: region, completion: completion)
        active = controller
        if uiOnly {
            controller.showBorder()
            controller.showPreview()
            controller.showControls()
        } else {
            controller.begin()
        }
    }

    private init(region: SelectedRegion, completion: @escaping (NSImage?) -> Void) {
        self.region = region
        self.completion = completion
    }

    private func begin() {
        showBorder()
        showPreview()
        showControls()

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                // No fallback: region.rect is display-local, another screen
                // would stitch the wrong content.
                guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
                    fail("Display not found")
                    return
                }
                let filter = SCContentFilter(
                    display: display,
                    excludingApplications: CaptureService.ownApplications(in: content),
                    exceptingWindows: []
                )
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
                    Task { @MainActor in self?.captureTick() }
                }
            } catch {
                fail("Capture failed")
            }
        }
    }

    private func captureTick() {
        guard !capturing, !finished, let filter, let config else { return }
        capturing = true
        Task {
            defer { capturing = false }
            guard let frame = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return }
            guard !finished, let current = self.stitcher else { return }

            // Signature matching is heavy; keep it off the main thread so the
            // user's scrolling stays fluid. The live preview is rendered in the
            // same hop, and only when the frame actually added rows.
            let (updated, result, preview) = await Task.detached(priority: .userInitiated) { () -> (ScrollStitcher, ScrollStitcher.AddResult, CGImage?) in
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
            }.value

            guard !finished else { return }
            self.stitcher = updated
            model.capturedPoints = Int(CGFloat(updated.estimatedHeight) / pixelScale)
            model.lostSync = updated.failStreak >= 3
            if let preview {
                model.preview = NSImage(
                    cgImage: preview,
                    size: NSSize(width: preview.width, height: preview.height)
                )
            }
            if updated.isFull {
                finish()
                return
            }

            // Auto-scroll ends itself when the page stops producing new
            // content (three unchanged frames = bottom reached).
            if model.autoScrolling {
                if case .appended = result {
                    unchangedStreak = 0
                } else if result == .unchanged {
                    unchangedStreak += 1
                    if unchangedStreak >= 3 {
                        finish()
                    }
                }
            }
        }
    }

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
            HUD.show(icon: "accessibility", "Grant Accessibility to auto-scroll, then press Auto again")
            return
        }
        unchangedStreak = 0
        model.autoScrolling = true
        // Park the pointer inside the region so scroll events land on it.
        warpPointerIntoRegion()
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autoScrollTick() }
        }
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        model.autoScrolling = false
    }

    private func autoScrollTick() {
        guard !finished else {
            stopAutoScroll()
            return
        }
        // Moving the pointer out of the region pauses scrolling, so the
        // Done/Cancel buttons stay reachable; moving back resumes.
        guard region.cocoaRect.contains(NSEvent.mouseLocation) else { return }
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -64, wheel2: 0, wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func warpPointerIntoRegion() {
        let cocoa = region.cocoaRect
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: cocoa.midX, y: primaryMaxY - cocoa.midY))
    }

    func finish() {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        stopAutoScroll()
        tearDownUI()

        Task {
            let composed: CGImage?
            if let current = self.stitcher {
                self.stitcher = nil
                composed = await Task.detached(priority: .userInitiated) {
                    var stitcher = current
                    return stitcher.finish()
                }.value
            } else {
                composed = nil
            }
            Self.active = nil
            guard let composed else {
                completion(nil)
                return
            }
            let size = NSSize(
                width: CGFloat(composed.width) / pixelScale,
                height: CGFloat(composed.height) / pixelScale
            )
            completion(NSImage(cgImage: composed, size: size))
        }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        stopAutoScroll()
        tearDownUI()
        stitcher = nil
        Self.active = nil
        completion(nil)
    }

    private func fail(_ message: String) {
        HUD.show(icon: "exclamationmark.triangle", message)
        cancel()
    }

    // MARK: UI

    private func showBorder() {
        let frame = region.cocoaRect.insetBy(dx: -3, dy: -3)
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
    private static let previewPixelWidth = 340
    private static let previewPixelHeight = 1400

    /// Live preview of the stitched image, parked beside the region (right when
    /// there is room, left otherwise) so it never covers the content being
    /// scrolled. Click-through: the region and the control panel stay usable.
    private func showPreview() {
        let regionRect = region.cocoaRect
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? regionRect.insetBy(dx: -200, dy: -200)

        let imageWidth: CGFloat = 172
        let imageHeight = min(max(regionRect.height, 240), 560)
        let view = ScrollPreviewPanel(model: model, imageWidth: imageWidth, imageHeight: imageHeight)
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        hosting.setFrameSize(size)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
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
            x: regionRect.maxX + 14,
            y: regionRect.midY - size.height / 2
        )
        if origin.x + size.width > bounds.maxX - 8 {
            origin.x = regionRect.minX - size.width - 14
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        origin.y = max(bounds.minY + 8, min(origin.y, bounds.maxY - size.height - 8))
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        previewPanel = panel
    }

    private func showControls() {
        let view = ScrollControlPanel(
            model: model,
            onToggleAuto: { [weak self] in self?.toggleAutoScroll() },
            onDone: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.cancel() }
        )
        let hosting = NSHostingView(rootView: view)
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

        // Below the region when there's room, above it otherwise; clamped to
        // the screen that hosts the region.
        let size = hosting.fittingSize
        let screen = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? region.cocoaRect.insetBy(dx: -100, dy: -100)
        var origin = NSPoint(
            x: region.cocoaRect.midX - size.width / 2,
            y: region.cocoaRect.minY - size.height - 14
        )
        if origin.y < bounds.minY + 8 {
            origin.y = region.cocoaRect.maxY + 14
        }
        if origin.y + size.height > bounds.maxY - 8 {
            origin.y = region.cocoaRect.minY + 16
        }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8))
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        controlPanel = panel
        installEscapeMonitors()
    }

    /// Esc cancels the session like every other capture overlay. The user is
    /// typing into ANOTHER app while scrolling, so a local monitor alone
    /// never sees the key; the global one covers that whenever Accessibility
    /// is granted (the same permission auto-scroll uses). The Cancel button
    /// remains the fallback without it.
    private func installEscapeMonitors() {
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.cancel()
            return nil
        }) {
            escapeMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in self?.cancel() }
        }) {
            escapeMonitors.append(global)
        }
    }

    private func tearDownUI() {
        for monitor in escapeMonitors {
            NSEvent.removeMonitor(monitor)
        }
        escapeMonitors.removeAll()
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
    @Published var lostSync = false
    @Published var autoScrolling = false
    @Published var preview: NSImage?
}

private struct ScrollBorderView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .strokeBorder(Color.accentColor, lineWidth: 2.5)
            .padding(0.5)
    }
}

private struct ScrollPreviewPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let imageWidth: CGFloat
    let imageHeight: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.black.opacity(0.16))

                if let preview = model.preview {
                    // Scaled to fit, so the whole capture stays visible and
                    // shrinks as it grows; bottom-anchored, so newly stitched
                    // rows arrive where the eye already is.
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(4)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.up.and.down.text.horizontal")
                            .font(.system(size: 18, weight: .light))
                        Text("Preview builds\nas you scroll")
                            .font(.system(size: 11))
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: imageWidth, height: imageHeight)
            .animation(.easeOut(duration: 0.18), value: model.capturedPoints)

            Text("\(model.capturedPoints) pt")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        )
        .fixedSize()
    }
}

private struct ScrollControlPanel: View {
    @ObservedObject var model: ScrollCaptureModel
    let onToggleAuto: () -> Void
    let onDone: () -> Void
    let onCancel: () -> Void

    private var hint: String {
        if model.lostSync { return "Lost track, scroll back a little" }
        if model.autoScrolling { return "Auto-scrolling\u{2026} pointer away pauses" }
        return "Scroll down through the content"
    }

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: model.lostSync ? "exclamationmark.triangle.fill" : "arrow.down.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(model.lostSync ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
                Text(hint)
                    .font(.system(size: 12.5, weight: .medium))
            }

            Text("\(model.capturedPoints) pt")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button(action: onToggleAuto) {
                    HStack(spacing: 5) {
                        Image(systemName: model.autoScrolling ? "pause.fill" : "play.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("Auto")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 24)
                    .background(Capsule().fill(model.autoScrolling ? AnyShapeStyle(Color.accentColor.opacity(0.85)) : AnyShapeStyle(.white.opacity(0.12))))
                    .foregroundStyle(model.autoScrolling ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                }
                .buttonStyle(.plain)
                .help("Auto-scroll the content (needs Accessibility)")

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("Cancel")

                Button(action: onDone) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                        Text("Done")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help("Finish and open in the editor")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .fixedSize()
    }
}
