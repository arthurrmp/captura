import AppKit
import AVFoundation
import SwiftUI

/// The zoom, the cut, the crop and marks on a recording, with the tools of the
/// picture editor. The film plays under the canvas; covers and highlights are painted
/// into it, so that people see the real result, and the canvas draws the other
/// marks. For the zoom all of the canvas comes closer: people can go on drawing.
@MainActor
final class RecordingEditor: ObservableObject {
    let state = EditorState()
    let canvas: EditorCanvasView
    let tools: EditorTools
    /// Seconds. All times count from the start of the film, also when that is cut
    /// off.
    let length: Double
    /// The time that stays. Nil: all of it.
    @Published private(set) var cut: ClosedRange<Double>?
    /// The same, while somebody pulls its ends: then all of the film is shown.
    @Published private(set) var cutting: ClosedRange<Double>?
    /// What the line shows, and what is played.
    var span: ClosedRange<Double> { cutting != nil ? 0...length : cut ?? 0...length }

    /// The moment shown.
    @Published private(set) var now: Double
    @Published private(set) var isPlaying = false
    /// When the mark somebody works on is there. Nil without one.
    @Published private(set) var lit: ClosedRange<Double>?
    /// The times of the other marks. Not of covers that are always there.
    @Published private(set) var others: [Span] = []
    struct Span: Equatable { var id: UUID, range: ClosedRange<Double>, color: NSColor }
    /// Of the mark somebody works on.
    @Published private(set) var litColor = NSColor.white

    /// Closer where somebody clicked, and how close.
    @Published private(set) var zooms: Bool
    @Published private(set) var closer: Double
    /// In words, when there is nothing to zoom in on.
    @Published private(set) var whyNoZoom: String?
    /// Older recordings do not know their clicks.
    var knowsClicks: Bool { entry.knowsClicks }
    /// With the zoom, also while it is off.
    private var camera = ZoomCamera()
    private var finding: Task<Void, Never>?
    /// As close as this video allows, as it is cropped now.
    @Published private(set) var closest = ZoomCamera.choices.upperBound
    /// The view goes from one place to another, without the time.
    private var change: (from: CGRect, start: CFTimeInterval)?
    private var link: CADisplayLink?

    /// After every change, to be remembered.
    var onChange: ((VideoLook) -> Void)?
    /// Somebody has nothing more to do here.
    var onDone: (() -> Void)?

    private let entry: ZoomStore.Entry
    private let track: CMPersistentTrackID
    let player: AVPlayer
    private var focus: [Annotation] = []
    private var known: Set<UUID> = []
    private var shownInFilm: [VideoEdits.Mark]?
    private var observers: [Any] = []
    private var lateChange: DispatchWorkItem?

    /// One picture of the finished video.
    private static let step = VideoPlan.Time.step
    /// How long a new mark stays, and the shortest it can be made.
    static let usual = 4.0, shortest = 0.5

    init(_ entry: ZoomStore.Entry, _ look: VideoLook, track: CMPersistentTrackID, player: AVPlayer, preferences: Preferences) {
        let edits = look.edits
        self.entry = entry
        zooms = look.zooms
        cut = edits.cut
        // A zoom of an older Captura always went this close.
        closer = look.closer ?? (look.zooms ? ZoomCamera.usual : preferences.recordCloseness)
        self.track = track
        self.player = player
        length = max(entry.length, Self.step)
        now = 0
        canvas = EditorCanvasView(film: entry.activity.points, player: player)
        tools = EditorTools(state: state, canvas: canvas, preferences: preferences)
        player.pause()
        player.actionAtItemEnd = .pause
        player.currentItem?.seekingWaitsForVideoCompositionRendering = true

        let marks = edits.marks.compactMap { item in AnnotationStore.decode(item.mark).map { mark -> Annotation in mark.time = item.time; return mark } }
        known = Set(marks.map(\.id))
        canvas.fitCrop = { [weak self] in self?.fitted($0) ?? $0 }
        canvas.cropSize = { [weak self] in self?.pixels($0) ?? $0.size }
        canvas.load(marks, crop: edits.crop)
        canvas.presence = { [weak self] mark in self.map { CGFloat(VideoPlan.Time(range: mark.time).share(at: $0.now)) } ?? 1 }
        canvas.onPress = { [weak self] in self?.stop() }
        canvas.onDrag = { [weak self] in self?.showFilm() }
        canvas.onAnnotationsChanged = { [weak self] in self?.changed() }
        canvas.onCropCommit = { [weak self] in self?.applyCrop() }
        canvas.onCropLeft = { [weak self] in self?.leaveCrop() }
        readZoom()
        tools.bind()
        let showSelection = canvas.onSelectionChanged
        canvas.onSelectionChanged = { [weak self] in
            showSelection?()
            self?.showTimes()
        }
        go(to: max(span.lowerBound, player.currentTime().seconds))
        showFilm()
        showTimes()

        observers.append(player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.played(to: time.seconds) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        })
    }

    /// What is still open counts: a box that nobody confirmed, a text that is
    /// being typed, and ends that were pulled.
    func settle() {
        canvas.commitTextEditing()
        if case .crop = canvas.mode { applyCrop() }
        applyCut()
    }

    /// The work as it is.
    func finish() -> VideoLook {
        settle()
        finding?.cancel()
        stop()
        if let first = observers.first { player.removeTimeObserver(first) }
        observers.dropFirst().forEach(NotificationCenter.default.removeObserver)
        observers = []
        player.currentItem?.seekingWaitsForVideoCompositionRendering = false
        lateChange?.cancel()
        link?.invalidate()
        link = nil
        tools.save()
        onChange = nil
        return look
    }

    /// Everything as it is now.
    var look: VideoLook { VideoLook(zooms: zooms, closer: zooms ? closer : nil, edits: edits) }

    /// Crop and marks, in points of the whole film, and the cut.
    var edits: VideoEdits { VideoEdits(crop: canvas.filmCrop, marks: stored(canvas.annotations), cut: cut) }

    private func stored(_ marks: [Annotation]) -> [VideoEdits.Mark] {
        var result: [VideoEdits.Mark] = []
        let origin = canvas.frameOrigin
        // The red of macOS is another one in a dark window.
        canvas.effectiveAppearance.performAsCurrentDrawingAppearance {
            result = marks.compactMap { mark in
                let place = mark.duplicated()
                place.move(by: CGSize(width: origin.x, height: origin.y))
                return AnnotationStore.encode(place).map { VideoEdits.Mark(mark: $0, time: mark.time) }
            }
        }
        return result
    }

    // MARK: - What changed

    private func changed() {
        state.canUndo = !canvas.undoActions.isEmpty
        state.canRedo = !canvas.redoActions.isEmpty
        let new = canvas.annotations.filter { !known.contains($0.id) }
        for mark in new {
            known.insert(mark.id)
            if mark.time == nil, !(mark is BlurAnnotation) { mark.time = usualTime }
        }
        if !new.isEmpty { focus = new; explain(new) }
        tools.showSelectedCover()
        showFilm()
        showTimes()
        readZoom()
        NSAccessibility.post(element: canvas, notification: .layoutChanged)
        remember()
    }

    private func remember() {
        lateChange?.cancel()
        let late = DispatchWorkItem { [weak self] in self.map { $0.onChange?($0.look) } }
        lateChange = late
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: late)
    }

    /// From the moment shown. At the end there is no time left: a little earlier
    /// then, so that somebody sees it.
    private var usualTime: ClosedRange<Double> {
        let start = max(span.lowerBound, min(now, Self.rounded(span.upperBound - Self.usual)))
        return start...min(span.upperBound, start + Self.usual)
    }

    private func explain(_ marks: [Annotation]) {
        if marks.contains(where: { $0 is BlurAnnotation }) {
            guard canvas.annotations.count(where: { $0 is BlurAnnotation }) == 1 else { return }
            state.showToast(icon: "aqi.medium", "Hidden in the whole video. If the page scrolls, the cover stays where it is", seconds: 6)
        } else if !UserDefaults.captura.bool(forKey: "knowsMarkTimes") {
            UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
            state.showToast(icon: "clock", length > Self.usual ? "Shown for 4 seconds. Drag its ends on the line to change that" : "Drag its ends on the line to show it for a shorter time", seconds: 5)
        }
    }

    /// The covers and highlights as they are now, painted into the film. Without
    /// the zoom, and all of it: the canvas cuts the crop off.
    private func showFilm() {
        let marks = stored(canvas.marksInFilm)
        guard marks != shownInFilm, let item = player.currentItem else { return }
        shownInFilm = marks
        guard let plan = try? VideoPlan(entry, VideoLook(edits: VideoEdits(marks: marks)), marks: .inPicture) else { return }
        item.videoComposition = plan.isPlain ? nil : ZoomPreview.composition(track: track, plan)
    }

    private func showTimes() {
        let selected = canvas.selectedAnnotations
        if !selected.isEmpty { focus = selected }
        // What somebody is typing has its time from the first letter on.
        if let typed = canvas.typed {
            typed.time = typed.time ?? usualTime
            focus = []
            if lit != typed.time { lit = typed.time }
            if litColor != Self.color(typed) { litColor = Self.color(typed) }
            if !canvas.focus.isEmpty { canvas.focus = [] }
            return
        }
        focus.removeAll { mark in !canvas.annotations.contains { $0 === mark } }
        let times = focus.map { $0.time ?? 0...length }
        let lit = times.first.map { first in times.reduce(first) { min($0.lowerBound, $1.lowerBound)...max($0.upperBound, $1.upperBound) } }
        if self.lit != lit { self.lit = lit }
        if let color = focus.last.map(Self.color), color != litColor { litColor = color }
        let others = canvas.annotations.filter { mark in !focus.contains { $0 === mark } }.compactMap { mark in mark.time.map { Span(id: mark.id, range: $0, color: Self.color(mark)) } }
        if self.others != others { self.others = others }
        if !canvas.focus.elementsEqual(focus, by: ===) { canvas.focus = focus }
    }

    /// What a mark looks like on the line: as itself, so that its time is not taken
    /// for a cut, which is white. A dark color gets lighter, or nobody would see it.
    private static func color(_ mark: Annotation) -> NSColor {
        guard !(mark is BlurAnnotation), let color = mark.color.withAlphaComponent(1).usingColorSpace(.sRGB) else { return NSColor(white: 0.62, alpha: 1) }
        let light = 0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent
        return light < 0.35 ? color.blended(withFraction: 0.35 + (0.35 - light), of: .white) ?? color : color
    }

    // MARK: - The zoom

    /// The way it goes, as the video is cropped and with the marks that are there
    /// now: it leaves none of them out.
    private func readZoom() {
        let wish = VideoLook(zooms: true, closer: closer, edits: edits), (part, size) = VideoPlan.part(wish.edits.crop, points: entry.activity.points, size: entry.size)
        let limit = min(max(entry.closest(part, size), ZoomCamera.choices.lowerBound), ZoomCamera.choices.upperBound)
        if closest != limit { closest = limit }
        // As it will be read from the disk, so that both find the same way.
        let marks = wish.edits.marks.compactMap { item in AnnotationStore.decode(item.mark).map { ($0, item.time) } }, way = VideoPlan.way(entry, wish, marks)
        finding?.cancel()
        // In a long recording the hand would feel it.
        guard entry.activity.path.count > 4_000 || entry.length > 300 else { return found(way(), isTooSmall: entry.isTooSmall(part, size)) }
        finding = Task { [weak self, entry] in
            let camera = await Task.detached(priority: .userInitiated, operation: way).value
            guard !Task.isCancelled else { return }
            self?.found(camera, isTooSmall: entry.isTooSmall(part, size))
        }
    }

    private func found(_ way: ZoomCamera, isTooSmall: Bool) {
        camera = way
        let why = !camera.steps.isEmpty ? nil : isTooSmall
            ? canvas.filmCrop == nil ? "This video is too small to zoom in" : "This part is too small to zoom in" : "Nothing to zoom in on here"
        if whyNoZoom != why { whyNoZoom = why }
        // The slider shows it at once; everything else goes there softly.
        if isPulling { change = nil }
        moveView(softly: !isPulling)
        isPulling = false
    }
    /// Somebody has the slider in the hand.
    private var isPulling = false

    /// What the finished video shows now. All of it while somebody crops.
    private var wanted: CGRect {
        if case .crop = canvas.mode { return ZoomCamera.whole }
        return zooms && cutting == nil ? camera.view(at: isPlaying ? min(max(span.lowerBound, player.currentTime().seconds), span.upperBound) : now) : ZoomCamera.whole
    }

    /// `softly` for a change that has nothing to do with the time.
    private func moveView(softly: Bool = false) {
        if softly, canvas.window != nil, wanted != canvas.close, !Design.reducesMotion { change = (canvas.close, CACurrentMediaTime()) }
        if isPlaying || change != nil, link == nil, canvas.window != nil {
            link = canvas.displayLink(target: self, selector: #selector(showView))
            link?.add(to: .main, forMode: .common)
        }
        showView()
    }

    @objc private func showView() {
        let goal = wanted
        guard let change else {
            canvas.close = goal
            if !isPlaying { link?.invalidate(); link = nil }
            return
        }
        let share = ZoomCamera.ease((CACurrentMediaTime() - change.start) / 0.6), from = change.from
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * share }
        canvas.close = share == 1 ? goal : CGRect(x: mix(from.minX, goal.minX), y: mix(from.minY, goal.minY), width: mix(from.width, goal.width), height: mix(from.height, goal.height))
        if share == 1 { self.change = nil }
    }

    /// A view that somebody moved by hand shows again what the video shows.
    private func letGo() {
        if let scroll = canvas.enclosingScrollView as? FittingScrollView, scroll.isByHand { scroll.fitContent() }
    }

    func setZoom(_ isOn: Bool) {
        guard isOn != zooms, !isOn || whyNoZoom == nil else { return }
        letGo()
        zooms = isOn
        remember()
        // Nothing would seem to happen on a picture where the zoom is not: go to
        // the next one. A moment inside a zoom only comes closer.
        if isOn, !isPlaying, camera.view(at: now) == ZoomCamera.whole, let next = camera.arrival(after: now) {
            go(to: max(span.lowerBound, next - 2))
            playOrStop()
        }
        moveView(softly: true)
    }

    /// Somebody pulls the slider: the picture shows it at once.
    func setCloser(_ value: Double) {
        guard value != closer else { return }
        letGo()
        if isPlaying { stop() }
        closer = value
        if zooms, camera.view(at: now) == ZoomCamera.whole, let next = camera.arrival(after: now) { go(to: next) }
        isPulling = true
        readZoom()
        remember()
    }

    // MARK: - The cut

    /// The ends of the line can be pulled, as those of a mark.
    func beginCut() {
        guard cutting == nil else { return }
        settle()
        stop()
        canvas.deselectAll()
        focus = []
        showTimes()
        cutting = cut ?? 0...length
        canvas.mode = .select
        moveView(softly: true)
    }

    func cancelCut() {
        guard cutting != nil else { return }
        cutting = nil
        endCut()
    }

    func applyCut() {
        guard let wish = cutting else { return }
        cutting = nil
        let new = wish.lowerBound < Self.step && wish.upperBound > length - Self.step ? nil : wish, old = cut
        if new != old {
            cut = new
            canvas.recordChange(revert: { [weak self] in self?.show(cut: old) }, reapply: { [weak self] in self?.show(cut: new) })
            Haptics.tap()
        }
        endCut()
    }

    private func show(cut range: ClosedRange<Double>?) {
        cut = range
        go(to: now)
    }

    private func endCut() {
        canvas.mode = .tool(tools.styledTool)
        state.tool = .annotate(tools.styledTool)
        go(to: now)
        moveView(softly: true)
    }

    // MARK: - The crop

    private func pixels(_ crop: CGRect) -> CGSize { VideoPlan.part(crop, points: entry.activity.points, size: entry.size).size }

    private func fitted(_ crop: CGRect) -> CGRect {
        let points = entry.activity.points, part = VideoPlan.part(crop, points: points, size: entry.size).part
        return CGRect(x: part.minX * points.width, y: (1 - part.maxY) * points.height, width: part.width * points.width, height: part.height * points.height)
    }

    func applyCrop() {
        if canvas.applyCrop() {
            Haptics.tap()
            if let crop = canvas.filmCrop {
                let size = pixels(crop)
                state.showToast(icon: "crop", "Cropped to \(Int(size.width)) \u{00D7} \(Int(size.height))")
            }
        }
        leaveCrop()
    }

    private func leaveCrop() {
        if state.tool == .crop { state.tool = .annotate(tools.styledTool) }
        moveView(softly: true)
    }

    func choseCrop() {
        moveView(softly: true)
        if !canvas.hasCropSelection { state.showToast(icon: "crop", "Drag over the part to keep") }
    }

    // MARK: - Time

    private static func rounded(_ time: Double) -> Double { (time / step).rounded() * step }

    /// The last moment that has a picture.
    private var last: Double { max(span.lowerBound, ((span.upperBound / Self.step).rounded(.up) - 1) * Self.step) }

    private var wish: Double?
    private var isSeeking = false

    /// Shows this moment. While the hand moves only the newest wish counts.
    func go(to time: Double) {
        guard time.isFinite else { return }
        now = min(max(span.lowerBound, Self.rounded(time)), last)
        canvas.needsDisplay = true
        // Somebody who pulls an end works on all of them until the hand lets go.
        if pulled == nil { canvas.deselectHidden() }
        if !isPlaying { moveView() }
        wish = now
        seek()
    }

    private func seek() {
        guard !isSeeking, let time = wish else { return }
        wish = nil
        isSeeking = true
        player.seek(to: CMTime(value: Int64((time / Self.step).rounded()), timescale: 60), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.isSeeking = false
                self?.seek()
            }
        }
    }

    func playOrStop() {
        guard !isPlaying else { return stop() }
        canvas.commitTextEditing()
        if now >= last - Self.step { go(to: span.lowerBound) }
        isPlaying = true
        canvas.isPlaying = true
        letGo()
        player.play()
        moveView()
    }

    func stop() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        canvas.isPlaying = false
        go(to: player.currentTime().seconds)
    }

    private func played(to time: Double) {
        guard isPlaying, !isSeeking, wish == nil, time.isFinite else { return }
        let before = canvas.annotations.map { VideoPlan.Time(range: $0.time).share(at: now) }
        // The film goes on after a cut, the video does not.
        guard time < span.upperBound || span.upperBound >= length else {
            player.pause()
            return ended()
        }
        now = min(max(span.lowerBound, time), span.upperBound)
        if canvas.annotations.map({ VideoPlan.Time(range: $0.time).share(at: now) }) != before { canvas.needsDisplay = true }
    }

    private func ended() {
        guard isPlaying else { return }
        isPlaying = false
        canvas.isPlaying = false
        go(to: last)
    }

    // MARK: - From when to when

    enum End { case start, end }
    private var pulled: (marks: [Annotation], old: [ClosedRange<Double>?], from: Double)?

    /// Somebody pulls one end of the lit piece. The picture shows that moment.
    func pull(_ end: End, to time: Double) {
        canvas.commitTextEditing()
        if let old = cutting {
            stop()
            let short = min(Self.shortest, length), time = min(max(0, time), length)
            let new = end == .start ? min(time, old.upperBound - short)...old.upperBound : old.lowerBound...max(time, old.lowerBound + short)
            cutting = new
            return go(to: end == .start ? new.lowerBound : new.upperBound)
        }
        guard !focus.isEmpty else { return }
        stop()
        if pulled == nil {
            // Of several marks only those that end there. And what is hidden all
            // the time stays hidden, unless it is about covers alone.
            let isAboutCovers = focus.allSatisfy { $0 is BlurAnnotation }, edge = end == .start ? lit?.lowerBound : lit?.upperBound
            let marks = focus.filter { mark in
                guard let time = mark.time else { return isAboutCovers }
                return edge.map { abs($0 - (end == .start ? time.lowerBound : time.upperBound)) < Self.step } ?? false
            }
            pulled = (marks, marks.map(\.time), now)
        }
        guard let marks = pulled?.marks, !marks.isEmpty else { return }
        for mark in marks {
            let old = mark.time ?? 0...length, short = min(Self.shortest, length), time = min(max(span.lowerBound, time), span.upperBound)
            let new = end == .start ? min(time, old.upperBound - short)...old.upperBound : old.lowerBound...max(time, old.lowerBound + short)
            // To the very ends: always there, also when the video is cut elsewhere.
            mark.time = new.lowerBound <= span.lowerBound && new.upperBound >= span.upperBound - Self.step / 2 ? (mark is BlurAnnotation ? nil : 0...length) : new
        }
        showFilm()
        showTimes()
        if let lit { go(to: end == .start ? lit.lowerBound : lit.upperBound) }
    }

    /// The hand let go. Back to where it was, when the mark can be seen there.
    func endPull() {
        guard let pulled else { return }
        self.pulled = nil
        canvas.recordTimes(pulled.marks, from: pulled.old)
        if let lit, lit.contains(pulled.from) { go(to: pulled.from) } else { canvas.deselectHidden() }
    }

    /// Where the line likes to stop.
    var places: [Double] { cutting != nil ? [] : (others.map(\.range) + [lit].compactMap { $0 }).map(\.lowerBound) }

    /// The one mark that somebody works on.
    var focused: UUID? { focus.count == 1 ? focus[0].id : nil }

    /// Somebody clicked the thin line of a mark.
    func choose(_ id: UUID) {
        guard let mark = canvas.annotations.first(where: { $0.id == id }), let time = mark.time else { return }
        stop()
        go(to: time.lowerBound)
        canvas.deselectAll()
        canvas.select(mark)
    }

    // MARK: - Keys

    /// True when the key was for this. The keys of the player rest meanwhile.
    func handle(_ event: NSEvent) -> Bool {
        if canvas.window?.firstResponder is NSTextView {
            guard event.keyCode == 53 else { return false }
            canvas.cancelTextEditing()
            return true
        }
        if cutting != nil { return handleCut(event) }
        let key = KeyNames.latin(event), mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // While the whole film is shown for a crop, the marks are not in their
        // place: only undo then.
        var isCropping = false
        if case .crop = canvas.mode { isCropping = true }
        if !isCropping || key == "z", tools.handle(key, event) { return true }
        if mods == .command {
            switch event.charactersIgnoringModifiers {
            case "=", "+": canvas.zoomIn()
            case "-": canvas.zoomOut()
            case "0": canvas.zoomActualSize()
            // About the marks when some are chosen, not about the video.
            case "\u{7F}" where canvas.hasSelection: canvas.deleteSelected()
            default: return false
            }
            return true
        }
        guard mods.subtracting(.shift).isEmpty else { return false }
        switch event.keyCode {
        case 36, 76: // Return, Enter
            guard case .crop = canvas.mode else { return false }
            applyCrop()
        case 53: // Escape
            if canvas.cancelDrag() { return true }
            if isCropping { canvas.cancelCrop() } else if canvas.hasSelection { canvas.deselectAll(); canvas.needsDisplay = true } else { onDone?() }
        case 49: // Space
            if !event.isARepeat { playOrStop() }
        case 123, 124: // Left and right
            stop()
            go(to: now + (event.keyCode == 123 ? -1 : 1) * (mods.contains(.shift) ? 1 : 2 * Self.step))
        default: return tools.choose(key)
        }
        return true
    }

    /// While the ends are pulled only a few keys mean something.
    private func handleCut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        // The ways out take the cut as it is, and what belongs to macOS still works.
        guard mods.isEmpty else { return mods == .command && !["c", "s", "w", "q", "h", "m"].contains(event.charactersIgnoringModifiers) }
        switch event.keyCode {
        case 36, 76: applyCut()
        case 53: cancelCut()
        case 49: if !event.isARepeat { playOrStop() }
        case 123, 124:
            stop()
            go(to: now + (event.keyCode == 123 ? -1 : 1) * (event.modifierFlags.contains(.shift) ? 1 : 2 * Self.step))
        default: break
        }
        return true
    }
}

// MARK: - Views

struct RecordingEditorView: View {
    let editor: RecordingEditor
    /// As high as the bar with the tools, so both have the same round ends.
    static let bar: CGFloat = 44
    /// What both of them cover.
    static let bars: CGFloat = 16 + 2 * bar + 8

    var body: some View {
        ZStack(alignment: .bottom) {
            Design.graphite.ignoresSafeArea()
            CanvasHost(canvasView: editor.canvas, bars: Self.bars)
            VStack(spacing: 8) {
                TimeBar(editor: editor).frame(maxWidth: 860).padding(.horizontal, 16)
                Tools(editor: editor)
            }
            .padding(.bottom, 16)
            Messages(state: editor.state, canvas: editor.canvas)
        }
        .tint(Design.ink)
        .onReceive(editor.state.$tool.removeDuplicates().dropFirst().receive(on: RunLoop.main)) { if $0 == .crop { editor.choseCrop() } }
    }
}

/// The tools, or what a cut needs instead of them.
private struct Tools: View {
    @ObservedObject var editor: RecordingEditor

    var body: some View {
        if editor.cutting == nil { ToolPalette(state: editor.state, isForVideo: true) } else {
            HStack(spacing: 8) {
                BarIcon(icon: "xmark", label: "Cancel", keys: "Esc", size: 32, action: editor.cancelCut)
                Text("Drag the ends to choose what to keep").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                Button("Trim", action: editor.applyCut).buttonStyle(.ink(.filled, height: 32)).padding(.leading, 4)
            }
            .padding(6)
            .frame(height: RecordingEditorView.bar)
            .floatingBar()
        }
    }
}

private struct Messages: View {
    @ObservedObject var state: EditorState
    let canvas: EditorCanvasView

    var body: some View {
        VStack {
            if let toast = state.toast { ToastView(toast: toast).transition(.offset(y: EditorState.Toast.slide()).combined(with: .opacity)) }
            Spacer()
        }
        // On the film, and not half beside it.
        .padding(.top, max(ScrollRange.air, (canvas.enclosingScrollView as? FittingScrollView)?.filmTop ?? 0) + 12)
        .allowsHitTesting(false)
    }
}

struct ZoomPopover: View {
    @ObservedObject var editor: RecordingEditor

    var body: some View {
        HStack(spacing: 10) {
            Text("How close").font(.system(size: 12, weight: .medium))
            CloserSlider(value: Binding(get: { min(editor.closer, editor.closest) }, set: { editor.setCloser($0) }), most: editor.closest)
        }
        .padding(16)
        .frame(width: 290)
        .tint(Design.ink)
    }
}

/// How close the zoom goes. In the settings too.
struct CloserSlider: View {
    @Binding var value: Double
    var most = ZoomCamera.choices.upperBound

    var body: some View {
        HStack(spacing: 10) {
            Slider(value: Binding(get: { value }, set: { value = min(most, ($0 * 20).rounded() / 20) }), in: ZoomCamera.choices.lowerBound...max(most, ZoomCamera.choices.lowerBound + 0.05))
                .tint(Design.quiet)
                .background(Capsule().fill(Design.fillHover).frame(height: 4))
            Text("\(value.formatted(.number.precision(.fractionLength(0...2))))\u{00D7}")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(width: 38, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("How close the zoom goes")
    }
}

/// The length of the video as one line: the moment shown, and when the mark
/// somebody works on is there.
struct TimeBar: View {
    @ObservedObject var editor: RecordingEditor
    @State private var held: Held?
    /// A part of a long video, larger, while somebody pulls an end: a second is
    /// less than a point otherwise.
    @State private var part: ClosedRange<Double>?
    /// From the thing that is held to the pointer.
    @State private var grab = 0.0
    @State private var pointer = 0.0
    @State private var hasMoved = false
    /// Where the line stood when somebody took an end: many ends should go there.
    @State private var snap = 0.0
    @State private var isCaught = false
    @State private var ticks: Timer?
    /// Seconds in a second, while the enlarged part moves on by itself.
    @State private var speed = 0.0
    @State private var pressed = 0.0
    @State private var lastChosen: UUID?

    private enum Held { case line, start, end }

    /// Seconds in the larger part.
    private static let close = 20.0

    var body: some View {
        HStack(spacing: 10) {
            BarIcon(icon: editor.isPlaying ? "pause.fill" : "play.fill", label: editor.isPlaying ? "Stop" : "Play", keys: "Space", size: 32, action: editor.playOrStop)
            Text(clock(editor.now - span.lowerBound, isExact: length < 600 || held == .start || held == .end)).foregroundStyle(.white).frame(minWidth: 44, alignment: .trailing)
            GeometryReader { space in
                let shown = part ?? span
                TimeLine(
                    now: editor.now, lit: lit, color: editor.cutting != nil ? .white : Color(nsColor: editor.litColor), others: rows(editor.others),
                    length: editor.cutting != nil || held == .start || held == .end ? lit.map { said($0.upperBound - $0.lowerBound) } : nil,
                    low: shown.lowerBound, high: shown.upperBound, span: span, isCut: editor.cutting != nil
                )
                // The thin lines need some of the room below.
                .padding(.bottom, -TimeLine.below)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag($0, space.size.width) }.onEnded { drop($0, space.size.width) })
            }
            .accessibilityElement()
            .accessibilityLabel("Moment in the video")
            .accessibilityValue(clock(editor.now - span.lowerBound, isExact: false))
            .accessibilityAdjustableAction { editor.go(to: editor.now + ($0 == .increment ? 1 : -1)) }
            Text(clock(length, isExact: length < 600)).foregroundStyle(.white.opacity(0.6)).opacity(part == nil ? 1 : 0).padding(.trailing, 12)
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .padding(Bar.padding)
        .frame(height: RecordingEditorView.bar)
        .floatingBar()
        .onDisappear { ticks?.invalidate() }
    }

    private var span: ClosedRange<Double> { editor.span }
    private var length: Double { max(0.05, span.upperBound - span.lowerBound) }
    /// What can be pulled: the cut, or the time of a mark as far as it is in the
    /// video.
    private var lit: ClosedRange<Double>? { editor.cutting ?? editor.lit.flatMap { $0.overlaps(span) ? $0.clamped(to: span) : nil } }

    /// Tenths, because marks are placed by them.
    private func clock(_ time: Double, isExact: Bool) -> String {
        let tenths = Int((time * 10 + 0.001).rounded(.down))
        return RecordingModel.clock(Double(tenths / 10)) + (isExact ? ".\(tenths % 10)" : "")
    }

    /// How long a piece is. What stays of the video as its clock will say it, a mark
    /// in seconds.
    private func said(_ time: Double) -> String {
        editor.cutting != nil || time >= 60 ? clock(time, isExact: true) : String(format: "%.1f s", time)
    }

    /// Marks that are there at the same time get two rows, so nobody takes them
    /// for one.
    private func rows(_ spans: [RecordingEditor.Span]) -> [TimeLine.Other] {
        var ends = [-1.0, -1.0]
        return spans.filter { $0.range.overlaps(span) }.sorted { $0.range.lowerBound < $1.range.lowerBound }.map { mark in
            let range = mark.range.clamped(to: span), row = ends.firstIndex { $0 <= range.lowerBound } ?? 1
            ends[row] = max(ends[row], range.upperBound)
            return TimeLine.Other(id: mark.id, range: range, color: Color(nsColor: mark.color), row: row)
        }
    }

    // MARK: - The pointer

    private var line: TimeLine.Scale { TimeLine.Scale(low: (part ?? span).lowerBound, high: (part ?? span).upperBound) }

    private func drag(_ value: DragGesture.Value, _ width: Double) {
        pointer = value.location.x
        if held == nil { take(value.startLocation, width) }
        // A press alone changes no time.
        if !hasMoved, held != .line, abs(value.translation.width) < 2 { return }
        hasMoved = hasMoved || abs(value.translation.width) >= 2
        move(width)
    }

    private func take(_ point: CGPoint, _ width: Double) {
        (held, grab, hasMoved, snap, pressed, speed) = (.line, 0, false, editor.now, point.x, 0)
        if let lit, point.y > 7, point.y < 27 {
            let (low, high) = line.frame(lit, width)
            // The handles are the sides of the frame, outside of the time.
            let ends = [(Held.start, low, point.x - (low - 3)), (.end, high, point.x - (high + 3))].filter { abs($0.2) <= 9 }
            if let near = ends.min(by: { abs($0.2) < abs($1.2) }) {
                held = near.0
                let time = near.0 == .start ? lit.lowerBound : lit.upperBound
                grab = point.x - line.place(time, width)
                stretch(around: time, width)
            }
        }
        if held == .line { editor.stop() }
    }

    /// The end that is held stays under the pointer.
    private func stretch(around time: Double, _ width: Double) {
        guard length > Self.close * 1.5 else { return }
        let low = span.lowerBound + (time - span.lowerBound) * (1 - Self.close / length)
        withAnimation(Design.reducesMotion ? nil : .snappy(duration: 0.25)) { part = low...low + Self.close }
        ticks?.invalidate()
        ticks = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { _ in MainActor.assumeIsolated { slide(width) } }
    }

    /// Pulled to the side of the line: the part moves on.
    private func slide(_ width: Double) {
        guard hasMoved, let part else { return }
        // Only when the hand goes that way: an end can be near the side already.
        let way = pointer < min(TimeLine.edge + 8, pressed - 4) ? -1.0 : pointer > max(width - TimeLine.edge - 8, pressed + 4) ? 1 : 0
        guard way != 0 else { return speed = 0 }
        guard speed >= 0 else { return }
        // Slow at first, and then as fast as a long video needs.
        speed = min(max(15, speed * 1.05), max(15, length / 3))
        var low = min(max(span.lowerBound, part.lowerBound + way * speed / 30), span.upperBound - Self.close)
        // It stops where the line stood: that is where most ends should go.
        let here = line.time(pointer - grab, width) - part.lowerBound, before = part.lowerBound + here, after = low + here
        if min(before, after) < snap, snap < max(before, after) {
            low = min(max(span.lowerBound, snap - here), span.upperBound - Self.close)
            speed = -1
        }
        self.part = low...low + Self.close
        move(width)
    }

    private func move(_ width: Double) {
        let time = line.time(pointer - grab, width), point = line.time(1, width) - line.time(0, width)
        switch held {
        case .start: editor.pull(.start, to: tenth(caught(time, [snap], min(5 * point, 0.15))))
        case .end: editor.pull(.end, to: tenth(caught(time, [snap], min(5 * point, 0.15))))
        default: editor.go(to: caught(time, editor.places, min(4 * point, 1)))
        }
    }

    /// So that the clock and the length say the same.
    private func tenth(_ time: Double) -> Double { time == snap ? time : (time * 10).rounded() / 10 }

    private func caught(_ time: Double, _ places: [Double], _ reach: Double) -> Double {
        let place = places.min { abs($0 - time) < abs($1 - time) }.flatMap { abs($0 - time) < reach ? $0 : nil }
        if (place != nil) != isCaught {
            isCaught = place != nil
            if isCaught { Haptics.tap() }
        }
        return place ?? time
    }

    private func drop(_ value: DragGesture.Value, _ width: Double) {
        if held != .line { editor.endPull() } else if !hasMoved, editor.cutting == nil, value.location.y > 25 {
            // A click on the thin line of a mark.
            let time = line.time(value.location.x, width), reach = 4 * (line.time(1, width) - line.time(0, width)), row = value.location.y < 30 ? 0 : 1
            let near = rows(editor.others).filter { time > $0.range.lowerBound - reach && time < $0.range.upperBound + reach }
            // The row under the pointer first. Several at one place: the next one
            // with every click.
            let here = near.contains { $0.row == row } ? near.filter { $0.row == row } : near
            if let next = here.count == 1 ? here[0] : here.first(where: { $0.id != lastChosen }) {
                lastChosen = near.count > 1 ? editor.focused : nil
                editor.choose(next.id)
            }
        }
        ticks?.invalidate()
        (held, isCaught, ticks) = (nil, false, nil)
        withAnimation(Design.reducesMotion ? nil : .snappy(duration: 0.25)) { part = nil }
    }
}

/// What the line looks like, for a part of the video.
private struct TimeLine: View, Animatable {
    var now: Double
    var lit: ClosedRange<Double>?
    var color: Color
    var others: [Other]
    struct Other { var id: UUID, range: ClosedRange<Double>, color: Color, row: Int }
    /// Of the lit piece, while somebody pulls it.
    var length: String?
    var low: Double
    var high: Double
    var span: ClosedRange<Double>
    /// The frame is around what stays of the video: the rest is hardly there.
    var isCut = false

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(low, high) }
        set { (low, high) = (newValue.first, newValue.second) }
    }

    /// Room for a handle at both ends.
    static let edge = 10.0
    private static let side = 6.0
    /// Between a time and its handle, so that the line stands free there.
    private static let air = 3.0
    /// The thin lines go this much below the play button beside it.
    static let below = 3.0

    struct Scale {
        var low: Double, high: Double

        func place(_ time: Double, _ width: Double) -> Double { edge + (time - low) / max(high - low, 0.001) * (width - 2 * edge) }
        func time(_ x: Double, _ width: Double) -> Double { low + (x - edge) / max(width - 2 * edge, 1) * (high - low) }

        /// Never so narrow that nobody sees it. With `air` for a frame around it.
        func piece(_ range: ClosedRange<Double>, _ width: Double, air: Double = 0) -> (low: Double, high: Double) {
            let low = place(range.lowerBound, width) - air, high = place(range.upperBound, width) + air
            let missing = max(0, (air > 0 ? 16 : 6) - (high - low)) / 2
            return (low - missing, high + missing)
        }

        func frame(_ range: ClosedRange<Double>, _ width: Double) -> (low: Double, high: Double) { piece(range, width, air: air) }
    }

    var body: some View {
        Canvas { context, size in
            let scale = Scale(low: low, high: high), width = size.width, middle = (size.height - Self.below) / 2
            // It goes on at a side where there is more of the video.
            let hasMore = (left: low > span.lowerBound + 0.01, right: high < span.upperBound - 0.01), fade = 24 / max(width - 2 * Self.edge, 48)
            context.opacity = isCut ? 0.5 : 1
            context.fill(
                Path(roundedRect: CGRect(x: Self.edge, y: middle - 2, width: width - 2 * Self.edge, height: 4), cornerRadius: 2),
                with: .linearGradient(Gradient(stops: [
                    .init(color: .white.opacity(hasMore.left ? 0 : 0.22), location: 0), .init(color: .white.opacity(0.22), location: fade),
                    .init(color: .white.opacity(0.22), location: 1 - fade), .init(color: .white.opacity(hasMore.right ? 0 : 0.22), location: 1),
                ]), startPoint: CGPoint(x: Self.edge, y: 0), endPoint: CGPoint(x: width - Self.edge, y: 0))
            )
            context.opacity = 1
            for other in others {
                let (low, high) = scale.piece(other.range, width), line = CGRect(x: low, y: middle + 10 + 5 * Double(other.row), width: high - low, height: 3)
                // The end of one can be seen on another.
                context.fill(Path(roundedRect: line.insetBy(dx: -1, dy: 0), cornerRadius: 1.5), with: .color(Design.graphite))
                context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(other.color.opacity(isCut ? 0.5 : 0.85)))
            }
            if let lit {
                let (low, high) = scale.frame(lit, width), inner = CGRect(x: low, y: middle - 6.5, width: high - low, height: 13)
                // Quiet while the mark is not on the picture.
                let strength = isCut || lit.contains(now) || abs(now - lit.lowerBound) < 0.02 ? 1.0 : 0.4
                context.fill(Path(inner), with: .color(Design.graphite))
                context.fill(Path(inner), with: .color(color.opacity(0.25 * strength)))
                var frame = Path(roundedRect: CGRect(x: low - Self.side, y: middle - 8, width: high - low + 2 * Self.side, height: 16), cornerRadius: 5)
                frame.addRect(inner)
                context.fill(frame, with: .color(color.opacity(strength)), style: FillStyle(eoFill: true))
                if let length, inner.width > 40 {
                    context.draw(Text(length).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.white), at: CGPoint(x: inner.midX, y: middle))
                }
            }
            // The moment shown: thin, with its dot above everything else, so nobody
            // takes it for an end.
            let x = scale.place(now, width)
            var knob = Path(CGRect(x: x - 1, y: 4, width: 2, height: middle + 6))
            knob.addEllipse(in: CGRect(x: x - 4, y: 0, width: 8, height: 8))
            context.stroke(knob, with: .color(Design.graphite.opacity(0.7)), lineWidth: 2)
            context.fill(knob, with: .color(.white))
        }
    }
}
