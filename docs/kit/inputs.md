# Inputs

Form controls: `input` / `text_input` / `text_editable`, `textarea`, `code_input`, `checkbox`,
`radio`, `toggle`, `toggle_group`, `slider`, `select`. They return `*zigui.Node`,
so they nest in `col` / `row` / `grid` like any node. No allocator, theme, or paint
to pass; the frame supplies them.

Most are stateful: the cursor, focus, drag geometry, and open/closed state live in
a struct you own. Keep it in your app struct, pass a pointer, and read the value
back. The pointer is the identity, so reorder widgets freely.

Callbacks are wrapped, never bare. `.on_change = zigui.on(App, f)` for a plain
click, `.on_id(App, f)` for an id, `.on_at(App, f)` for a slider's index+value,
`.on_delta(App, f)` for a scroll step. The handler takes your state by pointer:

```zig
fn toggle_terms(app: *App) void { app.cb_terms = !app.cb_terms; }
```

## Text input

Single-line field. You own a `zigui.TextField`; `text_input` draws the box and
drives the shared native editor while focused. Read the typed value with
`field.slice()`, seed it with `field.set(text)`.

```zig
const App = struct {
    name: zigui.TextField = .{},
    focused: bool = false,
};

fn focus(app: *App) void { app.focused = true; }

fn view(f: *zigui.Frame, app: *App) *zigui.Node {
    return zigui.text_input(&app.name, .{
        .placeholder = "Project name",
        .focused = app.focused,
        .id = 1,
        .on_focus = zigui.on(App, focus),
    });
}
```

`text_input(field: *TextField, o: TextInputOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `placeholder` | `[]const u8` | `""` | muted text shown while empty |
| `a11y_label` | `[]const u8` | `""` | what a screen reader names the field when its name is drawn outside it (a label above, no placeholder); never drawn |
| `size` | `kit.Size` | `.default` | `sm`, `default`, `lg`, `icon`, `icon_sm` |
| `focused` | `bool` | `false` | drives the box ring + activates the native editor |
| `id` | `u32` | `1` | distinct per field so the singleton editor re-seeds when focus moves |
| `on_focus` | `?FocusFn` | `null` | fires on click; set your focus flag here |
| `invalid` | `bool` | `false` | destructive error border |
| `kind` | `InputKind` | `.text` | `.text`, `.number`, or `.password` (see below) |
| `keyboard` | `Keyboard` | `.text` | what the field holds, for a soft keyboard (see below) |
| `password_manager` | `bool` | `true` | a password manager may fill the field and offer to save it; turn it off for a secret that is the app's own (see below) |
| `ctx` | `?*anyopaque` | `null` | focus-callback context; defaults to the run state (pass a per-cell ctx for a grid of fields sharing one `on_focus`) |
| `font_family` | `?[]const u8` | `null` | editor font; null keeps the theme UI font (pass a mono family for a URL / code field) |
| `font_size` | `?f32` | `null` | the text's size, idle and editing; null keeps the theme's (iOS search fields use 17) |
| `spans` | `[]const TextSpan` | `&.{}` | inline token colouring of the value while editing (e.g. `{{var}}` in a URL); overlay backends |

The field is one editor across the app, so each `text_input` needs its own `id`.
A click that misses every field should blur; wire it on the enclosing container:

```zig
fn blur(app: *App) void { app.focused = false; }

zigui.col(.{ .grow = 1, .on_click = zigui.on(App, blur) }, &.{ ... })
```

While a `text_input` is focused it keeps the keyboard, even when a click lands elsewhere in
the window, so it can stay focused while you switch a tab under it. When another editor (a
`textarea`) takes focus, blur the input in the same handler, or the keys keep going to it.

`TextField`:

| Field | Type | Default |
|---|---|---|
| `buf` | `[4096]u8` | `undefined` |
| `len` | `usize` | `0` |
| `scroll` | `f32` | `0` |

`scroll` is how far the focused field's text is scrolled left, in points, on the platforms
where the kit draws the focused field (Linux, Android, Windows). The kit keeps it between
frames and moves it only when the caret would leave the box; an app has no need to set it.

On Windows and desktop Linux the kit also takes the pointer in a focused field: a press places
the caret under it, a drag selects (and scrolls when held past an edge), Shift with a press
extends the selection, a double press takes a word and a triple press the whole value. A word
stops at a space and at `/ ? & = . : #`, so a URL's parts select one at a time; in a password
field a double press takes everything. macOS and iOS use the system's field, and Android its
own taps.

A field holds 4096 bytes of UTF-8. The platform's own field is held to the same size while it
is typed in: a character typed or pasted past it is taken out again, so the field never shows
text the app does not keep. On iOS and Linux an insert that does not fit is refused whole; on
iOS and macOS an input method's composition is held when it is committed. The
Android editor is not held: there the app reads the text cut to the buffer at a whole character.
A value set from code is cut to the buffer at a whole character.

Methods: `slice() []const u8` (the typed value), `set(text: []const u8) void`.

### Password & number fields

`keyboard` tells a soft keyboard what the field holds: `.text` (prose, with suggestions),
`.url` (Android's URI layout, no suggestions, Return reads Go), `.plain` (code: no
suggestions, nothing corrected). Desktop backends ignore it.

`kind` switches the field's behaviour:

- `.password` masks the value: bullets when idle, a secure native editor when
  focused (`NSSecureTextField` on macOS), and it never reaches the clipboard. Add
  a show/hide eye by passing `on_reveal_toggle` and driving `reveal` (caller-owned):

  ```zig
  zigui.text_input(&app.pw, .{
      .kind = .password,
      .reveal = app.show_pw,
      .on_reveal_toggle = zigui.on(App, toggle_show_pw),
  })
  ```

  A screen reader hears the eye as a button named "Show password" or "Hide password", and a
  press script can press it by that name.

  On macOS and Linux, text copied or cut out of a shown password field goes to the clipboard
  the way `napi.clipboard.write_sensitive` writes it, so clipboard history leaves it out. A
  masked field copies nothing.

  A password field is a login field to the platform unless told otherwise. For a secret that
  belongs to the app alone and is no login (a recovery phrase, an invite link) pass
  `.password_manager = false`: a backend that tells the platform what a field is for reads
  it as the field starts editing, so that no manager fills the field or offers to save it.
  On iOS the field then gets no password content type, so the keyboard's password bar stays
  away. Android never offers the kit's editor to autofill, whatever the option says, since
  one editor serves every field.

- `.number` rejects non-numeric keystrokes. Pass `on_increment` / `on_decrement`
  to render the stepper buttons.

### Inline completion

For a `{{var}}` / autocomplete popup anchored at the caret, set `caret_out` (a
window-abs caret rect `[x, y, w, h]`) and `caret_index_out` (the caret's byte
offset). Both are written every focused frame on overlay backends (Linux);
native-painted fields (macOS / Windows) leave them until their native side reports
the caret. Read them the next frame (like a node's `rect_out`) and drive the
popup through the [text-field completion seam](../input.md#text-field-completion).

### Editable text

Click-to-edit label: idle is plain text, focused becomes an input box driving the
same native editor. Same `TextField`, same `id` rules.

`text_editable(field: *TextField, o: EditableOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `placeholder` | `[]const u8` | `""` | shown while empty |
| `focused` | `bool` | `false` | swaps the label for the input box |
| `id` | `u32` | `1` | per-field editor id |
| `on_focus` | `?FocusFn` | `null` | fires on click |

```zig
zigui.text_editable(&app.title, .{
    .placeholder = "Click to edit",
    .focused = app.focus == 4,
    .id = 4,
    .on_focus = zigui.on(App, focus_edit),
})
```

### Read-only / disabled input

`input` is the stateless variant: you pass the string directly, no `TextField`.
Use it for a fixed value or a disabled/invalid display.

`input(value, placeholder, size: kit.Size, w: InputWire) *Node`

| Field | Type | Default | Meaning |
|---|---|---|---|
| `on_focus` | `?FocusFn` | `null` | click report |
| `focused` | `bool` | `false` | ring + editor |
| `disabled` | `bool` | `false` | dims, suppresses the focus hitbox |
| `invalid` | `bool` | `false` | destructive border |
| `rect_out` | `?*[4]f32` | `null` | laid-out rect, written when focused (anchor a popup) |

```zig
zigui.input("Cannot edit this", "", .default, .{ .disabled = true })
zigui.input("not-an-email", "", .default, .{ .invalid = true })
```

## Textarea

Multi-line editor that shapes its own glyphs (no native NSTextView). You own a
`zigui.kit.textarea.TextAreaState`, which holds the caret, selection, undo history,
and a `TextBuffer` pointing at your backing array. The struct can't point its
`TextBuffer` at its own bytes through a by-value init, so seed it on first render.

```zig
const ta = zigui.kit.textarea;

const App = struct {
    body: ta.TextAreaState = undefined,
    body_buf: [4096]u8 = undefined,
    seeded: bool = false,
};

fn seed(app: *App) void {
    if (app.seeded) return;
    const init = "Edit me.";
    @memcpy(app.body_buf[0..init.len], init);
    app.body = .{ .buf = .{ .bytes = &app.body_buf, .len = init.len } };
    app.seeded = true;
}

// Loading other text later: reset, not a new state.
fn load(app: *App, text: []const u8) void {
    @memcpy(app.body_buf[0..text.len], text);
    app.body.reset(.{ .bytes = &app.body_buf, .len = text.len });
}

// When the editor goes away for good.
fn drop(app: *App) void {
    app.body.deinit();
}

fn focus(app: *App) void { app.body.focused = true; }

fn view(f: *zigui.Frame, app: *App) *zigui.Node {
    seed(app);
    return zigui.textarea(&app.body, .{ .on_focus = zigui.on(App, focus) });
}
```

`textarea(state: *TextAreaState, o: TextAreaOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `spans` | `[]const TextSpan` | `&.{}` | coloured runs (a syntax highlighter); empty = plain |
| `span_fn` | `?SpanFn` | `null` | spans for the rows in view only, asked for each drawn frame (see below) |
| `height` | `f32` | `132` | box height; the editor scrolls internally |
| `grow` | `f32` | `0` | `> 0` fills the flex parent's main axis instead of `height` (no one-frame measure lag) |
| `read_only` | `bool` | `false` | view-only; keys don't mutate |
| `wrap` | `bool` | `true` | soft-wrap long lines to the view width |
| `bordered` | `bool` | `true` | draw the box border; `false` for a bare embedded pane |
| `line_numbers` | `bool` | `false` | a logical-line gutter |
| `code_edits` | `bool` | `false` | bracket match + auto-close/indent + Tab/Shift-Tab indent (see below) |
| `comments` | `CommentSyntax` | `.{}` | line and block comment markers for the comment toggles (needs `code_edits`) |
| `folding` | `bool` | `false` | fold chevrons for multi-line `{...}` / `[...]` (needs `line_numbers`) |
| `match_ranges` | `[]const [2]u32` | `&.{}` | find-highlight bands (byte ranges) |
| `active_match` | `i32` | `-1` | index into `match_ranges` drawn brighter (the current hit) |
| `font_family` | `[]const u8` | `"SF Mono"` | editor font family |
| `font_size` | `f32` | `13` | editor font size |
| `label` | `[]const u8` | `""` | what a screen reader calls an editable textarea (a text field); a read-only one is not one |
| `caret_out` | `?*[4]f32` | `null` | window-abs caret rect, for anchoring a completion popup |
| `completion` | `?*Completion` | `null` | inline-completion popup nav state (see below) |
| `snippet` | `?*Snippet` | `null` | active snippet tabstop nav state (see below) |
| `on_focus` | `?FocusFn` | `null` | fires on click |

State you read/write directly on the struct:

| Field | Type | Meaning |
|---|---|---|
| `buf` | `TextBuffer` | the editable bytes; `buf.slice()` is the text |
| `caret` | `usize` | caret byte offset (a UTF-8 lead boundary) |
| `focused` | `bool` | set it to focus; clear it (and your other areas) to blur |
| `full` | `bool` | the last insert hit the backing capacity (show a cap hint) |
| `alloc` | `std.mem.Allocator` | where the line, row and fold tables come from; defaults to the allocator the runtime gives windows |

The state's line, row and fold tables are sized to the text: they grow as it grows and
give memory back when it gets much shorter, so a body of any length is indexed whole.

- To load new text into an editor, call `state.reset(buffer)`: it starts the caret,
  selection, undo and folds over and keeps the table memory for the new text. Assigning a
  fresh `TextAreaState` over a used one leaks its tables.
- Call `state.deinit()` once, when the editor goes away for good. After it the state may be
  rendered again (the tables grow back).
- A state copied by value shares its tables with the original: deinit only one of them,
  and don't keep using the other after.
- If the allocator fails, the editor keeps working on the lines its tables already hold and
  leaves the rest of the text unshown; nothing crashes.

On Android and iOS a focused, editable textarea raises the soft keyboard by itself; see
[android.md](../android.md#typing) and [ios.md](../ios.md#typing).

`TextBuffer`: `bytes: []u8` (your backing store), `len: usize`, `edit_seq: u64`
(bumps on every edit; gate a re-tokenise on it). Methods: `slice()`,
`insert_bytes(at, text)`, `delete_range(start, end)`, and `changed_since(seq) ?usize`:
the lowest byte offset any edit since `seq` changed (text before it is as it was then),
`maxInt(usize)` when nothing changed, or null when that is no longer known (more than
`EDIT_RING` = 64 edits ago, or a seq from before a `reset`), in which case start over. Each
reader keeps the `edit_seq` it last saw, so several (a highlighter, a hover, find) never hide
a change from one another. `reset` gives the new text a seq past every one the old had.

### Highlighting a long text

`spans` colours the whole text, which a highlighter must recompute from the start and hold
in full. For a long body pass `span_fn` instead:

```zig
fn spans_in_view(ctx: ?*anyopaque, text: []const u8, from: usize, to: usize) []const ta.TextSpan
```

The editor calls it once per drawn frame with the bytes `[from, to)` of the rows in view and
draws what it returns: spans sorted by start, non-overlapping, inside the window, from
storage you own and keep until your next call. `ctx` is the textarea's `ctx`. It is not
called on frames the editor doesn't draw and asks for no redraws, so an idle editor costs
nothing. A highlighter that keeps its lexer state every few KB (dropping the states past
`changed_since` after an edit) colours any length in time proportional to the window.

`TextAreaState` methods for programmatic edits (find/replace, go-to-line,
snippet insert): `goto(off)` moves the caret and scrolls it into view, opening any folds
that hide it, nested ones too (`reveal(off)` opens them alone);
`replace_range(a, b, text)` swaps bytes `[a, b)`; `insert_at_caret(text)` inserts
at the caret. These keep undo history and the line index consistent.

`TextSpan` for highlighting (caller sorts by `start`, non-overlapping):

| Field | Type | Default |
|---|---|---|
| `start` | `u32` | required |
| `end` | `u32` | required |
| `color` | `Rgba` | required |
| `weight` | `FontWeight` | `.normal` |

```zig
field(zigui.textarea(&app.json, .{
    .spans = app.spans[0..app.span_n],
    .on_focus = zigui.on(App, focus_json),
}))
```

### Code editor

Set `code_edits = true` for editor behaviours: bracket-pair match highlight,
auto-close and skip of brackets/quotes (with pair-aware backspace), Enter
auto-indent, and Tab / Shift-Tab to indent or dedent. Add `line_numbers` for a
gutter and `folding` to collapse multi-line `{...}` / `[...]` blocks. Word and
document caret jumps work regardless (Cmd/Option+arrow on macOS, Ctrl+arrow /
Ctrl+Home/End elsewhere).

Give `comments` the language's markers to turn on the comment toggles. Cmd+/ (Ctrl+/ on
Windows and Linux) comments out every non-blank line the selection touches, at the
shallowest indent among them, and takes the marker back off when all of them already have
it. Cmd+Option+/ (Ctrl+Alt+/ on Linux, Ctrl+Shift+/ on Windows, where Ctrl+Alt is AltGr)
wraps the selection in a block comment, unwraps one, or opens an empty block at the caret.
Each toggle, like Tab over many lines, is one undo step that stores only what each line
lost and gained (a few bytes a line, so some 450 lines fit; past that the edit stands but,
as with a very large paste, can't be undone), and a buffer too full for all of it is left
as it was.

```zig
.comments = .{ .line = "//", .block_open = "/*", .block_close = "*/" },
```

With a mouse, a double press selects a word and a triple press the line, and a drag that
follows grows the selection from it. In a code editor a double press inside a `"..."`
string, or on one of its quotes, selects the whole string between the quotes, so a JSON
value can be pasted over in one go.

On a touch screen a finger drag scrolls the text. A tap places the caret (and reports
`on_pick`) when the finger lifts, and a press held still takes the word or string under it
the way a double press does, with a drag that follows growing the selection. On Android a
flick coasts on and eases to a stop, and a press on the moving text only stops it. `on_pick`
gets the byte of the char under the pointer, with a mouse as with a finger.

There is no built-in find UI; you drive it. Highlight matches by handing byte
ranges to `match_ranges` and the current one to `active_match`; jump to a match or
a line with `state.goto(offset)`; do a find/replace with `state.replace_range`.

```zig
zigui.textarea(&app.code, .{
    .code_edits = true,
    .line_numbers = true,
    .folding = true,
    .match_ranges = app.hits[0..app.hit_n],
    .active_match = app.active_hit,
    .font_family = "SF Mono",
})
```

### Inline completion & snippets

`completion` and `snippet` are caller-owned nav-state hooks. While a `Completion`
is `open`, the editor routes Up/Down/Enter/Tab/Esc to popup navigation instead of
the caret; you read `commit` / `dismiss` and consume them. Enter with the primary
modifier (Cmd or Ctrl) is not a pick: it reaches the app as its own shortcut, with the
popup still open for the app to close. While a `Snippet` is
`active`, Tab / Shift-Tab / Esc drive tabstops instead of indent. Anchor the popup
with `caret_out`.

| `Completion` | `open`, `count`, `selected`, `commit`, `dismiss` |
|---|---|
| `Snippet` | `active`, `next`, `prev`, `cancel` |

## Code input

`code_input` takes a short code (a pairing or one-time code) in a row of boxes, one character
each, with a dash between groups. Typing comes from the key queue like the textarea's, so a
hardware keyboard, the Android soft keyboard and Cmd/Ctrl+V all fill it the same way. The caller
owns a `CodeInputState`.

```zig
var code: zigui.CodeInputState = .{};

fn crockford(ch: u8) ?u8 {
    if (!std.ascii.isAlphanumeric(ch)) return null;
    return switch (std.ascii.toUpper(ch)) {
        'O' => '0',
        'I', 'L' => '1',
        else => |u| u,
    };
}

zigui.code_input(&code, .{
    .length = 6,
    .group = 3, // reads ABC-123
    .accept = crockford, // rewrite or drop each typed byte
    .size = .lg, // .default is 36x44 boxes, .lg is 44x52
    .center = true, // centre the boxes in the width it gets
    .invalid = refused, // red borders
    .reveal_below = 64, // the soft keyboard also keeps this much under the boxes in view
    .on_submit = zigui.on(App, send), // Enter, including the Android keyboard's
    .on_change = zigui.on(App, edited),
});
```

- `accept` runs on every typed or pasted byte. Return the byte to store, or null to drop it.
  The default keeps letters and digits, upper-cased. A paste like `" abc-123 "` lands as `ABC123`.
- `code.paste(length, accept)` fills it from the clipboard for a Paste button, and returns false
  when nothing usable was there. On Android, only read the clipboard on a tap like this.
- Backspace deletes the last character. Cmd/Ctrl+Backspace clears all of it. Escape blurs.
- A tap focuses it, and a press anywhere else blurs it. `code.slice()` is the code, and
  `code = .{}` resets it and drops focus.
- When the code is complete, the last box keeps the focus ring. Typing more is ignored.

## Checkbox, radio, toggle

Three stateless leaves over the same `Wire`. You hold a `bool`, pass it in, and
flip it in `on_change`. The next frame's tree reflects the new value.

```zig
zigui.checkbox(app.cb_terms, "Accept terms and conditions", .{
    .on_change = zigui.on(App, toggle_terms),
})
zigui.radio(app.pick == 0, "Default", .{ .on_change = zigui.on(App, pick0) })
zigui.toggle(app.wifi, "Wi-Fi", .{ .on_change = zigui.on(App, toggle_wifi) })
```

Signatures:

- `checkbox(checked: bool, label: []const u8, w: Wire) *Node`
- `radio(selected: bool, label: []const u8, w: Wire) *Node`
- `toggle(on: bool, label: []const u8, w: Wire) *Node` (the switch primitive)

`Wire`:

| Field | Type | Default | Meaning |
|---|---|---|---|
| `on_change` | `?ClickFn` | `null` | fires on toggle; flip your bool here |
| `a11y_label` | `[]const u8` | `""` | what a screen reader announces when the control has no drawn label (a row's checkbox beside the row's own text); never drawn |

Radio is a group by convention: one `bool` per option, derived from one selected
index. There's no group widget; you write `selected = app.pick == i`.

## Toggle group

A row of two-state buttons: a segmented single-select (alignment) or an
independent multi-select (bold / italic / underline). Each item owns its pressed
flag and toggle handler; the group only styles them.

`toggle_group(items: []const ToggleGroupItem, o: ToggleGroupOpts) *Node`

| `ToggleGroupItem` | Type | Default | Meaning |
|---|---|---|---|
| `label` | `[]const u8` | `""` | button text (or empty for an icon-only button) |
| `icon` | `?Icon` | `null` | leading icon |
| `on` | `bool` | `false` | pressed state |
| `on_toggle` | `?ToggleFn` | `null` | fires on press; wrap with `zigui.on(State, f)` |
| `ctx` | `?*anyopaque` | `null` | handler context (defaults to the run state) |

| `ToggleGroupOpts` | Type | Default | Meaning |
|---|---|---|---|
| `variant` | `ToggleVariant` | `.default` | button style (as `toggle_button`, e.g. `.outline`) |
| `size` | `kit.Size` | `.default` | `sm`, `default`, `lg` |
| `connected` | `bool` | `false` | joined segments (shared borders) vs separate buttons |

```zig
// single select: derive each item's `on` from one selected index
zigui.toggle_group(&.{
    .{ .icon = .align_left,   .on = app.align == 0, .on_toggle = zigui.on(App, align0) },
    .{ .icon = .align_center, .on = app.align == 1, .on_toggle = zigui.on(App, align1) },
    .{ .icon = .align_right,  .on = app.align == 2, .on_toggle = zigui.on(App, align2) },
}, .{ .variant = .outline, .connected = true })

// multi select: each item flips its own bool
zigui.toggle_group(&.{
    .{ .icon = .bold,      .on = app.bold,      .on_toggle = zigui.on(App, t_bold) },
    .{ .icon = .italic,    .on = app.italic,    .on_toggle = zigui.on(App, t_italic) },
    .{ .icon = .underline, .on = app.underline, .on_toggle = zigui.on(App, t_underline) },
}, .{ .variant = .outline })
```

## Slider

Drag or click to pick values in `[0, 1]`. You own two things: a value slice (the
positions) and a `SliderState` (a per-frame geometry snapshot the drag reads,
one per slider so two never clobber each other). The kit maps the hit to the
nearest thumb and reports `(index, value)`; you store `values[index] = value`.

The value count decides the shape: one value fills `0..v`, two is a range
(`min..max`), three or more is multi-thumb.

```zig
const App = struct {
    single: [1]f32 = .{0.5},
    range: [2]f32 = .{ 0.2, 0.7 },
    st_single: zigui.kit.slider.SliderState = .{},
    st_range: zigui.kit.slider.SliderState = .{},
};

fn set_single(app: *App, i: usize, v: f32) void { app.single[i] = v; }

fn view(f: *zigui.Frame, app: *App) *zigui.Node {
    return zigui.slider(&app.single, &app.st_single, .{
        .on_change = zigui.on_at(App, set_single),
    });
}
```

`slider(values: []const f32, state: *SliderState, o: SliderOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `label` | `[]const u8` | `""` | its name for a screen reader (a swipe steps one thumb) |
| `step` | `f32` | `0` | `0` = continuous; `> 0` snaps to the nearest multiple |
| `disabled` | `bool` | `false` | dims and removes the drag hitbox |
| `height` | `f32` | `22` | row height; the thumb band centers in it |
| `on_change` | `?ChangeAtFn` | `null` | wrap with `zigui.on_at(State, f)`: `fn(*State, usize, f32)` |

A 0-width leaf: it fills its parent's cross axis, so put it in a `col` or a
width-sized box. Stepped + range are just option/value changes:

```zig
zigui.slider(&app.range, &app.st_range, .{ .on_change = zigui.on_at(App, set_range) })
zigui.slider(&app.stepped, &app.st_step, .{ .step = 0.1, .on_change = zigui.on_at(App, set_step) })
```

## Select

Two parts: a trigger box (`select`) in the body, and the open dropdown panel
(`select_overlay`) in the overlay region. The trigger writes its laid-out rect to
`rect_out`; the overlay reads that rect to anchor the panel. You own the open
state, the picked value, the scroll offset, and a `SelectState`.

The trigger:

```zig
const sel = zigui.kit.select;

zigui.select(label_for(app.value), .{
    .open = app.open,
    .on_click = zigui.on(App, toggle_open),
    .rect_out = &app.rect,
})
```

`select(label: []const u8, o: SelectOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `open` | `bool` | `false` | ring border while the panel is up |
| `placeholder` | `bool` | `false` | render the label muted (no value picked) |
| `disabled` | `bool` | `false` | dims, suppresses the click hitbox |
| `invalid` | `bool` | `false` | destructive border |
| `on_click` | `?ClickFn` | `null` | toggle your open flag |
| `rect_out` | `?*[4]f32` | `null` | laid-out rect, written at draw; pass the overlay this same pointer |

The overlay, returned from your `overlay` view (return `null` when nothing is
open so the body stays live):

```zig
pub fn overlay(f: *zigui.Frame, app: *App) ?*zigui.Node {
    if (!app.open) return null;
    return zigui.select_overlay(.{
        .groups = &GROUPS,
        .selected_id = app.value,
        .state = &app.state,
        .trigger = &app.rect,
        .scroll = &app.scroll,
        .on_select = zigui.on_id(App, on_pick),
        .on_scroll = zigui.on_delta(App, on_step),
        .on_dismiss = zigui.on(App, on_close),
    });
}
```

`select_overlay(o: SelectOverlayOpts) *Node`

| Option | Type | Default | Meaning |
|---|---|---|---|
| `groups` | `[]const SelectGroup` | required | the option list (grouped or flat) |
| `selected_id` | `[]const u8` | `""` | id of the picked item (checkmark) |
| `state` | `*SelectState` | required | caller-owned per-select state |
| `trigger` | `*const [4]f32` | required | the trigger's `rect_out`, read at draw |
| `position` | `SelectPosition` | `.item_aligned` | `item_aligned` keeps the chosen row over the trigger; `popper` drops below |
| `scroll` | `*f32` | required | caller-owned offset; the wheel re-clamps each frame |
| `max_height` | `f32` | `280` | panel cap before it scrolls |
| `search` | `bool` | `false` | combobox: show a search field |
| `search_field` | `?*TextField` | `null` | the field backing the search, non-null only when `search` |
| `on_select` | `?SelectIdFn` | `null` | wrap with `zigui.on_id(State, f)`: `fn(*State, []const u8)` |
| `on_scroll` | `?ScrollDeltaFn` | `null` | wrap with `zigui.on_delta(State, f)`; chevron-band scroll step |
| `on_dismiss` | `?ClickFn` | `null` | outside-click close |

Items and groups:

```zig
const FRUITS = [_]sel.SelectItem{
    .{ .id = "apple", .label = "Apple" },
    .{ .id = "kale", .label = "Kale", .disabled = true },
};
const GROUPS = [_]sel.SelectGroup{ .{ .label = "Fruits", .items = &FRUITS } };
```

| Type | Fields |
|---|---|
| `SelectItem` | `id: []const u8`, `label: []const u8`, `disabled: bool = false` |
| `SelectGroup` | `label: []const u8 = ""` (empty = no header), `items: []const SelectItem` |
| `SelectState` | own one per select: `var state: sel.SelectState = .{}` |

The picked id arrives in `on_select`; store it and close:

```zig
fn on_pick(app: *App, id: []const u8) void {
    app.value = id;
    app.open = false;
}
```

## See also

- [Actions](actions.md): `button`, `toggle_button`
- [Kit overview](overview.md): the stateful pattern, callback wrapping
- [Containers](containers.md): `tabs`, `sidebar`, `dialog`, and other overlays
