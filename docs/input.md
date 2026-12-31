# Input

Most input (clicks, typing, scroll, drag) drives the widgets for you. This page
covers the frame-level input you read directly: raw capture under a *grab*,
app-wide keyboard shortcuts, OS file drops, a hover query, draggable nodes, and
the text-field completion seams.

## Scrolling

A `scroll` box takes the wheel and the trackpad while the pointer is over it, and a
finger's drag on touch screens. A horizontal one (`.axis = .horizontal`) takes the
horizontal deltas:

- a trackpad's sideways swipe, and a tilt wheel (X11 buttons 6 and 7, Windows
  `WM_MOUSEHWHEEL`);
- the vertical wheel with Shift held, on X11, Wayland and Windows (macOS turns
  Shift+wheel into a horizontal delta itself).

On touch, a drag locks to one axis once it leaves the tap slop, so a horizontal
strip inside a vertical list moves one or the other, never both. It locks across
when it sets off over a horizontal scroll more across than down, or anywhere when
it is clearly sideways (more than twice as far across as down); otherwise it locks
down, so a vertical list follows a thumb that starts out at a slant. On iOS a flick
coasts and the ends rubber-band on both axes.

On Android a release flings the way Android's own lists do (`src/fling.zig`): the velocity
is fitted over the last 100 ms of the drag, every sample Android batched included, as its
VelocityTracker does, and the scroll coasts along OverScroller's spline from that velocity
(50 to 8000 dp/s) until it runs out or reaches the content's end. The frame loop stays awake
for the coast and sleeps once it ends. A press on the coasting scroll stops it, and that press
clicks nothing and long-presses nothing; a press anywhere else (a toolbar button) clicks as
usual and the coast runs on. One release flings one scroll: the innermost one it dragged.
From Android 12 (API 31) an end stretches the way EdgeEffect's does: a drag past it
stretches the content away from that end, the drag back unwinds the stretch before the
content moves, and letting go or a coast running into the end springs it back. Before
Android 12 the end is a plain stop. While a finger scrolls, a
coast runs, an end springs back or anything else moves on screen (a sheet, a page transition,
the tab pill: see `animate_motion` in rendering.md), the surface asks for 120 Hz
(ANativeWindow_setFrameRate, Android 11 and later), which a 120 Hz panel then runs at, and
withdraws the vote on the frame the motion ends. A spinner or a progress bar does not ask.

## Grab

While a window is *grabbed*, zigui hides the cursor and reports raw input
(relative motion, physical key scancodes, buttons, wheel) instead of sending it to
the UI. A remote-control loop forwards this over a wire; a game uses it for
mouselook. You get the raw events; what you send and how is up to you. No special
permission is needed. See `examples/input_demo.zig`.

> This raw-capture path is for desktop pointer + keyboard. On Android and iOS, touch
> drives the widgets directly (taps, drags, scroll) and the soft keyboard feeds text
> through the platform editor; there is no `grab`. See [docs/android.md](android.md),
> [docs/ios.md](ios.md).

```zig
zigui.grab(true);            // hide the cursor and capture raw input
defer zigui.grab(false);
```

| Fn | What it does |
|---|---|
| `grab(enable)` | start or stop capture |
| `grabbed()` | whether capture is on |
| `input_events()` | the raw events since the last frame (`[]const InputEvent`) |

Escape ends the grab (the key is swallowed, not reported), and so does losing
focus, so the cursor never gets stuck off-screen.

## Reading events

Drain `input_events()` each frame while grabbed:

```zig
for (zigui.input_events()) |ev| switch (ev) {
    .motion => |m| send_motion(m.dx, m.dy),
    .key => |k| send_key(k.scancode, k.down, k.repeat, k.mods),
    .button => |b| send_button(b.button, b.down),
    .wheel => |w| send_wheel(w.dx, w.dy),
};
```

| `InputEvent` arm | Fields |
|---|---|
| `motion` | `dx`, `dy`: a delta, not a position |
| `key` | `scancode: u16`, `down: bool`, `repeat: bool`, `mods: Mods` |
| `button` | `button: Button`, `down: bool`, `mods: Mods` |
| `wheel` | `dx`, `dy` |

`Button` is `left` \| `right` \| `middle` \| `other`. Scancodes are physical, so
they don't depend on the keyboard layout; the far end maps them to its own.

`Mods` is a packed `u16` that keeps left and right modifiers apart, since a remote
needs to know which Shift or Control went down:

```
left_shift right_shift  left_control right_control
left_option right_option  left_command right_command  caps_lock
```

## Keyboard shortcuts

Outside a grab, read app-level key presses with the cursor free:

```zig
if (zigui.shortcut(.{ .ch = 's', .mods = .{ .cmd = true } })) save(app);
if (zigui.shortcut(.{ .code = .escape })) close_panel(app);
```

`shortcut(chord)` is true in the frame the chord was pressed. The modifiers must match
exactly, and a letter counts in either case. Ask in every frame the shortcut is on: in a web
page, the browser is kept from acting on the chords asked for in the last frame (Ctrl+P
prints otherwise). Some never reach a web app: paste (V), reload (R), the address bar (L),
zoom (`+` `-` `=` `0`), the developer tools (Ctrl+Shift+I, J, C and U) and switching tabs.

On Windows and Linux, Ctrl is `.cmd` and `.ctrl` is always false, so a chord with `.ctrl` never
fires there. On Android a hardware key arrives only while a `textarea` or `code_input` has the
keyboard, and only typed letters and the keys that edit do: Escape and a letter with Ctrl or Alt
never fire, and Ctrl is `.ctrl`, not `.cmd`.

`key_presses()` gives every key instead:

```zig
for (zigui.key_presses()) |k| {
    if (k.code == .char and k.mods.cmd) run_command(app, k.ch);
}
```

`key_presses()` returns this frame's `[]const KeyEvent`. It is the shortcut path;
a focused text field still gets its own typing. (`input_events()` only fills under
`grab()`.)

| `KeyEvent` field | Type | Meaning |
|---|---|---|
| `code` | `KeyCode` | `.char`, or a named key |
| `ch` | `u21` | the codepoint, when `code == .char` |
| `mods` | `KeyMods` | `cmd`, `shift`, `alt`, `ctrl` (semantic, not left/right) |

`KeyCode` is `char`, `left`, `right`, `up`, `down`, `backspace`, `delete_fwd`,
`enter`, `tab`, `escape`, `home`, `end`, `page_up`, `page_down`: logical keys,
unlike the physical `scancode` on the grab path.

On macOS and Linux, typing into a focused text area passes through the input method first. Text
it composes goes straight into the area and doesn't show up here; a single character it sends
with nothing being composed does.

On macOS, Option types its own character (Option+B gives U+222B, not `b`), Ctrl+Cmd+Space opens
the emoji picker, and a held letter repeats, with no accent menu. A chord with Cmd, or with Ctrl
outside a composition, keeps its plain character. A Cmd key, a press, a menu or a focus change
first puts the text being composed into the area. On Linux the input method decides whether to
keep it.

## File drop

Files dragged from the OS file manager onto the window land here (macOS, Windows,
and X11 XDND):

```zig
if (zigui.dropped_files()) |drop| {
    for (drop.paths) |path| open(app, path);
}
```

`FileDrop` is `{ paths: []const []const u8, x: f32, y: f32 }`: decoded absolute
paths (valid this frame only) and the window-space drop point.

## Hover query

`rect_hovered(rect)` asks whether the pointer is over a rect this frame, a
build-time query for gating a hover popover or HUD without a callback. Pass a
node's `rect_out` from the last frame; it respects overlay hover-blocking.

```zig
if (zigui.rect_hovered(app.row_rect)) show_preview(app);
```

## Dragging nodes

Any box is draggable: set `on_drag` / `on_drag_end` on its config (see
[Layout](layout.md)). The handler gets a window-space `(x, y)`; a drag supersedes
`on_click`, so treat a no-movement release in `on_drag_end` as a plain click. On touch,
`yield_vertical` lets a vertical flick that starts on the box scroll the list under it
instead, with `on_drag_cancel` telling the box to undo what the press began. As in UIKit,
only a flick in the first 0.15s goes to the scroll; after that the box keeps the touch. For
a ready-made divider between panes, reach for `zigui.resize_handle` (see
[kit/containers](kit/containers.md)).

## Text-field completion

A focused single-line field (`text_input`) can drive an inline completion popup
(a `{{var}}` menu, an autocomplete). The field owns typing; these seams let app UI
read around the caret and inject an accepted completion. Overlay backends (Linux)
report the caret; native-painted fields (macOS / Windows) fill what their native
editor supports.

| Fn | What it does |
|---|---|
| `text_field_caret()` | focused field's caret byte offset (`0` on the phones) |
| `text_field_reach_caret(id, caret)` | the next time field `id` is reached, its caret is at byte `caret` instead of its whole text selected. A reach is the field taking the keyboard from nothing or from another field, not a masking flip. The request ends when any field is reached or a few frames pass (desktop; nothing on the phones) |
| `text_field_value(buf)` | copy the focused field's live value into `buf` (empty when none) |
| `text_field_special()` | the special key (`?FieldKey`) the field saw but did not act on |
| `set_field_intercept(active)` | while active, the field forwards Up/Down as `text_field_special` so a popup drives its selection |
| `text_field_replace(a, b, bytes)` | replace bytes `[a, b)` of the field (accept a completion); the caret lands after |

`FieldKey` is `enum { enter, shift_enter, escape, up, down, tab, shift_tab, dismiss }`. Enter with
the primary modifier is not one of them on Windows or Linux: Ctrl+Enter in a field arrives as a key
press (`.enter` with `mods.cmd`), as it does with no field focused, so an app's "send" shortcut
works from any field. Other Ctrl chords a field has no use for arrive the same way; the field
keeps select all, copy, cut, paste, undo (Ctrl+Z) and redo (Ctrl+Y or Ctrl+Shift+Z). With Shift
or Alt the others are the app's, in a `textarea` too, so an app can bind Ctrl+Shift+C; compare
`ch` in both cases, as with Shift it is `C` on some platforms and `c` on others. On Linux a
run of typing or of deletions at one spot undoes in one step. On iOS and
Android the field reports the keyboard's Return as `.enter` (the keyboard stays up; the app
decides what Return does); Android's field is single-line, so Return never types a line
break. Android also reports `.dismiss` when the user puts the keyboard away (Back) while a
single-line field holds it, so the app can drop its focus and leave no caret behind; a
`textarea` keeps its focus and a tap raises the keyboard again. On Android and iOS a focused
`textarea` under the soft keyboard counts only its rows above the keyboard as shown: it keeps
the caret a line clear of the keyboard's top as the keyboard opens, moves or resizes and as
the caret moves, and scrolls on past its end until the last line clears it. With a hardware
keyboard, an Android
single-line field reports Tab and Shift+Tab as `.tab` and `.shift_tab` too, and a
`textarea` still types them. On Linux, macOS and Windows the
field reports Enter, Shift+Enter, Escape, Tab and Shift+Tab always, and Up and Down while
intercepting. A one-line field does nothing with Tab itself: the app moves its focus on to the
next field, or picks from an open popup. `text_field_replace` works on
Linux, macOS, Windows and Android. Open the popup
when the text before the caret matches a trigger, call `set_field_intercept(true)`,
route `text_field_special()` to its selection, commit with `text_field_replace`,
and turn intercept off when it closes. The multiline `textarea` has its own
`Completion` / `Snippet` hooks; see [kit/inputs](kit/inputs.md).
