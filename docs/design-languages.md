# Design languages

zigui draws two design languages, the way Flutter does:

| Namespace | Draws | For |
|---|---|---|
| `zigui.cupertino` | the iOS look, measured on the built-in iOS apps | an iOS-only screen |
| `zigui.material` | the Android / desktop look | a screen that is never iOS |
| `zigui.adaptive` | cupertino on iOS, material elsewhere, picked at compile time | a screen shared across platforms |

`adaptive` is what a cross-platform app reaches for: its screens carry no platform
branches, and a build carries only its platform's language. Components move into these
namespaces one at a time: the navigation bars first, then the settings-style lists and the
floating tab bar.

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
        .show_back = app.nav.current_depth() > 1,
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
- `Bar`: `title`; `subtitle` (a line under the title on both: iOS's navigation subtitle,
  material's small bar subtitle); `large` (iOS: a large title that collapses into the bar as
  `scroll` moves; material has one size); `scroll`; `show_back`; `back_label` (the back
  button's name for a screen reader, in the app's words); `trailing` (a control at the bar's
  end, centered in its row, 16pt from the edge on iOS); `actions` (up to 3 `BarAction`s:
  `icon`, `label` (its name for a screen reader), `on_click`, `ctx`, `rect_out`). A page is a
  screen to a screen reader: showing another one starts it over there. With both, set
  `trailing_width` (the control's width): the actions then end before it, 8pt apart on iOS, so
  the two stand side by side (a search button beside an account avatar). iOS sets one as the
  glass circle and groups more in one glass capsule, as UIKit groups a navigation item's right
  bar buttons (iOS 27: glyph centers 23pt in from the ends and 54pt apart, so two make a 100pt
  capsule); material sets them as 24pt icons in 48pt targets at the app bar's end. `rect_out`
  is the button's frame, where a menu it opens grows from.
- The iOS inline title stays centered while that clears the buttons; otherwise it starts
  12pt after the back button and truncates 12pt before the trailing ones, as UIKit's.
- `show_back` raises the back request on either platform: `zigui.handle_back(&nav)` pops on
  it, as it does on the Android Back button and desktop Esc.
  A custom control raises the same request with `zigui.kit.navigator.request_back` as its
  click callback, the frame's `PaintContext` as its ctx.
- The iOS back swipe (iOS 27: from anywhere on the page, not only the edge): while
  `handle_back` ran this frame, `nav_page` lets a touch that leaves its slop going right,
  more across than down, drag the top page over its parallaxing parent. A release past half
  the width or a flick pops, carrying on from the finger; a shorter one springs back, and so
  does a touch the system takes away (an alert, a system gesture), as UIKit's does. Call
  `handle_back` before `nav_page`, and only while no overlay holds Back (the swipe is off
  then too).
- Android's predictive back (API 34 on): the activity's back callback is registered only
  while back has something to do in the app (`handle_back` publishes a depth over 1), so at
  the root the system plays its own back-to-home. While the gesture runs, `nav_page` draws
  the top page as Material does (MaterialMainContainerBackHelper): shrinking to 90% along
  the progress curve (0.1, 0.1, 0, 1), shifted toward the side the gesture came from (8dp
  from the edge) and following the touch up or down by up to 24dp, over the page under it.
  A commit pops it and the page leaves from there (250 ms, emphasized accelerate) toward that
  side; a cancel eases it back in 100 ms. A back key or the 3-button bar pops with the usual
  slide. An app showing a page in a pane of a wider layout, mirrored onto a `NavStack`, calls
  `zigui.pane_back` after `handle_back` and `zigui.pane_peek` to draw the same inside the pane.
- `nav_page` builds whole pages: put each page's bar inside the dispatch, so a push, a pop
  and the swipe move each page with its own bar. A page that differs at the root (a large
  title, the tab bar) asks `nav.current_depth()` (1 = the root) instead of `nav.depth`, since
  mid-transition the dispatch also builds the page under or leaving the top one (first).
- While the dispatch builds the page underneath, `nav.above()` gives the page over it
  (`route`) and how much of it shows (`shown`, 0..1); null for the top page. The row that
  opened that page passes `shown` as its `highlight`.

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
- `subtitle` puts a second line under the small title, as iOS 26's
  `navigationItem.subtitle` (measured on iOS 27): the title steps down to 16pt semibold on a
  baseline 20.3pt below the nav row's top, the subtitle 12pt in `muted_foreground` on one
  35.3pt below it, both centered. `adaptive.page` passes `Bar.subtitle` here and to
  material's app bar.
- `show_back` adds a 44pt glass back button raising the back request; `on_back` instead calls
  the app's own handler (an app without a `NavStack`). `on_action` + `action_icon` add a glass
  button at the right. `ctx` reaches `on_back` / `on_action` (default: the run state).
  `back_label` and `action_label` name those two buttons for a screen reader (the back one
  reads "Back" when unnamed). `actions` (up to 3 `NavBarAction`s: `icon`, `label`, `on_click`,
  `ctx`, `rect_out`) is a trailing group instead: one is the glass circle, more share one
  glass capsule (see `adaptive.page`). `end_room` keeps that many points clear past the group,
  for a control placed there by hand.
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

`zigui.material.app_bar(title, .{ ... })` is the Material 3 small top app bar: the theme
background, a 1px bottom border, a 22pt regular title 16pt from the start,
`material.app_bar_height` (64) tall in the layout.

- `subtitle` puts a line under the title, as M3 Expressive's small bar: the 64pt bar holds
  the title's 28pt line over a 16pt one in 12pt medium, muted.
- `show_back` adds a back arrow raising the back request: a 24pt icon in a 48pt target 4pt
  from the start, with the title moved to 72pt.
- `on_title` makes the title a menu trigger (a chevron follows it); `title_ctx` reaches it
  (default: the run state).
- `actions` (`AppBarAction`s: `icon`, `label`, `on_click`, `ctx`, `rect_out`) are 24pt icons in 48pt
  targets at the bar's end, 4pt in from it; a null `ctx` is the run state; the title
  truncates before them. `.ellipsis` draws as `.ellipsis_vertical`, Android's overflow.
  `end_room` keeps that many points clear past them, for a control placed there by hand.

## Lists

A settings-style list: sections of tappable rows with icons, values and switches.

```zig
const list = zigui.adaptive;
zigui.col(.{ .grow = 1, .bg = list.list_background() }, &.{
    list.list_section(.{ .header = "Network", .first = true }, &.{
        list.list_tile(.{
            .title = "Verify SSL certificates",
            .summary = "Reject invalid certificates.",
            .icon = .lock,
            .icon_color = green,
            .switch_state = &ssl_switch, // a SwitchState kept across frames
            .switch_on = state.ssl_verify,
            .on_click = zigui.on(State, toggle_ssl),
        }),
        list.list_tile(.{ .title = "Theme", .value = "Dark", .navigates = true, ... }),
    }),
});
```

### adaptive lists

- `list_section(.{ header, first, divider_inset }, tiles)`: one section. `first` marks the
  page's first section (cupertino starts it right at the content edge, material 16pt below
  it, as Android lists sit under the app bar). `flush` (with `first`) leaves the space above
  it to the caller, for a section under the caller's own padded controls: material adds
  none. `divider_inset`
  (cupertino) is where the dividers start from the card's left edge, at the label: null
  keeps the icon rows' 60pt; rows with no icon pass 20, rows with a custom leading view
  their own label start. `raised` is for a section on a screen's plain background rather
  than `list_background()` (a form under the screen's own controls): its card takes
  `raised_surface()`, lifted toward white on a light theme, where a plain card can be the
  page's own color. A section holds at most 128 tiles.
- `section_note(text)`: a line or two under a section, at the rows' label start (36pt
  cupertino, 32dp material) and 13pt muted in the platform's font as the rows are, where
  `zigui.text` would take the app's own font.
- `list_tile(.{ ... })`: `title`; `subtitle` (a second line on both); `summary` (material
  only: Android Settings explains a row under its title, iOS Settings does not); `icon` +
  `icon_color` (cupertino: a white glyph on a colored rounded tile; material: the glyph
  tinted); `leading` (a custom view instead); `value` (a muted trailing value);
  `trailing` (a control); `navigates` (the row opens a detail screen: cupertino adds the
  chevron); `highlight` (cupertino, 0..1: the row stays selected while the page it opened
  slides back over or off it, as an iOS list's does; pass `NavStack.above()`'s `shown` when
  that page is this row's; material ignores it); `on_click` + `ctx` (default: the run state);
  `on_long_press` (the row's context menu, same `ctx`) + `rect_out` (the row's frame, where
  that menu anchors and lifts the row from); `key` (the id of the record the row stands for:
  a screen reader's action held on the row keeps its target when rows are inserted; 0 keys it
  by its title, see [Screen readers](semantics.md)). On cupertino the subtitle keeps to one line,
  truncated; on material the subtitle or summary wraps and the row grows past 72dp, as
  M3's three-line item.
- A setting row: give the tile `switch_state` (a `zigui.adaptive.SwitchState` kept across
  frames, one per row) and `switch_on`; `on_click` flips the value; leave `trailing` unset,
  the switch is the trailing. cupertino: the switch is interactive and takes the taps while
  the row stays inert, as in Settings; material: the whole row toggles and the switch shows
  the value.
- `toggle(on)`: the platform switch, visual only, for a `trailing` of your own.
- `list_background()`: the page color behind the sections.
- `raised_surface()`: a raised section's card color, for a surface of your own beside one.

### cupertino lists

`cupertino.list_section`, `list_tile`, `icon_tile`, `toggle`, `list_background` (measured on
Settings, iOS 27): cards 16pt from the screen edge with a 26pt radius; 52pt rows (69.33pt
with a subtitle, as UIKit's subtitle cell); a 28pt icon tile 18pt in, the label at 60pt;
dividers 1pt from the label to 20pt before the card's right edge; 17pt titles and values; a
17pt semibold muted header, 29pt below the previous card and 6pt above its own; 35pt between
headerless sections; a 63x28 switch with a capsule thumb (`cupertino.switch_control`,
interactive: a press turns the thumb into a 59x39 glass lens over the track, a tap slides it
across in 250ms as the track takes the accent, a drag carries it and the release keeps the
nearer side; a touch that moves down rather than across in its first 0.15s scrolls the list
instead and leaves the value as it was, and a tap let go 44pt off up or down does not flip
it). `switch_control(.{ on, state, on_toggle, ctx })` places one on its own: `on` is the
value, `state` a `SwitchState` kept across frames, `on_toggle` flips the app's value and
`ctx` reaches it. On a dark theme the cards lift off a plain page; on a light one they sit
white on a dimmed page. `chevron` is the `navigates` disclosure.

`icon_tile` (and a tile's `icon`) keeps its white glyph legible on any theme: a fill too light
for it, such as a pastel accent, is darkened in OKLCH lightness with its hue kept and its
chroma lifted so it does not turn dull, to the lightest shade where white on it reaches the
3:1 contrast WCAG asks of graphics. A gray only darkens and stays gray. A fill that already
reads is used as given.

### material lists

`material.list_section`, `list_tile`, `toggle`, `list_background`: a 14pt medium label in the
theme's primary color over a card with a 22pt radius on the plain surface; the first section
sits 16pt below the page's top, the others 20pt under the one before. Rows follow the
Material 3 list item: 56pt (72pt with a subtitle) with a 14pt-rounded press highlight, 16pt
before the content and 24pt after it, a 24pt tinted glyph 16pt from the text, 16pt titles
over 14pt summaries, and an 11pt medium trailing value 16pt after the text. The Material 3
switch, as measured on Android 16 Settings: a 52x32pt track, outlined (2pt) with a 16pt thumb
when off, filled with a 24pt thumb when on, the thumb centered 16pt from its end.

## Tab bars

The platform's tab bar, as a full-size layer for `layers`, transparent except the bar, so
taps elsewhere reach the content beneath.

- cupertino: a floating tab bar, a frosted capsule centered above the bottom edge, sized to
  its tabs rather than the screen, with the active pill sliding between them and each tab's
  tint crossfading as the pill passes.
- material: the M3 navigation bar, full width and docked to the bottom edge on a surface
  container, each destination an icon over a label with a pill behind the active icon.

```zig
var bar: zigui.adaptive.TabBarState = .{};
const tabs = [_]zigui.adaptive.TabBarItem{
    .{ .icon = .folder, .label = "Collections" },
    .{ .icon = .gear, .label = "Settings" },
};
zigui.layers(&.{ page, zigui.adaptive.tab_bar(f, .{
    .items = &tabs,
    .active = state.tab,
    .state = &bar,
    .on_select = select_tab, // fn (ctx: ?*anyopaque, index: usize) void
}) });
```

- `TabBar`: `items` (up to 8), `active`, `state` (the pill's motion, kept across frames),
  `on_select` + `ctx` (default: the run state), `room_width` (the width the bar takes or the
  capsule centers in; default the window's, or pass a pane's), `in_pane` (material: the bar
  takes the ground of what it sits under, a phone's page or a list pane on an unfolded
  foldable, under a one-pixel hairline instead of its surface, so it reads as that page's
  foot, as WhatsApp sets its bar; the hairline sits above the 64dp row, which keeps its
  place).
- `tab_bar_docked`: true where the bar is docked (material), false where it floats
  (cupertino). A multi-pane layout puts its panes above a docked bar and lets a floating one
  sit over its list.
- `tab_bar_clearance()`: the empty space a scroll view under the bar ends with, so its last
  row scrolls clear of it. `tab_bar_geometry` (`height`, `lift`): the bar's height and its
  lift off the bottom, for a control that should sit on the same line.
- cupertino (measured on iOS 27's Files and Photos): a 62pt capsule whose bottom sits 21pt
  above the screen edge, in the home-indicator band, so the layer must run to the bottom
  edge (the iOS body is edge to edge; inset the content, not the layer); each tab hugs its
  label, at least 86pt wide, a pill inset 4pt, 27pt icons over 11pt semibold labels, 21pt
  from the sides at the least; a bar wider than the room shrinks every tab alike.
- material (the M3 Expressive flexible bar): 64dp tall, `lift` 0, tabs sharing the width
  equally, a 56x32 pill 6dp from the top on the secondary container that widens out from the
  icon when a tab is picked, 24dp icons (filled when active) over 12sp medium labels 4dp
  below (semibold when active). It runs edge to edge on a frame whose body runs to the
  bottom edge: call `extend_body_to_bottom()` and the bar fills the gesture inset with its
  own surface, its items above the inset. The flag moves every page drawn that frame (both
  pages of a navigator slide), so a page without the bar pads its own bottom by the inset.
  Without the flag the bar sits on the safe area's bottom. It takes the body's width at
  most, as the Android body is carved at the sides. `tab_bar_clearance()` is measured from
  the safe area's bottom: a page under the bar ends its scroll with the clearance plus the
  system inset. `material.nav_pill_color(theme)` is the active pill's color, for an M3 rail.

## Buttons

The platform's own button: a capsule on both. `zigui.button` stays the desktop's (shadcn) button;
on a phone screen use this one, so a sheet's or a form's action reads as the system's.

```zig
zigui.adaptive.button(.{ .label = "Continue", .size = .large, .fill = true, .on_click = go, .ctx = app })
zigui.adaptive.button(.{ .label = "Decline", .style = .plain, .size = .large, .fill = true, .on_click = no })
```

- `style`: `.prominent` (filled with the tint, the default), `.gray` (iOS's gray fill under a
  tinted label; M3's tonal button), `.plain` (the label alone; M3's text button),
  `.destructive` (red: a light red fill on iOS, a red text button on Android).
- `size`: `.regular` (iOS 34pt, 15pt semibold; M3 40dp, 14sp medium) or `.large` (iOS 50pt,
  17pt semibold; M3 56dp, 16sp medium).
- `fill`: as wide as its parent, as a sheet's main action is; otherwise it hugs its label.
- `disabled`: faded to 40% and inert. A press darkens the fill (lightens it on a dark theme).
- `cupertino.button` and `material.button` take the same options for one language only.

## Android feature pages

Android Settings opens a feature's page with its main switch and closes it with an "about"
note; iOS opens one with a card instead (compose it from `cupertino.list_section`).

```zig
zigui.material.main_switch(.{ .title = "Auto-sync", .on = on, .on_click = flip, .ctx = app })
zigui.material.footer_note("Your notes are end-to-end encrypted.")
```

- `material.main_switch`: a bar 24dp in from each side with 16dp above and below; its fill
  is 74.9dp tall, radius 28, in the tint's container color whether on or off, the 20sp label
  20dp inside it and the Material switch 20dp from its right edge. The whole bar takes the
  tap. Measured on Android 16 Settings (Location, Dark theme).
- `material.footer_note`: an info glyph (24dp, 16dp above it) and the 14sp note 21dp under it,
  24dp from each side, both in the muted foreground.

## Sheets

A modal bottom sheet: a panel that rises from the bottom edge over a dimmed page, sized to
its content. When the content changes height while the sheet is open (a list swapped for a
row's detail), the panel eases to the new height, the content pinned to its top and clipped
by the panel on the way; it snaps instead under Reduce Motion and while the keyboard moves.
A tap on the page, or a drag down on the grabber strip past 30% of the panel
(or a flick), dismisses it; a shorter, slower drag springs back. It is a full-size layer for
`layers` and starts a z-order layer (`.layer`), so the page's text stays under its scrim.

```zig
var sheet: zigui.adaptive.SheetState = .{}; // reset to .{} each time it opens
fn picked(ctx: ?*anyopaque) void { ... } // the sheet has gone: close the menu, act
// A row's tap records what to do, then starts the close:
zigui.adaptive.sheet_dismiss(&sheet);
// In the overlay view, while the menu is open:
return zigui.adaptive.sheet(f, .{ .state = &sheet, .content = rows, .on_dismiss = picked });
```

- `Sheet`: `state` (the animation and drag, kept across frames), `content` (the rows, under
  the grabber; the panel pads it above the home indicator or the keyboard), `on_dismiss` +
  `ctx` (default: the run state). `on_dismiss` runs once, in the frame after the panel has
  gone and before anything is built on the state; a row that acts on a tap should act
  there, the way a native sheet acts after it leaves. The state must live as long as any
  frame that draws the sheet (a global or the page's own state, not the frame arena). Its
  fields are the sheet's own bookkeeping, not API: create it as `.{}` and read it only
  through `sheet_cover`.
- `sheet_room(f)`: the tallest content a sheet holds on this screen; give a longer list a
  scroll view of at most that height.
- `sheet_width(f)`: the panel's width on this screen (the window less the side insets, up to
  the widest panel: 560pt on cupertino, 640 on material), for content laid out to it.
- `sheet_cover(state)`: how far the panel stands above the screen's bottom edge, as last
  drawn. A frosted control in that band (a tab bar) is behind the panel and can stop
  drawing: the panel's frost only blurs what was drawn before the frame's first frost.
- cupertino (measured on iOS 27's share sheet): a frosted panel 9pt off the sides and
  bottom, 30pt top corners and 52pt bottom ones (concentric with the screen's), a 36x5
  grabber 5pt from the top, a light dim.
- material (the M3 modal bottom sheet): a solid panel flush to the sides and bottom, 28dp
  top corners, a 32x4 drag handle 22dp from the top, a 32% scrim, at most 640dp wide. On
  Android it moves as the platform's sheets do: in over 400ms on M3's emphasized decelerate,
  out over 200ms on emphasized accelerate, the scrim fading with it; a release dismisses past
  half the panel or faster than 500 pixels a second down (BottomSheetBehavior's threshold,
  which it does not scale by density), read from the touch's own release velocity. Under the
  predictive back gesture it narrows by up to 48dp and loses up to 24dp of height from its
  bottom edge, its content keeping its shape (MaterialBottomContainerBackHelper); a commit
  closes it from there. The app's Back should close it with `sheet_dismiss`, so it slides
  away. A content height change eases over 300ms on emphasized decelerate.
  `zigui.kit.motion.cubic_bezier(c, x)` evaluates such a curve for an app's own motion.
  Elsewhere it keeps the 300ms ease-out and the 30% rule above, and a 250ms ease-out for a
  height change, as cupertino does.

## Pull-down menus

`zigui.cupertino.pull_down(f, .{ ... })` is the menu an iOS button opens: a frosted panel
that grows out of the button and covers it, keeping the button's edges (its top and
trailing edge for a button high on the screen, its bottom for one low on it), inside the
safe area. A tap on a row closes it and then reports the row; a tap anywhere else closes it
with none. The page is not dimmed. It is a full-size layer for `layers` and starts a
z-order layer. Material has no counterpart yet: show the same rows as a sheet there.

```zig
var menu: zigui.cupertino.PullDownState = .{}; // reset to .{} each time it opens
var button_rect: [4]f32 = .{ 0, 0, 0, 0 }; // the button's rect_out
fn closed(ctx: ?*anyopaque, picked: ?usize) void { ... } // null: closed from outside
return zigui.cupertino.pull_down(f, .{
    .state = &menu,
    .anchor = button_rect,
    .items = &.{
        .{ .label = "Rename", .icon = .pencil },
        .{ .label = "Delete", .icon = .trash, .destructive = true, .group_start = true },
    },
    .on_close = closed,
});
```

- `PullDown`: `state` (kept across frames), `anchor` (the button's rect as drawn: give the
  button `rect_out`), `items` (at most `pull_down_max`), `on_close` + `ctx` (default: the
  run state). `on_close` runs once, in the frame after the panel has gone, with the picked
  row's index.
- `PullDownItem`: `label` (a long one wraps and its row grows), `icon`, `checked` (a check
  in a leading column, for a choice), `destructive` (red), `disabled` (dimmed, inert),
  `group_start` (a rule above it).
- `pull_down_dismiss(state)` closes it without a pick.
- Measured on iOS 27's Files and Safari menus: 250pt wide, 32pt corners, 42pt rows, 17pt
  labels, groups 21pt apart with a 1pt rule inset 24pt; it springs open in about 420ms
  and the rows fade in once the panel has mostly grown. The panel is glass: the blurred
  page shows through a thin wash inside a hairline rim, over a wide soft shadow.

## Context menus

`zigui.cupertino.context_menu(f, .{ ... })` is the menu a long press opens: the held row
lifts out of the dimmed page into a rounded preview, and the menu grows out of the preview's
edge, below it, or above it when only that side has the room (a menu too tall for either
side raises the preview to make room below). It takes the pull-down's items and state, so a
tap on a row closes it and then reports the row, a tap anywhere else closes it with none,
and `pull_down_dismiss` closes it. It is a full-size layer for `layers` and starts a z-order
layer. Material has no counterpart yet: show the same rows as a sheet there.

```zig
var menu: zigui.cupertino.PullDownState = .{}; // reset to .{} each time it opens
var row_rect: [4]f32 = .{ 0, 0, 0, 0 }; // the held row's rect_out
return zigui.cupertino.context_menu(f, .{
    .state = &menu,
    .source = row_rect,
    .preview = row_content(f), // built again each frame, without the row's controls
    .items = &.{ .{ .label = "Open", .icon = .arrow_right } },
    .on_close = closed,
});
```

- `ContextMenu`: `state`, `source` (the held row's rect as drawn), `source_radius` (its
  corners, default 10), `preview` (the row's content at its own size), `items`, `on_close`
  + `ctx`, as for `PullDown`. The long press itself, and its haptic, are the caller's.
- Measured on iOS 27's Contacts: the preview spans the screen 16pt in from each side with
  28pt corners, opaque (white on a light theme, a step off black on a dark one); the 250pt
  menu sits 16pt from it on its leading edge; the page dims by about 20% black on a light
  theme and 50% on a dark one.

## Alerts

`zigui.cupertino.alert(f, .{ ... })` is the iOS alert: a glass card centered in the safe
area over a dimmed page, the title and message on its leading edge and the actions as
capsules below them. Two actions that fit sit side by side with Cancel leading; one, or
three and more, stack full width with Cancel last. Only an action closes it: a tap on the
page does nothing. It opens shrinking from about 107% as it fades in and closes by fading
out, then `on_close` reports the index into `actions` of the one tapped. It takes a
`PullDownState`, is a full-size layer for `layers` and starts a z-order layer. Material has
no counterpart yet: show the kit dialog there.

```zig
var confirm: zigui.cupertino.PullDownState = .{}; // reset to .{} each time it opens
return zigui.cupertino.alert(f, .{
    .state = &confirm,
    .title = "Delete this item?",
    .message = "This can't be undone.",
    .actions = &.{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Delete", .style = .destructive },
    },
    .on_close = closed, // fn (ctx, picked: ?usize); picked indexes `actions`
});
```

- `Alert`: `state`, `title`, `message` (optional, empty is none; each line its own
  paragraph, a blank line a gap, a CRLF line break the same, trailing breaks dropped;
  without one the title centers), `actions` (`AlertAction`:
  `label`, `style` `.default` / `.cancel` / `.destructive`, `preferred` (the one the alert
  leads to: a filled capsule in the theme's primary, run by Return), `disabled` (dimmed and
  inert); at most `alert_max`, at most one `.cancel`), `field`, `on_close` + `ctx`.
- `field` (`AlertField`: `text`, a caller-owned `TextField`; `id`, the editor's id, with
  `id + 1` also used; `placeholder`; `secret`, for a phrase, code or link the user must not
  have the keyboard suggest or learn: shown, but typed as a visible password; `secure`, for
  a password or passphrase: masked as typed, as UIKit's `secureTextEntry` and Android's
  password input type, and it wins over `secret`; `password_manager`, true unless the secret
  is the app's own and no login, as a recovery phrase or an invite link is, so that no
  password manager fills it or offers to save it): a text field
  between the text and the actions, the
  iOS way to ask for one short value (a new name). It is focused while the alert is up,
  holds 17pt text and a clear button, and the alert sits above the keyboard. Return runs
  the preferred action and Escape the cancel one (iOS reports only Return; Escape comes from
  macOS and Linux keyboards); their `on_pick`
  then runs while the overlay builds, so defer what changes the body's data.
- `on_pick` (optional) runs as an action is tapped, between frames, with its index: do the
  action's work there (it may change what the body builds on). `on_close` runs later, while
  the overlay builds once the alert has faded: keep it to closing the caller's own state.
- Measured on iOS 27's UIAlertController: 320pt wide, 32pt corners, text 30pt in (title
  17pt semibold, message 15pt), capsules 48pt tall and 17pt in, 10pt apart side by side and
  8pt stacked, 16pt under the last, a field a 48pt capsule 16pt in, 20pt from the text and
  the actions; the page dims by about 20% black on a light theme and
  50% on a dark one.

## Steppers

`zigui.cupertino.stepper(f, .{ ... })` is the iOS stepper: minus and plus in one capsule,
split by a hairline. A tap steps once as the finger lifts; held, the side starts stepping
after half a second and then every tenth of one until the finger lifts or slides off. A
flick up or down in its first 0.15s scrolls the list under it instead, as UIKit's scroll
views hold a touch back; past that the stepper keeps the touch. A side at its limit dims
and ignores presses. Show the value beside it (iOS puts it on the leading side, 10pt away,
in the secondary color). Material has no counterpart yet.

```zig
var timeout_step: zigui.cupertino.StepperState = .{}; // lives as long as the screen
return zigui.cupertino.stepper(f, .{
    .state = &timeout_step,
    .can_dec = timeout_ms > 0,
    .can_inc = timeout_ms < max_ms,
    .on_dec = less,
    .on_inc = more,
    .on_end = save,
});
```

- To a screen reader the stepper is one adjustable value: `label` names the setting and
  `value` is the text shown beside it; a swipe up or down steps once and runs `on_end`.
- `Stepper`: `state`, `can_dec` / `can_inc` (default true; at least one), `on_dec` /
  `on_inc`, `on_end` (optional: once a press that stepped is over, between frames; save the
  value here rather than on each step of a hold) + `ctx`.
- A press reaches the state after the frame that drew the stepper is gone, so the state
  must outlive frames (a global or a field), and `ctx` too.
- A held side's repeats run while the tree builds: keep `on_dec` / `on_inc` to changing the
  value.
- Measured on iOS 27's UIStepper: 93 x 31pt, a 0.67pt divider 24pt tall, 12.67pt glyphs
  1.67pt thick, the fill the foreground at 7%, a pressed side at about 15%.

## Segmented controls

`zigui.cupertino.segmented(f, .{ ... })` is the iOS segmented control: equal segments in a
capsule track, the selected one under a raised capsule thumb that slides to the next pick
in 0.3s. A tap picks a segment as the finger lifts. A press on the thumb turns it into a
glass lens that follows the finger along the track; let go, it settles into the segment
under it. A flick up or down in the first 0.15s scrolls the list instead, and a finger let
go 44pt above or below the track picks nothing. The caller owns the selection and passes
it back as `selected`. It fills the width it is given. `zigui.adaptive.segmented` takes the
same options and draws this control on iOS and the Material 3 segmented button elsewhere.

```zig
var filter_seg: zigui.cupertino.SegmentedState = .{}; // lives as long as the screen
return zigui.cupertino.segmented(f, .{
    .state = &filter_seg,
    .items = &.{ .{ .label = "All", .detail = "12" }, .{ .label = "Failed", .detail = "3" } },
    .selected = @intFromEnum(filter),
    .on_select = pick_filter, // fn (ctx, index: usize), at the lift, between frames
});
```

- `Segmented`: `state`, `items` (`Segment`: `label`, `detail` a short note in the
  secondary color such as a count, or `dot` a small accent dot; 2 to `segmented_max`),
  `selected`, `on_select` + `ctx`.
- The state must outlive frames (a global or a field), and `ctx` too: the lift reaches
  them after the frame that drew the control is gone.
- The thumb finds its place from the track's width as last laid out: on the first frame it
  sits in its segment, and from then on it slides.
- Measured on iOS 27's UISegmentedControl: a 32pt track (the foreground at 7% on a light
  theme, 11% on a dark one), segments 2pt in from it and 4pt apart, a 28pt thumb (white on
  a light theme) that grows 11pt across and 8.5pt up and down into a clear lens while held,
  13pt labels in the foreground color, the selected one semibold.

### adaptive.segmented

`zigui.adaptive.segmented(f, .{ ... })` is one call for single-select segments: the iOS
segmented control above on iOS, the Material 3 segmented button elsewhere. The options are
`Segmented` (the same as `cupertino.Segmented`), so a screen shared with Android carries no
platform branch.

```zig
var period_seg: zigui.adaptive.SegmentedState = .{}; // lives as long as the screen
return zigui.adaptive.segmented(f, .{
    .state = &period_seg,
    .items = &.{ .{ .label = "Monthly" }, .{ .label = "Yearly" } },
    .selected = app.period,
    .on_select = zigui.on_index(App, pick_period),
});
```

- The Material look: a 40dp pill outlined at 1dp, segments split by the outline and equal
  in width, labels 14sp medium in the foreground color. The selected segment is filled with
  `secondary`, its label in `secondary_foreground`, led by an 18dp check. A tap picks a
  segment; the selected one takes no tap. `detail` shows after the label in the muted
  color, `dot` as a 6dp accent dot.
- The state is the iOS control's; the Material button reads nothing from it.
- `zigui.material.segmented_button` draws the Material one alone.

## Choice marks

`zigui.adaptive.choice(.{ .selected = on })` is the mark that says which card or row among
several is the chosen one, such as a plan card on a paywall. It is visual only: the card or
row around it takes the tap and keeps the selection.

```zig
zigui.row(.{ .pad = .{ .px = 16 }, .gap = .{ .px = 14 }, .cross = .center, .on_click = pick }, &.{
    zigui.adaptive.choice(.{ .selected = app.plan == .monthly }),
    zigui.text("Monthly", .{ .size = 17, .weight = .semi_bold }),
})
```

- iOS: a 22pt circle filled with `primary` holding a 14pt check in `primary_foreground` when
  chosen, an empty 1.5pt ring in the muted color when not.
- Material: the Material 3 radio button, a 20dp ring at 2dp in `primary` (the muted color
  when not chosen) with a 10dp dot at its center when chosen.
- `disabled` fades the mark to half.
- `zigui.cupertino.choice` and `zigui.material.radio` draw one language only.

`zig build adaptive-demo` shows both controls on a light and a dark theme on the desktop
(the Material look); the iOS example's Kit tab shows the cupertino one.

## Banners

`zigui.cupertino.banners(f, .{ ... })` shows in-app feedback the way iOS shows a
notification while the app is open: a glass card drops from behind the top of the screen to
just under the status bar, holds, and goes back up. A swipe up sends it away at once; an
action at its trailing edge ("Undo") runs and closes it. One shows at a time: a newer message
takes the place of an older one. It takes the same `ToastSlot`s as `toasts`, so an app posts
feedback one way and shows it as a banner on iOS and a toast elsewhere. It returns null when
nothing is up; put it in the hud. Material has no counterpart yet: keep `toasts` there.

```zig
var banner_state: zigui.cupertino.BannerState = .{}; // lives as long as the app
if (zigui.cupertino.banners(f, .{
    .state = &banner_state,
    .slots = &app.toasts,
    .top = f.body.origin.y + 1, // just under the status bar
})) |n| layers.append(n);
```

- `Banners`: `state`, `slots`, `top` (where the card rests).
- A message holds 2.6s, 6s with an action. The leading mark is the slot's variant as a
  tinted circle (a check for success, a cross for destructive, a bell otherwise).
- Measured on iOS 27's notification banner: 6pt in from the screen's sides, at least 66pt
  tall, 24pt corners, 15pt text.
- VoiceOver reads each message as it drops in (a destructive one interrupts, the others wait
  their turn), the same words posted again included, and its action is a button.

## Adaptive alerts

`zigui.adaptive.alert(f, .{ ... })` takes the iOS alert's options (`Alert`: title, message,
actions, an optional text field) and shows the platform's own: the iOS alert above on iOS,
Android's alert dialog elsewhere (`zigui.material.alert`). A screen that asks for a name
writes it once.

- Android's dialog, measured on Android 15's AlertDialog (Settings, Device name): the card
  26.5dp in from the screen's sides (at most 560dp wide), 28dp corners, 24dp padding, a 20sp
  title, a 14sp message (each line its own paragraph, a blank line a line's height, as
  TextView breaks it), an 18sp field over an underline (2dp primary while typing), text
  buttons on the trailing edge (14sp medium, at least 64dp wide, primary; destructive in
  the destructive color; disabled at 38%; stacked on the trailing edge, the confirming
  action on top, when their labels don't fit one row), the page dimmed 60%. It fades in
  growing from 90% and fades out. `preferred` changes nothing in its look (Android has no
  filled action in a dialog), but the keyboard's Return runs it, as on iOS; the field has no
  clear button, as Android's has none.
- Like the iOS alert, a tap on the page does nothing, and it sits above the keyboard.
