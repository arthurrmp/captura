import AppKit

/// What people can do with a picture or a video from Recents, and with the
/// newest one on its card. Always the finished picture, with the blur and the
/// crop: the untouched original never leaves the app.
@MainActor
extension AppState {
    var folderName: String { preferences.saveDirectory.lastPathComponent }

    func copy(_ item: HistoryItem, to pasteboard: NSPasteboard = .general) {
        if item.isRecording {
            pasteboard.clearContents()
            pasteboard.writeObjects([item.url as NSURL])
            return HUD.show(icon: "doc.on.doc.fill", "Video copied")
        }
        guard let image = finished(item) else { return }
        Clipboard.copy(image, of: historyService.documentURL(for: item), options: preferences.clipboardOptions, to: pasteboard)
        HUD.show(icon: "doc.on.doc.fill", "Picture copied")
    }

    /// The file in the person's folder. Nil after a message that says why not.
    func saveToFolder(_ item: HistoryItem) async -> URL? {
        await historyService.save(item, to: preferences.saveDirectory) { [weak self] image, name in
            await self?.save(image, name: name, isScreenshot: item.isScreenshot)
        }
    }

    func saveWithMessage(_ item: HistoryItem) async {
        guard await saveToFolder(item) != nil else { return }
        HUD.show(icon: "checkmark.circle.fill", "Saved to \(folderName)")
    }

    func copyPath(_ item: HistoryItem, to pasteboard: NSPasteboard = .general) async {
        guard let file = await saveToFolder(item) else { return }
        pasteboard.clearContents()
        pasteboard.setString(file.path, forType: .string)
        HUD.show(icon: "doc.on.clipboard.fill", "File path copied")
    }

    /// `card` is the place on the screen the picture comes from.
    func keepOnTop(_ item: HistoryItem, from card: NSRect? = nil) {
        guard let image = finished(item) else { return }
        PinnedPicture.show(image, id: item.id, from: card, copy: { [weak self] in self?.copy(item) }, edit: { [weak self] in self?.openFromHistory(item) })
    }

    private func finished(_ item: HistoryItem) -> NSImage? {
        let image = historyService.finished(item)
        if image == nil { HUD.show(icon: "exclamationmark.triangle", "The picture could not be made ready") }
        return image
    }
}
