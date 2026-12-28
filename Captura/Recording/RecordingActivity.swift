import AppKit

/// Where the person clicked during a recording, and the way of the pointer. The
/// zoom is made from this afterwards.
///
/// Places go from 0 to 1 over the picture, from the top left. Times are
/// seconds in the file. It stays on this Mac, for as long as the recording is in
/// Recents. Of the keyboard it holds only until when somebody was typing after a
/// click, and shortcuts when somebody asked for them (`PressedKeys`), never a text.
struct RecordingActivity: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var start: Double, end: Double
        /// What the pointer covered while the button was down.
        var box: CGRect
        var typed: Double?
    }

    /// The pointer was here.
    struct Spot: Equatable, Sendable { var time: Double, place: CGPoint }

    private(set) var items: [Item] = []
    /// In order. Empty in older recordings. Between two spots it went straight.
    private(set) var path: [Spot] = []
    /// Shortcuts, in order.
    private(set) var keys: [PressedKeys.Press] = []
    /// The size of what was recorded, in points.
    var points: CGSize

    /// Typing that goes on belongs to the click before it, but not for ever.
    private static let typingPause = 2.2, longestTyping = 10.0

    init(items: [Item] = [], path: [Spot] = [], keys: [PressedKeys.Press] = [], points: CGSize) {
        self.items = items
        self.path = path
        self.keys = keys
        self.points = points
    }

    /// Asked again and again; only what is new is kept. Outside of the picture it
    /// stands where it left.
    mutating func move(to place: CGPoint, time: Double) {
        guard CGRect(x: 0, y: 0, width: 1, height: 1).insetBy(dx: -0.01, dy: -0.01).contains(place) else { return }
        let place = CGPoint(x: min(max(place.x, 0), 1), y: min(max(place.y, 0), 1))
        if let last = path.last {
            guard hypot(place.x - last.place.x, place.y - last.place.y) > 0.002, time > last.time else { return }
            // It stood still, or was away, until just now.
            if time - last.time > 0.1 { path.append(Spot(time: time - 1.0 / 30, place: last.place)) }
        }
        path.append(Spot(time: time, place: place))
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

    mutating func press(_ name: String, time: Double) { keys.append(PressedKeys.Press(time: time, keys: name)) }

    /// What is left when only `range` of the recording stays.
    func cut(to range: ClosedRange<Double>) -> RecordingActivity {
        RecordingActivity(items: items.filter { range.contains($0.start) }.map {
            Item(
                start: $0.start - range.lowerBound, end: min($0.end, range.upperBound) - range.lowerBound, box: $0.box,
                typed: $0.typed.map { min($0, range.upperBound) - range.lowerBound }
            )
        }, path: (path.last { $0.time < range.lowerBound }.map { [Spot(time: 0, place: $0.place)] } ?? []) + path.filter { range.contains($0.time) }.map {
            Spot(time: $0.time - range.lowerBound, place: $0.place)
        }, keys: keys.filter { range.contains($0.time) }.map { PressedKeys.Press(time: $0.time - range.lowerBound, keys: $0.keys) }, points: points)
    }

    /// As it is in a video where parts are cut out or faster.
    func timed(_ time: VideoTime) -> RecordingActivity {
        guard !time.isPlain else { return self }
        // Where the pointer was when a cut begins, and where it is when it ends:
        // both are the same moment in the video.
        var spots: [Spot] = [], edges = time.gaps.flatMap { [$0.lowerBound, $0.upperBound] }[...]
        for (index, spot) in path.enumerated() {
            while let edge = edges.first, edge <= spot.time {
                edges.removeFirst()
                let before = index > 0 ? path[index - 1] : spot, length = spot.time - before.time, share = length > 0 ? (edge - before.time) / length : 1
                spots.append(Spot(time: time.clock(edge), place: CGPoint(
                    x: before.place.x + (spot.place.x - before.place.x) * share, y: before.place.y + (spot.place.y - before.place.y) * share
                )))
            }
            if !time.skips(spot.time) { spots.append(Spot(time: time.clock(spot.time), place: spot.place)) }
        }
        return RecordingActivity(items: items.filter { !time.skips($0.start) }.map { item in
            Item(start: time.clock(item.start), end: time.clock(item.end), box: item.box, typed: item.typed.map(time.clock))
        }, path: spots, points: points)
    }
}

extension RecordingActivity {
    private enum Key: String, CodingKey { case items, path, keys, points }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        items = try values.decode([Item].self, forKey: .items)
        points = try values.decode(CGSize.self, forKey: .points)
        path = try values.decodeIfPresent(Data.self, forKey: .path).map(Self.spots) ?? []
        keys = try values.decodeIfPresent([PressedKeys.Press].self, forKey: .keys) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(items, forKey: .items)
        try values.encode(points, forKey: .points)
        if !path.isEmpty { try values.encode(Self.packed(path), forKey: .path) }
        if !keys.isEmpty { try values.encode(keys, forKey: .keys) }
    }

    /// Eight bytes for each spot, because an hour has many of them: thousandths of
    /// a second, and the place.
    private static func packed(_ path: [Spot]) -> Data {
        var data = Data(capacity: path.count * 8)
        for spot in path {
            withUnsafeBytes(of: UInt32(min(max(spot.time, 0) * 1000, 4e9)).littleEndian) { data.append(contentsOf: $0) }
            for value in [spot.place.x, spot.place.y] { withUnsafeBytes(of: UInt16((min(max(value, 0), 1) * 65535).rounded()).littleEndian) { data.append(contentsOf: $0) } }
        }
        return data
    }

    private static func spots(_ data: Data) -> [Spot] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - 7, by: 8).map { at in
            func number(_ from: Int, _ count: Int) -> Double { Double((0..<count).reduce(UInt32(0)) { $0 | UInt32(bytes[at + from + $1]) << (8 * UInt32($1)) }) }
            return Spot(time: number(0, 4) / 1000, place: CGPoint(x: number(4, 2) / 65535, y: number(6, 2) / 65535))
        }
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
