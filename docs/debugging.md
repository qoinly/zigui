# Debugging layout

zigui can tell you where everything landed. Two tools read the laid-out tree:

- **The overlay** draws an outline around every node, and can print each node's
  position and size on top of it. One screenshot then carries its own
  measurements.
- **The dump** writes one JSON line per node to the log, so you can check a
  layout as numbers instead of judging pixels.

Both exist only in Debug builds, or in a build made with `-Ddev_tools` (`iosApp` and
`androidApk` take `.dev_tools = true`; `zigui.app` reads `-Ddev_tools`). An iOS simulator build
is never Debug, so use `-Ddev_tools` there and set the toggle for the launch:
`SIMCTL_CHILD_ZIGUI_DEBUG=semantics xcrun simctl launch --console-pty <udid> <bundle id>`.
Otherwise a release build compiles them out completely.

## Turning it on

The tools are switched on while the app runs. No rebuild is needed.

```sh
# Android
adb shell setprop debug.zigui "boxes labels"

# Desktop
ZIGUI_DEBUG="boxes labels" ./zig-out/bin/app

# Windows (PowerShell)
$env:ZIGUI_DEBUG = "boxes labels"; .\zig-out\bin\app.exe
```

The value is a list of words:

| Word | Effect |
|---|---|
| `boxes` | outline every node, colored by depth |
| `labels` | print each node's `x,y wxh` on it, and its name if it has one |
| `dump` | write the layout of the next frame to the log, once |
| `input` | write it again after every click and key press |
| `all` | `boxes`, `labels`, and `dump` |
| `semantics` | collect the screen-reader tree even with no screen reader on, outline each element with its role and label, and write it to the log with lint warnings, once per change (again after each input with `input`); see [Screen readers](semantics.md) |
| `off` | turn everything off |

On Android the property is read every frame, so the overlay appears on the next
redraw. Touch the screen or scroll if the app is idle.

## Driving the app by label

With the tools in the build, a press script activates controls by their screen-reader label,
one every 1.5 s, the way VoiceOver's double tap does:

```sh
SIMCTL_CHILD_ZIGUI_PRESS="History|Settings" xcrun simctl launch --console-pty <udid> <bundle id>
adb shell setprop debug.zigui.press "History|Settings"   # Android, before launch
ZIGUI_PRESS="History|Settings" ./app                     # desktop
```

Each step logs `press "History": done` (or `not found` after 4 s, or `refused`). The script
builds the semantics tree only while it has a press to make: not while a `{type}` step hands over
to the type script, and not after its last press, so frames around it cost what they would
without it. With the `semantics` toggle on as well, the tree is also dumped 1 s after each step.
A `{hide}` step hides the app for 10 s as Cmd+H does, then shows it again (macOS; elsewhere it
logs `no hook here`), so a run can check what a hidden window still draws. A `{portrait}` or
`{landscape}` step turns the interface as the device would (iOS; elsewhere `no hook here`). An
iPad scene that shares the screen refuses it and logs `geometry refused` with UIKit's reason.

## Typing into the focused field

With the tools in the build, a type script types into whatever has keyboard focus, one key at a
time, through the platform's own text path: a focused native field edits through its editor (on
Android the hidden EditText, as the keyboard's commits do), a multi-line editor and the rest of
the UI get key events. On iOS a key goes through the calls the soft keyboard makes on whatever
holds it (the field's UITextField, or the view a multi-line editor types through); on macOS a
focused field gets it through its field editor and anything else as a key-down. It waits for
the press script to finish, so a press can focus the field first, then for
`ZIGUI_TYPE_WAIT_MS` (default 1000) before the first key. A `{type}` step in the press script
hands over early: typing starts there, and the presses after it run once the last key is typed
(`Orders|Pre-request script|{type}|Send` focuses an editor, types, then sends). A `{next}` in
the type script ends a part: typing stops there and goes on at the press script's next `{type}`
step, so one run can type, press and type again (`ZIGUI_PRESS="Password|{type}|Show
password|{type}"` with `ZIGUI_TYPE="abc{next}def"`). Two `{type}` steps in a row type two parts
one after the other. With no `{type}` step left to reach, the rest is never typed, and the log
says so:

```sh
ZIGUI_TYPE_WAIT_MS=5000 ZIGUI_TYPE='const id = dover.uu{enter}.v4();{enter}' ./app
adb shell "setprop debug.zigui.type 'dover.uu{enter}.v4();'"   # Android, before launch
SIMCTL_CHILD_ZIGUI_TYPE='...' xcrun simctl launch ...          # iOS
```

The text is typed as written, with `{enter}` `{tab}` `{backspace}` `{esc}` `{left}` `{right}`
`{up}` `{down}` for those keys and `{{` for a literal `{`; a newline types Enter. Keys are
`ZIGUI_TYPE_MS` apart (default 80, 10 to 5000), and on Android the same three settings are
the properties `debug.zigui.type`, `debug.zigui.type_ms` and `debug.zigui.type_wait_ms`
(a property holds at most 91 bytes); on iOS each one takes the `SIMCTL_CHILD_` prefix. A
script may be 256 bytes (91 in an Android property). A longer `ZIGUI_TYPE` or `ZIGUI_PRESS` is
not run at all, and then neither script is, since a cut script would do only its first steps;
the log says so once. The log
says `type: N bytes, a key every M ms` when it loads, `type: first key` when the first key goes
in and `type: done` at the end. On Windows the keys are put in the window's own message queue,
as the keyboard's are, so they arrive whether or not the window is in front; a Ctrl, Shift or
Alt held on the real keyboard meanwhile applies to them. The soft keyboard
has no arrow or Escape keys, so
on iOS those reach a focused field not at all and a multi-line editor as key events.

## Scrolling

With the tools in the build, a scroll script turns the wheel: `ZIGUI_SCROLL="x y dy count"`
puts the pointer at `x,y` (points, window coordinates) and sends one wheel step of `dy` points
each frame, `count` times, the way a trackpad delivers a steady scroll. A negative `dy` moves the
content up, toward its end. It starts 1 s after the press and type scripts are done, logs
`scroll: N steps of D pt at X,Y` with its first step and `scroll: done` at the end, and scrolls
nothing when the value is not four numbers or `count` is 0 or over 100000. On Android the
property is `debug.zigui.scroll`.

```sh
ZIGUI_PRESS="Send" ZIGUI_SCROLL="830 650 -20 450" ./app
```

## Window size

`ZIGUI_WINDOW_SIZE=1408x880` opens the first window at that size in points, so measured runs
all see the same window. Each side is 100 to 16384; any other value leaves the app's own size.
On Android the property is `debug.zigui.window_size`.

## Frame timing

With the tools in the build, `ZIGUI_FRAME_STATS=1` (`debug.zigui.frame_stats` on Android) times
every frame the window draws, and logs a summary of each figure:

```text
frames: 300 frames over 4.81 s
frames: build n 300 min 0.412 p50 0.620 p95 0.951 p99 1.204 max 2.101
frames: wait n 300 min 0.040 p50 0.061 p95 3.512 p99 4.002 max 8.725
frames: draw n 300 min 0.130 p50 0.244 p95 0.410 p99 0.502 max 0.611
frames: interval n 299 min 7.902 p50 8.333 p95 8.710 p99 16.664 max 16.701
frames: key to present n 40 min 19.602 p50 20.110 p95 28.401 p99 28.903 max 29.011
frames: atlas glyphs 1024 px 412 tiles, color 1024 px 3 tiles, 0 rebuilt
```

| Figure | What it covers, in ms |
|---|---|
| `build` | the views building their trees, layout, and the kit recording quads and glyphs |
| `wait` | the backend waiting for a free drawable before it can encode (Metal only; 0 elsewhere) |
| `draw` | encoding the frame and submitting it to the GPU, on the CPU |
| `interval` | from one frame's start to the next's, within a burst |
| `key to present` | from a key reaching the UI to the first later frame on screen (Metal only) |

The `atlas` line is the glyph and color atlases of the window drawn last (rendering.md): the
side of each and the tiles it holds, then how many frames were dropped for an atlas rebuild, in
any window, since the summary before. Two summaries with the same tile counts and no rebuild
cover frames that rasterised nothing new into them.

`key to present` ends at the frame's `presentedTime` as Metal reports it. A summary comes every
300 frames, at a normal exit on macOS and Linux, and for a burst of at least 10 frames once the
next frame starts half a second or more after it (so the burst's summary waits for that frame).
A gap of half a second or more is idle time, not an interval. A frame dropped because the glyph
atlas was rebuilt under it (rendering.md) is not timed; the frame recorded in its place is. The
value is a list of words: a number from 10 to 4096 sets how many frames a summary covers, and
`each` also logs a line per frame
(`frame: at 4.0503 s build 0.620 wait 0.061 draw 0.244 ms`), per timed key
(`key: 20.110 ms to present`), and, at the first tick 2 s or more after the last such line, how
many paint-loop ticks came in between, drawn or not (`ticks: 4 in 12.0 s`), for slicing a run by
hand:

```sh
ZIGUI_FRAME_STATS="4096 each" ./app 2> frames.txt
```

Keys are timed only when the UI handles them, not when a native text field takes them (its
text is drawn by the platform, not by the frame). Only the first key since the last one seen on
screen is timed; a later key that arrives meanwhile shows in the same frame or after it, and the
summary counts it as not timed. A frame the compositor reports as never shown does not close a
key: the next frame that is shown does. A key from the type script arrives at the start of a
frame; a real key arrives between frames and waits up to one refresh more for the next one.

The figures are CPU time on the UI thread. They leave out the GPU's own time and the
compositor's, which only `key to present` includes. With the tools out of the build none of this
is compiled; with them in and the variable unset, a frame pays one flag test.

## Reading a dump

A dump covers every region of one frame: the titlebar if the app draws one, the
body, and then the overlay and the hud if they are showing. Each region starts
with a header line, followed by one line per node in draw order (a parent before
its children).

```text
layout dump begin: 18 nodes in the region at 0.0,0.0 392.7x850.9
{"d":8,"k":"box","n":"response_fab","x":337.7,"y":722.9,"w":34.0,"h":34.0,"t":""}
{"d":5,"k":"box","n":"send_fab","x":332.7,"y":766.9,"w":44.0,"h":44.0,"t":""}
```

| Field | Meaning |
|---|---|
| `d` | depth in the tree, 0 for the region's root |
| `k` | `box` (a container), `text`, or `leaf` (a kit widget or custom drawing) |
| `n` | the node's `name`, empty if it has none |
| `x`, `y` | the top left corner, in window coordinates |
| `w`, `h` | the size |
| `t` | the text of a text node, cut to 48 characters |

Every value is in points (dp on Android), the same unit you write in `width`,
`pad`, and the other options. A screenshot is in physical pixels, so divide its
measurements by the display scale before comparing them with a dump. Positions
are where the node is drawn, after any scroll offset.

To get it:

```sh
# Android: arm it, make the app draw one frame, then read the log
adb logcat -c
adb shell setprop debug.zigui off
adb shell setprop debug.zigui dump
adb shell input swipe 500 1500 500 1400 100
adb logcat -d | grep zigui_dbg

# Desktop: the dump goes to stderr, one line per node after "zigui_dbg"
ZIGUI_DEBUG=dump ./zig-out/bin/app 2> layout.txt
grep zigui_dbg layout.txt
```

A dump fires once each time the value changes. To take another one, set the
value to something else first, as the `off` line above does.

On desktop the value comes from the environment, so it never changes while the
app runs. Add `input` to get a fresh dump after each click or key press. That
lets you click a control, for example with a synthetic click, and then read the
layout it led to:

```sh
ZIGUI_DEBUG="dump input" ./zig-out/bin/app 2> layout.txt
```

## Naming nodes

Most boxes in a dump look alike. Give the ones you care about a `name` so you
can find them:

```zig
zigui.col(.{ .name = "send_button", .width = 44, .height = 44 }, &.{ ... })
```

The name has no effect on layout or drawing, so it is fine to leave it in.

## Checking a layout with a dump

Questions like these are faster to answer from a dump than from a screenshot:

- **Are two buttons the same width?** Compare their `w`.
- **Are they centered on the same line?** Compare `x + w / 2`.
- **Is the gap right?** Take the second node's `y` minus the first node's
  `y + h`.
- **Does a title line up with the content below it?** Compare the `x` of the
  title's text node with the `x` of the box under it.

A dump shows where a box is, not what it looks like. Colors, corner radius, and
whether text is clipped still need a screenshot, and so does the ink of a glyph,
which sits slightly inside its text box.

## Testing layout without a window

`zigui.testing.Layout` lays out a tree inside a unit test, with no window, GPU,
or fonts. Build the tree with the normal builders between `begin` and `layout`,
then look the boxes up by name:

```zig
const zigui = @import("zigui");

test "the two actions split the row" {
    var t = zigui.testing.Layout.init(std.testing.allocator, 400, 100);
    defer t.deinit();
    t.begin(null); // or a pointer to your state, if the view needs it
    const root = zigui.row(.{ .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .name = "cancel", .grow = 1, .basis = 0 }, &.{}),
        zigui.col(.{ .name = "save", .grow = 1, .basis = 0 }, &.{}),
    });
    try t.layout(root);
    try std.testing.expectEqual((try t.get("cancel")).w, (try t.get("save")).w);
}
```

`get` fails the test with the missing name when no node has it. `find` returns
null instead. Every node is also in `t.rects`, in draw order.

What it does not do:

- Text is measured with a fixed width per character, not a real font. Boxes
  around text get a plausible size, so test the boxes, not the exact text width.
- Kit components are not measured. They only take the size the layout gives
  them, so put your assertions on the boxes around them.
- Scroll offsets are ignored. Positions are where nodes sit before scrolling.

## Limits

- Kit widgets are drawn as a single `leaf`, so a dump shows their outer box but
  not the parts inside them.
- A region records up to 8192 nodes. Anything past that is left out of the
  overlay and the dump.
