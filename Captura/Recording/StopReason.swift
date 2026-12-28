import AVFoundation
import CoreGraphics
import ScreenCaptureKit

/// Why a recording ended without anyone pressing Stop. Only what is certain
/// gets a name: a wrong reason is worse than none.
enum StopReason: Equatable {
    case windowClosed, displayGone, sleep, diskFull
    /// "Stop Sharing" in the menu bar: they know.
    case person
    case unknown

    /// `error` is what macOS sent, which is often vague, so the thing that was
    /// recorded is looked at too.
    init(error: Error?, targetIsGone: Bool, target: CaptureTarget, sleptNearby: Bool) {
        if Self.isDiskFull(error) {
            self = .diskFull
        } else if targetIsGone {
            if case .window = target { self = .windowClosed } else { self = .displayGone }
        } else if (error as? SCStreamError)?.code == .userStopped {
            self = .person
        } else {
            self = sleptNearby ? .sleep : .unknown
        }
    }

    static func isDiskFull(_ error: Error?) -> Bool {
        if case .writer(let inner)? = error as? RecordingError { return isDiskFull(inner) }
        var next = error as NSError?
        while let error = next {
            if error.domain == AVFoundationErrorDomain, error.code == AVError.diskFull.rawValue { return true }
            if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
            if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    static func isGone(_ target: CaptureTarget) -> Bool {
        switch target {
        // A hidden or minimized window is still in this list.
        case .window(let id): (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.isEmpty ?? true
        case .screen(let id): !isOnline(id)
        case .region(let region): !isOnline(region.displayID)
        }
    }

    private static func isOnline(_ display: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        guard CGGetOnlineDisplayList(32, &displays, &count) == .success else { return true }
        return displays.prefix(Int(count)).contains(display)
    }

    /// One sentence for the person, after saving. Nil when they know already.
    func message(saved length: TimeInterval, elsewhere folder: String? = nil) -> String? {
        let time = RecordingModel.clock(length), saved = folder.map { String(localized: "\(time) saved in \($0).") } ?? String(localized: "\(time) saved.")
        return switch self {
        case .windowClosed: String(localized: "Recording stopped: the window was closed. \(saved)")
        case .displayGone: String(localized: "Recording stopped: the display was disconnected. \(saved)")
        case .sleep: String(localized: "Recording stopped: the Mac went to sleep. \(saved)")
        case .diskFull: String(localized: "Recording stopped: the disk is almost full. \(saved)")
        case .unknown: String(localized: "Recording stopped by itself. \(saved)")
        case .person: nil
        }
    }
}
