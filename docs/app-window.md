# App & window

`zigui.App.init` opens a window and returns an `app` that owns the render loop.

## App.init

```zig
var app = try zigui.App.init(.{
    .title = "My App",
    .size = .{ 1100, 720 },
    .min_size = .{ 560, 400 },
});
defer app.deinit();
```

| Option | Type | Default | Meaning |
|---|---|---|---|
| `title` | `[]const u8` | `""` | window title |
| `app_id` | `[]const u8` | `"zigui"` | the app's id on Wayland and X11 (`WM_CLASS`), for every window it opens (see below) |
| `size` | `[2]f32` | required | initial logical size; asserts both `> 0` |
| `min_size` | `?[2]f32` | `null` | resize floor; null falls back to `320 x 240` |
| `theme` | `?Theme` | `null` | starting theme; null uses `default_dark` |
| `feel` | `Feel` | `.liquid_glass` | window chrome feel (see below) |
| `titlebar_height` | `?f32` | `null` | custom title-band height; null uses the platform default |
| `titlebar_in_fullscreen` | `bool` | `false` | keep the title band in fullscreen (see [Fullscreen](system.md#fullscreen)) |

On Wayland a compositor finds a window's icon and groups its windows by the toplevel's app id,
matched to the `.desktop` file of the same name. Set `app_id` to that file's name without
`.desktop` (for `app.example.notes.desktop`, `.app_id = "app.example.notes"`), or the dock shows
a generic icon. Windows opened later with `open_window` carry the same id. On X11 the same id is
the window's `WM_CLASS` (instance and class), which docks match to the `.desktop` file's name or
its `StartupWMClass`. Notifications and the unread badge on Linux carry it too (see
[system.md](system.md)). macOS, Windows and the phones don't read it.

On Windows a window shows the icon its exe carries as icon resource `1`: add a resource file
with `1 ICON "app.ico"` to the exe (`exe.root_module.addWin32ResourceFile`), and Explorer, the
taskbar and Alt+Tab show it too. An exe without one gets the system's generic icon.

Use an ASCII reverse-DNS name. X11 reads `WM_CLASS` as Latin-1, and ids longer than 128 bytes are cut,
which could split a multi-byte character. An empty id stays `"zigui"`.

On desktop, `size` is the whole window, and that includes the title band zigui
draws at the top (37 points unless you set `titlebar_height`). Your body is laid
out below the band, so it gets less height than `size` asks for. `f.body` is the
rect it actually gets. For a content area of exactly 1000 by 700:

```zig
const band = 37;
var app = try zigui.App.init(.{ .title = "Members", .size = .{ 1000, 700 + band }, .titlebar_height = band });
```

Coordinates in a layout dump and in `rect_out` are window coordinates, so a body
that starts under the band starts at `y = 37`.

zigui draws the window chrome (the title band, traffic-light gutter, the rest);
you style the content in your tree. `feel` is `.liquid_glass` (a translucent,
blurred bar; the default), `.flat` (an opaque bar), or `.transparent` (no chrome
fill; content runs to the edges). Pass `theme` for the starting palette and
`titlebar_height` to size the band; swap the theme later with `zigui.set_theme`.

## run

`run` takes your state and a `Views` struct, not a bare render fn. Each frame it
clears the engine, resets the arena, then builds the regions and draws them.

```zig
try app.run(&state, .{
    .body = render,
});
```

```zig
fn render(f: *zigui.Frame, state: *State) *zigui.Node { ... }
```

Blocks until the window closes. The view fn returns the UI tree for this frame;
the same `state` pointer you passed to `run` comes back on every call and is
what callbacks receive. (On Android and iOS `run` does not block (the framework owns
the loop), so the state must outlive `main`; see [On Android](#on-android).)

On Linux, if the compositor or X server goes away while the app runs (it crashed or
restarted, the session ended), `run` logs it and returns `error.DisplayLost` instead of
blocking. The window is gone, so save what needs saving and exit non-zero:

```zig
app.run(&state, views) catch |e| {
    save_everything(&state);
    return e;
};
```

### Views

`Views` has one required region and three optional ones. Each is a view fn that
builds a node tree for its region.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `body` | `fn (*Frame, State) *Node` | required | main content, below the title band |
| `titlebar` | `?fn (*Frame, State) *Node` | `null` | fills the title band (past the traffic lights); not called while the band is hidden |
| `overlay` | `?fn (*Frame, State) ?*Node` | `null` | modal/anchored layer; non-null blocks the body |
| `hud` | `?fn (*Frame, State) ?*Node` | `null` | non-modal top layer; never blocks body hover |

`overlay` and `hud` return an optional node: return `null` for "nothing this
frame". A non-null `overlay` makes the body inert (no hover, covered) while it is
up; that is what dialogs, sheets, and dropdowns use. `hud` renders last over
everything (toasts, hover tooltips) and leaves body hover alone.

```zig
try app.run(&state, .{
    .body = App.view,
    .titlebar = titlebar.view,
    .overlay = overlay.view,
    .hud = hud.view,
});
```

### Frame

Passed to every view fn. Read it for layout; do not retain it, the arena resets
next frame.

| Field | Type | Meaning |
|---|---|---|
| `size` | `SizeF` | full window size |
| `body` | `BoundsF` | content rect below the title band |
| `titlebar` | `BoundsF` | title band content rect (past the traffic lights) |
| `theme` | `*const Theme` | active theme; read colours from `f.theme` |
| `arena` | `Allocator` | per-frame arena (the facade builders use it for you) |
| `time` | `f64` | monotonic seconds, for time-based animation with `zigui.animate` |
| `hovered_id` | `[]const u8` | the topmost `hover_id` box under the pointer, for reveal-on-hover (see [Layout](layout.md)) |
| `window_controls` | `Insets` | room an iPad window's own controls take beyond `body`; see [iOS](ios.md#ipad) |

`f.text_width(s, opts)` returns the single-line width of `s` in the given text
style (the same `Txt` options `zigui.text` takes). Use it when a box has to size
around its label at build time, for example a tab that hugs its title:

```zig
const w = f.text_width("Settings", .{ .size = 12, .weight = .semi_bold }) + 2 * pad;
```

### No state

Pass `{}` and take `_: void`. `state` must be `void` or a pointer.

```zig
try app.run({}, .{ .body = hello });

fn hello(f: *zigui.Frame, _: void) *zigui.Node {
    return zigui.col(.{ .pad = .xl, .gap = .md }, &.{
        zigui.text("Hello, zigui.", .{ .size = 28 }),
    });
}
```

## Callbacks

Interactive options do not take a bare fn. Wrap a typed `fn(*State, ...)` with a
helper. The helper generates the one cast and hands the kit the state pointer
you passed to `run`.

```zig
fn save(app: *App) void { app.saved = true; }

zigui.button("Save", .{ .on_click = zigui.on(App, save) })
```

| Helper | Typed fn it takes | Used by |
|---|---|---|
| `on` | `fn (*State) void` | clicks, toggles |
| `on_id` | `fn (*State, []const u8) void` | sidebar / menu select |
| `on_index` | `fn (*State, usize) void` | tabbar select / close / pin |
| `on_at` | `fn (*State, usize, f32) void` | slider thumb (index + value) |
| `on_disclose` | `fn (*State, []const u8, bool) void` | sidebar group open/close |
| `on_drag` | `fn (*State, f32, f32) void` | resize / drag (x, y) |
| `on_delta` | `fn (*State, f32) void` | select dropdown scroll step |
| `on_move2` | `fn (*State, usize, usize) void` | tabbar drag-reorder (from, to) |

```zig
zigui.menu_overlay(.{
    .items = &items,
    .state = &app.menu.state,
    .trigger = &app.menu.rect,
    .on_select = zigui.on_id(App, on_pick),
    .on_dismiss = zigui.on(App, on_close),
})
```

### A context per item

By default a callback gets the state pointer you passed to `run`. When one
handler serves many rows and needs to know which row was hit, pass your own
context: `click_ctx` on a container, or `ctx` on a widget. A context you set is
always passed through. The run state is only the fallback when you leave it null.

```zig
const Pick = struct { app: *App, index: usize };

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx.?));
    p.app.selected = p.index;
}

zigui.row(.{ .on_click = pick, .click_ctx = &app.picks[i] }, &.{ ... })
```

For `on_click`, `on_long_press` and `on_context`, a context allocated from `f.arena` is fine.
The handler runs against the frame that was last drawn, before the arena resets.

A drag is different. `on_drag` and `on_drag_end` keep the context from the press
until the release, and many frames render in between, each one resetting the
arena. Give a drag handler a context that outlives the frame: your state, a slot
in it, or a module-level array. A drag context taken from the arena often appears
to work, because an unchanged tree rebuilds it at the same address, and then
fails when the tree changes during the drag.

## Spacing

Container `pad` / `gap` are `Spacing` tokens, not bare numbers. Use a scale name
or escape to an exact value with `.px`.

```zig
zigui.col(.{ .pad = .lg, .gap = .md }, kids)
zigui.row(.{ .pad = .{ .px = 24 } }, kids)
```

| Token | px |
|---|---|
| `.none` | 0 |
| `.xs` | 4 |
| `.sm` | 8 |
| `.md` | 12 |
| `.lg` | 16 |
| `.xl` | 24 |
| `.xxl` | 32 |
| `.px = N` | exact |

## Window controls

Act on the window drawing the current frame:

| Fn | What it does |
|---|---|
| `minimize()` | iconify the window, as its caption button does |
| `hide()` | hide the app (macOS); elsewhere minimizes |
| `window_occluded()` | whether the window is fully hidden (covered, minimized, or on another Space) |
| `set_theme(t)` | swap the window's theme (content and chrome) at runtime; see [Theming](theming.md) |
| `system_dark()` | the system's light/dark mode where reported (iOS), else null; see [Theming](theming.md) |
| `reduce_motion()` | whether the system asks for less motion: Reduce Motion (macOS, iOS), animations off (Windows, Android); always false on Linux. Swap a growing or sliding transition for a fade when it is true. UI thread only; read at most once a frame |

Fullscreen and display enumeration live in [System](system.md).
`window_occluded()` pairs with `zigui.request_redraw_after`: a periodic view parks
itself while hidden and re-arms on the reveal.

## Multiple windows

Desktop only. Android and iOS are single-surface, so `open_window` and the
per-window helpers below do not apply there (see [On Android](#on-android), [On
iOS](#on-ios)).

`run` opens the first window and blocks. To open more, call `open_window` while
`run` is going (i.e. from a click). Each extra window has its own state and views;
the title, id, and size go in the options.

```zig
fn open_panel(app: *App) void {
    app.open_window(.{ .title = "Panel" }, &app.panel, .{ .body = panel_view }) catch {};
}
```

```zig
pub fn open_window(opts: WindowOptions, state, comptime views) !void
```

| `WindowOptions` | Type | Default | Meaning |
|---|---|---|---|
| `title` | `[]const u8` | `""` | empty falls back to an engine default (`Window N`) |
| `id` | `u32` | `0` | window identity; 0 lets the engine assign a fresh one |
| `size` | `?[2]f32` | `null` | null inherits the main window's size |
| `min_size` | `?[2]f32` | `null` | null inherits the main window's floor |
| `theme` | `?Theme` | `null` | starting theme; null uses `default_dark` |
| `feel` | `Feel` | `.liquid_glass` | window chrome feel (`.flat` / `.liquid_glass` / `.transparent`) |
| `titlebar_height` | `?f32` | `null` | custom title-band height |
| `titlebar_in_fullscreen` | `bool` | `false` | keep the title band in fullscreen |

Each window runs its own render loop and routes its own input, so callbacks reach
the right state. The shared text editor follows the key window, so typing never
crosses windows. Closing an extra window tears it down; closing the main window
quits the app.

`on_window_closed` registers a handler called when an extra window closes, so the
app can drop that window's state:

```zig
app.on_window_closed(on_closed);   // fn (?*anyopaque, id: u32) void
```

## Quitting

`zigui.request_quit()` quits the app the way closing its main window does. Use it for an app's
own Quit command, such as a menu item or a shortcut, and call it on the UI thread, from a frame
or a handler:

```zig
if (quit_pressed) zigui.request_quit();
```

On Linux and Windows the event loop ends and `run` returns, so code after `run` (saving state, a
final flush) runs. On macOS the app ends inside the call, as it does on a close or Cmd+Q, and `run`
never returns: save state from an `atexit` handler there. macOS apps get Cmd+Q from the app menu
without it.

It does nothing outside `run`. On Android and iOS it does nothing either: the system decides when
an app ends.

### Which window is rendering

A view shared across windows reads which one it is drawing:

| Fn | Meaning |
|---|---|
| `window_id()` | the rendering window's id (the first window is `1`) |
| `window_title()` | its title |
| `window_is_key()` | whether it holds keyboard focus |

See `examples/multiwindow_demo.zig`.

## On Android

The same `App.init` / `run` / view shape runs on Android, with a few differences
the platform forces. [docs/android.md](android.md) has the full backend guide; the
loop-side facts:

- `run` does not block. A NativeActivity hands its loop to the framework, and the
  drawing surface arrives asynchronously after `run` returns. So the app state can
  not be a `main` stack local; give it a lifetime that outlives `main` (a global,
  or heap), and do not `defer app.deinit()` to tear it down at the end of `main`.
- One surface. There is no `open_window`, no extra windows, and no `window_id` /
  `window_is_key` routing: the activity is the whole UI.
- No window chrome. There is no title band or traffic-light gutter to fill; the
  `titlebar` view is unused. `body`, `overlay`, and `hud` work as on desktop, and
  `f.body` already accounts for the system bar insets.

## On iOS

iOS behaves like [On Android](#on-android): `run` does not return (`UIApplicationMain`
owns the loop), one fullscreen surface, no window chrome. So the same module-scope-state
rule applies. The window is scene-managed, so a rotation reflows the surface and `f.body`'s
safe-area insets follow (in landscape they move to the side). `App.init` takes the same
`Options` as the other platforms: the `theme` and `feel` given there (or a theme set later at
runtime) style the surface as they do on Android. See [docs/ios.md](ios.md).

## deinit

```zig
defer app.deinit();
```

Stops the display link, closes the window, and frees what `App.init` allocated.
On Android and iOS this is a no-op parity shim (the framework owns teardown).
