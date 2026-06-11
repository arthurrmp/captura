<p align="center">
  <img src="Captura/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" alt="Captura icon">
</p>

<h1 align="center">Captura</h1>

<p align="center">
  A fast, native screenshot tool for macOS — capture, annotate, and share without leaving the keyboard.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-blue" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-5-orange" alt="Swift 5">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-purple" alt="SwiftUI + AppKit">
</p>

<p align="center">
  <img src="docs/editor.png" width="800" alt="Captura editor">
</p>

## Features

### Capture
- **Area capture** with crosshair, live dimensions, edge guides, and a refined capture flash — hold <kbd>⌥</kbd> to expand from center, <kbd>⇧</kbd> for a square
- **Window capture** with optional drop-shadow backdrop, works across displays
- **Fullscreen capture** of the display under the cursor
- **Color picker** with a magnifying loupe — copies the hex value, multi-display aware
- Captures render at the display's native pixel scale and never include Captura's own windows

### Editor
A full-bleed canvas under floating Liquid Glass palettes:

- **Annotations**: arrow, line, rectangle, ellipse, text, blur, highlight, and numbered badges — all with soft drop shadows
- **Everything stays editable**: handles are always visible; click any annotation with any tool to edit it
- **Curved arrows**: drag an arrow's midpoint to bend it (the head follows the tangent); drag it back to snap straight. Adjustable arrowhead size
- **Crop** with rule-of-thirds grid — <kbd>⏎</kbd> applies, fully undoable
- **Live Text (OCR)**: <kbd>⌘R</kbd> highlights recognized text in place; drag across exactly what you want copied
- **Export backgrounds**: wrap the capture in a flat color or gradient with padding, rounded corners, and a soft shadow — ready for posting
- **Pin to screen**: float any capture as an always-on-top window across Spaces
- **Drag-out chip**: drag the thumbnail straight into Finder, Slack, or Mail as a PNG
- Full undo/redo across annotations, edits, and crops; toast feedback; haptic ticks on tool changes

### App
- Lives in the menu bar; global hotkeys take effect immediately when changed
- Launch at login via `SMAppService`
- Onboarding flow for the Screen Recording permission

## Keyboard shortcuts

### Global

| Shortcut | Action |
|---|---|
| <kbd>⇧⌘1</kbd> | Area capture |
| <kbd>⇧⌘2</kbd> | Window capture |
| <kbd>⇧⌘3</kbd> | Fullscreen |
| <kbd>⌥⇧⌘C</kbd> | Color picker |

All rebindable in Preferences.

### Editor

| Shortcut | Action |
|---|---|
| <kbd>V</kbd> | Select tool |
| <kbd>A</kbd> <kbd>L</kbd> <kbd>R</kbd> <kbd>O</kbd> <kbd>T</kbd> <kbd>B</kbd> <kbd>H</kbd> <kbd>N</kbd> | Arrow · Line · Rectangle · Ellipse · Text · Blur · Highlight · Number |
| <kbd>C</kbd> | Crop (<kbd>⏎</kbd> applies) |
| <kbd>P</kbd> | Pin to screen |
| <kbd>⌘R</kbd> | Live Text selection |
| <kbd>⌘C</kbd> / <kbd>⌘S</kbd> | Copy / Save |
| <kbd>⌘Z</kbd> / <kbd>⇧⌘Z</kbd> | Undo / Redo |
| <kbd>⌘+</kbd> / <kbd>⌘−</kbd> / <kbd>⌘0</kbd> | Zoom in / out / 100% |
| <kbd>Esc</kbd> | Deselect → cancel crop/OCR → close |

## Building

Requires **Xcode 26** and **macOS 26 (Tahoe)** — the UI uses the Liquid Glass APIs (`glassEffect`, `GlassEffectContainer`).

```sh
git clone https://github.com/arthurrmp/captura.git
cd captura
xcodebuild -scheme Captura -configuration Release build
```

Or open `Captura.xcodeproj` and hit Run. Launch with `--preview-editor` to open the editor with a sample image (handy for UI work).

> Captura needs the **Screen Recording** permission (System Settings → Privacy & Security) — the onboarding flow walks you through it.

## Tech notes

- Captures via **ScreenCaptureKit** (`SCScreenshotManager`), window capture uses desktop-independent filters
- OCR via **Vision** (`VNRecognizeTextRequest`)
- Editor canvas is AppKit (`NSScrollView` + custom centering clip view) hosted under SwiftUI chrome; state flows through a shared `ObservableObject`
- Keyboard shortcuts are dispatched by a local `NSEvent` monitor — the app has no main menu
