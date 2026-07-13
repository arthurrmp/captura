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
            space: CGColorSpaceCreateDeviceRGB(),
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
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cgColors, locations: nil) {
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
    var pin: () -> Void = {}
    var liftSubject: () -> Void = {}
    var openQR: () -> Void = {}
    var blurFaces: () -> Void = {}
    var translate: () -> Void = {}
    /// Runs the translation with the pair picked in the popover
    /// (source nil = auto-detect).
    var performTranslate: (Locale.Language?, Locale.Language?) -> Void = { _, _ in }
}

/// Drag payload that renders the annotated capture to a PNG file on drop.
struct CaptureExport: Transferable {
    let exportFile: @Sendable () async -> URL?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .png) { item in
            guard let url = await item.exportFile() else {
                throw CocoaError(.fileWriteUnknown)
            }
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}

// MARK: - Root view

struct EditorRootView: View {
    @ObservedObject var state: EditorState
    let canvasView: EditorCanvasView
    let actions: EditorActions
    let export: CaptureExport

    var body: some View {
        ZStack {
            backdrop

            CanvasHost(canvasView: canvasView)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    ActionBar(state: state, actions: actions)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)

                Spacer()

                ToolPalette(state: state)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        DragExportChip(image: state.backdropImage ?? canvasView.image, export: export)
                            .padding(.leading, 16)
                    }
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
        Color(white: 0.11)
            .overlay {
                Image(nsImage: state.backdropImage ?? canvasView.image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 70, opaque: true)
                    .saturation(1.4)
                    .opacity(0.22)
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
                .glassEffect(.regular, in: .capsule)

                HStack(spacing: 12) {
                    Button {
                        colorPopoverShown.toggle()
                    } label: {
                        Circle()
                            .fill(state.color)
                            .frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Annotation color")
                    .popover(isPresented: $colorPopoverShown, arrowEdge: .top) {
                        ColorSwatchPopover(selection: $state.color)
                    }

                    Button {
                        backgroundPopoverShown.toggle()
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(state.background == .none ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.accentColor))
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Export background")
                    .popover(isPresented: $backgroundPopoverShown, arrowEdge: .top) {
                        BackgroundPopover(state: state)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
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

private struct ColorSwatchPopover: View {
    @Binding var selection: Color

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
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                            .overlay {
                                if selection == color {
                                    Circle()
                                        .strokeBorder(Color.accentColor, lineWidth: 2)
                                        .padding(-3)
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

private struct BackgroundPopover: View {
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
                    .frame(width: 240, height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 10), count: 4), spacing: 10) {
                ForEach(CaptureBackground.presets) { preset in
                    Button {
                        state.background = preset
                    } label: {
                        backgroundSwatch(for: preset)
                            .frame(width: 28, height: 28)
                            .overlay {
                                if state.background == preset {
                                    Circle()
                                        .strokeBorder(Color.accentColor, lineWidth: 2)
                                        .padding(-3)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(preset.id == "none" ? "No background" : preset.id)
                }
            }

            HStack {
                Text("Padding")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $state.backgroundPadding, in: 16...128, step: 4)
                    .disabled(state.background == .none)
                Text("\(Int(state.backgroundPadding))")
                    .font(.caption.monospacedDigit())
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
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
        case .gradient(_, let colors, _):
            Circle()
                .fill(LinearGradient(
                    colors: colors.map { Color(nsColor: $0) },
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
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

// MARK: - Drag-out export chip

private struct DragExportChip: View {
    let image: NSImage
    let export: CaptureExport

    @State private var isHovered = false

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: 58, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.25), lineWidth: 1))
            .padding(5)
            .glassEffect(.regular, in: .rect(cornerRadius: 13))
            .draggable(export)
            .scaleEffect(isHovered ? 1.06 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isHovered)
            .onHover { isHovered = $0 }
            .pointerStyle(.grabIdle)
            .help("Drag out to export as PNG")
            .accessibilityLabel("Capture thumbnail, drag out to export")
    }
}

// MARK: - Action bar

private struct ActionBar: View {
    @ObservedObject var state: EditorState
    let actions: EditorActions

    @State private var shareAnchor: NSView?

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    PaletteButton(
                        icon: "arrow.uturn.backward",
                        label: "Undo",
                        shortcut: "⌘Z",
                        isDisabled: !state.canUndo,
                        tooltipEdge: .bottom,
                        action: actions.undo
                    )
                    PaletteButton(
                        icon: "arrow.uturn.forward",
                        label: "Redo",
                        shortcut: "⇧⌘Z",
                        isDisabled: !state.canRedo,
                        tooltipEdge: .bottom,
                        action: actions.redo
                    )
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)

                HStack(spacing: 2) {
                    PaletteButton(
                        icon: "text.viewfinder",
                        label: "Select Text",
                        shortcut: "⌘R",
                        tooltipEdge: .bottom,
                        action: actions.ocr
                    )
                    PaletteButton(
                        icon: "person.and.background.dotted",
                        label: state.isSubjectLifted ? "Restore Background" : "Remove Background",
                        shortcut: "U",
                        isSelected: state.isSubjectLifted,
                        tooltipEdge: .bottom,
                        action: actions.liftSubject
                    )
                    PaletteButton(
                        icon: "pin",
                        label: "Pin to Screen",
                        shortcut: "P",
                        tooltipEdge: .bottom,
                        action: actions.pin
                    )
                    PaletteButton(
                        icon: "face.dashed",
                        label: "Blur Faces",
                        shortcut: "F",
                        tooltipEdge: .bottom,
                        action: actions.blurFaces
                    )
                    PaletteButton(
                        icon: "translate",
                        label: "Translate Text",
                        shortcut: "\u{2318}T",
                        tooltipEdge: .bottom,
                        action: actions.translate
                    )
                    .popover(isPresented: $state.translationPickerShown, arrowEdge: .bottom) {
                        TranslateLanguagePopover(state: state, onTranslate: actions.performTranslate)
                    }
                    if state.qrPayload != nil {
                        PaletteButton(
                            icon: "qrcode",
                            label: "Open QR Code",
                            shortcut: "Q",
                            tooltipEdge: .bottom,
                        action: actions.openQR
                        )
                    }
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)

                HStack(spacing: 2) {
                    PaletteButton(
                        icon: "doc.on.doc",
                        label: "Copy",
                        shortcut: "⌘C",
                        tooltipEdge: .bottom,
                        action: actions.copy
                    )
                    PaletteButton(
                        icon: "square.and.arrow.down",
                        label: "Save",
                        shortcut: "⌘S",
                        tooltipEdge: .bottom,
                        action: actions.save
                    )
                    PaletteButton(
                        icon: "square.and.arrow.up",
                        label: "Share",
                        shortcut: nil,
                        tooltipEdge: .bottom,
                        action: { actions.share(shareAnchor) }
                    )
                    .background(AnchorProvider(view: $shareAnchor))
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)
            }
        }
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
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .frame(width: 28, height: 28)
                .background {
                    if isSelected {
                        selectionIndicator
                            .transition(.opacity)
                    } else if isHovered && !isDisabled {
                        Circle().fill(.primary.opacity(0.28))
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
                    .offset(y: tooltipEdge == .top ? -34 : 34)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(label)
    }

    private var selectionIndicator: some View {
        Circle().fill(Color.accentColor.gradient)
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
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.14)))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .fixedSize()
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        .zIndex(10)
    }
}

/// Invisible NSView placed behind a SwiftUI button so AppKit popovers/pickers
/// can be anchored to the button's actual frame.
private struct AnchorProvider: NSViewRepresentable {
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
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: .capsule)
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
    private var didInitialFit = false

    override func layout() {
        super.layout()
        guard !didInitialFit,
              contentView.frame.width > 1,
              let canvas = documentView as? EditorCanvasView,
              canvas.image.size.width > 0
        else { return }
        didInitialFit = true

        let clipSize = contentView.frame.size
        let image = canvas.image.size
        let padding: CGFloat = 48
        let fit = min(
            (clipSize.width - padding) / image.width,
            (clipSize.height - padding) / image.height
        )
        if fit < 1 {
            magnification = max(fit, minMagnification)
        }

        // contentView.bounds may not reflect the new magnification yet;
        // derive the visible size in document coordinates directly.
        let m = max(magnification, 0.001)
        let margin = EditorCanvasView.contentMargin
        contentView.setBoundsOrigin(NSPoint(
            x: margin + image.width / 2 - (clipSize.width / m) / 2,
            y: margin + image.height / 2 - (clipSize.height / m) / 2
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
