import AVFoundation
import SwiftUI

/// The cameras of this Mac.
enum Cameras {
    static func all() -> [Microphones.Device] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified)
            .devices.filter { !$0.isSuspended }.map { Microphones.Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The chosen one when it is connected, else the one macOS uses.
    static func device(_ id: String) -> AVCaptureDevice? {
        AVCaptureDevice(uniqueID: id).flatMap { $0.isConnected && !$0.isSuspended ? $0 : nil } ?? AVCaptureDevice.systemPreferredCamera ?? AVCaptureDevice.default(for: .video)
    }

    static var isAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    /// Asks once; later only System Settings can change it.
    static func ask() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }
}

/// A camera that runs: for the round window on the screen, and for the recording.
final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.arthurmachado.Captura.camera", qos: .userInitiated)
    private(set) var deviceID: String?
    /// Gets every picture, with its time on the clock of the Mac. On the queue of the camera.
    private var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// The first picture is there. On the main queue.
    private var onReady: (() -> Void)?

    func start(_ id: String, onReady: @escaping () -> Void) {
        queue.async { [self] in
            self.onReady = onReady
            guard let device = Cameras.device(id), let input = try? AVCaptureDeviceInput(device: device) else { return }
            if deviceID == device.uniqueID, session.isRunning { return }
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            session.outputs.forEach(session.removeOutput)
            // Enough for a small round window, also on a large screen.
            session.sessionPreset = device.supportsSessionPreset(.hd1280x720) ? .hd1280x720 : .high
            let output = AVCaptureVideoDataOutput()
            guard session.canAddInput(input), session.canAddOutput(output) else { return session.commitConfiguration() }
            session.addInput(input)
            session.addOutput(output)
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            session.commitConfiguration()
            deviceID = device.uniqueID
            session.startRunning()
        }
    }

    /// Nil: nobody records any more.
    func record(_ act: ((CVPixelBuffer, CMTime) -> Void)?) { queue.async { [self] in onFrame = act } }

    func stop() {
        queue.async { [self] in
            onFrame = nil
            onReady = nil
            if session.isRunning { session.stopRunning() }
            session.inputs.forEach(session.removeInput)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let picture = sample.imageBuffer else { return }
        if let ready = onReady {
            onReady = nil
            DispatchQueue.main.async(execute: ready)
        }
        guard let onFrame else { return }
        let time = sample.presentationTimeStamp, host = CMClockGetHostTimeClock()
        onFrame(picture, session.synchronizationClock.map { CMSyncConvertTime(time, from: $0, to: host) } ?? time)
    }
}

/// The person on the screen while they record, just where the video has them. It can be
/// dragged, and the video follows. Captura is never in its own videos, so this is not in
/// the film: `VideoPlan` puts the person there.
@MainActor
final class FaceBubble {
    private let panel: NSPanel
    private let view: BubbleView
    /// What is recorded, on the screen.
    private var area: NSRect
    private var place: CGPoint
    let size: Double
    /// Somebody let go of it somewhere else.
    var onMove: ((CGPoint) -> Void)?

    /// Room for the shadow.
    private static let air: CGFloat = 24

    init(_ feed: CameraFeed?, area: NSRect, place: CGPoint, size: Double) {
        (self.area, self.place, self.size) = (area, place, size)
        view = BubbleView(feed?.session)
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = view
        view.onDrag = { [weak self] in self?.drag($0) }
        view.onDrop = { [weak self] in self.map { $0.onMove?($0.place) } }
        put()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = Design.reducesMotion ? 0 : 0.25; panel.animator().alphaValue = 1 }
    }

    var frame: NSRect { panel.frame.insetBy(dx: Self.air, dy: Self.air) }

    /// The recorded window moved.
    func follow(_ area: NSRect?) {
        panel.alphaValue = area == nil ? 0 : 1
        guard let area, area != self.area else { return }
        self.area = area
        put()
    }

    func isReady() {
        view.isWaiting = false
        // Only a camera that runs can be told to be a mirror.
        view.needsLayout = true
    }

    func close() { panel.orderOut(nil) }

    private func put() {
        let box = Face.box(place, size, in: area.size)
        panel.setFrame(NSRect(x: area.minX + box.minX, y: area.maxY - box.maxY, width: box.width, height: box.height).insetBy(dx: -Self.air, dy: -Self.air), display: true)
    }

    /// `corner`: where its lower left corner is wanted.
    private func drag(_ corner: NSPoint) {
        let side = frame.width, box = CGRect(x: corner.x + Self.air - area.minX, y: area.maxY - corner.y - Self.air - side, width: side, height: side)
        place = Face.place(box, in: area.size, near: 12)
        put()
    }

    #if DEBUG
    func testDrag(to corner: NSPoint) { drag(corner); onMove?(place) }
    /// A picture instead of the camera, for the gallery.
    func testShow(_ picture: CGImage) { view.testShow(picture) }
    #endif

    private final class BubbleView: NSView {
        var onDrag: ((NSPoint) -> Void)?, onDrop: (() -> Void)?
        private let round = CALayer(), below = CALayer(), edge = CAShapeLayer()
        private let camera: AVCaptureVideoPreviewLayer?
        private let person = NSImageView()
        private var grab: NSPoint?

        var isWaiting = true { didSet { person.isHidden = !isWaiting } }

        init(_ session: AVCaptureSession?) {
            camera = session.map { AVCaptureVideoPreviewLayer(session: $0) }
            super.init(frame: .zero)
            wantsLayer = true
            below.shadowOpacity = 0.4
            below.shadowRadius = 9
            below.shadowOffset = CGSize(width: 0, height: -2)
            layer?.addSublayer(below)
            round.masksToBounds = true
            round.backgroundColor = NSColor(Design.graphite).cgColor
            layer?.addSublayer(round)
            if let camera {
                camera.videoGravity = .resizeAspectFill
                round.addSublayer(camera)
            }
            edge.fillColor = nil
            edge.strokeColor = NSColor.white.withAlphaComponent(0.25).cgColor
            edge.lineWidth = 1
            layer?.addSublayer(edge)
            person.image = NSImage(systemSymbolName: "person.fill", accessibilityDescription: nil)
            person.contentTintColor = NSColor.white.withAlphaComponent(0.4)
            person.imageScaling = .scaleProportionallyUpOrDown
            addSubview(person)
            setAccessibilityLabel(String(localized: "Your camera"))
            setAccessibilityRole(.image)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private var circle: CGRect { bounds.insetBy(dx: FaceBubble.air, dy: FaceBubble.air) }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let circle = circle
            round.frame = circle
            round.cornerRadius = circle.width / 2
            below.frame = circle
            below.shadowPath = CGPath(ellipseIn: CGRect(origin: .zero, size: circle.size), transform: nil)
            edge.frame = bounds
            edge.path = CGPath(ellipseIn: circle.insetBy(dx: 0.5, dy: 0.5), transform: nil)
            camera?.frame = round.bounds
            round.sublayers?.forEach { $0.frame = round.bounds }
            // As in a mirror, and the same in the video.
            if let line = camera?.connection, line.isVideoMirroringSupported {
                line.automaticallyAdjustsVideoMirroring = false
                line.isVideoMirrored = true
            }
            CATransaction.commit()
            person.frame = circle.insetBy(dx: circle.width * 0.32, dy: circle.width * 0.32)
        }

        #if DEBUG
        func testShow(_ picture: CGImage) {
            let still = CALayer()
            still.contents = picture
            still.contentsGravity = .resizeAspectFill
            still.frame = round.bounds
            round.addSublayer(still)
            isWaiting = false
        }
        #endif

        // Only the round part: what is beside it belongs to the app below.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let place = convert(point, from: superview), circle = circle
            return hypot(place.x - circle.midX, place.y - circle.midY) <= circle.width / 2 ? self : nil
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(circle, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            grab = NSPoint(x: NSEvent.mouseLocation.x - window.frame.minX, y: NSEvent.mouseLocation.y - window.frame.minY)
            NSCursor.closedHand.push()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let grab else { return }
            onDrag?(NSPoint(x: NSEvent.mouseLocation.x - grab.x, y: NSEvent.mouseLocation.y - grab.y))
        }

        override func mouseUp(with event: NSEvent) {
            guard grab != nil else { return }
            grab = nil
            NSCursor.pop()
            onDrop?()
        }
    }
}

/// Two switches that macOS asks about first. They go back when it says no.
@MainActor
enum RecordingWishes {
    static func camera(_ isOn: Bool, _ preferences: Preferences) {
        preferences.recordCamera = isOn
        guard isOn, !TestRun.isActive else { return }
        Task {
            guard await Cameras.ask() else {
                preferences.recordCamera = false
                return HUD.show(icon: "person.crop.circle", "The camera is off for Captura in System Settings", duration: 4)
            }
            guard Cameras.device(preferences.cameraID) == nil else { return }
            preferences.recordCamera = false
            HUD.show(icon: "person.crop.circle", "No camera found", duration: 3)
        }
    }

    static func keys(_ isOn: Bool, _ preferences: Preferences) {
        preferences.recordKeys = isOn
        guard isOn, !TestRun.isActive, !ScreenPermissions.accessibilityTrusted else { return }
        ScreenPermissions.requestAccessibility()
    }
}
