import Foundation

/// The mark macOS puts on its own screenshots. Finder, Spotlight and other
/// apps find them by it. Apple does not document it; without it everything
/// still works.
enum ScreenshotMark {
    private static let name = "com.apple.metadata:kMDItemIsScreenCapture"

    static func put(on url: URL) {
        guard let value = try? PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0) else { return }
        _ = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, 0) }
    }

    static func isOn(_ url: URL) -> Bool { getxattr(url.path, name, nil, 0, 0, 0) > 0 }

    /// Writes a picture so that it has its mark from the first moment: apps
    /// that watch the folder look only once.
    static func write(_ data: Data, to url: URL, isScreenshot: Bool, replaces: Bool = true) throws {
        let manager = FileManager.default
        guard isScreenshot, let room = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) else {
            // Some network disks have no such room.
            try data.write(to: url, options: replaces ? .atomic : .withoutOverwriting)
            if isScreenshot { put(on: url) }
            return
        }
        defer { try? manager.removeItem(at: room) }
        let new = room.appendingPathComponent(url.lastPathComponent)
        try data.write(to: new)
        put(on: new)
        if replaces, manager.fileExists(atPath: url.path) {
            _ = try manager.replaceItemAt(url, withItemAt: new)
        } else {
            try manager.moveItem(at: new, to: url)
        }
    }
}
