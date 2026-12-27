import SwiftUI
import UniformTypeIdentifiers

/// The panel under the menu bar icon.
struct MenuBarView: View {
    @ObservedObject private var updates = Updates.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var hasCopiedPicture = false

    static let width: CGFloat = 332

    fileprivate static let margin: CGFloat = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Captura").font(.system(size: 15, weight: .semibold)).fixedSize()
                Spacer()
                Text("Delay").font(.system(size: 12, weight: .medium)).foregroundStyle(Design.quiet)
                Choice(
                    label: "Delay before a screenshot", options: [(0, "Off"), (3, "3s"), (10, "10s")],
                    selection: $appState.captureDelay, height: 20, isQuiet: true
                )
                .hint("Wait before taking a screenshot")
            }

            VStack(spacing: 8) {
                BigRow(title: "Take a screenshot", detail: "Area, window, video or text", shortcut: keys(\.areaHotkey), icon: "camera.fill") { capture(appState.startPhoto) }
                record
            }

            RecentCapturesSection(history: appState.historyService)

            VStack(spacing: 0) {
                if hasCopiedPicture {
                    MenuRow(title: "Edit the copied picture", shortcut: "", icon: "photo") {
                        capture { Task { await appState.editCopiedPicture() } }
                    }
                }
                MenuRow(title: "Whole screen", shortcut: keys(\.fullscreenHotkey), icon: "display") {
                    capture(appState.startFullscreenCapture)
                }
                MenuRow(title: "Scrolling page", shortcut: keys(\.scrollCaptureHotkey), icon: "arrow.up.and.down.text.horizontal") {
                    capture(appState.startScrollCapture)
                }
                MenuRow(title: "The same area again", shortcut: keys(\.repeatLastHotkey), icon: "arrow.counterclockwise") {
                    capture(appState.repeatLastCapture)
                }
                MenuRow(title: "Copy text from the screen", shortcut: keys(\.ocrCaptureHotkey), icon: "text.viewfinder") {
                    capture(appState.startOCRCapture)
                }
                MenuRow(title: "Pick a color", shortcut: keys(\.colorPickerHotkey), icon: "eyedropper") {
                    capture(appState.startColorPicker)
                }
            }

            if let version = updates.waiting {
                MenuRow(title: "Update to \(version)", shortcut: "", icon: "arrow.down.circle") {
                    dismiss()
                    updates.check()
                }
            }

            HStack {
                Button {
                    dismiss()
                    appState.showPreferences()
                } label: {
                    Label("Settings\u{2026}", systemImage: "gearshape")
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .hint("Quit Captura")
            }
            .buttonStyle(.ink(.plain, height: 28))
        }
        .padding(Self.margin)
        .frame(width: Self.width)
        .foregroundStyle(Design.ink)
        .tint(Design.ink)
        .onAppear { hasCopiedPicture = CopiedPicture.isThere }
        // The panel stays in memory between two looks.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in hasCopiedPicture = CopiedPicture.isThere }
    }

    private var record: some View {
        let isRecording = RecordingController.isRecording
        return BigRow(
            title: isRecording ? "Stop recording" : "Record the screen", shortcut: keys(\.recordHotkey),
            icon: isRecording ? "stop.fill" : "circle.fill", iconColor: Design.live, isLive: isRecording
        ) { capture(appState.toggleRecording) }
    }

    private func keys(_ path: KeyPath<Preferences, HotkeyCombo?>) -> String {
        appState.preferences[keyPath: path]?.displayString ?? ""
    }

    /// Closes the menu bar panel before starting a capture so it isn't in the way.
    private func capture(_ start: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async(execute: start)
    }
}

// MARK: - Recent captures

private struct RecentCapturesSection: View {
    /// Observed directly, history changes live in this nested object and
    /// would never re-render the panel through AppState alone.
    @ObservedObject var history: HistoryService
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if !history.items.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text("Recents")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Design.quiet)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(history.items) { item in
                            RecentThumbnail(item: item) {
                                leave { appState.openFromHistory(item) }
                            } export: {
                                history.exportURL(for: item)
                            } menu: {
                                menu(item)
                            } load: {
                                await history.loadThumbnail(of: item)
                            }
                        }
                    }
                    .padding(.horizontal, MenuBarView.margin)
                    .frame(height: SmallPicture.size.height)
                }
                // Pictures run to the edge of the panel, so it is clear
                // there are more.
                .padding(.horizontal, -MenuBarView.margin)
            }
            .background(ClosingWatch { history.menuClosed() })
        }
    }

    /// The panel goes first, so that it is not in the way.
    private func leave(_ act: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async(execute: act)
    }

    @ViewBuilder
    private func menu(_ item: HistoryItem) -> some View {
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

/// The panel stays in memory between two looks, so nothing in it notices that
/// it closed.
private struct ClosingWatch: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> Watch { Watch() }
    func updateNSView(_ view: Watch, context: Context) { view.onClose = onClose }

    final class Watch: NSView {
        var onClose: () -> Void = {}
        private var visible: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visible = window?.observe(\.isVisible) { [weak self] window, _ in
                MainActor.assumeIsolated { if !window.isVisible { self?.onClose() } }
            }
        }
    }
}

private struct RecentThumbnail<Menu: View>: View {
    let item: HistoryItem
    @ObservedObject private var small: SmallPicture
    let onOpen: () -> Void
    let export: () -> URL?
    @ViewBuilder let menu: () -> Menu
    let load: () async -> Void

    @State private var isHovered = false

    init(
        item: HistoryItem, onOpen: @escaping () -> Void, export: @escaping () -> URL?, @ViewBuilder menu: @escaping () -> Menu, load: @escaping () async -> Void
    ) {
        (self.item, small, self.onOpen, self.export, self.menu, self.load) = (item, item.small, onOpen, export, menu, load)
    }

    var body: some View {
        Button(action: onOpen) {
            Group {
                if let image = small.image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Design.fill
                }
            }
                .frame(width: SmallPicture.size.width, height: SmallPicture.size.height)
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
                .overlay(
                    RoundedRectangle.item
                        .strokeBorder(isHovered ? Design.ink : Design.ink.opacity(0.14), lineWidth: isHovered ? 2 : 1)
                )
                .contentShape(.item)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDrag { export().flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
        .contextMenu(menuItems: menu)
        .hint(item.isRecording ? "Click to play, drag out to share" : "Click to edit, drag out to share")
        .accessibilityLabel(item.spokenName())
        .onAppear { small.isShown = true }
        .onDisappear { small.isShown = false }
        .task(id: small.image == nil) { await load() }
    }
}

/// What most people open the menu for.
private struct BigRow: View {
    let title: String
    /// Makes it the first one to look at.
    var detail: String?
    let shortcut: String
    let icon: String
    var iconColor = Design.ink
    /// It stops a recording.
    var isLive = false
    let action: () -> Void

    var body: some View {
        Hover { hovered in
            Button(action: action) {
                HStack(spacing: 9) {
                    Image(systemName: icon)
                        .font(.system(size: 12))
                        .foregroundStyle(isLive ? .white : iconColor)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.system(size: 13, weight: detail == nil ? .medium : .semibold))
                        if let detail { Text(detail).font(.system(size: 11)).opacity(0.8) }
                    }
                    Spacer()
                    Text(shortcut)
                        .font(.system(size: detail == nil ? 11 : 13, weight: detail == nil ? .regular : .semibold))
                        .foregroundStyle(isLive ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(detail == nil ? Design.quiet : Design.ink))
                }
                .foregroundStyle(isLive ? .white : Design.ink)
                .padding(.horizontal, 12)
                .frame(height: detail == nil ? 40 : 52)
                .background(RoundedRectangle.item.fill(isLive ? Design.live : hovered ? Design.fillHover : Design.fill))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

private struct MenuRow: View {
    let title: String
    let shortcut: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Hover { hovered in
            Button(action: action) {
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.system(size: 13, weight: .medium)).frame(width: 18)
                    Text(title).font(.system(size: 13))
                    Spacer()
                    Text(shortcut).font(.system(size: 11)).foregroundStyle(Design.quiet)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(RoundedRectangle.item.fill(hovered ? Design.fillHover : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        // The words line up with everything else; only the hover reaches out.
        .padding(.horizontal, -8)
    }
}
