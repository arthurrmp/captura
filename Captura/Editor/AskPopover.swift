import SwiftUI

/// What should change in the picture, in plain words.
struct AskPopover: View {
    @ObservedObject var state: EditorState
    @ObservedObject private var key = AIKey.shared
    @ObservedObject private var prices = AIPrices.shared
    let onAsk: (String) -> Void
    @FocusState private var isWriting: Bool
    @AppStorage("knowsAsking", store: .captura) private var knowsAsking = false

    private var words: String { state.askWords.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Nobody knows it before somebody has looked at the picture.
    private var isForPicture: Bool { !words.isEmpty && state.pictureWords == words }

    var body: some View {
        question(key.kept)
            .padding(16)
            .frame(width: 340)
            .onExitCommand { state.askShown = false }
    }

    private func question(_ kept: AIKey.Kept?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("What should change?", text: $state.askWords, prompt: Text("What should change?"), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(3...8)
                .focused($isWriting)
                .onSubmit(send)
                .inkField()
            if !knowsAsking, state.askWords.isEmpty, let kept { tip(kept.model.shortTitle) }
            if isForPicture, state.hasMarks, let kept {
                Text("\(kept.service.name) does not see your arrows and text.").font(.system(size: 12)).foregroundStyle(Design.quiet)
            }
            HStack(spacing: 8) {
                if isForPicture, let kept {
                    InkMenu(label: "AI model", options: key.options, selection: $key.choice, shown: AIKey.named(kept.model.shortTitle, prices.price(of: kept.model, kept.service)))
                }
                Spacer(minLength: 0)
                Button("Change", action: send)
                    .buttonStyle(.ink)
                    .keyboardShortcut(.defaultAction)
                    .disabled(words.isEmpty)
            }
        }
        .onAppear { isWriting = true }
    }

    /// Until somebody closes it, and then never again.
    private func tip(_ model: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("You can use tools or edit the picture with \(model). For example:")
                    .font(.system(size: 12)).foregroundStyle(Design.quietOnGlass).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { withAnimation(.easeOut(duration: 0.15)) { knowsAsking = true } } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Design.quietOnGlass).frame(width: 24, height: 24).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .padding(-6)
            }
            .padding(.bottom, 2)
            ForEach([("arrow.up.right", "Add an arrow to every price over 1,000"), ("photo", "Remove the car in the background")] as [(String, LocalizedStringResource)], id: \.0) { icon, words in
                Example(icon: icon, words: words) {
                    state.askWords = String(localized: words)
                    isWriting = true
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle.item.strokeBorder(Design.line, lineWidth: 1))
    }

    private func send() {
        guard !words.isEmpty else { return }
        state.askShown = false
        onAsk(words)
    }
}

/// Something to ask for. A click writes it in the field.
private struct Example: View {
    let icon: String
    let words: LocalizedStringResource
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(Design.quietOnGlass).frame(width: 16)
                Text(words).font(.system(size: 12)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle.small.fill(isHovered ? Design.fillHover : Design.fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

extension View {
    /// Asks for the person's own key. A sheet: people get the key in their
    /// browser, and it has to be there when they come back. `onNew` comes when
    /// it is gone again.
    func keyForm(isShown: Binding<Bool>, onNew: @escaping () -> Void = {}) -> some View { modifier(KeyForm(isShown: isShown, onNew: onNew)) }
}

private struct KeyForm: ViewModifier {
    @Binding var isShown: Bool
    let onNew: () -> Void
    @State private var isNew = false

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isShown) {
            guard isNew else { return }
            isNew = false
            onNew()
        } content: {
            AIKeyForm(onCancel: { isShown = false }, onDone: { (isNew, isShown) = (true, false) }).padding(20).frame(width: 360)
        }
    }
}

/// Takes the person's own key, asks the service if it is good, and keeps it.
private struct AIKeyForm: View {
    let onCancel: () -> Void
    let onDone: () -> Void
    @State private var typed = ""
    @State private var chosen: PictureAI.Service?
    @State private var problem: LocalizedStringResource?
    @State private var check: Task<Void, Never>?
    @FocusState private var isTyping: Bool

    private var key: String { AIKey.clean(typed) }
    private var service: PictureAI.Service? { PictureAI.Service(key: key) ?? chosen }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Edit with AI").font(.system(size: 13, weight: .semibold))
                Text("Your picture goes to Google or OpenAI. You pay them for each change.")
                    .font(.system(size: 12)).foregroundStyle(Design.quiet).fixedSize(horizontal: false, vertical: true)
            }
            SecureField("API key", text: $typed, prompt: Text("Paste your API key"))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isTyping)
                .onSubmit(use)
                .inkField()
                .onChange(of: typed) { (problem, chosen) = (nil, nil) }
            HStack(spacing: 8) {
                Text("Get one from").font(.system(size: 12)).foregroundStyle(Design.quiet)
                ForEach(PictureAI.Service.allCases, id: \.self) { service in
                    Button { NSWorkspace.shared.open(service.keyPage) } label: {
                        HStack(spacing: 5) {
                            Text(service.name)
                            Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(.ink(.plain, height: 28))
                    .accessibilityLabel("Get a key from \(service.name)")
                }
            }
            // Its first letters usually say it.
            if key.count >= 16, PictureAI.Service(key: key) == nil {
                HStack(spacing: 8) {
                    Text("Where is it from?").font(.system(size: 12)).foregroundStyle(Design.quiet)
                    Choice(label: "Where is it from?", options: PictureAI.Service.allCases.map { (Optional($0), $0.name) }, selection: $chosen)
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel).buttonStyle(.quiet).keyboardShortcut(.cancelAction)
                Button(check == nil ? "Use this key" : "Checking\u{2026}", action: use)
                    .buttonStyle(.ink)
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.count < 16 || service == nil || check != nil)
            }
        }
        .onAppear { isTyping = true }
        .onDisappear { check?.cancel() }
    }

    private func use() {
        guard check == nil, key.count >= 16, let service else { return }
        problem = nil
        check = Task {
            defer { check = nil }
            do {
                try await AIKey.shared.use(key, of: service)
                typed = ""
                onDone()
            } catch is CancellationError {
            } catch {
                problem = Self.words(for: error, service)
            }
        }
    }

    private static func words(for error: Error, _ service: PictureAI.Service) -> LocalizedStringResource {
        switch error as? PictureAI.Problem {
        case .wrongKey: "\(service.name) does not accept this key."
        case .offline: "Could not reach \(service.name)."
        case .busy, .slow: "\(service.name) is busy. Please try again."
        case .noList: "This key may not see which models there are. Please allow \u{201C}Models\u{201D} for it at \(service.name)."
        case .noModel: "This key has no model that can change pictures."
        case .other(let words) where !words.isEmpty, .unfit(let words) where !words.isEmpty: "\(service.name) says: \(String(words.prefix(160)))"
        default: error is AIKey.Refusal ? "The keychain of this Mac did not take the key." : "This did not work. Please try again."
        }
    }
}

extension AIKey {
    /// For a menu. The newest is always the first.
    var options: [(value: String?, title: String)] {
        guard let kept else { return [] }
        let typed = kept.isTyped ? kept.choice.map { [$0] } ?? [] : []
        return [(nil, PictureAI.newest(kept.models).map { String(localized: "Automatic (\($0.title))") } ?? String(localized: "Automatic"))]
            + (kept.models + typed).map { ($0.id, Self.named($0.title, AIPrices.shared.price(of: $0, kept.service))) }
    }

    static func named(_ title: String, _ price: String?) -> String { price.map { "\(title), \($0)" } ?? title }
}

extension View {
    /// A place to type, in the look of the buttons beside it.
    func inkField() -> some View {
        padding(.horizontal, 11).padding(.vertical, 9)
            .background(RoundedRectangle.item.fill(Design.fill))
            .overlay(RoundedRectangle.item.strokeBorder(Design.line, lineWidth: 1))
    }
}
