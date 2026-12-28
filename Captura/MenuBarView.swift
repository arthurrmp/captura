import SwiftUI
import UniformTypeIdentifiers

/// The panel under the menu bar icon.
struct MenuBarView: View {
    @ObservedObject private var updates = Updates.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var search: RecentSearch
    @State private var hasCopiedPicture = false
    /// The search takes the same room, so that nothing jumps.
    @State private var height: CGFloat = 486

    static let width: CGFloat = 332
    static let margin: CGFloat = 14

    init(search: RecentSearch? = nil) { _search = StateObject(wrappedValue: search ?? RecentSearch()) }

    var body: some View {
        Group {
            if search.isOpen {
                RecentsSearch(search: search, history: appState.historyService, words: appState.historyService.words)
                    .frame(height: height)
            } else {
                menu.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
        }
        .frame(width: Self.width)
        .foregroundStyle(Design.ink)
        .tint(Design.ink)
        .background(PanelWatch(isSearching: search.isOpen) {
            search.stop()
            appState.historyService.menuClosed()
        } onType: { text in
            guard !search.isOpen, !appState.historyService.items.isEmpty else { return false }
            search.start(with: text)
            return true
        })
        .onAppear { hasCopiedPicture = CopiedPicture.isThere }
        // The panel stays in memory between two looks.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in hasCopiedPicture = CopiedPicture.isThere }
    }

    /// "3s", as people write it in their language.
    private static func seconds(_ count: Int) -> String { Duration.seconds(count).formatted(.units(allowed: [.seconds], width: .narrow).locale(.words)) }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Captura").font(.system(size: 15, weight: .semibold)).fixedSize()
                Spacer()
                Text("Delay").font(.system(size: 12, weight: .medium)).foregroundStyle(Design.quietOnGlass)
                Choice(
                    label: "Delay before a screenshot", options: [(0, String(localized: "No delay", defaultValue: "Off")), (3, Self.seconds(3)), (10, Self.seconds(10))],
                    selection: $appState.captureDelay, height: 20, isQuiet: true
                )
                .hint("Wait before taking a screenshot")
            }

            VStack(spacing: 8) {
                BigRow(title: "Capture", detail: "Screenshot, video or text", shortcut: keys(\.areaHotkey), icon: "camera.fill") { capture(appState.startPhoto) }
                record
            }

            RecentCapturesSection(history: appState.historyService) { search.start() }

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
    let onSearch: () -> Void

    var body: some View {
        if !history.items.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Recents")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Design.quietOnGlass)
                    Spacer()
                    Hover { hovered in
                        Button(action: onSearch) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(hovered ? Design.ink : Design.quietOnGlass)
                                .frame(width: 24, height: 24)
                                .background(Circle().fill(hovered ? Design.fillHover : .clear))
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                    }
                    .hint("Search", "\u{2318}F")
                    .accessibilityLabel("Search in Recents")
                    // The sign itself ends where the rows end.
                    .padding(.trailing, -5)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(history.items) { RecentTile(item: $0, history: history) }
                    }
                    .padding(.horizontal, MenuBarView.margin)
                    .frame(height: SmallPicture.size.height)
                }
                // Pictures run to the edge of the panel, so it is clear
                // there are more.
                .padding(.horizontal, -MenuBarView.margin)
            }
        }
    }
}

/// What most people open the menu for.
private struct BigRow: View {
    let title: LocalizedStringResource
    /// Makes it the first one to look at.
    var detail: LocalizedStringResource?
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
                        .foregroundStyle(isLive ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(detail == nil ? Design.quietOnGlass : Design.ink))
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
    let title: LocalizedStringResource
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
                    Text(shortcut).font(.system(size: 11)).foregroundStyle(Design.quietOnGlass)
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
