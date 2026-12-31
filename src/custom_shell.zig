// os.tag facade for the custom-chrome shell. Separate from window.zig (which
// would be a circular import via window/paint.zig) so the cross-platform paint
// loop can reach the platform custom shell through one switch.

const std = @import("std");
const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;
const types = @import("window/types.zig");
const ime = @import("ime.zig");

// Android is os.tag == .linux but has no desktop shell (NativeActivity owns one
// fullscreen surface, no CSD, no clipboard/grab); it gets its own arm ahead of
// the os.tag switch, mirroring app.zig. Its pub surface matches the Linux one
// exactly so the os.tag == .linux branches below resolve to it unchanged.
const impl = if (builtin.abi.isAndroid())
    @import("platform/android/custom_shell.zig")
else if (is_web)
    @import("platform/web/custom_shell.zig")
else switch (builtin.os.tag) {
    .macos => @import("platform/macos/custom_shell.zig"),
    .ios => @import("platform/ios/custom_shell.zig"),
    .windows => @import("platform/windows/custom_shell.zig"),
    .linux => @import("platform/linux/custom_shell.zig"),
    else => @compileError("zigui: unsupported OS for custom shell"),
};

pub const CustomShellHandle = impl.CustomShellHandle;
pub const open = impl.open;
pub const Error = impl.Error;
pub const KeyEvent = impl.KeyEvent;
pub const KeyCode = impl.KeyCode;
pub const KeyMods = impl.KeyMods;
pub const MouseDispatch = impl.MouseDispatch;
pub const CursorKind = impl.CursorKind;
pub const register_mouse_dispatch = impl.register_mouse_dispatch;
pub const RawDispatch = impl.RawDispatch;
pub const register_raw_dispatch = impl.register_raw_dispatch;
pub const bind_surface_ctx = impl.bind_surface_ctx;
pub const WindowCloseFn = impl.WindowCloseFn;
pub const register_window_close = impl.register_window_close;
pub const set_grab = impl.set_grab;
pub const is_grabbed = impl.is_grabbed;
pub const release_grab_if_blurred = impl.release_grab_if_blurred;
pub const apply_cursor = impl.apply_cursor;
pub const current_shift_down = impl.current_shift_down;
pub const show_text_field = impl.show_text_field;
pub const hide_text_field = impl.hide_text_field;
// The focused native field's text, as much of it as `buf` holds. A platform's field may hold
// more than that and hand back a text cut where the room ran out, inside a character: only
// whole characters are returned, or the cut bytes would be saved and sent as they are.
pub fn text_field_value(buf: []u8) []const u8 {
    const value = impl.text_field_value(buf);
    return value[0..whole_chars(value)];
}

// How much of `bytes` is whole UTF-8 characters when the end may have been cut inside one: the
// length without a trailing lead byte or run of continuation bytes that lacks its rest. Text
// that was never cut comes back whole.
pub fn whole_chars(bytes: []const u8) usize {
    var i = bytes.len;
    var tail: usize = 0; // continuation bytes seen at the end
    while (i > 0 and tail < 3 and (bytes[i - 1] & 0xC0) == 0x80) : (i -= 1) tail += 1;
    if (i == 0) return if (tail == 0) 0 else bytes.len; // no lead byte in reach: not a cut
    const lead = bytes[i - 1];
    if (lead < 0x80) return bytes.len; // ASCII before the tail: nothing was cut
    const want = std.unicode.utf8ByteSequenceLength(lead) catch return bytes.len;
    return if (tail + 1 < want) i - 1 else bytes.len;
}

test "a text cut inside a character keeps only its whole characters" {
    const kanji = "\u{65e5}"; // 3 bytes
    const emoji = "\u{1f600}"; // 4 bytes
    try std.testing.expectEqual(@as(usize, 0), whole_chars(""));
    try std.testing.expectEqual(@as(usize, 3), whole_chars("abc"));
    try std.testing.expectEqual(@as(usize, 5), whole_chars("ab" ++ kanji));
    try std.testing.expectEqual(@as(usize, 2), whole_chars("ab" ++ kanji[0..2]));
    try std.testing.expectEqual(@as(usize, 2), whole_chars("ab" ++ kanji[0..1]));
    try std.testing.expectEqual(@as(usize, 6), whole_chars("ab" ++ emoji));
    try std.testing.expectEqual(@as(usize, 2), whole_chars("ab" ++ emoji[0..3]));
    try std.testing.expectEqual(@as(usize, 2), whole_chars("ab" ++ emoji[0..1]));
    try std.testing.expectEqual(@as(usize, 4), whole_chars("ab\u{e9}"));
    try std.testing.expectEqual(@as(usize, 2), whole_chars("ab\xc3"));
    var all: [258]u8 = undefined; // 86 kanji: a 256-byte buffer cuts the last one
    for (0..86) |k| @memcpy(all[k * 3 ..][0..3], kanji);
    for (0..257) |n| {
        const cut = all[0..n];
        const kept = whole_chars(cut);
        try std.testing.expectEqual(@as(usize, 0), kept % 3);
        try std.testing.expect(cut.len - kept < 3);
        try std.testing.expect(std.unicode.utf8ValidateSlice(cut[0..kept]));
    }
}

// The window took a new theme; a platform that tints system chrome to match follows it.
pub fn theme_applied(theme: types.Theme) void {
    if (comptime builtin.abi.isAndroid() or builtin.os.tag == .ios) impl.theme_applied(theme);
}

// Whether the iOS glass surfaces are see-through right now: false once Reduce Transparency
// is on, so they paint solid. Read live each frame, so a change shows on the next one.
pub fn cupertino_glass() bool {
    if (comptime builtin.os.tag == .ios) return impl.cupertino_glass();
    return true;
}

// Whether the system asks apps to move less: Reduce Motion on macOS and iOS, animations off on
// Windows and Android. Linux has no setting to read, so it is false there. Read live, so a
// change applies on the next call.
pub fn reduce_motion() bool {
    if (comptime builtin.abi.isAndroid()) return impl.reduce_motion();
    return switch (builtin.os.tag) {
        .macos, .ios, .windows => impl.reduce_motion(),
        else => false,
    };
}

// The system's light/dark mode where the platform reports one (iOS so far), else null.
pub fn system_dark() ?bool {
    if (comptime builtin.os.tag == .ios) return impl.system_dark();
    return null;
}

// Raise the soft keyboard for a multi-line editor that keeps its own text; edits come back as
// key events. Only touch platforms have a soft keyboard to raise.
pub fn show_text_delta() bool {
    if (comptime !builtin.abi.isAndroid() and builtin.os.tag != .ios) return false;
    return impl.show_text_delta();
}

// The focused multi-line editor was tapped: raise its keyboard again if the user dismissed it.
// A no-op when no multi-line editor holds the keyboard.
pub fn retake_text_delta() void {
    if (comptime !builtin.abi.isAndroid() and builtin.os.tag != .ios) return;
    impl.retake_text_delta();
}

// Recolor a native-painted single-line editor's text per `spans` and set `font`,
// live while editing. Only meaningful where the native control draws the text
// (macOS and iOS); the overlay backends (Linux) already colorize via the kit, so
// this is a no-op there. `value` is the field's current UTF-8 text (spans index
// its bytes); `base` is the default color; `font` null keeps the system font.
pub fn color_text_field(
    value: []const u8,
    spans: []const types.FieldSpan,
    base: types.Rgba,
    font: ?[]const u8,
    font_size: f32,
) void {
    const native_text = builtin.os.tag == .macos or builtin.os.tag == .ios;
    if (native_text) impl.color_text_field(value, spans, base, font, font_size);
}

// Whether the platform's text-field overlay paints itself (a real native
// control floats above the surface). When false the platform owns only the
// editing state and the kit draws the value, caret, and selection. Windows is
// one of the latter: its EDIT child sits under the DirectComposition surface,
// which is composed above child windows, so nothing it paints is seen.
pub const text_field_native_paint = builtin.os.tag == .macos or builtin.os.tag == .ios;

pub fn text_field_caret() usize {
    if (comptime is_web) return impl.text_field_caret();
    return switch (builtin.os.tag) {
        .linux, .macos, .windows => impl.text_field_caret(),
        else => 0,
    };
}

// The focused native field's caret rect (window-abs [x,y,w,h], renderer points) for anchoring
// a completion popup. Overlay backends (Linux) publish it from the kit while drawing the caret,
// so this native-side query is only meaningful where the platform paints the field (macOS and
// Windows).
pub fn text_field_caret_rect() ?[4]f32 {
    return switch (builtin.os.tag) {
        .macos, .windows => impl.text_field_caret_rect(),
        else => null,
    };
}

// Where a focused editor draws its caret (window-abs [x,y,w,h]), told each frame: a browser shows
// the text an input method is still composing there.
pub fn place_text_caret(rect: [4]f32) void {
    if (comptime is_web) impl.place_text_caret(rect);
}

// A special key the focused native field saw but leaves for app-level UI (find bar Enter /
// Shift+Enter / Escape; Tab / Shift+Tab, which a one-line field has no use for and a form
// moves on with; Up/Down while a completion popup intercepts). Wired on Linux,
// macOS and Windows; iOS reports the keyboard's Return as Enter; Android reports Return, and a
// hardware Tab / Shift+Tab in a one-line field. `dismiss`: the user put the soft keyboard away
// (Android's Back) while the field was up, so the app can let go of its focus and leave no
// caret behind.
pub const FieldKey = enum { enter, shift_enter, escape, up, down, tab, shift_tab, dismiss };
pub fn text_field_special() ?FieldKey {
    const has = is_web or switch (builtin.os.tag) {
        .linux, .macos, .ios, .windows => true,
        else => false,
    };
    if (!has) return null;
    std.debug.assert(has);
    const k = impl.text_field_special() orelse return null;
    // The backends' own enums, by name: a member missing here fails to compile.
    const out: FieldKey = switch (k) {
        inline else => |t| @field(FieldKey, @tagName(t)),
    };
    std.debug.assert(out != .dismiss or builtin.abi.isAndroid()); // only Android reports it
    return out;
}

// Forward Up/Down from a focused single-line field as specials while a completion
// popup is open (so it can drive its selection). Tab is always forwarded. No-op on the phones.
pub fn set_field_intercept(on: bool) void {
    if (comptime is_web) return impl.set_field_intercept(on);
    switch (builtin.os.tag) {
        .linux, .macos, .windows => impl.set_field_intercept(on),
        else => {},
    }
}

// Where this library draws the text an input method composes. The phones' keyboards and the
// native fields on macOS and Windows do it themselves.
const draws_ime = builtin.os.tag == .macos or
    (builtin.os.tag == .linux and !builtin.abi.isAndroid());

pub const ImeSpot = ime.Spot;

// A focused control that takes text calls this on every frame it draws, so the input method
// knows where to open; a frame without the call turns the input method off. A password field
// leaves it out.
pub fn set_ime_spot(spot: ImeSpot) void {
    if (comptime draws_ime) ime.publish(spot);
}

// The text being composed in control `id`, not yet in its value.
pub fn ime_preedit(id: usize) []const u8 {
    return if (comptime draws_ime) ime.preedit_for(id) else "";
}

// Ends the composition in this window; the control has put its text in place.
pub fn end_composition(handle: CustomShellHandle) void {
    if (comptime builtin.os.tag == .macos) impl.end_composition(handle);
}

// After every frame that was built, never after a tick that drew nothing.
pub fn end_ime_frame(handle: CustomShellHandle) void {
    if (comptime !draws_ime) return;
    if (!ime.idle()) impl.end_ime_frame(handle);
}

// Dev tools (dev_type.zig): a key typed into whatever has keyboard focus, through the same path a
// real key or the keyboard's commit takes.
pub fn dev_inject_key(ev: KeyEvent) void {
    std.debug.assert(ev.code != .char or ev.ch != 0);
    impl.dev_inject_key(ev);
}

// Dev tools (the press script's {hide} step): hide the app for 10 s, as Cmd+H does, so a run
// can check what a hidden window still draws. False where there is no such hook (macOS only).
pub fn dev_hide_app() bool {
    if (comptime builtin.os.tag != .macos or builtin.abi.isAndroid()) return false;
    impl.dev_hide_app();
    return true;
}

// Dev tools (the press script's {portrait} and {landscape} steps): turn the interface as the
// device would. False where the platform has no such hook (iOS only).
pub fn dev_rotate(landscape: bool) bool {
    if (comptime builtin.os.tag != .ios) return false;
    impl.dev_rotate(landscape);
    return true;
}

// Replace bytes [a, b) of the focused field with `text` (accept a completion). No-op elsewhere.
pub fn text_field_replace(a: usize, b: usize, text: []const u8) void {
    if (comptime is_web) return impl.text_field_replace(a, b, text);
    switch (builtin.os.tag) {
        .linux, .macos, .windows => impl.text_field_replace(a, b, text),
        else => {},
    }
}

pub fn text_field_selection() [2]usize {
    if (comptime is_web) return impl.text_field_selection();
    return switch (builtin.os.tag) {
        .linux, .windows => impl.text_field_selection(),
        else => .{ 0, 0 },
    };
}

// Select from `anchor` to `caret` in the focused kit-drawn field (byte offsets into its value;
// the caret is the moving end, so anchor > caret is a backward selection). The kit places the
// caret and selection from its own glyphs on a press or a drag. No-op on native-painted fields.
pub fn text_field_set_selection(anchor: usize, caret: usize) void {
    if (comptime text_field_pointer) impl.text_field_set_selection(anchor, caret);
}

// Whether the kit places a focused one-line field's caret and selection from the pointer
// itself: the desktop backends whose hidden editor is never under the pointer. Android's
// field takes its taps its own way.
pub const text_field_pointer = is_web or builtin.os.tag == .windows or
    (builtin.os.tag == .linux and !builtin.abi.isAndroid());

// The face a focused kit-drawn field is drawn in (null: the UI face), for a backend whose
// hidden editor lays the text out itself (Windows): its caret then matches the drawn one.
pub fn text_field_face(family: ?[]const u8) void {
    if (builtin.os.tag == .windows) impl.text_field_face(family);
}

pub fn text_field_secure() bool {
    if (comptime is_web) return impl.text_field_secure();
    return switch (builtin.os.tag) {
        .linux, .windows => impl.text_field_secure(),
        else => false,
    };
}

pub const pasteboard_read_into = impl.pasteboard_read_into;
pub const pasteboard_write_string = impl.pasteboard_write_string;
pub const clipboard_changed_external = impl.clipboard_changed_external;
pub const display_count = impl.display_count;
pub const display_bounds = impl.display_bounds;

// Windows and Linux draw their window controls into the title-bar band itself
// (the macOS backend uses native traffic lights). These hooks are no-ops on
// macOS; the caption metrics live here so the paint layer can reserve/draw them.
pub const CaptionButton = if (builtin.os.tag == .macos) enum {
    none,
    minimize,
    maximize,
    close,
} else impl.CaptionButton;
pub const CAPTION_BTN_W: f32 = if (builtin.os.tag == .macos) 46 else impl.CAPTION_BTN_W;
pub const CAPTION_CLUSTER_W: f32 = if (builtin.os.tag == .macos) 0 else impl.CAPTION_CLUSTER_W;
pub const HitTestFn = *const fn (ctx: *anyopaque, x: f32, y: f32, band_h: f32) bool;
pub const RedrawFn = *const fn (ctx: *anyopaque) void;

pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    impl.register_hit_test(hit_test_cb, redraw_cb, ctx);
}

pub fn register_paint_now(cb: RedrawFn) void {
    impl.register_paint_now(cb);
}

const is_phone = builtin.abi.isAndroid() or builtin.os.tag == .ios;

// Lets a test on a desktop take the branches that only a phone's build has.
pub var finger_in_test = is_phone;

// Whether the press being handled is a finger's. A phone has no other pointer; in a browser each
// press says what made it.
pub inline fn touching() bool {
    if (comptime is_web) return impl.touching();
    if (comptime builtin.is_test) return finger_in_test;
    return is_phone;
}

// Whether a focused editor draws its caret and selection. A page has a caret of its own while the
// keyboard is elsewhere on it.
pub fn shows_caret(handle: CustomShellHandle) bool {
    return !is_web or handle.is_key();
}

// Touch routes a finger drag through a single handler that scrolls the region
// under it (or drags a captured control). Only Android, iOS and the browser
// have a touch source; the desktop backends use the wheel + drag separately and
// ignore this.
pub const TouchMoveFn = *const fn (ctx: *anyopaque, x: f32, y: f32) void;
pub fn register_touch_move(cb: TouchMoveFn, ctx: *anyopaque) void {
    const has = is_web or builtin.abi.isAndroid() or builtin.os.tag == .ios;
    if (has) impl.register_touch_move(cb, ctx);
}

// Each finger sample with its event time (seconds), for a release's fling velocity: Android and
// the browser, whose scrolls fling the way Android's own widgets do (fling.zig).
pub const TouchPhase = if (builtin.abi.isAndroid())
    impl.TouchPhase
else
    enum { down, move, up, cancel, pointer };
pub const TouchSampleFn = *const fn (
    ctx: *anyopaque,
    phase: TouchPhase,
    t: f64,
    x: f32,
    y: f32,
) void;
pub fn register_touch_sample(cb: TouchSampleFn, ctx: *anyopaque) void {
    if (is_web or builtin.abi.isAndroid()) impl.register_touch_sample(cb, ctx);
}

// Whether a scroll's end stretches as Android 12's (API 31) do; false elsewhere and before it.
pub fn edge_stretch() bool {
    return if (builtin.abi.isAndroid()) impl.edge_stretch() else false;
}

// Whether the app is as high as its content, on a page that asked for it.
pub fn fits_content() bool {
    return if (comptime is_web) impl.fits_content() else false;
}

// Makes the window high enough for a body of this height, and returns the height it has.
pub fn fit_height(natural: f32) f32 {
    return if (comptime is_web) impl.fit_height(natural) else natural;
}

// Whether this is a browser on an iPhone or iPad, where a finger's scrolls feel like the system's.
pub fn scrolls_as_ios() bool {
    return if (comptime is_web) impl.scrolls_as_ios() else false;
}

// Asks for 120 Hz while a touch scroll moves, and withdraws it after
// (Android 11 and later; elsewhere a no-op).
pub fn vote_frame_rate(high: bool) void {
    if (builtin.abi.isAndroid()) impl.vote_frame_rate(high);
}

// The platform Back button: only Android has one. The handler returns whether it
// consumed the press (a route was popped); the backend backgrounds the app when
// it returns false. Desktop Esc flows through the key queue instead, so this is a
// no-op there.
pub const BackFn = *const fn (ctx: *anyopaque) bool;
pub fn register_back(cb: BackFn, ctx: *anyopaque) void {
    if (builtin.abi.isAndroid()) impl.register_back(cb, ctx);
}

// Android's predictive back gesture (API 34): started, progressed, cancelled, with the touch in
// points, the progress (0 to 1) and the swipe edge (0 left, 1 right). A commit arrives as Back.
pub const BackPhase = if (builtin.abi.isAndroid())
    impl.BackPhase
else
    enum(u8) { started = 0, progressed = 1, cancelled = 2 };
pub const BackGestureFn = *const fn (
    ctx: *anyopaque,
    phase: BackPhase,
    x: f32,
    y: f32,
    progress: f32,
    edge: u8,
) void;
pub fn register_back_gesture(cb: BackGestureFn, ctx: *anyopaque) void {
    if (builtin.abi.isAndroid()) impl.register_back_gesture(cb, ctx);
}

// Whether back has something to do in the app (Android: the activity's back callback is
// registered only then, so the root gets the system's own back-to-home).
pub fn set_back_enabled(on: bool) void {
    if (builtin.abi.isAndroid()) impl.set_back_enabled(on);
}

// Only Linux desktops keep the user's accent outside the app theme; the close
// control there follows it.
pub fn desktop_accent_color() ?@import("window/types.zig").Rgba {
    if (builtin.os.tag == .linux) return impl.desktop_accent_color();
    return null;
}

// Safe-area insets (points) the paint loop carves off the body. The Android and
// iOS surfaces are edge-to-edge under the system bars; desktop windows exclude
// their chrome already, so the insets are zero and the body math is unchanged.
pub fn safe_area_insets() @import("geometry.zig").Insets {
    if (builtin.abi.isAndroid() or builtin.os.tag == .ios) return impl.safe_area_insets();
    return .{};
}

// The corner an iPad window's system controls take beyond the safe area (iPadOS 26+ windowed
// apps); zero everywhere else.
pub fn window_controls_inset() @import("geometry.zig").Insets {
    if (comptime builtin.os.tag == .ios) return impl.window_controls_inset();
    return .{};
}

// Puts the soft keyboard away; the focused field keeps its place (Android).
pub fn hide_soft_keyboard() void {
    if (comptime builtin.abi.isAndroid()) impl.hide_soft_keyboard();
}

// The soft-keyboard inset in points (0 when hidden / not applicable), for keyboard-aware
// scrolling and for a dialog with a text field to sit above it. Android, iOS and the web report it.
pub fn keyboard_inset() f32 {
    const has = is_web or builtin.abi.isAndroid() or builtin.os.tag == .ios;
    if (comptime has) return impl.keyboard_inset();
    return 0;
}

// Whether the keyboard inset is still moving toward its end, so the frame loop keeps drawing
// until what rides on it has arrived: iOS eases it here, Android reports each animation step.
pub fn keyboard_moving() bool {
    if (comptime builtin.abi.isAndroid() or builtin.os.tag == .ios) return impl.keyboard_moving();
    return false;
}

// Caption slots indexed from the right edge (slot 0 = rightmost). Linux
// follows the desktop's button-layout; Windows keeps its fixed trio.
pub const CaptionSlots = struct { kinds: [3]CaptionButton, count: u8 };

pub fn caption_slots() CaptionSlots {
    if (builtin.os.tag == .linux) {
        const slots = impl.caption_slots();
        return .{ .kinds = slots.kinds, .count = slots.count };
    }
    return .{ .kinds = .{ .close, .maximize, .minimize }, .count = 3 };
}

pub fn hovered_caption_button() CaptionButton {
    if (builtin.os.tag == .macos) return .none;
    return impl.hovered_caption_button();
}

// Whether a key press is this chord. Shift and caps lock turn a letter around, so its case does
// not count.
pub fn is_chord(pressed: KeyEvent, chord: KeyEvent) bool {
    if (pressed.code != chord.code or !std.meta.eql(pressed.mods, chord.mods)) return false;
    return lower(pressed.ch) == lower(chord.ch);
}

fn lower(char: u21) u21 {
    return if (char < 0x80) std.ascii.toLower(@intCast(char)) else char;
}

test "a chord matches in either case but only with its own modifiers" {
    const save: KeyEvent = .{ .ch = 's', .mods = .{ .cmd = true } };
    try std.testing.expect(is_chord(.{ .ch = 'S', .mods = .{ .cmd = true } }, save));
    try std.testing.expect(!is_chord(.{ .ch = 's' }, save));
    const save_as: KeyEvent = .{ .ch = 's', .mods = .{ .cmd = true, .shift = true } };
    try std.testing.expect(!is_chord(save_as, save));
    try std.testing.expect(!is_chord(.{ .code = .enter, .mods = .{ .cmd = true } }, save));
}
