import SwiftUI
import AppKit
import Translation
import UniformTypeIdentifiers

// MARK: - Editor state

enum EditorTool: Hashable {
    case select
    case crop
    case annotate(AnnotationTool)
}

/// Decorative background applied around the capture at export time.
enum CaptureBackground: Equatable, Identifiable {
    case none
    case gradient(name: String, colors: [NSColor], angle: CGFloat)
    case solid(name: String, color: NSColor)

    var id: String {
        switch self {
        case .none: return "none"
        case .gradient(let name, _, _): return name
        case .solid(let name, _): return name
        }
    }

    /// How it looks in a small swatch; nil for no background.
    var swatch: AnyShapeStyle? {
        switch self {
        case .none: nil
        case .solid(_, let color): AnyShapeStyle(Color(nsColor: color))
        case .gradient(_, let colors, _):
            AnyShapeStyle(LinearGradient(colors: colors.map { Color(nsColor: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    static let presets: [CaptureBackground] = [
        .none,
        .gradient(name: "Twilight", colors: [
            NSColor(calibratedRed: 0.29, green: 0.23, blue: 0.78, alpha: 1),
            NSColor(calibratedRed: 0.72, green: 0.27, blue: 0.84, alpha: 1),
        ], angle: 35),
        .gradient(name: "Sunset", colors: [
            NSColor(calibratedRed: 0.95, green: 0.45, blue: 0.30, alpha: 1),
            NSColor(calibratedRed: 0.93, green: 0.26, blue: 0.58, alpha: 1),
        ], angle: 40),
        .gradient(name: "Ocean", colors: [
            NSColor(calibratedRed: 0.10, green: 0.45, blue: 0.85, alpha: 1),
            NSColor(calibratedRed: 0.20, green: 0.80, blue: 0.85, alpha: 1),
        ], angle: 35),
        .gradient(name: "Forest", colors: [
            NSColor(calibratedRed: 0.07, green: 0.55, blue: 0.42, alpha: 1),
            NSColor(calibratedRed: 0.55, green: 0.85, blue: 0.45, alpha: 1),
        ], angle: 35),
        .gradient(name: "Dusk", colors: [
            NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.18, alpha: 1),
            NSColor(calibratedRed: 0.35, green: 0.30, blue: 0.52, alpha: 1),
        ], angle: 60),
        .solid(name: "Graphite", color: NSColor(calibratedWhite: 0.16, alpha: 1)),
        .solid(name: "Paper", color: NSColor(calibratedWhite: 0.94, alpha: 1)),
    ]

    /// Wraps `image` in this background with padding, rounded corners and a
    /// soft shadow. Rendered at the image's native pixel scale.
    func render(around image: NSImage, padding: CGFloat) -> NSImage {
        guard self != .none,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return image }

        let scale = image.size.width > 0 ? CGFloat(cgImage.width) / image.size.width : 1
        let padPx = padding * scale
        let width = cgImage.width + Int(padPx * 2)
        let height = cgImage.height + Int(padPx * 2)

        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: ImageEncoder.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        let full = CGRect(x: 0, y: 0, width: width, height: height)
        switch self {
        case .none:
            break
        case .solid(_, let color):
            ctx.setFillColor(color.cgColor)
            ctx.fill(full)
        case .gradient(_, let colors, let angle):
            let cgColors = colors.map(\.cgColor) as CFArray
            if let gradient = CGGradient(colorsSpace: ImageEncoder.sRGB, colors: cgColors, locations: nil) {
                let radians = angle * .pi / 180
                let dx = cos(radians), dy = sin(radians)
                let half = hypot(full.width, full.height) / 2
                let center = CGPoint(x: full.midX, y: full.midY)
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: center.x - dx * half, y: center.y - dy * half),
                    end: CGPoint(x: center.x + dx * half, y: center.y + dy * half),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        }

        let imageRect = CGRect(x: padPx, y: padPx, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        let radius = min(14 * scale, imageRect.width / 4, imageRect.height / 4)
        let path = CGPath(roundedRect: imageRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Cast the shadow from the rounded shape, then clip and draw the capture.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -10 * scale),
            blur: 32 * scale,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.4)
        )
        ctx.addPath(path)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.draw(cgImage, in: imageRect)
        ctx.restoreGState()

        guard let output = ctx.makeImage() else { return image }
        return NSImage(
            cgImage: output,
            size: NSSize(width: image.size.width + padding * 2, height: image.size.height + padding * 2)
        )
    }
}

@MainActor
final class EditorState: ObservableObject {
    @Published var tool: EditorTool = .annotate(.arrow)
    @Published var color: Color = Color(nsColor: .systemRed)
    @Published var strokeWidth: Double = 3
    @Published var arrowHeadLength: Double = 18
    @Published var background: CaptureBackground = .none
    @Published var backgroundPadding: Double = 48
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var backdropImage: NSImage?
    /// The same picture, only a few pixels large: the glow behind the canvas.
    @Published var glow: NSImage?
    /// Payload of a QR code detected in the capture, if any.
    @Published var qrPayload: String?
    /// True while the capture currently shows a lifted subject (toggle state).
    @Published var isSubjectLifted = false
    /// Paragraphs pending translation plus the session trigger (Translation
    /// framework sessions live on a SwiftUI task modifier). Results come
    /// back in order via the completion; nil means the framework declined.
    @Published var translationConfig: TranslationSession.Configuration?
    var translationTexts: [String] = []
    var onTranslationResults: (([String]?) -> Void)?

    /// Language pair popover shown before translating; the defaults preselect
    /// its pickers (source nil = auto-detect).
    @Published var translationPickerShown = false
    var translationDefaultSource: Locale.Language?
    var translationDefaultTarget: Locale.Language?

    private var lastTranslationSource: Locale.Language?
    private var lastTranslationTarget: Locale.Language?

    func requestTranslation(_ texts: [String], source: Locale.Language?, target: Locale.Language?, completion: @escaping ([String]?) -> Void) {
        translationTexts = texts
        onTranslationResults = completion
        if translationConfig != nil, source == lastTranslationSource, target == lastTranslationTarget {
            translationConfig?.invalidate()
        } else {
            translationConfig = TranslationSession.Configuration(source: source, target: target)
        }
        lastTranslationSource = source
        lastTranslationTarget = target
    }
    @Published private(set) var toast: Toast?

    struct Toast: Equatable {
        let icon: String
        let message: String
    }

    private var toastTask: Task<Void, Never>?

    func showToast(icon: String, _ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(duration: 0.35)) {
            toast = Toast(icon: icon, message: message)
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { self.toast = nil }
        }
    }
}

struct EditorActions {
    var undo: () -> Void = {}
    var redo: () -> Void = {}
    var copy: () -> Void = {}
    var save: () -> Void = {}
    var share: (NSView?) -> Void = { _ in }
    var ocr: () -> Void = {}
    var liftSubject: () -> Void = {}
    var openQR: () -> Void = {}
    var blurFaces: () -> Void = {}
    var translate: () -> Void = {}
    /// Runs the translation with the pair picked in the popover
    /// (source nil = auto-detect).
    var performTranslate: (Locale.Language?, Locale.Language?) -> Void = { _, _ in }
}

// MARK: - Root view

struct EditorRootView: View {
    @ObservedObject var state: EditorState
    let canvasView: EditorCanvasView
    let actions: EditorActions
    @State private var shareAnchor: NSView?

    var body: some View {
        ZStack {
            backdrop

            CanvasHost(canvasView: canvasView)
                .ignoresSafeArea()

            // Shade for the toolbar when a zoomed picture runs under it.
            LinearGradient(colors: [Design.graphite.opacity(0.95), Design.graphite.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: 76)
                .frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                Spacer()

                ToolPalette(state: state)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 16)
            }

            VStack {
                if let toast = state.toast {
                    ToastView(toast: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .padding(.top, 8)
        }
        .tint(Design.ink)
        .frame(minWidth: 640, minHeight: 440) // below this the tools do not fit
        .toolbar { EditorToolbar(state: state, actions: actions, shareAnchor: $shareAnchor) }
        .translationTask(state.translationConfig) { session in
            let texts = state.translationTexts
            guard !texts.isEmpty else { return }
            let requests = texts.enumerated().map { index, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: "\(index)")
            }
            do {
                let responses = try await session.translations(from: requests)
                var ordered = texts
                for response in responses {
                    if let id = response.clientIdentifier, let index = Int(id), ordered.indices.contains(index) {
                        ordered[index] = response.targetText
                    }
                }
                state.onTranslationResults?(ordered)
            } catch {
                state.onTranslationResults?(nil)
            }
        }
    }

    private var backdrop: some View {
        // The blurred echo of the capture lives in an overlay so its
        // scaledToFill size can never inflate the layout (which would push
        // the floating bars outside the window at wide aspect ratios).
        Design.graphite
            .overlay {
                Image(nsImage: state.glow ?? NSImage())
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .blur(radius: 60, opaque: true)
                    .saturation(1.4)
                    .opacity(0.09)
            }
            .clipped()
            .ignoresSafeArea()
    }
}

// MARK: - Floating tool palette

private struct ToolPalette: View {
    @ObservedObject var state: EditorState
    @State private var colorPopoverShown = false
    @State private var backgroundPopoverShown = false

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 2) {
                    ForEach(AnnotationTool.allCases) { tool in
                        PaletteButton(
                            icon: tool.icon,
                            label: tool.displayName,
                            shortcut: tool.shortcutLabel,
                            isSelected: state.tool == .annotate(tool)
                        ) {
                            state.tool = .annotate(tool)
                        }
                    }

                    paletteDivider

                    PaletteButton(
                        icon: "crop",
                        label: "Crop",
                        shortcut: "C",
                        isSelected: state.tool == .crop
                    ) {
                        state.tool = .crop
                    }
                }
                .padding(6)
                .floatingBar()

                HStack(spacing: 2) {
                    PaletteAccessoryButton(help: "Color of arrows and text") {
                        colorPopoverShown.toggle()
                    } label: {
                        Circle()
                            .fill(state.color)
                            .frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                    }
                    .popover(isPresented: $colorPopoverShown, arrowEdge: .top) {
                        ColorSwatchPopover(selection: $state.color)
                    }

                    PaletteAccessoryButton(help: "Background behind the picture") {
                        backgroundPopoverShown.toggle()
                    } label: {
                        // The picture on its backdrop, in the chosen color.
                        RoundedRectangle.small
                            .fill(state.background.swatch ?? AnyShapeStyle(.white.opacity(0.25)))
                            .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                            .frame(width: 22, height: 20)
                            .overlay { RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 11, height: 8) }
                    }
                    .popover(isPresented: $backgroundPopoverShown, arrowEdge: .top) {
                        BackgroundPopover(state: state)
                    }
                }
                .padding(6)
                .floatingBar()
            }
        }
    }

    private var paletteDivider: some View {
        Divider()
            .frame(height: 18)
            .padding(.horizontal, 4)
    }
}

// MARK: - Color swatches

struct ColorSwatchPopover: View {
    @Binding var selection: Color
    @Environment(\.dismiss) private var dismiss

    private static let presets: [Color] = [
        Color(nsColor: .systemRed),
        Color(nsColor: .systemOrange),
        Color(nsColor: .systemYellow),
        Color(nsColor: .systemGreen),
        Color(nsColor: .systemBlue),
        Color(nsColor: .systemIndigo),
        Color(nsColor: .systemPink),
        Color(nsColor: .white),
        Color(nsColor: .black),
        Color(nsColor: .systemGray),
    ]

    var body: some View {
        VStack(spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(26), spacing: 10), count: 5), spacing: 10) {
                ForEach(Array(Self.presets.enumerated()), id: \.offset) { _, color in
                    Button {
                        selection = color
                        dismiss()
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1))
                            .overlay {
                                if selection == color {
                                    Circle()
                                        .strokeBorder(Design.ink, lineWidth: 2)
                                        .padding(-4)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            ColorPicker("Custom", selection: $selection, supportsOpacity: false)
                .font(.system(size: 12))
        }
        .padding(14)
    }
}

// MARK: - Export background

struct BackgroundPopover: View {
    @ObservedObject var state: EditorState

    private var previewImage: NSImage? {
        guard let base = state.backdropImage else { return nil }
        // Downscale before compositing so slider drags stay fluid.
        let targetWidth: CGFloat = 240
        let ratio = targetWidth / max(base.size.width, 1)
        let small = NSImage(size: NSSize(width: targetWidth, height: base.size.height * ratio))
        small.lockFocus()
        base.draw(in: NSRect(origin: .zero, size: small.size))
        small.unlockFocus()
        return state.background.render(around: small, padding: CGFloat(state.backgroundPadding) * ratio)
    }

    var body: some View {
        VStack(spacing: 14) {
            if let preview = previewImage {
                Image(nsImage: preview)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 248, height: 165)
                    .clipShape(.item)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 8), count: 8), spacing: 8) {
                ForEach(CaptureBackground.presets) { preset in
                    Button {
                        state.background = preset
                    } label: {
                        backgroundSwatch(for: preset)
                            .frame(width: 24, height: 24)
                            .overlay {
                                if state.background == preset {
                                    Circle()
                                        .strokeBorder(Design.ink, lineWidth: 2)
                                        .padding(-3.5)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(preset.id == "none" ? "No background" : preset.id)
                }
            }

            HStack {
                Text("Border")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Slider(value: $state.backgroundPadding, in: 16...128)
                    .tint(Design.quiet)
                    .background(Capsule().fill(Design.fillHover).frame(height: 4))
                    .disabled(state.background == .none)
                Text("\(Int(state.backgroundPadding))")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    @ViewBuilder
    private func backgroundSwatch(for preset: CaptureBackground) -> some View {
        switch preset {
        case .none:
            Circle()
                .strokeBorder(.secondary, lineWidth: 1.5)
                .overlay {
                    Image(systemName: "slash.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
        case .solid(_, let color):
            Circle()
                .fill(Color(nsColor: color))
                .overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1))
        case .gradient(_, let colors, _):
            Circle()
                .fill(LinearGradient(
                    colors: colors.map { Color(nsColor: $0) },
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
                .overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1))
        }
    }
}

// MARK: - Translate language pair

private struct TranslateLanguagePopover: View {
    @ObservedObject var state: EditorState
    let onTranslate: (Locale.Language?, Locale.Language?) -> Void

    /// Languages the on-device Translation framework supports, sorted by
    /// localized display name. Loaded async when the popover appears.
    @State private var languages: [Locale.Language] = []
    @State private var source: Locale.Language?
    @State private var target: Locale.Language?

    private var samePair: Bool {
        source != nil && source == target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, verticalSpacing: 8) {
                GridRow {
                    Text("From")
                        .foregroundStyle(.secondary)
                    Picker("From", selection: $source) {
                        Text("Auto-detect").tag(Locale.Language?.none)
                        Divider()
                        ForEach(languages, id: \.maximalIdentifier) { language in
                            Text(Self.displayName(language)).tag(Optional(language))
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("To")
                        .foregroundStyle(.secondary)
                    Picker("To", selection: $target) {
                        ForEach(languages, id: \.maximalIdentifier) { language in
                            Text(Self.displayName(language)).tag(Optional(language))
                        }
                    }
                    .labelsHidden()
                }
            }
            .font(.system(size: 12))

            Button {
                state.translationPickerShown = false
                onTranslate(source, target)
            } label: {
                Text("Translate")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.ink)
            .keyboardShortcut(.defaultAction)
            .disabled(target == nil || samePair)
        }
        .padding(14)
        .frame(width: 240)
        .task {
            let supported = await LanguageAvailability().supportedLanguages
            languages = supported.sorted { Self.displayName($0) < Self.displayName($1) }
            source = Self.match(state.translationDefaultSource, in: languages)
            target = Self.match(state.translationDefaultTarget, in: languages)
                ?? languages.first { $0.languageCode?.identifier == "en" }
                ?? languages.first
        }
    }

    private static func displayName(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier)
            ?? language.minimalIdentifier
    }

    /// Maps a preferred language onto the framework's supported list: exact
    /// identifier first, then same language + script (zh-Hans vs zh-Hant),
    /// then same language code (en-NZ lands on en-US).
    private static func match(_ language: Locale.Language?, in supported: [Locale.Language]) -> Locale.Language? {
        guard let language else { return nil }
        if let exact = supported.first(where: { $0.maximalIdentifier == language.maximalIdentifier }) {
            return exact
        }
        let code = language.languageCode?.identifier
        if let script = supported.first(where: {
            $0.languageCode?.identifier == code && $0.script == language.script
        }) {
            return script
        }
        return supported.first { $0.languageCode?.identifier == code }
    }
}

// MARK: - Toolbar

/// The window's own toolbar: macOS draws the glass, the groups and the
/// spacing, on the same line as the window buttons.
private struct EditorToolbar: ToolbarContent {
    @ObservedObject var state: EditorState
    let actions: EditorActions
    @Binding var shareAnchor: NSView?

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            button("Undo", "arrow.uturn.backward", "\u{2318}Z", actions.undo).disabled(!state.canUndo)
            button("Redo", "arrow.uturn.forward", "\u{21E7}\u{2318}Z", actions.redo).disabled(!state.canRedo)
        }
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            button("Copy text", "text.viewfinder", "\u{2318}R", actions.ocr)
            Toggle(isOn: Binding(get: { state.isSubjectLifted }, set: { _ in actions.liftSubject() })) {
                Label("Remove background", systemImage: "person.and.background.dotted")
            }
            .help(state.isSubjectLifted ? "Restore background (U)" : "Remove background (U)")
            button("Blur faces", "face.dashed", "F", actions.blurFaces)
            button("Translate", "translate", "\u{2318}T", actions.translate)
                .popover(isPresented: $state.translationPickerShown, arrowEdge: .bottom) {
                    TranslateLanguagePopover(state: state, onTranslate: actions.performTranslate)
                }
            if state.qrPayload != nil {
                button("Open QR code", "qrcode", "Q", actions.openQR)
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            button("Save", "square.and.arrow.down", "\u{2318}S", actions.save)
            Button { actions.share(shareAnchor) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .help("Share")
                .background(AnchorProvider(view: $shareAnchor))
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        // What nearly everyone does next gets its name.
        ToolbarItem(placement: .primaryAction) {
            CopyButton(help: "Copy the picture (\u{2318}C)", action: actions.copy)
        }
    }

    private func button(_ title: String, _ icon: String, _ keys: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }.help("\(title) (\(keys))")
    }
}

/// The one filled button of a toolbar.
struct CopyButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Copy").fontWeight(.semibold).foregroundStyle(Design.paper).padding(.horizontal, 6)
        }
        .buttonStyle(.glassProminent)
        .tint(Design.ink)
        .help(help)
    }
}

// MARK: - Palette button

private struct PaletteButton: View {
    let icon: String
    let label: String
    var shortcut: String?
    var isSelected = false
    var isDisabled = false
    /// Where the hover tooltip appears relative to the button.
    var tooltipEdge: VerticalEdge = .top
    let action: () -> Void

    @State private var isHovered = false
    @State private var showTooltip = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Design.graphite : .white)
                .frame(width: 32, height: 32)
                .background {
                    if isSelected {
                        selectionIndicator
                            .transition(.opacity)
                    } else if isHovered && !isDisabled {
                        Circle().fill(.white.opacity(0.16))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.35 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.easeInOut(duration: 0.15), value: isSelected)
        .task(id: isHovered) {
            guard isHovered, !isDisabled else {
                showTooltip = false
                return
            }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, isHovered else { return }
            withAnimation(.easeOut(duration: 0.15)) { showTooltip = true }
        }
        .overlay(alignment: tooltipEdge == .top ? .top : .bottom) {
            if showTooltip {
                TooltipChip(label: label, shortcut: shortcut)
                    .offset(y: tooltipEdge == .top ? -40 : 40)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(label)
    }

    private var selectionIndicator: some View {
        Circle().fill(.white)
    }
}

/// Palette button for the color/background accessories: same hover highlight
/// as the tool buttons, wrapped around an arbitrary label (a swatch, a glyph).
private struct PaletteAccessoryButton<Label: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder var label: Label

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label
                .frame(width: 32, height: 32)
                .background {
                    if isHovered {
                        Circle().fill(.white.opacity(0.16))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// Small floating name + shortcut chip shown when hovering a tool.
private struct TooltipChip: View {
    let label: String
    var shortcut: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
            if let shortcut {
                Text(shortcut)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle.small.fill(.white.opacity(0.14)))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Design.graphite))
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .fixedSize()
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        .zIndex(10)
    }
}

/// Invisible NSView placed behind a SwiftUI button so AppKit popovers/pickers
/// can be anchored to the button's actual frame.
struct AnchorProvider: NSViewRepresentable {
    @Binding var view: NSView?

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        DispatchQueue.main.async { view = anchor }
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Toast

private struct ToastView: View {
    let toast: EditorState.Toast

    var body: some View {
        Label(toast.message, systemImage: toast.icon)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 17)
            .frame(height: 40)
            .floatingBar()
    }
}

// MARK: - Canvas host

struct CanvasHost: NSViewRepresentable {
    let canvasView: EditorCanvasView

    func makeNSView(context: Context) -> NSScrollView {
        let clipView = CenteringClipView()
        clipView.drawsBackground = false

        let scrollView = FittingScrollView()
        scrollView.contentView = clipView
        // CenteringClipView reads safeAreaInsets directly, so we don't want the
        // system to auto-set contentInsets (which it does in screen-space and
        // conflicts with magnification scaling).
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.additionalSafeAreaInsets.bottom = 72 // the tools
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 8.0
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false

        scrollView.documentView = canvasView

        // Re-fit whenever the live framing (background/padding) changes so the
        // padded card stays fully visible.
        canvasView.onFitRequested = { [weak scrollView] in
            scrollView?.fitContent()
        }

        return scrollView
    }

    // Unused by CanvasHost now but kept for future callers.
    /// Scrolls so the image is centered. The canvas is larger than the image
    /// (working margin for overhanging annotations), so the default origin
    /// would show margin space. Scroll coordinates live in the document's
    /// FRAME space, where the image sits `contentMargin` in from the corner.
    private static func centerImage(_ scrollView: NSScrollView, _ canvasView: EditorCanvasView) {
        let clipBounds = scrollView.contentView.bounds
        guard clipBounds.width > 0 else { return }
        let margin = EditorCanvasView.contentMargin
        scrollView.contentView.setBoundsOrigin(NSPoint(
            x: margin + canvasView.image.size.width / 2 - clipBounds.width / 2,
            y: margin + canvasView.image.size.height / 2 - clipBounds.height / 2
        ))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

/// Fits and centers the capture during the FIRST layout pass, before any
/// frame is drawn: no async correction, no visible jump.
final class FittingScrollView: NSScrollView {
    /// The size and zoom of the last automatic fit.
    private var fitted: (size: NSSize, zoom: CGFloat)?

    override func layout() {
        super.layout()
        // Again when the window changes size, unless the zoom was changed by
        // hand since.
        guard fitted.map({ $0.size != contentView.frame.size && abs($0.zoom - magnification) < 0.0001 }) ?? true,
              contentView.frame.width > 1,
              let canvas = documentView as? EditorCanvasView,
              canvas.image.size.width > 0
        else { return }
        fitContent()
    }

    /// Zooms and centers so the capture (plus any live background padding) fits
    /// the viewport. Called on first layout and whenever the framing changes.
    func fitContent() {
        guard contentView.frame.width > 1,
              let canvas = documentView as? EditorCanvasView,
              canvas.image.size.width > 0
        else { return }

        let clipSize = contentView.frame.size
        let target = canvas.previewFitRect
        guard target.width > 0, target.height > 0 else { return }

        // Between the toolbar and the tools, never under them.
        let safe = safeAreaInsets
        let viewportPad: CGFloat = 40
        let fit = min(
            (clipSize.width - viewportPad) / target.width,
            (clipSize.height - safe.top - safe.bottom - viewportPad) / target.height
        )
        // Never enlarge past 100%; only shrink to fit.
        magnification = max(min(fit, 1), minMagnification)
        fitted = (clipSize, magnification)

        // contentView.bounds may not reflect the new magnification yet;
        // derive the visible size in document coordinates directly.
        let m = max(magnification, 0.001)
        let margin = EditorCanvasView.contentMargin
        contentView.setBoundsOrigin(NSPoint(
            x: margin + target.midX - (clipSize.width / m) / 2,
            y: margin + target.midY - ((clipSize.height + (canvas.isFlipped ? safe.top - safe.bottom : safe.bottom - safe.top)) / m) / 2
        ))
        reflectScrolledClipView(contentView)
    }
}

/// Centers the document in the VISIBLE area (accounting for safe area occlusion
/// from the titlebar). Treats occluded viewport regions in screen-space,
/// converts to document-space via magnification, then centers / clamps directly
/// against `proposedBounds`, no `super` call.
private final class CenteringClipView: NSClipView {

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        guard let documentView, let scrollView = enclosingScrollView else {
            return super.constrainBoundsRect(proposedBounds)
        }

        var rect = proposedBounds

        // Screen-space → bounds-space conversion factor = 1 / magnification.
        let scale = frame.width > 0 ? rect.width / frame.width : 1
        let safe = scrollView.safeAreaInsets
        let occLeft = safe.left * scale
        let occRight = safe.right * scale
        let occTop = safe.top * scale
        let occBottom = safe.bottom * scale

        // For unflipped views (origin bottom-left), titlebar safe area is at top.
        let occMinY = isFlipped ? occTop : occBottom
        let occMaxY = isFlipped ? occBottom : occTop

        let doc = documentView.frame
        let visibleW = rect.width - occLeft - occRight
        let visibleH = rect.height - occMinY - occMaxY

        // Horizontal: center in visible region when doc fits; clamp otherwise.
        if doc.width <= visibleW {
            rect.origin.x = doc.midX - (rect.width + occLeft - occRight) / 2
        } else {
            let minX = doc.minX - occLeft
            let maxX = doc.maxX - rect.width + occRight
            rect.origin.x = max(minX, min(maxX, rect.origin.x))
        }

        // Vertical: same pattern, with flip-aware insets.
        if doc.height <= visibleH {
            rect.origin.y = doc.midY - (rect.height + occMinY - occMaxY) / 2
        } else {
            let minY = doc.minY - occMinY
            let maxY = doc.maxY - rect.height + occMaxY
            rect.origin.y = max(minY, min(maxY, rect.origin.y))
        }

        return backingAlignedRect(rect, options: .alignAllEdgesNearest)
    }
}

// MARK: - AnnotationTool shortcut display

extension AnnotationTool {
    var shortcutLabel: String {
        switch self {
        case .arrow: return "A"
        case .line: return "L"
        case .rectangle: return "R"
        case .ellipse: return "O"
        case .text: return "T"
        case .blur: return "B"
        case .highlight: return "H"
        case .number: return "N"
        }
    }

    static func tool(forKey key: String) -> AnnotationTool? {
        switch key {
        case "a": return .arrow
        case "l": return .line
        case "r": return .rectangle
        case "o": return .ellipse
        case "t": return .text
        case "b": return .blur
        case "h": return .highlight
        case "n": return .number
        default: return nil
        }
    }
}
