import AppKit

/// The normal windows on the screen right now, front to back: what a click
/// can pick, and which app an area shows.
struct ScreenWindow {
    let id: CGWindowID
    /// In global coordinates with a top-left origin.
    let frame: CGRect
    let app: String?

    /// Captura's own editor, player and settings count like any other window.
    /// Its bars, cards and overlays do not.
    @MainActor
    static func visible() -> [ScreenWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return visible(in: list, own: ProcessInfo.processInfo.processIdentifier, documents: CaptureService.documentWindows())
    }

    static func visible(in list: [[String: Any]], own: pid_t, documents: Set<CGWindowID>) -> [ScreenWindow] {
        list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  info[kCGWindowLayer as String] as? Int == 0,
                  info[kCGWindowAlpha as String] as? Double ?? 1 > 0,
                  info[kCGWindowOwnerPID as String] as? pid_t != own || documents.contains(id),
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width > 50, frame.height > 50 else { return nil }
            return ScreenWindow(id: id, frame: frame, app: info[kCGWindowOwnerName as String] as? String)
        }
    }

    /// The app that fills more than half of `rect`, or nil: a name must never
    /// be a guess. Looks at a grid of points, which is exact enough.
    static func app(over rect: CGRect, in windows: [ScreenWindow]) -> String? {
        let near = windows.filter { $0.frame.intersects(rect) }, steps = 24
        var points: [String: Int] = [:]
        for row in 0..<steps {
            for column in 0..<steps {
                let point = CGPoint(
                    x: rect.minX + (CGFloat(column) + 0.5) / CGFloat(steps) * rect.width,
                    y: rect.minY + (CGFloat(row) + 0.5) / CGFloat(steps) * rect.height
                )
                if let app = near.first(where: { $0.frame.contains(point) })?.app { points[app, default: 0] += 1 }
            }
        }
        return points.first { $0.value > steps * steps / 2 }?.key
    }

    @MainActor
    static func app(over region: SelectedRegion, in windows: [ScreenWindow]? = nil) -> String? {
        app(over: CGRect(
            x: region.cocoaRect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - region.cocoaRect.maxY,
            width: region.cocoaRect.width, height: region.cocoaRect.height
        ), in: windows ?? visible())
    }
}
