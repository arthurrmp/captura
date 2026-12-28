import AppKit
import AVFoundation

/// Turns the raw capture into the file people get, and looks after leftovers.
enum RecordingFiles {
    /// Raw captures live here until they are finished.
    static var workingDirectory: URL {
        let base = TestRun.isActive ? TestRun.folder : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Captura/Recording in progress", isDirectory: true)
    }

    static func newRawURL() throws -> URL {
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        return workingDirectory.appendingPathComponent("\(CaptureName.timestamp(Date())).mov")
    }

    /// What the camera films beside `raw`. In a folder of its own: it is no recording.
    static func face(of raw: URL) -> URL { workingDirectory.appendingPathComponent("Camera", isDirectory: true).appendingPathComponent(raw.lastPathComponent) }

    /// Films of the camera whose recording is gone.
    static func dropLonelyFaces() {
        let folder = workingDirectory.appendingPathComponent("Camera", isDirectory: true), manager = FileManager.default
        for file in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if !manager.fileExists(atPath: workingDirectory.appendingPathComponent(file.lastPathComponent).path) { try? manager.removeItem(at: file) }
        }
    }

    /// A film of the camera that cannot be added to its video: it stays beside that, as a
    /// video of its own. False when it could only go to the Trash.
    static func keep(face film: URL, beside video: URL) async -> Bool {
        let name = "\(video.deletingPathExtension().lastPathComponent) (\(String(localized: "Camera")))"
        do { try FileManager.default.moveItem(at: film, to: unusedURL(video.deletingLastPathComponent(), name, "mov")) } catch {
            _ = try? await NSWorkspace.shared.recycle([film])
            return false
        }
        return true
    }

    /// Almost always mp4. A recording that could not be converted stays what it is.
    static func kind(_ file: URL) -> AVFileType { file.pathExtension.lowercased() == "mov" ? .mov : .mp4 }

    /// Marks a raw file as in use for as long as this process lives, so a
    /// second Captura does not take a running recording for a crashed one.
    /// The system drops the lock by itself when the process dies.
    final class Lock {
        private let file: Int32
        private let path: String

        init?(_ raw: URL) {
            path = raw.path + ".lock"
            file = open(path, O_CREAT | O_RDWR, 0o600)
            guard file >= 0 else { return nil }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(file); return nil }
        }

        func release() { unlink(path) }

        deinit { if file >= 0 { Darwin.close(file) } }
    }

    /// The chosen folder, or the first other one that can be written: a
    /// recording must not depend on an external drive still being there.
    private static func usableFolder(_ wanted: URL) throws -> URL {
        let manager = FileManager.default
        let others = [FileManager.SearchPathDirectory.moviesDirectory, .desktopDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        for folder in [wanted] + others {
            guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                  manager.isWritableFile(atPath: folder.path) else { continue }
            return folder
        }
        throw CocoaError(.fileWriteNoPermission)
    }

    /// Finishes `raw` into an MP4 in `directory`. The raw file is removed only
    /// after the result exists. When there is no room for a second copy, or
    /// converting fails, the raw file itself is moved there: it plays too.
    /// `source` is the app of the recorded window, for the name.
    static func finish(raw: URL, in wanted: URL, source: String? = nil, date: Date = Date()) async throws -> URL {
        let manager = FileManager.default
        let directory = try usableFolder(wanted)
        let name = CaptureName.make(source, fallback: String(localized: "Recording"), date: date)
        let size = (try? manager.attributesOfItem(atPath: raw.path)[.size] as? Int64) ?? 0
        let temporary = raw.deletingPathExtension().appendingPathExtension("mp4")
        try? manager.removeItem(at: temporary)
        if freeSpace(at: workingDirectory) > size + 100_000_000 {
            do {
                try await convert(raw, to: temporary)
                let result = unusedURL(directory, name, "mp4")
                try manager.moveItem(at: temporary, to: result)
                try? manager.removeItem(at: raw)
                return result
            } catch {
                AppState.debugLog("recording conversion failed, keeping the raw file: \(error)")
                try? manager.removeItem(at: temporary)
            }
        }
        let result = unusedURL(directory, name, "mov")
        try manager.moveItem(at: raw, to: result)
        return result
    }

    /// Recordings cut short by a crash or a power loss.
    static func leftovers() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: workingDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "mov" }
    }

    /// Saves what can be saved of a leftover. Returns nil when there was
    /// nothing to save, or when another Captura is still recording it.
    static func recoverLeftover(_ raw: URL, in directory: URL) async -> URL? {
        guard let lock = Lock(raw) else { return nil }
        defer { lock.release() }
        return await recover(raw, in: directory)
    }

    /// Files without a single readable frame go to the Trash.
    static func recover(_ raw: URL, in directory: URL, source: String? = nil) async -> URL? {
        let asset = AVURLAsset(url: raw)
        guard let length = try? await asset.load(.duration), length.seconds > 0.1,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            _ = try? await NSWorkspace.shared.recycle([raw])
            return nil
        }
        let date = (try? raw.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        return try? await finish(raw: raw, in: directory, source: source, date: date)
    }

    static func freeSpace(at wanted: URL) -> Int64 {
        // A folder that does not exist yet has no answer; its parent has.
        var url = wanted
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The "important usage" number includes what macOS can purge; it reads
        // zero on some volumes, where the plain number is the honest one.
        return max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
    }

    static func unusedURL(_ directory: URL, _ name: String, _ ext: String) -> URL { CaptureName.unused(name, ext, in: directory) }

    // MARK: - Converting

    private static func convert(_ source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        if sounds.count > 1 {
            // Two tracks (Mac sound and voice) would play as only one of them
            // in browsers and chat apps.
            try await mix(asset, sounds: sounds, to: destination)
        } else {
            try await export(asset, range: nil, to: destination)
        }
    }

    /// Copies without re-encoding, optionally only a part. For cutting use
    /// `VideoTrimmer`: a copied part can bring along what was cut off.
    static func export(_ asset: AVAsset, range: CMTimeRange?, to destination: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingError.writer(nil)
        }
        session.shouldOptimizeForNetworkUse = true
        if let range { session.timeRange = range }
        try await session.export(to: destination, as: kind(destination))
    }

    private static func mix(_ asset: AVAsset, sounds: [AVAssetTrack], to destination: URL) async throws {
        guard let picture = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let format = try await picture.load(.formatDescriptions).first
        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: picture, outputSettings: nil)
        videoOut.alwaysCopiesSampleData = false
        let audioOut = AVAssetReaderAudioMixOutput(audioTracks: sounds, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(videoOut)
        reader.add(audioOut)

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000,
        ])
        for input in [videoIn, audioIn] {
            input.expectsMediaDataInRealTime = false
            writer.add(input)
        }
        guard reader.startReading() else { throw RecordingError.writer(reader.error) }
        guard writer.startWriting() else { throw RecordingError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            for (output, input) in [(videoOut as AVAssetReaderOutput, videoIn), (audioOut, audioIn)] {
                let pump = Pump(output: output, input: input, writer: writer)
                group.addTask { await pump.run() }
            }
        }
        if reader.status == .failed { writer.cancelWriting(); throw RecordingError.writer(reader.error) }
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writer(writer.error) }
    }

    /// Moves samples from a reader to a writer until there are none left. It
    /// also ends when the writer fails: waiting for a callback that a failed
    /// writer never sends would leave "Saving" on screen forever.
    struct Pump: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        let writer: AVAssetWriter

        func run() async {
            while writer.status == .writing {
                guard input.isReadyForMoreMediaData else {
                    try? await Task.sleep(for: .milliseconds(3))
                    continue
                }
                guard let sample = output.copyNextSampleBuffer(), input.append(sample) else { break }
            }
            if writer.status == .writing { input.markAsFinished() }
        }
    }
}
