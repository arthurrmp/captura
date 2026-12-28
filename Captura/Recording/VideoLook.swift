import AppKit
import Metal

/// What a person changed in a recording. The film itself never changes: the
/// file is always made from the film and this.
struct VideoLook: Codable, Equatable, Sendable {
    /// Closer where somebody clicked.
    var zooms = false
    /// How close, as somebody chose it. Nil without the zoom, and in videos of an
    /// older Captura.
    var closer: Double?
    var edits = VideoEdits()

    var isPlain: Bool { !zooms && edits.isEmpty }
}

/// The part that stays, of the picture and of the time, and marks that come and
/// go. In points of the whole film, from the bottom left, like in the picture
/// editor.
struct VideoEdits: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        var mark: CodableAnnotation
        /// Seconds in the film. Nil: always, also when the film gets longer or
        /// shorter.
        var time: ClosedRange<Double>?
    }

    var crop: CGRect?
    /// In the order they were drawn.
    var marks: [Mark] = []
    /// Seconds in the film. Nil: from the start to the end.
    var cut: ClosedRange<Double>?
    /// Parts in the middle that are cut out, or faster. In order, inside of `cut`.
    var paces: [Pace] = []
    /// Where the person is, when they were filmed. Nil: left out.
    var face: Face?
    /// With the shortcuts that were pressed.
    var keys = false

    var isEmpty: Bool { crop == nil && marks.isEmpty && cut == nil && paces.isEmpty && face == nil && !keys }
    /// It hides something: the file without it must not leave the app.
    var hides: Bool { crop != nil || cut != nil || paces.contains(where: \.isGone) || marks.contains { $0.mark.kind == .blur } }
}

extension VideoEdits {
    /// It takes something away that is in the other one.
    func hides(from old: VideoEdits) -> Bool { hides || old.face != nil && face == nil || old.keys && !keys }

    /// `length` of the film.
    func time(_ length: Double) -> VideoTime { VideoTime(paces, length: length) }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        crop = try values.decodeIfPresent(CGRect.self, forKey: .crop)
        marks = try values.decode([Mark].self, forKey: .marks)
        cut = try values.decodeIfPresent(ClosedRange<Double>.self, forKey: .cut)
        // An older Captura could only cut the ends.
        paces = try values.decodeIfPresent([Pace].self, forKey: .paces) ?? []
        // Nor did it film a person, or know a shortcut.
        face = try values.decodeIfPresent(Face.self, forKey: .face)
        keys = try values.decodeIfPresent(Bool.self, forKey: .keys) ?? false
    }
}

/// A look, ready to be drawn: every place in pixels, every mark a picture.
/// The player and the file are both made from this, so they are the same.
struct VideoPlan: Sendable {
    /// When a mark is there, in seconds.
    struct Time: Sendable {
        /// Outside of the time of a mark, so that all of that time shows it.
        static let fade = 0.2
        /// One picture of the finished video.
        static let step = 1.0 / 60

        /// Nil: always.
        var range: ClosedRange<Double>?
        /// Not a cover: half a cover shows what is under it.
        var fades = true

        /// How much of the mark is there, from 0 to 1.
        func share(at time: Double) -> Double {
            guard let range else { return 1 }
            guard fades else { return time > range.lowerBound - Self.step / 2 && time < range.upperBound + Self.step / 2 ? 1 : 0 }
            return max(0, min(1, (time - range.lowerBound) / Self.fade + 1, (range.upperBound - time) / Self.fade + 1))
        }

        /// It comes or goes about now. A cover too: the film may have no new
        /// picture at that moment.
        func isChanging(at time: Double) -> Bool {
            guard let range else { return false }
            let before = fades ? Self.fade : 2 * Self.step
            return range.lowerBound - before < time && time < range.lowerBound + Self.step
                || range.upperBound - Self.step < time && time < range.upperBound + before + Self.step
        }
    }

    enum Ink: @unchecked Sendable {
        /// Averages of blocks of this many pixels, smoothed.
        case blur(block: Double)
        /// Red, green and blue, from 0 to 1.
        case solid(SIMD3<Float>)
        case highlight(SIMD3<Float>)
        case picture(MTLTexture)
        /// Darker everywhere but in these.
        case dark([Light])
    }

    /// A place in the light, in pixels of the film from the top left.
    struct Light: Sendable { var box: CGRect, radius: Double, time: Time }

    struct Layer: Sendable {
        var ink: Ink
        /// Pixels of the film, from the top left. Even numbers, because colors
        /// are stored for two by two pixels.
        var place: (x: Int, y: Int, width: Int, height: Int)
        /// Each light has its own.
        var time: Time

        private var times: [Time] { if case .dark(let lights) = ink { lights.map(\.time) } else { [time] } }
        func share(at time: Double) -> Double { times.reduce(0) { max($0, $1.share(at: time)) } }
        func isChanging(at time: Double) -> Bool { times.contains { $0.isChanging(at: time) } }
        /// How often it comes and goes.
        var visits: Int { times.count { $0.range != nil } }
    }

    /// Pixels of the film that every place is meant for. Nil without marks.
    let film: CGSize?
    /// Pixels of the result.
    let size: CGSize
    /// What is shown of the film, from 0 to 1, from the top left.
    let part: CGRect
    let camera: ZoomCamera
    /// Bottom first.
    let layers: [Layer]
    /// The time that stays. Every other time here counts from the start of the
    /// film, also when that is cut off.
    let cut: ClosedRange<Double>?
    /// When that is in the video. Only the camera goes by this clock: it must not
    /// hurry where the video does.
    let time: VideoTime

    /// The person, over what the camera shows. Not in the film.
    let face: Face?
    /// Shortcuts, over everything.
    let signs: [Sign]

    struct Sign: @unchecked Sendable {
        var sign: PressedKeys.Sign
        var ink: MTLTexture
        /// Pixels of the result, from the top left.
        var place: (x: Int, y: Int, width: Int, height: Int)
        var box: CGRect { CGRect(x: place.x, y: place.y, width: place.width, height: place.height) }
    }

    /// The film as it is, in this size.
    init(
        size: CGSize, film: CGSize? = nil, part: CGRect = ZoomCamera.whole, camera: ZoomCamera = ZoomCamera(), layers: [Layer] = [], cut: ClosedRange<Double>? = nil, time: VideoTime = .film,
        face: Face? = nil, signs: [Sign] = []
    ) {
        self.face = face
        self.signs = signs
        self.time = time
        self.cut = cut
        self.film = film
        self.size = size
        self.part = part
        self.camera = camera
        self.layers = layers
    }

    func view(at time: Double) -> CGRect {
        let view = camera.view(at: self.time.clock(time))
        guard part != ZoomCamera.whole else { return view }
        return CGRect(x: part.minX + view.minX * part.width, y: part.minY + view.minY * part.height, width: view.width * part.width, height: view.height * part.height)
    }

    /// Something moves, also while the film stands still.
    func isMoving(at time: Double) -> Bool {
        let clock = self.time.clock(time)
        if camera.isMoving(at: clock) || layers.contains(where: { $0.isChanging(at: time) }) || signs[near(clock)].contains(where: { $0.sign.isChanging(at: clock) }) { return true }
        return faceBox(at: time) != faceBox(at: time - Time.step)
    }

    /// Where the person is, in pixels of the result.
    func faceBox(at time: Double) -> CGRect? { face?.box(at: self.time.clock(time), self.time, in: size) }
    /// The shortcuts around this moment. In hours there are thousands, and every picture asks.
    private func near(_ clock: Double) -> Range<Int> {
        var (low, high) = (0, signs.count)
        while low < high {
            let middle = (low + high) / 2
            if signs[middle].sign.start <= clock { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 2)..<min(signs.count, low + 2)
    }
    /// What is shown of the shortcuts, and how much of it.
    func sign(at time: Double) -> (sign: Sign, share: Double)? {
        let clock = self.time.clock(time)
        return signs[near(clock)].first { $0.sign.start <= clock + 1e-6 && clock < $0.sign.end - 1e-6 }.map { ($0, $0.sign.share(at: clock)) }
    }

    /// The film as it is, only perhaps in another size and shorter.
    var isPlain: Bool { part == ZoomCamera.whole && camera.steps.isEmpty && layers.isEmpty && time.isPlain && face == nil && signs.isEmpty }

    /// How long the video is that comes out of these seconds of the film.
    func length(_ all: Double) -> Double { time.length(cut ?? 0...max(all, 0)) }

    /// Seconds in which every picture is new. Those of the person not counted: they
    /// are only in one place.
    var movingLength: Double { camera.movingLength + Double(layers.reduce(0) { $0 + $1.visits }) * 2 * Time.fade + Double(signs.count) * Time.fade }
}

extension VideoPlan {
    /// The part that a crop leaves, on whole pixels of the file.
    static func part(_ crop: CGRect?, points: CGSize, size: CGSize) -> (part: CGRect, size: CGSize) {
        guard let crop, points.width > 0, points.height > 0 else { return (ZoomCamera.whole, size) }
        func even(_ value: Double) -> Double { (value / 2).rounded() * 2 }
        func side(_ low: Double, _ length: Double, of all: Double) -> (Double, Double) {
            let length = min(all, max(smallest, even(length)))
            return (min(max(0, even(low)), all - length), length)
        }
        let (x, width) = side(crop.minX / points.width * size.width, crop.width / points.width * size.width, of: size.width)
        let (y, height) = side((points.height - crop.maxY) / points.height * size.height, crop.height / points.height * size.height, of: size.height)
        return (CGRect(x: x / size.width, y: y / size.height, width: width / size.width, height: height / size.height), CGSize(width: width, height: height))
    }

    /// Pixels. Smaller videos cannot be played everywhere.
    private static let smallest = 64.0

    /// Which marks are drawn into the video. While somebody draws, the canvas
    /// over it shows the others.
    enum Marks { case all, inPicture }

    @MainActor
    init(_ entry: ZoomStore.Entry, _ look: VideoLook, marks: Marks = .all) throws {
        let points = entry.activity.points, (part, size) = Self.part(look.edits.crop, points: points, size: entry.size)
        let painter = ZoomPainter.shared, scale = CGSize(width: entry.film.width / max(points.width, 1), height: entry.film.height / max(points.height, 1))
        let all: [(mark: Annotation, time: Time)] = try look.edits.marks.map { item in
            // Never quietly without it: it can be a cover.
            guard let mark = AnnotationStore.decode(item.mark) else { throw CocoaError(.coderReadCorrupt) }
            return (mark, Time(range: item.time, fades: !(mark is BlurAnnotation)))
        }
        var camera = ZoomCamera()
        if look.zooms { camera = Self.way(entry, look, all.map { ($0.mark, $0.time.range) })() }
        // As on a picture: covers first and the strongest last, then what else
        // belongs to the picture, then what lies on it.
        let covers = EditorCanvasView.covers(in: all.map(\.mark)), others = all.filter { !($0.mark is BlurAnnotation) }
        var layers: [Layer] = covers.compactMap { cover in
            all.first { $0.mark === cover }.flatMap { item in
                Self.place(cover.bounds, points, scale, entry.film).map {
                    Layer(ink: cover.isSolid ? .solid(Self.rgb(cover.color)) : .blur(block: Self.block(cover) * scale.width), place: $0, time: item.time)
                }
            }
        }
        for item in others where item.mark is HighlightAnnotation {
            guard let place = Self.place(item.mark.bounds, points, scale, entry.film) else { continue }
            layers.append(Layer(ink: .highlight(Self.rgb(item.mark.color)), place: place, time: item.time))
        }
        let lights = others.compactMap { item in
            (item.mark as? SpotlightAnnotation).flatMap { spot -> Light? in
                // Outside the crop it would only darken all of the video.
                if let crop = look.edits.crop, spot.bounds.isGone(in: crop) { return nil }
                return Light(box: CGRect(
                    x: spot.bounds.minX * scale.width, y: (points.height - spot.bounds.maxY) * scale.height, width: spot.bounds.width * scale.width, height: spot.bounds.height * scale.height
                ), radius: spot.radius * scale.width, time: item.time)
            }
        }
        if !lights.isEmpty {
            layers.append(Layer(ink: .dark(lights), place: (0, 0, Int(entry.film.width / 2) * 2, Int(entry.film.height / 2) * 2), time: Time(range: nil)))
        }
        if marks == .all, let painter {
            for item in others where !item.mark.staysInPicture {
                let ink = item.mark.inkBounds.insetBy(dx: -8 / scale.width, dy: -8 / scale.height)
                guard let place = Self.place(ink, points, scale, entry.film) else { continue }
                guard let picture = Self.picture(item.mark, points, scale, place), let texture = painter.texture(picture) else { throw RecordingError.noFrames }
                layers.append(Layer(ink: .picture(texture), place: place, time: item.time))
            }
        }
        let time = look.edits.time(entry.length), face = marks == .all && entry.face != nil ? look.edits.face : nil
        self.init(
            size: size, film: entry.film, part: part, camera: camera, layers: layers, cut: look.edits.cut, time: time, face: face,
            signs: marks == .all && look.edits.keys ? Self.signs(entry.activity.keys, time, from: time.clock(look.edits.cut?.lowerBound ?? 0), until: time.clock(look.edits.cut?.upperBound ?? entry.length), face, size) : []
        )
    }

    /// The shortcuts as pictures.
    static func signs(_ keys: [PressedKeys.Press], _ time: VideoTime, from start: Double = 0, until end: Double, _ face: Face?, _ size: CGSize) -> [Sign] {
        guard !keys.isEmpty, let painter = ZoomPainter.shared else { return [] }
        var inks: [[String]: MTLTexture] = [:]
        return PressedKeys.signs(keys, time, from: start, until: end).compactMap { sign in
            guard let ink = inks[sign.words] ?? PressedKeys.picture(sign.words, height: PressedKeys.height(in: size), space).flatMap(painter.texture), CGFloat(ink.width) <= size.width, CGFloat(ink.height) <= size.height else { return nil }
            inks[sign.words] = ink
            let box = PressedKeys.box(CGSize(width: ink.width, height: ink.height), in: size, face: face?.box(at: sign.start, time, in: size))
            return Sign(sign: sign, ink: ink, place: (max(0, Int(box.minX / 2) * 2), max(0, Int(box.minY / 2) * 2), ink.width, ink.height))
        }
    }

    /// The zoom with these marks. Finding its way takes a moment in a recording of
    /// an hour, so that can happen somewhere else.
    @MainActor
    static func way(_ entry: ZoomStore.Entry, _ look: VideoLook, _ marks: [(mark: Annotation, time: ClosedRange<Double>?)]) -> @Sendable () -> ZoomCamera {
        let points = entry.activity.points, (part, size) = part(look.edits.crop, points: points, size: entry.size)
        let guests = marks.filter { !($0.mark is BlurAnnotation) }.map { item in
            let ink = item.mark.inkBounds
            let box = CGRect(x: ink.minX / points.width, y: 1 - ink.maxY / points.height, width: ink.width / points.width, height: ink.height / points.height)
            return ZoomCamera.Guest(box: CGRect(
                x: (box.minX - part.minX) / part.width, y: (box.minY - part.minY) / part.height, width: box.width / part.width, height: box.height / part.height
            ), start: item.time?.lowerBound ?? 0, end: item.time?.upperBound ?? entry.length)
        }
        return { entry.camera(part, size, closer: look.closer, keeping: guests, cut: look.edits.cut, time: look.edits.time(entry.length)) }
    }

    /// In points. Coarser than on a picture: when a page moves under a blur,
    /// every moment shows a little more, and together they can be read. Over one
    /// line of text it is one row of blocks.
    private static func block(_ cover: BlurAnnotation) -> Double {
        max(24, cover.blockSize, min(60, cover.bounds.width, cover.bounds.height))
    }

    /// Outward to even pixels, and inside the film.
    private static func place(_ bounds: CGRect, _ points: CGSize, _ scale: CGSize, _ film: CGSize) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.minX.isFinite, bounds.minY.isFinite else { return nil }
        func ends(_ low: Double, _ high: Double, _ all: Double) -> (Int, Int) {
            (Int((max(low, 0) / 2 + 0.001).rounded(.down)) * 2, Int(min((min(high, all) / 2 - 0.001).rounded(.up) * 2, (all / 2).rounded(.down) * 2)))
        }
        guard bounds.maxX > 0, bounds.maxY > 0, bounds.minX < points.width, bounds.minY < points.height else { return nil }
        let (left, right) = ends(bounds.minX * scale.width, bounds.maxX * scale.width, film.width)
        let (top, bottom) = ends((points.height - bounds.maxY) * scale.height, (points.height - bounds.minY) * scale.height, film.height)
        return right > left && bottom > top ? (left, top, right - left, bottom - top) : nil
    }

    /// The colors of the film: ScreenCaptureKit gives them in this space, and the
    /// player reads them so.
    static let space = CGColorSpace(name: CGColorSpace.coreMedia709)!

    private static func rgb(_ color: NSColor) -> SIMD3<Float> {
        let parts = color.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil)?.components ?? [0, 0, 0]
        return SIMD3(Float(parts[0]), Float(parts[1]), Float(parts[2]))
    }

    /// The mark alone, in the sharpness of the film.
    @MainActor
    private static func picture(_ mark: Annotation, _ points: CGSize, _ scale: CGSize, _ place: (x: Int, y: Int, width: Int, height: Int)) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: place.width, height: place.height, bitsPerComponent: 8, bytesPerRow: place.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.translateBy(x: -CGFloat(place.x), y: -(points.height * scale.height - CGFloat(place.y + place.height)))
        context.scaleBy(x: scale.width, y: scale.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        mark.draw(in: context, imageSize: points)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

extension RecordingActivity {
    /// The clicks as they are in one part of the picture.
    func inside(_ part: CGRect) -> RecordingActivity {
        guard part != ZoomCamera.whole else { return self }
        return RecordingActivity(items: items.compactMap { item in
            let box = CGRect(
                x: (item.box.minX - part.minX) / part.width, y: (item.box.minY - part.minY) / part.height,
                width: item.box.width / part.width, height: item.box.height / part.height
            )
            // Not `intersects`: a click has no size.
            guard box.maxX >= 0, box.maxY >= 0, box.minX <= 1, box.minY <= 1 else { return nil }
            func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
            var item = item
            item.box = CGRect(x: clamp(box.minX), y: clamp(box.minY), width: clamp(box.maxX) - clamp(box.minX), height: clamp(box.maxY) - clamp(box.minY))
            return item
        }, path: path.map { spot in
            // Outside of the part it waits at the edge.
            func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
            return Spot(time: spot.time, place: CGPoint(x: clamp((spot.place.x - part.minX) / part.width), y: clamp((spot.place.y - part.minY) / part.height)))
        }, points: CGSize(width: points.width * part.width, height: points.height * part.height))
    }
}
