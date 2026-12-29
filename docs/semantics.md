# Screen readers

zigui draws everything itself, so VoiceOver and TalkBack see no native views. The semantics
layer gives them a tree to read: one element per thing a screen reader can land on (a button,
a line of text, a switch, a dialog), with a role, a label, a value, state and actions, in
reading order.

It costs nothing while no screen reader runs. The tree is built only while a window
*collects*: an assistive technology is on, or the system asked for the tree in the last 30
seconds. Otherwise builders attach no semantics, no walk runs, and nothing is allocated.

## What you get without writing anything

Most of an app reads correctly from its tree alone:

- **A clickable box** (`on_click`, or `on_long_press`) is a button. Its label is every text
  below it, in order, joined with ", ". A clickable box nested inside it stays a separate
  element and is not part of the outer label.
- **A clickable box that holds other controls** (a page that drops the keyboard when tapped
  outside a field) is not a control itself: what it holds reads on its own. Give it a `role`
  if it really is one.
- **A text node** outside a clickable box is a text element.
- **A check, switch or choice mark** inside a clickable box lends the box its role and state:
  a card holding a selected choice mark reads "Monthly, $9 a month, selected, radio button".
- **An icon** is decorative unless it has a `label`. A button holding only an unlabeled icon
  reads the icon's name (`trash`); the lint reports it.
- **A scroll** is a scroll area. Content scrolled up to one viewport past its edges is still
  exposed, so a screen reader can move onto it and scroll it in; further content is not.
- **Section headers** of `adaptive.list_section` (and the cupertino and material ones) are
  headings.
- **Kit widgets** say what they are: `button` (its label, or `a11y_label` for an icon-only one, disabled, busy while loading),
  `text_input` (a text field labeled by its placeholder, its text as the value; a masked
  password has no value in the tree, a revealed one has it, marked `sensitive`), an editable
  `textarea` (a text field named by its `label`; activating
  it focuses it, as a tap does), a read-only `textarea` (a scroll area named by its `label`,
  each row it draws a text element, with up to a view's worth of rows before and after so a
  screen reader moves on through the text and scrolls it; at most 256 rows and 8 KiB of
  them at once, whatever the text's size, and a row that does not wrap is read in pieces of
  a label's length), the tab bar on either platform (`cupertino`'s floating bar and
  `material`'s navigation bar: a tab bar of tabs, the active one selected),
  `tabbar` (each drawn tab a tab named by its title and prefix, "List Posts, GET",
  the active one selected, and its close button "Close List Posts"), segmented controls
  (tabs, the chosen one selected), `adaptive.choice` and `material.radio` (radio marks),
  `adaptive.toggle` (a switch mark), `material.main_switch` (a switch named by its title, on
  or off), `adaptive.button` and the `cupertino` and `material` capsule buttons under it (a
  button named by its label; disabled, it stays a button, marked so and inert, and is the
  same element once enabled), bottom sheets and alerts (modal dialogs, `cupertino`'s
  and `material`'s alike; the Material alert's title is a heading and an action it shows
  disabled is marked so; a sheet's tap
  outside is its dismiss, so VoiceOver's two-finger scrub closes it), `material.app_bar` (its
  back arrow named by `back_label`, else "Back", its title as a heading, a menu title as a
  button, the subtitle, and its actions named by their `label`, else the icon's name), `badge`
  (text), `avatar` (an image named by its initials), `checkbox`, `radio` and `toggle` (their
  label, or the Wire's `a11y_label` when none is drawn, and state, a change as the activation), `slider` (named by its `label`, a value 0 to 1;
  one thumb steps by `step`, else a tenth, on a swipe), `progress` (its value; the indeterminate
  one busy), `toasts` (each a live text where it is drawn, a destructive one assertive, its action a
  button), `dialog` (a modal named by its title, hiding what is behind it: the title as a
  heading, the description, each action a button, escape or back its `on_dismiss`), `menu_overlay` (a modal list hiding
  what is behind it: each drawn row a button, a checkbox or radio with its state, a submenu
  with whether it is open, a section label a heading, its shortcut the value, a disabled row
  marked and inert, escape or back its `on_dismiss`), `cupertino.nav_bar` (back named by `back_label`, else "Back", title, actions by
  `label`), a cupertino switch row (one switch named by its title) and `cupertino.stepper` (an
  adjustable value named by its `label`, showing its `value`).
- **Reading order** is tree order: `row` left to right, `col` top to bottom, `layers` in draw
  order (overlays last).

```zig
zigui.row(.{ .on_click = zigui.on(App, open), .gap = .sm }, &.{
    zigui.icon(.file, .{}),
    zigui.col(.{}, &.{
        zigui.text("GET /users", .{}),
        zigui.text("200 OK - 142 ms", .{ .muted = true }),
    }),
})
// VoiceOver: "GET /users, 200 OK - 142 ms, button"
```

## Saying more

Set `semantics` on any box (`Cfg.semantics`). It takes a pointer; a `&.{...}` literal is
fine, the builder copies it while the window collects and ignores it otherwise.

```zig
// An icon-only button
zigui.col(.{ .on_click = zigui.on(App, clear), .semantics = &.{ .label = "Clear history" } }, &.{
    zigui.icon(.trash, .{ .size = 18 }),
}),

// A filter chip that is on
zigui.row(.{
    .on_click = zigui.on(App, pick),
    .semantics = &.{ .flags = .{ .selected = on } },
}, kids),

// A section header
zigui.text("Recent", .{ .heading = true }),

// A row whose element keeps its identity while rows above it come and go
zigui.row(.{ .on_click = ..., .semantics = &.{ .key = request.id } }, kids),

// Decoration a screen reader should skip
zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{ ... }),
```

- `role` (inferred): `.text .heading .button .link .image .text_field .search_field .checkbox
  .switch_ .radio .tab .slider .progress .list .row .scroll_area .dialog .tab_bar .group`.
- `label` (merged): what it is called; empty on a clickable box merges the texts below it.
- `value` (`""`): its current value ("3 items", "50%", a field's text).
- `hint` (`""`): what activating does, in your app's words (zigui ships no English).
- `flags` (none): `selected`, `disabled`, `busy`, `modal`, `sensitive` (a secret), `masked`
  (a secret drawn as dots; a sensitive element that is not masked is shown in the clear),
  `focused` (holds the keyboard), `checked` and `expanded` (`.none .off .on .mixed`), `live`
  (`.off .polite .assertive`).
- `range` (`null`): `.{ .min, .max, .now }` for a slider or progress.
- `key` (`0`, no key): the item this box stands for, scoping everything below it. Stable (the
  same item gets the same key every frame), non-zero, and unique among the items of one list.
  An app data id, never a position or a label (see Identity).
- `key_derived` (`false`): the key is derived from a position (a row index) or from what the
  element shows (its label), not an item id: it scopes ids but does not say which item the row
  is. `virtual_list` sets it on its default index keys; kit controls set it on theirs.
- `hidden` (`false`): skip this box and everything below it.
- `merge` (inferred): `false`, a clickable box does not take its texts as its label; `true`, a
  plain box does.
- `order_first` (`false`): read before the siblings built ahead of it (a floating bar).
- `screen` (`false`): a navigation page; when a different one is shown, the screen reader
  starts over on it. The page's `key` names it (`adaptive.page` keys by its title and
  `nav_page` by its route, and both set `screen` for you).
- `actions` (from the box): `activate`, `increment`, `decrement`, `dismiss`, `long_press`,
  `ctx`; unset ones fall back to the box's `on_click`, `on_long_press`, `click_ctx`.
- `scroll` (`null`): for a leaf that scrolls what it draws itself, `.{ .y = &offset, .max = m }`:
  its own offset, kept in state that outlives the frame, and how far it goes. Scroll actions
  and a screen reader moving onto a row outside the view then move that offset, as they move a
  `scroll` box's.
- `emit` (`null`): for a custom leaf with several targets inside it, writes them through a
  `Sink`: `add` for a target, `add_row` for a row of a list the leaf scrolls itself (the row's
  `key` keeps its id steady while the list moves, and only what is inside the given view
  counts as visible). A read-only `textarea` is built this way: `kit.textarea.emit_rows` is
  its `emit` and `kit.textarea.scroll_max` the maximum of its `scroll`.

`Txt.heading` marks a heading. `IconOpts.label` names an icon.

Strings (`label`, `value`, `hint`) are read when the frame is drawn, after your view returns,
and copied then. They must live until the end of the frame: a literal, your state, or the
frame arena (`f.arena`), never a buffer on your view function's stack.

A `modal` element (a sheet, an alert, a dialog; its role defaults to `.dialog`) hides
everything built before it while it is up, the way it already takes the input. What is built
after it (a toast in the hud) stays readable.

`zigui.semantics.announce("Copied", .polite)` speaks a message that has no element.

`zigui.semantics.building()` is true while the frame being built collects the tree. A box's
`semantics` is dropped when it does not, but its fields are still evaluated: wrap a label that
costs something to make (a formatted sentence) in `if (zigui.semantics.building())`.

## Activation

When a screen reader activates an element, zigui runs, in order: its `actions.activate`, the
box's `on_click`, or else a tap at the center of the element's visible part, through the same
dispatch a finger uses, and only if that element is the topmost one there. So a control that
only registers a hit box inside its own drawing still works. A disabled or busy element, one
under an open modal, one on a page mid-transition, and a container (text,
heading, dialog, group, list, scroll area, tab bar) do not activate: a dialog's tap outside
is its `dismiss`, not its activation. So a clickable box keeps a control role (`.button`,
`.link`, `.row`, ...) when you set one.

Actions run between frames, against the last frame's tree, like taps do. If the window built
another frame without collecting since, the action is refused and the screen reader retries.
An action is also refused when the element's id now names something other than what the screen
reader last read (see Identity): an unkeyed "Cancel" whose id an inserted "Delete" took is not
pressed as "Delete".

## Identity

An element's id is derived from its role and its position among the elements of the same role
in its *scope*. A scope starts at a box with a `key`, at each `scroll`, and at the root. So:

- a label change keeps the id ("Save" becoming "Saving" keeps VoiceOver on it);
- a keyed row keeps its id when rows are inserted above it;
- an unkeyed element moves to another id when an element of the same role appears before it
  in its scope. Nothing breaks, but the screen reader may lose its place, and an action on the
  old id is refused (see Activation): key list rows.
- kit controls key themselves: a `button` and an alert action by their label, tabs and
  segments by their index, a list tile by its `key` (the record's id) or else its title. All but
  a list tile's `key` are derived keys (`key_derived`): they keep ids steady, they do not name an
  item.
- a `text_input` is keyed by its `TextField`'s address: keep each item's `TextField` at a stable
  address (in the item's own state, not a slot reused by whatever row sits there), or its id and
  the text VoiceOver is editing follow the slot instead of the item.
- inside a `scroll`, ids follow the position in the tree, so content scrolled far away (and
  left out) does not move the ids of what is on screen.

**Key per-item rows by the item, never by position or label.** A row that stands for a record
(an invoice, a request, a contact) gets `.semantics = &.{ .key = record.id }` (a string id:
`zigui.semantics.key_of(record.id)`) (a list tile:
`.key = record.id`); a `virtual_list`
gets `.key = fn (key_ctx, index) u64` returning the id of the item at `index` (without it, rows
are keyed by index). Then a Delete held by VoiceOver in row "Invoice 42" still deletes invoice
42 after a row is inserted above it. A position or a label is not an identity: two rows can
share a title, and an insert moves every position. Unkeyed identical rows ("New Request",
"New Request") cannot be told apart, so a screen reader's action on one is refused rather than
risk the other; keys make them work. Keys must be stable, non-zero and unique per item (0 is no
key); a Debug build's semantics lint reports a key used twice in one scope.

A `virtual_list` exposes only the rows it builds (the visible ones plus its overscan); a
screen reader reaches the rest by scrolling.

## Cost

| | Screen reader off | On |
|---|---|---|
| Node | 328 B, unchanged | unchanged |
| A node's out-of-line extra (only nodes that set a rare field have one) | 8 B more | the same |
| A box with `.semantics` | nothing attached | one copy in the frame arena |
| Per frame | one flag test per region | a walk of the laid-out tree, a diff |
| Memory | 0 | about 200 KiB per window, allocated once, fixed caps |

The caps: 1024 elements and 32 KiB of label text a frame. Past them elements are dropped and
the lint says so. `-Dsemantics=false` compiles the layer out entirely.

## Checking it

`ZIGUI_DEBUG=semantics` (desktop) or `adb shell setprop debug.zigui semantics` (Android) turns
collection on without a screen reader, outlines each element with its role and label, and logs
the tree once per change as one JSON line per element:

```
semantics dump begin: 3 elements, modal -1, transient false
{"i":0,"id":81266130,"p":-1,"role":"heading","label":"History",...}
{"i":1,"id":1729370612,"p":-1,"role":"button","label":"GET /users, 200 OK",...}
semantics lint: unlabeled button at 12,80 44x44 reads as trash
semantics lint: tap target with no element at 300,12 32x32
semantics dump end
```

The lint reports actionable elements with no label of their own, hit boxes no element covers,
id collisions, item keys used twice in one scope, and drops past the caps.

A `sensitive` element's value is never written to the dump, shown on screen or not: its line
carries `"value":"(secret)"` when the field holds something and `"value":""` when it is empty.
Every line ends with `"sens"` and `"mask"`, true for a sensitive and for a masked element.
Text an app draws as plain text elements is written as it is, so mark a field that holds a
secret with the kit's password kind rather than drawing it as text.

In tests, `zigui.testing.Layout.collect_semantics()` builds the tree of the last layout without
a window; read it through `t.semantics_state.snapshot()`.

## Platforms

The tree is platform-neutral (`src/semantics.zig`). Each platform has a bridge that hands it to
the system's accessibility API. A platform without a bridge yet builds the tree only under the
`semantics` debug toggle.

- iOS: UIAccessibility, through the Metal view's `accessibilityElements`. On for VoiceOver,
  Switch Control, or any query.
- Android: an AccessibilityNodeProvider on `ZiguiA11y`, a View that fills the window and draws
  nothing. On for TalkBack (touch exploration), Switch Access, or any query.
- Web: invisible elements with ARIA roles over the canvas. On once the user presses the button
  that a screen reader finds before the app ([web.md](web.md#screen-readers)).
- macOS, Linux, Windows: planned.

Any query includes Voice Control, the Accessibility Inspector and `idb`. On iOS the elements are
a flat list in reading order. VoiceOver's double tap activates, swipe up or down runs an
element's increment or decrement, the two-finger scrub dismisses a sheet, three-finger swipes
scroll, and moving onto an element scrolled out of view scrolls it in. A focused text field is
the real `UITextField` in its place, so VoiceOver edits it like any UIKit field. A secret
behind its dots has no value; one shown on screen is read out like the text it is, though a
change to it is never announced by itself.

`idb ui describe-all` on a simulator lists what VoiceOver gets; the first call turns the tree
on, so run it twice.

On Android each element is a virtual view of the host, nested as the tree is, with the widget
class TalkBack names it by (`android.widget.Button`, `Switch`, `EditText`, ...). No class reads
as a tab, so a tab's role description says "Tab" (in English for now), and its value, a count,
follows its label instead of leading it as a state would. TalkBack orders siblings by where
they sit on screen, so each node names the sibling it follows (`setTraversalAfter`) and the
tree's order holds: a bar laid over a list's foot is read after the list. A scroll area a
service scrolled reports it (`TYPE_VIEW_SCROLLED`) once the next frame has drawn: TalkBack
scrolls a list when the reader steps past its last row in view and waits for that report
before it moves onto the rows that came into view. Exploring by
touch reads the element under the finger: NativeActivity takes the input, so touch exploration's
hovers reach native, which tells the view what is under them. TalkBack's double tap activates,
its scroll actions page a scroll area or step a slider, and moving onto an element scrolled out
of view scrolls it in. A field being edited on one line is the activity's real `EditText` in its
place, so TalkBack edits it like any Android field: it moves the cursor by character or word
(the kit draws the caret where it lands), reads a password as dots, and goes back to the field's
node when editing ends. A multi-line editor stays a node of its own. NativeActivity owns the
surface, so the system's cursor never shows on it: zigui rings the element TalkBack is on
itself, a 3 pt stroke in the theme's `primary` that follows the element's corners, at least 4 pt
round (`semantics.set_ring`, for any bridge whose platform draws no cursor). Changes reach the
services as content-change events: the window's when the structure changed, a node's when its
label, value or state did, a live node's so TalkBack reads it. A new screen starts the reader on
its first stop (a sheet's, past its panel); a container with nothing to say is no stop.
`announce` is read through a live region that is a node of the tree for six seconds, long enough
to be read and not landed on later. Any service that reads the screen counts as a query: Voice
Access, `uiautomator`, the Accessibility Scanner. So does a service that is no reader but stays
on and reads the screen now and then (an automation app, say): each read keeps the tree on for
30 s, and it stays on while the reads keep coming. On the phone emulator that costs the frames
that draw 23 to 33 us each (median; 54 us at the 95th percentile), building and diffing 8 to 16
elements in a ReleaseSmall app; an idle window draws nothing and pays nothing.
`adb shell uiautomator dump --compressed /sdcard/u.xml` lists what TalkBack gets; the first call
turns the tree on, so run it twice.

A secret is a field of kind `.password`, and what a service gets of it depends on whether it
is masked. Masked (bullets on screen), it has no value in the tree at all, and while it is
edited the real `EditText` in its place has a password input type: the keyboard neither learns
nor suggests it and TalkBack echoes each character as a bullet. Revealed (the text shown on
screen, as a recovery phrase or a pasted link is, so that it can be checked), its value goes
to accessibility tools only, so a screen-reader user can review what a sighted user reads:
the node, and the real `EditText` while it is edited (a visible-password type), are
data-sensitive on API 34 and later, which keeps the value from services that are not
accessibility tools; below 34 the value is left out unless touch exploration runs. The edits
typed into a revealed secret (with their text) follow the same rule.

## Writing a bridge

A bridge lives in `src/platform/<os>/semantics_bridge.zig` and is picked in `semantics.zig`
(`const bridge`). Everything runs on the UI thread. It exports three functions:

- `attach(st: *State)`: called on a window's first frame. Register for the platform's
  screen-reader status and call `set_signal(st, on)` now and on every change. Keep `st`
  (one per window; `st.bridge_ctx` is yours for a per-window object).
- `publish(st: *State, change: *const Change)`: called at the end of a collecting frame when
  something changed, at most every 100 ms. Map it to the platform's notifications:
  - `structure`: elements came, went or reordered;
  - `screen`: a modal opened or closed, or the navigation page changed; `focus` is the element
    to move to;
  - `changed[0..changed_count]`: ids whose label, value or state changed
    (`changed_overflow`: too many, treat as structure);
  - `live[0..live_count]`: live elements to read out;
  - `announce`: speak `st.announcement()`.
  Structure and screen changes are held while a navigation transition is mid-way.
- `detach(st: *State)`: the window is closing.

A bridge that has to push positions, as no one asks it for them, can also export
`drawn(st: *State)`: called at the end of every collecting frame, also when nothing changed.

To answer the system's queries:

- `note_query(st)` on every read: it keeps collection on for 30 s, so a client the platform
  cannot detect (Voice Control, an inspector) still gets a tree. The first query of a window
  that was not collecting gets an empty tree; the next frame fills it and publishes a
  `structure` change.
- `st.snapshot()` gives the table. `exposed()` is what to show (from the last modal on);
  elements are in reading order with `parent`, `first_child`, `next_sibling` indices; read
  strings with `string(e.label)` (UTF-8, not NUL-terminated). `rect` is the element in window
  points, `clip` its visible part (zero size: scrolled off; expose it as not visible).
  `st.find(id)` looks an element up by id between frames.
- `perform(st, id, action, identity)` for `activate`, `increment`, `decrement`, `dismiss`,
  `long_press`, `scroll_forward`, `scroll_backward`, and `show` (scroll an element into view
  when the screen reader moves onto it). True if it ran; it marks the window dirty, and the
  bridge wakes its loop if the platform pauses it when idle. After a scroll the table is stale
  until the next frame and further actions return false. Elements before `exposed_start()`
  (under a modal) never act.
- **The identity check.** Each element carries `identity`: a hash of its role, its label, the
  nearest item key above it (a key marked `key_derived` does not count), and for a control
  the text of the row around it (the nearest ancestor, up to four levels and not past a box of
  more than eight children, with text besides controls). It is what the user was told the
  element is: "Delete" in "Invoice 42" differs from "Delete" in "Invoice 43". Ids can move (an
  unkeyed control's id goes to whatever now sits at its position), so the bridge stores the
  identity next to the id every time it hands the element's label or role to the platform (iOS:
  in the element object when VoiceOver reads its label or traits; Android: when
  `createAccessibilityNodeInfo` builds the node), and passes the stored value to `perform`.
  `perform` refuses when the element's current identity differs, and also when that identity is
  carried by more than one element of the table (identical unkeyed rows): it refuses rather than
  guess. The platform then re-reads the element. Never pass the current identity from the table:
  that defeats the check.
- `hit_test(st, x, y)` returns the topmost exposed element under a point (touch exploration).

Role mapping is the bridge's; keep it a comptime table with a test. On Android, never hand a
`sensitive` element's value to a service that is not an accessibility tool
(`setAccessibilityDataSensitive` on API 34+; below 34 withhold the value unless touch
exploration is on).
