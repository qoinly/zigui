const std = @import("std");
const builtin = @import("builtin");

// Android has no main(): the framework calls the exported
// ANativeActivity_onCreate. Zig emits an export only when it is reachable, so
// force-reference it here - importing zigui from an Android app pulls the entry
// into the binary.
comptime {
    if (builtin.abi.isAndroid()) {
        _ = &@import("platform/android/app.zig").ANativeActivity_onCreate;
    }
}

// The JNI bridge symbols the shipped io.qoinly.zigui.ZiguiActivity's native methods
// resolve against live in src/platform/android/jni_exports.zig and forward straight
// to the internal sinks (ime, custom_shell, picker, biometric) - the app writes no
// JNI glue, so there is no package-named sink to re-export here.

const color = @import("color.zig");
const node = @import("node.zig");
const kit_nodes = @import("kit_nodes.zig");
const window = @import("window.zig");
const frame_ctx = @import("frame_ctx.zig");
const virtual_list_mod = @import("virtual_list.zig");
const frame_mod = @import("frame.zig");
const image_source = @import("image_source.zig");
const input_mod = @import("input.zig");
const custom_shell = @import("custom_shell.zig");
const web = @import("web.zig");
const renderer = @import("renderer.zig");
const app_runtime = @import("app_runtime.zig");
const callbacks = @import("callbacks.zig");

pub const Node = node.Node;
pub const Config = node.Cfg;
pub const TextOpts = node.Txt;
pub const Shadow = node.Shadow;
// A clickable container without an explicit ctx gets the run state, same as
// button - so on_click = on(State, f) just works. An explicit click_ctx (a
// per-item record) still wins.
fn with_state_ctx(fc: *frame_ctx.FrameCtx, cfg: node.Cfg) node.Cfg {
    var c = cfg;
    const handler = c.on_click != null or c.on_long_press != null or c.on_context != null;
    if (handler and c.click_ctx == null) c.click_ctx = fc.state;
    return c;
}
pub fn col(cfg: node.Cfg, kids: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    return node.col(fc.arena, with_state_ctx(fc, cfg), kids);
}
pub fn row(cfg: node.Cfg, kids: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    return node.row(fc.arena, with_state_ctx(fc, cfg), kids);
}
// Z-stack: children overlap at the full box, drawn in order (last on top). For a
// dropdown/menu rendered above an open modal in the overlay slot.
pub fn layers(kids: []const *node.Node) *node.Node {
    return node.layers(frame_ctx.get().arena, kids);
}
pub fn grid(cfg: node.Cfg, kids: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    return node.grid(fc.arena, with_state_ctx(fc, cfg), kids);
}
pub fn grid_cols(spec: theme.GridCols, cfg: node.Cfg, kids: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    return node.grid_cols(fc.arena, spec, with_state_ctx(fc, cfg), kids);
}
pub fn text(s: []const u8, o: node.Txt) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    // Inherit the theme's UI font unless this text overrides it (e.g. a mono
    // family). Empty theme font_family keeps the platform default.
    if (oo.font_family.len == 0) oo.font_family = fc.theme.font_family;
    return node.text(fc.arena, s, oo);
}
pub fn spacer() *node.Node {
    return node.spacer(frame_ctx.get().arena);
}
pub fn scroll(state: *node.ScrollState, o: node.ScrollOpts, child: *node.Node) *node.Node {
    return node.scroll(frame_ctx.get().arena, state, o, child);
}
pub const ScrollState = node.ScrollState;
// The pointer shapes a box can ask for (`Cfg.cursor`): default, col_resize, row_resize, text.
pub const Cursor = node.Cursor;
pub const ScrollOpts = node.ScrollOpts;
pub const ScrollAxis = node.ScrollAxis;
pub const ScrollBar = node.ScrollBar;
pub const VirtualListState = virtual_list_mod.VirtualListState;
pub const VirtualListOpts = virtual_list_mod.VirtualListOpts;
pub const virtual_list = virtual_list_mod.virtual_list;
pub const virtual_ensure_visible = virtual_list_mod.ensure_visible;
pub const virtual_index_at = virtual_list_mod.index_at;
pub const virtual_prepend = virtual_list_mod.prepend;
pub const virtual_at_bottom = virtual_list_mod.at_bottom;
pub const virtual_scroll_to_bottom = virtual_list_mod.scroll_to_bottom;

// Lay `root` out at `size` and record it in a pass that is then thrown away: nothing of it is
// drawn, hit or read by a screen reader, but the fonts, shaped lines and glyphs it needs are
// ready before the view first shows. Plain content only (text, boxes, icons, lists): an input,
// a modal or anything that shows a native field reaches past the pass. Give its nodes ids the
// visible UI does not use. Call it from a view while idle; one tree per frame.
pub fn warm(root: *Node, size: SizeF) void {
    std.debug.assert(size.width > 0 and size.height > 0);
    const fc = frame_ctx.get();
    std.debug.assert(fc.warm == null);
    fc.warm = root;
    fc.warm_size = size;
}

// Keep the render loop ticking next frame. Call it from a view that animates
// (a loading spinner, a toast countdown) - otherwise the loop idles after a
// frame with no input and the animation freezes.
pub fn animate() void {
    frame_ctx.get().paint.animating = true;
}

// animate() for motion: something moves on screen this frame (a slide, a fade between pages).
// Android then asks the panel for a high refresh rate while it lasts; a spinner or a countdown
// that only needs frames keeps to animate(), so waiting does not run the panel fast.
pub fn animate_motion() void {
    frame_ctx.get().paint.move();
}
// Edge-to-edge at the bottom for this frame: the body runs under the navigation bar while
// f.body stays the safe rect, so the view pads its controls by the difference itself.
pub fn extend_body_to_bottom() void {
    frame_ctx.get().paint.body_to_bottom = true;
}
// Schedule a single redraw ~seconds from now instead of animating every vsync.
// Re-arm each frame for a slow periodic refresh (a clock, a resource meter) at a
// fraction of the CPU a continuous animate() costs.
pub fn request_redraw_after(seconds: f64) void {
    frame_ctx.get().paint.request_redraw_after(seconds);
}
pub const render_tree = node.render;
pub const render_tree_at = node.render_at;

// Native platform APIs (vibrate, share, notifications, the device pickers, ...).
// A namespace, not flat wrappers, so each call is analyzed lazily: an API a target
// lacks is a compile error only where a caller actually uses it (see napi/root.zig).
pub const napi = @import("napi/root.zig");

// Lay out a view in a unit test, without a window or GPU. See docs/debugging.md.
pub const testing = @import("testing.zig");
// Screen readers (VoiceOver, TalkBack): what a box tells them (Cfg.semantics) and one-off
// announcements. The table and the bridge side stay internal.
pub const semantics = struct {
    const impl = @import("semantics.zig");
    pub const Semantics = impl.Semantics;
    pub const Role = impl.Role;
    pub const Flags = impl.Flags;
    pub const Tristate = impl.Tristate;
    pub const Live = impl.Live;
    pub const Actions = impl.Actions;
    pub const Range = impl.Range;
    pub const Sink = impl.Sink;
    pub const EmitFn = impl.EmitFn;
    pub const announce = impl.announce;
    // Whether the frame being built collects the tree: a label that costs something to make
    // is made only then.
    pub const building = impl.building;
    // A non-zero u64 key from a string id (a record's uuid): for `Semantics.key` and a list
    // tile's `key`.
    pub const key_of = impl.key_of;
};
pub const Semantics = semantics.Semantics;

// Background work: run a heavy job off the UI thread, read its result back in the
// view with a poll. Cross-platform (std.Thread); on Android a finished job nudges
// the vsync loop to render so the poll runs.
pub const background = @import("background.zig");
pub const Task = background.Task;

// The allocator zigui uses itself. It serves background jobs too, on every platform.
pub const gpa = @import("heap.zig").gpa;

// Headless background events. An app defines `pub fn on_background_event(ev:
// zigui.BackgroundEvent) void` in its root to handle a notification / broadcast with
// no foreground (Android delivers these even when the app is not running). The domain
// lives under napi because on Android its events come entirely through native APIs.
pub const BackgroundEvent = napi.headless.BackgroundEvent;

pub const theme = @import("theme.zig");
pub const Spacing = theme.Spacing;
pub const Breakpoint = theme.Breakpoint;
pub const Width = theme.Width;
pub const GridCols = theme.GridCols;
pub const bp = theme.bp;
pub const fluid = theme.fluid;

pub fn button(label: []const u8, o: kit_nodes.Btn) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.button(fc.arena, fc.theme, label, oo);
}

// Wrap a typed callback (fn(*State)) as the erased ClickFn the kit stores. The
// state pointer comes back from run; the one cast is generated here, not the
// caller's to write.
pub fn on(comptime State: type, comptime f: fn (*State) void) callbacks.ClickFn {
    return struct {
        fn call(ctx: ?*anyopaque) void {
            f(@ptrCast(@alignCast(ctx.?)));
        }
    }.call;
}
// The erased handler type `on` returns; name it to forward a click through a
// helper (e.g. a nav_item that takes a handler argument).
pub const ClickFn = callbacks.ClickFn;
pub fn badge(label: []const u8, variant: kit.Variant) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.badge(fc.arena, fc.theme, label, variant);
}
pub fn avatar(initials: []const u8, size: f32) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.avatar(fc.arena, fc.theme, initials, size);
}

// Live external frame (remote screen / video) - draws `source`'s current texture
// into the layout. The decoder/app owns `source` (long-lived); feed it each frame.
pub const FrameSource = frame_mod.FrameSource;
pub const FrameOpts = frame_mod.FrameOpts;
pub const FrameFit = frame_mod.Fit;
pub const FrameMeta = frame_mod.FrameMeta;
pub const Colorspace = frame_mod.Colorspace;
pub const Range = frame_mod.Range;
pub fn frame(source: *FrameSource, opts: FrameOpts) *node.Node {
    const fc = frame_ctx.get();
    // A frame node is a live surface with no input to wake the loop, so keep
    // presenting while it is on screen. Gating on "has a frame arrived yet" instead
    // would race the decode thread at startup and wedge the loop; the source drops
    // stale frames so this never queues latency and acquire() is cheap when idle.
    fc.paint.animating = true;
    return kit_nodes.frame(fc.arena, source, opts);
}

// A static decoded image (PNG or JPEG). Decode once into an App-owned ImageSource,
// then draw it with image(); the texture is uploaded lazily and the still image needs no
// per-frame repaint. opts.fit controls aspect within the cell (default .contain).
pub const ImageSource = image_source.ImageSource;
pub fn image(source: *ImageSource, opts: FrameOpts) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.image(fc.arena, source, opts);
}
pub const ImageSet = kit_nodes.ImageSet;
pub fn image_set(set: ImageSet, opts: FrameOpts) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.image_set(fc.arena, set, opts);
}

// The backend handle a FrameSource needs to allocate its textures. Reachable only
// during a render pass (the render context owns the renderer).
pub const Renderer = renderer.Renderer;
pub const ClearColor = renderer.ClearColor;
pub const FrameSurface = renderer.FrameSurface;
pub fn renderer_handle() *Renderer {
    return &frame_ctx.get().paint.renderer;
}

// Raw input capture for a remote-control loop. grab() enters relative capture (the
// cursor hides + decouples, Escape releases); while grabbed, input arrives through
// input_events() instead of the widgets, for the app to forward. zigui owns the
// capture; the app owns what to send.
pub const InputEvent = input_mod.InputEvent;
pub const InputButton = input_mod.Button;
pub const InputMods = input_mod.Mods;
pub fn grab(enable: bool) void {
    frame_ctx.get().paint.set_grab(enable);
}
pub fn grabbed() bool {
    return frame_ctx.get().paint.grabbed();
}
pub fn input_events() []const InputEvent {
    return frame_ctx.get().paint.raw_inputs();
}

// Non-grab keyboard: the key presses this frame for app shortcuts, with the cursor
// free (unlike input_events(), which only fills under grab()). Named key_presses, not
// keys, so it does not shadow the kbd(keys:...) parameter at a call site.
pub const KeyEvent = custom_shell.KeyEvent;
pub const KeyCode = custom_shell.KeyCode;
pub const KeyMods = custom_shell.KeyMods;
pub fn key_presses() []const KeyEvent {
    return frame_ctx.get().paint.keys();
}

// Whether this chord was pressed this frame; a letter counts in either case. Ask in every frame
// the shortcut is on: a web app keeps the browser from acting on the chords asked for in the
// last frame, but for those that stay the browser's (docs/input.md).
pub fn shortcut(chord: KeyEvent) bool {
    std.debug.assert((chord.code == .char) == (chord.ch != 0));
    if (comptime web.is_web) web.keyboard.keep_chord(chord);
    for (key_presses()) |pressed| if (custom_shell.is_chord(pressed, chord)) return true;
    return false;
}

// The special key (Enter / Shift+Enter / Escape) the focused native text field saw this frame
// but did not act on, so app-level UI (e.g. the in-editor find bar) can. Null when none.
pub const FieldKey = custom_shell.FieldKey;
pub const Keyboard = @import("field_hint.zig").Keyboard;
pub fn text_field_special() ?FieldKey {
    return frame_ctx.get().paint.text_field_special();
}

// The focused single-line field's caret byte offset (0 off Linux). For reading the text
// before the caret to drive a `{{` / `{{$` completion popup.
pub fn text_field_caret() usize {
    return frame_ctx.get().paint.text_field_caret();
}

// Ask that field `id`, the next time it is reached, has its caret at byte `caret` of its
// text instead of its whole text selected. For giving a field back after the app took it
// away for a moment (an overlay over it): read `text_field_caret()` before, ask here when
// focusing it again. A field is reached when it takes the keyboard from nothing or from
// another field; flipping its own masking is not a reach. One request at a time: another
// field reached first ends it, and so do a few drawn frames in which nothing took it.
// Desktop only: a phone's field keeps the platform's own behaviour.
pub fn text_field_reach_caret(id: u32, caret: usize) void {
    std.debug.assert(id != 0);
    if (field_reach_off) return;
    @import("field_reach.zig").ask(id, caret);
}
const field_reach_off = @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios;

// The focused single-line field's live value, copied into `buf`. Empty when none is focused.
pub fn text_field_value(buf: []u8) []const u8 {
    return frame_ctx.get().paint.text_field_value(buf);
}

// While active, the focused field forwards Up/Down/Tab as `text_field_special` values so an
// open completion popup drives its selection. Turn off when the popup closes.
pub fn set_field_intercept(active: bool) void {
    frame_ctx.get().paint.set_field_intercept(active);
}

// Replace bytes [a, b) of the focused field with `bytes` (accept a completion); caret lands after.
pub fn text_field_replace(a: usize, b: usize, bytes: []const u8) void {
    frame_ctx.get().paint.text_field_replace(a, b, bytes);
}

// Whether the pointer is over the given rect (typically a node's rect_out from last frame) this
// frame. A build-time hover query for gating hover popovers/HUDs; respects overlay hover-blocking.
pub fn rect_hovered(r: [4]f32) bool {
    return frame_ctx.get().paint.is_hovered(r[0], r[1], r[2], r[3]);
}

// Write a string to the system clipboard (e.g. a "Copy" button).
pub fn set_clipboard(s: []const u8) void {
    custom_shell.pasteboard_write_string(s);
}

// The OS file drop (drag-and-drop from a file manager) that landed this frame, or
// null. paths are decoded absolute paths (valid this frame); x/y is the drop point.
pub const FileDrop = window.FileDrop;
pub fn dropped_files() ?FileDrop {
    return frame_ctx.get().paint.dropped_files();
}

// Fullscreen + displays. set_fullscreen toggles native fullscreen on the app
// window; display_bounds(i) gives monitor i's frame in points so the app can size a
// stream or place a window per screen.
pub fn set_fullscreen(enable: bool) void {
    frame_ctx.get().paint.handle.set_fullscreen(enable);
}
pub fn fullscreen() bool {
    return frame_ctx.get().paint.handle.is_fullscreen();
}
// Minimize (iconify) the window rendering this frame, as its caption button does.
pub fn minimize() void {
    frame_ctx.get().paint.handle.minimize();
}
// Hide the app (macOS) or, where no app-hide concept exists, minimize instead.
pub fn hide() void {
    frame_ctx.get().paint.handle.hide();
}

// Whether this window is fully hidden (covered, minimized, or on another Space).
// A periodic view (a meter re-arming request_redraw_after) can park itself on
// true; the shell renders one frame on each occlusion flip so it re-arms on
// reveal. False where the platform doesn't report occlusion.
pub fn window_occluded() bool {
    const h = frame_ctx.get().paint.handle;
    if (@hasDecl(@TypeOf(h), "is_occluded")) return h.is_occluded();
    return false;
}
// Whether the window rendering this frame holds keyboard focus. A multi-window
// app gates its focused input on this so only the key window drives the editor.
pub fn window_is_key() bool {
    return frame_ctx.get().paint.handle.is_key();
}
// Identity of the window rendering this frame, so one shared view can branch on
// which window it is drawing. The first window is 1; opened windows get their
// WindowOptions id (or an engine-assigned one).
pub fn window_id() u32 {
    return frame_ctx.get().window_id;
}
pub fn window_title() []const u8 {
    return frame_ctx.get().window_title;
}
pub fn display_count() u32 {
    return custom_shell.display_count();
}
pub fn display_bounds(index: u32) BoundsF {
    return custom_shell.display_bounds(index);
}

pub fn checkbox(checked: bool, label: []const u8, w: kit_nodes.Wire) *node.Node {
    const fc = frame_ctx.get();
    var ww = w;
    ww.paint = fc.paint;
    ww.ctx = ww.ctx orelse fc.state;
    return kit_nodes.checkbox(fc.arena, fc.theme, checked, label, ww);
}
pub fn radio(selected: bool, label: []const u8, w: kit_nodes.Wire) *node.Node {
    const fc = frame_ctx.get();
    var ww = w;
    ww.paint = fc.paint;
    ww.ctx = ww.ctx orelse fc.state;
    return kit_nodes.radio(fc.arena, fc.theme, selected, label, ww);
}
pub fn toggle(on_: bool, label: []const u8, w: kit_nodes.Wire) *node.Node {
    const fc = frame_ctx.get();
    var ww = w;
    ww.paint = fc.paint;
    ww.ctx = ww.ctx orelse fc.state;
    return kit_nodes.toggle(fc.arena, fc.theme, on_, label, ww);
}
// How far the soft keyboard reaches up from the window's bottom edge, in points; 0 when it
// is closed or the platform has none. A bottom sheet with a text field lifts by this much.
pub fn keyboard_inset() f32 {
    return custom_shell.keyboard_inset();
}
// Controls `h` tall that this frame floats on top of the soft keyboard (a Send button, an
// accessory row). Declared every frame they show, from any view (a HUD too): the next
// frame's keyboard-aware scrolls reveal a focused field above them, not under them.
pub fn keyboard_riders(h: f32) void {
    std.debug.assert(h >= 0);
    std.debug.assert(h < 400);
    const p = frame_ctx.get().paint;
    p.kbd_riders = @max(p.kbd_riders, h);
}

// The window y a popup or a focused field must stay above this frame: the soft keyboard's top
// less what rode on it last frame (keyboard_riders); huge with the keyboard down.
pub fn keyboard_line() f32 {
    return frame_ctx.get().paint.kbd_line();
}

// Whether a code editor (a textarea with code_edits) held the focus last frame: for a view
// built before the editor, such as a page that gives the editor more room while it types.
pub fn code_editor_focused() bool {
    return frame_ctx.get().paint.code_focus_last;
}

// Puts the soft keyboard away and leaves the focus where it is: a tap on the field raises it
// again (Android; elsewhere nothing).
pub fn hide_keyboard() void {
    custom_shell.hide_soft_keyboard();
}

// Android: the row of code keys flush above the soft keyboard while a code editor holds it,
// for a hud built after the body; null otherwise. It rides on the keyboard
// (code_keys_height): what else the app floats there goes above it.
pub fn code_keys(f: *Frame) ?*node.Node {
    return kit.code_keys.view(f);
}
pub const code_keys_height = kit.code_keys.HEIGHT;

pub fn kbd(keys: []const []const u8) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.kbd(fc.arena, fc.theme, keys);
}
// Platform-aware modifier-key labels for kbd combos / shortcut hints.
pub const key_command = @import("kit/kbd.zig").command;
pub const key_shift = @import("kit/kbd.zig").shift;
pub const key_option = @import("kit/kbd.zig").option;
pub const key_return = @import("kit/kbd.zig").enter;
pub fn toggle_button(label: []const u8, o: kit_nodes.ToggleBtn) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.toggle_button(fc.arena, fc.theme, label, oo);
}
pub fn icon(ic: @import("icon.zig").Icon, opts: kit_nodes.IconOpts) *node.Node {
    return kit_nodes.icon(frame_ctx.get().arena, ic, opts);
}
pub const IconOpts = kit_nodes.IconOpts;
pub const Icon = @import("icon.zig").Icon;
pub const IconSource = @import("icon.zig").IconSource;
pub fn separator(orientation: kit.separator.Orientation) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.separator(fc.arena, fc.theme, orientation);
}
// QR codes, pure Zig: encode text into a Matrix (keep it; encoding every frame is waste),
// draw it with qr_code, and read one from a grayscale camera frame with qr.decode.
pub const qr = @import("qr/qr.zig");
pub const QrCodeOptions = qr_code_kit.Options;
const qr_code_kit = @import("kit/qr_code.zig");
pub fn qr_code(matrix: *const qr.Matrix, opts: QrCodeOptions) *node.Node {
    const fc = frame_ctx.get();
    return qr_code_kit.view(fc.arena, matrix, opts);
}
pub fn skeleton(w: f32, h: f32, radius: f32) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.skeleton(fc.arena, fc.theme, w, h, radius);
}
pub fn progress(value: f32, height: f32) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.progress(fc.arena, fc.theme, value, height);
}
pub fn progress_indeterminate(height: f32) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.progress_indeterminate(fc.arena, fc.theme, height, fc.paint);
}
pub fn spinner(radius: f32, c: color.Rgba) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.spinner(fc.arena, fc.paint, radius, c);
}
pub fn input(
    value: []const u8,
    placeholder: []const u8,
    size: kit.Size,
    w: kit_nodes.InputWire,
) *node.Node {
    const fc = frame_ctx.get();
    var ww = w;
    ww.paint = fc.paint;
    ww.ctx = ww.ctx orelse fc.state;
    return kit_nodes.input(fc.arena, fc.theme, value, placeholder, size, ww);
}
pub const TextField = kit_nodes.TextField;
pub const CodeInputState = kit_nodes.CodeInputState;
pub const CodeOpts = kit_nodes.CodeOpts;
// A short code in a row of boxes (see kit/code_input.zig).
pub fn code_input(state: *CodeInputState, o: CodeOpts) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = o.ctx orelse fc.state;
    return kit_nodes.code_input(fc.arena, fc.theme, state, oo);
}
pub const TextInputOpts = kit_nodes.TextInputOpts;
pub fn text_input(field: *kit_nodes.TextField, o: kit_nodes.TextInputOpts) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    // Default the focus ctx to the app state (what nearly every field wants), but
    // let a caller pass its own: a grid of fields (KV cells) needs a per-cell ctx
    // so one shared on_focus can tell which cell was clicked.
    oo.ctx = o.ctx orelse fc.state;
    return kit_nodes.text_input(fc.arena, fc.theme, field, oo);
}
pub const EditableOpts = kit_nodes.EditableOpts;
pub fn text_editable(field: *kit_nodes.TextField, o: kit_nodes.EditableOpts) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.text_editable(fc.arena, fc.theme, field, oo);
}
pub fn editable_text(
    value: []const u8,
    placeholder: []const u8,
    w: kit_nodes.InputWire,
) *node.Node {
    const fc = frame_ctx.get();
    var ww = w;
    ww.paint = fc.paint;
    ww.ctx = ww.ctx orelse fc.state;
    return kit_nodes.editable_text(fc.arena, fc.theme, value, placeholder, ww);
}
pub fn textarea(state: *kit.textarea.TextAreaState, o: kit_nodes.Ta) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.textarea(fc.arena, fc.theme, state, oo);
}
pub fn alert(title: []const u8, o: kit_nodes.AlertOpt) *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.alert(fc.arena, fc.theme, title, o);
}
pub fn tabs(
    labels: []const []const u8,
    state: *kit.tabs.TabsState,
    o: kit_nodes.Tabs,
) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.tabs(fc.arena, fc.theme, labels, state, oo);
}
// A bottom navigation bar: a persistent icon+label row that switches top-level
// sections. `state` is caller-owned (the tab hitboxes outlive the frame); pass
// `safe_bottom` the bottom inset so the band reaches the screen edge under the nav.
pub fn bottom_bar(
    items: []const kit.bottom_bar.Item,
    state: *kit.bottom_bar.State,
    o: kit_nodes.BottomBar,
) *node.Node {
    // One tab bar on iOS: the measured floating capsule, which overlays the page as a layer.
    // Not under test: refAllDecls compiles every body, and this one is plain kit code.
    const ios_app = builtin.os.tag == .ios and !builtin.is_test;
    if (comptime ios_app) @compileError("on iOS use zigui.adaptive.tab_bar");
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.bottom_bar(fc.arena, fc.theme, items, state, oo);
}
pub const BottomBarState = kit.bottom_bar.State;
pub const BottomBarItem = kit.bottom_bar.Item;
pub const BottomBarStyle = kit.bottom_bar.Style;
pub const BottomBarOpts = kit_nodes.BottomBar;
pub fn toggle_group(
    items: []const kit.toggle_group.ToggleGroupItem,
    o: kit_nodes.ToggleGrp,
) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    // Each item carries its own handler context; default the empty ones to the run
    // state like every other widget, on an arena copy since `items` is the caller's.
    const owned = fc.arena.dupe(kit.toggle_group.ToggleGroupItem, items) catch @panic("node arena oom");
    for (owned) |*it| it.ctx = it.ctx orelse fc.state;
    return kit_nodes.toggle_group(fc.arena, fc.theme, owned, oo);
}
pub fn slider(
    values: []const f32,
    state: *kit.slider.SliderState,
    o: kit_nodes.Slider,
) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.slider(fc.arena, fc.theme, values, state, oo);
}
pub fn select(label: []const u8, o: kit_nodes.Sel) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.select(fc.arena, fc.theme, label, oo);
}

// The open dropdown for a select: put it in the overlay region. Anchored to the
// trigger's rect_out, dismisses on an outside click.
pub fn select_overlay(o: kit_nodes.SelectOverlay) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.select_overlay(fc.arena, fc.theme, oo);
}
// Charts take paint for the hover tooltip; the facade injects it (the caller sets
// theme + data). A mouse-move redraws, so no animate() is needed.
pub fn line_chart(o: kit.chart.LineChartOptions, height: f32) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = if (o.hover) fc.paint else null;
    return kit_nodes.line_chart(fc.arena, oo, height);
}
pub fn bar_chart(o: kit.chart.BarChartOptions, height: f32) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    return kit_nodes.bar_chart(fc.arena, oo, height);
}
pub fn donut(o: kit.chart.DonutChartOptions, height: f32) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    return kit_nodes.donut(fc.arena, oo, height);
}
pub const ButtonOpts = kit_nodes.Btn;
pub const ToggleButtonOpts = kit_nodes.ToggleBtn;
pub const TextAreaOpts = kit_nodes.Ta;
pub const TabsOpts = kit_nodes.Tabs;
pub const ToggleGroupOpts = kit_nodes.ToggleGrp;
pub const SliderOpts = kit_nodes.Slider;
pub const SelectOpts = kit_nodes.Sel;
pub const SelectOverlayOpts = kit_nodes.SelectOverlay;
pub const AlertOpts = kit_nodes.AlertOpt;
pub const DialogOpts = kit_nodes.Dialog;
pub const DialogAction = kit_nodes.DialogAction;

// An overlay component: put it in the overlay region. It frosts the backdrop
// (blur_modal), scrims, centers the kit.dialog card, and dismisses on an
// outside click.
pub fn dialog(o: kit_nodes.Dialog) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.dialog(fc.arena, fc.theme, oo);
}

// Crossfade the region under it toward `color` (see kit_nodes.fade_veil). Put it last in a
// `layers` stack over the content to fade.
pub fn fade_veil(c: Rgba, amount: f32) *node.Node {
    return kit_nodes.fade_veil(frame_ctx.get().arena, c, amount);
}
// A zero-size leaf that lifts the sibling(s) drawn after it into the modal top
// layer (crisp, over a frosted backdrop). Place it as the first child of a
// facade-composed modal's root, right after the scrim, so an arbitrary card
// renders above the body instead of being z-ordered behind deep body nodes.
pub fn modal_backdrop() *node.Node {
    const fc = frame_ctx.get();
    return kit_nodes.modal_backdrop(fc.arena, fc.paint);
}
pub fn sidebar(o: kit_nodes.Sidebar) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.sidebar(fc.arena, fc.theme, oo);
}
pub const SidebarOpts = kit_nodes.Sidebar;
pub const SidebarState = @import("kit/sidebar.zig").SidebarState;
pub const SidebarEntry = window.SidebarEntry;
pub const SidebarKind = window.SidebarKind;

pub fn tabbar(o: kit_nodes.Tabbar) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.tabbar(fc.arena, fc.theme, oo);
}
pub const TabbarOpts = kit_nodes.Tabbar;
pub const TabItem = kit.tabbar.TabItem;
pub const TabBarState = kit.tabbar.TabBarState;

// Page-route navigation (cross-platform, Flutter-feel). The route stack is plain
// app state; the app owns the route-to-view dispatch. NavStack.push/pop/go drive
// it; a bar's back button (material.app_bar, cupertino.nav_bar, adaptive.page) raises
// the back request, and handle_back pops on it, on Esc, and on the Android Back button
// (and publishes the depth so Android Back backgrounds the app at the root instead of
// popping).
pub const NavStack = kit.navigator.NavStack;

// The height bottom_bar reserves (desktop and Android; on iOS the tab bar is
// adaptive.tab_bar, whose content clearance is adaptive.tab_bar_clearance).
pub const bottom_bar_height = kit.bottom_bar.height;

// Call once a frame from the body that hosts the navigator: pops the stack on a
// back request (Esc / Android Back / the app-bar chevron) and publishes the depth.
pub fn handle_back(stack: *NavStack) void {
    const fc = frame_ctx.get();
    stack.back_ok = true; // no overlay holds Back this frame: nav_page may offer the swipe
    // One more frame after a pop: an app mirroring its own layers onto a stack (a drawer, a
    // page in a pane) re-syncs it there, so the depth published then is the one Back meets.
    if (fc.paint.take_back()) {
        stack.pop();
        fc.paint.move();
        // A pop that ends Android's predictive back gesture carries on from where it left the
        // page (nav_transition takes the page out from there).
        if (comptime builtin.abi.isAndroid()) {
            const g = &fc.paint.back_gesture;
            if (g.take_commit()) |p| {
                if (stack.peeked and stack.trans_active and stack.trans_pop) {
                    stack.trans_peek = .{ .progress = peek_ease(p), .edge = g.edge, .dy = g.dy() };
                }
            }
        }
        stack.peeked = false;
    }
    // After the pop, else a pop that draws no further frame would leave the next Back
    // looking like one more page to close.
    fc.paint.nav_depth = @intCast(stack.depth);
    std.debug.assert(stack.depth >= 1);
    std.debug.assert(stack.depth <= kit.navigator.DEPTH_MAX);
}

// The navigator's animated page slot: builds the current page, or - during a brief
// push/pop transition - slides the leaving and arriving pages past each other (the
// native page feel). The app hands its route-to-view dispatch; pages read the nav state
// normally (the stack flips which entry is "current" while it builds the leaving
// page). A drop-in for "dispatch the current route to a page node". Allocation-free
// beyond the per-frame arena; the loop idles again once the slide settles. `dispatch`
// must be a pure view builder - it runs twice (both pages) mid-slide, the other page
// first; `stack.current_depth()` tells it which depth it is building. On iOS a swipe from
// anywhere on a pushed page pops it interactively (see handle_back).
pub fn nav_page(
    f: *Frame,
    comptime State: type,
    stack: *NavStack,
    state: *State,
    comptime dispatch: fn (*Frame, *State, []const u8) *node.Node,
) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(stack.depth <= kit.navigator.DEPTH_MAX);
    std.debug.assert(f.size.width >= 0);
    if (comptime builtin.abi.isAndroid()) {
        // Android's predictive back: while the gesture runs the page shrinks over the one under
        // it (Material's main container motion); its commit or cancel takes it from there.
        stack.peeked = false;
        if (!stack.trans_active and stack.back_ok and stack.depth > 1) {
            if (fc.paint.back_gesture.shown(fc.paint.now_s)) |raw| {
                stack.back_ok = false;
                stack.peeked = true;
                return peek_page(f, State, stack, state, dispatch, raw);
            }
        }
        stack.back_ok = false;
    }
    if (comptime builtin.os.tag == .ios) {
        // iOS pops by a swipe from anywhere on the page; Android has the system Back gesture.
        if (stack.back_ok and stack.depth > 1 and !stack.trans_active) {
            const nav = kit.navigator;
            fc.paint.offer_back_swipe(stack, nav.swipe_point, nav.swipe_end, nav.swipe_cancel);
        }
        stack.back_ok = false;
        if (!stack.trans_active) if (swipe_page(f, State, stack, state, dispatch)) |n| return n;
    }
    if (!stack.trans_active) return as_screen(fc.arena, dispatch(f, state, stack.current()), stack);
    return nav_transition(f, State, stack, state, dispatch);
}

// The settled page is a screen named by its route and depth: a push or a pop is a new screen to
// a screen reader. A page that set its own semantics keeps them.
fn as_screen(a: std.mem.Allocator, page: *node.Node, stack: *const NavStack) *node.Node {
    std.debug.assert(stack.depth >= 1);
    if (page.ext().semantics != null) return page;
    const route = stack.current();
    std.debug.assert(route.len < 1 << 16);
    return node.with_semantics(a, page, &.{
        .screen = true,
        .key = @import("semantics.zig").key_of(route) +% stack.depth,
        .key_derived = true,
    });
}

// The pages under an interactive back swipe, or null when none is under way. A release past
// half the width or a flick pops (the slide carries on from the finger); a shorter one
// springs the page back.
fn swipe_page(
    f: *Frame,
    comptime State: type,
    stack: *NavStack,
    state: *State,
    comptime dispatch: fn (*Frame, *State, []const u8) *node.Node,
) ?*node.Node {
    const fc = frame_ctx.get();
    const sw = &stack.swipe;
    std.debug.assert(sw.dx >= 0);
    std.debug.assert(f.size.width >= 0);
    const w = @max(f.size.width, 1);
    const now = fc.paint.now_s;
    if (sw.on) track_swipe(sw, now);
    if (sw.released) {
        sw.released = false;
        // A finger held still sends no moves, so an old speed is no flick.
        if (sw.last_t < 0 or now - sw.last_t > 0.1) sw.vel = 0;
        // Past half way pops unless flicked back; a flick forward pops from anywhere.
        const flick = sw.vel > 500 and sw.dx > 0;
        if (!sw.cancelled and ((sw.dx > w / 2 and sw.vel > -500) or flick)) {
            const done = std.math.clamp(sw.dx / w, 0, 1);
            stack.pop();
            stack.trans_from = done;
            return null;
        }
        const from = std.math.clamp(1 - sw.dx / w, 0, 1);
        sw.* = .{ .settling = true, .settle_from = from, .settle_t0 = now };
    }
    var shown: f32 = 1;
    if (sw.on) {
        shown = std.math.clamp(1 - sw.dx / w, 0, 1);
    } else if (sw.settling) {
        const k: f32 = @floatCast(std.math.clamp((now - sw.settle_t0) / 0.25, 0, 1));
        const inv = 1 - k;
        shown = sw.settle_from + (1 - sw.settle_from) * (1 - inv * inv * inv);
        if (k >= 1) {
            sw.* = .{};
            return null;
        }
        fc.paint.move();
    } else return null;
    std.debug.assert(shown >= 0);
    std.debug.assert(shown <= 1);
    sw.shown = shown; // a re-grab while springing back carries on from here
    sw.width = w;
    // The page under first, so whatever the app notes while building ends on the top's.
    stack.above_route = stack.current();
    stack.above_shown = shown;
    stack.above_on = true;
    stack.build_parent = true;
    const under = dispatch(f, state, stack.current());
    stack.build_parent = false;
    stack.above_on = false;
    const top = dispatch(f, state, stack.current());
    return node.parallax(fc.arena, w, shown, under, top);
}

const peek_ease = kit.navigator.peek_ease;

// Material's corner for a page shrunk by predictive back, reached at the full pull.
const PEEK_RADIUS: f32 = 28;

// The page under the current one, and the current one shrunk and shifted over it, for the
// predictive back gesture's frame at `raw` progress.
fn peek_page(
    f: *Frame,
    comptime State: type,
    stack: *NavStack,
    state: *State,
    comptime dispatch: fn (*Frame, *State, []const u8) *node.Node,
    raw: f32,
) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(stack.depth > 1);
    const w = @max(f.size.width, 1);
    const g = &fc.paint.back_gesture;
    const p = peek_ease(raw);
    const pull = kit.navigator.Peek{ .progress = p, .edge = g.edge, .dy = g.dy() };
    const tr = kit.navigator.peek_transform(pull, w, f.size.height);
    fc.paint.move();
    // The page under first, so whatever the app notes while building ends on the top's.
    stack.above_route = stack.current();
    stack.above_shown = 1 - p;
    stack.above_on = true;
    stack.build_parent = true;
    const under = dispatch(f, state, stack.current());
    stack.build_parent = false;
    stack.above_on = false;
    const top = dispatch(f, state, stack.current());
    const pk = node.PeekDraw{
        .scale = tr.scale,
        .dx = tr.dx,
        .dy = tr.dy,
        .radius = PEEK_RADIUS * p,
    };
    return node.peek(fc.arena, w, pk, under, top);
}

// The drag's speed, smoothed over the frames it spans, for the flick on release.
fn track_swipe(sw: *kit.navigator.Swipe, now: f64) void {
    std.debug.assert(sw.on);
    std.debug.assert(sw.dx >= 0);
    if (sw.last_t >= 0 and now - sw.last_t > 0.001) {
        const v = (sw.dx - sw.last_dx) / @as(f32, @floatCast(now - sw.last_t));
        sw.vel = sw.vel * 0.4 + v * 0.6;
    }
    sw.last_dx = sw.dx;
    sw.last_t = now;
}

// A push or pop under way: iOS slides the new page over a parallaxing, dimming parent (a
// pop handed over from a swipe starts where the finger let go); elsewhere the two pages
// slide side by side.
fn nav_transition(
    f: *Frame,
    comptime State: type,
    stack: *NavStack,
    state: *State,
    comptime dispatch: fn (*Frame, *State, []const u8) *node.Node,
) *node.Node {
    const fc = frame_ctx.get();
    if (stack.trans_start < 0) stack.trans_start = fc.paint.now_s; // stamp on frame one
    std.debug.assert(stack.trans_start <= fc.paint.now_s); // the start is never in the future
    std.debug.assert(stack.trans_from >= 0);
    const ios = comptime builtin.os.tag == .ios;
    if (stack.trans_pop) {
        if (stack.trans_peek) |pk| return peek_exit(f, State, stack, state, dispatch, pk);
    }
    const left = 1 - stack.trans_from;
    const dur: f64 = if (ios) 0.34 * @max(left, 0.3) else 0.22;
    const t = @min((fc.paint.now_s - stack.trans_start) / dur, 1.0);
    if (t >= 1) {
        stack.trans_active = false;
        return dispatch(f, state, stack.current());
    }
    fc.paint.move(); // keep presenting through the slide

    // ease-out cubic: quick then settling.
    const inv: f32 = 1 - @as(f32, @floatCast(t));
    const eased = 1 - inv * inv * inv;

    // The leaving page first, so whatever the app notes while building ends on the
    // destination's.
    // The page underneath learns which page covers it, and how much (NavStack.above).
    const top_shown = if (stack.trans_pop) left * (1 - eased) else eased;
    stack.above_shown = std.math.clamp(top_shown, 0, 1);
    const popped = stack.trans_route[0..stack.trans_route_len];
    stack.above_route = if (stack.trans_pop) popped else stack.current();
    stack.above_on = !stack.trans_pop; // a push builds the parent (underneath) first
    stack.build_from = true;
    const from_node = dispatch(f, state, stack.current());
    stack.build_from = false;
    stack.above_on = stack.trans_pop; // a pop's destination is the page underneath
    const to_node = dispatch(f, state, stack.current());
    stack.above_on = false;

    const w = f.size.width;
    if (ios) {
        const a = fc.arena;
        if (stack.trans_pop) return node.parallax(a, w, top_shown, to_node, from_node);
        return node.parallax(a, w, eased, from_node, to_node);
    }
    if (stack.trans_pop) {
        // pop: [destination, leaving]; the leaving page slides off to the right.
        const kids = [_]*node.Node{ to_node, from_node };
        return node.slide(fc.arena, .{ .width = w, .dx = -(1 - eased) * w }, &kids);
    }
    // push: [leaving, destination]; the destination slides in from the right.
    const kids = [_]*node.Node{ from_node, to_node };
    return node.slide(fc.arena, .{ .width = w, .dx = -eased * w }, &kids);
}

// The pop that ends a predictive back gesture: the leaving page, as the gesture left it, slides
// out toward the side the gesture came from over the page it reveals.
fn peek_exit(
    f: *Frame,
    comptime State: type,
    stack: *NavStack,
    state: *State,
    comptime dispatch: fn (*Frame, *State, []const u8) *node.Node,
    pk: kit.navigator.Peek,
) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(stack.trans_pop);
    const w = @max(f.size.width, 1);
    const draw = exit_draw(stack, pk, w, f.size.height) orelse
        return dispatch(f, state, stack.current());
    const popped = stack.trans_route[0..stack.trans_route_len];
    stack.above_route = popped;
    stack.above_shown = 0;
    stack.above_on = true; // the destination is the page underneath
    const to_node = dispatch(f, state, stack.current());
    stack.above_on = false;
    stack.build_from = true;
    const from_node = dispatch(f, state, stack.current());
    stack.build_from = false;
    return node.peek(fc.arena, w, draw, to_node, from_node);
}

// The leaving page's frame of the exit after a committed gesture (250 ms, accelerating out to
// the side the gesture came from), or null once it is over (the stack's transition ends).
fn exit_draw(stack: *NavStack, pk: kit.navigator.Peek, w: f32, h: f32) ?node.PeekDraw {
    const fc = frame_ctx.get();
    if (stack.trans_start < 0) stack.trans_start = fc.paint.now_s;
    const dur: f64 = 0.25;
    const t = @min((fc.paint.now_s - stack.trans_start) / dur, 1.0);
    if (t >= 1) {
        stack.trans_active = false;
        stack.trans_peek = null;
        return null;
    }
    fc.paint.move();
    const k = kit.navigator.exit_ease(@floatCast(t));
    const tr = kit.navigator.peek_transform(pk, w, h);
    const side: f32 = if (pk.edge == 0) 1 else -1;
    const dx = tr.dx + (side * w - tr.dx) * k;
    return .{ .scale = tr.scale, .dx = dx, .dy = tr.dy, .radius = PEEK_RADIUS * pk.progress };
}

// A page an app shows inside one pane of a wider layout (not through nav_page), mirrored onto
// `stack` at depth 2 so that handle_back closes it. Call it each frame the pane is built, after
// handle_back, with `closes` true when Back would close this pane's page. While Android's
// predictive back gesture runs it returns how to draw the page over the one under it (shrinking
// within the pane, as nav_page's pages do); after the pop that gesture commits it returns the
// leaving page's exit. Then build both, the page under and the page on top, and hand them to
// pane_peek. An app that frees a page's state on close keeps the page open through the exit and
// closes it once this returns null again (stack.trans_active is false by then). null: build the
// pane as usual. Elsewhere always null.
pub fn pane_back(f: *Frame, stack: *NavStack, w: f32, closes: bool) ?node.PeekDraw {
    if (comptime !builtin.abi.isAndroid()) return null;
    const fc = frame_ctx.get();
    std.debug.assert(w >= 0);
    std.debug.assert(stack.depth >= 1);
    const h = f.size.height;
    if (stack.trans_active and stack.trans_pop) {
        if (stack.trans_peek) |pk| return exit_draw(stack, pk, @max(w, 1), h);
    }
    stack.trans_active = false; // a pop with no gesture to carry on from closes at once
    const back_ok = stack.back_ok;
    stack.back_ok = false;
    stack.peeked = false;
    if (!closes or !back_ok or stack.depth < 2) return null;
    const raw = fc.paint.back_gesture.shown(fc.paint.now_s) orelse return null;
    const p = peek_ease(raw);
    const g = &fc.paint.back_gesture;
    const pull = kit.navigator.Peek{ .progress = p, .edge = g.edge, .dy = g.dy() };
    const tr = kit.navigator.peek_transform(pull, @max(w, 1), h);
    fc.paint.move();
    stack.peeked = true;
    return .{ .scale = tr.scale, .dx = tr.dx, .dy = tr.dy, .radius = PEEK_RADIUS * p };
}

// How pane_back says to draw a pane's two pages.
pub const PeekDraw = node.PeekDraw;

// The pane's two pages as pane_back said to draw them, `w` wide.
pub fn pane_peek(w: f32, draw: node.PeekDraw, under: *node.Node, top: *node.Node) *node.Node {
    const n = node.peek(frame_ctx.get().arena, @max(w, 1), draw, under, top);
    n.style.flex_grow = 0; // a pane keeps its own width beside the others
    n.style.flex_shrink = 0;
    return n;
}

// Caller-owned push-transition state: the live progress plus the running tween.
pub const PushState = struct {
    anim: f32 = 0, // 0 = base fully shown, 1 = pushed fully shown
    to: f32 = 0, // the tween's target
    from: f32 = 0, // the tween's start value
    t0: f64 = 0, // the tween's start time on the paint clock
    // The interactive back-swipe (drag from the left edge to pop):
    width: f32 = 0, // page width, snapshotted for the gesture handlers
    dragging: bool = false,
    drag_start: f32 = 0, // the press x
    drag_x: f32 = 0, // how far right the finger has dragged
    releasing: bool = false, // a drag just ended; the next frame stamps the settle tween
    popped: bool = false, // the release crossed the threshold (complete the pop)
};

// The left-edge width that starts an interactive back-swipe.
const EDGE_W: f32 = 30;

// Slides `pushed` in over `base` from the right (the native iOS push), reversing on a pop,
// driven by `shown` (true = the pushed page is up). A drag from the left edge pops it
// interactively - the page follows the finger and, on release past a third of the width,
// completes the pop (flipping `shown.*`) or springs back. Place the result above a fixed
// bottom bar. Builds the slide only mid-transition; the loop idles once it settles.
// Allocation-free beyond the per-frame arena.
pub fn push_slide(
    f: *Frame,
    st: *PushState,
    shown: *bool,
    base: *node.Node,
    pushed: *node.Node,
) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(f.size.width > 0);
    st.width = f.size.width; // the gesture handlers map a raw drag against this
    const w = st.width;
    if (st.dragging) {
        // Follow the finger: dragging right toward the page width pops it (anim toward 0).
        st.anim = std.math.clamp(1 - st.drag_x / w, 0, 1);
    } else {
        if (st.releasing) {
            st.releasing = false;
            if (st.popped) shown.* = false; // the swipe crossed the threshold
            st.from = st.anim;
            st.to = if (shown.*) 1 else 0;
            st.t0 = fc.paint.now_s;
        } else {
            const target: f32 = if (shown.*) 1 else 0;
            if (target != st.to) { // a push/pop began: retarget from the current position
                st.from = st.anim;
                st.to = target;
                st.t0 = fc.paint.now_s;
            }
        }
        if (st.anim != st.to) {
            const PUSH_S: f64 = 0.34;
            const t = @min((fc.paint.now_s - st.t0) / PUSH_S, 1.0);
            std.debug.assert(t >= 0); // the start is never in the future
            const inv: f32 = 1 - @as(f32, @floatCast(t));
            st.anim = st.from + (st.to - st.from) * (1 - inv * inv * inv); // ease-out cubic
            if (t >= 1) st.anim = st.to else fc.paint.move();
        }
    }
    // The left-edge back-swipe region (only while the pushed page is up). Registered in
    // the build phase so the page's own buttons (hitboxes at draw) win an overlapping tap.
    if (shown.*) fc.paint.add_hitbox(.{
        .x = 0,
        .y = 0,
        .w = EDGE_W,
        .h = f.size.height,
        .on_point = back_drag,
        .on_drag_end = back_release,
        .ctx = st,
    }) catch {}; // a full hitbox list just drops the back-swipe region this frame
    if (st.anim <= 0.001) return base; // settled on the base page
    if (st.anim >= 0.999) return pushed; // settled on the pushed page
    return node.parallax(fc.arena, w, st.anim, base, pushed);
}

// The back-swipe press + drag: record the start, then track how far right the finger has
// moved (a back-swipe only dismisses, so leftward travel is clamped away).
fn back_drag(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = y;
    const st: *PushState = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.width > 0); // a render snapshotted the geometry before any drag
    if (!st.dragging) {
        st.dragging = true;
        st.drag_start = x;
        st.drag_x = 0;
        return;
    }
    st.drag_x = @max(0, x - st.drag_start);
}

// The back-swipe release: a drag past a third of the page width completes the pop, a
// shorter one springs back. push_slide stamps the settle tween next frame.
fn back_release(ctx: ?*anyopaque) void {
    const st: *PushState = @ptrCast(@alignCast(ctx orelse return));
    if (!st.dragging) return;
    std.debug.assert(st.width > 0); // a render set the geometry before any release
    st.dragging = false;
    st.popped = st.drag_x > st.width / 3;
    st.releasing = true;
}

// Caller-owned carousel state: one per carousel, holds the slide index + drag offset.
pub const CarouselState = kit.carousel.CarouselState;

pub const CarouselOpts = struct {
    count: usize,
    // The top-right Skip and the last slide's Finish both fire with `state` as ctx.
    on_skip: ?ClickFn = null,
    on_finish: ?ClickFn = null,
};

// A full-screen onboarding carousel: pages across `count` slides by horizontal drag
// (finger-follows, snaps to the nearest on release) or the Next button, with page
// dots, a Skip until the last slide, and a Finish on it. The app builds slide i via
// `build_slide`; cstate is caller-owned. Allocation-free beyond the per-frame arena;
// the loop idles once a slide settles.
pub fn carousel(
    f: *Frame,
    comptime State: type,
    cstate: *CarouselState,
    state: *State,
    o: CarouselOpts,
    comptime build_slide: fn (*Frame, *State, usize) *node.Node,
) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.count >= 1);
    const w = f.size.width;
    std.debug.assert(w >= 0);

    // Snapshot the geometry the input callbacks need, clamp the index.
    cstate.width = w;
    cstate.count = o.count;
    if (cstate.index >= o.count) cstate.index = o.count - 1;
    std.debug.assert(cstate.index < o.count);

    // Ease the live offset back to 0 when not dragging (spring-back / advance settle).
    if (!cstate.dragging and cstate.dx != 0) {
        cstate.dx += (0 - cstate.dx) * 0.22;
        if (@abs(cstate.dx) < 0.5) cstate.dx = 0;
        if (cstate.dx != 0) fc.paint.move();
    }

    // The drag layer over the body, registered now (build phase) so the dots/buttons
    // (hitboxes register later, at draw) win a tap; a drag elsewhere swipes the slides.
    fc.paint.add_hitbox(.{
        .x = f.body.origin.x,
        .y = f.body.origin.y,
        .w = f.body.size.width,
        .h = f.body.size.height,
        .on_point = kit.carousel.on_drag,
        .on_drag_end = kit.carousel.on_release,
        .ctx = @ptrCast(cstate),
    }) catch {
        // A full hitbox list drops the drag layer this frame; clear any in-flight
        // capture so its release can't be lost and freeze the spring-back easing.
        cstate.dragging = false;
        cstate.dx = 0;
    };

    const slides = fc.arena.alloc(*node.Node, o.count) catch @panic("carousel arena oom");
    for (slides, 0..) |*sl, i| sl.* = build_slide(f, state, i);
    const off = -(@as(f32, @floatFromInt(cstate.index)) * w) + cstate.dx;
    const track = node.slide(fc.arena, .{ .width = w, .dx = off }, slides);

    const last = cstate.index + 1 >= o.count;

    // Top: Skip on the right, hidden on the last slide.
    const top = row(.{ .pad = .md, .justify = .flex_end, .height = 56 }, if (last) &.{} else &.{
        kit_nodes.button(fc.arena, fc.theme, "Skip", .{
            .variant = .ghost,
            .paint = fc.paint,
            .on_click = o.on_skip,
            .ctx = @ptrCast(state),
        }),
    });

    const dots = fc.arena.alloc(*node.Node, o.count) catch @panic("carousel arena oom");
    for (dots, 0..) |*d, i| {
        const dc = if (i == cstate.index) fc.theme.primary else fc.theme.border;
        d.* = col(.{ .width = 8, .height = 8, .radius = 4, .bg = dc }, &.{});
    }
    const action = if (last)
        kit_nodes.button(fc.arena, fc.theme, "Finish", .{
            .variant = .default,
            .paint = fc.paint,
            .on_click = o.on_finish,
            .ctx = @ptrCast(state),
        })
    else
        kit_nodes.button(fc.arena, fc.theme, "Next", .{
            .variant = .default,
            .paint = fc.paint,
            .on_click = kit.carousel.go_next,
            .ctx = @ptrCast(cstate),
        });
    const bottom = row(.{ .pad = .lg, .justify = .space_between, .cross = .center }, &.{
        row(.{ .gap = .sm }, dots),
        action,
    });

    return col(.{ .grow = 1 }, &.{ top, track, bottom });
}

// The open dropdown menu: put it in the overlay region. Anchored to the trigger's
// rect_out, dismisses on an outside click.
pub fn menu_overlay(o: kit_nodes.MenuOverlay) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.menu_overlay(fc.arena, fc.theme, oo);
}
pub const MenuOverlayOpts = kit_nodes.MenuOverlay;
pub const MenuEntry = kit.menu.MenuEntry;
pub const MenuState = kit.menu.MenuState;

// The full Resizable demo as one node (card + 3 region labels + 2 draggable dividers).
pub fn resizable_demo(o: kit_nodes.ResizableDemo) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.resizable_demo(fc.arena, fc.theme, oo);
}
pub const ResizableDemoOpts = kit_nodes.ResizableDemo;
pub const ResizableSnap = kit_nodes.ResizableSnap;

pub const ResizeHandleOpts = struct {
    orientation: kit.resizable.Orientation = .horizontal,
    kind: kit.resizable.HandleKind = .line,
    on_drag: ?callbacks.DragFn = null,
    on_drag_end: ?callbacks.DragEndFn = null,
    ctx: ?*anyopaque = null,
};

const ResizeHandleSpec = struct {
    theme: *const window.Theme,
    paint: *window.PaintContext,
    orientation: kit.resizable.Orientation,
    kind: kit.resizable.HandleKind,
    on_drag: ?callbacks.DragFn,
    on_drag_end: ?callbacks.DragEndFn,
    ctx: ?*anyopaque,

    fn measure(b: *render.RenderBuilder, c: *anyopaque) SizeF {
        _ = b;
        const self: *ResizeHandleSpec = @ptrCast(@alignCast(c));
        // horizontal (panels side by side): a vertical 1px line that fills height;
        // vertical (stacked panels): a horizontal 1px line that fills width. (0 fills.)
        return if (self.orientation == .horizontal) SizeF.init(1, 0) else SizeF.init(0, 1);
    }

    fn draw(b: *render.RenderBuilder, c: *anyopaque, r: BoundsF) render.RenderError!void {
        const self: *ResizeHandleSpec = @ptrCast(@alignCast(c));
        const horizontal = self.orientation == .horizontal;
        const len = if (horizontal) r.size.height else r.size.width;
        if (len <= 0) return;
        _ = try kit.resizable.render(b, r.origin.x, r.origin.y, len, .{
            .orientation = self.orientation,
            .kind = self.kind,
            .theme = self.theme,
            .paint = self.paint,
            .on_drag = self.on_drag,
            .on_drag_end = self.on_drag_end,
            .ctx = self.ctx,
        });
    }
};

// A single draggable divider as a composable node: drop it between two panes in a
// row/col and it reads its own laid-out length. Wire on_drag with zigui.on_drag;
// the cursor (x, y) it reports is window-space.
pub fn resize_handle(o: ResizeHandleOpts) *node.Node {
    const fc = frame_ctx.get();
    const spec = fc.arena.create(ResizeHandleSpec) catch @panic("node arena oom");
    spec.* = .{
        .theme = fc.theme,
        .paint = fc.paint,
        .orientation = o.orientation,
        .kind = o.kind,
        .on_drag = o.on_drag,
        .on_drag_end = o.on_drag_end,
        .ctx = o.ctx orelse fc.state,
    };
    return node.leaf(fc.arena, ResizeHandleSpec.measure, ResizeHandleSpec.draw, spec);
}

// The floating toast stack: put it in the non-modal hud region. Self-times off the
// frame clock; the caller owns the slot array.
pub fn toasts(o: kit_nodes.Toasts) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    return kit_nodes.toasts(fc.arena, fc.theme, oo);
}
pub const ToastsOpts = kit_nodes.Toasts;
pub const ToastSizing = kit_nodes.ToastSizing;
pub const TOAST_W_LIMIT = kit_nodes.TOAST_W_LIMIT;
pub const ToastSlot = kit_nodes.ToastSlot;
pub const toast_end_s = kit_nodes.toast_end_s;
pub const ToastVariant = kit.toast.ToastVariant;

// A hover hint: put it in the non-modal hud region. Anchored above the trigger's
// rect_out, shown only while the trigger is hovered.
pub fn tooltip_overlay(o: kit_nodes.TooltipOverlay) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    return kit_nodes.tooltip_overlay(fc.arena, fc.theme, oo);
}
pub const TooltipOverlayOpts = kit_nodes.TooltipOverlay;

// A floating panel: put it in the overlay region. Anchored below the trigger's
// rect_out, dismisses on an outside click, draws its own title + description.
pub fn popover_overlay(o: kit_nodes.PopoverOverlay) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.popover_overlay(fc.arena, fc.theme, oo);
}
pub const PopoverOverlayOpts = kit_nodes.PopoverOverlay;

// A modal edge sheet: put it in the overlay region. The caller eases open_t.
pub fn sheet(o: kit_nodes.Sheet) *node.Node {
    const fc = frame_ctx.get();
    var oo = o;
    oo.paint = fc.paint;
    oo.ctx = oo.ctx orelse fc.state;
    return kit_nodes.sheet(fc.arena, fc.theme, oo);
}
pub const SheetOpts = kit_nodes.Sheet;
pub const SheetSide = kit.sheet.SheetSide;

// Typed id / disclosure / drag callbacks - like `on`, but for the kit callbacks
// that carry an id (sidebar select, group disclose) or a drag point (resize).
pub fn on_id(comptime State: type, comptime f: fn (*State, []const u8) void) callbacks.SelectIdFn {
    return struct {
        fn call(ctx: ?*anyopaque, id: []const u8) void {
            f(@ptrCast(@alignCast(ctx.?)), id);
        }
    }.call;
}
pub fn on_disclose(
    comptime State: type,
    comptime f: fn (*State, []const u8, bool) void,
) callbacks.DiscloseFn {
    return struct {
        fn call(ctx: ?*anyopaque, id: []const u8, open: bool) void {
            f(@ptrCast(@alignCast(ctx.?)), id, open);
        }
    }.call;
}
pub fn on_drag(comptime State: type, comptime f: fn (*State, f32, f32) void) callbacks.DragFn {
    return struct {
        fn call(ctx: ?*anyopaque, x: f32, y: f32) void {
            f(@ptrCast(@alignCast(ctx.?)), x, y);
        }
    }.call;
}
// Index + value callback, for a slider thumb moving (the caller writes values[i]).
pub fn on_at(comptime State: type, comptime f: fn (*State, usize, f32) void) kit.slider.ChangeAtFn {
    return struct {
        fn call(ctx: ?*anyopaque, i: usize, v: f32) void {
            f(@ptrCast(@alignCast(ctx.?)), i, v);
        }
    }.call;
}
// Single-delta callback, for a select dropdown's chevron-band scroll step.
pub fn on_delta(comptime State: type, comptime f: fn (*State, f32) void) kit.select.ScrollDeltaFn {
    return struct {
        fn call(ctx: ?*anyopaque, d: f32) void {
            f(@ptrCast(@alignCast(ctx.?)), d);
        }
    }.call;
}
// Index callback, for the tabbar select/close/pin (fn(ctx, index)).
pub fn on_index(comptime State: type, comptime f: fn (*State, usize) void) kit.tabbar.TabSelectFn {
    return struct {
        fn call(ctx: ?*anyopaque, i: usize) void {
            f(@ptrCast(@alignCast(ctx.?)), i);
        }
    }.call;
}
// From/to callback, for the tabbar drag-reorder (fn(ctx, from, to)).
pub fn on_move2(
    comptime State: type,
    comptime f: fn (*State, usize, usize) void,
) kit.tabbar.TabMoveFn {
    return struct {
        fn call(ctx: ?*anyopaque, from: usize, to: usize) void {
            f(@ptrCast(@alignCast(ctx.?)), from, to);
        }
    }.call;
}

pub const kit = @import("kit/root.zig");
// The design languages, Flutter-style: cupertino draws the iOS look, material the Android
// and desktop look, and adaptive picks one per platform at compile time.
pub const cupertino = @import("cupertino/root.zig");
pub const material = @import("material/root.zig");
pub const adaptive = @import("adaptive.zig");

pub const app = @import("app.zig");
// Android's high-level App owns a different lifecycle (the surface arrives async
// via onNativeWindowCreated, the framework owns the run loop), so it gets a
// parallel App that reuses the render bridge + paint machinery but forks the
// loop ownership. Select the
// module first (the app.zig facade pattern) so the Android file stays out of
// non-Android analysis - its NativeActivity export must never reach a desktop
// binary.
const app_runtime_impl = if (builtin.abi.isAndroid())
    @import("platform/android/app_runtime.zig")
else if (builtin.os.tag == .ios)
    @import("platform/ios/app_runtime.zig")
else
    app_runtime;
pub const App = app_runtime_impl.App;

/// Quits the app the way closing its main window does, for an app's own Quit command (a menu item,
/// a shortcut). On Linux and Windows `App.run` then returns; on macOS the app ends inside the call,
/// as on a close, and `run` never returns. Call it on the UI thread. Does nothing outside `run`,
/// and nothing on Android and iOS, where the system decides when an app ends.
pub fn request_quit() void {
    if (comptime builtin.abi.isAndroid() or builtin.os.tag == .ios) {
        return;
    } else {
        app_runtime.App.request_quit();
    }
}
pub const WindowOptions = app_runtime_impl.App.WindowOptions;
pub const Frame = app_runtime.Frame;
pub const SizeClass = app_runtime.SizeClass;
pub const FoldPosture = app_runtime.FoldPosture;
pub const Theme = window.Theme;
pub const ActivationPolicy = app.ActivationPolicy;

pub const Window = struct {
    pub const Handle = window.Handle;
    pub const SimpleOptions = window.SimpleOptions;
    pub const MetalHandle = window.MetalHandle;
    pub const MetalOptions = window.MetalOptions;
    pub const PanelHandle = window.PanelHandle;
    pub const PanelOptions = window.PanelOptions;
    pub const PanelMaterial = window.PanelMaterial;
    pub const NativeShellHandle = window.NativeShellHandle;
    pub const NativeShellOptions = window.NativeShellOptions;
    pub const ShellOptions = window.ShellOptions;
    pub const ChromeKind = window.ChromeKind;
    pub const Feel = window.Feel;
    pub const Theme = window.Theme;
    pub const Variant = window.Variant;
    pub const Size = window.Size;
    pub const ToolbarSeparator = window.ToolbarSeparator;
    pub const SidebarKind = window.SidebarKind;
    pub const SidebarEntry = window.SidebarEntry;
    pub const SidebarSelectFn = window.SidebarSelectFn;
    pub const ToolbarItemKind = window.ToolbarItemKind;
    pub const ToolbarEntry = window.ToolbarEntry;
    pub const ToolbarSubItem = window.ToolbarSubItem;
    pub const ToolbarMenuItem = window.ToolbarMenuItem;
    pub const ToolbarSelectFn = window.ToolbarSelectFn;
    pub const ToolbarSearchFn = window.ToolbarSearchFn;
    pub const Error = window.Error;
    pub const open_simple = window.open_simple;
    pub const open_metal = window.open_metal;
    pub const open_panel = window.open_panel;
    pub const open_native_shell = window.open_native_shell;
    pub const CustomShellHandle = window.CustomShellHandle;
    pub const open_custom_shell = window.open_custom_shell;
    pub const show_text_field = window.show_text_field;
    pub const hide_text_field = window.hide_text_field;
    pub const text_field_value = window.text_field_value;
    pub const PaintContext = window.PaintContext;
    pub const Frame = window.Frame;
    pub const PaintCallback = window.PaintCallback;
    pub const start_paint_loop = window.start_paint_loop;
    pub const set_sidebar_items = window.set_sidebar_items;
    pub const set_sidebar_on_select = window.set_sidebar_on_select;
    pub const set_sidebar_on_reorder = window.set_sidebar_on_reorder;
    pub const SidebarReorderFn = window.SidebarReorderFn;
    pub const set_sidebar_selection = window.set_sidebar_selection;
    pub const set_native_shell_title = window.set_native_shell_title;
    pub const ScrollEvent = window.ScrollEvent;
    pub const ScrollFn = window.ScrollFn;
    pub const set_native_shell_on_scroll = window.set_native_shell_on_scroll;
    pub const BodyMouseEvent = window.BodyMouseEvent;
    pub const BodyMouseFn = window.BodyMouseFn;
    pub const BodyExitFn = window.BodyExitFn;
    pub const set_native_shell_on_body_move = window.set_native_shell_on_body_move;
    pub const set_native_shell_on_body_click = window.set_native_shell_on_body_click;
    pub const set_native_shell_on_body_exit = window.set_native_shell_on_body_exit;
    pub const set_toolbar_items = window.set_toolbar_items;
    pub const set_toolbar_on_select = window.set_toolbar_on_select;
    pub const set_toolbar_on_search = window.set_toolbar_on_search;
    pub const AlertStyle = window.AlertStyle;
    pub const AlertOptions = window.AlertOptions;
    pub const AlertFn = window.AlertFn;
    pub const FilePickerOptions = window.FilePickerOptions;
    pub const FilePickerFn = window.FilePickerFn;
    pub const run_alert = window.run_alert;
    pub const native_image_named = window.native_image_named;
    pub const open_file = window.open_file;
    pub const save_file = window.save_file;
};

pub const Rgba = color.Rgba;
pub const Hsla = color.Hsla;
// Blend a toward b by t, keeping a's alpha. Mix a surface toward the theme
// foreground for a hover/elevated shade that tracks light and dark themes.
pub const mix = @import("kit/theme_resolve.zig").mix;

// Value types only; the engine-side bounds math stays internal.
pub const geometry = @import("geometry.zig");
pub const SizeF = geometry.SizeF;
pub const BoundsF = geometry.BoundsF;
pub const PointF = geometry.PointF;
pub const SizeProposal = geometry.SizeProposal;
pub const Size = geometry.Size;
pub const Bounds = geometry.Bounds;
pub const Point = geometry.Point;

// Transitional escape hatches: the examples still drive the render backend by
// hand, so these stay reachable until the facade wraps every call.
pub const render = @import("render/root.zig");
pub const RenderBuilder = render.RenderBuilder;
pub const layout = @import("layout.zig");
pub const style = @import("style.zig");
pub const text_system = @import("text_system.zig");

// Register a bundled font FILE at startup so `Theme.font_family` / `Txt.font_family`
// can select it by name. Keeps fonts out of the binary (they stay files). Returns
// false if unsupported on this platform or the file can't be read.
pub fn register_font_file(path: []const u8) bool {
    return text_system.register_app_font(path);
}

// Enable or disable ligatures + contextual alternates for all text shaping. A
// code editor / monospace grid wants them off (a "=>" ligature collapses two
// cells into one glyph and desyncs the caret). Text measures again the next frame.
// UI thread only: the switch and the backends' own flags are plain globals.
pub fn set_ligatures(enabled: bool) void {
    text_system.set_ligatures(enabled);
}

// Toggle adaptive idle polling and set the idle wakeup interval (ms, clamped to a
// sane floor). When on (the default), the loop sleeps up to `interval_ms` between
// wakeups while nothing animates instead of running every vsync, so an idle window
// costs far fewer wakeups. Effective on the X11 poll loop, the Windows vsync thread
// and the macOS, iOS and Android display links (stopped while idle); a no-op on a
// compositor with its own pacing. Safe to call at runtime (e.g. from a settings toggle), from
// the UI thread.
const display_link_mod = @import("display_link.zig");
pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    if (comptime display_link_mod.pauses_when_idle) return display_link_mod.set_idle_poll(enabled, interval_ms);
    switch (builtin.os.tag) {
        .linux => @import("platform/linux/app.zig").set_idle_poll(enabled, interval_ms),
        .windows => @import("platform/windows/loop.zig").set_idle_poll(enabled, interval_ms),
        else => {},
    }
}

// The system's light/dark mode (true = dark) where the platform reports it, so an app can
// offer an automatic theme: iOS so far; null elsewhere, and before iOS reports one. Cheap
// to read each frame; iOS repaints when the mode changes, so a reader sees it next frame.
pub fn system_dark() ?bool {
    return custom_shell.system_dark();
}

// Whether the system asks apps to move less (Reduce Motion, animations off). Swap a growing or
// sliding transition for a plain fade when it does. Always false on Linux. UI thread only.
// Read from the system at most once a frame, so a change applies on the next frame; outside a
// frame each call reads it.
pub fn reduce_motion() bool {
    const now: ?f64 = if (frame_ctx.active()) |fc| fc.paint.now_s else null;
    if (now) |t| if (motion_read) if (t == motion_at) return motion_on;
    const asked = custom_shell.reduce_motion();
    if (now) |t| {
        motion_at = t;
        motion_on = asked;
        motion_read = true;
    }
    return asked;
}

var motion_read = false;
var motion_at: f64 = 0; // the frame time it was last read at
var motion_on = false;

// Swap the window theme at runtime (e.g. a light/dark toggle). Safe to call from
// a click handler; the runtime applies it at the top of the next frame and the
// window repaints (the input that triggered the handler already drives a redraw).
pub fn set_theme(t: Theme) void {
    app_runtime.pending_theme = t;
    // Called while a frame builds (an app following the system's mode), nothing else asks
    // for the next frame that applies it. Only on a change: a view that sets the same theme
    // each frame must not keep the loop awake.
    if (frame_ctx.active()) |fc| {
        if (!std.meta.eql(fc.theme.*, t)) fc.paint.animating = true;
    }
}

// Build part of one frame against another theme: the kit controls created until the
// returned theme is passed back in read `t`. Set f.theme too, for your own boxes.
// The pointer must live for the frame, so allocate it from f.arena.
pub fn use_theme(t: *const Theme) *const Theme {
    const fc = frame_ctx.get();
    const prev = fc.theme;
    fc.theme = t;
    return prev;
}

const primitives = @import("primitives.zig");
pub const Quad = primitives.Quad;
pub const Primitive = primitives.Primitive;
pub const MonochromeSprite = primitives.MonochromeSprite;
pub const PolychromeSprite = primitives.PolychromeSprite;

test {
    std.testing.refAllDecls(@This());
    _ = @import("napi/inbox.zig");
    _ = @import("napi/time.zig");
    _ = @import("napi/share_types.zig");
    _ = @import("napi/clean_text.zig");
    _ = @import("image/image.zig");
    _ = @import("platform/windows/dib.zig");
    if (builtin.os.tag != .ios and !builtin.abi.isAndroid()) {
        std.testing.refAllDecls(napi.clipboard);
        if (builtin.os.tag != .windows) {
            _ = @import("platform/linux/clip_transfer.zig");
            _ = @import("platform/linux/x11_shell.zig"); // its tests bring their own X server
        }
    }
    if (builtin.os.tag != .ios and !builtin.abi.isAndroid()) _ = @import("napi/picker_desktop.zig");
    _ = @import("kit/textarea.zig"); // refAllDecls is non-recursive; pull kit/* tests in explicitly
    _ = @import("kit/qr_code.zig");
    _ = @import("kit/capsule_button.zig");
    _ = @import("material/main_switch.zig");
    _ = @import("qr/qr.zig");
    _ = @import("platform/android/napi/utf8.zig"); // pure helper, host-testable
    _ = @import("platform/android/napi/secure_cache.zig"); // pure helper, host-testable
    _ = @import("platform/android/glyph_color.zig"); // pure helper, host-testable
    _ = @import("platform/windows/glyph_color.zig"); // pure helper, host-testable
    _ = @import("platform/ios/key_filter.zig"); // pure helper, host-testable
    // Its tests bring a fake DirectWrite; other arm64 systems cannot build Windows' calls.
    if (builtin.os.tag == .windows or builtin.cpu.arch == .x86_64) {
        _ = @import("platform/windows/text_system.zig");
    }
    _ = @import("platform/macos/ime_keys.zig"); // pure helper, host-testable
    _ = @import("ime.zig");
    if (builtin.os.tag == .linux and builtin.abi != .android) {
        _ = @import("platform/linux/key_translate.zig");
        _ = @import("platform/linux/wayland_shell.zig");
        _ = @import("platform/linux/x11_shell.zig");
        _ = @import("platform/linux/dbus.zig");
    }
    _ = @import("platform/windows/badge_icon.zig");
    if (!builtin.abi.isAndroid()) {
        _ = &napi.notifications.post;
        _ = &napi.notifications.set_badge;
    }
    _ = @import("dev_type.zig");
    _ = @import("platform/windows/wide_char.zig");
    _ = @import("platform/windows/field_key.zig");
    _ = @import("text_words.zig");
    _ = @import("utf8_char.zig");
    _ = @import("field_reach.zig");
    _ = @import("ios_resource.zig");
    // The Linux field is plain logic over its own buffer, so its tests run on any host.
    _ = @import("platform/linux/field.zig");
    _ = @import("platform/linux/text_input.zig"); // pure helper, host-testable
    _ = @import("platform/web/rooms.zig");
    _ = @import("platform/web/semantics_bridge.zig");
    _ = @import("platform/web/text_system.zig");
    _ = @import("frame_stats.zig");
    _ = @import("atlas_pack.zig");
    _ = @import("dev_scroll.zig");
    _ = @import("background.zig");
    _ = @import("cupertino/list.zig");
    _ = @import("material/list.zig");
    _ = @import("kit/kids.zig");
    _ = @import("virtual_list.zig");
    _ = @import("kit/navigator.zig");
    _ = @import("cupertino/switch.zig");
    _ = @import("cupertino/pull_down.zig");
    _ = @import("cupertino/context_menu.zig");
    _ = @import("cupertino/alert.zig");
    _ = @import("cupertino/stepper.zig");
    _ = @import("cupertino/segmented.zig");
    _ = @import("cupertino/banner.zig");
    _ = @import("material/alert.zig");
    _ = @import("material/navigation_bar.zig");
    _ = @import("render/layers.zig");
    _ = @import("kit/bottom_sheet.zig");
    _ = @import("kit/motion.zig");
    _ = @import("kit/code_keys.zig");
    _ = @import("platform/android/insets.zig");
    _ = @import("kit/floating_tab_bar.zig");
    _ = @import("window/paint.zig");
    if (builtin.os.tag == .macos) _ = @import("platform/macos/custom_shell.zig");
}
