import SwiftUI

extension EnvironmentValues {
    /// How far the picture runs on to the left, behind the sidebar.
    @Entry var stageBleed: CGFloat = 0
}

/// The picture on top of each settings page. It shows what the settings below
/// do, and changes the moment one of them does.
struct SettingsStage<Content: View>: View {
    let time: SamplePicture.Time
    var height: CGFloat = 212
    @ViewBuilder let content: Content
    @Environment(\.stageBleed) private var bleed

    var body: some View {
        content
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background { Lake(time: time).clipped().padding(.leading, -bleed) }
        .environment(\.colorScheme, .dark)
    }
}

/// A number that matters, with what it means.
private struct Readout: View {
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.system(size: 24, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText())
            Text(detail)
                .font(.system(size: 12, weight: .medium))
                .lineSpacing(1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 164, alignment: .leading)
        .background(RoundedRectangle.panel.fill(Design.graphite.opacity(0.88)))
    }
}

// MARK: - General

/// The top of the screen: the menu bar icon, and Recents under it.
struct GeneralStage: View {
    @ObservedObject var preferences: Preferences
    @Environment(\.stageBleed) private var bleed

    var body: some View {
        SettingsStage(time: .noon) {
            VStack(alignment: .trailing, spacing: 7) {
                HStack(spacing: 13) {
                    if preferences.showMenuBarIcon {
                        Image(systemName: "camera.viewfinder")
                            .padding(.horizontal, 7)
                            .frame(height: 20)
                            .background(RoundedRectangle.small.fill(.white.opacity(0.28)))
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                    Image(systemName: "wifi")
                    Image(systemName: "battery.75percent")
                    Text("Thu 10:30").font(.system(size: 12, weight: .medium)).fixedSize()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
                .background { Color.black.opacity(0.28).padding(.leading, -bleed) }

                VStack(alignment: .leading, spacing: 9) {
                    Text("Recent").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                    HStack(spacing: 8) {
                        thumbnail(SamplePicture.page)
                        thumbnail(SamplePicture.lake(.evening))
                        thumbnail(SamplePicture.lake(.night))
                            .blur(radius: preferences.censorSensitiveCaptures ? 9 : 0)
                            .overlay {
                                if preferences.censorSensitiveCaptures {
                                    Image(systemName: "eye.slash.fill").font(.system(size: 15, weight: .medium))
                                }
                            }
                            .clipShape(.small)
                    }
                }
                .foregroundStyle(.white)
                .padding(13)
                .background(RoundedRectangle.panel.fill(Design.graphite.opacity(0.85)))
                .padding(.trailing, 96)
                .opacity(preferences.showMenuBarIcon ? 1 : 0)
                .offset(y: preferences.showMenuBarIcon ? 0 : -10)
                Spacer(minLength: 0)
            }
            .animation(.snappy, value: preferences.showMenuBarIcon)
            .animation(.snappy, value: preferences.censorSensitiveCaptures)
        }
        .accessibilityHidden(true)
    }

    private func thumbnail(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: 100, height: 66)
            .clipShape(.small)
    }
}

// MARK: - Screenshots

/// One window capture and one area capture, plus the real size of the file
/// the current settings make out of the sample picture.
struct ScreenshotsStage: View {
    @ObservedObject var preferences: Preferences
    @State private var bytes: Int?
    @State private var untouched: Int?

    var body: some View {
        SettingsStage(time: .evening) {
            HStack(alignment: .top, spacing: 24) {
                figure("Window") { SampleWindow(width: 188, shadow: preferences.includeWindowShadow) }
                figure("Area") {
                    Image(nsImage: SamplePicture.lake(.morning))
                        .resizable()
                        .scaledToFill()
                        .frame(width: 104, height: 116)
                        .clipShape(RoundedRectangle(cornerRadius: preferences.roundedAreaCorners ? 14 : 0, style: .continuous))
                }
                Readout(value: bytes.map(Self.size) ?? "\u{2026}", detail: detail).frame(height: 118)
            }
            .padding(.top, 8)
            .animation(.snappy, value: preferences.includeWindowShadow)
            .animation(.snappy, value: preferences.roundedAreaCorners)
            .animation(.snappy, value: bytes)
        }
        .task(id: Key(preferences.fileOptions)) { await measure() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("The sample picture becomes \(bytes.map(Self.size) ?? "")")
    }

    private struct Key: Equatable {
        let options: ImageEncoder.Options
        init(_ options: ImageEncoder.Options) { self.options = options }
    }

    private var detail: String {
        guard let bytes, let untouched, bytes < untouched * 9 / 10 else { return "for this window" }
        return "for this window,\nwas \(Self.size(untouched))"
    }

    private func figure(_ name: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 12) {
            content().frame(height: 118)
            Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
        }
    }

    private func measure() async {
        guard let picture = SamplePicture.page.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let points = SamplePicture.page.size, options = preferences.fileOptions
        let result = await Self.count(picture, points, options)
        if !Task.isCancelled { bytes = result }
        if untouched == nil {
            untouched = await Self.count(picture, points, .init(format: .png, compact: false, standardResolution: false))
        }
    }

    nonisolated private static func count(_ picture: CGImage, _ points: CGSize, _ options: ImageEncoder.Options) async -> Int? {
        await Task.detached(priority: .userInitiated) { ImageEncoder.data(for: picture, pointSize: points, options: options)?.count }.value
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - Recording

/// What the video will show.
struct RecordingStage: View {
    @ObservedObject var preferences: Preferences

    var body: some View {
        SettingsStage(time: .morning) {
            HStack(spacing: 34) {
                VStack(spacing: 14) {
                    SampleWindow(width: 208, shadow: false)
                        .overlay(alignment: .bottomTrailing) { pointer.offset(x: -14, y: -26) }
                        .padding(8)
                        .overlay { AreaFrame(color: Design.live, hasEdge: false).padding(-3) }
                    HStack(spacing: 7) {
                        chip("Microphone", "mic", preferences.recordMicrophone)
                        chip("Mac sound", "speaker", preferences.recordSystemAudio)
                    }
                }
                Readout(value: resolution, detail: "\(preferences.recordFPS) frames per second\(preferences.recordCountdown ? ",\nstarts after 3, 2, 1" : ",\nstarts right away")")
            }
            .animation(.snappy, value: preferences.recordQuality)
            .animation(.snappy, value: preferences.recordCursor)
            .animation(.snappy, value: preferences.recordClicks)
            .animation(.snappy, value: preferences.recordMicrophone)
            .animation(.snappy, value: preferences.recordSystemAudio)
        }
        .accessibilityHidden(true)
    }

    private var resolution: String {
        switch preferences.recordQuality {
        case .small: "1080p"
        case .balanced: "1440p"
        case .high: "4K"
        }
    }

    @ViewBuilder private var pointer: some View {
        if preferences.recordCursor {
            Image(nsImage: NSCursor.arrow.image)
                .background {
                    if preferences.recordClicks {
                        Circle()
                            .strokeBorder(Design.graphite.opacity(0.8), lineWidth: 2)
                            .background(Circle().fill(.white.opacity(0.35)))
                            .frame(width: 30, height: 30)
                            .offset(x: -4, y: -5)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .transition(.opacity)
        }
    }

    private func chip(_ title: String, _ icon: String, _ isOn: Bool) -> some View {
        Label("\(title) \(isOn ? "on" : "off")", systemImage: icon + (isOn ? ".fill" : ".slash.fill"))
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isOn ? Design.graphite : .white.opacity(0.85))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(isOn ? .white : Design.graphite.opacity(0.8)))
    }
}

// MARK: - Shortcuts

/// A keyboard with the keys of one shortcut lit.
struct KeyboardStage: View {
    /// Keys that belong to any shortcut, a little brighter than the rest.
    let used: [HotkeyCombo]
    let lit: HotkeyCombo?
    var height: CGFloat = 212
    /// Moves the keyboard down, clear of the window buttons.
    var drop: CGFloat = 0

    private struct Key: Hashable {
        let label: String
        var width: CGFloat = 1
        /// The left one lights up when a key exists twice.
        var isTwin = false
    }

    private static let rows: [[Key]] = [
        ["`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "="].map { Key(label: $0) } + [Key(label: "\u{232B}", width: 1.5)],
        [Key(label: "\u{21E5}", width: 1.5)] + ["Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", "[", "]", "\\"].map { Key(label: $0) },
        [Key(label: "\u{21EA}", width: 1.75)] + ["A", "S", "D", "F", "G", "H", "J", "K", "L", ";", "'"].map { Key(label: $0) } + [Key(label: "\u{21A9}", width: 1.75)],
        [Key(label: "\u{21E7}", width: 2.25)] + ["Z", "X", "C", "V", "B", "N", "M", ",", ".", "/"].map { Key(label: $0) } + [Key(label: "\u{21E7}", width: 2.25, isTwin: true)],
        [
            Key(label: "fn"), Key(label: "\u{2303}"), Key(label: "\u{2325}"), Key(label: "\u{2318}", width: 1.25), Key(label: "Space", width: 5),
            Key(label: "\u{2318}", width: 1.25, isTwin: true), Key(label: "\u{2325}", isTwin: true),
            Key(label: "\u{2190}"), Key(label: "\u{2191}\u{2193}"), Key(label: "\u{2192}"),
        ],
    ]

    var body: some View {
        let usedKeys = Set(used.flatMap(\.displayParts)), litKeys = Set(lit?.displayParts ?? [])
        SettingsStage(time: .night, height: height) {
            VStack(spacing: 4) {
                ForEach(Self.rows, id: \.self) { row in
                    HStack(spacing: 4) {
                        ForEach(row, id: \.self) { key in
                            if key.label.count == 2, key.label != "fn" {
                                // Up and down share one key, like on a MacBook.
                                VStack(spacing: 1) {
                                    ForEach(key.label.map(String.init), id: \.self) {
                                        cap(Key(label: $0), 13, litKeys, usedKeys)
                                    }
                                }
                            } else {
                                cap(key, 27, litKeys, usedKeys)
                            }
                        }
                    }
                }
            }
            .padding(11)
            .background(RoundedRectangle.panel.fill(Design.graphite.opacity(0.8)))
            .offset(y: drop)
            .animation(.easeOut(duration: 0.14), value: litKeys)
        }
        .accessibilityHidden(true)
    }

    private func cap(_ key: Key, _ height: CGFloat, _ litKeys: Set<String>, _ usedKeys: Set<String>) -> some View {
        let isLit = !key.isTwin && litKeys.contains(key.label)
        let isUsed = !key.isTwin && usedKeys.contains(key.label)
        return Text(key.label == "Space" ? "" : key.label)
            .font(.system(size: height < 20 ? 8 : 11, weight: .semibold))
            .foregroundStyle(isLit ? Design.graphite : .white.opacity(isUsed ? 0.95 : 0.45))
            .frame(width: key.width * 31 - 4, height: height)
            .background(
                RoundedRectangle(cornerRadius: height < 20 ? 4 : Design.Radius.small, style: .continuous)
                    .fill(isLit ? .white : .white.opacity(isUsed ? 0.2 : 0.08))
            )
            .shadow(color: .white.opacity(isLit ? 0.5 : 0), radius: 6)
    }
}
