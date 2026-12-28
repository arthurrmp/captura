# Build it yourself

[Back to the start](../README.md)

You need a Mac with Apple silicon, **macOS 26** or newer and **Xcode 26** or newer.

```sh
git clone https://github.com/arthurrmp/captura.git
cd captura
xcodebuild -scheme Captura -configuration Release -derivedDataPath build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO build
```

The app is then in `build/Build/Products/Release/Captura.app`. This needs no certificate, but macOS asks for the Screen Recording permission again after every new build.

With your own certificate it asks only once: change `DEVELOPMENT_TEAM` in `project.yml` to your team, run [`xcodegen`](https://github.com/yonaskolb/XcodeGen), and open `Captura.xcodeproj`.

## Looking at one part

Debug builds: launch with `--preview-editor`, `--preview-selection`, `--preview-scroll`, `--preview-prefs`, `--preview-onboarding`, or `--preview-hud` to open a UI surface directly; add `--snapshot-dir <path>` to render every window to PNG and quit (no Screen Recording permission needed). `--reset-onboarding` replays the onboarding flow; `--verbose` (or `CAPTURA_DEBUG=1`) writes diagnostics to `/tmp/captura-debug.log`.

`--preview-gallery <folder>` makes a picture of every screen, and `--only menu,editor` only of some. `--only readme` makes the pictures of the README, and nothing else.

## Tests

`scripts/test.sh` builds and runs every self-test side by side. The screen has to be unlocked, and the recording tests need the Screen Recording permission.

`scripts/texts.py` says which texts are not in every language yet. It reads what the last debug build found, and runs with the tests too.

`scripts/speed.sh` measures how long things take and how much memory they need. Put another copy first to compare with it: `BASE=/path/Captura.app scripts/speed.sh editor`.

## Tech notes

- Captures via **ScreenCaptureKit** (`SCScreenshotManager`), window capture uses desktop-independent filters
- Scrolling capture stitches frames by looking for the edges that moved: a place counts only when it fits clearly better than every other one, and otherwise the page is reported as lost. Bars and side columns that stand still are left out, and the page is rebuilt pixel by pixel
- Recording via `SCStream` and `AVAssetWriter`: a fragmented QuickTime file while recording, copied into an MP4 without re-encoding afterwards
- OCR via **Vision** (`VNRecognizeTextRequest`)
- Editor canvas is AppKit (`NSScrollView` + custom centering clip view) hosted under SwiftUI chrome; state flows through a shared `ObservableObject`
- Editor shortcuts are dispatched by a local `NSEvent` monitor
- The canvas of the editor and the selection never have a picture as large as the screen: small squares and layers that are painted again only when they look different

## Signing and releases

Signing is per developer: `scripts/release.sh` takes the "Developer ID Application" certificate in your keychain, has the app checked by Apple and packs it.
