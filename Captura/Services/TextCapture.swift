import AppKit

/// Text and codes from the screen, straight to the clipboard.
@MainActor
extension AppState {
    /// Copies it and says so, or says why there is nothing.
    @discardableResult
    func copyText(in image: NSImage, to pasteboard: NSPasteboard = .general) async -> Result<String, ShortcutProblem> {
        let number = Self.reading + 1, before = pasteboard.changeCount
        Self.reading = number
        let slow = Task {
            try await Task.sleep(for: .seconds(1))
            // The answer can come while this waits for its turn.
            try Task.checkCancellation()
            HUD.show(icon: "text.viewfinder", "Reading text\u{2026}", duration: 180)
        }
        let found = try? await ocrService.find(in: image)
        slow.cancel()
        // It can take a minute, and people go on meanwhile.
        guard Self.reading == number else { return .failure(.canceled) }

        let text: String
        switch found {
        case .text(let words): text = words
        case .codes(let codes): text = codes.joined(separator: "\n")
        case .nothing:
            HUD.show(icon: "text.magnifyingglass", "No text found")
            return .failure(.noText)
        case nil:
            HUD.show(icon: "exclamationmark.triangle", "Could not read the text")
            return .failure(.unreadable)
        }
        guard pasteboard.changeCount == before else {
            HUD.show(icon: "doc.on.clipboard", "The text was not copied, because you copied something else meanwhile", duration: 5)
            return .success(text)
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if case .codes(let codes) = found {
            // Never opened by itself: nobody can see where a code leads.
            let isLinks = codes.allSatisfy(Self.isLink)
            HUD.show(icon: "qrcode", isLinks ? (codes.count == 1 ? "Link copied" : "\(codes.count) links copied") : codes.count == 1 ? "Code copied" : "\(codes.count) codes copied")
        } else {
            HUD.show(icon: "doc.on.clipboard.fill", "Copied \(text.count) characters")
        }
        return .success(text)
    }

    /// The newest one counts.
    private static var reading = 0

    private static func isLink(_ text: String) -> Bool {
        URL(string: text)?.scheme.map { ["http", "https"].contains($0.lowercased()) } == true
    }
}
