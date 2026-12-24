# Rendering

zigui has no retained widget tree. Every frame you build a fresh `*Node` tree
from your state; zigui lays it out, draws it on the GPU, and throws the tree
away. The UI is always a pure function of your state: mutate state in a
callback, and the next frame's tree reflects it.

## The frame model

```zig
fn body(f: *zigui.Frame, app: *App) *zigui.Node {
    return zigui.col(.{ .pad = .xl, .gap = .lg }, &.{
        zigui.text("Count", .{ .size = 24, .weight = .semi_bold }),
        zigui.button("Add", .{ .on_click = zigui.on(App, inc) }),
    });
}

fn inc(app: *App) void { app.count += 1; }
```

- `body(frame, state) -> *Node` returns the whole body for that frame.
- Builders (`col`, `text`, `button`, ...) take no allocator, theme, or context.
  The frame supplies all three; you pass options and children.
- The tree is built into a per-frame arena that resets after the draw. Never
  retain a `*Node` or a `*Frame` past the call; both die with the frame.
- A `Node` holds the fields most nodes use. The rest (drag and long-press
  handlers, `rect_out`, `name`, `hover_id`, shadow, corner radii, scroll, slide,
  frost, layer, font family) sit in a `NodeExtra` allocated with the node only
  when one is set; read them with `node.ext()`, which never returns null.

There is no diff and no reconciliation. Rebuilding is the update. Identity for
stateful widgets is the state pointer you keep in your own struct (see
[Kit](kit/overview.md)), not a tree position, so reorder freely.

## The Frame

Each view fn receives a `*Frame`. Read it for layout; do not store it.

| Field | Type | Meaning |
| --- | --- | --- |
| `size` | `SizeF` | full window size |
| `body` | `BoundsF` | content rect below the title band |
| `titlebar` | `BoundsF` | title band content rect (past the traffic lights) |
| `theme` | `*const Theme` | active theme |
| `arena` | `std.mem.Allocator` | the per-frame arena |
| `time` | `f64` | monotonic seconds, for time-based animation |
| `window_controls` | `Insets` | the corner an iPad window's system controls take beyond `body` |

## The pass pipeline

For each region `render_at` runs three passes over the tree; shaping happens inside the
walk that registers the tree with the layout engine:

1. **Shape / measure**: as each node is registered with the layout engine, text
   resolves its font and registers the measure hook that layout sizes it through,
   and a kit leaf pins its measured extent (a measured 0 on an axis means "fill
   this axis" and stays auto for stretch). `layout_rects` registers without a
   builder, so text keeps approximate metrics and leaves aren't measured.
2. **Layout**: the flex engine computes bounds for the whole tree against the
   region rect. Within one pass a node is measured once per distinct proposal: the
   engine keeps each measurement, so nested rows and columns do not re-measure their
   text at every level. When a region's styles, tree, text (its string, font, size and
   scale) and rect all equal last frame's, compared in full rather than by hash, the pass
   is skipped and last frame's bounds stand: a hover or a caret blink re-lays out nothing.
   A custom engine caller passes what a measure reads with `add_measured_node`, as byte
   parts (the count and each length are kept, so parts never run together); a node added
   with `add_node_with_measure` keeps its region laid out every frame. `set_ligatures`
   counts as a text input too, so switching it lays the text out again (call it on the
   UI thread). Text also keeps its one-line size from frame to frame while those inputs
   hold: when the width changes (a resize) and a text still has room for its line, its
   size comes from that instead of a new measure. A custom measure that likewise stops
   changing at its max-content width can opt in with `add_width_bounded_node`.
3. **Draw**: walk top-down (parent before child, so z-order is correct),
   emitting quads, text, and sprites, and registering click hitboxes.

Shaping is cached per string, size and font, under an 8 MiB budget that counts the lines
and every slot of the cache's map (`SHAPE_CACHE_BYTES`, about three times what a 3,000-row
table needs): a string not read
for 120 frames is dropped first, then any the frame has not read, and a frame that alone
fills the budget shapes the rest without keeping them.

You never call the passes. `app.run` drives them every frame. The escape hatches
`zigui.render_tree` / `zigui.render_tree_at` exist for code that drives the
backend by hand, but app code does not touch them.

## Regions and render order

A window has up to four regions, each its own view fn. `app.run` takes them as a
`Views` struct:

```zig
try app.run(&state, .{
    .body = App.view,        // required
    .titlebar = titlebar.view,
    .overlay = overlay.view,
    .hud = hud.view,
});
```

| Region | Fn signature | Default | Role |
| --- | --- | --- | --- |
| `body` | `fn (*Frame, State) *Node` | required | main content, laid out in the body rect |
| `titlebar` | `fn (*Frame, State) *Node` | `null` | fills the title band (past the traffic lights) |
| `overlay` | `fn (*Frame, State) ?*Node` | `null` | modal/anchored layer; `null` = nothing floating |
| `hud` | `fn (*Frame, State) ?*Node` | `null` | non-modal top layer (toasts, tooltips) |

Build and draw order per frame: the overlay is built first to decide modality,
then titlebar, then body, then the overlay is drawn, then the hud last.

- **overlay** is modal. A non-null overlay covers the body and makes it inert:
  the body keeps rendering but stops taking hover/clicks. Use it for dialogs,
  open dropdowns (`select_overlay`, `menu_overlay`), popovers, and the modal
  `sheet`. Return `null` when nothing is up so the body stays live.
- **hud** is non-modal and drawn last over everything. It never blocks body
  hover, since a tooltip needs its trigger to stay hovered to remain visible. Use it
  for `toasts` and `tooltip_overlay`.

Anchored overlays attach to a body widget through its laid-out rect. Give the
trigger a `rect_out` to capture its on-screen rect, then point the overlay's
`trigger` at the same `[4]f32`:

```zig
// body: capture the trigger rect
zigui.button("Open menu", .{ .on_click = zigui.on(App, on_open), .rect_out = &app.menu.rect });

// overlay: anchor to it
zigui.menu_overlay(.{ .items = &items, .state = &app.menu.state, .trigger = &app.menu.rect, ... });
```

## Where builders can run

Builders (`col`, `text`, `button`, ...), `zigui.animate()`, and
`zigui.request_redraw_after()` read the frame that is currently being built. They
only work inside a view function, while zigui is calling it. A callback such as
`on_click` or `on_drag` runs between frames, so calling any of them there panics
with `a builder was called outside render()`.

In a callback, change your state and return. The next frame's view reads that
state, and if something needs to keep moving, the view calls `animate()`:

```zig
fn on_release(app: *App) void {
    app.sheet_target = .open; // not zigui.animate()
}

fn view(f: *zigui.Frame, app: *App) *zigui.Node {
    if (app.sheet_pos != app.sheet_target) zigui.animate();
    ...
}
```

## Keeping the loop ticking

The paint loop idles after a frame with no input. Anything that animates from
the clock (a spinner, a toast countdown, an easing transition) must keep the
loop awake by calling `zigui.animate()` from the view while the animation is
live:

```zig
zigui.animate(); // keep the loading spinners advancing
```

Something that moves across the screen (a slide, a fade between pages) calls
`zigui.animate_motion()` instead. It keeps the loop awake the same way, and on Android it
also asks the panel for 120 Hz while it lasts, as zigui's own sheets, page transitions, tab
pill and scrolls do. A spinner, a progress bar or a countdown stays with `animate()`, so
waiting on something never holds the panel at its top rate.

While the window is hidden or fully covered (macOS), an animation steps four times a
second instead of every vsync: nothing it draws can be seen, and a view that polls a
result through its spinner still lands it. Work that finishes on another thread should
call `background.nudge` (a `background` job does it for you) so its result lands at once.

A pointer move or click already triggers a redraw, so input-driven feedback
(hover fills, chart tooltips) needs no `animate()`. Drive time-based motion off
`f.time` and call `animate()` only while the motion is in flight:

```zig
if (s.t != target) zigui.animate(); // tick only while sliding
```

For a *slow* periodic refresh (a clock that reads once a second, a meter that
re-polls), `animate()` (which redraws every vsync) is wasteful. Call
`zigui.request_redraw_after(seconds)` to schedule a single redraw that far out
and re-arm it each frame; the loop parks in between. Pair it with
`zigui.window_occluded()` to stop re-arming while the window is hidden.

```zig
zigui.request_redraw_after(1.0); // wake once a second to re-read the clock
```

A scheduled redraw that records the same picture as the one on screen is not sent
to the GPU: the view is built, compared and dropped. Nothing else must have asked
for that frame (input, a resize, a redraw request), and the frame must not animate
or hold a `frame` surface (an `image()` draws as one). An idle GPU lets the driver
release the memory it keeps for frames, so a meter re-read every second should
change what it shows only when the value moves by a visible step.

While the loop parks it still wakes at the idle interval (250 ms by default), so
state your own threads change is picked up within it. `zigui.set_idle_poll` turns
the parking off or sets that interval. On X11, Wayland, Windows and on every display-link
platform (macOS, iOS, Android) an idle window takes only those wakeups: the window's
display link stops and restarts on input, keyboard or inset movement, a redraw
request, a finished `background` job, a resize, a scheduled redraw or the idle
interval. A focused multi-line editor adds two wakeups a second, at its caret's blink
edges, and so does a single-line field on Android, Linux and Windows. On macOS and iOS
the system draws a field's caret, so a focused field adds one wakeup a second on macOS
and two on iOS, as a backstop. Each edit, paste or caret move asks for its own frame,
so typing never waits on them. While the window is hidden or fully covered, none of
these wakeups is scheduled and, on macOS, the idle interval is skipped too: a hidden
window with nothing scheduled ticks only for a redraw request, input or a finished
`background` job (`background.nudge` raises one by hand), and redraws when it shows
again. State your own threads change while it is hidden is read then.

On Metal, a frame the compositor reports as never shown (it can drop the first ones
after a quiet spell) asks for another frame, up to 15 in a row until one shows, so the
last change does not stay off screen until the next input. A hidden window does not
retry, and once a window has no retries left its dropped frames wake nothing.

## The glyph atlas

Glyphs and icons are rasterised once and kept as tiles in an atlas texture, one for
one-byte coverage and one for colour (emoji, app icons). When a tile finds no room, the
frame that asked for it is not shown: the atlas drops every tile and doubles, up to its
largest size, and the frame is recorded again, rasterising what it draws as the first
frame of a run does. At its largest size the atlas is cleared instead of grown. Nothing
is rasterised or allocated for it in the frames between. A glyph with no ink (a space)
takes no tile: once its rasteriser has said so it is not asked for again until the
atlas is rebuilt.

| Platform | Coverage atlas | Colour atlas |
|---|---|---|
| Linux, Android, Windows | 1024, 2048, 4096 a side (1, 4, 16 MiB) | 1024, 2048 (4, 16 MiB) |
| macOS, iOS | 2048, 4096 (4, 16 MiB) | 2048 (16 MiB): only ever cleared |

On Vulkan the largest size is also held to the device's largest 2D image, and on every
platform a size the device cannot make leaves the atlas at the size before it for good.
While no texture can be made at all, frames go out without glyphs; the next eight
frames are drawn to try again, then the next one input brings.

A frame that needs more tiles than the largest atlas holds is shown with the ones that
did not fit missing. After a rebuild that left the next frame still short, further
clears wait 120 frames while frames stay short, so that such a picture, scrolled, is
not rasterised whole at every step. Two limits follow, both bounded and both far from
what an app's screens ask for:

- Inside that wait, a picture that changed but still asks for at least half the tiles
  held is shown with its new glyphs missing until the wait ends; a still window keeps
  drawing until then. The wait is counted in frames, two seconds at sixty a second: a
  glyph the atlas refused is not rasterised again until the atlas has room, so a frame
  with glyphs missing costs what a whole one does. Each atlas remembers up to 4096 refused
  glyphs; past that, the rest are rasterised again at every frame, and such a frame costs
  what it did before the wait. A picture that asks for less than half is taken for
  another one and gets its clear at once.
- Two pictures shown in turn, each filling over half of the largest atlas and sharing
  under half their tiles, clear the atlas at every switch.

The log names each rebuild, and says once, from the first short frame until a whole
frame is shown again, why frames go out short. The frame timing summary (debugging.md)
says what the atlases hold:

```text
atlas full: the glyph atlas dropped 657 tiles, now 2048 px, frame drawn again
a frame needs more glyphs than the largest atlas holds: some are not drawn
the atlas holds an earlier picture's tiles and clears within 120 frames: some glyphs wait
```

A warm pass (below) asks for tiles like any other content. When it is the warm pass
that finds no room, the atlas is rebuilt all the same: the frame is recorded again
without it, and what it had warmed is gone unless the view warms again.

## Warming a view before it shows

The first frame that shows a new view pays for everything it uses for the first time:
fonts at new sizes and weights, shaped lines, glyphs uploaded to the atlas, and pools
that grow to fit a bigger tree. For a view that opens on a keystroke, such as a command
palette, that can be the slowest frame of the session. `zigui.warm(root, size)` lays out
and records a tree in a pass that is then thrown away: nothing of it is drawn, hit or
read by a screen reader, keys and the wheel do not reach it, and the frame's flags are
put back after it, but what it cost to make stays paid. Give it plain content (text,
boxes, icons, lists): an input, a modal or a frosted bar does more than record, such as
showing a native field, and the pass cannot take that back. Give its nodes ids the
visible UI does not use: per-node state the pass creates, such as hover and appear
animations or drag callbacks, is not undone, and raw mouse and touch input is not held
back from it. Call it from a view while the app is idle, one tree per frame:

```zig
if (!app.palette_warmed and f.time > 0.25) {
    app.palette_warmed = true;
    zigui.warm(palette_rows(f, app), .{ .width = 720, .height = 460 });
}
```

## Batching (why overlays mask glyphs)

Draw output is batched: all quads draw together, all text draws together, as
separate GPU passes. Within a region this is invisible. Across the body/overlay
split it has one consequence: a region's quads do not occlude an
earlier region's text per-node. That is why a modal overlay scrims and
frosts the whole backdrop (one covering layer) instead of relying on its own
boxes to hide the body's glyphs underneath.

A floating panel of your own can start a z-order layer instead: give its outermost
box (the scrim, or the panel when it has none) `.layer = true`. The renderer cuts
the batches there, so that box and everything drawn after it cover all the text
drawn before it. Each layer costs one more batch, and a frame holds up to 8; past
that a mark is dropped and earlier text may show through again.

## See also

- [App & window](app-window.md): `App.init`, `App.run`, the `Views` struct.
- [Layout](layout.md): the flex/grid engine the layout pass runs.
- [Kit](kit/overview.md): components as `*Node` leaves, callbacks, state.
