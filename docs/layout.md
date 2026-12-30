# Layout

Build structure with `col`, `row`, `grid`, and `grid_cols`; leaves are `text`,
`spacer`, and kit components. Everything returns `*zigui.Node` and nests freely.
The facade reads the per-frame context, so the builders take no allocator, theme,
or paint: just config and children.

## Containers

```zig
zigui.col(.{ .gap = .md, .pad = .lg }, &.{ a, b, c })  // vertical stack
zigui.row(.{ .gap = .sm }, &.{ a, b, c })              // horizontal stack
zigui.grid(.{ .gap = .sm }, &.{ ... })                 // greedy wrap row
```

`col` and `row` are flex containers; `grid` is a `row` with `wrap = true`. Each
takes a `Config` and a slice of children.

### Config

| Field | Type | Default | Meaning |
|---|---|---|---|
| `gap` | `Spacing` | `.none` | space between children (both axes) |
| `row_gap` | `?Spacing` | `null` | vertical gap; falls back to `gap` |
| `col_gap` | `?Spacing` | `null` | horizontal gap; falls back to `gap` |
| `pad` | `Spacing` | `.none` | inner padding, all sides |
| `grow` | `f32` | `0` | flex-grow share of leftover main-axis space |
| `shrink` | `f32` | `1` | flex-shrink weight when the line overflows; `0` pins the natural size so siblings absorb the overflow |
| `basis` | `?f32` | `null` | flex-basis: main-axis start size before grow/shrink (`null` = content) |
| `width` | `?f32` | `null` | fixed width (`null` = auto) |
| `height` | `?f32` | `null` | fixed height (`null` = auto) |
| `min_width` | `?f32` | `null` | min-width clamp |
| `max_width` | `?f32` | `null` | max-width clamp |
| `wrap` | `bool` | `false` | wrap children onto the next line |
| `grid_cols` | `?GridCols` | `null` | equal-track count on a wrap row (see below) |
| `justify` | `JustifyContent` | `.flex_start` | main-axis alignment |
| `cross` | `AlignItems` | `.stretch` | cross-axis alignment (`align` is a keyword) |
| `bg` | `?Rgba` | `null` | background fill |
| `hover_bg` | `?Rgba` | `null` | fill swapped while the pointer is over the box |
| `border` | `?Rgba` | `null` | border color |
| `radius` | `f32` | `0` | corner radius (all four corners) |
| `radii` | `?[4]f32` | `null` | per-corner radius `(tl, tr, bl, br)`; overrides `radius` (e.g. a top-rounded header inside a rounded card) |
| `border_width` | `f32` | `1` | border thickness |
| `border_dash` | `[2]f32` | `.{ 0, 0 }` | dash px, gap px; `(0, 0)` = solid border |
| `on_click` | `?ClickFn` | `null` | click handler for the whole box |
| `click_ctx` | `?*anyopaque` | `null` | explicit callback context (else the run state) |
| `on_drag` | `?fn(ctx, x, y)` | `null` | makes the box draggable; fires on press and each move (window-space `x`, `y`) |
| `on_drag_end` | `?fn(ctx)` | `null` | fires on release; do plain-click work here on a no-movement release (a drag supersedes `on_click`) |
| `on_drag_cancel` | `?fn(ctx)` | `null` | touch: fires instead of `on_drag_end` when the drag ends without being the box's (the system took it, or it yielded to a scroll); undo here |
| `yield_vertical` | `bool` | `false` | touch: a press that leaves the slop vertically in its first 0.15s, before moving across, goes to the scroll under the box (`on_drag_cancel` runs); past that the box keeps the touch |
| `hover_id` | `[]const u8` | `""` | id recorded as hovered; the frame exposes the topmost one for reveal-on-hover without a callback |
| `cursor` | `?Cursor` | `null` | the pointer's shape while this box is the topmost pressable thing under it, on desktop (a menu row drawn over the box shows its own). A box with a cursor is a pointer target like one with `hover_id`: a press on it does not reach a clickable box under it. `.default`, `.col_resize`, `.row_resize`, `.text` (a box pressed to edit text). The kit's `text_input` asks for `.text` itself |
| `rect_out` | `?*[4]f32` | `null` | laid-out abs rect, written at draw; anchor an overlay to this box |
| `backdrop_mask` | `bool` | `false` | mask body sprites behind this box so a custom overlay fill draws crisp |
| `on_long_press` | `?ClickFn` | `null` | touch hold of about 0.45s; the release then skips `on_click` |
| `on_context` | `?PointFn` | `null` | secondary (right) click, with `click_ctx` and the window point it landed on, to open a context menu there; reaches the nearest box under the pointer that has one, past clickable children |
| `frost` | `bool` | `false` | blur what is behind the box; pair it with a translucent `bg` for frosted glass. On Metal (macOS, iOS) the blur is tinted near-white on a light theme, near-black on a dark one |
| `shadow` | `?Shadow` | `null` | a soft drop shadow in the box's shape: `.{ .color, .blur, .y }`, its edge fading `blur` each way (no shadow when `blur` is 0), `y` down. Like a CSS box-shadow it never draws under the box, so a see-through box shows none of it. It is drawn after the box's own `frost` samples the backdrop, so a frosted box does not blur its shadow |
| `layer` | `bool` | `false` | start a z-order layer: this box and what draws after it cover all drawn before, text included (an overlay scrim); see [Rendering](rendering.md) |
| `clip` | `bool` | `false` | clip children to the box when drawing; layout is unchanged |
| `name` | `[]const u8` | `""` | a label for the debug layout dump and overlay; see [Debugging](debugging.md) |
| `semantics` | `?*const Semantics` | `null` | what a screen reader reads and does with the box: role, label, state, key, actions. Read only while a screen reader is on; see [Screen readers](semantics.md) |

`Spacing` is a token (`.none`, `.xs`, `.sm`, `.md`, ...) or `.{ .px = N }` for an
exact value. Use the token, not a bare number: `.pad = .lg`, not `.pad = 16`. See
[Theming](theming.md).

A box draws nothing unless it has `bg` or `border`; it is layout-only otherwise.
A clickable box (`on_click` set) gets your run state as the callback context, so
`.on_click = zigui.on(App, f)` works the same as on a button:

```zig
zigui.col(.{ .grow = 1, .on_click = zigui.on(App, blur) }, &.{ ... })
```

## Text

```zig
zigui.text("Hello", .{ .size = 16, .weight = .semi_bold })
```

| Field | Type | Default | Meaning |
|---|---|---|---|
| `size` | `f32` | `14` | font size |
| `weight` | `FontWeight` | `.normal` | `.thin` ... `.normal`, `.medium`, `.semi_bold`, `.bold` ... `.black` |
| `muted` | `bool` | `false` | resolve to `theme.muted_foreground` |
| `color` | `?Rgba` | `null` | explicit override; else muted/foreground at draw |
| `truncate` | `bool` | `false` | clamp to one line with a trailing ellipsis instead of wrapping |
| `ink_center` | `bool` | `false` | center the glyph ink across the text's box, not its advance width; for initials or a count in a badge |
| `font_family` | `[]const u8` | `""` | override the font family (e.g. a mono family for code/URLs); empty inherits the theme's |
| `heading` | `bool` | `false` | a screen reader announces it as a heading and can jump between headings; see [Screen readers](semantics.md) |

Text color resolves at draw time from the theme. Leave `color` null to track
light and dark.

A text node keeps a reference to your string and reads it when the frame is
drawn, after your view has returned. The string has to live that long. A string
literal, your state, or `f.arena` all do. A buffer on the stack does not, and the
text then draws as garbage:

```zig
// Wrong: buf is gone by the time the text is drawn.
var buf: [64]u8 = undefined;
const s = std.fmt.bufPrint(&buf, "Showing {d} of {d}", .{ shown, total }) catch "";

// Right: the frame arena lives until the frame is drawn.
const s = std.fmt.allocPrint(f.arena, "Showing {d} of {d}", .{ shown, total }) catch "";
zigui.text(s, .{ .muted = true })
```

The same holds for every string you hand to a builder, such as a `name`, a
button label, or a `hover_id`. Text wraps to the width it is handed by layout; set `truncate` for a
single ellipsized line. Register a bundled or custom family with
`zigui.register_font_file` before naming it here. See [Theming](theming.md).

To size a box around a label while building the tree, measure it with
`f.text_width(s, opts)`. See [App & window](app-window.md).

## Spacer

```zig
zigui.spacer()  // a box with grow = 1; pushes its siblings apart
```

## Scroll

A vertical scroll viewport around one child. The child keeps its natural height
and the viewport clips and offsets it. Keep one `ScrollState` per region in your
state, like the other kit states.

```zig
const App = struct { body: zigui.ScrollState = .{} };

zigui.scroll(&app.body, .{ .grow = 1 }, content)
```

### ScrollOpts

| Field | Type | Default | Meaning |
|---|---|---|---|
| `grow` | `f32` | `0` | flex-grow of the viewport |
| `width` | `?f32` | `null` | fixed viewport width |
| `height` | `?f32` | `null` | fixed viewport height |
| `bg` | `?Rgba` | `null` | viewport background |
| `bar` | `ScrollBar` | `.hidden` | `.hidden` = wheel only; `.auto` = thumb when overflowing |
| `axis` | `ScrollAxis` | `.vertical` | `.horizontal` pans a row wider than the viewport by `ScrollState.x`; see [input.md](input.md#scrolling) |

`ScrollState` also carries `viewport_h: f32`, the viewport height laid out last
frame (`0` until the first draw). For thousands of uniform rows, use
`virtual_list` below, which windows them to that slice for you.

### virtual_list

A scroll viewport that builds only the rows it shows (plus `overscan_px` each side),
with spacers for the rest, so a frame costs the visible rows whatever the count:

```zig
const App = struct { list: zigui.VirtualListState = .{}, items: []const Item };

fn row(app: *App, i: usize) *zigui.Node {
    return zigui.text(app.items[i].name, .{});
}

zigui.virtual_list(&app.list, .{ .count = app.items.len, .row_height = 32 }, app, row)
```

The row builder is called during the build with your context and the row's index; it
returns that row's node, which is held to `row_height` and clipped. Keep per-row state
(selection, expansion) in your own struct by index or key, never in the node: a row
scrolled away is not built. A row that must stay alive off screen (a focused
field, a menu anchored to it) goes in `keep`; it is built at its place between split
spacers. Indices in `keep` past `count` or repeated are ignored.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `count` | `usize` | required | number of rows |
| `row_height` | `f32` | required | every row's height |
| `overscan_px` | `f32` | `200` | rows built past each edge, in points; the window also reaches ahead by this frame's wheel step or fling |
| `keep` | `[]const usize` | `&.{}` | rows always built |
| `key` | `?fn (key_ctx, index) u64` | `null` | the stable id of the item at `index`, for screen readers: rows keep their identity when items are inserted (see [Screen readers](semantics.md)); null keys rows by index |
| `key_ctx` | `?*const anyopaque` | `null` | handed back to `key` |
| `hold_position` | `bool` | `false` | rows inserted or removed above the top visible row leave what is on screen in place; needs `key` |
| `stick_to_bottom` | `bool` | `false` | open at the end and follow new rows until the user scrolls up |
| `grow`, `height`, `bar`, `bg` | | | as `ScrollOpts` |

`zigui.virtual_ensure_visible(&state, index, row_height)` scrolls just enough to show a
row (for arrow keys; before the first frame lays the list out it can only scroll up, as the
viewport height is not known yet); `zigui.virtual_index_at(&state, count, row_height, y)` maps a point in
the viewport to a row.

A chat sets both `hold_position` and `stick_to_bottom`:

- `hold_position` finds the top visible row again by its key, up to 2048 rows from where the
  change in `count` puts it. If that row itself is gone, the offset stays as it is. An app that
  sets `state.scroll.y` in the frame it changes the items also sets `state.anchor = null`. A
  list without keys calls `zigui.virtual_prepend(&state, added, row_height)` after putting rows
  above the ones it had (not when it loads its first ones).
- `stick_to_bottom` lets go when the user scrolls more than 2 pt up and takes hold again at the
  end. It also follows the end when the viewport is resized or the keyboard covers part of it.
  A jump with `virtual_ensure_visible` or a new `state.scroll.y` lets go too, unless it lands
  there; to go to the end, use `virtual_scroll_to_bottom`.
- A state used again for another conversation starts over with `state = .{}`; it opens at the
  end like a new one.
- `zigui.virtual_scroll_to_bottom(&state)` jumps to the end, with or without `stick_to_bottom`.
  `zigui.virtual_at_bottom(&state)` tells whether the list was at its end when last drawn, for a
  "new messages" button. A list that fits its viewport is at its end.

The state holds only the scroll and the top row's key: nothing per row. At most 1024 rows
plus the `keep` ones are built a frame. Rows are chosen from the scroll offset, so a frame
that moves it (a wheel step, a resize, a keyboard lifting a field) asks for one more frame
to build the rows it now shows, and so does one that reaches or leaves the end; a list at
rest draws no extra frames. A row height of 0 builds nothing. Offsets are `f32`, so past
about 16 million points (500,000 rows of 32) a row's position is only exact to a point or
two.

The viewport draws only what it shows (and 64 px past each edge, for shadows): rows
scrolled away cost their layout but no quads or glyphs. They still report a `rect_out`
box where they are, and a custom leaf among them still runs its draw with the output
dropped, so a focused field keeps its editor. A leaf built with `node.leaf_pure` (its
draw only emits geometry, as the kit's badge, avatar, icon, separator, skeleton,
determinate progress and charts) is skipped instead, and a culled subtree with neither
is not entered at all. The same holds inside a slide's pages and
through nested scrolls. A debug layout dump lists only the drawn nodes. One limit: a
node whose children spill out of its own box (without `.clip`) by more than 64 px loses
the spilled part when the node itself is culled; clip it or keep the spill smaller.

`snap_top: f32` (default `0`, iOS only): a scroll that comes to rest inside
`(0, snap_top)` springs to whichever end is nearer, so it never stops part-way through a
collapsing header. `cupertino.nav_bar`'s `.large` style sets it to its title row (52pt) on
the `scroll` it is given; other styles reset it to `0`.

## Layers

`layers` stacks its children on the same box. They overlap instead of flowing,
and later children draw on top. Each child is laid out against the full box.

How big the box is: `layers` has `grow = 1`, so along its parent's main axis it
fills the space it is given. Across the other axis it stretches when the parent
uses the default `cross = .stretch`, and otherwise is as big as its largest
child. To pin a layers box to an exact size, put it in a box with `width`,
`height`, and `shrink = 0`:

```zig
zigui.col(.{ .width = 34, .height = 34, .shrink = 0 }, &.{zigui.layers(&.{
    disc,
    badge,
})})
```

There is no absolute positioning, and no negative margin. To let something hang
over an edge, such as a badge on the rim of a round button, make the layers box
larger than the thing it decorates and pad that thing back to its size. The badge
then sits in the outer box's corner, partly outside the button:

```zig
const out = 4; // how far the badge may reach past the button
zigui.col(.{ .width = 34 + 2 * out, .height = 34 + 2 * out, .shrink = 0 }, &.{zigui.layers(&.{
    zigui.col(.{ .pad = .{ .px = out } }, &.{button_disc}), // the 34x34 button
    zigui.row(.{ .justify = .flex_end }, &.{badge}),           // top right of the outer box
})})
```

Keep the outer box centered where the button should be, so the extra room is
spread evenly around it.

```zig
zigui.layers(&.{ base, floating_overlay })
```

Use it to place a custom overlay (a dropdown, a HUD) above content, or to lift a
menu above an already-open modal in the overlay region.

## Flex

`col` / `row` are CSS-flex containers. The main axis follows the direction
(vertical for `col`, horizontal for `row`); the cross axis is the other one.

- `grow` shares leftover main-axis space (flex-grow). `0` = take only the
  intrinsic size; `1`+ = expand into the gap. A `grow > 0` root fills its main
  axis instead of shrink-wrapping.
- `shrink` is `1` by default: a row that overflows shrinks its children down to
  their min size. Set `shrink = 0` (or pin `width` / `min_width`) to hold a track
  while its siblings give up space.
- `basis` sets the main-axis start size before grow/shrink resolves. `basis = 0`
  with `grow` on two cells splits the row *equally* regardless of content width
  (content-based grow cells otherwise drift apart by their text width).
- `justify` packs children along the main axis: `.flex_start`, `.flex_end`,
  `.center`, `.space_between`, `.space_around`, `.space_evenly`.
- `cross` aligns children along the cross axis: `.flex_start`, `.flex_end`,
  `.center`, `.stretch` (default), `.baseline`.

```zig
zigui.row(.{ .cross = .center, .justify = .space_between }, &.{ left, right })
```

Sizing: `width` / `height` pin a size; `min_width` / `max_width` clamp it. A
fluid track is `width = null` with `min_width` / `max_width` to bound it between
two widths.

### Common sizing mistakes

The engine follows CSS flexbox, including the parts of it that surprise people.

- **A fixed box next to a growing one gets squeezed.** `shrink` defaults to `1`,
  so when the row runs out of room even a box with a `width` gives some up. Add
  `shrink = 0` to icons, badges, and buttons that must keep their size.
- **A long label pushes its siblings off the row.** A box's minimum size is its
  content's minimum size, so a cell holding a long `truncate` text or URL refuses
  to get narrower than the text. Give that cell `min_width = 0` and the text
  can ellipsize.
- **Two `grow` cells come out uneven.** Growth is added on top of each cell's
  content width. For an exact split, give both `basis = 0`.
- **A fixed header shrinks above a long list.** In a column, set `shrink = 0`
  on the header so the list takes the overflow instead.
- **A kit component does not fill its cell.** `button`, `badge`, and the other
  components keep their natural size, so `grow` and `basis = 0` on the cell around
  them change the cell, not the component. See [Kit](kit/overview.md#size).

## Grids

Two ways to lay children out in a grid; both are wrap rows.

### Greedy: `grid`

`grid` wraps children by width. Each child sizes itself and flows onto the next
line when it runs out of room. No fixed column count.

```zig
zigui.grid(.{ .gap = .md }, &.{ a, b, c, d })
```

### Responsive: `grid_cols`

`grid_cols` slices the row into N equal tracks, with N resolved per frame from
the container width. Each child fills one track. The column count is fixed per
breakpoint, not greedy.

```zig
zigui.grid_cols(.{ .base = 1, .sm = 2, .md = 4 }, .{ .gap = .md }, &.{ a, b, c, d })
```

`GridCols` cascades like Tailwind: the widest matching breakpoint wins, floored
at 1 column:

| Field | Type | Default |
|---|---|---|
| `base` | `u8` | `1` |
| `sm` | `?u8` | `null` |
| `md` | `?u8` | `null` |
| `lg` | `?u8` | `null` |
| `xl` | `?u8` | `null` |

Breakpoints key on the container width: `sm` 640, `md` 768, `lg` 1024, `xl` 1280
(px). An undefined breakpoint holds the last defined one. The example above is 1
column under 640px, 2 from 640px, 4 from 768px up.

## Spacing tokens

`Spacing` resolves to pixels:

| Token | px |
|---|---|
| `.none` | `0` |
| `.xs` | `4` |
| `.sm` | `8` |
| `.md` | `12` |
| `.lg` | `16` |
| `.xl` | `24` |
| `.xxl` | `32` |
| `.{ .px = N }` | `N` (exact escape) |

## Responsive

Resolve sizes against the current frame width (`f.size.width`):

```zig
.size = zigui.fluid(f.size.width, 320, 1280, 14, 22) // 14 at 320px -> 22 at 1280px
```

- `fluid(width, w0, w1, lo, hi)` clamps + lerps `lo..hi` as the width moves
  `w0..w1` (asserts `w1 > w0`).
- `bp(width)` wraps a width for breakpoint queries: `.at()`, `.ge(bp)`,
  `.lt(bp)`, `.at_least(edge)` over `base` / `sm` / `md` / `lg` / `xl`.

For a responsive column count, prefer `grid_cols` over hand-branching on `bp`.
