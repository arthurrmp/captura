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
    let detail: LocalizedStringResource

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
                        Image(nsImage: .capturaMark)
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
                    Text("Recents").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                    HStack(spacing: 8) {
                        thumbnail(SamplePicture.page)
                        thumbnail(SamplePicture.lake(.evening))
                        thumbnail(SamplePicture.lake(.night))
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

/// What the row pointed at is about.
enum ScreenshotsHint { case file, window, area, desktop, copy, editor }

/// A small desktop right after a screenshot: what was captured, and what
/// Captura does with it. Like the keyboard, it follows the row pointed at.
struct ScreenshotsStage: View {
    @ObservedObject var preferences: Preferences
    var lit: ScreenshotsHint?
    @State private var bytes: Int?

    private var isArea: Bool { lit == .area }
    /// The file is on the desktop when it is saved there, and while its
    /// settings are being chosen.
    private var showsFile: Bool { lit != .desktop && (preferences.autoSaveToFolder || lit == .file) }
    /// What lies on the desktop, while that is the question.
    private var showsDesktop: Bool { lit == .desktop && !preferences.hidesDesktopFiles }

    /// Like the keys of the keyboard: the part a row is about stays bright.
    private func light(_ rows: ScreenshotsHint...) -> Double {
        guard let lit else { return 1 }
        return rows.contains(lit) ? 1 : 0.4
    }

    var body: some View {
        SettingsStage(time: .evening) {
            ZStack {
                captured
                    .opacity(preferences.openEditorAfterCapture ? light(.window, .area, .editor) : light(.window, .area))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 44)
                    .padding(.top, 10)
                VStack(alignment: .trailing, spacing: 0) {
                    if showsFile { file.opacity(preferences.autoSaveToFolder ? light(.file) : 1).transition(.scale(scale: 0.7).combined(with: .opacity)) }
                    if showsDesktop { desktop.transition(.scale(scale: 0.7).combined(with: .opacity)) }
                    Spacer(minLength: 0)
                    if !preferences.openEditorAfterCapture {
                        card.opacity(light(.copy, .editor)).transition(.offset(x: 24).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(12)
            }
            .animation(.snappy, value: showsFile)
            .animation(.snappy, value: showsDesktop)
            .animation(.snappy, value: isArea)
            .animation(.easeOut(duration: 0.14), value: lit)
            .animation(.snappy, value: preferences.includeWindowShadow)
            .animation(.snappy, value: preferences.roundedAreaCorners)
            .animation(.snappy, value: preferences.showsPointer)
            .animation(.snappy, value: preferences.openEditorAfterCapture)
            .animation(.snappy, value: preferences.copyToClipboardAfterCapture)
            .animation(.snappy, value: bytes)
        }
        .task(id: Key(preferences.fileOptions)) { await measure() }
        .accessibilityHidden(true)
    }

    // MARK: What was captured

    @ViewBuilder private var captured: some View {
        if preferences.openEditorAfterCapture {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(nsColor: Design.hex($0))).frame(width: 7, height: 7) }
                    Spacer()
                    Text("Copy")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Design.graphite)
                        .padding(.horizontal, 8)
                        .frame(height: 15)
                        .background(Capsule().fill(.white))
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                picture(width: 208)
                    .frame(width: 262, height: 144)
            }
            .frame(width: 262)
            .background(RoundedRectangle.item.fill(Design.graphite))
            .clipShape(.item)
            .shadow(color: .black.opacity(0.4), radius: 14, y: 8)
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        } else {
            picture(width: 250).transition(.scale(scale: 0.9).combined(with: .opacity))
        }
    }

    @ViewBuilder private func picture(width: CGFloat) -> some View {
        Group {
            if isArea {
                area(CGSize(width: width * 0.88, height: width * 0.55), corner: 16).transition(.opacity)
            } else {
                SampleWindow(width: width, shadow: preferences.includeWindowShadow).transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if preferences.showsPointer { Image(nsImage: NSCursor.arrow.image).offset(x: -width * 0.05, y: -width * 0.08).transition(.opacity) }
        }
    }

    private func area(_ size: CGSize, corner: CGFloat) -> some View {
        Image(nsImage: SamplePicture.area)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: preferences.roundedAreaCorners ? corner : 0, style: .continuous))
    }

    /// The same picture, small.
    @ViewBuilder private func small(_ size: CGSize, corner: CGFloat) -> some View {
        if isArea {
            area(size, corner: corner)
        } else {
            Image(nsImage: SamplePicture.page).resizable().interpolation(.high).frame(width: size.width, height: size.height)
        }
    }

    // MARK: What happens with it

    /// The card in the corner, as it comes after a screenshot.
    private var card: some View {
        small(CGSize(width: 144, height: 90), corner: 10)
        .overlay(alignment: .bottomLeading) {
            if let done = CaptureCardModel.done(isCopied: preferences.copyToClipboardAfterCapture, isSaved: preferences.autoSaveToFolder) {
                CardBadge(text: done, height: 20).padding(5)
            }
        }
        .background(Design.graphite.opacity(0.6))
        .clipShape(.item)
        .padding(CaptureCardModel.rim)
        .floatingPanel()
    }

    /// A folder and a photo, as people leave them there.
    private var desktop: some View {
        HStack(spacing: 0) {
            onDesktop(String(localized: "Holiday")) { Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().frame(width: 48, height: 48) }
            onDesktop(String(localized: "Lake.jpg")) {
                Image(nsImage: SamplePicture.lake(.noon)).resizable().scaledToFill().frame(width: 52, height: 35).clipShape(.rect(cornerRadius: 2))
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
        .frame(width: 160)
    }

    private func onDesktop(_ name: String, @ViewBuilder _ icon: () -> some View) -> some View {
        VStack(spacing: 2) {
            icon().frame(height: 48)
            Text(name).font(.system(size: 11, weight: .medium))
        }
        .frame(width: 76)
    }

    /// As the desktop of the Mac shows a file, with its size under the name.
    private var file: some View {
        VStack(spacing: 2) {
            small(CGSize(width: 54, height: 34), corner: 4)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .padding(.bottom, 2)
            Text("Screenshot.\(preferences.imageFormat.rawValue)").font(.system(size: 11, weight: .medium))
            Text(bytes.map(Self.size) ?? " ")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .contentTransition(.numericText())
                // Measured on the window, not on this area.
                .opacity(isArea ? 0 : 1)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
        .frame(width: 160)
    }

    // MARK: The real size of the file

    private struct Key: Hashable {
        let format: Preferences.ImageFormat, compact: Bool, standardResolution: Bool
        init(_ options: ImageEncoder.Options) { (format, compact, standardResolution) = (options.format, options.compact, options.standardResolution) }
    }

    /// The picture is always the same, so each size is only measured once.
    private static var measured: [Key: Int] = [:]

    private func measure() async {
        let options = preferences.fileOptions, page = SamplePicture.page
        if let known = Self.measured[Key(options)] { return bytes = known }
        guard let picture = page.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let points = page.size
        let result = await Task.detached(priority: .userInitiated) {
            ImageEncoder.data(for: picture, pointSize: points, options: options)?.count
        }.value
        Self.measured[Key(options)] = result
        if !Task.isCancelled { bytes = result }
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - Recording

/// What the video will show.
struct RecordingStage: View {
    @ObservedObject var preferences: Preferences
    /// The row about it is pointed at.
    var showsZoom = false

    private var isClose: Bool { preferences.recordZoom || showsZoom }

    var body: some View {
        SettingsStage(time: .morning) {
            HStack(spacing: 34) {
                VStack(spacing: 14) {
                    SampleWindow(width: 208, shadow: false)
                        // Clear of the corner, where the person is.
                        .overlay(alignment: .bottomTrailing) { pointer.offset(x: -56, y: -40) }
                        .padding(8)
                        // The frame is the edge of the video: only what is in it moves.
                        .scaleEffect(isClose ? preferences.recordCloseness : 1, anchor: UnitPoint(x: 0.78, y: 0.72))
                        .overlay { GeometryReader { over(in: $0.size) } }
                        .clipShape(RoundedRectangle(cornerRadius: Viewfinder.radius))
                        .overlay { AreaFrame(color: Design.live, hasEdge: false).padding(-3) }
                        .animation(Design.reducesMotion ? nil : .smooth(duration: 1), value: isClose)
                        .animation(Design.reducesMotion ? nil : .smooth(duration: 0.25), value: preferences.recordCloseness)
                    HStack(spacing: 7) {
                        chip(preferences.recordMicrophone ? "Microphone on" : "Microphone off", "mic", preferences.recordMicrophone)
                        chip(preferences.recordSystemAudio ? "Mac sound on" : "Mac sound off", "speaker", preferences.recordSystemAudio)
                    }
                }
                Readout(value: resolution, detail: preferences.recordCountdown ? "\(preferences.recordFPS) frames per second,\nstarts after 3, 2, 1" : "\(preferences.recordFPS) frames per second,\nstarts right away")
            }
            .animation(.snappy, value: preferences.recordQuality)
            .animation(.snappy, value: preferences.recordCursor)
            .animation(.snappy, value: preferences.recordClicks)
            .animation(.snappy, value: preferences.recordMicrophone)
            .animation(.snappy, value: preferences.recordSystemAudio)
            .animation(.snappy, value: preferences.recordCamera)
            .animation(.snappy, value: preferences.recordKeys)
        }
        .accessibilityHidden(true)
    }

    /// The person and a shortcut, where the video has them. The zoom does not move them.
    @ViewBuilder private func over(in size: CGSize) -> some View {
        let face = Face.box(preferences.recordFacePlace, max(preferences.recordFaceSize, 0.26), in: size)
        if preferences.recordCamera {
            Circle()
                .fill(Design.graphite)
                .overlay {
                    Image(systemName: "person.fill")
                        .font(.system(size: face.width * 0.62))
                        .foregroundStyle(.white.opacity(0.9))
                        .offset(y: face.width * 0.12)
                }
                .clipShape(Circle())
                .shadow(color: .black.opacity(0.3), radius: 4, y: 1)
                .frame(width: face.width, height: face.width)
                .position(x: face.midX, y: face.midY)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
        if preferences.recordKeys {
            let sign = CGSize(width: 40, height: 20), box = PressedKeys.box(sign, in: size, face: preferences.recordCamera ? face : nil)
            Text(verbatim: "\u{2318} S")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: sign.width, height: sign.height)
                .background(Capsule().fill(Design.graphite.opacity(0.86)))
                .position(x: box.midX, y: box.midY)
                .transition(.opacity)
        }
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

    private func chip(_ title: LocalizedStringResource, _ icon: String, _ isOn: Bool) -> some View {
        Label(title, systemImage: icon + (isOn ? ".fill" : ".slash.fill"))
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

    private static let upAndDown = "\u{2191}\u{2193}"

    private static let rows: [[Key]] = [
        ["`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "="].map { Key(label: $0) } + [Key(label: "\u{232B}", width: 1.5)],
        [Key(label: "\u{21E5}", width: 1.5)] + ["Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", "[", "]", "\\"].map { Key(label: $0) },
        [Key(label: "\u{21EA}", width: 1.75)] + ["A", "S", "D", "F", "G", "H", "J", "K", "L", ";", "'"].map { Key(label: $0) } + [Key(label: "\u{21A9}", width: 1.75)],
        [Key(label: "\u{21E7}", width: 2.25)] + ["Z", "X", "C", "V", "B", "N", "M", ",", ".", "/"].map { Key(label: $0) } + [Key(label: "\u{21E7}", width: 2.25, isTwin: true)],
        [
            Key(label: "fn"), Key(label: "\u{2303}"), Key(label: "\u{2325}"), Key(label: "\u{2318}", width: 1.25), Key(label: KeyNames.space, width: 5),
            Key(label: "\u{2318}", width: 1.25, isTwin: true), Key(label: "\u{2325}", isTwin: true),
            Key(label: "\u{2190}"), Key(label: upAndDown), Key(label: "\u{2192}"),
        ],
    ]

    var body: some View {
        let usedKeys = Set(used.flatMap(\.displayParts)), litKeys = Set(lit?.displayParts ?? [])
        SettingsStage(time: .night, height: height) {
            VStack(spacing: 4) {
                ForEach(Self.rows, id: \.self) { row in
                    HStack(spacing: 4) {
                        ForEach(row, id: \.self) { key in
                            if key.label == Self.upAndDown {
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
        return Text(key.label == KeyNames.space ? "" : key.label)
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
