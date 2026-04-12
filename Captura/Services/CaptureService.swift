import AppKit
import ScreenCaptureKit

@MainActor
final class CaptureService {
    private var selectionOverlay: SelectionOverlayWindow?
    private var windowPicker: WindowPickerOverlay?

    func startAreaSelection(roundedCorners: Bool, completion: @escaping (NSImage?) -> Void) {
        selectionOverlay = SelectionOverlayWindow { [weak self] rect, screenID in
            self?.selectionOverlay?.close()
            self?.selectionOverlay = nil

            guard let rect else {
                completion(nil)
                return
            }

            Task {
                let image = await self?.captureArea(rect: rect, screenID: screenID, roundedCorners: roundedCorners)
                await MainActor.run { completion(image) }
            }
        }
        selectionOverlay?.beginSelection()
    }

    func startWindowCapture(shadow: Bool, completion: @escaping (NSImage?) -> Void) {
        windowPicker = WindowPickerOverlay { [weak self] windowID in
            self?.windowPicker?.close()
            self?.windowPicker = nil

            guard let windowID else {
                completion(nil)
                return
            }

            Task {
                let image = await self?.captureWindow(windowID: windowID, shadow: shadow)
                await MainActor.run { completion(image) }
            }
        }
        windowPicker?.beginSelection()
    }

    func captureFullscreen(completion: @escaping (NSImage?) -> Void) {
        Task {
            let image = await captureFullscreenImage()
            await MainActor.run { completion(image) }
        }
    }

    private func captureArea(rect: CGRect, screenID: CGDirectDisplayID, roundedCorners: Bool) async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == screenID }) ?? content.displays.first else {
                return nil
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.sourceRect = rect
            config.width = Int(rect.width * 2)
            config.height = Int(rect.height * 2)
            config.capturesAudio = false
            config.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let final = roundedCorners ? Self.applyRoundedCorners(to: image, pointRadius: 10) ?? image : image
            return NSImage(cgImage: final, size: NSSize(width: rect.width, height: rect.height))
        } catch {
            print("Area capture failed: \(error)")
            return nil
        }
    }

    private func captureWindow(windowID: CGWindowID, shadow: Bool) async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }),
                  let display = content.displays.first else {
                return nil
            }

            let filter = SCContentFilter(display: display, including: [window])
            let config = SCStreamConfiguration()
            let frame = window.frame
            config.sourceRect = frame
            config.width = Int(frame.width * 2)
            config.height = Int(frame.height * 2)
            config.capturesAudio = false
            config.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            if shadow, let padded = Self.applyShadowBackdrop(to: image, pointPadding: 40) {
                let size = NSSize(width: frame.width + 80, height: frame.height + 80)
                return NSImage(cgImage: padded, size: size)
            }
            return NSImage(cgImage: image, size: NSSize(width: frame.width, height: frame.height))
        } catch {
            print("Window capture failed: \(error)")
            return nil
        }
    }

    private static let pixelScale: CGFloat = 2

    private static func applyRoundedCorners(to image: CGImage, pointRadius: CGFloat) -> CGImage? {
        let width = image.width
        let height = image.height
        let pixelRadius = pointRadius * pixelScale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let path = CGPath(roundedRect: rect, cornerWidth: pixelRadius, cornerHeight: pixelRadius, transform: nil)
        context.addPath(path)
        context.clip()
        context.draw(image, in: rect)
        return context.makeImage()
    }

    private static func applyShadowBackdrop(to image: CGImage, pointPadding: CGFloat) -> CGImage? {
        let pad = pointPadding * pixelScale
        let newWidth = image.width + Int(pad * 2)
        let newHeight = image.height + Int(pad * 2)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
        context.setShadow(
            offset: CGSize(width: 0, height: -12 * pixelScale),
            blur: 30 * pixelScale,
            color: shadowColor
        )

        let drawRect = CGRect(x: pad, y: pad, width: CGFloat(image.width), height: CGFloat(image.height))
        context.draw(image, in: drawRect)
        return context.makeImage()
    }

    private func captureFullscreenImage() async -> NSImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return nil }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(CGFloat(display.width) * 2)
            config.height = Int(CGFloat(display.height) * 2)
            config.capturesAudio = false
            config.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return NSImage(cgImage: image, size: NSSize(width: display.width, height: display.height))
        } catch {
            print("Fullscreen capture failed: \(error)")
            return nil
        }
    }
}
