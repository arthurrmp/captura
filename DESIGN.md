# How Captura looks

One idea carries everything: **Captura has no color of its own.** It is a
graphite block with a pane of glass, like its icon. The only color on screen is
the picture someone is taking, so the picture always wins.

The shared pieces live in `Captura/UI/Design.swift`. Use them instead of new
colors, buttons or corner sizes.

## Rules

1. **Ink on graphite, or ink on white.** Text, icons and the chosen option use
   `Design.ink`. Help text uses `Design.quiet`. No system blue, no colored
   icon tiles.
2. **Red means recording.** `Design.live` is for the record button, the frame
   around a running recording and Stop. Never for errors or decoration.
3. **A dashed frame with solid corners goes around a picture.** Selecting an
   area, hovering a window, recording, scrolling: always the same frame
   (`AreaFrame`, `OverlayLabel.frame`).
4. **Show the setting, do not only describe it.** Each settings page starts
   with one real scene (a desktop, a keyboard) that changes when a switch below
   it changes, and follows the row pointed at. No loose numbers or comparisons
   that need explaining. The numbers in
   it are real.
5. **One filled button per screen.** It is the thing most people do next, and
   it says what it does: Copy, Record, Continue. Everything else is quiet.
6. **Bars over other apps are always dark** (`floatingBar`), in light mode too:
   nobody knows what is behind them.
7. **Rows and thin lines, not boxes in boxes.** Groups have a title and space
   around them.

## Glass and corners

As native as possible. If macOS already draws it, let macOS draw it.

- **Window tools go in the window's real toolbar** (`.toolbar`), on the line of
  the window buttons. macOS draws the glass and groups them.
- **Copy in a toolbar is solid white** with its name (dark letters).
- **Hints use `.hint("Name", "key")`**, never `.help`: the same small dark capsule
  everywhere, with the key in a keycap.
- **Bars over other apps** use `floatingBar()`: real liquid glass, always a
  capsule, always 52 points high with 6 points around the controls. Same height,
  so the same round ends everywhere.
- **One selector in a row.** The capture bar asks one question: what do you want
  to get (Photo, Video, Scroll, Text)? The pointer says where it comes from: drag
  an area, click a window, or press "Whole screen" in the message at the top.
  Photo and Video work the same. Video is a camera (`video`) everywhere.
- **A new screenshot waits in a card** (`CaptureCard`) in the corner: glass
  `.panel`, 8 points of rim, the picture with `.item` corners inside. At rest it
  only says what already happened ("Copied"); the buttons come with the pointer.
- **Glass gets a little shade** (graphite, 50%), so white words stay readable
  over a white page. Never cover it more than that.

| Shape | For |
| --- | --- |
| Capsule | every bar, button and choice that is one row high |
| `.panel`, 20 | glass taller than one row |
| `.item`, 12 | tiles, list rows, pictures |
| `.small`, 5 | keys and small marks |

Never put squarish corners on a one-row glass bar.

## Type

- SF Pro everywhere, the name included. No second font and no wide letters.
- Semibold for the name, page titles and big numbers. 15 for group titles, 13
  for rows, 12 for help text, 11 at the smallest.

## Words

Short, everyday words. Say what happens for the person: "Copy text from the
screen", not "OCR". Sentence case. No middle dots or slogans.

## Colors

| Name | Light | Dark | For |
| --- | --- | --- | --- |
| ink | `#17181B` | `#F3F4F6` | text, icons, chosen option |
| paper | `#FFFFFF` | `#17181B` | on top of ink |
| ground | `#FFFFFF` | `#1C1D21` | windows |
| sidebar | `#F1F2F4` | `#141518` | settings sidebar |
| quiet | `#5D6169` | `#A3A7AF` | help text |
| live | `#F03E2F` | `#F03E2F` | recording only |

## Seeing it

`Captura --preview-gallery <folder> [--light] [--only settings,menu]` (debug
builds) saves a picture of every screen, behind the desktop, without taking the
mouse or the keyboard.
