import SwiftUI

/// What should change in the picture, in plain words. Without a key it asks for
/// that first.
struct AskPopover: View {
    @ObservedObject var state: EditorState
    @ObservedObject private var key = AIKey.shared
    let onAsk: (String) -> Void
    @FocusState private var isWriting: Bool

    private var words: String { state.askWords.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if let kept = key.kept, !state.asksForKey { question(kept) } else {
                AIKeyForm { state.asksForKey = false }
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func question(_ kept: AIKey.Kept) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("What should change?", text: $state.askWords, prompt: Text("What should change? For example: \u{201C}Remove the car\u{201D}"), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(3...8)
                .focused($isWriting)
                .onSubmit(send)
                .inkField()
            HStack(spacing: 12) {
                Text("The picture goes to \(kept.service.name). What you covered stays hidden.")
                    .font(.system(size: 12))
                    .foregroundStyle(Design.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Change", action: send)
                    .buttonStyle(.ink)
                    .keyboardShortcut(.defaultAction)
                    .disabled(words.isEmpty)
            }
        }
        .onAppear { isWriting = true }
    }

    private func send() {
        guard !words.isEmpty else { return }
        state.askShown = false
        onAsk(words)
    }
}

/// Takes the person's own key, asks the service if it is good, and keeps it.
struct AIKeyForm: View {
    let onDone: () -> Void
    @State private var typed = ""
    @State private var chosen: PictureAI.Service?
    @State private var problem: String?
    @State private var check: Task<Void, Never>?
    @FocusState private var isTyping: Bool

    private var key: String { AIKey.clean(typed) }
    private var service: PictureAI.Service? { PictureAI.Service(key: key) ?? chosen }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Change pictures with your words").font(.system(size: 13, weight: .semibold))
                Text("Google or OpenAI does it, with a key of your own. You pay them directly, a few cents for each picture.")
                    .font(.system(size: 12))
                    .foregroundStyle(Design.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text("Get a key:").font(.system(size: 12)).foregroundStyle(Design.quiet)
                ForEach(PictureAI.Service.allCases, id: \.self) { service in
                    Button(service.name) { NSWorkspace.shared.open(service.keyPage) }.buttonStyle(.ink(.plain, height: 26))
                }
            }
            SecureField("Your key", text: $typed, prompt: Text("Paste your key here"))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isTyping)
                .onSubmit(use)
                .inkField()
                .onChange(of: typed) { (problem, chosen) = (nil, nil) }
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
            Button(check == nil ? "Use this key" : "Checking\u{2026}", action: use)
                .buttonStyle(.ink)
                .keyboardShortcut(.defaultAction)
                .disabled(key.count < 16 || service == nil || check != nil)
                .frame(maxWidth: .infinity, alignment: .trailing)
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

    private static func words(for error: Error, _ service: PictureAI.Service) -> String {
        switch error as? PictureAI.Problem {
        case .wrongKey: "\(service.name) does not accept this key. Is all of it there?"
        case .offline: "Could not reach \(service.name). Is there internet?"
        case .busy, .slow: "\(service.name) is busy. Please try again in a minute."
        case .other(let words) where !words.isEmpty: "\(service.name) says: \(words.prefix(160))"
        default: error is AIKey.Refusal ? "The keychain of this Mac did not take the key." : "This did not work. Please try again."
        }
    }
}

extension View {
    /// A place to type, in the look of the buttons beside it.
    func inkField() -> some View {
        padding(.horizontal, 11).padding(.vertical, 9)
            .background(RoundedRectangle.item.fill(Design.fill))
            .overlay(RoundedRectangle.item.strokeBorder(Design.line, lineWidth: 1))
    }
}
