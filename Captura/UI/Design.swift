import AppKit
import SwiftUI

/// Captura's look, in one place. See DESIGN.md for the why.
///
/// The app has no color of its own: ink on graphite (or on white in light
/// mode), so the only color on screen is the picture. Red means one thing,
/// recording. Everything that frames a picture uses the viewfinder corners.
enum Design {
    /// Text, icons and the filled state of controls.
    static let ink = dynamic(0x17181B, 0xF3F4F6)
    /// Whatever sits on top of an ink fill.
    static let paper = dynamic(0xFFFFFF, 0x17181B)
    static let ground = dynamic(0xFFFFFF, 0x1C1D21)
    static let sidebar = dynamic(0xF1F2F4, 0x141518)
    static let quiet = dynamic(0x5D6169, 0xA3A7AF)
    /// The same on glass, where nobody knows what is behind it.
    static let quietOnGlass = ink.opacity(0.75)
    static let line = ink.opacity(0.1)
    static let fill = ink.opacity(0.07)
    static let fillHover = ink.opacity(0.13)
    /// Behind the white knob of a switch.
    static let switchOn = dynamic(0x3A3C42, 0x9A9EA7)
    /// Recording, and nothing else.
    static let live = Color(nsColor: hex(0xF03E2F))

    /// Dark in both modes: it floats over other apps, or around a picture.
    static let graphite = Color(nsColor: hex(0x17181B))

    /// The edge of the white handles on a picture.
    static let handle = CGColor(srgbRed: 0x17 / 255, green: 0x18 / 255, blue: 0x1B / 255, alpha: 1)

    /// The person asked their Mac for less motion: no flashes, springs or
    /// slides, only short fades.
    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func hex(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: alpha
        )
    }

    private static func dynamic(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            hex(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }

    /// Corners, the way macOS does them: one row of controls is a capsule, and
    /// so is every button. Only taller things have a corner size.
    enum Radius {
        /// Panels taller than one row.
        static let panel: CGFloat = 20
        /// Tiles, list rows and pictures inside a panel or window.
        static let item: CGFloat = 12
        /// Keys and other small marks.
        static let small: CGFloat = 5
    }
}

extension Shape where Self == RoundedRectangle {
    static var panel: RoundedRectangle { .init(cornerRadius: Design.Radius.panel, style: .continuous) }
    static var item: RoundedRectangle { .init(cornerRadius: Design.Radius.item, style: .continuous) }
    static var small: RoundedRectangle { .init(cornerRadius: Design.Radius.small, style: .continuous) }
}

extension NSBezierPath {
    /// The same smooth corners as the SwiftUI shapes.
    convenience init(smooth rect: NSRect, radius: CGFloat) {
        self.init(cgPath: Path(roundedRect: rect, cornerRadius: radius, style: .continuous).cgPath)
    }
}

// MARK: - Buttons

struct InkButtonStyle: ButtonStyle {
    enum Kind { case filled, plain, live }
    var kind = Kind.plain
    var height: CGFloat = 30
    /// Always light on dark, for bars that stay graphite in light mode.
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Hover { hovered in
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(isOff ? Design.quiet : kind == .filled ? Design.paper : kind == .live ? .white : Design.ink)
                .padding(.horizontal, height * 0.48)
                .frame(minWidth: height, minHeight: height)
                .background(Capsule().fill(
                    isOff ? Design.fill : kind == .filled ? Design.ink : kind == .live ? Design.live : hovered ? Design.fillHover : Design.fill
                ))
                .opacity(configuration.isPressed ? 0.7 : hovered && kind != .plain ? 0.88 : 1)
                .opacity(isEnabled || isOff ? 1 : 0.4)
                .contentShape(.capsule)
        }
    }

    /// Paler ink on paler ink cannot be read.
    private var isOff: Bool { !isEnabled && kind == .filled }
}

extension ButtonStyle where Self == InkButtonStyle {
    static var ink: InkButtonStyle { .init(kind: .filled) }
    static var quiet: InkButtonStyle { .init() }
    static func ink(_ kind: InkButtonStyle.Kind, height: CGFloat) -> InkButtonStyle { .init(kind: kind, height: height) }
}

/// Button styles cannot hold hover state themselves.
struct Hover<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false

    var body: some View {
        content(hovered)
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

// MARK: - Switch

/// The shape of the Mac's switch, but gray, and it stays clear when the window
/// is in the background. The words are as clickable as the switch.
struct InkSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 16) {
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                Capsule()
                    .fill(configuration.isOn ? Design.switchOn : Design.ink.opacity(0.14))
                    .frame(width: 44, height: 22)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Capsule()
                            .fill(.white)
                            .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                            .frame(width: 26)
                            .padding(2)
                    }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
            .animation(.snappy(duration: 0.2), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

// MARK: - Choice

/// A few options side by side; the chosen one is filled, and the fill slides.
struct Choice<Value: Hashable>: View {
    let label: LocalizedStringResource
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var height: CGFloat = 24
    /// On glass, next to more important things: the fill is a tint, not solid ink.
    /// So every option is ink there. Grey on a tint on glass cannot be read.
    var isQuiet = false
    @Namespace private var space

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isSelected = option.value == selection
                Button { selection = option.value } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium).monospacedDigit())
                        .fixedSize()
                        .foregroundStyle(isQuiet ? Design.ink : isSelected ? Design.paper : Design.quiet)
                        .padding(.horizontal, 11)
                        .frame(height: height)
                        .background {
                            if isSelected {
                                Capsule().fill(isQuiet ? Design.ink.opacity(0.16) : Design.ink).matchedGeometryEffect(id: "chosen", in: space)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Design.fill))
        .animation(.snappy(duration: 0.22), value: selection)
        .fixedSize()
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
            }
        }
    }
}

// MARK: - Menu

/// A pop-up menu that looks like the quiet buttons next to it.
struct InkMenu<Value: Hashable>: View {
    let label: LocalizedStringResource
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    /// On the button, when the words of the option are too long for it.
    var shown: String?

    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 7) {
                Text(shown ?? options.first { $0.value == selection }?.title ?? "")
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(.quiet)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(label)
    }
}

// MARK: - Windows

extension NSWindow {
    /// A fixed-size window whose content reaches under the title bar.
    ///
    /// The SwiftUI view sits in a plain view on purpose: as the window's own
    /// content view it resizes the window by itself, adds the title bar's
    /// height, and can loop until AppKit throws.
    @MainActor
    static func captura(_ title: LocalizedStringResource, size: NSSize, style: NSWindow.StyleMask = [], hasToolbar: Bool = false, content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: style.union([.titled, .closable, .fullSizeContentView]), backing: .buffered, defer: false
        )
        window.title = String(localized: title)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        if hasToolbar {
            // Empty: it gives the window the large corners and the lower
            // window buttons of other Mac apps with a sidebar.
            let toolbar = NSToolbar(identifier: "Captura")
            toolbar.delegate = EmptyToolbar.shared
            toolbar.allowsUserCustomization = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(Design.ground)
        let hosting = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        let container = NSView(frame: hosting.frame)
        container.addSubview(hosting)
        window.contentView = container
        window.center()
        return window
    }
}

/// Only a space: macOS leaves a toolbar without items out.
private final class EmptyToolbar: NSObject, NSToolbarDelegate {
    static let shared = EmptyToolbar()
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }
}

// MARK: - Viewfinder

/// The frame around a picture: four solid corners with dashes between them.
struct Viewfinder: Shape {
    enum Part { case corners, dashes }
    static let radius: CGFloat = 6

    var part = Part.corners
    var length: CGFloat = 20
    var radius = Self.radius

    func path(in rect: CGRect) -> Path {
        Path(part == .corners ? Self.corners(rect, length: length, radius: radius) : Self.dashes(rect, length: length))
    }

    private static func reach(_ rect: CGRect, _ length: CGFloat) -> CGFloat { min(length, rect.width / 3, rect.height / 3) }

    static func corners(_ rect: CGRect, length: CGFloat, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let reach = reach(rect, length), r = min(radius, reach)
        for (x, y, dx, dy) in [
            (rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1, 1),
            (rect.maxX, rect.maxY, -1, -1), (rect.minX, rect.maxY, 1, -1),
        ] {
            path.move(to: CGPoint(x: x, y: y + dy * reach))
            path.addLine(to: CGPoint(x: x, y: y + dy * r))
            path.addQuadCurve(to: CGPoint(x: x + dx * r, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x + dx * reach, y: y))
        }
        return path
    }

    static let dash: CGFloat = 7

    /// Where the dashes of a side begin. Whole dashes only, spread evenly, so
    /// all four sides end the same way at any size.
    static func starts(_ total: CGFloat, in rect: CGRect, length: CGFloat) -> [CGFloat] {
        let gap: CGFloat = 6, start = reach(rect, length) + gap + 1, room = total - 2 * start
        guard room >= dash else { return [] }
        let count = max(1, ((room + gap) / (dash + gap)).rounded(.down))
        let step = count > 1 ? (room - dash) / (count - 1) : 0
        return (0..<Int(count)).map { start + (count > 1 ? CGFloat($0) * step : (room - dash) / 2) }
    }

    static func dashes(_ rect: CGRect, length: CGFloat) -> CGPath {
        let path = CGMutablePath()
        func side(_ total: CGFloat, _ point: (CGFloat) -> CGPoint) {
            for from in starts(total, in: rect, length: length) {
                path.move(to: point(from))
                path.addLine(to: point(from + dash))
            }
        }
        for y in [rect.minY, rect.maxY] { side(rect.width) { CGPoint(x: rect.minX + $0, y: y) } }
        for x in [rect.minX, rect.maxX] { side(rect.height) { CGPoint(x: x, y: rect.minY + $0) } }
        return path
    }
}

/// Marks an area of the screen. The dark edge keeps it visible on white pages.
struct AreaFrame: View {
    var color: Color = .white
    var length: CGFloat = 20
    var weight: CGFloat = 3.5
    /// Off on our own pictures, which are never white.
    var hasEdge = true

    var body: some View {
        let corners = Viewfinder(length: length)
        ZStack {
            if hasEdge {
                RoundedRectangle(cornerRadius: Viewfinder.radius)
                    .stroke(Design.graphite.opacity(0.5), lineWidth: 3.5)
                corners.stroke(Design.graphite.opacity(0.7), style: StrokeStyle(lineWidth: weight + 3, lineCap: .round))
            }
            Viewfinder(part: .dashes, length: length).stroke(color, lineWidth: 2)
            corners.stroke(color, style: StrokeStyle(lineWidth: weight, lineCap: .round))
        }
        .padding(3)
    }
}

// MARK: - Floating bar

extension View {
    /// One row of controls over other apps: a capsule of real liquid glass.
    /// `hasShadow` is for windows that leave room for it and cast none.
    func floatingBar(hasShadow: Bool = false) -> some View { floating(in: Capsule(), hasShadow: hasShadow) }

    /// The same glass for something taller than one row.
    func floatingPanel(hasShadow: Bool = false) -> some View { floating(in: .panel, hasShadow: hasShadow) }

    private func floating(in shape: some Shape, hasShadow: Bool = false) -> some View {
        // A little shade on the glass: white words must stay readable when a
        // white page is behind them.
        background(shape.fill(Design.graphite.opacity(0.5)).shadow(color: .black.opacity(hasShadow ? 0.22 : 0), radius: 5, y: 2))
            .glassEffect(.regular, in: shape)
            .environment(\.colorScheme, .dark)
    }
}

/// Every floating bar has the same height, so every bar has the same ends.
enum Bar {
    static let height: CGFloat = 52
    static let padding: CGFloat = 6
    static let control = height - 2 * padding
}

/// Icon button for bars.
struct BarIcon: View {
    let icon: String
    let label: LocalizedStringResource
    var keys: String?
    var size = Bar.control
    let action: () -> Void

    var body: some View {
        Hover { hovered in
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(.white.opacity(hovered ? 0.16 : 0)))
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
        .hint(label, keys)
        .accessibilityLabel(label)
    }
}

// MARK: - Keys

struct KeyCap: View {
    let symbol: String
    var active = false

    var body: some View {
        Text(symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(active ? Design.paper : Design.ink)
            .frame(minWidth: 14)
            .padding(.horizontal, 4)
            .frame(height: 22)
            .background(RoundedRectangle.small.fill(active ? Design.ink : Design.fill))
            .overlay(RoundedRectangle.small.strokeBorder(Design.line))
    }
}

// MARK: - Drawing on the capture overlays (AppKit)

/// The dark label with words, and keys to press, on the dimmed screen.
enum OverlayLabel {
    enum Part {
        case text(String)
        case key(String)
    }

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    private static let keyFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    private static func string(_ part: Part) -> NSAttributedString {
        switch part {
        case .text(let text): .init(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        case .key(let key): .init(string: key, attributes: [.font: keyFont, .foregroundColor: NSColor.white])
        }
    }

    static func draw(_ parts: [Part], center: NSPoint, within bounds: NSRect? = nil) {
        draw(parts, in: place(parts, center: center, within: bounds))
    }

    static func place(_ parts: [Part], center: NSPoint, within bounds: NSRect? = nil) -> NSRect {
        var width: CGFloat = 28
        for (index, part) in parts.enumerated() {
            width += string(part).size().width
            if case .key = part { width += 14 }
            // A new thought starts at a key: more room before it.
            if index > 0 { if case .key = part { width += 18 } else { width += 7 } }
        }
        let height: CGFloat = 34
        var label = NSRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
        if let bounds {
            label.origin.x = min(max(label.minX, bounds.minX + 8), bounds.maxX - width - 8)
            label.origin.y = min(max(label.minY, bounds.minY + 8), bounds.maxY - height - 8)
        }
        return label
    }

    static func draw(_ parts: [Part], in label: NSRect) {
        let shape = NSBezierPath(roundedRect: label, xRadius: label.height / 2, yRadius: label.height / 2)
        Design.hex(0x17181B, 0.86).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.14).setStroke()
        shape.lineWidth = 1
        shape.stroke()

        var x = label.minX + 14
        for (index, part) in parts.enumerated() {
            let text = string(part), size = text.size()
            if case .key = part {
                if index > 0 { x += 18 }
                let cap = NSRect(x: x, y: label.midY - 10, width: size.width + 14, height: 20)
                NSColor.white.withAlphaComponent(0.2).setFill()
                NSBezierPath(smooth: cap, radius: Design.Radius.small).fill()
                text.draw(at: NSPoint(x: x + 7, y: label.midY - size.height / 2))
                x += size.width + 14
            } else {
                if index > 0 { x += 7 }
                text.draw(at: NSPoint(x: x, y: label.midY - size.height / 2))
                x += size.width
            }
        }
    }

    /// How far the corners of the viewfinder reach.
    static func cornerLength(_ radius: CGFloat) -> CGFloat { max(20, radius + 8) }

    /// The viewfinder just outside `rect`.
    static func frame(around rect: NSRect, radius: CGFloat = Viewfinder.radius, hasDashes: Bool = true) {
        let outer = rect.insetBy(dx: -2, dy: -2)
        func stroke(_ path: NSBezierPath, _ width: CGFloat, _ color: NSColor) {
            path.lineCapStyle = width > 3 ? .round : .butt
            path.lineWidth = width
            color.setStroke()
            path.stroke()
        }
        let corners = NSBezierPath(cgPath: Viewfinder.corners(outer, length: cornerLength(radius), radius: radius))
        stroke(NSBezierPath(roundedRect: outer, xRadius: radius, yRadius: radius), 3.5, Design.hex(0x17181B, 0.5))
        stroke(corners, 6.5, Design.hex(0x17181B, 0.7))
        if hasDashes { stroke(NSBezierPath(cgPath: Viewfinder.dashes(outer, length: cornerLength(radius))), 2, .white) }
        stroke(corners, 3.5, .white)
    }
}

extension NSImage {
    /// Captura's mark for the menu bar: a C that frames a picture. The app icon
    /// has the same shape (`scripts/icon.py`). A template, so macOS gives it the
    /// color of the menu bar.
    static let capturaMark: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let frame = NSBezierPath()
            frame.move(to: NSPoint(x: 16, y: 12))
            frame.appendArc(withCenter: NSPoint(x: 12, y: 12), radius: 4, startAngle: 0, endAngle: 90)
            frame.appendArc(withCenter: NSPoint(x: 6, y: 12), radius: 4, startAngle: 90, endAngle: 180)
            frame.appendArc(withCenter: NSPoint(x: 6, y: 6), radius: 4, startAngle: 180, endAngle: 270)
            frame.appendArc(withCenter: NSPoint(x: 12, y: 6), radius: 4, startAngle: 270, endAngle: 360)
            frame.lineWidth = 2
            frame.lineCapStyle = .round
            frame.stroke()
            NSBezierPath(roundedRect: NSRect(x: 6, y: 6, width: 6, height: 6), xRadius: 1.5, yRadius: 1.5).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Captura"
        return image
    }()
}
