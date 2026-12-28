import Carbon
import SwiftUI

/// What somebody looks for in Recents.
@MainActor
final class RecentSearch: ObservableObject {
    @Published private(set) var isOpen = false
    @Published var words = ""
    /// Nil until there are words.
    @Published fileprivate(set) var found: [FoundPicture]?
    @Published fileprivate(set) var chosen: String?
    /// Chosen with the arrows, and not because it is the first.
    fileprivate var hasMoved = false

    func start(with text: String = "") {
        words = text
        isOpen = true
    }

    func stop() {
        guard isOpen else { return }
        (isOpen, words, found, chosen) = (false, "", nil, nil)
    }
}

/// Everything in Recents, and finding one again by the words in it. It takes the
/// place of the menu.
struct RecentsSearch: View {
    @ObservedObject var search: RecentSearch
    @ObservedObject var history: HistoryService
    @ObservedObject var words: RecentWords
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isTyping: Bool
    @State private var place: TextSelection?

    private static let columns = 3, gap: CGFloat = 8
    private static let tile: CGSize = {
        let width = (MenuBarView.width - 2 * MenuBarView.margin - CGFloat(columns - 1) * gap) / CGFloat(columns)
        return CGSize(width: width, height: (width * SmallPicture.size.height / SmallPicture.size.width).rounded())
    }()

    var body: some View {
        VStack(spacing: 0) {
            field.padding([.horizontal, .top], MenuBarView.margin)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let found = search.found { list(found) } else { all }
                    }
                    .padding(MenuBarView.margin)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                // Below there is nothing that would make it soft.
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: MenuBarView.margin)
                    }
                }
                .onChange(of: search.chosen) { _, chosen in if let chosen { scroll.scrollTo(chosen) } }
                .onChange(of: search.words) { if let first = search.found?.first { scroll.scrollTo(first.id, anchor: .bottom) } }
            }
        }
        .overlay(alignment: .bottom) { if search.found != nil, words.left > 0 { stillReading } }
        .overlay { if search.found?.isEmpty == true, words.left == 0 { nothing } }
        .task { await words.begin() }
        .onDisappear { words.end() }
        .task(id: Question(words: search.words, version: words.version, count: history.items.count)) { await look() }
        .onAppear { isTyping = true }
        // A field that gets the keyboard selects what is in it: the next letter
        // would take the place of the first.
        .onChange(of: isTyping) { if isTyping { place = TextSelection(insertionPoint: search.words.endIndex) } }
    }

    // MARK: - Asking

    private struct Question: Equatable { let words: String, version: Int, count: Int }

    private func look() async {
        guard search.words.contains(where: { !$0.isWhitespace }) else {
            if search.found != nil { (search.found, search.chosen) = (nil, nil) }
            return
        }
        let found = await words.find(search.words)
        guard !Task.isCancelled else { return }
        // More came in: what somebody chose stays chosen.
        let isSame = search.found?.contains { $0.id == search.chosen } == true && found.contains { $0.id == search.chosen } && search.hasMoved
        search.found = found
        if !isSame { search.choose(found.first?.id) }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(Design.quietOnGlass)
            TextField(text: $search.words, selection: $place, prompt: Text("A word, an app or a day").foregroundStyle(Design.quietOnGlass)) { EmptyView() }
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($isTyping)
                .accessibilityLabel("Search in Recents")
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], action: move)
                .onSubmit { if let item = history.items.first(where: { $0.id == search.chosen }) { RecentMenu.open(item, appState, dismiss) } }
                .onExitCommand(perform: back)
            Button(action: back) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(Design.quietOnGlass).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .hint(search.words.isEmpty ? "Back" : "Clear", "esc")
            .accessibilityLabel(search.words.isEmpty ? "Back" : "Clear")
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Capsule().fill(Design.fill))
    }

    private func back() {
        // A place in the old words is no place in the new ones.
        if search.words.isEmpty { search.stop() } else { (place, search.words) = (nil, "") }
    }

    // MARK: - The keyboard

    /// What is on the screen, row by row.
    private var rows: [[String]] {
        if let found = search.found { return found.map { [$0.id] } }
        return days.flatMap { Self.rows(of: $0.items).map { $0.map(\.id) } }
    }

    private static func rows(of items: [HistoryItem]) -> [[HistoryItem]] {
        stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
    }

    private func move(_ press: KeyPress) -> KeyPress.Result {
        // In Japanese and Chinese they go through what the letters can mean.
        if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return .ignored }
        let isSideways = press.key == .leftArrow || press.key == .rightArrow
        // In the words, the arrows move between the letters.
        if isSideways, search.found != nil || search.chosen == nil { return .ignored }
        let rows = rows, step = press.key == .upArrow || press.key == .leftArrow ? -1 : 1
        guard let row = rows.firstIndex(where: { $0.contains(search.chosen ?? "") }), let column = rows[row].firstIndex(of: search.chosen ?? "") else {
            search.choose(rows.first?.first, byHand: true)
            return .handled
        }
        if isSideways {
            let all = rows.flatMap(\.self), place = rows[..<row].map(\.count).reduce(0, +) + column + step
            if all.indices.contains(place) { search.choose(all[place], byHand: true) }
        } else if rows.indices.contains(row + step) {
            search.choose(rows[row + step][min(column, rows[row + step].count - 1)], byHand: true)
        }
        return .handled
    }

    // MARK: - Without words: everything, by day

    private var days: [(name: String, items: [HistoryItem])] {
        var days: [(name: String, items: [HistoryItem])] = []
        let now = Date()
        for item in history.items {
            let day = item.day(now: now)
            if days.last?.name == day { days[days.count - 1].items.append(item) } else { days.append((day, [item])) }
        }
        return days
    }

    private var all: some View {
        ForEach(Array(days.enumerated()), id: \.element.name) { index, day in
            Text(day.name.prefix(1).uppercased() + day.name.dropFirst())
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Design.quietOnGlass)
                .padding(.top, index == 0 ? 0 : 18)
                .padding(.bottom, 7)
            // Known by its first picture: every day has a row 0.
            ForEach(Self.rows(of: day.items), id: \.first?.id) { row in
                HStack(spacing: Self.gap) {
                    ForEach(row) { RecentTile(item: $0, history: history, size: Self.tile, isChosen: $0.id == search.chosen).id($0.id) }
                }
                .padding(.bottom, row.last?.id == day.items.last?.id ? 0 : Self.gap)
            }
        }
    }

    // MARK: - With words

    private func list(_ found: [FoundPicture]) -> some View {
        ForEach(found) { picture in
            FoundRow(picture: picture, history: history, isChosen: picture.id == search.chosen).id(picture.id)
        }
    }

    private var nothing: some View {
        VStack(spacing: 4) {
            Text("Nothing found").font(.system(size: 13))
            if words.missing > 0 {
                Text(words.missing == 1 ? "One screenshot could not be read" : "\(words.missing) screenshots could not be read").font(.system(size: 11)).monospacedDigit()
            }
        }
        .foregroundStyle(Design.quietOnGlass)
    }

    private var stillReading: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(words.left == 1 ? "Still reading one screenshot" : "Still reading \(words.left) screenshots").monospacedDigit()
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .frame(height: 32)
        .floatingBar()
        .padding(.bottom, MenuBarView.margin)
    }
}

extension RecentSearch {
    fileprivate func choose(_ id: String?, byHand: Bool = false) {
        hasMoved = byHand
        if chosen != id { chosen = id }
    }
}

/// One that was found: where it says that, and where it is from.
private struct FoundRow: View {
    let picture: FoundPicture
    let history: HistoryService
    let isChosen: Bool
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let item = picture.item, time = item.when()
        Hover { hovered in
            Button { RecentMenu.open(item, appState, dismiss) } label: {
                HStack(spacing: 11) {
                    RecentTile(item: item, history: history, size: CGSize(width: 85, height: 54), isPart: true)
                    VStack(alignment: .leading, spacing: 3) {
                        if let line = picture.line {
                            line.reduce(Text(verbatim: "")) { text, part in
                                Text("\(text)\(Text(part.text).font(.system(size: 13, weight: part.isFound ? .semibold : .regular)).foregroundStyle(part.isFound ? Design.ink : Design.quietOnGlass))")
                            }
                            .lineLimit(2)
                            Text("\(item.source), \(time)").font(.system(size: 11)).foregroundStyle(Design.quietOnGlass).lineLimit(1)
                        } else {
                            Text(item.source).font(.system(size: 13, weight: .medium)).lineLimit(2)
                            Text(time.prefix(1).uppercased() + time.dropFirst()).font(.system(size: 11)).foregroundStyle(Design.quietOnGlass).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: Design.Radius.item + 7, style: .continuous).fill(isChosen || hovered ? Design.fillHover : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .recentActions(item, history)
        .accessibilityLabel("\(item.spokenName()). \(picture.line?.map(\.text).joined() ?? item.source)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        // The pictures line up with everything else; only the fill reaches out.
        .padding(.horizontal, -7)
    }
}

/// The panel stays in memory between two looks, so nothing in it notices that
/// it closed. And somebody who types while it is open is looking for something.
struct PanelWatch: NSViewRepresentable {
    let isSearching: Bool
    let onClose: () -> Void
    /// Letters, or nothing for ⌘F. True when they were taken.
    let onType: (String) -> Bool

    func makeNSView(context: Context) -> Watch { Watch() }
    func updateNSView(_ view: Watch, context: Context) { (view.onClose, view.onType, view.isSearching) = (onClose, onType, isSearching) }

    final class Watch: NSView {
        var onClose: () -> Void = {}
        var onType: (String) -> Bool = { _ in false }
        var isSearching = false {
            didSet { if isSearching, !oldValue { Task { await takeKeyboard() } } }
        }
        private var visible: NSKeyValueObservation?
        private var keys: Any?
        /// Typed before the field was there.
        private var early: [NSEvent]?
        /// Japanese, Chinese and others make words out of the letters.
        var makesWords: () -> Bool = {
            guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), let kind = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
            return Unmanaged<CFString>.fromOpaque(kind).takeUnretainedValue() != kTISTypeKeyboardLayout
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visible = window?.observe(\.isVisible, options: [.initial, .new]) { [weak self] window, _ in
                MainActor.assumeIsolated { self?.changed(window.isVisible) }
            }
            if window == nil { changed(false) }
        }

        private func changed(_ isVisible: Bool) {
            guard isVisible != (keys != nil) else { return }
            guard isVisible else {
                keys.map(NSEvent.removeMonitor)
                (keys, early) = (nil, nil)
                return onClose()
            }
            keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === window else { return event }
                return MainActor.assumeIsolated { self.take(event) } ? nil : event
            }
        }

        private func take(_ event: NSEvent) -> Bool {
            if early != nil {
                early?.append(event)
                return true
            }
            let held = event.modifierFlags.intersection([.command, .control, .option])
            if held == .command { return event.charactersIgnoringModifiers?.lowercased() == "f" && open("", []) }
            guard held.isEmpty, let text = event.characters, let first = text.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
            return makesWords() ? open("", [event]) : open(text, [])
        }

        private func open(_ text: String, _ events: [NSEvent]) -> Bool {
            guard onType(text) else { return false }
            early = events
            Task { await hand() }
            return true
        }

        /// The menu can be open while another window has the keyboard, and the
        /// field does not get it then by itself.
        private func takeKeyboard() async {
            func field(in view: NSView?) -> NSTextField? { view as? NSTextField ?? view?.subviews.lazy.compactMap(field).first }
            for _ in 0..<40 {
                guard isSearching, let window, window.isVisible else { return }
                if !window.isKeyWindow { window.makeKey() }
                if !(window.firstResponder is NSTextView), let field = field(in: window.contentView) { window.makeFirstResponder(field) }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }

        /// The field gets them as if they were typed in it.
        private func hand() async {
            for _ in 0..<60 where !(window?.firstResponder is NSTextView) { try? await Task.sleep(for: .milliseconds(8)) }
            // It selects what is in it, and then lets go of that.
            try? await Task.sleep(for: .milliseconds(20))
            let events = early ?? []
            early = nil
            for event in events { window?.sendEvent(event) }
        }
    }
}
