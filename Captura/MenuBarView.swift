import SwiftUI
import UniformTypeIdentifiers

/// The panel under the menu bar icon.
struct MenuBarView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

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
                .help("Wait before taking a screenshot")
            }

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    tile("Area", "rectangle.dashed", \.areaHotkey, appState.startAreaCapture)
                    tile("Window", "macwindow", \.windowHotkey, appState.startWindowCapture)
                    tile("Screen", "desktopcomputer", \.fullscreenHotkey, appState.startFullscreenCapture)
                    tile("Scroll", "arrow.up.and.down.text.horizontal", \.scrollCaptureHotkey, appState.startScrollCapture)
                }
                record
            }

            RecentCapturesSection(history: appState.historyService)

            VStack(spacing: 0) {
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

            HStack {
                Button {
                    dismiss()
                    appState.showPreferences()
                } label: {
                    Label("Settings\u{2026}", systemImage: "gearshape")
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .help("Quit Captura")
            }
            .buttonStyle(.ink(.plain, height: 28))
        }
        .padding(Self.margin)
        .frame(width: Self.width)
        .foregroundStyle(Design.ink)
        .tint(Design.ink)
    }

    private var record: some View {
        let isRecording = RecordingController.isRecording
        return Hover { hovered in
            Button { capture(appState.toggleRecording) } label: {
                HStack(spacing: 9) {
                    Image(systemName: isRecording ? "stop.fill" : "circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(isRecording ? .white : Design.live)
                    Text(isRecording ? "Stop recording" : "Record the screen").font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text(keys(\.recordHotkey))
                        .font(.system(size: 11))
                        .foregroundStyle(isRecording ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(Design.quiet))
                }
                .foregroundStyle(isRecording ? .white : Design.ink)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(
                    RoundedRectangle.item
                        .fill(isRecording ? Design.live : hovered ? Design.fillHover : Design.fill)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func tile(
        _ title: String, _ icon: String, _ path: KeyPath<Preferences, HotkeyCombo?>, _ start: @escaping () -> Void
    ) -> some View {
        Hover { hovered in
            Button { capture(start) } label: {
                VStack(spacing: 5) {
                    Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(height: 24)
                    Text(title).font(.system(size: 12, weight: .medium))
                    Text(keys(path)).font(.system(size: 11)).foregroundStyle(Design.quiet)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 78)
                .background(
                    RoundedRectangle.item.fill(hovered ? Design.fillHover : Design.fill)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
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
                Text("Recent")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Design.quiet)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(history.items) { item in
                            RecentThumbnail(item: item, censor: appState.preferences.censorSensitiveCaptures) {
                                dismiss()
                                DispatchQueue.main.async {
                                    appState.openFromHistory(item)
                                }
                            } onDelete: {
                                history.delete(item)
                            } export: {
                                history.exportURL(for: item)
                            }
                        }
                    }
                    .padding(.horizontal, MenuBarView.margin)
                    .frame(height: 66)
                }
                // Pictures run to the edge of the panel, so it is clear
                // there are more.
                .padding(.horizontal, -MenuBarView.margin)
            }
        }
    }
}

private struct RecentThumbnail: View {
    let item: HistoryItem
    /// Blur is applied only when the censor setting is on.
    let censor: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void
    let export: () -> URL?

    @State private var isHovered = false

    private var isBlurred: Bool { item.isSensitive && censor }

    var body: some View {
        Button(action: onOpen) {
            Image(nsImage: item.thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: 104, height: 66)
                .blur(radius: isBlurred ? 10 : 0)
                .compositingGroup()
                .clipShape(.item)
                .overlay {
                    if isBlurred {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white)
                            .shadow(radius: 3)
                    }
                }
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
                // The blur effect distorts the implicit hover/hit region;
                // pin it to the visible rounded rect.
                .contentShape(.item)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDrag { export().flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
        .contextMenu {
            Button(item.isRecording ? "Open" : "Open in Editor", action: onOpen)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            }
            Divider()
            Button(item.isRecording ? "Move to Trash" : "Delete", role: .destructive, action: onDelete)
        }
        .help(item.isRecording ? "Click to play, drag out to share" : "Click to edit, drag out to share")
        .accessibilityLabel(item.isRecording ? "Recording" : "Capture")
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
