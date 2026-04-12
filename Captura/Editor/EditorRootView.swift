import SwiftUI
import AppKit

struct EditorRootView: View {
    let canvasView: EditorCanvasView
    let onToolSelected: (AnnotationTool) -> Void
    let onSelectMode: () -> Void
    let onColorChanged: (NSColor) -> Void
    let onStrokeChanged: (CGFloat) -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onShare: () -> Void
    let onOCR: () -> Void

    @State private var selectedTool: AnnotationTool? = .arrow
    @State private var selectedColor: Color = .red
    @State private var strokeWidth: Double = 2
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            CommandSidebar(
                selectedTool: $selectedTool,
                selectedColor: $selectedColor,
                strokeWidth: $strokeWidth,
                onSelectTool: { tool in
                    selectedTool = tool
                    onToolSelected(tool)
                },
                onSelectMode: {
                    selectedTool = nil
                    onSelectMode()
                },
                onColorChanged: onColorChanged,
                onStrokeChanged: onStrokeChanged,
                onUndo: onUndo,
                onRedo: onRedo,
                onCopy: onCopy,
                onSave: onSave,
                onShare: onShare,
                onOCR: onOCR
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            ZStack {
                Color(white: 0.12)
                    .ignoresSafeArea()

                Image(nsImage: canvasView.image)
                    .resizable()
                    .scaledToFill()
                    .opacity(0.25)
                    .blur(radius: 40)
                    .backgroundExtensionEffect()

                CanvasHost(canvasView: canvasView)
                    .ignoresSafeArea()
            }
            .navigationTitle("")
        }
    }
}

// MARK: - Sidebar

private struct CommandSidebar: View {
    @Binding var selectedTool: AnnotationTool?
    @Binding var selectedColor: Color
    @Binding var strokeWidth: Double

    let onSelectTool: (AnnotationTool) -> Void
    let onSelectMode: () -> Void
    let onColorChanged: (NSColor) -> Void
    let onStrokeChanged: (CGFloat) -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onShare: () -> Void
    let onOCR: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section(title: "Tools") {
                    CommandRow(
                        icon: "cursorarrow",
                        label: "Select",
                        shortcut: "V",
                        isSelected: selectedTool == nil,
                        action: onSelectMode
                    )

                    ForEach(AnnotationTool.allCases) { tool in
                        CommandRow(
                            icon: tool.icon,
                            label: tool.displayName,
                            shortcut: tool.shortcutLabel,
                            isSelected: selectedTool == tool,
                            action: { onSelectTool(tool) }
                        )
                    }
                }

                section(title: "Style") {
                    HStack(spacing: 10) {
                        Label("Color", systemImage: "paintpalette")
                            .labelStyle(.titleOnly)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                        Spacer()
                        ColorPicker("", selection: $selectedColor, supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 32, height: 22)
                            .onChange(of: selectedColor) { _, new in
                                onColorChanged(NSColor(new))
                            }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)

                    HStack(spacing: 10) {
                        Text("Size")
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                        Slider(value: $strokeWidth, in: 1...10, step: 1)
                            .onChange(of: strokeWidth) { _, new in
                                onStrokeChanged(CGFloat(new))
                            }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }

                section(title: "History") {
                    CommandRow(
                        icon: "arrow.uturn.backward",
                        label: "Undo",
                        shortcut: "⌘Z",
                        isSelected: false,
                        action: onUndo
                    )
                    CommandRow(
                        icon: "arrow.uturn.forward",
                        label: "Redo",
                        shortcut: "⇧⌘Z",
                        isSelected: false,
                        action: onRedo
                    )
                }

                section(title: "Recognize") {
                    CommandRow(
                        icon: "text.viewfinder",
                        label: "Recognize text",
                        shortcut: "⌘R",
                        isSelected: false,
                        action: onOCR
                    )
                }

                section(title: "Export") {
                    CommandRow(
                        icon: "doc.on.clipboard",
                        label: "Copy",
                        shortcut: "⌘C",
                        isSelected: false,
                        action: onCopy
                    )
                    CommandRow(
                        icon: "square.and.arrow.down",
                        label: "Save",
                        shortcut: "⌘S",
                        isSelected: false,
                        action: onSave
                    )
                    CommandRow(
                        icon: "square.and.arrow.up",
                        label: "Share",
                        shortcut: nil,
                        isSelected: false,
                        action: onShare
                    )
                }

                Spacer(minLength: 16)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 16)
        }
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            content()
        }
    }
}

// MARK: - Command Row

private struct CommandRow: View {
    let icon: String
    let label: String
    let shortcut: String?
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18, alignment: .center)

                Text(label)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? .primary : .primary)

                Spacer(minLength: 8)

                if let shortcut {
                    ShortcutBadge(text: shortcut)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(rowBackground)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var rowBackground: Color {
        if isSelected { return Color.accentColor.opacity(0.18) }
        if isHovered { return Color.primary.opacity(0.07) }
        return .clear
    }
}

private struct ShortcutBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quinary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
            )
    }
}

// MARK: - Canvas host

struct CanvasHost: NSViewRepresentable {
    let canvasView: EditorCanvasView

    func makeNSView(context: Context) -> NSScrollView {
        let clipView = CenteringClipView()
        clipView.drawsBackground = false

        let scrollView = NSScrollView()
        scrollView.contentView = clipView
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 4.0
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false

        canvasView.frame = NSRect(origin: .zero, size: canvasView.image.size)
        scrollView.documentView = canvasView

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        guard let documentView = documentView else {
            return super.constrainBoundsRect(proposedBounds)
        }

        var rect = proposedBounds
        let docFrame = documentView.frame
        let insets = enclosingScrollView?.safeAreaInsets ?? NSEdgeInsets()

        let visibleWidth = rect.width - insets.left - insets.right
        let visibleHeight = rect.height - insets.top - insets.bottom

        if docFrame.width <= visibleWidth {
            rect.origin.x = docFrame.width / 2 - insets.left - visibleWidth / 2
        } else {
            let minX = -insets.left
            let maxX = docFrame.width - visibleWidth - insets.left
            rect.origin.x = max(minX, min(maxX, rect.origin.x))
        }

        if docFrame.height <= visibleHeight {
            rect.origin.y = docFrame.height / 2 - insets.bottom - visibleHeight / 2
        } else {
            let minY = -insets.bottom
            let maxY = docFrame.height - visibleHeight - insets.bottom
            rect.origin.y = max(minY, min(maxY, rect.origin.y))
        }

        return rect
    }
}

// MARK: - AnnotationTool shortcut display

private extension AnnotationTool {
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
}
