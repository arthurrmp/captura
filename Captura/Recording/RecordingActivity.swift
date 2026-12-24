import AppKit

/// Where the person clicked during a recording. The zoom is made from this
/// afterwards.
///
/// Places go from 0 to 1 over the picture, from the top left. Times are
/// seconds in the file. It holds no path of the pointer, and of the keyboard
/// only until when somebody was typing after a click, never which keys.
struct RecordingActivity: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var start: Double, end: Double
        /// What the pointer covered while the button was down.
        var box: CGRect
        var typed: Double?
    }

    private(set) var items: [Item] = []
    /// The size of what was recorded, in points.
    var points: CGSize

    /// Typing that goes on belongs to the click before it, but not for ever.
    private static let typingPause = 2.2, longestTyping = 10.0

    init(items: [Item] = [], points: CGSize) {
        self.items = items
        self.points = points
    }

    mutating func press(at place: CGPoint, time: Double) {
        items.append(Item(start: time, end: time, box: CGRect(origin: place, size: .zero)))
    }

    /// The button is still down.
    mutating func drag(to place: CGPoint, time: Double) {
        guard let last = items.indices.last else { return }
        let spot = CGPoint(x: min(max(place.x, 0), 1), y: min(max(place.y, 0), 1))
        items[last].box = items[last].box.union(CGRect(origin: spot, size: .zero))
        items[last].end = max(items[last].end, time)
    }

    mutating func type(time: Double) {
        guard let last = items.last, time >= last.end, time - max(last.end, last.typed ?? 0) < Self.typingPause,
              time - last.end <= Self.longestTyping else { return }
        items[items.count - 1].typed = time
    }

    /// What is left when only `range` of the recording stays.
    func cut(to range: ClosedRange<Double>) -> RecordingActivity {
        RecordingActivity(items: items.filter { range.contains($0.start) }.map {
            Item(
                start: $0.start - range.lowerBound, end: min($0.end, range.upperBound) - range.lowerBound, box: $0.box,
                typed: $0.typed.map { min($0, range.upperBound) - range.lowerBound }
            )
        }, points: points)
    }
}

/// Listens to clicks while a recording runs. macOS allows this without asking:
/// it is about the pointer, not about the keyboard.
@MainActor
final class ClickListener {
    private var monitors: [Any] = []
    #if DEBUG
    /// Only for the one test that presses the real button.
    static var isForReal = false
    #else
    static let isForReal = false
    #endif

    init(_ target: CaptureTarget, recorder: ScreenRecorder) {
        let others = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated {
                let clicked = CGWindowID(max(0, NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)))
                if Self.isInVideo(clicked, target) { Self.tell(recorder, event) }
            }
        }
        let own = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated {
                // Captura's bar, card and messages are not in the video.
                let id = CGWindowID(max(event.windowNumber, 0))
                let isInVideo = if case .window(let recorded) = target { recorded == id } else { CaptureService.documentWindows().contains(id) }
                if isInVideo { Self.tell(recorder, event) }
            }
            return event
        }
        monitors = [others, own].compactMap { $0 }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    private static func tell(_ recorder: ScreenRecorder, _ event: NSEvent) {
        guard let place = event.cgEvent?.location else { return }
        recorder.noteClick(at: place, ago: max(0, ProcessInfo.processInfo.systemUptime - event.timestamp))
    }

    private static func isInVideo(_ clicked: CGWindowID, _ target: CaptureTarget) -> Bool {
        func look(_ id: CGWindowID) -> (owner: Int, layer: Int, frame: CGRect)? {
            guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
                  let owner = info[kCGWindowOwnerPID as String] as? Int, let bounds = info[kCGWindowBounds as String],
                  let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary) else { return nil }
            return (owner, info[kCGWindowLayer as String] as? Int ?? 0, frame)
        }
        guard case .window(let id) = target else {
            // Notifications are never in a video, widgets on the desktop are.
            guard let window = look(clicked), window.layer >= 0 else { return true }
            return NSRunningApplication(processIdentifier: pid_t(window.owner))?.bundleIdentifier != "com.apple.notificationcenterui"
        }
        // Another window can be over the recorded one. Its own menus and sheets
        // are windows too.
        guard clicked != id else { return true }
        guard let window = look(clicked), let recorded = look(id), window.owner == recorded.owner else { return false }
        return window.layer > 0 || recorded.frame.insetBy(dx: -2, dy: -2).contains(window.frame)
    }
}
