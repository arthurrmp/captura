import SwiftUI

/// One picture or video of Recents, wherever it is shown.
struct RecentTile: View {
    let item: HistoryItem
    let history: HistoryService
    var size = SmallPicture.size
    /// The keyboard is on it.
    var isChosen = false
    /// Its row has the same buttons already.
    var isPart = false
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var small: SmallPicture
    @State private var isHovered = false

    init(item: HistoryItem, history: HistoryService, size: CGSize = SmallPicture.size, isChosen: Bool = false, isPart: Bool = false) {
        (self.item, self.history, self.size, self.isChosen, self.isPart, small) = (item, history, size, isChosen, isPart, item.small)
    }

    var body: some View {
        Group {
            if isPart { picture } else {
                Button { RecentMenu.open(item, appState, dismiss) } label: { picture }
                    .buttonStyle(.plain)
                    .onHover { isHovered = $0 }
                    .recentActions(item, history)
                    .accessibilityLabel(item.spokenName())
            }
        }
        .onAppear { small.isShown = true }
        .onDisappear { small.isShown = false }
        .task(id: small.image == nil) { await history.loadThumbnail(of: item) }
    }

    private var picture: some View {
        let isLit = isHovered || isChosen
        return Group {
            if let image = small.image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Design.fill
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(.item)
        .overlay(alignment: .bottomLeading) {
            if let duration = item.duration {
                Label(RecordingModel.clock(duration.rounded()), systemImage: "play.fill")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle.small.fill(.black.opacity(0.65)))
                    .padding(3)
            }
        }
        .overlay(RoundedRectangle.item.strokeBorder(isLit ? Design.ink : Design.ink.opacity(0.14), lineWidth: isLit ? 2 : 1))
        .contentShape(.item)
    }
}

extension View {
    /// Dragging it out, its menu, and what the pointer says.
    func recentActions(_ item: HistoryItem, _ history: HistoryService) -> some View {
        onDrag { history.exportURL(for: item).flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
            .contextMenu { RecentMenu(item: item, history: history) }
            .hint(item.isRecording ? "Click to play, drag out to share" : "Click to edit, drag out to share")
    }
}

struct RecentMenu: View {
    let item: HistoryItem
    let history: HistoryService
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    /// The panel goes first, so that it is not in the way.
    private func leave(_ act: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async(execute: act)
    }

    static func open(_ item: HistoryItem, _ appState: AppState, _ dismiss: DismissAction) {
        dismiss()
        DispatchQueue.main.async { appState.openFromHistory(item) }
    }

    var body: some View {
        if item.isRecording {
            Button("Open") { leave { appState.openFromHistory(item) } }
            Button("Copy") { leave { appState.copy(item) } }
            Button("Show in Finder") { history.exportURL(for: item).map { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
        } else {
            Button("Open in the editor") { leave { appState.openFromHistory(item) } }
            Button("Copy") { leave { appState.copy(item) } }
                .modifierKeyAlternate(.option) {
                    Button("Copy file path") { leave { Task { await appState.copyPath(item) } } }
                }
            Button("Save to \(appState.folderName)") { leave { Task { await appState.saveWithMessage(item) } } }
            Button("Keep on top") { leave { appState.keepOnTop(item) } }
        }
        Divider()
        Button("Move to the Trash", role: .destructive) { history.delete(item) }
        // Not "Delete": what is in the person's folder stays there.
        Button("Clear Recents", role: .destructive) {
            history.clear()
            HUD.show(icon: "trash", "Recents cleared. Saved files and videos stay in their folder", duration: 3)
        }
    }
}
