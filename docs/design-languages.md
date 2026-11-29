# Design languages

zigui draws two design languages, the way Flutter does:

| Namespace | Draws | For |
|---|---|---|
| `zigui.cupertino` | the iOS look, measured on the built-in iOS apps | an iOS-only screen |
| `zigui.material` | the Android / desktop look | a screen that is never iOS |
| `zigui.adaptive` | cupertino on iOS, material elsewhere, picked at compile time | a screen shared across platforms |

`adaptive` is what a cross-platform app reaches for: its screens carry no platform
branches, and a build carries only its platform's language. Components move into these
namespaces one at a time; the navigation bars are the first.

## Navigation bars

### adaptive.page

```zig
fn inbox(f: *zigui.Frame, app: *App) *zigui.Node {
    const rows = zigui.col(.{}, &.{
        zigui.col(.{ .height = zigui.adaptive.body_inset(f, true) }, &.{}),
        message_list(app),
    });
    return zigui.adaptive.page(f, .{
        .title = "Inbox",
        .large = true,
        .scroll = &app.inbox_scroll,
        .show_back = app.nav.depth > 1,
        .trailing = compose_button(app),
    }, zigui.scroll(&app.inbox_scroll, .{ .grow = 1 }, rows));
}
```

- `page(f, bar, body)` puts `body` under its bar. On iOS the bar floats over the body, which
  scrolls under it; elsewhere the bar takes its own space above the body.
- `body_inset(f, large)` is the room a body leaves at its top: on iOS the safe area plus the
  floating bar (so content starts where the built-in apps start it, 168pt on an iPhone with
  a 62pt safe area under a large title); 0 under material's bar. Put it inside the scroll,
  so content scrolls under the bar.
- `Bar`: `title`; `large` (iOS: a large title that collapses into the bar as `scroll` moves;
  material has one size); `scroll`; `show_back`; `trailing` (a control at the bar's end,
  centered in its row, 16pt from the edge on iOS).
- `show_back` raises the back request on either platform: `zigui.handle_back(&nav)` pops on
  it, as it does on the iOS edge swipe, the Android Back button and desktop Esc.
  A custom control raises the same request with `zigui.kit.navigator.request_back` as its
  click callback, the frame's `PaintContext` as its ctx.

### cupertino.nav_bar

`zigui.cupertino.nav_bar(title, .{ ... })` is the iOS nav bar on its own. It floats (reserves
no layout space), so the page lays out from `f.body.origin.y + cupertino.nav_bar_inset(style,
search)` and stacks the bar on top with `layers`.

- The nav row is 44pt under the safe area and holds the buttons. The large styles add a 52pt
  row below it for a 34pt bold title 16pt from the edge (as Settings and Mail on iOS 27).
  `.large` moves that title up with `scroll`; once it has crossed its row it hands over to a
  small centered 17pt title and the scroll edge band. `.inline_` shows only the small title;
  `.large_sticky` keeps the large title in place and fades the band in; `.large_hide` fades
  the whole bar away; `.none` draws only its buttons.
- `show_back` adds a 44pt glass back button raising the back request; `on_back` instead calls
  the app's own handler (an app without a `NavStack`). `on_action` + `action_icon` add a glass
  button at the right. `ctx` reaches `on_back` / `on_action` (default: the run state).
- `frost` (default on) is the scroll edge: once `scroll` content runs under the bar, a frost
  band covers it down to 10pt below the nav row, closed by a one-pixel hairline, edge to edge
  in landscape too. At rest (offset 0) it is gone, so a pushed page needs `scroll` for it; a
  page whose content never runs under the bar passes none. `search` adds a sticky search row.
- `nav_bar_inset(style, search)`: where content starts under the bar: the 44pt nav row, plus
  24pt on a pushed (`.inline_`) page or the 52pt title row plus 10pt under a large title, plus
  the search row when set (below the title row).
- `nav_row_height`: the 44pt nav row alone, for placing a control centered in it.
- Text, glyphs and glass follow the theme (`foreground`, `muted_foreground`): smoky glass on
  a dark theme, milky glass on a light one.

### Glass and Reduce Transparency

The cupertino surfaces wear Liquid Glass: the nav bar's scroll edge band and glass buttons,
the iOS tab bar, and any node with `.frost` blur what is behind them, tinted near-white on a
light theme and near-black on a dark one (by the background's lightness). With Reduce
Transparency on (Settings > Accessibility > Display & Text Size) that glass turns solid in
the same tint, as the system bars do. The setting is read every frame, so a change shows on
the next one.

### material.app_bar

`zigui.material.app_bar(title, .{ ... })` is the flat bar: the theme background, a 1px bottom
border, a 17pt title, `material.app_bar_height` (48) tall in the layout.

- `show_back` adds a back chevron raising the back request.
- `on_title` makes the title a menu trigger (a chevron follows it); `title_ctx` reaches it
  (default: the run state).
