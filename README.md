<p align="center">
  <img src="Captura/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" alt="Captura icon">
</p>

<h1 align="center">Captura</h1>

<p align="center">
  A fast, native screenshot and screen recording tool for macOS: capture, record, annotate, and share without leaving the keyboard.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-blue" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-5-orange" alt="Swift 5">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-purple" alt="SwiftUI + AppKit">
  <img src="https://img.shields.io/badge/license-GPL--3.0-green" alt="GPL-3.0">
</p>

<p align="center">
  <img src="docs/editor.png" width="800" alt="Captura editor">
</p>

## Features

### Capture
- **Area capture** with crosshair, live size and edge guides. Hold <kbd>⌥</kbd> to grow from the center, <kbd>⇧</kbd> for a square, <kbd>Space</kbd> to move the area. The arrow keys move the pointer by one pixel, with <kbd>⇧</kbd> by ten, and show a magnifier
- **The screen stands still** while you choose a photo or text: what you saw is what you get
- **Window capture**, one click on the window, with its shadow or without. Hold <kbd>⌥</kbd> while you click to do the opposite once
- **Fullscreen capture** of the display under the cursor. While choosing, the same shortcut again takes the whole screen. When Video is chosen in the bar, it starts recording the whole screen
- A clicked window is taken by itself, as it is at that moment, also when something covers it
- **Exact**: areas are whole pixels, and shadows between windows are in the picture like on the screen
- **Hide desktop files**, if you like, in pictures and videos
- **Scrolling capture**, select a region, scroll through the content (or let Captura scroll for you), and it becomes one tall image. Sticky headers appear exactly once. When the page stops matching it goes back a little by itself, and it always says where a picture ends
- **Repeat last area**, instantly re-capture the previous selection, no UI
- **Copy text from the screen**: a paragraph arrives as one line, tables paste into Numbers and Excel, and lists, code and commands keep their lines. Drag over a QR code and its link is copied
- **Self-timer** (3s / 10s) with a click-to-cancel countdown, timing starts *after* you pick the area or window, so menus and hover states can be staged
- **Color picker** with a magnifying loupe, copies the exact hex value, multi-display aware
- Pictures have the full sharpness of the display. Captura's bars, card and messages are never in them. Its normal windows, and pictures you keep on top, are

### Record the screen
- **Record an area, a window, or a whole screen**: choose Video in the bar, then drag, click a window, or press Whole screen
- **Microphone and Mac sound**, mixed into one track so every app plays both. The microphone icon moves with your voice, and the bar says so when it hears nothing. Choose the microphone in Options
- **Private**: notifications never appear in a recording, and trimming really removes what you cut
- **Zoom in on clicks**: the video moves closer where you click, softly, and stays while you type or click nearby. It is added afterwards, so you can switch it on or off for each video, also later. Switch it on in Settings and new recordings are filmed sharper for it
- **Crop and draw on a video** with the tools of the picture editor: arrows, text, shapes, numbers, a marker, and covers that hide something in the whole video. Pull the ends on the line to say when a mark is there. The untouched film is kept while the recording is in Recents, so you can change or undo all of it later
- **Pause and resume**, click highlights, optional countdown, 30 or 60 fps
- **Light files**: three quality levels, H.264 MP4 that plays everywhere
- **Trim**, **Make GIF**, copy, share or drag out from the player that opens afterwards. The GIF only stores what changed between frames
- **Hard to lose**: the file is written in pieces, so a recording cut short by a crash is recovered on the next launch, and a full disk stops and saves it. Recordings go to your save folder and are never deleted by Captura. A video with the zoom also has its original in Captura, for as long as it is in Recents
- When a recording ends by itself, Captura says why and how much was saved
- Screenshots keep working while a recording runs, and Captura's own controls never show in the video

### Small files
- Captures are reduced to a compact PNG that looks the same at about a quarter of the size. The result is measured, and photos that would suffer keep every color
- The clipboard gets that PNG too, not an uncompressed image
- PNG, JPG or HEIC, and optional standard (non-Retina) resolution
- Edits always start from a full quality original

### After the capture
- **A card in the corner** shows the new screenshot for 6 seconds, and longer while the pointer is on it: copy, edit, save, or drag it straight into another app. It never takes the keyboard. Prefer the editor right away? There is a switch in Settings, Screenshots
- **Keep on top**: press the pin on the card and the picture floats above your other windows while you work
- **Recents** in the menu bar panel, for a day, a week, a month or a year: click to edit again, drag out to share, right-click to copy, save or keep on top. Hold <kbd>⌥</kbd> there to copy the file path. What leaves Captura always has your covers, crop and marks on it
- **Names you can find again**: "Safari 2026-12-24 at 14.05.12"
- **Auto-save**, optionally write every capture to your save folder as it happens. The file gets your edits too
- Copy-to-clipboard on capture (on by default)
- **Open any picture**: Open With in Finder, or drop it on the icon. Your file is never changed. Copied a picture in another app? The menu offers to edit it
- **Shortcuts app**: Take a Screenshot, Copy Text from the Screen, Start Recording and Stop Recording

### Editor
A full-bleed canvas under floating Liquid Glass palettes:

- **Annotations**: arrow, line, rectangle, ellipse, pen, text, blur, highlight, and numbered badges, all with soft drop shadows. Each tool remembers its color and thickness
- **Everything stays editable**: a drag always draws, a click selects what is there
- **Covers**: blur something, or pick a color to put a solid cover over it. The blur gets stronger with the size of the area. Use a solid cover for passwords and keys: nothing of the original is in it. Copy text, Translate and the QR check never see what is covered
- **Hide private details** (<kbd>F</kbd>): covers faces, emails (also cut off, in links and in a translation), phone numbers, card and bank account numbers and long keys, all on your Mac. Most of it is covered at once, the rest a moment later. It cannot find everything, so please check the rest, and it says so when something could not be read
- **Two pictures in one**: paste a picture or drop one on the open editor, on the side where you want it
- **Curved arrows**: drag an arrow's midpoint to bend it (the head follows the tangent); drag it back to snap straight.
- **Expandable canvas**: drag annotations past the image edges and the capture grows to fit them, filled with the screenshot's own dominant border color, so the growth looks like the page simply continues
- **Crop** with rule-of-thirds grid, <kbd>⏎</kbd> applies, fully undoable
- **Live Text (OCR)**: <kbd>⌘R</kbd> highlights recognized text in place; drag across exactly what you want copied
- **Export backgrounds**: wrap the capture in a flat color or gradient with padding, rounded corners, and a soft shadow, ready for posting
- **Remove background** (<kbd>U</kbd>): cuts the subject out with Apple's on-device foreground masking, leaving a transparent background. Pairs with export backgrounds
- **QR aware**: captures containing a QR code get an Open button (<kbd>Q</kbd>) that launches links or copies the payload
- **Translate in place** (<kbd>⌘T</kbd>): OCR lines are grouped into paragraphs, translated on-device, and painted over the original text in the sampled background color with auto-fitted type, Lens-style. Toggle to restore; full text also lands on the clipboard
- Full undo/redo across annotations, edits, and crops; toast feedback; haptic ticks on tool changes

### App
- **0.0% CPU when idle**, measured, not marketing: everything is event-driven (Carbon hotkey handlers, TCC state read on app activation, timers exist only while you capture or record and while the card is on screen, and one cleans Recents once a day). No polling, anywhere. Careful text reading runs in a helper process that ends with the reading and gives its memory back
- Lives in the menu bar; global hotkeys take effect immediately when changed, also when other apps use the same keys
- Launch at login via `SMAppService`
- Onboarding flow for the Screen Recording permission

## Keyboard shortcuts

### Global

| Shortcut | Action |
|---|---|
| <kbd>⇧⌘1</kbd> | Area capture |
| <kbd>⇧⌘2</kbd> | Window capture |
| <kbd>⇧⌘3</kbd> | Fullscreen |
| <kbd>⌥⇧⌘S</kbd> | Scrolling capture |
| <kbd>⌥⇧⌘R</kbd> | Repeat last area |
| <kbd>⌥⇧⌘O</kbd> | Capture text (OCR) |
| <kbd>⌥⇧⌘C</kbd> | Color picker |
| <kbd>⌥⇧⌘5</kbd> | Record the screen. Press again for the whole screen, and while it records to stop |
| <kbd>⌥⇧⌘E</kbd> | Edit the last screenshot |

All of them can be changed in Settings, also to keys that macOS or another app
uses. Captura answers alone: other apps stay quiet, and for a macOS screenshot
shortcut it offers to turn that one off.

### Editor

| Shortcut | Action |
|---|---|
| <kbd>A</kbd> <kbd>L</kbd> <kbd>R</kbd> <kbd>O</kbd> <kbd>P</kbd> <kbd>T</kbd> <kbd>B</kbd> <kbd>H</kbd> <kbd>N</kbd> | Arrow, Line, Rectangle, Ellipse, Pen, Text, Blur, Highlight, Number |
| <kbd>⇧</kbd> while drawing | 45° lock for arrows/lines, squares/circles for shapes, axis-locked moves |
| <kbd>C</kbd> | Crop (<kbd>⏎</kbd> applies) |
| <kbd>U</kbd> | Remove background |
| <kbd>Q</kbd> | Open detected QR code |
| <kbd>F</kbd> | Hide private details (toggle) |
| <kbd>⇧⏎</kbd> | A new line in a text |
| <kbd>⌘V</kbd> | Add the copied picture beside this one |
| <kbd>⌘⌫</kbd> | Throw this screenshot away |
| <kbd>⌘T</kbd> | Translate in place (toggle) |
| <kbd>⌘R</kbd> | Live Text selection |
| <kbd>⌘C</kbd> / <kbd>⌘S</kbd> | Copy / Save |
| <kbd>⌘Z</kbd> / <kbd>⇧⌘Z</kbd> | Undo / Redo |
| <kbd>⌘A</kbd> | Select all annotations |
| <kbd>⌘D</kbd> | Duplicate selection |
| <kbd>←↑↓→</kbd> | Nudge selection (<kbd>⇧</kbd> for 10 pt) |
| <kbd>⌘+</kbd> / <kbd>⌘−</kbd> / <kbd>⌘0</kbd> | Zoom in / out / 100% |
| <kbd>Esc</kbd> | Deselect → cancel crop/OCR → close |

## Building

Requires **Xcode 26** and **macOS 26 (Tahoe)**, the UI uses the Liquid Glass APIs (`glassEffect`, `GlassEffectContainer`).

```sh
git clone https://github.com/arthurrmp/captura.git
cd captura
xcodebuild -scheme Captura -configuration Release build
```

Or open `Captura.xcodeproj` and hit Run. Without Xcode, `scripts/build.sh` builds a full `Captura.app` using just the Command Line Tools (signs with the "Captura Dev Signing" identity when present so TCC permissions survive rebuilds).

Dev hooks: launch with `--preview-editor`, `--preview-selection`, `--preview-scroll`, `--preview-prefs`, `--preview-onboarding`, or `--preview-hud` to open a UI surface directly; add `--snapshot-dir <path>` to render every window to PNG and quit (no Screen Recording permission needed). `scripts/test.sh` builds and runs every self-test side by side; the recording ones need the Screen Recording permission. `--reset-onboarding` replays the onboarding flow; `--verbose` (or `CAPTURA_DEBUG=1`) writes diagnostics to `/tmp/captura-debug.log`.

> Captura needs the **Screen Recording** permission (System Settings → Privacy & Security), the onboarding flow walks you through it.

## Tech notes

- Captures via **ScreenCaptureKit** (`SCScreenshotManager`), window capture uses desktop-independent filters
- Scrolling capture stitches frames by looking for the edges that moved: a place counts only when it fits clearly better than every other one, and otherwise the page is reported as lost. Bars and side columns that stand still are left out, and the page is rebuilt pixel by pixel
- Recording via `SCStream` and `AVAssetWriter`: a fragmented QuickTime file while recording, copied into an MP4 without re-encoding afterwards
- OCR via **Vision** (`VNRecognizeTextRequest`)
- Editor canvas is AppKit (`NSScrollView` + custom centering clip view) hosted under SwiftUI chrome; state flows through a shared `ObservableObject`
- Editor shortcuts are dispatched by a local `NSEvent` monitor

## License

Captura is free software licensed under the **GNU General Public License v3.0**, see [LICENSE](LICENSE).

You may use, study, modify, and redistribute it. If you distribute a modified version, you must release your changes under the GPL too.

Signing is per-developer: `scripts/release.sh` picks up whatever "Developer ID Application" certificate is in your keychain. The `DEVELOPMENT_TEAM` in `project.yml` is the upstream team ID, change it to yours before building with Xcode signing.
