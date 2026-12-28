import AVFoundation

/// Adds the zoom, the person and the shortcuts while the recording still runs, some seconds behind it, so that
/// little is left to do when it stops. What it makes is only a proposal: a later click
/// can change where the view was, and `VideoPieces` takes only what is still right.
actor ZoomAhead {
    struct Piece: Sendable { var url: URL, start: CMTime, end: CMTime, plan: VideoPlan }
    struct Made: Sendable { var folder: URL, pieces: [Piece], closer: Double? }

    private let recorder: ScreenRecorder
    /// Nil without the zoom.
    private let closer: Double?
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("captura-ahead-\(UUID().uuidString)", isDirectory: true)
    private var pieces: [Piece] = []
    private var work: Task<Void, Never>?
    #if DEBUG
    private(set) var notes: [String] = []
    #endif

    /// Behind the recording: the view looks a little ahead, so the last moments
    /// are not decided yet.
    private static let behind = 4.0
    /// Short pieces do not pay, and a long one would be lost when it stops.
    private static let shortest = 4.0, longest = 12.0

    init(_ recorder: ScreenRecorder, closer: Double?) {
        self.recorder = recorder
        self.closer = closer
    }

    func start() {
        guard work == nil, ZoomPainter.shared != nil else { return }
        work = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let isBusy = (try? await self.next()) ?? false
                if !isBusy { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    /// Ends it, and gives what there is. The recording has stopped: nobody should
    /// wait for the piece that is being made.
    func finish() async -> Made {
        work?.cancel()
        await work?.value
        work = nil
        return Made(folder: folder, pieces: pieces, closer: closer)
    }

    func throwAway() async {
        _ = await finish()
        try? FileManager.default.removeItem(at: folder)
    }

    /// One more piece. False when there is nothing to do now.
    private func next() async throws -> Bool {
        // The recording comes first, always.
        let info = ProcessInfo.processInfo
        guard recorder.lostPictures == 0, !info.isLowPowerModeEnabled, info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
              RecordingFiles.freeSpace(at: folder) > 2_000_000_000, let painter = ZoomPainter.shared else { return false }
        let raw = recorder.rawURL, start = pieces.last?.end ?? .zero
        let asset = AVURLAsset(url: raw)
        let there = try await asset.load(.duration).seconds
        guard there - Self.behind - start.seconds >= Self.shortest, let film = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) else { return false }
        let size = recorder.fileSize, face = recorder.face
        guard let stamp = ZoomStore.FileStamp(raw) else { return false }
        // The camera is a file of its own, which grows by itself. Until it is gone.
        var filmed = Double.infinity
        if face != nil, !(await recorder.hasWholeFace()) {
            guard let length = try? await AVURLAsset(url: RecordingFiles.face(of: raw)).load(.duration).seconds, length - 0.1 - start.seconds >= Self.shortest else { return false }
            filmed = length
        }
        let entry = ZoomStore.Entry(activity: recorder.finishedActivity, length: there, film: film, size: size, quality: recorder.settings.quality.rawValue, file: stamp)
        let camera = closer.map { entry.camera(ZoomCamera.whole, size, closer: $0) } ?? ZoomCamera()
        // When it goes back out is only known once some quiet time has passed.
        let open = camera.steps.last { $0.side == 1 && $0.time + 5 > there }?.time ?? .infinity
        let end = min(there - Self.behind, open - 0.2, start.seconds + Self.longest, filmed - 0.1)
        guard end - start.seconds >= Self.shortest else { return false }
        let began = Date()
        let plan = VideoPlan(
            size: size, film: film, camera: camera, face: face, signs: VideoPlan.signs(entry.activity.keys, .film, until: there + 10, face, size)
        ), stop = CMTime(seconds: end, preferredTimescale: 600)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(pieces.count).mp4")
        try? FileManager.default.removeItem(at: url)
        let zoom = VideoTrimmer.Zoom(plan: plan, bitRate: ZoomStore.bitRate(entry, plan, filmBytes: stamp.bytes, in: start.seconds...end), painter: painter, face: face == nil ? nil : RecordingFiles.face(of: raw))
        try await VideoTrimmer.piece(asset, zoom, start: start, end: stop, into: url)
        try Task.checkCancellation()
        #if DEBUG
        notes.append(String(format: "%.1f-%.1f at %.1f in %.2f s", start.seconds, end, there, Date().timeIntervalSince(began)))
        #endif
        pieces.append(Piece(url: url, start: start, end: stop, plan: plan))
        return true
    }
}
