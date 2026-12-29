# How Captura looks

One idea carries everything: **Captura has no color of its own.** It is
graphite and white, like its icon: a white C that frames a small picture. The
only color on screen is the picture someone is taking, so the picture always wins.

The menu bar has the same C in one color (`NSImage.capturaMark`). `scripts/icon.py`
draws the app icon in every size.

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
- **One shortcut is enough** (`HotkeyCombo.areaDefault`): it leads to everything, and
  the welcome window and the menu show it first. The others are extra. An update never
  changes the keys somebody has, Settings offers the new one.
- **The same shortcut again means: the whole screen, now.** It does what the bar
  says at that moment, whatever the shortcut opened first: Photo takes the picture,
  Video starts recording (with the countdown, if that is on). Scroll and Text have
  no whole screen: there the shortcut goes to its own choice. For a video the button
  "Whole screen" leads to the options, so the keys stand beside it: "Record it now".
- **A new screenshot waits in a card** (`CaptureCard`) in the corner: glass
  `.panel`, 8 points of rim, the picture with `.item` corners inside. At rest it
  only says what already happened ("Copied"). With the pointer it says "Click to edit":
  the whole picture is the button, so nothing in the middle looks like one. The small
  buttons are in the corners, and their names take the place of those words. A
  recording waits there too, a little longer, with its length. While its file is being
  made the card says "Saving 40%" and stays.
- **Searching takes the place of the menu**, in the same size, so nothing jumps
  (`RecentsSearch`). Who types while the menu is open is looking for something. The rows say
  where the word is; a row without words of its own says the app and the day. One field, no
  filters. The first one is chosen, so Return opens it.
- **A picture kept on top** (`PinnedPicture`) is the card without its buttons: the
  same glass, rim and corners, and a cross only under the pointer. It is a normal
  thing on the screen, so it is in screenshots (`ShownInPictures`); the card, bars
  and messages are not.
- **Round buttons straight on a picture** bring their own graphite
  (`CardButton(isOnPicture: true)`): nobody knows how bright the picture is.
- **Glass gets a little shade** (graphite, 50%), so white words stay readable
  over a white page. Never cover it more than that. Grey words on glass are
  `quietOnGlass`: the usual grey is lost there. On a tint on glass even that is, so the words
  of a quiet `Choice` are ink.

| Shape | For |
| --- | --- |
| Capsule | every bar, button and choice that is one row high |
| `.panel`, 20 | glass taller than one row |
| `.item`, 12 | tiles, list rows, pictures |
| `.small`, 5 | keys and small marks |

Never put squarish corners on a one-row glass bar.

## Choosing and capturing

- **The screen stands still for a photo and for text.** The picture on the screen
  is the picture in the file. Only a clicked window is taken live and by itself,
  because something may cover it. Video and Scroll are live.
- **No mouse in a screenshot.** People press the shortcut while they move, so where the
  pointer was then means nothing. Who wants to show where to click puts a pointer there in
  the editor, exactly on the place (`PointerAnnotation`).
- **Nothing trails behind the mouse.** macOS moves its own pointer before any app can draw, so
  lines around it always came late. While choosing, Captura hides that one and paints the
  cross itself, in the same moment as its lines.
- **The light glides from one window to the next** (`SelectionFocus`). The side in front goes
  first and the other one follows, so people see where it came from. The dashes come when it
  rests. With less motion it is there at once.
- **The magnifier comes only with the arrow keys**, and the long crosshair lines
  leave while it is there. One thing replaces another.
- **Under 4 points is a shaking hand, not a move.**
- **Areas are whole pixels** (`AreaRules`); sizes are written with `AreaRules.label`.
- **One line of plain words in a bar at a time.** The scroll bar grows to the left,
  so Done never moves.
- **The microphone icon fills with the voice.** No separate meter.

## The zoom on clicks

- **Clicks bring it closer, the pointer leads it.** Only a click starts it. Then the
  view follows the pointer a little later and softly, as somebody with a camera would,
  and small movements of the hand do not move it (`ZoomCamera`).
- **It goes back when the pointer rests**, not in the middle of work. Every click, what
  somebody types and every mark is in the view. Where that is not possible it stays
  less close, or shows the whole picture.
- **One switch and one slider.** Zoom is lit or not; the arrow beside it says how close.
  1.75 times at first, and never so close that text gets soft. No speed, no list.
- **The window shows the result at once, the file follows** when somebody wants it or
  leaves. "Saving 40%" is on the film meanwhile. Copy never waits for the person: it
  is remembered and done when the file is ready.

## The person and the shortcuts in a video

- **The camera has a film of its own** (`VideoFace`, `FaceWriter`). The person is put on the
  video afterwards, so they can be moved, made larger or left out when the recording is over,
  and the zoom never makes them larger. The film goes with the entry in Recents.
- **On the screen just where the video has them** (`FaceBubble`): the round window can be
  dragged before and while it records. A corner stays a corner in every shape of video.
- **As in a mirror**, on the screen and in the video. That is how people know themselves.
- **The camera runs only while its switch is on and the bar or a recording is there.** When it
  is unplugged, the recording goes on, and the video has them until that moment.
- **Shortcuts are for reading** (`PressedKeys`): there at once, for two seconds of the video
  also where it is faster. The same one again is counted. They stand below in the middle, and
  above when the person is there. Only what is pressed in the recorded window or area
  belongs to the video (`KeyListener.isInVideo`), not an answer in another app beside it.
- **What the camera filmed is never thrown away because something else failed.** Without room
  on the disk the video is let out without the person, says so, and gets them later. At worst
  the film of the camera is a video of its own, beside the other one.
- **Their switches are in the editor only when there is something to show.**

## Changing a video

- **One screen, as for a picture** (`RecordingEditor`): the same tools in the same bar,
  and the line of the time above it. No player first, no Edit, no Done. The player of
  macOS is only there for a file that cannot be changed.
- **The view comes closer for the zoom**, and so do the marks: people can draw there.
  Pinching takes the view in the hand, playing gives it back.
- **One line for the time.** The knob is the moment shown. The lit piece says when the
  mark somebody works on is there, and its handles stand outside of it, so the knob
  never covers them. It has the color of the mark, because white is what stays of the
  video. Other marks are a thin line below, in their color. No layers, no numbers, no list.
  In a long video the line grows while somebody holds a handle, and only then it says
  how long the mark stays.
- **Trim is that line too, and so are cuts in the middle and faster parts.** All of the
  film is on it then. White frames are what stays: a cut is a gap between two of them, and
  a faster part says how much faster. The buttons are about the place where the knob is,
  and the lit one says what that part is now; the same button again takes it back. No
  selecting, no list, no second line. The knob stands beside a handle and never hides it,
  so the handles of a faster part are in it. A part that is cut out is dark on the picture, and
  playing there begins a little before it, because that is what people want to see.
- **Done is one step to undo**, however much was changed. While it is open, every step can
  be taken back by itself.
- **A video has its own clock** (`VideoTime`): marks and the film count in seconds of the
  film, the line, the zoom and the file in seconds of the video. So the zoom never hurries
  where the video does. Up to twice as fast a voice is heard at its own pitch; faster than
  that it is only noise, and there is no sound.
- **A new mark comes at the moment shown, for 4 seconds, and fades softly.** A cover is
  there all the time and never fades: hiding is safe without a thought.
- **Nobody waits for a video.** It is made while somebody edits, and only the pieces that
  changed are drawn again (`VideoPieces`). With the zoom switched on in Settings it is
  drawn some seconds behind the recording (`ZoomAhead`). The recording comes first: when
  the Mac is short of time, that stops.
- **Marks belong to the picture.** The zoom on clicks takes them along and never cuts
  one off. The crop comes first, and the zoom is planned inside of it.
- **Crop opens again** with the whole film and the present box. What is outside is kept.
- **What is open counts**, for pictures too. Copy and the red button take a box that
  nobody confirmed, a text that is being typed and ends that were pulled. Escape goes
  back one step.
- **A blur is coarser than on a picture**, because a page that moves under it shows a
  little more every moment.

## The editor

- **What people take hold of has one size on the screen**, however far away the picture is
  (`ResizeHandle.unit`). A dot that shrinks with a large picture cannot be found.
- **A drag draws, a click selects.** Only what is selected, and the small handles,
  can be dragged.
- **A picture that fits stays in the middle.** Only a larger one scrolls, and it stops
  when its edge is in sight (`ScrollRange`).
- **A letter draws, ⌘ with a letter does something.** The tools at the bottom are single
  letters, and C is the crop. Every key in the toolbar has ⌘, and its hint shows it. No exceptions.
- **A button is lit only when it can do something.** "Remove background" looks for people
  and things while the editor opens (`lookAhead`), so it knows, and then it is instant. It
  keeps all of them and offers "Choose which", instead of asking first. Esc goes back to that.
- **What should stay stands in the light** when somebody chooses, and the rest is dark.
- **The dot is about the chosen tool.** For covers it shows the blur sign or the
  solid color, and its popover starts with Blur.
- **A cover is a cover.** Whatever reads the picture reads
  `EditorCanvasView.coveredImage()`, never `image`. From the bottom: picture,
  translated text, covers (the strongest wins), the dark around spotlights, all other marks.
- **A spotlight and a magnifier are made of the picture.** All spotlights share one
  darkness (`SpotlightAnnotation.darken`), and the background behind a card stays as it is.
  A magnifier shows the covered picture, pixel by pixel (`detail(of:)`): made larger from the
  bare one, the edge of a cover would show a little of what is under it. A video has no
  magnifier, it has the zoom.
- **A pointer points.** Its tip is on the place of the click and stays there when it gets
  larger. It starts about as large as on the screen, in every picture: next to words and buttons
  that people know, any other size looks wrong. The edge of the picture cuts it off, as on
  a screen. It is put on other marks and does not select them, and it is black and white, as
  people know it.
- **A highlight can be seen on every page, and letters stay as they are.** On paper it takes
  light away. Where most of the page under it is dark, it gives light. Pictures (`isOnDark`)
  and videos (the `shade` shader) follow the same rule.
- **A background never puts a card behind a see-through picture.** Canvas and file
  are drawn by the same function (`paint`).
- **New marks fit the picture** (`EditorCanvasView.markScale`).
- **A picture held over the editor** shows the same dashed frame as everywhere, on
  the side where it will land.
- **A number always points.** Its circle never lies on the place that was clicked, also when
  the hand moved a little, or the picture is tiny.

## Apple Pencil

An iPad beside the Mac (Sidecar) sends its Pencil as a mouse that says how hard it presses, and
so does every drawing tablet (`PencilInput`). Fingers scroll and zoom, macOS does that.

- **The first touch draws.** Nobody has to choose the pen first. Who chose another tool in this
  window keeps it.
- **The chosen thickness is that of a hand that writes.** Harder is wider, softer is thinner, and
  the width is kept with the line (`PenAnnotation.widths`). A mouse draws as before.
- **Writing is never taken for a click.** For a second and a half after a line every touch is
  ink, also on other marks. Later a tap selects, as with the mouse.
- **Hold still at the end, and a rough shape becomes a clean one** (`DrawnShape`): a line, an
  arrow, a box, an ellipse. When in doubt it stays what was drawn.
- **The hand may lie on the glass.** While the Pencil draws, nothing else clicks, scrolls or zooms.
  Often the hand lands first: what it began is given up when the tip comes.
- **The eraser takes what is drawn, never what hides something.** Rubbing leaves covers,
  highlights and lights alone. A tap takes one mark, and a cover only where nothing is drawn. What goes is pale
  first and leaves when the Pencil is lifted, all of it in one step to undo. Its button is only
  there on a Mac that has seen a pen.
- **On a video the letters of a word stay together**: one frame, one time on the line. The zoom
  waits until nobody writes, or the picture would move under the pen.
- **Two taps and a squeeze do what macOS says** (System Settings), and nothing depends on them:
  everything is also in the bar.

## Promises

- **No picture leaves this Mac by itself.** Only editing with AI sends one, when somebody asks
  for a change (see above).
- **The untouched original never leaves the app.** Everything that hands out a
  picture uses `HistoryService.finished(_:)` or `exportURL(for:)`, and stops with a
  message when that is nil. An edit that the marks cannot store sets
  `AnnotationDocument.isIncomplete`.
- **Say what is true.** "No text found" only when there is none; "Could not read the
  text" when it failed. A message about waiting comes only after a second.
- **An error is never "nothing".** `try?` in front of something that people wait for
  needs its own words for the failure. macOS throws its text reader away on a nearly
  full disk, and then reading fails, or leaves out lines without a word. So the quick
  reading always comes first, the careful one runs in a helper (`TextHelper`), is
  compared with the quick one, and gets a second try with a new reader
  (`TextReader.carefully`).
- **Large pictures are read in bands** (`TextPage.bands`). In one go Vision finds
  nothing on a long page and says nothing.
- **News that somebody may miss** uses `HUD.show(..., untilSeen: true)`, and names a
  cause only when it is certain. It waits behind the lock screen.
- **What is covered cannot be found** (`RecentWords`). The words are read from the picture with
  its covers, and stay with its original. Every edit throws them away first.
- **Covered once, covered everywhere.** When the person leaves the editor window, the
  clipboard, the saved file and a picture kept on top get the covers too.
- **The video in the folder is what the window shows.** The untouched film, also of
  what was cut off, belongs to its entry in Recents and goes with it, and the
  Trash takes it away (`ZoomStore`). A file that was deleted or changed by somebody
  else is never brought back.
- **Until a cover, a crop or a cut is in the file, the file stays in the app.** Every way out asks
  `ZoomStore.isReady`: copy, drag, share, save, GIF, Finder. A copy waits, and
  after a failure the clipboard stays empty. Only when nothing but the person, the shortcuts or
  the zoom is missing the file goes out as it is (`isStuck`): that hides nothing. Quitting waits for it, and after a crash the
  next start goes on.
- **Of the keyboard only that somebody types**, never which keys, and only after a
  click while recording. With "Show shortcuts" switched on also which shortcuts, and keys
  that write nothing, such as Esc (`PressedKeys`). A letter alone is never kept, not even
  in the memory, and nothing is while a password is typed.
- **Any keys can be a shortcut, and one press starts one thing.** The field takes
  keys of macOS and other apps too (`KeyGrab`). A refusal says why, in the field.
- **When unsure, keep the line break** in copied text.
- **An update never takes away what people have.** `--only old` in the gallery
  checks a copy of a real Recents folder.
- **Less motion** (`Design.reducesMotion`): short fades only.

## Editing with AI

- **The person's own key, or nothing.** `PictureAI` is the only code that sends a picture
  anywhere. Without a key (`AIKey`) it cannot, and a sheet asks for one with where to
  get it and who is paid. The key is in the keychain, never in the settings or in an address.
- **Its button is only there with a key**, the first of the tools and in a group of its own.
  Without one, a key is added in Settings, and ⌘E asks for it, too.
- **One question: "What should change?"** No sliders, and no model: nobody knows if one is
  needed before somebody has looked at the picture. It is chosen in Settings.
- **Two examples say what it can do**, one that draws and one that edits the picture. A click
  writes one in the field. They are only there while it is empty, and once closed never again.
- **Every tool can be asked for with words** (`MarkWords.Kind`). A quick model of the service
  says which tools and on what (`PictureAI.steps`), for less than a cent, and Captura does it
  with its own tools (`MarkMaker`). A new tool in the editor also gets a word there: what is
  missing is replaced by the wrong one, as an underline once was by a highlight. Only what
  no tool can do is a new picture. Several tools in one sentence are one message and one Undo.
- **It only chooses.** It gets the picture with its covers, and the lines that Captura has
  read. `MarkPlaces` finds the empty side, the same for all, the edges of a button, where the
  letters stand, and a crop that cuts through nothing. It hears the kind, color and place of
  the marks that are there, never what a text on the picture says.
- **Words never switch something back.** ⌘U and ⌘F do that when pressed twice. "Remove the
  background" said twice does not bring it back.
- **One press, also for a new picture.** The box once came back to say the price, with the
  same words and the same button, and that looked like a mistake. Now the message says who does
  it and for how much, while it works, with a Cancel. The box comes back only when something
  was hidden or translated with the same words, which somebody has to check before a picture
  goes out, and when no model could read the words: an arrow must not become a paid picture.
- **A price from the first change on.** The list has a price per picture for Google, not for
  OpenAI, so the first one there is an estimate (`AIPrices.Use.usual`), and after that the last change counts.
  How much work a picture is, is always sent (`Model.quality`), or the price would be a guess.
- **Hiding is not a job for a service.** "Hide private details" and the blur tool do it on the
  Mac, without sending anything.
- **Not the model of macOS.** It was tried for the marks, and is too small for a full page: for
  an arrow on "each folder" it finds the word "Folder". Wrong marks are worse than none.
- **No model has its name in the code.** They come and go every few months. The list comes from
  the service, again each time somebody is about to see it (`AIKey.look`). "Automatic" is the
  newest of the usual kind, never a small, a quick or an expensive one. One that is gone is replaced
  and the message says so. A name can also be typed. What a model does not take (a shape, a
  size) is asked once more in the plainest way (`Frame.isPlain`), and that costs nothing.
- **It goes out covered, and without the marks.** Arrows and text stay here and stay marks. An open crop box counts, and nothing
  goes out while private details are still being looked for.
- **Only what changed comes in** (`PictureMerge`). A service paints everything again, a little
  softer. So the answer is laid on the picture exactly, and what looks the same keeps its
  own pixels. A digit that changed is less than that softness, so the text is read before and
  after, and a line with other words comes in as a whole.
- **What was paid for is never thrown away.** When nothing new is found, the message offers
  "Use it anyway".
- **The original stays.** A change is one step to undo, and the picture from before gets its
  own place in Recents ("... original"), which goes away again when the change is undone.
- **Waiting has a Cancel**, and people can go on drawing meanwhile. Cropping stops it, and the
  next message says so, whatever else it says (`EditorState.addition`).
- **A problem says whose it is and what to do**: a new key, credit, other words. It never says
  "Error".
- **Tests have their own service** (`AITests.Line`), so that no test can cost money.

## Type

- SF Pro everywhere, the name included. No second font and no wide letters.
- Semibold for the name, page titles and big numbers. 15 for group titles, 13
  for rows, 12 for help text, 11 at the smallest.

## Words

One name for one thing: Recents, screenshot (a picture Captura took), picture, cover
(blurred or solid), whole screen, "Move to the Trash". Menus use sentence case too.
Never "capture", "image" or "preferences" where people read it. Only the first button is
"Capture": it does more than screenshots.

People are adults. A line under a title stays only when the title alone would make
somebody choose wrong or lose something. No examples, no warnings about what is
clear anyway.

Short, everyday words. Say what happens for the person: "Copy text from the
screen", not "OCR". Sentence case. No middle dots or slogans.

**Every text is there in every language** (`Localizable.xcstrings`: English, Portuguese,
Spanish, French, German, Japanese, Chinese). The parts of the app take a
`LocalizedStringResource`, so a plain string does not compile; `.plain` is for names, prices
and sizes, and everything else is `String(localized:)`. `scripts/texts.py` says what is
missing. No sentence is put together from pieces, except a list of things. The words are
those of macOS in that language, and as short as the English ones: German is a third longer,
so a new row is looked at in German too (`Captura -AppleLanguages '(de)' --preview-gallery`).
What Captura compares or stores never depends on the language, and the search also knows the
English words.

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
