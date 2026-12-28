import AVFoundation
import CoreAudio
import SwiftUI

/// Reads how loud the microphone is, and notices when it is dead. Fed with the
/// sound that arrives anyway; knows nothing about devices.
struct SoundMeter {
    /// 0 to 1, for the icon. Rises at once and falls softly, like a needle.
    private(set) var level = 0.0
    private var addedAt = 0.0
    private var heardAt: Double?
    private var hasHeard = false

    /// A quiet room still hisses. Only what is below the smallest step of
    /// 16-bit sound is silence: a muted or taken-away microphone.
    private static let silence: Float = 0.000_015
    /// Bluetooth needs a moment to wake up. Later, some headsets close the
    /// gap between two sentences completely.
    private static let patienceAtStart = 5.0, patienceLater = 12.0

    mutating func add(peak: Float, at time: Double) {
        if heardAt == nil { heardAt = time }
        if peak > Self.silence { heardAt = time; hasHeard = true }
        let decibels = Double(20 * log10(max(peak, 0.000_001)))
        level = max(min(max((decibels + 50) / 44, 0), 1), level * exp((addedAt - time) * 7))
        addedAt = time
    }

    /// Counting starts again: at the start, and after a pause.
    mutating func restart(at time: Double) { heardAt = time }

    /// True after some seconds without any sound, or without any samples.
    func hearsNothing(at time: Double) -> Bool {
        guard let heardAt else { return false }
        return time - heardAt > (hasHeard ? Self.patienceLater : Self.patienceAtStart)
    }

    /// The loudest sample, 0 to 1. Nil when the format is unknown.
    static func peak(of sample: CMSampleBuffer) -> Float? {
        guard let format = sample.formatDescription?.audioStreamBasicDescription, format.mFormatID == kAudioFormatLinearPCM else { return nil }
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        return try? sample.withAudioBufferList { list, _ in
            var peak: Float = 0
            for buffer in list {
                guard let data = buffer.mData else { continue }
                let bytes = Int(buffer.mDataByteSize)
                switch (isFloat, format.mBitsPerChannel) {
                case (true, 32):
                    for value in UnsafeRawBufferPointer(start: data, count: bytes).bindMemory(to: Float.self) { peak = max(peak, abs(value)) }
                case (false, 16):
                    for value in UnsafeRawBufferPointer(start: data, count: bytes).bindMemory(to: Int16.self) { peak = max(peak, abs(Float(value) / 32_768)) }
                case (false, 32):
                    for value in UnsafeRawBufferPointer(start: data, count: bytes).bindMemory(to: Int32.self) { peak = max(peak, abs(Float(value) / 2_147_483_648)) }
                default: return nil
                }
            }
            return peak
        }
    }
}

/// Brings sound into the format of the first buffer. A headset that comes or
/// goes can change it, and a writer that suddenly gets another format gives up
/// and takes the video with it.
final class SoundConverter {
    private var wanted: AVAudioFormat?
    private var converter: AVAudioConverter?

    /// The same buffer when it already fits, nil when it cannot be used.
    func convert(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let description = sample.formatDescription, description.mediaType == .audio else { return nil }
        guard let format = Self.format(description) else { return nil }
        if format.channelCount > 2 {
            return Self.buffer(sample, format).flatMap(Self.mixed).flatMap { Self.sample($0, at: sample.presentationTimeStamp) }.flatMap(convert)
        }
        guard let wanted else { self.wanted = format; return sample }
        if Self.isSame(format, wanted) { converter = nil; return sample }
        // The settled format once more may come with another layout only.
        if converter.map({ !Self.isSame($0.inputFormat, format) }) ?? true {
            converter = AVAudioConverter(from: format, to: wanted)
            converter?.downmix = wanted.channelCount < format.channelCount
        }
        guard let converter, let input = Self.buffer(sample, format), let output = AVAudioPCMBuffer(
            pcmFormat: wanted, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * wanted.sampleRate / format.sampleRate) + 64
        ) else { return nil }
        var isGiven = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            state.pointee = isGiven ? .noDataNow : .haveData
            defer { isGiven = true }
            return isGiven ? nil : input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return Self.sample(output, at: sample.presentationTimeStamp)
    }

    private static func buffer(_ sample: CMSampleBuffer, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        return CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr ? buffer : nil
    }

    /// All inputs of an audio interface as one. Nobody knows which of them the
    /// voice is on, and macOS leaves some out when it has to choose.
    private static func mixed(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: input.format.sampleRate, channels: 1),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: input.frameLength), let sum = output.floatChannelData?[0] else { return nil }
        let count = Int(input.frameLength), step = input.stride
        output.frameLength = input.frameLength
        sum.update(repeating: 0, count: count)
        for channel in 0..<Int(input.format.channelCount) {
            if let data = input.floatChannelData?[channel] {
                for i in 0..<count { sum[i] += data[i * step] }
            } else if let data = input.int16ChannelData?[channel] {
                for i in 0..<count { sum[i] += Float(data[i * step]) / 32_768 }
            } else if let data = input.int32ChannelData?[channel] {
                for i in 0..<count { sum[i] += Float(data[i * step]) / 2_147_483_648 }
            } else { return nil }
        }
        return output
    }

    /// An audio interface with more than two inputs may not say what each one
    /// is for. AVAudioFormat then has no answer; plainly numbered inputs do.
    private static func format(_ description: CMAudioFormatDescription) -> AVAudioFormat? {
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        if format.sampleRate > 0, format.channelCount > 0 { return format }
        guard var stream = description.audioStreamBasicDescription, stream.mSampleRate > 0, stream.mChannelsPerFrame > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | stream.mChannelsPerFrame) else { return nil }
        return AVAudioFormat(streamDescription: &stream, channelLayout: layout)
    }

    private static func isSame(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        let x = a.streamDescription.pointee, y = b.streamDescription.pointee
        return x.mSampleRate == y.mSampleRate && x.mChannelsPerFrame == y.mChannelsPerFrame && x.mFormatID == y.mFormatID
            && x.mFormatFlags == y.mFormatFlags && x.mBitsPerChannel == y.mBitsPerChannel && x.mBytesPerFrame == y.mBytesPerFrame
    }

    static func sample(_ buffer: AVAudioPCMBuffer, at time: CMTime, as description: CMAudioFormatDescription? = nil) -> CMSampleBuffer? {
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: description ?? buffer.format.formatDescription, sampleCount: CMItemCount(buffer.frameLength), presentationTimeStamp: time,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard let sample, CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList
        ) == noErr else { return nil }
        return sample
    }
}

/// The microphones of this Mac.
enum Microphones {
    struct Device: Identifiable, Equatable { let id: String, name: String; var isBuiltIn = false }

    static func all() -> [Device] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The chosen one when it is connected, else nil: the one macOS uses.
    static func usable(_ id: String, among devices: [Device] = all()) -> String? {
        devices.contains { $0.id == id } ? id : nil
    }

    private static func isBuiltIn(_ device: AVCaptureDevice) -> Bool {
        device.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn)
    }

    /// What to go on with when a microphone is gone: the Mac's own, or else
    /// the one macOS uses now.
    static func replacement(for gone: String) -> Device? {
        let left = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.filter { $0.uniqueID != gone && $0.isConnected }
        let device = left.first(where: isBuiltIn)
            ?? left.first { $0.uniqueID == AVCaptureDevice.default(for: .audio)?.uniqueID }
        return device.map { Device(id: $0.uniqueID, name: $0.localizedName, isBuiltIn: isBuiltIn($0)) }
    }
}

/// What the recording bar knows about the microphone. Apart from the model of
/// the bar, so that the level does not draw the whole bar again.
@MainActor
final class MicrophoneModel: ObservableObject {
    /// Nil while nobody listens: the icon is simply full then.
    @Published var level: Double?
    @Published var hearsNothing = false
    /// Something changed during the recording.
    @Published var news: String?
    @Published var devices: [Microphones.Device] = []

    static let silent = String(localized: "The microphone hears nothing")
    static let switched = String(localized: "Now using the Mac\u{2019}s microphone")
    static let gone = String(localized: "Your voice is no longer recorded")

    var line: String? { news ?? (hearsNothing ? Self.silent : nil) }

    private var lostAt: Double?

    func lose(at time: Double) {
        news = Self.gone
        lostAt = time
    }

    /// `soundAt` says when that sound came. The last words still arrive a
    /// moment after the microphone left: they do not mean that it is back.
    func hear(_ level: Double, soundAt: Double) {
        // The icon is drawn again after every word, also when it is the same.
        if self.level != level { self.level = level }
        guard level > 0, let lostAt, soundAt > lostAt + 0.5 else { return }
        self.lostAt = nil
        if news == Self.gone { news = nil }
    }
}

/// Listens before the recording, for the level in the Microphone button. Only
/// while the switch is on and macOS already allows it, and closed before the
/// recording opens the microphone itself.
final class MicrophonePreview: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.arthurmachado.Captura.microphone", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var deviceID: String?
    private var meter = SoundMeter()
    private var shownAt = 0.0
    private let onLevel: @MainActor (Double?) -> Void

    init(onLevel: @escaping @MainActor (Double?) -> Void) { self.onLevel = onLevel }

    static func mayListen(isOn: Bool, permission: AVAuthorizationStatus, isTest: Bool = TestRun.isActive) -> Bool {
        isOn && permission == .authorized && !isTest
    }

    func update(isOn: Bool, id: String) {
        guard Self.mayListen(isOn: isOn, permission: AVCaptureDevice.authorizationStatus(for: .audio)) else {
            return queue.async { [self] in stop() }
        }
        queue.async { [self] in
            let device = AVCaptureDevice(uniqueID: Microphones.usable(id) ?? "") ?? AVCaptureDevice.default(for: .audio)
            // Another microphone came or went, this one is still right.
            if let device, session?.isRunning == true, device.isConnected, device.uniqueID == deviceID { return }
            stop()
            guard let device, device.isConnected, let input = try? AVCaptureDeviceInput(device: device) else { return }
            let session = AVCaptureSession(), output = AVCaptureAudioDataOutput()
            guard session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input)
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            session.startRunning()
            self.session = session
            deviceID = device.uniqueID
        }
    }

    /// Comes back when the microphone is free again.
    func close() async {
        await withCheckedContinuation { done in queue.async { [self] in stop(); done.resume() } }
    }

    private func stop() {
        guard let session else { return }
        session.stopRunning()
        self.session = nil
        meter = SoundMeter()
        DispatchQueue.main.async { [onLevel] in MainActor.assumeIsolated { onLevel(nil) } }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session != nil, let peak = SoundMeter.peak(of: sample) else { return }
        let time = CACurrentMediaTime()
        meter.add(peak: peak, at: time)
        guard time - shownAt > 0.05 else { return }
        shownAt = time
        let level = meter.level
        DispatchQueue.main.async { [onLevel] in MainActor.assumeIsolated { onLevel(level) } }
    }
}

/// A microphone that fills with the voice.
struct MicrophoneIcon: View {
    @ObservedObject var model: MicrophoneModel
    var size: CGFloat = 12

    var body: some View {
        let level = model.level
        Image(systemName: "mic.fill")
            .foregroundStyle(.white.opacity(level == nil ? 1 : 0.35))
            .overlay {
                if let level {
                    Image(systemName: "mic.fill")
                        .foregroundStyle(.white)
                        .mask(alignment: .bottom) {
                            GeometryReader { space in
                                Rectangle()
                                    .frame(height: space.size.height * level)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                            }
                        }
                        .animation(Design.reducesMotion ? nil : .linear(duration: 0.07), value: level)
                }
            }
            .font(.system(size: size, weight: .semibold))
            .accessibilityHidden(true)
    }
}
