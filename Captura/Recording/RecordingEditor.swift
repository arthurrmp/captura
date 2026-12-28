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
    /// What stays of the time, and how fast it is.
    struct Timing: Equatable {
        var ends: ClosedRange<Double>
        /// Parts in the middle that are cut out, or faster. In order.
        var paces: [Pace]
    }
    @Published private(set) var timing: Timing
    /// The same, while somebody changes it: then all of the film is shown.
    @Published private(set) var cutting: Timing?
    /// The time that stays. Nil: all of it.
    var cut: ClosedRange<Double>? { timing.ends == 0...length ? nil : timing.ends }
    /// What the line shows, and what is played.
    var span: ClosedRange<Double> { cutting != nil ? 0...length : timing.ends }
    /// When each moment of the film is in the video.
    private(set) var time: VideoTime
    /// The line shows all of the film while its time is changed.
    var clock: VideoTime { cutting != nil ? .film : time }
    /// How long the video is, also while somebody changes that.
    var videoLength: Double { cutting.map { time(of: $0).length($0.ends) } ?? time.length(timing.ends) }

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
    @Published private(set) var whyNoZoom: LocalizedStringResource?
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
    /// The person is in the video, and shortcuts are.
    @Published private(set) var showsFace: Bool
    @Published private(set) var showsKeys: Bool
    /// There is something to show.
    var hasFace: Bool { film.face != nil }
    let hasKeys: Bool
    /// Where the person is, also while they are left out.
    private var face: Face
    private let faces = FaceFrames()
    private let over = FilmOverlay()
    private var signs: (list: [PressedKeys.Sign], clock: VideoTime, start: Double, end: Double)?
    private var faceBefore: Face?

    /// The film that is played, with everything about it that is needed at once. `asset` has
    /// the person beside the film, when there is one.
    /// `sources`: what the tracks belong to, when that is not `asset` itself. A track
    /// does not keep it.
    struct Film { var asset: AVAsset, picture: AVAssetTrack, sounds: [AVAssetTrack], face: AVAssetTrack? = nil, sources: [AVAsset] = [] }
    private let film: Film
    private let preferences: Preferences
    let player: AVPlayer
    /// The time that the player has: the film, or the film without what is cut out.
    private var reel = VideoTime.film
    private var focus: [Annotation] = []
    private var known: Set<UUID> = []
    private var shownInFilm: [VideoEdits.Mark]?
    private var observers: [Any] = []
    private var lateChange: DispatchWorkItem?
    private var lateZoom: DispatchWorkItem?

    /// One picture of the finished video.
    private static let step = VideoPlan.Time.step
    /// How long a new mark stays, and the shortest it can be made.
    static let usual = 4.0, shortest = 0.5

    init(_ entry: ZoomStore.Entry, _ look: VideoLook, film: Film, player: AVPlayer, preferences: Preferences) {
        let edits = look.edits
        self.entry = entry
        self.preferences = preferences
        zooms = look.zooms
        // A zoom of an older Captura always went this close.
        closer = look.closer ?? (look.zooms ? ZoomCamera.usual : preferences.recordCloseness)
        self.film = film
        self.player = player
        length = max(entry.length, Self.step)
        hasKeys = !entry.activity.keys.isEmpty
        showsKeys = edits.keys && hasKeys
        showsFace = edits.face != nil && film.face != nil
        face = edits.face ?? entry.face ?? Face()
        timing = Timing(ends: edits.cut ?? 0...length, paces: edits.paces)
        time = edits.time(length)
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
        if hasFace || hasKeys { canvas.over = over }
        canvas.presence = { [weak self] mark in self.map { CGFloat(VideoPlan.Time(range: mark.time).share(at: $0.now)) } ?? 1 }
        canvas.onPress = { [weak self] in self?.stop() }
        canvas.onDrag = { [weak self] in self?.showFilm() }
        canvas.onAnnotationsChanged = { [weak self] in self?.changed() }
        canvas.onCropCommit = { [weak self] in self?.applyCrop() }
        canvas.onCropLeft = { [weak self] in self?.leaveCrop() }
        over.onGrab = { [weak self] in
            guard let self else { return }
            stop()
            faceBefore = face
        }
        over.onMove = { [weak self] place in self?.change { $0.move(to: place, at: $1) } }
        over.onResize = { [weak self] size in self?.change { face, _ in face.size = size } }
        over.onDrop = { [weak self] in self?.dropFace() }
        faces.onNew = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { if let self, !self.isPlaying { self.showOver() } } } }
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
        observers.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = (note.object as? AVPlayerItem).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { if let self, let item, self.player.currentItem.map(ObjectIdentifier.init) == item { self.ended() } }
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
        faces.onNew = nil
        faces.clear()
        tools.save()
        onChange = nil
        return look
    }

    /// Everything as it is now.
    var look: VideoLook { VideoLook(zooms: zooms, closer: zooms ? closer : nil, edits: edits) }

    /// Crop and marks, in points of the whole film, and the time.
    var edits: VideoEdits {
        VideoEdits(crop: canvas.filmCrop, marks: stored(canvas.annotations), cut: cut, paces: timing.paces, face: showsFace ? face : nil, keys: showsKeys)
    }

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
        // The letters of one word belong together: their time is pulled as one.
        let isWriting = !new.isEmpty && canvas.pen.isNear && new.allSatisfy { $0 is PenAnnotation }
        if !new.isEmpty {
            let goesOn = isWriting && !canvas.hasSelection && focus.allSatisfy { $0 is PenAnnotation && $0.time == new[0].time }
            focus = goesOn ? focus + new : new
            explain(new)
        }
        tools.showSelectedCover()
        showFilm()
        showTimes()
        lateZoom?.cancel()
        if isWriting {
            // The picture must not move under the pen.
            let late = DispatchWorkItem { [weak self] in self?.readZoom() }
            lateZoom = late
            DispatchQueue.main.asyncAfter(deadline: .now() + Pen.writes, execute: late)
        } else { readZoom() }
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
        let low = clock.clock(span.lowerBound), high = clock.clock(span.upperBound)
        let start = max(low, min(clock.clock(now), Self.rounded(high - Self.usual)))
        return clock.film(start)...(start + Self.usual < high ? clock.film(start + Self.usual) : span.upperBound)
    }

    private func explain(_ marks: [Annotation]) {
        if marks.contains(where: { $0 is BlurAnnotation }) {
            guard canvas.annotations.count(where: { $0 is BlurAnnotation }) == 1 else { return }
            state.showToast(icon: "aqi.medium", "Hidden in the whole video. If the page scrolls, the cover stays where it is", seconds: 6)
        } else if !UserDefaults.captura.bool(forKey: "knowsMarkTimes") {
            UserDefaults.captura.set(true, forKey: "knowsMarkTimes")
            state.showToast(icon: "clock", videoLength > Self.usual ? "Shown for 4 seconds. Drag its ends on the line to change that" : "Drag its ends on the line to show it for a shorter time", seconds: 5)
        }
    }

    /// The covers and highlights as they are now, painted into the film. Without
    /// the zoom, and all of it: the canvas cuts the crop off.
    private func showFilm() {
        let marks = stored(canvas.marksInFilm)
        guard marks != shownInFilm, let item = player.currentItem else { return }
        shownInFilm = marks
        guard let plan = try? VideoPlan(entry, VideoLook(edits: VideoEdits(marks: marks)), marks: .inPicture) else { return }
        item.videoComposition = plan.isPlain && !hasFace ? nil : ZoomPreview.composition(track: film.picture.trackID, plan, clock: reel, face: hasFace, faces: faces)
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
        guard !(mark is BlurAnnotation || mark is SpotlightAnnotation), let color = mark.color.withAlphaComponent(1).usingColorSpace(.sRGB) else { return NSColor(white: 0.62, alpha: 1) }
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
        let reason: LocalizedStringResource = !isTooSmall ? "Nothing to zoom in on here"
            : canvas.filmCrop == nil ? "This video is too small to zoom in" : "This part is too small to zoom in"
        let why = camera.steps.isEmpty ? reason : nil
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
        return zooms && cutting == nil ? camera.view(at: time.clock(isPlaying ? min(max(span.lowerBound, reel.film(player.currentTime().seconds)), span.upperBound) : now)) : ZoomCamera.whole
    }

    /// `softly` for a change that has nothing to do with the time.
    private func moveView(softly: Bool = false) {
        if softly, canvas.window != nil, wanted != canvas.close, !Design.reducesMotion { change = (canvas.close, CACurrentMediaTime()) }
        if isPlaying || change != nil, link == nil, canvas.window != nil {
            link = canvas.displayLink(target: self, selector: #selector(showView))
            link?.add(to: .main, forMode: .common)
            #if DEBUG
            if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { testTick() }
            #endif
        }
        showView()
    }

    #if DEBUG
    /// What the player really has at the moment, in the time of the film. Nil: it still has
    /// other cuts than the video.
    var testShown: Double? { cutting != nil || reel == .film || reel == time ? reel.film(player.currentTime().seconds) : nil }

    /// The rhythm of a screen that is asleep has stopped, but tests go on.
    private func testTick() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            guard let self, link != nil else { return }
            showView()
            testTick()
        }
    }
    #endif

    @objc private func showView() {
        defer { showOver() }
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

    // MARK: - The person and the shortcuts

    /// They belong to the finished picture. While somebody crops, that is not there.
    private func showOver() {
        guard canvas.over != nil else { return }
        var isCropping = false
        if case .crop = canvas.mode { isCropping = true }
        let moment = isPlaying ? min(max(span.lowerBound, reel.film(player.currentTime().seconds)), span.upperBound) : now
        if hasFace, showsFace, !isCropping {
            let frame = faces.picture(at: isPlaying ? player.currentTime().seconds : reel.clock(now))
            if frame.isThere { over.show(frame.picture) }
            over.show(face, at: moment, clock)
        } else { over.show(nil, at: moment, clock) }
        guard hasKeys, showsKeys, !isCropping else { return over.show(nil, share: 0) }
        let start = clock.clock(span.lowerBound), end = clock.clock(span.upperBound)
        if signs?.clock != clock || signs?.start != start || signs?.end != end { signs = (PressedKeys.signs(entry.activity.keys, clock, from: start, until: end), clock, start, end) }
        let time = clock.clock(moment), sign = signs?.list.first { $0.start <= time + 1e-6 && time < $0.end - 1e-6 }
        over.show(sign?.words, share: sign?.share(at: time) ?? 0)
    }

    private func change(_ act: (inout Face, Double) -> Void) {
        act(&face, now)
        showOver()
    }

    private func dropFace() {
        guard let old = faceBefore else { return }
        faceBefore = nil
        let new = face
        guard new != old else { return }
        // The next recording begins with this size.
        if new.size != old.size { preferences.recordFaceSize = new.size }
        canvas.recordChange(revert: { [weak self] in self?.put(old) }, reapply: { [weak self] in self?.put(new) })
        remember()
    }

    private func put(_ face: Face) {
        self.face = face
        showOver()
    }

    func setFace(_ isOn: Bool) {
        guard hasFace, isOn != showsFace else { return }
        showsFace = isOn
        showOver()
        remember()
    }

    func setKeys(_ isOn: Bool) {
        guard hasKeys, isOn != showsKeys else { return }
        showsKeys = isOn
        // Where there is none just now, nothing would seem to happen.
        if isOn, !isPlaying, cutting == nil, let first = entry.activity.keys.first(where: { !time.skips($0.time) && $0.time >= now - 1 && $0.time < span.upperBound }) ?? entry.activity.keys.first(where: { !time.skips($0.time) }) {
            go(to: first.time + 0.3)
        }
        showOver()
        remember()
    }

    // MARK: - The view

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
        if isOn, !isPlaying, camera.view(at: time.clock(now)) == ZoomCamera.whole, let next = camera.arrival(after: time.clock(now)) {
            go(to: max(span.lowerBound, time.film(next - 2)))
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
        if zooms, camera.view(at: time.clock(now)) == ZoomCamera.whole, let next = camera.arrival(after: time.clock(now)) { go(to: time.film(next)) }
        isPulling = true
        readZoom()
        remember()
    }

    // MARK: - Shorter and faster

    /// Everything about the time is changed on the line, with all of the film on it.
    func beginCut() {
        guard cutting == nil else { return }
        settle()
        stop()
        canvas.deselectAll()
        focus = []
        showTimes()
        (steps, undone) = ([], [])
        cutting = timing
        // Undo is only about the time now.
        over.isFixed = true
        canvas.mode = .select
        showSteps()
        moveView(softly: true)
    }

    func cancelCut() {
        guard cutting != nil else { return }
        stop()
        cutting = nil
        endCut()
    }

    func applyCut() {
        guard let wish = cutting.map(tidied) else { return }
        cutting = nil
        let old = timing
        if wish != old {
            show(wish)
            canvas.recordChange(revert: { [weak self] in self?.show(old) }, reapply: { [weak self] in self?.show(wish) })
            Haptics.tap()
        }
        endCut()
    }

    private func show(_ new: Timing) {
        let next = time(of: new)
        // It plays with the old cuts.
        if next != reel { stop() }
        (timing, time) = (new, next)
        go(to: now)
    }

    private func endCut() {
        (steps, undone, pulledTime) = ([], [], nil)
        over.isFixed = false
        showSteps()
        canvas.mode = .tool(tools.styledTool)
        state.tool = .annotate(tools.styledTool)
        go(to: now)
        moveView(softly: true)
    }

    private func time(of timing: Timing) -> VideoTime { VideoTime(timing.paces, length: length) }

    /// To the very ends: nothing is cut there.
    private func tidied(_ wish: Timing) -> Timing {
        let (ends, paces) = Pace.tidy(wish.paces, in: wish.ends)
        return Timing(ends: (ends.lowerBound < Self.step ? 0 : ends.lowerBound)...(ends.upperBound > length - Self.step ? length : ends.upperBound), paces: paces)
    }

    /// A part of the film that is not as it was filmed. What the ends cut off is one too.
    private func part(at moment: Double, _ timing: Timing) -> Pace? {
        let tiny = 1e-6
        if moment < timing.ends.lowerBound - tiny { return Pace(range: 0...timing.ends.lowerBound, speed: 0) }
        if moment > timing.ends.upperBound - tiny, timing.ends.upperBound < length - Self.step { return Pace(range: timing.ends.upperBound...length, speed: 0) }
        return timing.paces.first { $0.range.lowerBound - tiny <= moment && moment < $0.range.upperBound - tiny }
    }

    /// How fast it is where the line stands. 0: cut out.
    var speed: Double {
        guard let cutting else { return 1 }
        // The one whose end is in the hand.
        if let index = pulledTime?.index, cutting.paces.indices.contains(index) { return cutting.paces[index].speed }
        return part(at: now, cutting)?.speed ?? 1
    }

    /// Another speed for the part where the line stands, or for a new one that begins
    /// there. The one it has already: as it was filmed.
    func set(speed: Double) {
        guard let old = cutting else { return }
        stop()
        var new = old, place = now
        func put(_ pace: Pace) {
            new.ends = min(new.ends.lowerBound, pace.range.lowerBound)...max(new.ends.upperBound, pace.range.upperBound)
            new.paces.append(pace)
            place = pace.range.lowerBound
        }
        if let part = part(at: now, old) {
            new.paces.removeAll { $0 == part }
            put(Pace(range: part.range, speed: part.speed == speed ? 1 : speed))
        } else {
            // As long as somebody can see on the line, but never into the next one.
            let here = min(Self.tenth(now), old.ends.upperBound), all = old.ends.upperBound - old.ends.lowerBound
            let low = old.paces.last { $0.range.upperBound <= here + 1e-6 }?.range.upperBound ?? old.ends.lowerBound, high = old.paces.first { $0.range.lowerBound >= here }?.range.lowerBound ?? old.ends.upperBound
            var usual = Self.tenth(min(max(all / 10, 1), 60))
            if speed == 0 { usual = min(usual, Self.tenth(videoLength - Pace.least)) }
            guard usual >= Pace.shortest else { return NSSound.beep() }
            let end = min(high, here + usual)
            put(Pace(range: max(low, min(max(here, low), end - min(usual, 1)))...end, speed: speed))
        }
        new.paces.removeAll { $0.speed == 1 }
        step(to: tidied(new), from: old)
        go(to: place)
        Haptics.tap()
    }

    private static func tenth(_ time: Double) -> Double { (time * 10).rounded() / 10 }

    // A few steps back, as long as this is open.
    private var steps: [Timing] = [], undone: [Timing] = []

    private func step(to new: Timing, from old: Timing) {
        guard time(of: new).length(new.ends) >= min(Pace.least, length) - 1e-6 else { cutting = old; return NSSound.beep() }
        cutting = new
        guard new != old else { return }
        steps.append(old)
        undone = []
        showSteps()
    }

    private func showSteps() {
        state.canUndo = cutting != nil ? !steps.isEmpty : !canvas.undoActions.isEmpty
        state.canRedo = cutting != nil ? !undone.isEmpty : !canvas.redoActions.isEmpty
    }

    func undo() {
        guard let now = cutting else { return canvas.performUndo() }
        guard let last = steps.popLast() else { return }
        stop()
        undone.append(now)
        cutting = last
        showSteps()
        go(to: self.now)
    }

    func redo() {
        guard let now = cutting else { return canvas.performRedo() }
        guard let next = undone.popLast() else { return }
        stop()
        steps.append(now)
        cutting = next
        showSteps()
        go(to: self.now)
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
    private var last: Double { max(span.lowerBound, clock.film(((clock.clock(span.upperBound) / Self.step - 1e-4).rounded(.up) - 1) * Self.step)) }

    private var wish: Double?
    private var isSeeking = false

    /// Shows this moment of the film. While the hand moves only the newest wish counts.
    func go(to moment: Double) {
        guard moment.isFinite else { return }
        // Only moments that are in the video, unless somebody decides about that.
        now = min(max(span.lowerBound, clock.film(Self.rounded(clock.clock(moment)))), last)
        canvas.needsDisplay = true
        // Somebody who pulls an end works on all of them until the hand lets go.
        if pulled == nil { canvas.deselectHidden() }
        if !isPlaying { moveView() }
        showGone()
        wish = now
        seek()
    }

    /// That much of the video, not of the film.
    private func go(by seconds: Double) {
        stop()
        go(to: clock.film(clock.clock(now) + seconds))
    }

    private func seek() {
        guard !isSeeking, let time = wish else { return }
        // The player has not all of the film just now, or only some of its pictures, or it
        // still has cuts that are not there any more.
        if !isPlaying, cutting == nil ? reel != self.time : reel.skips(time) || reel.pieces(in: time...time + Self.step).contains(where: { $0.speed != 1 }) { play(by: .film) }
        wish = nil
        isSeeking = true
        let item = player.currentItem
        player.seek(to: CMTime(value: Int64((reel.clock(time) / Self.step).rounded()), timescale: 60), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] isThere in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if isThere, self.player.currentItem === item { self.canvas.film?.release() }
                self.seek()
            }
        }
    }

    /// Another film for the player: with the parts that are cut out, or without them.
    /// What was on the screen stays there until the new one has a picture.
    private func play(by time: VideoTime) {
        guard time != reel else { return }
        let item: AVPlayerItem
        if time.isPlain { item = AVPlayerItem(asset: film.asset) } else {
            guard let made = try? time.asset(picture: film.picture, sounds: film.sounds, face: film.face) else { return }
            item = AVPlayerItem(asset: made.asset)
            item.audioMix = made.mix
            item.audioTimePitchAlgorithm = .spectral
        }
        item.seekingWaitsForVideoCompositionRendering = true
        reel = time
        canvas.film?.hold()
        player.replaceCurrentItem(with: item)
        shownInFilm = nil
        showFilm()
    }

    func playOrStop() {
        guard !isPlaying else { return stop() }
        canvas.commitTextEditing()
        let wish = cutting ?? timing, time = time(of: wish)
        var start = now
        if let part = part(at: now, wish), part.isGone {
            // A little before the cut, to see how it goes over it.
            start = part.range.lowerBound > wish.ends.lowerBound ? time.film(max(time.clock(wish.ends.lowerBound), time.clock(part.range.lowerBound) - 1.5)) : wish.ends.lowerBound
        }
        if start >= min(last, wish.ends.upperBound) - Self.step { start = wish.ends.lowerBound }
        play(by: time)
        isPlaying = true
        if start != now || self.wish != nil || player.currentItem?.status != .readyToPlay { go(to: start) }
        canvas.isPlaying = true
        letGo()
        player.play()
        showGone()
        moveView()
    }

    func stop() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        canvas.isPlaying = false
        go(to: reel.film(player.currentTime().seconds))
    }

    /// What is cut out is only a shadow of itself.
    private func showGone() {
        let isGone = cutting != nil && !isPlaying && pulledTime == nil && speed == 0, value = isGone ? 0.35 : 1
        guard canvas.alphaValue != value else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = Design.reducesMotion ? 0 : 0.15; canvas.animator().alphaValue = value; over.animator().alphaValue = value }
    }

    private func played(to clock: Double) {
        guard isPlaying, !isSeeking, wish == nil, clock.isFinite else { return }
        let before = canvas.annotations.map { VideoPlan.Time(range: $0.time).share(at: now) }, moment = reel.film(clock), end = (cutting ?? timing).ends.upperBound
        // The film goes on after a cut, the video does not.
        guard moment < end || end >= length else {
            player.pause()
            return ended()
        }
        now = min(max(span.lowerBound, moment), span.upperBound)
        if canvas.annotations.map({ VideoPlan.Time(range: $0.time).share(at: now) }) != before { canvas.needsDisplay = true }
    }

    private func ended() {
        guard isPlaying else { return }
        isPlaying = false
        canvas.isPlaying = false
        go(to: cutting.map { min(last, $0.ends.upperBound - Self.step) } ?? last)
    }

    // MARK: - From when to when

    enum End { case start, end }
    private var pulled: (marks: [Annotation], old: [ClosedRange<Double>?], from: Double)?
    private var pulledTime: (old: Timing, from: Double, index: Int?)?

    /// Somebody pulls one end of what stays, or of a part of it.
    func pull(_ end: End, of index: Int?, to moment: Double) {
        guard let old = cutting else { return }
        stop()
        if pulledTime == nil { pulledTime = (old, now, index) }
        var new = old
        func moved(_ range: ClosedRange<Double>, _ limits: ClosedRange<Double>, _ short: Double) -> ClosedRange<Double> {
            let short = min(short, range.upperBound - range.lowerBound), moment = min(max(limits.lowerBound, moment), limits.upperBound)
            return end == .start ? min(moment, range.upperBound - short)...range.upperBound : range.lowerBound...max(moment, range.lowerBound + short)
        }
        var place = moment
        if let index, old.paces.indices.contains(index) {
            let range = old.paces[index].range, beside = end == .start ? index - 1 : index + 1, isBeside = old.paces.indices.contains(beside)
            // Two that touch have one end together.
            let other = isBeside ? old.paces[beside].range : nil, touches = other.map { abs(end == .start ? $0.upperBound - range.lowerBound : $0.lowerBound - range.upperBound) < 1e-6 } ?? false
            var (low, high) = (old.ends.lowerBound, old.ends.upperBound)
            if let other, end == .start { low = touches ? other.lowerBound + Pace.shortest : other.upperBound }
            if let other, end == .end { high = touches ? other.upperBound - Pace.shortest : other.lowerBound }
            let now = moved(range, min(low, high)...high, Pace.shortest)
            new.paces[index].range = now
            place = end == .start ? now.lowerBound : now.upperBound
            if touches, let other { new.paces[beside].range = end == .start ? other.lowerBound...place : place...other.upperBound }
        } else {
            new.ends = moved(old.ends, 0...length, Self.shortest)
            place = end == .start ? new.ends.lowerBound : new.ends.upperBound
        }
        // Something has to stay.
        let left = tidied(new)
        if time(of: left).length(left.ends) >= min(Pace.least, length) - 1e-6 { cutting = new }
        go(to: place)
    }

    /// Somebody pulls one end of the lit piece. The picture shows that moment.
    func pull(_ end: End, to time: Double) {
        canvas.commitTextEditing()
        if cutting != nil { return pull(end, of: nil, to: time) }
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
            // Half a second of the video, also where that is faster.
            let old = mark.time ?? 0...length, short = min(Self.shortest, length), time = min(max(span.lowerBound, time), span.upperBound)
            let first = clock.film(clock.clock(old.upperBound) - short), least = clock.film(clock.clock(old.lowerBound) + short)
            let new = end == .start ? min(time, first)...old.upperBound : old.lowerBound...max(time, least)
            // To the very ends: always there, also when the video is cut elsewhere.
            mark.time = new.lowerBound <= span.lowerBound && new.upperBound >= span.upperBound - Self.step / 2 ? (mark is BlurAnnotation ? nil : 0...length) : new
        }
        showFilm()
        showTimes()
        if let lit { go(to: end == .start ? lit.lowerBound : lit.upperBound) }
    }

    /// The hand let go. Back to where it was, when the mark can be seen there.
    func endPull() {
        if let pulledTime {
            self.pulledTime = nil
            guard let now = cutting else { return }
            step(to: tidied(now), from: pulledTime.old)
            // Back into the part somebody works on. An end stays where it is seen.
            let place = self.now, isInside = part(at: pulledTime.from, now).map { $0.range.contains(place) } ?? false
            return go(to: isInside ? pulledTime.from : place)
        }
        guard let pulled else { return }
        self.pulled = nil
        canvas.recordTimes(pulled.marks, from: pulled.old)
        if let lit, lit.contains(pulled.from) { go(to: pulled.from) } else { canvas.deselectHidden() }
    }

    /// Where the line likes to stop.
    var places: [Double] {
        if let cutting { return cutting.paces.flatMap { [$0.range.lowerBound, $0.range.upperBound] } + [cutting.ends.lowerBound, cutting.ends.upperBound] }
        return (others.map(\.range) + [lit].compactMap { $0 }).map(\.lowerBound)
    }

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
            go(by: (event.keyCode == 123 ? -1 : 1) * (mods.contains(.shift) ? 1 : 2 * Self.step))
        default: return tools.choose(key)
        }
        return true
    }

    /// While the time is changed only a few keys mean something.
    private func handleCut(_ event: NSEvent) -> Bool {
        let key = KeyNames.latin(event), mods = event.modifierFlags.intersection([.command, .option, .control])
        if mods == .command, key == "z" {
            if event.modifierFlags.contains(.shift) { redo() } else { undo() }
            return true
        }
        // The ways out take the cut as it is, and what belongs to macOS still works.
        guard mods.isEmpty else { return mods == .command && !["c", "s", "w", "q", "h", "m"].contains(event.charactersIgnoringModifiers) }
        switch event.keyCode {
        case 36, 76: applyCut()
        case 53: cancelCut()
        case 49: if !event.isARepeat { playOrStop() }
        // Twice is not back again: nobody expects that of this key.
        case 51, 117: if !event.isARepeat, speed != 0 { set(speed: 0) }
        case 123, 124: go(by: (event.keyCode == 123 ? -1 : 1) * (event.modifierFlags.contains(.shift) ? 1 : 2 * Self.step))
        default: if !event.isARepeat, let speed = Pace.speeds.first(where: { key == "\(Int($0))" }) { set(speed: speed) }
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
                HStack(spacing: 2) {
                    PaceButton(editor: editor, speed: 0, hint: "Cut out a part from here on", keys: "\u{232B}") { Label("Cut out", systemImage: "scissors") }
                    Divider().frame(height: 18).padding(.horizontal, 4)
                    // Or people take the numbers for the zoom.
                    Image(systemName: "forward.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6)).padding(.horizontal, 6).accessibilityHidden(true)
                    ForEach(Pace.speeds, id: \.self) { speed in
                        PaceButton(editor: editor, speed: speed, hint: "\(Int(speed)) times as fast from here on", keys: "\(Int(speed))") { Text("\(Int(speed))\u{00D7}").monospacedDigit() }
                    }
                }
                Button("Done", action: editor.applyCut).buttonStyle(.ink(.filled, height: 32)).padding(.leading, 4)
            }
            .padding(6)
            .frame(height: RecordingEditorView.bar)
            .floatingBar()
        }
    }
}

/// What happens to the part of the film where the line stands. Lit when that is so.
private struct PaceButton<Words: View>: View {
    @ObservedObject var editor: RecordingEditor
    let speed: Double
    let hint: LocalizedStringResource
    let keys: String
    @ViewBuilder let words: Words

    var body: some View {
        let isLit = editor.speed == speed
        Hover { hovered in
            Button { editor.set(speed: speed) } label: {
                words
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 38, minHeight: 32)
                    // Lit, not filled: the filled one is Done.
                    .background(Capsule().fill(.white.opacity(isLit ? 0.28 : hovered ? 0.14 : 0)))
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
        .hint(isLit ? "As it was filmed" : hint, isLit && speed == 0 ? nil : keys)
        .accessibilityAddTraits(isLit ? .isSelected : [])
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
