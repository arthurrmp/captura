import SwiftUI
import AppKit
import Combine
import Translation
import UniformTypeIdentifiers

// MARK: - Editor state

enum EditorTool: Hashable {
    case select
    case crop
    case annotate(AnnotationTool)
    case erase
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

    var name: LocalizedStringResource {
        switch id {
        case "Twilight": "Twilight"
        case "Sunset": "Sunset"
        case "Ocean": "Ocean"
        case "Forest": "Forest"
        case "Dusk": "Dusk"
        case "Graphite": "Graphite"
        case "Paper": "Paper"
        default: "No background"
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
}

@MainActor
final class EditorState: ObservableObject {
    @Published var tool: EditorTool = .annotate(.arrow)
    /// Somebody chose what to draw with, it is not only the one a window starts with.
    private(set) var isPicked = false
    func pick(_ tool: EditorTool) {
        if tool != .crop { isPicked = true }
        self.tool = tool
    }
    /// A pen was here once, on this Mac.
    @Published var hasPen = UserDefaults.captura.bool(forKey: "hasPen") { didSet { UserDefaults.captura.set(hasPen, forKey: "hasPen") } }
    /// What the pen asks for without touching the glass.
    let penWish = PassthroughSubject<Pen.Wish, Never>()
    /// What two taps on it do, as chosen in the settings of macOS.
    var tapWish = Pen.Wish.eraser
    @Published var color: Color = Color(nsColor: .systemRed)
    /// How covers look: nil is blurred, a color is solid.
    @Published var coverColor: Color?
    /// Nil when nothing is selected.
    @Published var selectionIsCover: Bool?
    /// The dot in the palette is about covers, not about the color of marks.
    var showsCover: Bool { selectionIsCover ?? (tool == .annotate(.blur)) }
    /// How the pointer looks, and whether the dot in the palette is about it.
    @Published var pointer = PointerAnnotation.Shape.arrow
    @Published var showsPointer = false
    /// A spotlight has no color.
    @Published var isColorless = false
    var hasNoColor: Bool { isColorless || tool == .erase }
    @Published var strokeWidth: Double = 3
    @Published var arrowHeadLength: Double = 18
    @Published var background: CaptureBackground = .none
    /// By itself, because its slider sends dozens of values and only the list of
    /// backgrounds shows it.
    let border = Border()
    var backgroundPadding: Double {
        get { border.padding }
        set { border.padding = newValue }
    }

    @MainActor
    final class Border: ObservableObject {
        @Published var padding: Double = 48
    }

    @Published var canUndo = false
    @Published var canRedo = false
    /// A small copy of the picture, for the preview in the list of backgrounds.
    /// Made when somebody opens that list: most people never do.
    var backdropImage: NSImage? {
        get {
            if madeBackdrop == nil { madeBackdrop = makeBackdrop?() }
            return madeBackdrop
        }
        set {
            objectWillChange.send()
            madeBackdrop = newValue
        }
    }
    var makeBackdrop: (() -> NSImage?)?
    private var madeBackdrop: NSImage?
    /// The same picture, only a few pixels large: the glow behind the canvas.
    @Published var glow: NSImage?
    /// Payload of a QR code detected in the capture, if any.
    @Published var qrPayload: String?
    /// True while the capture currently shows a lifted subject (toggle state).
    @Published var isSubjectLifted = false
    /// Something in the picture stands out, so its background can go.
    @Published var canLift = false
    /// Paragraphs pending translation plus the session trigger (Translation
    /// framework sessions live on a SwiftUI task modifier). Results come
    /// back in order via the completion; nil means the framework declined.
    @Published var translationConfig: TranslationSession.Configuration?
    var translationTexts: [String] = []
    var onTranslationResults: ((Result<[String], Error>) -> Void)?

    /// Language pair popover shown before translating; the defaults preselect
    /// its pickers (source nil = auto-detect).
    @Published var translationPickerShown = false
    var translationDefaultSource: Locale.Language?
    var translationDefaultTarget: Locale.Language?

    /// What should change in the picture, and whether somebody is writing it.
    /// The words stay until the change is there.
    @Published var askShown = false
    @Published var askWords = ""
    /// The words that turned out to be for a new picture, not for marks. When they are in
    /// the box again, it says which model it is, and what it costs.
    @Published var pictureWords: String?
    @Published var asksForKey = false
    var onNewKey: () -> Void = {}
    /// The service does not see these.
    var hasMarks = false
    /// A service is working on it.
    @Published var isChanging = false

    private var lastTranslationSource: Locale.Language?
    private var lastTranslationTarget: Locale.Language?

    func requestTranslation(_ texts: [String], source: Locale.Language?, target: Locale.Language?, completion: @escaping (Result<[String], Error>) -> Void) {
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
        /// What somebody may want next, as a button in the message.
        var action: Action?

        struct Action: Equatable {
            let title: String
            let run: @MainActor () -> Void

            init(title: LocalizedStringResource, run: @escaping @MainActor () -> Void) { (self.title, self.run) = (String(localized: title), run) }

            static func == (one: Action, other: Action) -> Bool { one.title == other.title }
        }

        /// In place of an icon: something turns while people wait.
        static let busy = "busy"

        /// How far a message slides in. Only a fade for who wants less motion.
        static func slide(reducesMotion: Bool = Design.reducesMotion) -> CGFloat { reducesMotion ? 0 : -48 }
    }

    private var toastTask: Task<Void, Never>?

    /// `stays` until the next message, for work that can take a while.
    func showToast(icon: String, _ message: LocalizedStringResource, stays: Bool = false, seconds: Double = 2.2, action: Toast.Action? = nil) {
        toastTask?.cancel()
        let message = [message, addition].compactMap { $0.map { String(localized: $0) } }.joined(separator: String(localized: ". ")), seconds = addition == nil ? seconds : max(seconds, 5)
        withAnimation(Design.reducesMotion ? .easeOut(duration: 0.25) : .spring(duration: 0.35)) {
            toast = Toast(icon: icon, message: message, action: action)
        }
        // For VoiceOver: the message is only drawn.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        guard !stays else { return }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            hideToast()
        }
    }

    /// Also said by the next message, which would hide it otherwise.
    var addition: LocalizedStringResource?

    /// Work that goes on: it is there again when another message is over.
    var standing: Toast?

    func hideToast() {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.25)) { toast = standing }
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
    var hideDetails: () -> Void = {}
    var translate: () -> Void = {}
    var ask: () -> Void = {}
    /// What should change, in the words of the person.
    var performAsk: (String) -> Void = { _ in }
    /// Runs the translation with the pair picked in the popover
    /// (source nil = auto-detect).
    var performTranslate: (Locale.Language?, Locale.Language?) -> Void = { _, _ in }
}

// MARK: - Root view

struct EditorRootView: View {
    @ObservedObject var state: EditorState
    let canvasView: EditorCanvasView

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
                        .transition(.offset(y: EditorState.Toast.slide()).combined(with: .opacity))
                }
                Spacer()
            }
            .padding(.top, 8)
        }
        .keyForm(isShown: $state.asksForKey) { state.onNewKey() }
        .tint(Design.ink)
        .frame(minWidth: 640, minHeight: 440) // below this the tools do not fit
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
                state.onTranslationResults?(.success(ordered))
            } catch {
                state.onTranslationResults?(.failure(error))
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

struct ToolPalette: View {
    @ObservedObject var state: EditorState
    /// A video has no background around it.
    var isForVideo = false
    @State private var colorPopoverShown = false
    @State private var backgroundPopoverShown = false

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 2) {
                    ForEach(isForVideo ? AnnotationTool.forVideo : AnnotationTool.allCases) { tool in
                        PaletteButton(
                            icon: tool.icon,
                            label: .plain(tool.displayName),
                            shortcut: tool.shortcutLabel,
                            isSelected: state.tool == .annotate(tool)
                        ) {
                            state.pick(.annotate(tool))
                        }
                    }

                    paletteDivider

                    if state.hasPen {
                        PaletteButton(icon: "eraser", label: "Eraser", shortcut: "E", isSelected: state.tool == .erase) { state.pick(.erase) }
                    }

                    PaletteButton(
                        icon: "crop",
                        label: "Crop",
                        shortcut: "C",
                        isSelected: state.tool == .crop
                    ) {
                        state.pick(.crop)
                    }
                }
                .padding(6)
                .floatingBar()

                // A crop and a spotlight have no color. Its place stays, or the tools would jump.
                if isForVideo, state.tool == .crop || state.hasNoColor { Color.clear.frame(width: 44, height: 44) } else {
                HStack(spacing: 2) {
                    PaletteAccessoryButton(help: state.showsPointer ? "Arrow or hand" : state.showsCover ? "Blur or a solid color" : "Color of arrows and text") {
                        colorPopoverShown.toggle()
                    } label: {
                        if state.showsPointer {
                            PointerIcon(shape: state.pointer).frame(width: 20, height: 20)
                        } else if state.showsCover, state.coverColor == nil {
                            BlurSpot().frame(width: 20, height: 20)
                        } else {
                            Circle()
                                .fill(state.hasNoColor ? .white.opacity(0.3) : state.showsCover ? state.coverColor ?? .black : state.color)
                                .frame(width: 20, height: 20)
                                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                        }
                    }
                    .disabled(state.hasNoColor)
                    .opacity(state.hasNoColor ? 0.5 : 1)
                    .popover(isPresented: $colorPopoverShown, arrowEdge: .top) {
                        if state.showsPointer {
                            PointerPopover(selection: $state.pointer)
                        } else if state.showsCover {
                            CoverSwatchPopover(selection: $state.coverColor, isForVideo: isForVideo)
                        } else {
                            ColorSwatchPopover(selection: $state.color)
                        }
                    }

                    if !isForVideo { PaletteAccessoryButton(help: "Background behind the picture") {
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
                    } }
                }
                .padding(6)
                .floatingBar()
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: state.hasPen)
        .penWishes(state)
    }

    private var paletteDivider: some View {
        Divider()
            .frame(height: 18)
            .padding(.horizontal, 4)
    }
}

// MARK: - Color swatches

/// How the blur looks in the row of colors.
struct BlurSpot: View {
    var body: some View {
        Circle()
            .fill(Design.fillHover)
            .overlay { Image(systemName: AnnotationTool.blur.icon).font(.system(size: 13, weight: .medium)).foregroundStyle(Design.ink) }
            .overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1))
    }
}

/// The pointer as it will be in the picture.
struct PointerIcon: View {
    let shape: PointerAnnotation.Shape

    var body: some View {
        Canvas { context, size in
            let own = PointerShape.of(shape), factor = min(size.width / own.box.width, size.height / own.box.height)
            context.withCGContext { ctx in
                ctx.translateBy(x: size.width / 2 - own.box.midX * factor, y: size.height / 2 - own.box.midY * factor)
                ctx.scaleBy(x: factor, y: factor)
                own.draw(in: ctx)
            }
        }
    }
}

struct PointerPopover: View {
    @Binding var selection: PointerAnnotation.Shape
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 6) {
            ForEach(PointerAnnotation.Shape.allCases, id: \.self) { shape in
                Button {
                    selection = shape
                    dismiss()
                } label: {
                    PointerIcon(shape: shape)
                        .frame(width: 28, height: 28)
                        .frame(width: 48, height: 48)
                        .overlay { if selection == shape { RoundedRectangle.item.strokeBorder(Design.ink, lineWidth: 2) } }
                        .contentShape(.item)
                }
                .buttonStyle(.plain)
                .hint(shape.name)
                .accessibilityLabel(Text(shape.name))
                .accessibilityAddTraits(selection == shape ? .isSelected : [])
            }
        }
        .padding(10)
    }
}

/// Blur first, then the same colors in the same places as for the other
/// tools: a color makes the cover solid.
struct CoverSwatchPopover: View {
    @Binding var selection: Color?
    var isForVideo = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ColorSwatchPopover(
            selection: Binding(get: { selection ?? .black }, set: { selection = $0 }),
            pickBlur: { selection = nil; dismiss() }, isBlur: selection == nil,
            note: isForVideo ? "For a password choose a color. What moves under a blur can be made out." : nil
        )
    }
}

struct ColorSwatchPopover: View {
    @Binding var selection: Color
    /// Only for covers, where the first spot is the blur.
    var pickBlur: (() -> Void)?
    var isBlur = false
    var note: LocalizedStringResource?
    @Environment(\.dismiss) private var dismiss

    static let presets: [Color] = [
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
                if let pickBlur {
                    Button(action: pickBlur) {
                        BlurSpot().frame(width: 24, height: 24).overlay { ring(isBlur) }.contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hint("Blur")
                }
                ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                    Button {
                        selection = color
                        dismiss()
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(Design.ink.opacity(0.22), lineWidth: 1))
                            .overlay { ring(!isBlur && selection.looksLike(color)) }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            ColorPicker("Custom", selection: $selection, supportsOpacity: false)
                .font(.system(size: 12))
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(Design.quiet).fixedSize(horizontal: false, vertical: true).frame(width: 170, alignment: .leading)
            }
        }
        .padding(14)
    }

    /// The blur takes the place of one color, so the rows stay full.
    private var colors: [Color] {
        pickBlur == nil ? Self.presets : Self.presets.filter { $0 != Color(nsColor: .systemIndigo) }
    }

    @ViewBuilder private func ring(_ isOn: Bool) -> some View {
        if isOn { Circle().strokeBorder(Design.ink, lineWidth: 2).padding(-4) }
    }
}

extension Color {
    /// A color that was saved is not the same value as the preset it came from:
    /// the system's red is a little different in light and dark windows.
    func looksLike(_ other: Color) -> Bool {
        zip(AnnotationStore.rgba(NSColor(self)), AnnotationStore.rgba(NSColor(other))).allSatisfy { abs($0 - $1) < 0.06 }
    }
}

// MARK: - Export background

struct BackgroundPopover: View {
    @ObservedObject var state: EditorState
    @ObservedObject private var border: EditorState.Border

    init(state: EditorState) {
        self.state = state
        border = state.border
    }

    private var previewImage: NSImage? {
        guard let base = state.backdropImage else { return nil }
        // Downscale before compositing so slider drags stay fluid.
        let targetWidth: CGFloat = 240
        let ratio = targetWidth / max(base.size.width, 1)
        let small = NSImage(size: NSSize(width: targetWidth, height: base.size.height * ratio))
        small.lockFocus()
        base.draw(in: NSRect(origin: .zero, size: small.size))
        small.unlockFocus()
        return state.background.render(around: small, padding: CGFloat(border.padding) * ratio)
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
                    .hint(preset.name)
                }
            }

            HStack {
                Text("Border")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Slider(value: $border.padding, in: 16...128)
                    .tint(Design.quiet)
                    .background(Capsule().fill(Design.fillHover).frame(height: 4))
                    .disabled(state.background == .none)
                Text("\(Int(border.padding))")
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

struct TranslateLanguagePopover: View {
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
                        Text("Find the language").tag(Locale.Language?.none)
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

/// The one filled button of a toolbar.
struct CopyButton: View {
    let hint: LocalizedStringResource
    /// While another button is the next step.
    var isQuiet = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Copy").fontWeight(.semibold).foregroundStyle(isQuiet ? Design.ink : Design.paper).padding(.horizontal, 6)
        }
        .buttonStyle(.glassProminent)
        .tint(isQuiet ? Color.white.opacity(0.12) : Design.ink)
        .hint(hint, "\u{2318}C")
    }
}

// MARK: - Palette button

private struct PaletteButton: View {
    let icon: String
    let label: LocalizedStringResource
    var shortcut: String?
    var isSelected = false
    var isDisabled = false
    let action: () -> Void

    @State private var isHovered = false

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
        .hint(label, shortcut)
        .accessibilityLabel(label)
    }

    private var selectionIndicator: some View {
        Circle().fill(.white)
    }
}

/// Palette button for the color/background accessories: same hover highlight
/// as the tool buttons, wrapped around an arbitrary label (a swatch, a glyph).
private struct PaletteAccessoryButton<Label: View>: View {
    let help: LocalizedStringResource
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
        .hint(help)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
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

struct ToastView: View {
    let toast: EditorState.Toast

    var body: some View {
        HStack(spacing: 14) {
            Label { Text(toast.message) } icon: {
                if toast.icon == EditorState.Toast.busy { ProgressView().controlSize(.small).environment(\.colorScheme, .dark) } else { Image(systemName: toast.icon) }
            }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
            if let action = toast.action {
                Button(action.title, action: action.run).buttonStyle(.ink(.plain, height: 28)).environment(\.colorScheme, .dark)
            }
        }
        .padding(.leading, 17)
        .padding(.trailing, toast.action == nil ? 17 : 6)
        .frame(height: 40)
        // It often lies half on a white page, which shines through at the rim.
        .background(Capsule().fill(Design.graphite.opacity(0.6)))
        .floatingBar()
    }
}

// MARK: - Canvas host

struct CanvasHost: NSViewRepresentable {
    let canvasView: EditorCanvasView
    /// What the tools at the bottom cover.
    var bars: CGFloat = 72

    func makeNSView(context: Context) -> NSScrollView { Self.scrollView(for: canvasView, bars: bars) }

    static func scrollView(for canvasView: EditorCanvasView, bars: CGFloat) -> NSScrollView {
        let clipView = CenteringClipView()
        clipView.drawsBackground = false

        let scrollView = FittingScrollView()
        scrollView.contentView = clipView
        // CenteringClipView reads safeAreaInsets directly, so we don't want the
        // system to auto-set contentInsets (which it does in screen-space and
        // conflicts with magnification scaling).
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.additionalSafeAreaInsets.bottom = bars
        // They come when there is something to scroll.
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 8.0
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false

        scrollView.documentView = canvasView
        scrollView.over = canvasView.over
        if !canvasView.isOverFilm { scrollView.registerForDraggedTypes([.fileURL, .png, .tiff]) }

        // Re-fit whenever the live framing (background/padding) changes so the
        // padded card stays fully visible.
        canvasView.onFitRequested = { [weak scrollView] in
            scrollView?.fitContent()
        }

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

/// Fits and centers the capture during the FIRST layout pass, before any
/// frame is drawn: no async correction, no visible jump.
final class FittingScrollView: NSScrollView {
    /// The room and the zoom of the last automatic fit.
    private var fitted: (room: Room, zoom: CGFloat)?
    private struct Room: Equatable {
        var size: NSSize, top: CGFloat, bottom: CGFloat
    }
    /// What the toolbar and the tools leave can change after the size.
    private var room: Room { Room(size: contentView.frame.size, top: safeAreaInsets.top, bottom: safeAreaInsets.bottom) }

    override func layout() {
        super.layout()
        // Again when the window changes size, unless the zoom was changed by
        // hand since.
        guard !isByHand, fitted.map({ $0.room != room && abs($0.zoom - magnification) < 0.0001 }) ?? true,
              contentView.frame.width > 1,
              let canvas = documentView as? EditorCanvasView,
              canvas.image.size.width > 0
        else { return }
        fitContent()
    }

    // MARK: - The zoom of a video

    /// Lies on the film, and stays there when the zoom goes closer to that.
    fileprivate(set) var over: FilmOverlay? {
        didSet {
            oldValue?.removeFromSuperview()
            if let over { addSubview(over, positioned: .above, relativeTo: nil) }
        }
    }

    /// Where all of the film is. In the hand it goes along with the canvas.
    private func placeOver(_ film: NSRect? = nil) {
        guard let over, let canvas = documentView as? EditorCanvasView else { return }
        over.frame = bounds
        let margin = EditorCanvasView.contentMargin
        if let film { over.film = film } else if isByHand { over.film = over.convert(canvas.previewFitRect.offsetBy(dx: margin, dy: margin), from: canvas) }
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if isByHand { placeOver() }
    }

    /// Covers what the zoom pushes out of the frame.
    private var curtain: Curtain?
    /// Somebody moved closer to the film by hand. The view stays there until it
    /// is played.
    private(set) var isByHand = false

    /// The zoom of the video lets go of the view: it is in the hand now.
    func takeInHand() {
        guard let canvas = documentView as? EditorCanvasView, canvas.isOverFilm else { return }
        isByHand = true
        (contentView as? CenteringClipView)?.isFree = false
        curtain?.isHidden = true
    }

    override func mouseDown(with event: NSEvent) {
        if let canvas = documentView as? EditorCanvasView {
            canvas.commitTextEditing()
            canvas.deselectAll()
            canvas.needsDisplay = true
        }
        super.mouseDown(with: event)
    }

    override func magnify(with event: NSEvent) {
        // The hand beside the pen.
        if (documentView as? EditorCanvasView)?.isHeldByPen(at: event.timestamp) == true { return }
        takeInHand()
        super.magnify(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        takeInHand()
        super.smartMagnify(with: event)
    }

    /// `close` of the canvas, in the same place and size as the whole film.
    func goClose() {
        guard let canvas = documentView as? EditorCanvasView, canvas.isOverFilm, !isByHand, let fit = fit() else { return }
        let part = canvas.close, target = canvas.previewFitRect, margin = EditorCanvasView.contentMargin, isWhole = part == ZoomCamera.whole
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        (contentView as? CenteringClipView)?.isFree = !isWhole
        let left = margin + target.minX - fit.origin.x, below = margin + target.minY - fit.origin.y
        magnification = fit.zoom / part.width
        contentView.setBoundsOrigin(NSPoint(
            x: margin + target.minX + part.minX * target.width - left * part.width,
            y: margin + target.minY + (1 - part.maxY) * target.height - below * part.width
        ))
        fitted = (room, magnification)
        let film = NSRect(x: left * fit.zoom, y: below * fit.zoom, width: target.width * fit.zoom, height: target.height * fit.zoom)
        placeOver(film)
        if curtain == nil, !isWhole {
            let new = Curtain(frame: bounds)
            addSubview(new, positioned: .above, relativeTo: contentView)
            curtain = new
        }
        curtain?.isHidden = isWhole
        curtain?.frame = bounds
        if !isWhole { curtain?.open(film) }
    }

    /// From the toolbar down to the film, as it fits.
    var filmTop: CGFloat? {
        guard let canvas = documentView as? EditorCanvasView, let fit = fit() else { return nil }
        return bounds.height - safeAreaInsets.top - (EditorCanvasView.contentMargin + canvas.previewFitRect.maxY - fit.origin.y) * fit.zoom
    }

    /// Four plain sides around the film, in the color behind it.
    private final class Curtain: NSView {
        private let sides = (0..<4).map { _ in CALayer() }
        private var hole = NSRect.zero

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for side in sides {
                side.backgroundColor = NSColor(Design.graphite).cgColor
                layer?.addSublayer(side)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// Beside the film there is nothing to draw on.
        override func hitTest(_ point: NSPoint) -> NSView? { isHidden || hole.contains(convert(point, from: superview)) ? nil : self }
        override func mouseDown(with event: NSEvent) { (superview as? FittingScrollView)?.mouseDown(with: event) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

        /// `hole` counts from the lower left.
        func open(_ hole: NSRect) {
            let all = bounds
            self.hole = hole
            sides[0].frame = NSRect(x: 0, y: 0, width: all.width, height: max(0, hole.minY))
            sides[1].frame = NSRect(x: 0, y: hole.maxY, width: all.width, height: max(0, all.height - hole.maxY))
            // A little over the other two: between two pixels the film would shine
            // through.
            sides[2].frame = NSRect(x: 0, y: hole.minY - 2, width: max(0, hole.minX), height: hole.height + 4)
            sides[3].frame = NSRect(x: hole.maxX, y: hole.minY - 2, width: max(0, all.width - hole.maxX), height: hole.height + 4)
        }
    }

    // MARK: - Scrolling

    /// Whether there is more to see, sideways and up or down.
    var canScroll: (x: Bool, y: Bool) {
        guard let clip = contentView as? CenteringClipView, let ranges = clip.ranges(for: clip.bounds.size) else { return (false, false) }
        return (ranges.x.lowerBound < ranges.x.upperBound, ranges.y.lowerBound < ranges.y.upperBound)
    }

    /// A picture that fits does not even give way a little.
    override func scrollWheel(with event: NSEvent) {
        // The zoom of the video says where the view is.
        if (contentView as? CenteringClipView)?.isFree == true { return }
        let can = canScroll
        horizontalScrollElasticity = can.x ? .automatic : .none
        verticalScrollElasticity = can.y ? .automatic : .none
        hasHorizontalScroller = can.x
        hasVerticalScroller = can.y
        guard can.x || can.y else { return }
        super.scrollWheel(with: event)
    }

    // MARK: - A picture that is dropped

    private var held: NSImage?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        held = EditorWindowController.picture(on: sender.draggingPasteboard)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let held, let canvas = documentView as? EditorCanvasView else { return [] }
        canvas.landing = (held.size, canvas.side(at: canvas.convert(sender.draggingLocation, from: nil)))
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        held = nil
        (documentView as? EditorCanvasView)?.landing = nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { draggingExited(sender) }
        guard let held, let canvas = documentView as? EditorCanvasView, let side = canvas.landing?.side,
              let editor = window?.windowController as? EditorWindowController else { return false }
        editor.join(held, at: side)
        return true
    }

    /// Zooms and centers so the capture (plus any live background padding) fits
    /// the viewport. Called on first layout and whenever the framing changes.
    func fitContent() {
        guard let fit = fit() else { return }
        isByHand = false
        (contentView as? CenteringClipView)?.isFree = false
        magnification = fit.zoom
        fitted = (room, magnification)
        contentView.setBoundsOrigin(fit.origin)
        reflectScrolledClipView(contentView)
        goClose()
    }

    /// The zoom and the start of the visible part that show all of it.
    private func fit() -> (zoom: CGFloat, origin: NSPoint)? {
        guard contentView.frame.width > 1,
              let canvas = documentView as? EditorCanvasView,
              canvas.image.size.width > 0
        else { return nil }

        let clipSize = contentView.frame.size
        let target = canvas.previewFitRect
        guard target.width > 0, target.height > 0 else { return nil }

        // Between the toolbar and the tools, never under them.
        let safe = safeAreaInsets
        let viewportPad = 2 * ScrollRange.air
        let fit = min(
            (clipSize.width - viewportPad) / target.width,
            (clipSize.height - safe.top - safe.bottom - viewportPad) / target.height
        )
        // Never enlarge past 100%; only shrink to fit.
        let zoom = max(min(fit, 1), minMagnification)

        // contentView.bounds may not reflect the new magnification yet;
        // derive the visible size in document coordinates directly.
        let m = max(zoom, 0.001)
        let margin = EditorCanvasView.contentMargin
        return (zoom, NSPoint(
            x: margin + target.midX - (clipSize.width / m) / 2,
            y: margin + target.midY - ((clipSize.height + (canvas.isFlipped ? safe.top - safe.bottom : safe.bottom - safe.top)) / m) / 2
        ))
    }
}

/// Where the picture can be scrolled to. The canvas is larger than the picture,
/// for marks that hang over its edge, so its own size says nothing: a picture
/// that fits between the toolbar and the tools stays in the middle, and a larger
/// one stops when its edge is in sight.
enum ScrollRange {
    /// Air around the picture, as `fitContent` leaves it.
    static let air: CGFloat = 20

    /// The first and the last start of the visible part. `picture` is in the
    /// middle; `content` also has the marks. All along one axis.
    static func starts(picture: ClosedRange<CGFloat>, content: ClosedRange<CGFloat>, visible: CGFloat, air: CGFloat) -> ClosedRange<CGFloat> {
        let middle = (picture.lowerBound + picture.upperBound - visible) / 2
        let first = min(middle, content.lowerBound - air), last = max(middle, content.upperBound + air - visible)
        // Rounding is not a reason to move.
        return last - first < 1 ? middle...middle : first...last
    }
}

private final class CenteringClipView: NSClipView {
    /// The zoom of a video decides where it is, also between two pixels.
    var isFree = false

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        if isFree { return proposedBounds }
        guard let ranges = ranges(for: proposedBounds.size) else { return super.constrainBoundsRect(proposedBounds) }
        var rect = proposedBounds
        rect.origin.x = min(max(rect.minX, ranges.x.lowerBound), ranges.x.upperBound)
        rect.origin.y = min(max(rect.minY, ranges.y.lowerBound), ranges.y.upperBound)
        return backingAlignedRect(rect, options: .alignAllEdgesNearest)
    }

    /// macOS takes the far end and the scroll bars from this: all that can be
    /// reached, and not the whole canvas.
    override var documentRect: NSRect {
        guard let ranges = ranges(for: bounds.size) else { return super.documentRect }
        return NSRect(
            x: ranges.x.lowerBound, y: ranges.y.lowerBound,
            width: ranges.x.upperBound - ranges.x.lowerBound + bounds.width, height: ranges.y.upperBound - ranges.y.lowerBound + bounds.height
        )
    }

    /// Where the bounds may start, in the canvas, for this size of them.
    func ranges(for size: NSSize) -> (x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>)? {
        guard let canvas = documentView as? EditorCanvasView, let scrollView = enclosingScrollView, frame.width > 0 else { return nil }
        // What the toolbar and the tools cover, in the size of the canvas.
        let scale = size.width / frame.width, safe = scrollView.safeAreaInsets, margin = EditorCanvasView.contentMargin
        let below = (isFlipped ? safe.top : safe.bottom) * scale, above = (isFlipped ? safe.bottom : safe.top) * scale
        let left = safe.left * scale, right = safe.right * scale
        let picture = canvas.previewFitRect.offsetBy(dx: margin, dy: margin)
        let content = canvas.expandedContentRect().offsetBy(dx: margin, dy: margin).union(picture)
        let x = ScrollRange.starts(
            picture: picture.minX...picture.maxX, content: content.minX...content.maxX, visible: size.width - left - right, air: ScrollRange.air * scale
        )
        let y = ScrollRange.starts(
            picture: picture.minY...picture.maxY, content: content.minY...content.maxY, visible: size.height - below - above, air: ScrollRange.air * scale
        )
        return ((x.lowerBound - left)...(x.upperBound - left), (y.lowerBound - below)...(y.upperBound - below))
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
        case .pen: return "P"
        case .text: return "T"
        case .blur: return "B"
        case .highlight: return "H"
        case .spotlight: return "S"
        case .magnifier: return "M"
        case .number: return "N"
        case .pointer: return "K"
        }
    }

    static func tool(forKey key: String) -> AnnotationTool? {
        switch key {
        case "a": return .arrow
        case "l": return .line
        case "r": return .rectangle
        case "o": return .ellipse
        case "p": return .pen
        case "t": return .text
        case "b": return .blur
        case "h": return .highlight
        case "s": return .spotlight
        case "m": return .magnifier
        case "n": return .number
        case "k": return .pointer
        default: return nil
        }
    }
}
