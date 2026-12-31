const std = @import("std");
const builtin = @import("builtin");
const custom_shell = @import("../custom_shell.zig");
const fling = @import("../fling.zig");
const field_reach = @import("../field_reach.zig");
const types = @import("types.zig");
const renderer = @import("../renderer.zig");
const text_system = @import("../text_system.zig");
const icon_system = @import("../icon.zig");
const app_icon = @import("../app_icon.zig");
const primitives = @import("../primitives.zig");
const render = @import("../render/root.zig");
const layers = @import("../render/layers.zig");
const display_link = @import("../display_link.zig");
const geometry = @import("../geometry.zig");
const color = @import("../color.zig");
const label = @import("../render/label.zig");
const input = @import("../input.zig");
const background = @import("../background.zig");
const debug = @import("../debug.zig");
const frame_stats = @import("../frame_stats.zig");
const atlas_pack = @import("../atlas_pack.zig");
const semantics = @import("../semantics.zig");
const web = @import("../web.zig");

// The focused-field id a multi-line editor reports while it holds the soft keyboard.
const DELTA_FIELD_ID: u32 = 0xFFFF_FFFF;

pub const CustomShellHandle = custom_shell.CustomShellHandle;
pub const RenderBuilder = render.RenderBuilder;
pub const HitBox = types.HitBox;

// Android and iOS route a finger through the pointer dispatch; it gets tap-on-release +
// long-press semantics (PaintContext.touch_down), so a drag that starts on a row scrolls
// instead of opening it. Desktop pointers keep press-to-click.
const touch_input = builtin.abi.isAndroid() or builtin.os.tag == .ios;
// A browser has both kinds of pointer, and custom_shell.touching() tells them apart.
const has_touch = touch_input or web.is_web;
// How far apart an animation steps while its window is hidden (animate_tick).
const HIDDEN_ANIMATION_S: f64 = 0.25;
const TOUCH_SLOP: f32 = 8; // points a press may wander and still be a tap (Android touch slop)
const HSCROLL_MAX = 16; // horizontal scrolls a frame tracks for the touch axis lock
const LONG_PRESS_S: f64 = 0.45;
// How long a yielding control's touch may still go to the scroll under it: UIKit's scroll
// views hold a touch back about this long, then the control keeps it to the lift.
const YIELD_S: f64 = 0.15;
// A finger that rests before it lifts draws nothing, and that time is not the coast's.
const COAST_LEAD_S: f64 = 0.02;
// In the browser: how long a touch is new, and how long its next move is waited for.
const CATCH_UP_S: f64 = 0.12;
const CATCH_UP_WAIT_S = 0.025;
const Quad = primitives.Quad;

// Adaptive-poll signals for the desktop poll loop (platform/linux/app.zig reads
// them each round; ignored where rendering is display-link driven). The loop
// resets them before tick_all, then every PaintContext.tick() reports whether it
// needs vsync-rate frames (an animation) and how soon its next scheduled redraw is,
// so the loop can idle-sleep instead of spinning at a fixed tick. paint_tick_thunk
// also sets the fast flag after a keyed frame (its follow-up frame must not wait
// out the idle sleep).
pub var wants_fast_poll: bool = false;
pub var soonest_deadline_ms: i32 = -1; // -1 = nothing scheduled this round

fn note_poll(animating: bool, redraw_at: ?f64, now_s: f64) void {
    if (animating) wants_fast_poll = true;
    if (redraw_at) |d| {
        const ms: i32 = @intFromFloat(@max(0.0, (d - now_s) * 1000.0));
        soonest_deadline_ms = if (soonest_deadline_ms < 0) ms else @min(soonest_deadline_ms, ms);
    }
}
const BoundsF = geometry.BoundsF;

// The pinned 0.16.0 std has no Timer/Instant/nanoTimestamp, so read the platform
// monotonic clock directly. darwin: clock_gettime CLOCK_MONOTONIC_RAW (=4),
// vDSO-backed and not NTP-slewed. windows: QueryPerformanceCounter (no libc).
const timespec = extern struct { tv_sec: isize, tv_nsec: isize };
extern "c" fn clock_gettime(clk: c_int, tp: *timespec) c_int;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) i32;
fn monotonic_seconds() f64 {
    if (comptime web.is_web) return web.now_ms() / 1000;
    if (builtin.os.tag == .windows) {
        var freq: i64 = 0;
        var count: i64 = 0;
        _ = QueryPerformanceFrequency(&freq);
        _ = QueryPerformanceCounter(&count);
        if (freq == 0) return 0;
        return @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(freq));
    }
    var ts: timespec = undefined;
    _ = clock_gettime(4, &ts);
    return @as(f64, @floatFromInt(ts.tv_sec)) + @as(f64, @floatFromInt(ts.tv_nsec)) * 1e-9;
}

// The time every window's now_s counts from: the first window's start, kept for the process.
// A window made again (an Android surface recreated after the app comes back) keeps counting
// where the last left off, so a start time held in app state across it never lies ahead.
var g_base_s: ?f64 = null;

fn process_base_s() f64 {
    if (g_base_s) |base| return base;
    const base = monotonic_seconds();
    g_base_s = base;
    return base;
}

test "a box drawn under a modal is never the hovered one" {
    var pc: PaintContext = undefined;
    pc.allocator = std.testing.allocator;
    pc.hitboxes = .empty;
    defer pc.hitboxes.deinit(std.testing.allocator);
    pc.hit_clip = null;
    pc.mouse_inside = true;
    pc.mouse_x = 5;
    pc.mouse_y = 5;
    pc.hovered_id = "";
    pc.block_hover = true;
    try pc.add_hitbox(.{ .x = 0, .y = 0, .w = 10, .h = 10, .hover_id = "chip" });
    pc.block_hover = false;
    try pc.add_hitbox(.{ .x = 0, .y = 0, .w = 10, .h = 10 });
    pc.refresh_hover();
    try std.testing.expectEqualStrings("", pc.hovered_id);
    try pc.add_hitbox(.{ .x = 0, .y = 0, .w = 10, .h = 10, .hover_id = "row" });
    try std.testing.expectEqualStrings("row", pc.hitboxes.items[2].hover_id);
}

test "a second window counts from the first one's base, so its clock never starts behind" {
    const first = process_base_s();
    const first_now = monotonic_seconds() - first;
    // What a recreated window's init reads: the same base, and a now_s no earlier.
    const second = process_base_s();
    const second_now = monotonic_seconds() - second;
    try std.testing.expectEqual(first, second);
    try std.testing.expect(first_now >= 0);
    try std.testing.expect(second_now >= first_now);
}

// Android's predictive back gesture as the app draws it. `shown` is how far along it is for
// drawing: the live progress while the finger is on, easing back to 0 after a cancel.
pub const BackGesture = struct {
    active: bool = false,
    progress: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    start_y: f32 = 0,
    edge: u8 = 0, // 0 left, 1 right
    settling: bool = false, // cancelled: easing back to rest
    from: f32 = 0,
    t0: f64 = 0,
    committed: bool = false, // ended in Back: the pop takes it from `progress`
    // A cancel springs back in MDC's short2 (100 ms).
    const CANCEL_S: f64 = 0.1;

    fn start(self: *BackGesture, x: f32, y: f32, progress: f32, edge: u8) void {
        std.debug.assert(progress >= 0);
        std.debug.assert(progress <= 1);
        self.* = .{
            .active = true,
            .progress = progress,
            .x = x,
            .y = y,
            .start_y = y,
            .edge = edge,
        };
    }

    fn progress_to(self: *BackGesture, x: f32, y: f32, progress: f32) void {
        if (!self.active) return; // a progress after a cancel or a commit is stale
        self.progress = progress;
        self.x = x;
        self.y = y;
    }

    fn cancel(self: *BackGesture, now: f64) void {
        if (!self.active) return;
        self.active = false;
        self.settling = true;
        self.from = self.progress;
        self.t0 = now;
    }

    fn commit(self: *BackGesture) void {
        if (!self.active) {
            self.committed = false; // a back key or button: no gesture to carry on from
            return;
        }
        self.active = false;
        self.committed = true;
    }

    // The progress to draw at `now`, or null when no gesture shows. A finished settle rests.
    pub fn shown(self: *BackGesture, now: f64) ?f32 {
        if (self.active) return self.progress;
        if (!self.settling) return null;
        const k = std.math.clamp((now - self.t0) / CANCEL_S, 0, 1);
        if (k >= 1) {
            self.settling = false;
            return null;
        }
        const inv: f32 = @floatCast(1 - k);
        return self.from * inv * inv; // fast out of the pull, then rests
    }

    // How far the touch moved down since the gesture began (negative: up), in points.
    pub fn dy(self: *const BackGesture) f32 {
        return self.y - self.start_y;
    }

    // Taken by the pop that follows a committed gesture: the progress it starts from, once.
    pub fn take_commit(self: *BackGesture) ?f32 {
        if (!self.committed) return null;
        self.committed = false;
        return self.progress;
    }
};

// Scrolls coasting at once that a press can catch: far more than a screen holds.
const COAST_MAX = 8;

// A scroll that coasted on a frame: where it is and which hitboxes its content added.
const Coast = struct { view: [4]f32, owner: usize, hit0: usize, hit1: usize };

fn top_hitbox_index(hitboxes: []const HitBox, x: f32, y: f32) ?usize {
    var i: usize = hitboxes.len;
    while (i > 0) {
        i -= 1;
        const hb = hitboxes[i];
        if (x >= hb.x and x < hb.x + hb.w and y >= hb.y and y < hb.y + hb.h) return i;
    }
    return null;
}

// Which coasting scroll a press catches, given the index of the topmost hitbox under it.
fn coast_caught(coasts: []const Coast, top: ?usize, x: f32, y: f32) usize {
    std.debug.assert(coasts.len <= COAST_MAX);
    // A scroll is recorded once its content is drawn, so one inside another comes first: the
    // first that holds the press is the innermost.
    for (coasts) |c| {
        const v = c.view;
        if (x < v[0] or x >= v[0] + v[2] or y < v[1] or y >= v[1] + v[3]) continue;
        // Only a hitbox drawn after the scroll's content (a tab bar over it) is an overlay; one
        // drawn before it (a sheet the list sits on) is under the press, not over it.
        const on_content = if (top) |t| t < c.hit1 else true;
        return if (on_content) c.owner else 0;
    }
    return 0;
}

test "a press catches a coast only on the scroll's own content, and none once it ended" {
    // A list (hitboxes 2..5) coasting under a tab bar drawn after it (hitbox 6).
    const list = [_]Coast{.{ .view = .{ 0, 100, 400, 600 }, .owner = 1, .hit0 = 2, .hit1 = 6 }};
    try std.testing.expectEqual(@as(usize, 1), coast_caught(&list, 3, 200, 300));
    try std.testing.expectEqual(@as(usize, 1), coast_caught(&list, null, 200, 300));
    // A plain row has no hitbox of its own; the topmost is the sheet the list sits on.
    try std.testing.expectEqual(@as(usize, 1), coast_caught(&list, 1, 200, 300));
    // The tab bar over the list, and the toolbar above it, click as usual.
    try std.testing.expectEqual(@as(usize, 0), coast_caught(&list, 6, 200, 650));
    try std.testing.expectEqual(@as(usize, 0), coast_caught(&list, 0, 200, 50));
    // The frame the coast ended on recorded no coasting scroll: the next press clicks.
    try std.testing.expectEqual(@as(usize, 0), coast_caught(list[0..0], 3, 200, 300));
    // A strip coasting inside the coasting list is recorded first, and a press on it is its.
    const nested = [_]Coast{
        .{ .view = .{ 0, 200, 400, 100 }, .owner = 2, .hit0 = 3, .hit1 = 5 },
        .{ .view = .{ 0, 100, 400, 600 }, .owner = 1, .hit0 = 2, .hit1 = 6 },
    };
    try std.testing.expectEqual(@as(usize, 2), coast_caught(&nested, 4, 200, 250));
    try std.testing.expectEqual(@as(usize, 1), coast_caught(&nested, 2, 200, 500));
}

// Per-frame key queue depth. Generous for human typing + key-repeat between two
// vsync ticks; excess is dropped (a stuck flood, not real input).
pub const MAX_KEY_EVENTS = 32;

// Per-frame raw-capture queue depth (grab mode). Mouse motion alone can fire many
// times between two vsync ticks, so this is larger than the key queue; excess is
// dropped.
pub const MAX_RAW_EVENTS = 256;

// Width (points) of the macOS traffic-light cluster (3 buttons + gaps), reserved
// after content_left so the titlebar content region clears them.
const TRAFFIC_CLUSTER_W: f32 = 72;

pub const TitlebarBand = struct {
    height: f32,
    content: geometry.BoundsF, // where the app's titlebar view lays out; empty with no band
    window_controls: bool, // the band draws Windows/Linux caption buttons
};

// The title band for this frame. Windowed, macOS keeps a left gutter for its traffic
// lights and Windows/Linux a right cluster for the caption buttons they draw. In
// fullscreen the band is gone unless the app keeps it; a kept band has no window
// controls (the OS hides them), so its content spans the full width.
pub fn titlebar_band(tbar: types.TitlebarOptions, fullscreen: bool, pane_w: f32) TitlebarBand {
    std.debug.assert(pane_w >= 0);
    std.debug.assert(tbar.height >= 0);
    const empty: geometry.BoundsF = .{ .origin = .{}, .size = .{} };
    if (!tbar.enabled or (fullscreen and !tbar.keep_in_fullscreen)) {
        return .{ .height = 0, .content = empty, .window_controls = false };
    }
    const height: f32 = @floatCast(tbar.height);
    const content_left: f32 = @floatCast(tbar.content_left);
    const controls = !fullscreen;
    const left = if (controls and builtin.os.tag == .macos)
        content_left + TRAFFIC_CLUSTER_W
    else
        content_left;
    const right_cluster: f32 = if (controls) custom_shell.CAPTION_CLUSTER_W else 0;
    const band: TitlebarBand = .{
        .height = height,
        .content = .{
            .origin = .{ .x = left, .y = 0 },
            .size = .{ .width = @max(pane_w - left - right_cluster, 0), .height = height },
        },
        .window_controls = controls and builtin.os.tag != .macos,
    };
    std.debug.assert(band.content.size.width <= pane_w);
    return band;
}

test "a fullscreen window drops the band unless the app keeps it" {
    const tbar: types.TitlebarOptions = .{ .height = 44 };
    const windowed = titlebar_band(tbar, false, 1200);
    try std.testing.expectEqual(@as(f32, 44), windowed.height);
    try std.testing.expectEqual(builtin.os.tag != .macos, windowed.window_controls);

    const hidden = titlebar_band(tbar, true, 1200);
    try std.testing.expectEqual(@as(f32, 0), hidden.height);
    try std.testing.expectEqual(@as(f32, 0), hidden.content.size.width);
    try std.testing.expect(!hidden.window_controls);

    var kept_tbar = tbar;
    kept_tbar.keep_in_fullscreen = true;
    const kept = titlebar_band(kept_tbar, true, 1200);
    try std.testing.expectEqual(@as(f32, 44), kept.height);
    try std.testing.expectEqual(@as(f32, 44), kept.content.size.height);
    try std.testing.expect(!kept.window_controls);
    // No traffic-light gutter or caption cluster: the content spans past content_left.
    try std.testing.expectEqual(@as(f32, 16), kept.content.origin.x);
    try std.testing.expectEqual(@as(f32, 1200 - 16), kept.content.size.width);
    try std.testing.expect(kept.content.origin.x <= windowed.content.origin.x);
    try std.testing.expect(kept.content.size.width >= windowed.content.size.width);

    const kept_windowed = titlebar_band(kept_tbar, false, 1200);
    try std.testing.expectEqual(windowed.content.origin.x, kept_windowed.content.origin.x);
    try std.testing.expectEqual(windowed.content.size.width, kept_windowed.content.size.width);
}

test "a disabled band stays empty, and a narrow pane never goes negative" {
    const off = titlebar_band(.{ .enabled = false, .keep_in_fullscreen = true }, true, 800);
    try std.testing.expectEqual(@as(f32, 0), off.height);
    const narrow = titlebar_band(.{ .height = 37 }, false, 10);
    try std.testing.expectEqual(@as(f32, 0), narrow.content.size.width);
    try std.testing.expectEqual(@as(f32, 37), narrow.height);
}

// Point size for the Windows caption-button glyphs (Segoe Fluent Icons).
const CAPTION_GLYPH_PT: f32 = 10;

pub const Frame = struct {
    builder: RenderBuilder,
    width: f32, // full drawable, in points
    height: f32,
    // Content area below the titlebar band. With the titlebar enabled,
    // origin.y = band height and size.height = height - band. Titlebar
    // disabled: body == {0,0,width,height}.
    body: BoundsF,
    // Titlebar content region: the band minus the traffic-light gutter on the
    // left. The library paints the band chrome (bg + separator) itself; the
    // consumer fills this rect with its own bar content. Zero-size when the
    // titlebar is disabled.
    titlebar: BoundsF,
};

// A file drop delivered this frame: the decoded absolute paths + the drop point.
pub const FileDrop = struct {
    paths: []const []const u8,
    x: f32,
    y: f32,
};

// The path portion of a `file://[host]/abs/path` URI (from "/abs" on), or null for a
// non-file URI. The path starts at the first '/' after the "file://" host.
fn file_uri_path_start(uri: []const u8) ?usize {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    const slash = std.mem.indexOfScalar(u8, uri["file://".len..], '/') orelse return null;
    return "file://".len + slash;
}

fn hex_val(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

// A plain absolute path: unix `/...` or a windows drive `C:\...` / `C:/...`. Filters a
// non-file drop line (e.g. an http URI) out of the plain-path branch.
fn looks_absolute(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/') return true;
    return p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '\\' or p[2] == '/');
}

const MULTI_PRESS_S: f64 = 0.5; // a press this soon after the last, close by, counts on
const MULTI_PRESS_PT: f32 = 4;

const ScrollsOver = struct {
    inner: [2]usize = .{ 0, 0 }, // the innermost ScrollState's address, for each axis
    has_moved: bool = false, // the finger moved one
    is_past: bool = false, // one is beyond its end
};

pub const PaintContext = struct {
    handle: CustomShellHandle,
    allocator: std.mem.Allocator,
    renderer: renderer.Renderer,
    text_system: text_system.TextSystem,
    icon_system: icon_system.IconSystem,
    color_atlas: app_icon.ColorAtlas,
    // What has been logged about frames going out with glyphs missing since the last whole one.
    atlas_short: enum { none, oversize, waited } = .none,
    app_icon_resolver: app_icon.AppIconResolver,
    prims: std.ArrayListUnmanaged(primitives.Primitive) = .empty,
    sprites: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty,
    color_sprites: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty,
    hitboxes: std.ArrayListUnmanaged(HitBox) = .empty,
    prev_hover_ctx: ?*anyopaque = null,
    // The topmost hovered box's stable id, refreshed each frame from the hitboxes.
    // A view reads it (via the frame) to reveal-on-hover.
    hovered_id: []const u8 = "",
    // The visible rect of the scroll or clip box being drawn; hitboxes are cut to it.
    hit_clip: ?[4]f32 = null,
    // hovered_id is read by the next frame, after the arena that held the node's
    // hover_id has been reset, so it points into this copy instead.
    hovered_buf: [128]u8 = undefined,
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    mouse_inside: bool = false,
    // Drag capture: a hitbox with on_point grabs the mouse on press, so a
    // press-hold-drag keeps feeding it raw points until release (slider rail).
    drag_cb: ?*const fn (ctx: ?*anyopaque, x: f32, y: f32) void = null,
    drag_ctx: ?*anyopaque = null,
    // Fired once on release if the captured hitbox had one (drop / click-end).
    drag_end_cb: ?*const fn (ctx: ?*anyopaque) void = null,
    // A navigator offers its interactive back swipe each frame it can pop (iOS). A touch
    // that leaves its slop rightward, more across than down, is claimed for it instead of
    // tapping or scrolling, from wherever on the page it started.
    back_swipe_cb: ?*const fn (ctx: ?*anyopaque, x: f32, y: f32) void = null,
    back_swipe_end: ?*const fn (ctx: ?*anyopaque) void = null,
    back_swipe_ctx: ?*anyopaque = null,
    back_swipe_cancel: ?*const fn (ctx: ?*anyopaque) void = null,
    // A captured drag's handler for a touch the system took away (an alert, a system
    // gesture), when it should undo rather than finish; null finishes it as a release.
    drag_cancel_cb: ?*const fn (ctx: ?*anyopaque) void = null,
    // The captured control hands a vertical touch back to the scroll until it moves across.
    drag_yields: bool = false,
    // The platforms report a cancelled touch as an exit before its up (a release is the up
    // first), so an exit while a touch drags marks the up that follows as a cancel.
    touch_cancelled: bool = false,
    // Vertical scroll offset (points). The consumer sets max_scroll_y each
    // frame from its content height; on_scroll accumulates + clamps here.
    scroll_y: f32 = 0,
    max_scroll_y: f32 = 0,
    // Raw wheel delta since the consumer last read it; lets the app route the
    // wheel to a transient surface (e.g. an open dropdown) instead of the body.
    // Consumer drains it each frame. dx drives horizontal surfaces, dy vertical.
    wheel_dy: f32 = 0,
    wheel_dx: f32 = 0,
    wheel_by_finger: bool = false, // the last scroll was a finger's, not a wheel's or a trackpad's
    // A queue (not one-shot) because an editor can see several keys per frame
    // and key-repeat fires fast. Drained by the paint callback, cleared after.
    key_events: [MAX_KEY_EVENTS]custom_shell.KeyEvent = undefined,
    key_len: u32 = 0,
    // Keys a view sends while it builds (a held key's repeat), which the frame's own keys have
    // been drained past: they reach the next frame.
    later_keys: [8]custom_shell.KeyEvent = undefined,
    later_len: u32 = 0,
    // Raw input captured this frame while grabbed (relative motion, raw keys/
    // buttons/wheel). Drained by the paint callback, cleared after, same as keys.
    raw_events: [MAX_RAW_EVENTS]input.InputEvent = undefined,
    raw_len: u32 = 0,
    // A file drop landed this frame (OS drag-and-drop): the decoded paths are packed
    // into drop_buf, sliced by drop_paths[0..drop_count]. One-shot, cleared post-frame.
    drop_buf: [8192]u8 = undefined,
    drop_paths: [32][]const u8 = undefined,
    drop_count: usize = 0,
    drop_x: f32 = 0,
    drop_y: f32 = 0,
    has_drop: bool = false,
    // Cursor the consumer wants this frame (resets to .default each frame; set it
    // while hovering a resize edge etc). Applied after the paint callback.
    cursor: custom_shell.CursorKind = .default,
    // Set by the consumer each frame: keep redrawing at vsync while true
    // (drives time-based animation; draw_frame otherwise clears dirty and the
    // loop idles until the next input event).
    animating: bool = false,
    // Set with animating by what moves on screen this frame (a sheet, a page, the tab pill, a
    // scroll): the motion Android asks a high refresh rate for. A spinner, a progress bar or a
    // countdown keeps animating without it, so waiting does not hold the panel at 120 Hz.
    motion: bool = false,
    // Set by the consumer each frame: lay the body out to the surface's bottom edge, under
    // the system navigation bar, instead of stopping at the safe area.
    body_to_bottom: bool = false,
    // Monotonic seconds since init, for frame-rate-independent time-based
    // animation (e.g. a caret blink).
    now_s: f64 = 0,
    held_back: [2]f32 = .{ 0, 0 }, // what catch_up still owes the scroll, across and down
    wheel_moved: bool = false, // the finger did, for the frame being drawn
    catch_up_at: ?f64 = null, // when a frame gives back more, if the finger makes none come
    is_lifting: bool = false,
    // The last mouse press, and how many came one soon after another at one place (1 to 3):
    // what makes a press a double or a triple one for the control it lands on.
    press_t: f64 = -10,
    press_x: f32 = -1e6,
    press_y: f32 = -1e6,
    press_run: u8 = 0,
    base_s: f64 = 0, // the process's clock base (process_base_s), the same for every window
    // Touch press in flight (see touch_down): where/when it began, whether the long-press
    // delay was already evaluated, and whether it fired (then the release must not click).
    touch_pending: bool = false,
    // The axis a scrolling drag set off along, from when it left the slop until it lifts: a
    // drag across moves a horizontal scroll and leaves the page under it still, and one down
    // the reverse, as on the platforms' own lists.
    touch_axis: enum { free, across, down } = .free,
    // The viewports of the horizontal scrolls the last frame drew, so a drag that sets off
    // over one can lock across on a shallow angle. Past HSCROLL_MAX the rest go uncounted
    // and lock across only on a clearly sideways drag.
    hscrolls: [HSCROLL_MAX][4]f32 = undefined,
    hscroll_n: usize = 0,
    touch_x0: f32 = 0,
    touch_y0: f32 = 0,
    touch_t0: f64 = 0,
    touch_long_checked: bool = false,
    touch_long_fired: bool = false,
    // Android's fling (fling.zig): the finger's samples, which touch each one is, the scroll
    // that claims the release's velocity (the innermost one the touch dragged), and the scrolls
    // that coasted on the last frame drawn, so a press on one stops it without clicking.
    touch_tracker: fling.Tracker = .{},
    touch_seq: u32 = 0,
    release_seq: u32 = 0,
    release_v: [2]f32 = .{ 0, 0 },
    drawn_s: f64 = 0, // now_s of the last frame that was drawn
    last_drawn_s: f64 = 0, // and of the one before it
    touch_owner: usize = 0, // the dragged ScrollState's address; 0 once claimed
    // The scrolls under the finger in this frame and the one before it, in an iPhone's browser.
    over: ScrollsOver = .{},
    last_over: ScrollsOver = .{},
    coasts: [COAST_MAX]Coast = undefined,
    coast_n: u8 = 0,
    caught: usize = 0, // the coasting ScrollState this touch landed on, or 0
    scroll_settling: bool = false, // a scroll's end springs back on this frame
    touch_stops_fling: bool = false,
    stretch_ends: bool = false, // Android 12's stretch at a scroll's end
    scrolls_as_ios: bool = false, // an iPhone's coast and give at a scroll's end, in its browser
    // A touch that turned into a scroll (or a long-press that took over) hides the press
    // highlight; the pointer itself stays inside so the scroll region keeps tracking it.
    hover_suppressed: bool = false,
    // A one-shot redraw deadline (in now_s seconds). Lets a view schedule a wakeup
    // far cheaper than animating() every vsync: the loop idles until now_s hits it,
    // fires one redraw, and clears it. Re-arm each frame for a periodic refresh.
    redraw_at: ?f64 = null,
    // The redraw this tick runs was asked for by redraw_at alone, not by input, a resize or a
    // request: if it records the picture already on screen, nothing reaches the GPU.
    redraw_scheduled_only: bool = false,
    // The hash of the picture on screen, kept while a scheduled redraw is armed. An idle GPU
    // lets its driver release the memory it holds for frames, so a periodic refresh whose
    // output has not changed (a meter, a clock) must not submit a frame.
    shown_hash: ?u64 = null,
    // When set, the renderer blurs all prims/sprites up to the backdrop_* split
    // and draws the rest crisp on top. Set before emitting the modal layer.
    blur_modal: bool = false,
    backdrop_prims: u32 = 0,
    backdrop_sprites: u32 = 0,
    backdrop_color: u32 = 0,
    // The iOS frosted bars: each is x, y, w, h, corner in points the kit marks; the
    // backdrop (up to the backdrop_* split) blurs under them, items crisp on top. Holds
    // a nav bar + a tab bar in one frame.
    frost_rects: [layers.MAX_FROST][6]f32 = undefined,
    // Where each frost falls in the frame's draw order: it covers what was drawn before it
    // (a bar under an open menu), not only the backdrop.
    frost_marks: [layers.MAX_FROST]layers.Mark = undefined,
    frost_count: u32 = 0,
    // Z-order cuts this frame (see render/layers.zig): an overlay that must cover the text
    // drawn before it marks one. Past the cap a mark is dropped and text may show through.
    layer_marks: [layers.MAX]layers.Mark = undefined,
    layer_count: u32 = 0,
    // Set while drawing a modal's backdrop so is_hovered reports false there: the
    // frosted layer behind a modal must be inert (no hover), not just blurred.
    block_hover: bool = false,
    // Same, for the keyboard: a focused text area behind a modal must stop draining
    // keys (arrows moving its caret while a palette owns the keys). Raised for the
    // body pass while an overlay is up and cleared for the overlay's own pass, so a
    // text field inside the modal still types.
    block_keys: bool = false,
    warm_pass: bool = false, // what is built now is thrown away (zigui.warm)
    // A focused text input sets this while showing the native editor; the runtime
    // hides the singleton editor on a frame where nobody claims it (blur / nav away).
    text_field_active: bool = false,
    // The focused text editor re-arms this each frame (ctx = its state, blur = how to
    // unfocus it). on_mouse_down blurs it when a press lands anywhere but on it, so a
    // click outside the editor drops focus. Reset per frame like text_field_active.
    text_focus_ctx: ?*anyopaque = null,
    text_focus_blur: ?*const fn (*anyopaque) void = null,
    // The focused native text field's laid-out rect + id + the time it was last shown,
    // recorded by show_text_field, so a scroll can keep the focused field visible above the
    // soft keyboard. kbd_scrolled_id/top record the field and keyboard line a scroll last
    // adjusted for: it nudges again only when the keyboard rises past that line (it is still
    // opening), never every frame, which would fight the user's own scrolling.
    focused_field_rect: ?[4]f32 = null,
    focused_field_id: u32 = 0,
    focused_field_t: f64 = -1,
    kbd_scrolled_id: u32 = 0,
    kbd_scrolled_top: f32 = 1e9,
    kbd_scrolled_h: f32 = 0,
    // Absolute Y (points) where the soft keyboard starts; a huge value means no keyboard.
    // A keyboard-aware scroll keeps the focused field above this line.
    kbd_top_y: f32 = 1e9,
    // Controls the app floats on the keyboard (keyboard_riders): declared during a build,
    // read by the next frame's scrolls, since a HUD declaring them builds after the body.
    kbd_riders: f32 = 0,
    // A textarea with code_edits holds the focus this frame (the code key row shows for it),
    // and last frame's, for views built before the editor.
    code_focus: bool = false,
    code_focus_last: bool = false,
    kbd_riders_last: f32 = 0,
    // Back navigation: the navigator publishes its stack depth each frame so the
    // Android backend knows whether a Back press should pop (consume it) or
    // background the app (depth 1). back_pressed is set by that backend on a Back
    // it consumed; Esc on desktop arrives through the normal key queue instead.
    nav_depth: u32 = 1,
    // Android's predictive back gesture (API 34), as the navigator and a sheet draw it: live
    // while the finger is on, easing back after a cancel, and left as it was at a commit for
    // the pop that follows to carry on from.
    back_gesture: BackGesture = .{},
    back_pressed: bool = false,
    scale_factor: f32 = 2.0,
    last_pane_w: f32 = 0,
    last_pane_h: f32 = 0,
    run_state: ?*RunState = null,
    // The screen-reader side table; empty (no allocation) until an assistive technology asks.
    semantics: semantics.State = .{},

    pub fn init(
        self: *PaintContext,
        handle: CustomShellHandle,
        allocator: std.mem.Allocator,
    ) !void {
        self.handle = handle;
        self.allocator = allocator;
        self.renderer = try renderer.Renderer.init(handle.metal_layer);
        self.text_system = text_system.TextSystem.init(allocator, self.renderer.get_device());
        self.icon_system = icon_system.IconSystem.init(allocator, self.text_system.mono_atlas());
        self.color_atlas = app_icon.ColorAtlas.init(allocator, self.renderer.get_device());
        self.app_icon_resolver = app_icon.AppIconResolver.init(allocator, &self.color_atlas);
        self.prims = .empty;
        self.sprites = .empty;
        self.color_sprites = .empty;
        self.hitboxes = .empty;
        self.mouse_x = -1;
        self.mouse_y = -1;
        self.mouse_inside = false;
        self.drag_cb = null;
        self.drag_ctx = null;
        self.drag_end_cb = null;
        // The runtimes build the context undefined, so the defaults never apply: the gesture
        // state a first touch or release reads (a callback among it) must be set here.
        self.drag_cancel_cb = null;
        self.drag_yields = false;
        self.touch_cancelled = false;
        self.touch_pending = false;
        self.hscroll_n = 0;
        self.atlas_short = .none;
        self.semantics = .{};
        self.touch_long_checked = false;
        self.touch_long_fired = false;
        self.hover_suppressed = false;
        self.back_pressed = false;
        self.back_swipe_cb = null;
        self.back_swipe_end = null;
        self.back_swipe_cancel = null;
        self.back_swipe_ctx = null;
        self.scroll_y = 0;
        self.max_scroll_y = 0;
        self.wheel_dy = 0;
        self.wheel_dx = 0;
        self.wheel_by_finger = false;
        self.key_len = 0;
        self.later_len = 0;
        self.code_focus = false;
        self.code_focus_last = false;
        self.raw_len = 0;
        self.cursor = .default;
        self.animating = false;
        self.motion = false;
        // Read at the first frame's start, before any view could declare riders.
        self.kbd_riders = 0;
        self.kbd_riders_last = 0;
        self.kbd_scrolled_id = 0;
        self.kbd_scrolled_top = 1e9;
        self.kbd_scrolled_h = 0;
        self.base_s = process_base_s();
        self.now_s = monotonic_seconds() - self.base_s;
        std.debug.assert(self.now_s >= 0);
        self.press_t = -10; // no press yet: nothing a first click could count on from
        self.touch_tracker = .{};
        self.drawn_s = 0;
        self.last_drawn_s = 0;
        self.held_back = .{ 0, 0 };
        self.wheel_moved = false;
        self.catch_up_at = null;
        self.is_lifting = false;
        self.back_gesture = .{};
        self.touch_seq = 0;
        self.release_seq = 0;
        self.release_v = .{ 0, 0 };
        self.touch_owner = 0;
        self.over = .{};
        self.last_over = .{};
        self.coast_n = 0;
        self.caught = 0;
        self.scroll_settling = false;
        self.touch_stops_fling = false;
        self.stretch_ends = custom_shell.edge_stretch();
        self.scrolls_as_ios = custom_shell.scrolls_as_ios();
        self.press_x = -1e6;
        self.press_y = -1e6;
        self.press_run = 0;
        self.redraw_at = null;
        self.redraw_scheduled_only = false;
        self.shown_hash = null;
        self.blur_modal = false;
        self.backdrop_prims = 0;
        self.backdrop_sprites = 0;
        self.backdrop_color = 0;
        self.frost_count = 0;
        self.layer_count = 0;
        self.block_hover = false;
        self.block_keys = false;
        self.text_field_active = false;
        // Input may come before the first frame, and that frame reads the rest.
        self.text_focus_ctx = null;
        self.text_focus_blur = null;
        self.focused_field_rect = null;
        self.focused_field_id = 0;
        self.focused_field_t = -1;
        self.hovered_id = "";
        self.has_drop = false;
        self.drop_count = 0;
        self.nav_depth = 1;
        // Rasterize glyphs at the real device scale: a 1x surface fed 2x
        // rasters is a permanent linear downsample (soft text). macOS pins the
        // 2x default - its shell exposes no scale query on the handle and
        // Retina is the configuration the Metal backend is verified on.
        self.scale_factor = if (builtin.os.tag == .macos)
            2.0
        else
            handle.backing_scale_factor();
        self.last_pane_w = 0;
        self.last_pane_h = 0;
        self.prev_hover_ctx = null;
    }

    pub fn request_redraw(self: *PaintContext) void {
        self.renderer.request_redraw();
    }

    // Whether the window is fully covered or hidden: nothing it draws can be seen, so a caret
    // blink or a poll waits for the occlusion flip, which redraws the window on reveal.
    pub fn occluded(self: *const PaintContext) bool {
        if (comptime !@hasDecl(CustomShellHandle, "is_occluded")) return false;
        return self.handle.is_occluded();
    }

    // An animation draws every vsync while it can be seen. Hidden, nothing it draws shows, so it
    // only steps HIDDEN_ANIMATION_S apart: a view that polls through its spinner still lands its
    // result, a work's own nudge lands it at once, and no full-rate frames burn in the dark.
    fn animate_tick(self: *PaintContext) void {
        std.debug.assert(self.animating);
        if (!self.occluded()) return self.renderer.request_redraw();
        const at = self.now_s + HIDDEN_ANIMATION_S;
        self.redraw_at = if (self.redraw_at) |cur| @min(cur, at) else at;
        std.debug.assert(self.redraw_at.? <= at);
    }

    // demand_ms for the loop: a hidden window with nothing scheduled needs no idle wakeups.
    pub fn loop_demand_ms(self: *const PaintContext) i32 {
        const demand = self.demand_ms();
        if (demand >= 0 or !self.occluded()) return demand;
        std.debug.assert(demand == -1);
        return display_link.demand_hidden;
    }

    // What this window needs from its vsync link after a tick: 0 = the next frame (an
    // animation, or a redraw still pending), >0 = a scheduled redraw this many ms out,
    // -1 = nothing until input or a redraw request.
    pub fn demand_ms(self: *const PaintContext) i32 {
        if (self.renderer.dirty) return 0;
        // A hidden animation's next step is HIDDEN_ANIMATION_S out, whatever else is scheduled.
        const step_ms: i32 = @intFromFloat(HIDDEN_ANIMATION_S * 1000);
        if (self.animating and !self.occluded()) return 0;
        const own = self.redraw_at orelse self.catch_up_at;
        var at = own orelse return if (self.animating) step_ms else -1;
        if (self.catch_up_at) |c| at = @min(at, c);
        const ms = @max(0.0, (at - (monotonic_seconds() - self.base_s)) * 1000.0);
        const out: i32 = @intFromFloat(@min(ms, 3_600_000.0));
        std.debug.assert(out >= 0);
        return if (self.animating) @min(out, step_ms) else out;
    }

    // This frame moves something on screen and the next must come: animating, and the motion a
    // high refresh rate is asked for while it lasts (Android). Timed redraws never ask.
    pub fn move(self: *PaintContext) void {
        self.animating = true;
        self.motion = true;
    }

    // Schedule one redraw ~seconds from now. Cheaper than animating every vsync
    // for a slow refresh (a clock, a resource meter); re-arm each frame to repeat.
    // The earliest request wins, so independent schedulers in one frame (e.g. a 1 s
    // meter and a 0.5 s caret blink) compose instead of the last one clobbering the rest.
    pub fn request_redraw_after(self: *PaintContext, seconds: f64) void {
        const at = self.now_s + seconds;
        self.redraw_at = if (self.redraw_at) |cur| @min(cur, at) else at;
    }

    // Record the topmost hover-id box under the pointer. Call once per frame after
    // every hitbox is registered; ids are stable (caller literals), so the value
    // survives to the next frame's build where a view reveals its hovered row.
    pub fn refresh_hover(self: *PaintContext) void {
        var id: []const u8 = "";
        if (self.mouse_inside) {
            var i: usize = self.hitboxes.items.len;
            while (i > 0) {
                i -= 1;
                const hb = self.hitboxes.items[i];
                if (hb.hover_id.len == 0) continue;
                if (self.mouse_x >= hb.x and self.mouse_x < hb.x + hb.w and
                    self.mouse_y >= hb.y and self.mouse_y < hb.y + hb.h)
                {
                    id = hb.hover_id;
                    break;
                }
            }
        }
        if (std.mem.eql(u8, id, self.hovered_id)) return;
        const n = @min(id.len, self.hovered_buf.len);
        @memcpy(self.hovered_buf[0..n], id[0..n]);
        self.hovered_id = self.hovered_buf[0..n];
        self.renderer.request_redraw();
    }

    // The pointer shape the topmost hitbox under the pointer asks for, unless something asked
    // outright this frame (a resize handle). The paint tick calls it after the frame is built,
    // before the shape is applied.
    pub fn resolve_cursor(self: *PaintContext) void {
        if (self.cursor != .default or !self.mouse_inside) return;
        var i: usize = self.hitboxes.items.len;
        while (i > 0) {
            i -= 1;
            const hb = self.hitboxes.items[i];
            if (self.mouse_x >= hb.x and self.mouse_x < hb.x + hb.w and
                self.mouse_y >= hb.y and self.mouse_y < hb.y + hb.h)
            {
                self.cursor = hb.cursor orelse .default;
                return;
            }
        }
    }

    pub fn add_hitbox(self: *PaintContext, hb: HitBox) !void {
        var h = hb;
        // Inside a scroll viewport or a clip box, only the visible part takes input.
        if (self.hit_clip) |c| {
            const x0 = @max(h.x, c[0]);
            const y0 = @max(h.y, c[1]);
            const x1 = @min(h.x + h.w, c[0] + c[2]);
            const y1 = @min(h.y + h.h, c[1] + c[3]);
            if (x1 <= x0 or y1 <= y0) return;
            h.x = x0;
            h.y = y0;
            h.w = x1 - x0;
            h.h = y1 - y0;
        }
        // refresh_hover skips boxes with no hover_id, so a modal over the body would not hide one.
        if (self.block_hover) h.hover_id = "";
        try self.hitboxes.append(self.allocator, h);
    }

    // Narrow the clip that add_hitbox applies, for the children of a scroll or clip box.
    // Returns the previous clip, to hand back to pop_hit_clip once the children are drawn.
    pub fn push_hit_clip(self: *PaintContext, r: [4]f32) ?[4]f32 {
        const prev = self.hit_clip;
        var c = r;
        if (prev) |p| {
            const x0 = @max(c[0], p[0]);
            const y0 = @max(c[1], p[1]);
            const x1 = @min(c[0] + c[2], p[0] + p[2]);
            const y1 = @min(c[1] + c[3], p[1] + p[3]);
            c = .{ x0, y0, @max(0, x1 - x0), @max(0, y1 - y0) };
        }
        self.hit_clip = c;
        return prev;
    }

    pub fn pop_hit_clip(self: *PaintContext, prev: ?[4]f32) void {
        self.hit_clip = prev;
    }

    pub fn is_hovered(self: *const PaintContext, x: f32, y: f32, w: f32, h: f32) bool {
        if (self.hover_suppressed) return false;
        return self.pointer_over(x, y, w, h);
    }

    // The pointer is over the box, ignoring a touch's suppressed press highlight: a scroll
    // region keeps receiving the finger's drag after the press stopped being a tap.
    pub fn pointer_over(self: *const PaintContext, x: f32, y: f32, w: f32, h: f32) bool {
        if (!self.mouse_inside or self.block_hover) return false;
        return self.mouse_x >= x and self.mouse_x < x + w and
            self.mouse_y >= y and self.mouse_y < y + h;
    }

    // How far a scroll moves what goes only across: a wheel that turns down does too, but not a
    // finger that goes down, as that is for the scroll around it.
    pub fn wheel_across(self: *const PaintContext) f32 {
        std.debug.assert(!std.math.isNan(self.wheel_dx));
        std.debug.assert(!std.math.isNan(self.wheel_dy));
        if (self.wheel_dx != 0) return self.wheel_dx;
        return if (self.wheel_by_finger) 0 else self.wheel_dy;
    }

    // Whether a point (in points) hits an interactive titlebar component
    // CONTAINED within the band. The Windows custom shell uses this so a click on
    // a titlebar component reaches it (HTCLIENT) while empty band area drags the
    // window (HTCAPTION). Band-containment (hb fits in [0, band_h]) excludes any
    // full-window backstop hitbox the consumer registers, so drag still works.
    pub fn point_over_titlebar_control(
        self: *const PaintContext,
        x: f32,
        y: f32,
        band_h: f32,
    ) bool {
        for (self.hitboxes.items) |hb| {
            if (hb.y + hb.h > band_h + 2) continue;
            if (x >= hb.x and x < hb.x + hb.w and y >= hb.y and y < hb.y + hb.h) return true;
        }
        return false;
    }

    pub fn on_mouse_moved(self: *PaintContext, x: f32, y: f32) void {
        // A finger that scrolled may have left it set, and only the next touch clears it.
        if (web.is_web) self.hover_suppressed = false;
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        self.renderer.request_redraw();
    }

    pub fn on_mouse_exited(self: *PaintContext) void {
        std.debug.assert(!self.touch_cancelled or has_touch);
        std.debug.assert(self.drag_cancel_cb == null or self.drag_cb != null);
        self.mouse_inside = false;
        // A touch cancelled by the system (an alert, a system gesture) exits before its
        // up, so the pending tap drops instead of firing on a row the finger never left.
        if (custom_shell.touching()) {
            self.touch_pending = false;
            if (self.drag_cb != null) self.touch_cancelled = true;
        }
        self.renderer.request_redraw();
    }

    // AppKit scrollingDeltaY > 0 = swipe down = content moves down = top of
    // content revealed, so the offset decreases toward 0.
    pub fn on_scroll(self: *PaintContext, dx: f32, dy: f32) void {
        self.scroll_y = std.math.clamp(self.scroll_y - dy, 0, self.max_scroll_y);
        self.wheel_by_finger = false;
        self.wheel_dy += dy;
        self.wheel_dx += dx;
        self.renderer.request_redraw();
    }

    // A key sent from inside a build, for the next frame (on_key's would be dropped with the
    // frame's own). The caller keeps frames coming while it sends them (move()), as a held
    // code key does: a redraw asked for mid-build is cleared with the frame.
    pub fn on_key_next_frame(self: *PaintContext, ev: custom_shell.KeyEvent) void {
        std.debug.assert(self.later_len <= self.later_keys.len);
        if (self.later_len < self.later_keys.len) {
            self.later_keys[self.later_len] = ev;
            self.later_len += 1;
        }
        self.request_redraw();
    }

    pub fn on_key(self: *PaintContext, ev: custom_shell.KeyEvent) void {
        debug.note_input();
        frame_stats.note_key();
        if (self.key_len < self.key_events.len) {
            self.key_events[self.key_len] = ev;
            self.key_len += 1;
        }
        self.renderer.request_redraw();
    }

    pub fn keys(self: *const PaintContext) []const custom_shell.KeyEvent {
        return self.key_events[0..self.key_len];
    }

    // Mark a frosted region (x, y, w, h, corner, strength in points). The frame's first one
    // sets the backdrop split: everything drawn so far blurs under every region, and what
    // draws after stays crisp on top.
    pub fn add_frost(self: *PaintContext, b: *const RenderBuilder, rect: [6]f32) void {
        std.debug.assert(self.frost_count <= self.frost_rects.len);
        std.debug.assert(rect[2] >= 0);
        if (self.frost_count == 0) {
            self.backdrop_prims = @intCast(b.prims.items.len);
            self.backdrop_sprites = @intCast(b.sprites.items.len);
            self.backdrop_color = @intCast(b.color_sprites.items.len);
        }
        if (self.frost_count < self.frost_rects.len) {
            self.frost_rects[self.frost_count] = rect;
            self.frost_marks[self.frost_count] = .{
                @intCast(b.prims.items.len),
                @intCast(b.sprites.items.len),
                @intCast(b.color_sprites.items.len),
            };
            self.frost_count += 1;
        }
    }

    // Where a focused field must stay above: the keyboard's top, less the controls the app
    // floats on it (keyboard_riders, declared last frame). Huge when the keyboard is closed.
    pub fn kbd_line(self: *const PaintContext) f32 {
        std.debug.assert(self.kbd_riders_last >= 0);
        std.debug.assert(!std.math.isNan(self.kbd_top_y));
        if (self.kbd_top_y >= 1e8) return self.kbd_top_y;
        return self.kbd_top_y - self.kbd_riders_last;
    }

    // Starts a z-order layer: what is drawn from here on covers everything before it.
    pub fn mark_layer(self: *PaintContext, b: *const RenderBuilder) void {
        std.debug.assert(self.layer_count <= self.layer_marks.len);
        std.debug.assert(b.prims.items.len < std.math.maxInt(u32));
        if (self.layer_count == self.layer_marks.len) return;
        self.layer_marks[self.layer_count] = .{
            @intCast(b.prims.items.len),
            @intCast(b.sprites.items.len),
            @intCast(b.color_sprites.items.len),
        };
        self.layer_count += 1;
    }

    // Whether a back-navigation was requested this frame: Esc on desktop (through
    // the key queue) or the platform Back button (the back_pressed flag, cleared
    // here). The navigator calls it once per frame to pop the route stack.
    pub fn take_back(self: *PaintContext) bool {
        var requested = self.back_pressed;
        self.back_pressed = false;
        for (self.keys()) |ke| {
            if (ke.code == .escape) requested = true;
        }
        return requested;
    }

    pub fn on_raw_event(self: *PaintContext, ev: input.InputEvent) void {
        std.debug.assert(self.raw_len <= self.raw_events.len);
        if (self.raw_len < self.raw_events.len) {
            self.raw_events[self.raw_len] = ev;
            self.raw_len += 1;
        }
        self.renderer.request_redraw();
    }

    pub fn raw_inputs(self: *const PaintContext) []const input.InputEvent {
        return self.raw_events[0..self.raw_len];
    }

    // The file drop that landed this frame, or null. Paths are decoded absolute paths
    // (slices into drop_buf, valid this frame); x/y is the window-space drop point.
    pub fn dropped_files(self: *const PaintContext) ?FileDrop {
        if (!self.has_drop or self.drop_count == 0) return null;
        return .{ .paths = self.drop_paths[0..self.drop_count], .x = self.drop_x, .y = self.drop_y };
    }

    // Decode a platform file drop into drop_buf/drop_paths. `data` is newline-separated
    // (CR/LF), one entry per file, in EITHER form so every backend can pass what its OS
    // hands it: a `file://` URI (percent-encoded, as X11 XDND delivers it) or a plain
    // absolute path (`/Users/...` or `C:\...` - what macOS NSURL.path / Windows
    // DragQueryFile give). `#` lines and non-absolute/non-file entries are skipped.
    pub fn on_file_drop_data(self: *PaintContext, data: [*]const u8, len: usize, x: f32, y: f32) void {
        self.drop_count = 0;
        var out: usize = 0;
        var lines = std.mem.tokenizeAny(u8, data[0..len], "\r\n");
        while (lines.next()) |raw| {
            if (self.drop_count >= self.drop_paths.len) break;
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0 or line[0] == '#') continue;
            const is_uri = std.mem.startsWith(u8, line, "file://");
            const path_at: usize = if (is_uri)
                (file_uri_path_start(line) orelse continue)
            else if (looks_absolute(line)) 0 else continue; // drop non-file URIs / junk
            const start = out;
            var i: usize = path_at;
            while (i < line.len and out < self.drop_buf.len) {
                if (is_uri and line[i] == '%' and i + 2 < line.len) {
                    self.drop_buf[out] = (hex_val(line[i + 1]) << 4) | hex_val(line[i + 2]);
                    i += 3;
                } else {
                    self.drop_buf[out] = line[i];
                    i += 1;
                }
                out += 1;
            }
            if (out > start) {
                self.drop_paths[self.drop_count] = self.drop_buf[start..out];
                self.drop_count += 1;
            }
        }
        if (self.drop_count > 0) {
            self.drop_x = x;
            self.drop_y = y;
            self.has_drop = true;
            self.renderer.request_redraw();
        }
    }

    // Enter/leave relative capture; while grabbed, input arrives via raw_inputs()
    // instead of the UI, and Escape releases it.
    pub fn set_grab(self: *PaintContext, on: bool) void {
        _ = self;
        custom_shell.set_grab(on);
    }

    pub fn grabbed(self: *const PaintContext) bool {
        _ = self;
        return custom_shell.is_grabbed();
    }

    pub fn set_cursor(self: *PaintContext, kind: custom_shell.CursorKind) void {
        self.cursor = kind;
    }

    // The native editor (a shared singleton NSTextField); the focused input shows
    // it over its rect and polls the value. Claiming it keeps the runtime from
    // hiding it this frame.
    // Returns whether the editor was actually shown for this window. It is not,
    // and the caller should skip its caret/value poll, when another window owns
    // the shared editor (only the key window may host it).
    pub fn show_text_field(
        self: *PaintContext,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        initial: []const u8,
        font_size: f32,
        rgba: types.Rgba,
        password: bool,
        secure: bool,
        numeric: bool,
        id: u32,
    ) bool {
        const shown = custom_shell.show_text_field(
            self.handle,
            x,
            y,
            w,
            h,
            initial,
            font_size,
            rgba,
            password,
            secure,
            numeric,
            id,
        );
        if (shown) {
            self.text_field_active = true;
            self.focused_field_rect = .{ x, y, w, h };
            self.focused_field_id = id;
            self.focused_field_t = self.now_s;
        }
        return shown;
    }
    // A focused multi-line editor on a touch platform: raise the soft keyboard in delta mode,
    // whose edits come back through the key queue (android ime, ios key_input). [x, y, w, h] is
    // the caret, kept above the keyboard like a focused field. No-op on desktops.
    pub fn show_text_delta(self: *PaintContext, x: f32, y: f32, w: f32, h: f32) void {
        if (comptime !has_touch) return;
        // A browser's keyboard follows place_text_caret.
        if (comptime !web.is_web) {
            if (!custom_shell.show_text_delta()) return;
            self.text_field_active = true;
        }
        if (self.focused_field_id != DELTA_FIELD_ID) self.focused_field_t = self.now_s;
        // Grown since the last frame: a scroll reads this rect a frame late, so draw once more.
        if (self.focused_field_rect) |r| if (self.focused_field_id == DELTA_FIELD_ID and h > r[3]) self.request_redraw_after(0);
        self.focused_field_rect = .{ x, y, w, h };
        self.focused_field_id = DELTA_FIELD_ID;
    }

    pub fn text_field_value(self: *PaintContext, buf: []u8) []const u8 {
        _ = self;
        return custom_shell.text_field_value(buf);
    }
    pub fn text_field_special(self: *PaintContext) ?custom_shell.FieldKey {
        _ = self;
        return custom_shell.text_field_special();
    }
    pub fn text_field_caret(self: *PaintContext) usize {
        _ = self;
        return custom_shell.text_field_caret();
    }
    pub fn set_field_intercept(self: *PaintContext, on: bool) void {
        _ = self;
        custom_shell.set_field_intercept(on);
    }
    pub fn text_field_replace(self: *PaintContext, a: usize, b: usize, text: []const u8) void {
        _ = self;
        custom_shell.text_field_replace(a, b, text);
    }
    pub fn hide_text_field(self: *PaintContext) void {
        custom_shell.hide_text_field(self.handle);
    }

    // Colorize the focused native editor's text per `spans` and set `font` live
    // while editing (native-painted backends only; a no-op on the overlay ones,
    // which the kit colors itself). See custom_shell.color_text_field.
    pub fn color_text_field(
        self: *PaintContext,
        value: []const u8,
        spans: []const types.FieldSpan,
        base: types.Rgba,
        font: ?[]const u8,
        font_size: f32,
    ) void {
        _ = self;
        custom_shell.color_text_field(value, spans, base, font, font_size);
    }

    pub fn on_mouse_down(self: *PaintContext, x: f32, y: f32) void {
        if (custom_shell.touching()) return self.touch_down(x, y);
        // A press soon after the last and close by counts on from it, wherever it lands: the
        // press that focuses a field is the first of a double press on it. The clock is read
        // here, since now_s is the last frame's and an idle window draws none.
        const t = monotonic_seconds() - self.base_s;
        const near = @abs(x - self.press_x) <= MULTI_PRESS_PT and
            @abs(y - self.press_y) <= MULTI_PRESS_PT;
        const soon = t - self.press_t <= MULTI_PRESS_S;
        self.press_run = if (near and soon) @min(self.press_run + 1, 3) else 1;
        self.press_t = t;
        self.press_x = x;
        self.press_y = y;
        self.press_at(x, y);
    }

    // Touch semantics: a tap clicks on RELEASE and only if the finger stayed put, so a
    // drag that starts on a row scrolls instead of opening it; a press held still for
    // LONG_PRESS_S fires on_long_press instead. A drag-capturing control (on_point: a
    // slider, a pane divider) still grabs the pointer on the press itself.
    fn touch_down(self: *PaintContext, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true; // the press highlight (hover_bg) shows under the finger
        self.hover_suppressed = false;
        self.touch_cancelled = false;
        self.touch_axis = .free;
        self.held_back = .{ 0, 0 };
        self.is_lifting = false;
        if (self.top_hitbox(x, y)) |hb| if (hb.on_point != null and !hb.hold_to_drag) {
            self.touch_pending = false;
            self.touch_x0 = x; // a yielding control measures its slop from here
            self.touch_y0 = y;
            self.touch_t0 = monotonic_seconds() - self.base_s; // and its yield window
            return self.press_at(x, y);
        };
        self.touch_pending = true;
        self.touch_x0 = x;
        self.touch_y0 = y;
        self.touch_t0 = monotonic_seconds() - self.base_s;
        self.touch_long_checked = false;
        self.touch_long_fired = false;
        self.renderer.request_redraw();
    }

    fn touch_up(self: *PaintContext) void {
        const tap = self.touch_pending and !self.touch_long_fired and !self.touch_stops_fling;
        self.touch_pending = false;
        if (tap) self.press_at(self.touch_x0, self.touch_y0);
    }

    fn top_hitbox(self: *const PaintContext, x: f32, y: f32) ?HitBox {
        const i = top_hitbox_index(self.hitboxes.items, x, y) orelse return null;
        return self.hitboxes.items[i];
    }

    // Run once a frame: fire the long-press when a still press crosses the delay.
    fn check_long_press(self: *PaintContext) void {
        if (!self.touch_pending or self.touch_long_checked) return;
        const held = self.now_s - self.touch_t0;
        if (held < LONG_PRESS_S) return self.request_redraw_after(LONG_PRESS_S - held);
        self.touch_long_checked = true; // no handler under the finger: the release still taps
        const hb = self.top_hitbox(self.touch_x0, self.touch_y0) orelse return;
        if (hb.hold_to_drag and hb.on_point != null) return self.hold_capture(hb);
        const cb = hb.on_long_press orelse return;
        self.touch_long_fired = true;
        cb(hb.ctx);
        self.hover_suppressed = true; // drop the press highlight once the action took over
        self.renderer.request_redraw();
    }

    // A press held still on a hold_to_drag box: it takes the touch from here, as a press on a
    // capturing box does at once, so the release ends its drag rather than tapping.
    fn hold_capture(self: *PaintContext, hb: HitBox) void {
        std.debug.assert(hb.hold_to_drag);
        std.debug.assert(self.touch_pending);
        self.touch_long_fired = true;
        self.touch_pending = false;
        if (hb.on_long_press) |cb| cb(hb.ctx);
        self.press_at(self.touch_x0, self.touch_y0);
        self.hover_suppressed = true;
        self.renderer.request_redraw();
    }

    fn press_at(self: *PaintContext, x: f32, y: f32) void {
        debug.note_input();
        // A capture still held at a new press lost its release (the system kept it): end that
        // drag first, so the press is a press to whatever it lands on, not a move of the old.
        if (!custom_shell.touching() and self.drag_cb != null) self.end_capture();
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        var hit_ctx: ?*anyopaque = null;
        var handled = false;
        var i: usize = self.hitboxes.items.len;
        while (i > 0) {
            i -= 1;
            const hb = self.hitboxes.items[i];
            if (x >= hb.x and x < hb.x + hb.w and y >= hb.y and y < hb.y + hb.h) {
                hit_ctx = hb.ctx;
                if (hb.on_point) |cb| {
                    cb(hb.ctx, x, y);
                    self.drag_cb = cb;
                    self.drag_ctx = hb.ctx;
                    self.drag_end_cb = hb.on_drag_end;
                    self.drag_cancel_cb = hb.on_drag_cancel; // null: a cancel finishes it
                    self.drag_yields = custom_shell.touching() and hb.yield_vertical;
                } else if (hb.on_click) |cb| {
                    cb(hb.ctx);
                }
                handled = true;
                break;
            }
        }
        // A press anywhere but on the focused editor drops its focus (click-outside).
        // The editor's own hitbox shares its ctx, so hitting it leaves focus intact.
        if (self.text_focus_ctx) |fc| if (hit_ctx != fc) {
            if (self.text_focus_blur) |blur| blur(fc);
            self.text_focus_ctx = null;
            self.text_focus_blur = null;
            handled = true; // redraw to show the unfocus even on empty space
        };
        if (handled) self.renderer.request_redraw();
    }

    // A whole tap at a point, press and release at once, with no pointer left behind: how a
    // screen reader activates an element that has no action of its own.
    pub fn tap_at(self: *PaintContext, x: f32, y: f32) void {
        std.debug.assert(!std.math.isNan(x));
        std.debug.assert(!std.math.isNan(y));
        self.press_run = 1; // an activation is one press, whatever the mouse did last
        self.press_at(x, y);
        self.on_mouse_up();
        self.mouse_inside = false;
        self.renderer.request_redraw();
    }

    pub fn on_right_mouse_down(self: *PaintContext, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        var i: usize = self.hitboxes.items.len;
        while (i > 0) {
            i -= 1;
            const hb = self.hitboxes.items[i];
            if (x >= hb.x and x < hb.x + hb.w and y >= hb.y and y < hb.y + hb.h) {
                if (hb.on_context) |cb| {
                    cb(hb.ctx, x, y);
                    self.renderer.request_redraw();
                    return;
                }
            }
        }
    }

    pub fn on_middle_mouse_down(self: *PaintContext, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        var i: usize = self.hitboxes.items.len;
        while (i > 0) {
            i -= 1;
            const hb = self.hitboxes.items[i];
            if (x >= hb.x and x < hb.x + hb.w and y >= hb.y and y < hb.y + hb.h) {
                if (hb.on_middle) |cb| {
                    cb(hb.ctx);
                    self.renderer.request_redraw();
                    return;
                }
            }
        }
    }

    pub fn on_mouse_dragged(self: *PaintContext, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        if (self.drag_cb) |cb| cb(self.drag_ctx, x, y);
        self.renderer.request_redraw();
    }

    pub fn on_mouse_up(self: *PaintContext) void {
        std.debug.assert(!self.touch_cancelled or has_touch);
        std.debug.assert(self.drag_cancel_cb == null or self.drag_cb != null);
        if (custom_shell.touching()) self.touch_up();
        const cancel = if (self.touch_cancelled) self.drag_cancel_cb else null;
        if (cancel) |cb| cb(self.drag_ctx) else if (self.drag_end_cb) |cb| cb(self.drag_ctx);
        self.touch_cancelled = false;
        self.clear_capture();
        self.renderer.request_redraw();
    }

    // Ends a drag whose release never came, as a release would.
    fn end_capture(self: *PaintContext) void {
        std.debug.assert(self.drag_cb != null);
        if (self.drag_end_cb) |cb| cb(self.drag_ctx);
        self.touch_cancelled = false;
        self.clear_capture();
        // The control it ended draws its resting state even if the new press lands on nothing.
        self.renderer.request_redraw();
    }

    fn clear_capture(self: *PaintContext) void {
        self.drag_cb = null;
        self.drag_ctx = null;
        self.drag_end_cb = null;
        self.drag_cancel_cb = null;
        self.drag_yields = false;
    }

    // A scroll coasting on this frame, its viewport and the hitboxes its content added
    // (from `hit0` on), for a press on it to catch (on_touch_sample).
    pub fn note_coast(self: *PaintContext, view: [4]f32, owner: usize, hit0: usize) void {
        std.debug.assert(self.coast_n <= COAST_MAX);
        std.debug.assert(hit0 <= self.hitboxes.items.len);
        std.debug.assert(owner != 0);
        if (self.coast_n == COAST_MAX) return;
        const hit1 = self.hitboxes.items.len;
        self.coasts[self.coast_n] = .{ .view = view, .owner = owner, .hit0 = hit0, .hit1 = hit1 };
        self.coast_n += 1;
    }

    // The coasting scroll a press at (x, y) lands on, as of the last frame drawn: inside its
    // viewport, on its own content or on nothing at all. A press on something drawn over it (a
    // tab bar, a floating button) is not on the scroll, and clicks as usual. 0 when none.
    fn press_catches(self: *const PaintContext, x: f32, y: f32) usize {
        const top = top_hitbox_index(self.hitboxes.items, x, y);
        return coast_caught(self.coasts[0..self.coast_n], top, x, y);
    }

    // A finger sample with its event time (Android, the web). A press starts a new touch, and one
    // that lands on a coasting scroll stops it and clicks nothing; the release leaves the
    // velocity, along the axis the drag kept, for the scroll the touch dragged to fling with.
    pub fn on_touch_sample(
        self: *PaintContext,
        phase: custom_shell.TouchPhase,
        t: f64,
        x: f32,
        y: f32,
    ) void {
        std.debug.assert(!std.math.isNan(x));
        std.debug.assert(!std.math.isNan(y));
        switch (phase) {
            .down => {
                self.touch_seq +%= 1;
                self.touch_owner = 0;
                self.touch_tracker.reset();
                self.touch_tracker.add(t, x, y);
                self.caught = self.press_catches(x, y);
                self.touch_stops_fling = self.caught != 0;
                if (self.touch_stops_fling) self.touch_long_checked = true; // no long press either
            },
            // A second finger down or up: the drag's position jumps between fingers, so the
            // velocity starts over rather than read the jump as speed.
            .pointer => self.touch_tracker.reset(),
            .move => self.touch_tracker.add(t, x, y),
            .up => {
                self.release_v = self.velocity_at(t);
                self.release_seq = self.touch_seq;
                if (comptime web.is_web) {
                    // A coast begins at the last frame drawn, so it covers this move too.
                    self.wheel_dx = 0;
                    self.wheel_dy = 0;
                }
                self.renderer.request_redraw();
            },
            .cancel => {
                self.release_v = .{ 0, 0 };
                self.release_seq = self.touch_seq;
            },
        }
    }

    // A browser holds back the first moves of a touch and then tells of them at once. The scroll
    // sets off at the finger's speed and makes up for them over the next frames, not in one jump.
    fn catch_up(self: *PaintContext) void {
        self.wheel_moved = self.wheel_dx != 0 or self.wheel_dy != 0;
        self.catch_up_at = null;
        if (self.is_lifting) {
            self.wheel_dx += self.held_back[0];
            self.wheel_dy += self.held_back[1];
        }
        const is_drag = custom_shell.touching() and self.drag_cb == null and !self.is_lifting;
        if (!is_drag or self.touch_tracker.len == 0) {
            self.held_back = .{ 0, 0 };
            return;
        }
        const tracker = &self.touch_tracker;
        const last = tracker.len - 1;
        const speed = tracker.velocity(tracker.t[last]);
        const way: [2]f32 = .{ tracker.x[last] - self.touch_x0, tracker.y[last] - self.touch_y0 };
        const age: f32 = @floatCast(@max(self.now_s - self.touch_t0, 1.0 / 120.0));
        const is_new = self.now_s - self.touch_t0 < CATCH_UP_S;
        // A frame of a new touch counts as one of 60 a second, however long it was held up.
        const longest: f64 = if (is_new) 1.0 / 60.0 else 0.25;
        const dt = std.math.clamp(self.now_s - self.last_drawn_s, 1.0 / 120.0, longest);
        const deltas: [2]*f32 = .{ &self.wheel_dx, &self.wheel_dy };
        for (deltas, &self.held_back, speed, way) |delta, *held, v, far| {
            if (!is_new and held.* == 0) continue;
            // Moves told of at once may carry one time, and so no speed.
            const pace = @max(@abs(v), @abs(far) / age);
            const step = fling.catch_up(delta.*, held.*, pace * @as(f32, @floatCast(dt)));
            delta.* = step.delta;
            held.* = step.held;
        }
    }

    // A frame before the finger's next move would show only a part of its step, so that one is
    // waited for while the finger moves.
    fn ask_catch_up(self: *PaintContext) void {
        if (self.held_back[0] == 0 and self.held_back[1] == 0) return;
        if (!self.wheel_moved) return self.move();
        self.catch_up_at = self.now_s + CATCH_UP_WAIT_S;
    }

    // The velocity of a release at time `t`, along the axis the drag kept.
    fn velocity_at(self: *const PaintContext, t: f64) [2]f32 {
        const v = self.touch_tracker.velocity(t);
        return switch (self.touch_axis) {
            .across => .{ v[0], 0 },
            .down => .{ 0, v[1] },
            .free => v,
        };
    }

    // The finger lifts at time `t`, and its release comes next. True when the scroll it moved
    // coasts from there and the coast covers its last move: it reaches back COAST_LEAD_S at most.
    // If not, the frame that the host draws first scrolls all that is left.
    fn lift(self: *PaintContext, t: f64) bool {
        const since_drawn = monotonic_seconds() - self.base_s - self.drawn_s;
        if (self.touch_owner != 0 and since_drawn <= COAST_LEAD_S) {
            const v = self.velocity_at(t);
            if (@max(@abs(v[0]), @abs(v[1])) >= fling.MIN_VELOCITY) return true;
        }
        self.is_lifting = true;
        if (self.held_back[0] != 0 or self.held_back[1] != 0) self.renderer.request_redraw();
        return false;
    }

    // The coast that the release's `velocity` sets off from `from`.
    pub fn coast(self: *const PaintContext, from: f32, velocity: f32) fling.Fling {
        const now = self.coast_start();
        if (comptime web.is_web) {
            if (self.scrolls_as_ios) return fling.start_decay(from, velocity, now);
        }
        return fling.start(from, velocity, now);
    }

    // When a coast set off: with the frame which last showed the drag. A coast that began with the
    // one after it would stand still for that frame.
    pub fn coast_start(self: *const PaintContext) f64 {
        std.debug.assert(self.last_drawn_s <= self.now_s);
        return @max(self.last_drawn_s, self.now_s - COAST_LEAD_S);
    }

    // Touch has no separate wheel: a finger drag scrolls the region under it,
    // UNLESS the press captured a draggable control (a slider rail), which then
    // drags instead. The mouse backends keep wheel and drag as distinct inputs and
    // never call this; only the touch backend routes a move through here.
    pub fn on_touch_move(self: *PaintContext, x: f32, y: f32) void {
        const dx = x - self.mouse_x; // deltas before the position update
        const dy = y - self.mouse_y;
        self.mouse_x = x;
        self.mouse_y = y;
        self.mouse_inside = true;
        // Past the slop the press is a scroll (or a back swipe), not a tap or long-press.
        const ox = @abs(x - self.touch_x0);
        const oy = @abs(y - self.touch_y0);
        if (self.touch_pending and (ox > TOUCH_SLOP or oy > TOUCH_SLOP)) {
            self.touch_pending = false;
            self.touch_axis = self.axis_for(ox, oy);
            self.claim_back_swipe(x, y);
        }
        if (self.drag_yields) self.yield_drag(x, y);
        if (!self.touch_pending and self.drag_cb == null) self.hover_suppressed = true; // no press highlight while scrolling
        if (self.drag_cb) |cb| {
            cb(self.drag_ctx, x, y);
        } else {
            // Feeds the wheel deltas the hovered scroll regions consume, along the drag's
            // axis only.
            switch (self.touch_axis) {
                .across => self.on_scroll(dx, 0),
                .down, .free => self.on_scroll(0, dy),
            }
            self.wheel_by_finger = true;
        }
        self.renderer.request_redraw();
    }

    // The axis this touch's drag keeps (lock_axis), from where it set off.
    pub const TouchAxis = @FieldType(PaintContext, "touch_axis");
    fn axis_for(self: *const PaintContext, ox: f32, oy: f32) TouchAxis {
        const at: [2]f32 = .{ self.touch_x0, self.touch_y0 };
        return lock_axis(ox, oy, at, self.hscrolls[0..self.hscroll_n]);
    }

    // A horizontal scroll's viewport, for axis_for: only the part the clip it sits in shows (a
    // strip half scrolled under a list's edge counts only where it can be seen), and none of it
    // under a dialog.
    pub fn note_hscroll(self: *PaintContext, view: [4]f32) void {
        std.debug.assert(self.hscroll_n <= HSCROLL_MAX);
        if (self.block_hover) return;
        if (self.hscroll_n == HSCROLL_MAX) return;
        const r = if (self.hit_clip) |c| (seen_part(view, c) orelse return) else view;
        self.hscrolls[self.hscroll_n] = r;
        self.hscroll_n += 1;
    }

    // Tells the page around a web app where the wheel still moves something: it scrolls the page
    // elsewhere, and does not reach the app. Whatever reads wheel_dx (axis 0) or wheel_dy (axis 1,
    // or 2 where that moves it across) calls this every frame, with its offset and the largest one.
    pub fn note_wheel(self: *const PaintContext, view: [4]f32, axis: u2, pos: f32, max: f32) void {
        if (comptime !web.is_web) return;
        if (self.block_hover) return;
        const seen = if (self.hit_clip) |c| (seen_part(view, c) orelse return) else view;
        web.rooms.add(seen, axis, pos, max);
    }

    // A yielding control keeps the touch once it moves across or the first YIELD_S has
    // passed; before that, a touch that leaves the slop more down than across is a scroll
    // after all: the control undoes and lets go.
    fn yield_drag(self: *PaintContext, x: f32, y: f32) void {
        std.debug.assert(self.drag_yields);
        std.debug.assert(has_touch);
        const dx = @abs(x - self.touch_x0);
        const dy = @abs(y - self.touch_y0);
        const late = monotonic_seconds() - self.base_s - self.touch_t0 > YIELD_S;
        // Moving across, or past the window: the control has the touch for good.
        if ((dx > TOUCH_SLOP and dx >= dy) or late) {
            self.drag_yields = false;
            return;
        }
        if (dy <= TOUCH_SLOP or dy < dx) return;
        self.touch_axis = self.axis_for(dx, dy); // the scroll it hands over to keeps an axis
        if (self.drag_cancel_cb) |cb| cb(self.drag_ctx); // never the release: nothing to commit
        self.drag_cb = null;
        self.drag_ctx = null;
        self.drag_end_cb = null;
        self.drag_cancel_cb = null;
        self.drag_yields = false;
    }

    // A press that left its slop going right, more across than down, becomes the back
    // swipe the navigator offered this frame: it follows the finger until the release.
    fn claim_back_swipe(self: *PaintContext, x: f32, y: f32) void {
        std.debug.assert(!self.touch_pending);
        std.debug.assert(!std.math.isNan(x));
        const cb = self.back_swipe_cb orelse return;
        if (self.drag_cb != null) return;
        const dx = x - self.touch_x0;
        if (dx <= TOUCH_SLOP or dx < 1.5 * @abs(y - self.touch_y0)) return;
        self.drag_cb = cb;
        self.drag_ctx = self.back_swipe_ctx;
        self.drag_end_cb = self.back_swipe_end;
        self.drag_cancel_cb = self.back_swipe_cancel;
        self.hover_suppressed = true;
        // The page starts following from here, as a native pan does once it is recognized.
        cb(self.back_swipe_ctx, x, y);
    }

    // A navigator that can pop offers its back swipe for this frame.
    pub fn offer_back_swipe(
        self: *PaintContext,
        ctx: ?*anyopaque,
        cb: *const fn (ctx: ?*anyopaque, x: f32, y: f32) void,
        end: *const fn (ctx: ?*anyopaque) void,
        cancel: *const fn (ctx: ?*anyopaque) void,
    ) void {
        std.debug.assert(ctx != null);
        std.debug.assert(touch_input);
        self.back_swipe_cb = cb;
        self.back_swipe_end = end;
        self.back_swipe_cancel = cancel;
        self.back_swipe_ctx = ctx;
    }

    pub fn tick(self: *PaintContext) ?Frame {
        // A minimized window has a degenerate client; skip painting it entirely
        // (its tiny titlebar band would underflow widths and assert in the kit).
        if (builtin.os.tag == .windows) {
            if (self.handle.is_minimized()) return null;
        }

        const size = self.handle.sync_drawable_size();
        const pane_w: f32 = @floatCast(size.width);
        const pane_h: f32 = @floatCast(size.height);

        // The scale is dynamic on non-macOS: Wayland learns it from a surface
        // enter after init, and a Windows window dragged onto a different-DPI
        // monitor changes scale mid-run.
        if (builtin.os.tag != .macos) {
            const live_scale = self.handle.backing_scale_factor();
            if (live_scale != self.scale_factor) {
                self.scale_factor = live_scale;
                self.renderer.request_redraw();
            }
        }

        // Skip degenerate frames (minimized / closing window): laying the node
        // tree out into a zero-size rect underflows widths and asserts in the kit.
        if (pane_w < 1 or pane_h < 1) return null;

        if (pane_w != self.last_pane_w or pane_h != self.last_pane_h) {
            self.last_pane_w = pane_w;
            self.last_pane_h = pane_h;
            self.renderer.request_redraw();
        }
        if (self.animating) self.animate_tick();
        if (@hasDecl(renderer.Renderer, "take_dropped_present")) {
            const pending = self.renderer.dropped_present_pending();
            if (pending and self.renderer.take_dropped_present(self.occluded())) {
                self.renderer.request_redraw();
            }
        }
        // A background job finished: render once so the view's poll() picks up the
        // result. The edge is consumed here, on the loop's own thread.
        if (background.took_completion()) self.renderer.request_redraw();
        self.now_s = monotonic_seconds() - self.base_s;
        // Filled again by this frame's coasting scrolls: until the next frame, the last one's.
        self.coast_n = 0;
        self.scroll_settling = false;
        if (has_touch) self.check_long_press();
        self.redraw_scheduled_only = false;
        if (self.redraw_at) |deadline| {
            if (self.now_s >= deadline) {
                self.redraw_at = null;
                self.redraw_scheduled_only = !self.renderer.dirty;
                self.renderer.request_redraw();
            }
        }
        if (self.catch_up_at) |at| if (self.now_s >= at) self.renderer.request_redraw();
        note_poll(self.animating, self.redraw_at, self.now_s);
        if (!self.renderer.dirty) return null;
        self.last_over = self.over;
        self.over = .{};
        self.last_drawn_s = self.drawn_s;
        self.drawn_s = self.now_s;
        if (comptime web.is_web) self.catch_up();
        self.text_system.next_frame(); // lines shaped from here on are this frame's

        self.prims.clearRetainingCapacity();
        self.sprites.clearRetainingCapacity();
        self.color_sprites.clearRetainingCapacity();
        self.hitboxes.clearRetainingCapacity();
        self.hscroll_n = 0;
        if (comptime web.is_web) {
            web.rooms.clear();
            web.keyboard.forget_chords();
        }
        self.hit_clip = null;

        const band = titlebar_band(self.handle.titlebar, self.handle.is_fullscreen(), pane_w);
        const band_on = band.height > 0;
        const top = band.height;
        // Band chrome first (bg + separator) so the consumer's titlebar content
        // draws on top. The library owns only the band and the traffic lights.
        if (band_on) {
            const th = self.handle.theme;
            var band_quad = Quad.init(0, 0, pane_w, top);
            _ = band_quad.set_background(th.background);
            self.prims.append(self.allocator, .{ .quad = band_quad }) catch {};
            if (self.handle.titlebar.separator) {
                var sep = Quad.init(0, top - 1, pane_w, 1);
                _ = sep.set_background(th.border);
                self.prims.append(self.allocator, .{ .quad = sep }) catch {};
            }
            // Windows and Linux draw their window controls into the band; macOS
            // uses native traffic lights repositioned by the platform layer.
            if (builtin.os.tag != .macos and band.window_controls) {
                self.draw_caption_buttons(pane_w, top);
            }
        }
        // Safe-area insets carve the body in from the surface edges (the mobile
        // system bars); zero on desktop, so the body math below is unchanged there.
        const insets = custom_shell.safe_area_insets();
        return .{
            .builder = .{
                .prims = &self.prims,
                .sprites = &self.sprites,
                .color_sprites = &self.color_sprites,
                .color_atlas = &self.color_atlas,
                .text_system = &self.text_system,
                .icon_system = &self.icon_system,
                .app_icon_resolver = &self.app_icon_resolver,
                .allocator = self.allocator,
                .scale_factor = self.scale_factor,
            },
            .width = pane_w,
            .height = pane_h,
            .body = .{
                .origin = .{ .x = insets.left, .y = top + insets.top },
                .size = .{
                    .width = pane_w - insets.left - insets.right,
                    .height = pane_h - top - insets.top - insets.bottom,
                },
            },
            .titlebar = band.content,
        };
    }

    // Asks both atlases once the frame is recorded. True when one was rebuilt because a
    // glyph or icon found no room: what the frame recorded points at tiles that are gone.
    fn atlases_rebuilt(self: *PaintContext) bool {
        if (comptime !@hasDecl(text_system.MonoAtlas, "boundary")) return false;
        const mono = self.text_system.mono_atlas();
        const held = self.atlas_note();
        const rebuilt_mono = mono.boundary();
        const rebuilt_color = self.color_atlas.boundary();
        const log = std.log.scoped(.zigui_atlas);
        if (rebuilt_mono) log.info(REBUILT_LINE, .{
            "glyph", if (held) |h| h.glyph_tiles else 0, mono.get_texture_size(),
        });
        if (rebuilt_color) log.info(REBUILT_LINE, .{
            "color", if (held) |h| h.color_tiles else 0, self.color_atlas.get_texture_size(),
        });
        if (!rebuilt_mono and !rebuilt_color) {
            self.note_short(mono.short() or self.color_atlas.short(), self.atlases_waiting());
            return false;
        }
        if (comptime debug.tools) frame_stats.note_rebuild();
        if (comptime @hasDecl(renderer.Renderer, "atlas_rebuilt")) {
            self.renderer.atlas_rebuilt();
        } else if (comptime @hasField(renderer.Renderer, "backdrop_cached")) {
            // A blur kept from an earlier frame was drawn from tiles that are gone.
            self.renderer.backdrop_cached = false;
        }
        return true;
    }

    const REBUILT_LINE = "atlas full: the {s} atlas dropped {d} tiles, now {d} px, frame " ++
        "drawn again";

    // A frame is about to be shown, whole or `short` of tiles. Each reason is logged once from
    // the first short frame until a whole frame is shown again, however many rebuilds and
    // short frames come between.
    fn note_short(self: *PaintContext, short: bool, waiting: bool) void {
        std.debug.assert(short or !waiting);
        const log = std.log.scoped(.zigui_atlas);
        if (!short) {
            self.atlas_short = .none;
            return;
        }
        if (waiting and self.atlas_short != .waited) {
            log.warn("the atlas holds an earlier picture's tiles and clears within {d} " ++
                "frames: some glyphs wait", .{atlas_pack.CLEAR_HOLD});
            self.atlas_short = .waited;
        } else if (self.atlas_short == .none) {
            log.warn("a frame needs more glyphs than the largest atlas holds: some are not " ++
                "drawn", .{});
            self.atlas_short = .oversize;
        }
    }

    // What the atlases hold, for the log and the frame summary; null on a backend that does
    // not count its tiles.
    fn atlas_note(self: *PaintContext) ?frame_stats.Atlases {
        if (comptime !@hasDecl(text_system.MonoAtlas, "tile_count")) return null;
        const mono = self.text_system.mono_atlas();
        std.debug.assert(mono.get_texture_size() > 0);
        return .{
            .glyph_px = mono.get_texture_size(),
            .glyph_tiles = mono.tile_count(),
            .color_px = self.color_atlas.get_texture_size(),
            .color_tiles = self.color_atlas.tile_count(),
        };
    }

    // An atlas showed the frame short and will clear once its hold ends. The hold is counted
    // in frames, so a still picture is drawn until then: at most atlas_pack.CLEAR_HOLD more.
    fn atlases_waiting(self: *PaintContext) bool {
        if (comptime !@hasDecl(text_system.MonoAtlas, "waiting")) return false;
        return self.text_system.mono_atlas().waiting() or self.color_atlas.waiting();
    }

    // An atlas had no texture for the frame's glyphs and will try to make one in the next
    // frame, a bounded number of times: the frame is drawn so that a still picture gets them.
    fn atlases_retrying(self: *PaintContext) bool {
        if (comptime !@hasDecl(text_system.MonoAtlas, "retrying")) return false;
        return self.text_system.mono_atlas().retrying() or self.color_atlas.retrying();
    }

    // False when the frame was dropped instead (an atlas was rebuilt under it), or when a
    // scheduled redraw recorded the picture already on screen.
    pub fn draw_frame(self: *PaintContext, frame: Frame) bool {
        _ = frame;
        // A finger scrolling, a coast or an end springing back on this frame: 120 Hz while it
        // moves, withdrawn on the frame the motion ends, before the loop goes idle.
        const scrolling = self.mouse_inside and !self.touch_pending and self.drag_cb == null;
        const moving = scrolling or self.motion or self.coast_n > 0 or self.scroll_settling;
        if (touch_input) custom_shell.vote_frame_rate(moving);
        // Back has something to do in the app while a page or an overlay is pushed (Android
        // registers its back callback only then; told on a change).
        custom_shell.set_back_enabled(self.nav_depth > 1);
        // With nothing left to pop, a gesture whose end never came cannot leave the next page
        // drawn shrunk, or keep the loop running for it.
        if (self.nav_depth <= 1) self.back_gesture = .{};
        field_reach.age();
        const rebuilt = self.atlases_rebuilt();
        const again = !rebuilt and (self.atlases_waiting() or self.atlases_retrying());
        const fate = frame_fate(rebuilt, again);
        const picture = self.picture_hash(fate);
        if (self.redraw_scheduled_only and picture != null and picture == self.shown_hash) {
            std.debug.assert(fate == .shown);
            self.renderer.dirty = false;
            return false;
        }
        // A dropped frame never reaches the renderer: no image is acquired, the last one
        // stays up, and the renderer stays dirty so the next tick records it whole.
        if (fate != .dropped) self.draw_recorded();
        // A renderer still dirty did not show the frame (no drawable, a busy GPU).
        self.shown_hash = if (self.renderer.dirty) null else picture;
        // The desktop loop sized its sleep before this frame's fate was known: it is told
        // to hurry for the frame that follows a dropped or a waiting one.
        if (fate != .shown) {
            self.renderer.request_redraw();
            wants_fast_poll = true;
        }
        return fate != .dropped;
    }

    // Null when no scheduled redraw could reuse it, or when the picture can change with the
    // same primitives: an animation, or a live surface whose texture is updated in place.
    fn picture_hash(self: *PaintContext, fate: FrameFate) ?u64 {
        if (fate != .shown or self.animating or self.redraw_at == null) return null;
        std.debug.assert(self.layer_count <= layers.MAX);
        std.debug.assert(self.frost_count <= layers.MAX_FROST);
        var hasher = std.hash.Wyhash.init(0);
        std.debug.assert(self.prims.items.len <= self.prims.capacity);
        for (self.prims.items) |*prim| {
            hasher.update(std.mem.asBytes(&@backingInt(prim.*)));
            switch (prim.*) {
                .frame => return null,
                inline else => |*shape| hasher.update(std.mem.asBytes(shape)),
            }
        }
        hasher.update(std.mem.sliceAsBytes(self.sprites.items));
        hasher.update(std.mem.sliceAsBytes(self.color_sprites.items));
        hasher.update(std.mem.sliceAsBytes(self.layer_marks[0..self.layer_count]));
        hasher.update(std.mem.sliceAsBytes(self.frost_rects[0..self.frost_count]));
        hasher.update(std.mem.sliceAsBytes(self.frost_marks[0..self.frost_count]));
        const splits = [_]u32{
            @intFromBool(self.blur_modal), self.backdrop_prims,
            self.backdrop_sprites,         self.backdrop_color,
        };
        hasher.update(std.mem.asBytes(&splits));
        hasher.update(std.mem.asBytes(&self.handle.theme.background));
        const textures = [_]usize{
            @intFromPtr(self.text_system.mono_atlas_texture()),
            @intFromPtr(self.color_atlas.get_texture()),
        };
        hasher.update(std.mem.asBytes(&textures));
        return hasher.final();
    }

    fn draw_recorded(self: *PaintContext) void {
        // macOS clears transparent so the glass chrome shows through; the other
        // backends have no glass, so they clear to the opaque theme background.
        const clear = if (builtin.os.tag == .macos)
            renderer.ClearColor.init(0, 0, 0, 0)
        else blk: {
            const bg = self.handle.theme.background;
            break :blk renderer.ClearColor.init(bg.r, bg.g, bg.b, 1);
        };
        const color_atlas_tex: ?*anyopaque = self.color_atlas.get_texture();
        self.renderer.layer_marks = self.layer_marks[0..self.layer_count];
        // An open modal wins: the whole page behind it blurs, frosted bars included, and its
        // marker has already moved the backdrop split past them.
        if (self.blur_modal) {
            const crisp_top = titlebar_band(
                self.handle.titlebar,
                self.handle.is_fullscreen(),
                self.last_pane_w,
            ).height;
            self.renderer.draw_frame_modal(
                clear,
                self.prims.items,
                self.sprites.items,
                self.text_system.mono_atlas_texture(),
                self.color_sprites.items,
                color_atlas_tex,
                @intCast(self.backdrop_prims),
                @intCast(self.backdrop_sprites),
                @intCast(self.backdrop_color),
                crisp_top,
            );
        } else if (self.frost_count > 0) {
            // The iOS bars marked frosted regions: the backdrop (up to the backdrop_*
            // split) blurs under them, the bars' items draw crisp on top.
            // Only the Metal frost takes a tint; the other backends blur untinted.
            if (@hasField(renderer.Renderer, "frost_tint")) {
                self.renderer.frost_tint = if (self.handle.theme.background.is_light())
                    .{ 0.97, 0.97, 0.98 }
                else
                    .{ 0.09, 0.09, 0.09 };
                self.renderer.frost_mix = if (custom_shell.cupertino_glass()) 0.6 else 1;
            }
            if (@hasField(renderer.Renderer, "frost_marks")) {
                self.renderer.frost_marks = self.frost_marks[0..self.frost_count];
            }
            self.renderer.draw_frame_frost(
                clear,
                self.prims.items,
                self.sprites.items,
                self.text_system.mono_atlas_texture(),
                self.color_sprites.items,
                color_atlas_tex,
                @intCast(self.backdrop_prims),
                @intCast(self.backdrop_sprites),
                @intCast(self.backdrop_color),
                self.frost_rects[0..self.frost_count],
            );
        } else {
            self.renderer.draw_frame(
                clear,
                self.prims.items,
                self.sprites.items,
                self.text_system.mono_atlas_texture(),
                self.color_sprites.items,
                color_atlas_tex,
            );
        }
    }

    // Draws the minimize / maximize / close controls right-aligned in the band
    // (Windows + Linux custom chrome). Clicks route through the platform shell
    // (WM_NCHITTEST / the wl_pointer handler); this only draws the glyphs +
    // hover highlight.
    fn draw_caption_buttons(self: *PaintContext, pane_w: f32, top: f32) void {
        const fg = self.handle.theme.foreground;
        const hovered = custom_shell.hovered_caption_button();
        const bw = custom_shell.CAPTION_BTN_W;
        // Windows packs the slots flush to the edge (margin 0); Linux keeps the
        // Adwaita-style gap. One formula serves both, and the shell's hit slots
        // mirror it.
        const right_margin = custom_shell.CAPTION_CLUSTER_W - bw * 3;
        const cy = top / 2;
        // Segoe Fluent Icons caption glyphs (same codepoints as Segoe MDL2):
        // minimize E921, maximize E922, restore E923, close E8BB.
        const fid = self.text_system.get_font_id("Segoe Fluent Icons", .normal);
        const max_glyph: u21 = if (self.handle.is_maximized()) 0xE923 else 0xE922;
        const Btn = struct { kind: custom_shell.CaptionButton, cx: f32, glyph: u21 };
        const slots = custom_shell.caption_slots();
        std.debug.assert(slots.count >= 1);
        std.debug.assert(slots.count <= 3);
        var buttons: [3]Btn = undefined;
        for (slots.kinds[0..slots.count], 0..) |kind, i| {
            buttons[i] = .{
                .kind = kind,
                .cx = pane_w - right_margin - bw * (@as(f32, @floatFromInt(i)) + 0.5),
                .glyph = switch (kind) {
                    .close => 0xE8BB,
                    .maximize => max_glyph,
                    .minimize => 0xE921,
                    .none => 0,
                },
            };
        }
        for (buttons[0..slots.count]) |btn| {
            const is_hover = hovered == btn.kind;
            if (builtin.os.tag == .linux) {
                // The Yaru/GNOME idiom: close keeps a permanent circle in the
                // DESKTOP accent (the user's setting; app theme primary only
                // when no desktop accent resolves), the other buttons get a
                // circle only while hovered.
                const accent = custom_shell.desktop_accent_color() orelse
                    self.handle.theme.primary;
                const maybe_bg: ?color.Rgba = if (btn.kind == .close)
                    (if (is_hover) lerp_rgba(accent, fg, 0.25) else accent)
                else if (is_hover)
                    color.Rgba.init(1, 1, 1, 0.14)
                else
                    null;
                if (maybe_bg) |bg| {
                    var q = Quad.init(
                        self.snap_pt(btn.cx - CAPTION_CIRCLE_D / 2),
                        self.snap_pt(cy - CAPTION_CIRCLE_D / 2),
                        CAPTION_CIRCLE_D,
                        CAPTION_CIRCLE_D,
                    );
                    _ = q.set_background(bg);
                    _ = q.set_corner_radius(CAPTION_CIRCLE_D / 2);
                    self.prims.append(self.allocator, .{ .quad = q }) catch {};
                }
            } else if (is_hover) {
                // Win11 feel: subtle light wash for min/max, red for close.
                const bg = if (btn.kind == .close)
                    color.Rgba.init(0.79, 0.16, 0.12, 1.0)
                else
                    color.Rgba.init(1, 1, 1, 0.08);
                var q = Quad.init(btn.cx - bw / 2, 0, bw, top);
                _ = q.set_background(bg);
                self.prims.append(self.allocator, .{ .quad = q }) catch {};
            }
            // Mint-Y draws the close icon near-white on any accent (its
            // C_icon_close_bg constant); the app fallback keeps its own pair.
            const col = if (builtin.os.tag == .linux and btn.kind == .close)
                (if (custom_shell.desktop_accent_color() != null)
                    color.Rgba.init(0.97, 0.97, 0.97, 1)
                else
                    self.handle.theme.primary_foreground)
            else if (is_hover and btn.kind == .close)
                color.Rgba.init(1, 1, 1, 1)
            else
                fg;
            if (builtin.os.tag == .linux) {
                self.draw_caption_glyph_quads(btn.kind, btn.cx, cy, col);
                continue;
            }
            var ubuf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(btn.glyph, &ubuf) catch continue;
            const line = self.text_system.shape_text(ubuf[0..n], CAPTION_GLYPH_PT, fid);
            if (line.runs.len == 0 or line.runs[0].glyphs.len == 0) continue;
            // Center on the glyph's real ink box, not the font ascent/descent -
            // Fluent symbol glyphs sit centered in the em box, not on the text
            // baseline, so the metric centering leaves them riding high.
            const rb = self.text_system.platform().glyph_raster_bounds(.{
                .font_id = fid,
                .glyph_id = line.runs[0].glyphs[0].id,
                .font_size = CAPTION_GLYPH_PT,
                .subpixel_variant = .{ .x = 0, .y = 0 },
                .scale_factor = self.scale_factor,
                .is_emoji = false,
            });
            const ink_oy = @as(f32, @floatFromInt(rb.origin.y));
            const ink_h = @as(f32, @floatFromInt(rb.size.height));
            const ink_cy = (ink_oy + ink_h / 2.0) / self.scale_factor;
            const ox = btn.cx - line.width / 2;
            const oy = cy - ink_cy;
            self.text_system.sprites_for_line(
                line,
                ox,
                oy,
                col,
                self.scale_factor,
                &self.sprites,
                &self.color_atlas,
                &self.color_sprites,
                self.allocator,
            ) catch {};
        }
    }

    fn lerp_rgba(a: color.Rgba, b: color.Rgba, t: f32) color.Rgba {
        std.debug.assert(t >= 0);
        std.debug.assert(t <= 1);
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
            .a = a.a + (b.a - a.a) * t,
        };
    }

    // A glyph rect off the device-pixel grid feathers its 1px edges across two
    // rows at half intensity (the band centre sits at .5 for odd band heights),
    // so every caption rect snaps before drawing.
    fn snap_pt(self: *const PaintContext, v: f32) f32 {
        std.debug.assert(self.scale_factor > 0);
        return @round(v * self.scale_factor) / self.scale_factor;
    }

    // Pinned to the Mint-Y/Adwaita button-bg asset (16px); do not size by feel.
    const CAPTION_CIRCLE_D: f32 = 16;

    // Linux caption glyphs as plain quads (no symbol font exists there): a bar,
    // a bordered square (doubled for restore), and two thin rotated bars.
    fn draw_caption_glyph_quads(
        self: *PaintContext,
        kind: custom_shell.CaptionButton,
        cx: f32,
        cy: f32,
        col: color.Rgba,
    ) void {
        std.debug.assert(kind != .none);
        std.debug.assert(cy > 0);
        switch (kind) {
            .minimize => {
                var q = Quad.init(self.snap_pt(cx - 3.5), self.snap_pt(cy - 0.5), 7, 1);
                _ = q.set_background(col);
                self.prims.append(self.allocator, .{ .quad = q }) catch {};
            },
            .maximize => {
                if (self.handle.is_maximized()) {
                    var back = Quad.init(self.snap_pt(cx - 1.5), self.snap_pt(cy - 3.5), 5, 5);
                    _ = back.set_border_color(col);
                    _ = back.set_border_widths(1, 1, 1, 1);
                    _ = back.set_corner_radius(1);
                    self.prims.append(self.allocator, .{ .quad = back }) catch {};
                    var front = Quad.init(self.snap_pt(cx - 3.5), self.snap_pt(cy - 1.5), 5, 5);
                    _ = front.set_background(self.handle.theme.background);
                    _ = front.set_border_color(col);
                    _ = front.set_border_widths(1, 1, 1, 1);
                    _ = front.set_corner_radius(1);
                    self.prims.append(self.allocator, .{ .quad = front }) catch {};
                } else {
                    var q = Quad.init(self.snap_pt(cx - 3.5), self.snap_pt(cy - 3.5), 7, 7);
                    _ = q.set_border_color(col);
                    _ = q.set_border_widths(1, 1, 1, 1);
                    _ = q.set_corner_radius(1);
                    self.prims.append(self.allocator, .{ .quad = q }) catch {};
                }
            },
            .close => {
                // The quad transform rotates in unit space before the bounds
                // scale, so a true diagonal needs square bounds with the bar
                // thinned via scale_y, not an elongated quad rotated.
                const angles = [_]f32{ std.math.pi / 4.0, -std.math.pi / 4.0 };
                for (angles) |angle| {
                    var q = Quad.init(self.snap_pt(cx - 4), self.snap_pt(cy - 4), 8, 8);
                    _ = q.set_background(col);
                    q.transform = .{ angle, 1, 1.2 / 8.0, 0 };
                    self.prims.append(self.allocator, .{ .quad = q }) catch {};
                }
            },
            .none => {},
        }
    }

    pub fn deinit(self: *PaintContext) void {
        custom_shell.set_grab(false); // never tear down with the cursor hidden/decoupled
        semantics.deinit(&self.semantics, self.allocator);
        self.prims.deinit(self.allocator);
        self.sprites.deinit(self.allocator);
        self.color_sprites.deinit(self.allocator);
        self.hitboxes.deinit(self.allocator);
        // Release the GPU/text subsystems (reverse init order). macOS never
        // returns from run_forever so this only runs on Windows, but it is
        // correct on both - it frees the shape cache + atlas maps.
        self.app_icon_resolver.deinit();
        self.color_atlas.deinit();
        self.icon_system.deinit();
        self.text_system.deinit();
        self.renderer.deinit();
    }
};

// What becomes of a recorded frame once the atlases were asked: `rebuilt` when one dropped
// its tiles under the frame, `again` when one showed it with glyphs missing that another frame
// can bring (its hold is running out, or it had no texture yet), for which frames have to keep
// coming.
pub const FrameFate = enum { dropped, shown, shown_and_drawn_again };

pub fn frame_fate(rebuilt: bool, again: bool) FrameFate {
    if (rebuilt) return .dropped;
    return if (again) .shown_and_drawn_again else .shown;
}

test "a frame recorded over a rebuilt atlas is dropped, and one an atlas waits on is drawn again" {
    try std.testing.expectEqual(FrameFate.dropped, frame_fate(true, false));
    try std.testing.expectEqual(FrameFate.dropped, frame_fate(true, true));
    try std.testing.expectEqual(FrameFate.shown, frame_fate(false, false));
    try std.testing.expectEqual(FrameFate.shown_and_drawn_again, frame_fate(false, true));
}

// The only failure the per-frame callback can surface is the render pass running
// the arena out of memory; keep the boundary a closed set, not anyerror.
pub const PaintError = error{OutOfMemory};
pub const PaintCallback = *const fn (
    ctx: *anyopaque,
    paint: *PaintContext,
    frame: Frame,
) PaintError!void;

pub const RunState = struct {
    paint_ctx: *PaintContext,
    user_ctx: *anyopaque,
    user_cb: PaintCallback,
};

// Fallback for a Windows resize before an HWND has bound its paint context; WM_SIZE
// normally arrives with the per-window context.
var g_resize_state: ?*RunState = null;

// The Windows vsync thread paces on the demand each tick publishes (the X11
// loop reads wants_fast_poll/soonest_deadline_ms around tick_all instead).
// Resolved at comptime; never analyzed on the other platforms.
const windows_loop = if (builtin.os.tag == .windows)
    @import("../platform/windows/loop.zig")
else
    struct {};

fn paint_tick_thunk(p: ?*anyopaque) callconv(.c) void {
    // The RunState arrives as the display-link callback's type-erased context.
    const s: *RunState = @ptrCast(@alignCast(p orelse return));
    // Windows has no round wrapper like the linux tick_all, so the reset that
    // precedes a round happens here; ticks are serialized on the GUI thread, so
    // each publish below reports exactly this window's round.
    if (builtin.os.tag == .windows) {
        wants_fast_poll = false;
        soonest_deadline_ms = -1;
    }
    // Publish on every exit: the dirty-gated early return is the idle path. A
    // still-dirty renderer (keyed follow-up) or an animation keeps vsync pacing;
    // otherwise the nearest scheduled redraw (or full idle) sizes the wait. Read
    // after the build, as the display-link path below does: a redraw the view
    // schedules while it builds (a caret blink, a value's follow-up frame) would
    // otherwise be missed, and the link would sit out its whole idle cap.
    defer if (builtin.os.tag == .windows) {
        const demand: i32 = if (wants_fast_poll) 0 else s.paint_ctx.demand_ms();
        windows_loop.publish_demand(@ptrCast(s), demand);
    };
    // A link that pauses while idle learns this tick's demand on every exit, read
    // after the build: the view sets animating and its next redraw while it builds.
    defer if (comptime display_link.pauses_when_idle) {
        display_link.publish_demand(@ptrCast(s), s.paint_ctx.loop_demand_ms());
    };
    custom_shell.release_grab_if_blurred();
    const timed = if (comptime debug.tools) frame_stats.on() else false;
    if (timed) frame_stats.note_tick();
    const begin_ns = if (timed) frame_stats.now_ns() else 0;
    const frame = s.paint_ctx.tick() orelse return;
    s.paint_ctx.cursor = .default; // consumer re-requests it while hovering an edge
    s.user_cb(s.user_ctx, s.paint_ctx, frame) catch return;
    custom_shell.end_ime_frame(s.paint_ctx.handle);
    // Keys (and a file drop) are consumed mid-build, so a handler in a late-built
    // view (the body) can mutate state an earlier-built view (the overlay) already
    // rendered - e.g. a drop opens the import dialog. One follow-up frame converges.
    // The request lands after draw_frame (which clears the dirty flag); wants_fast_poll
    // re-arms the linux idle sleep, whose note_poll report predates this round.
    const converge = s.paint_ctx.key_len > 0 or s.paint_ctx.has_drop;
    s.paint_ctx.key_len = 0;
    for (s.paint_ctx.later_keys[0..s.paint_ctx.later_len]) |ev| s.paint_ctx.on_key(ev);
    s.paint_ctx.later_len = 0;
    s.paint_ctx.raw_len = 0;
    s.paint_ctx.has_drop = false; // one-shot: the drop was drained in the callback above
    if (comptime web.is_web) s.paint_ctx.ask_catch_up();
    s.paint_ctx.wheel_dy = 0; // per-frame delta; consumer reads it in the callback above
    s.paint_ctx.wheel_dx = 0;
    s.paint_ctx.resolve_cursor(); // every hitbox is registered: the topmost one decides
    custom_shell.apply_cursor(s.paint_ctx.cursor);
    const built_ns = if (timed) frame_stats.now_ns() else 0;
    const drawn = s.paint_ctx.draw_frame(frame);
    // A frame dropped for an atlas rebuild is not a drawn frame: the next one is timed.
    if (timed and drawn) {
        frame_stats.record(begin_ns, built_ns, frame_stats.now_ns());
        if (s.paint_ctx.atlas_note()) |a| frame_stats.note_atlases(a);
    }
    if (converge) {
        s.paint_ctx.request_redraw();
        wants_fast_poll = true;
    }
}

fn mouse_move_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_mouse_moved(x, y);
}

fn raw_event_thunk(ctx: *anyopaque, ev: input.InputEvent) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_raw_event(ev);
}

fn mouse_exit_thunk(ctx: *anyopaque) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_mouse_exited();
}

fn mouse_down_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_mouse_down(x, y);
}

fn mouse_drag_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_mouse_dragged(x, y);
}

fn touch_lift_thunk(ctx: *anyopaque, t: f64) bool {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    return paint.lift(t);
}

fn touch_held_thunk(ctx: *anyopaque) bool {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    return paint.drag_cb != null and !paint.drag_yields;
}

fn touch_sample_thunk(
    ctx: *anyopaque,
    phase: custom_shell.TouchPhase,
    t: f64,
    x: f32,
    y: f32,
) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_touch_sample(phase, t, x, y);
}

fn touch_move_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_touch_move(x, y);
}

// The platform Back button (Android): consume it (and request a pop) only when a
// route is pushed; at the root, return false so the OS backgrounds the app.
fn back_thunk(ctx: *anyopaque) bool {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    if (paint.nav_depth <= 1) {
        paint.back_gesture = .{}; // nothing to pop: no pose to carry on to a later page
        return false;
    }
    paint.back_pressed = true;
    paint.back_gesture.commit(); // a gesture that ends in Back: the pop starts from its frame
    paint.request_redraw();
    return true;
}

fn back_gesture_thunk(
    ctx: *anyopaque,
    phase: custom_shell.BackPhase,
    x: f32,
    y: f32,
    progress: f32,
    edge: u8,
) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    const now = monotonic_seconds() - paint.base_s;
    switch (phase) {
        .started => paint.back_gesture.start(x, y, progress, edge),
        .progressed => paint.back_gesture.progress_to(x, y, progress),
        .cancelled => paint.back_gesture.cancel(now),
    }
    paint.request_redraw();
}

fn right_mouse_down_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_right_mouse_down(x, y);
}

fn middle_mouse_down_thunk(ctx: *anyopaque, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_middle_mouse_down(x, y);
}

fn file_drop_thunk(ctx: *anyopaque, data: [*]const u8, len: usize, x: f32, y: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_file_drop_data(data, len, x, y);
}

fn mouse_up_thunk(ctx: *anyopaque) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_mouse_up();
}

fn scroll_thunk(ctx: *anyopaque, dx: f32, dy: f32) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_scroll(dx, dy);
}

fn key_thunk(ctx: *anyopaque, ev: custom_shell.KeyEvent) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.on_key(ev);
}

fn hit_test_thunk(ctx: *anyopaque, x: f32, y: f32, band_h: f32) bool {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    return paint.point_over_titlebar_control(x, y, band_h);
}

fn redraw_thunk(ctx: *anyopaque) void {
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    paint.request_redraw();
}

// Full paint cycle, run synchronously from a resize step (WM_SIZE, an AppKit
// live-resize setFrameSize:) so it re-renders at each step instead of stretching
// the last frame.
fn paint_now_thunk(ctx: *anyopaque) void {
    std.debug.assert(@intFromPtr(ctx) != 0);
    const paint: *PaintContext = @ptrCast(@alignCast(ctx));
    const s = paint.run_state orelse (g_resize_state orelse return);
    std.debug.assert(s.paint_ctx == paint);
    paint_tick_thunk(@ptrCast(s));
}

pub fn start_paint_loop(
    run_state: *RunState,
    paint: *PaintContext,
    ctx: *anyopaque,
    cb: PaintCallback,
) !display_link.DisplayLink {
    std.debug.assert(@intFromPtr(run_state) != 0);
    std.debug.assert(@intFromPtr(paint) != 0);
    run_state.* = .{ .paint_ctx = paint, .user_ctx = ctx, .user_cb = cb };
    paint.run_state = run_state;
    if (builtin.os.tag == .windows) g_resize_state = run_state;
    custom_shell.register_hit_test(hit_test_thunk, redraw_thunk, @ptrCast(paint));
    custom_shell.register_paint_now(paint_now_thunk);
    custom_shell.register_mouse_dispatch(.{
        .on_move = mouse_move_thunk,
        .on_exit = mouse_exit_thunk,
        .on_down = mouse_down_thunk,
        .on_right_down = right_mouse_down_thunk,
        .on_middle_down = middle_mouse_down_thunk,
        .on_file_drop = file_drop_thunk,
        .on_drag = mouse_drag_thunk,
        .on_up = mouse_up_thunk,
        .on_scroll = scroll_thunk,
        .on_key = key_thunk,
        .ctx = @ptrCast(paint),
    });
    custom_shell.register_raw_dispatch(.{ .on_event = raw_event_thunk, .ctx = @ptrCast(paint) });
    custom_shell.register_touch_move(touch_move_thunk, @ptrCast(paint));
    custom_shell.register_touch_sample(touch_sample_thunk, @ptrCast(paint));
    if (comptime web.is_web) {
        web.shell.register_touch_held(touch_held_thunk, @ptrCast(paint));
        web.shell.register_touch_lift(touch_lift_thunk, @ptrCast(paint));
    }
    custom_shell.register_back(back_thunk, @ptrCast(paint));
    custom_shell.register_back_gesture(back_gesture_thunk, @ptrCast(paint));
    custom_shell.bind_surface_ctx(paint.handle, @ptrCast(paint));
    var dl = try display_link.DisplayLink.init(
        display_link.get_main_display_id(),
        @ptrCast(run_state),
        paint_tick_thunk,
    );
    errdefer dl.deinit();
    try dl.start();
    return dl;
}

// The axis a drag that left its slop by (ox, oy) from `at` keeps: across when it set off over
// a horizontal scroll more across than down, or anywhere clearly sideways; down otherwise, so a
// vertical list still follows a thumb that starts out at a slant.
fn lock_axis(ox: f32, oy: f32, at: [2]f32, hscrolls: []const [4]f32) PaintContext.TouchAxis {
    std.debug.assert(ox >= 0);
    std.debug.assert(oy >= 0);
    if (ox > 2 * oy) return .across;
    if (ox <= oy) return .down;
    for (hscrolls) |r| {
        const in_x = at[0] >= r[0] and at[0] < r[0] + r[2];
        const in_y = at[1] >= r[1] and at[1] < r[1] + r[3];
        if (in_x and in_y) return .across;
    }
    return .down;
}

test "a drag locks across over a horizontal scroll, elsewhere only when clearly sideways" {
    const strip = [_][4]f32{.{ 0, 100, 300, 60 }};
    // A shallow slant (12 across, 8 down) over a plain list stays down; over the strip, across.
    try std.testing.expectEqual(.down, lock_axis(12, 8, .{ 50, 300 }, &strip));
    try std.testing.expectEqual(.across, lock_axis(12, 8, .{ 50, 120 }, &strip));
    // Clearly sideways is across anywhere; more down than across is down even over the strip.
    try std.testing.expectEqual(.across, lock_axis(20, 8, .{ 50, 300 }, &strip));
    try std.testing.expectEqual(.down, lock_axis(8, 12, .{ 50, 120 }, &strip));
}

test "a coast sets off with the last frame of the drag, but not from before a rest" {
    var pc: PaintContext = undefined;
    // How long ago the last frame was drawn, and how far back the coast reaches.
    const cases = [_][2]f64{ .{ 0.016, 0.016 }, .{ 0.008, 0.008 }, .{ 0.5, COAST_LEAD_S } };
    for (cases) |case| {
        pc.now_s = 10;
        pc.last_drawn_s = 10 - case[0];
        try std.testing.expectApproxEqAbs(10 - case[1], pc.coast_start(), 1e-9);
    }
}

test "a wheel that turns down moves a bar across, a finger that goes down does not" {
    var pc: PaintContext = undefined;
    pc.scroll_y = 0;
    pc.max_scroll_y = 0;
    pc.wheel_dx = 0;
    pc.wheel_dy = 0;
    pc.mouse_x = 50;
    pc.mouse_y = 50;
    pc.touch_x0 = 50;
    pc.touch_y0 = 50;
    pc.touch_pending = false;
    pc.touch_axis = .down;
    pc.drag_yields = false;
    pc.drag_cb = null;
    pc.on_touch_move(52, 80);
    try std.testing.expectEqual(30, pc.wheel_dy);
    try std.testing.expectEqual(0, pc.wheel_across());
    pc.wheel_dy = 0;
    pc.touch_axis = .across;
    pc.on_touch_move(92, 81);
    try std.testing.expectEqual(40, pc.wheel_across());
    pc.wheel_dx = 0;
    pc.on_scroll(0, -40);
    try std.testing.expectEqual(-40, pc.wheel_across());
}

// The part of box `r` inside clip `c`, or null when none of it is.
fn seen_part(r: [4]f32, c: [4]f32) ?[4]f32 {
    const x0 = @max(r[0], c[0]);
    const y0 = @max(r[1], c[1]);
    const x1 = @min(r[0] + r[2], c[0] + c[2]);
    const y1 = @min(r[1] + r[3], c[1] + c[3]);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

test "a strip half under its list's edge counts for the touch lock only where it shows" {
    const list = [4]f32{ 0, 100, 400, 500 };
    const strip = seen_part(.{ 0, 60, 300, 60 }, list).?; // its top 40 above the list
    try std.testing.expectEqual([4]f32{ 0, 100, 300, 20 }, strip);
    try std.testing.expectEqual(.down, lock_axis(12, 8, .{ 50, 80 }, &.{strip}));
    try std.testing.expectEqual(.across, lock_axis(12, 8, .{ 50, 110 }, &.{strip}));
    try std.testing.expectEqual(@as(?[4]f32, null), seen_part(.{ 0, 0, 300, 60 }, list));
}

test "a strip under a dialog does not count for the touch lock" {
    var pc: PaintContext = undefined;
    pc.hscroll_n = 0;
    pc.hit_clip = null;
    pc.block_hover = true;
    pc.note_hscroll(.{ 0, 0, 300, 60 });
    try std.testing.expectEqual(0, pc.hscroll_n);
    pc.block_hover = false;
    pc.note_hscroll(.{ 0, 0, 300, 60 });
    try std.testing.expectEqual(1, pc.hscroll_n);
}

test "a back gesture runs, eases back after a cancel and hands its pose to the pop once" {
    var g: BackGesture = .{};
    try std.testing.expectEqual(@as(?f32, null), g.shown(0));
    g.start(10, 100, 0, 0);
    g.progress_to(60, 130, 0.5);
    try std.testing.expectEqual(@as(?f32, 0.5), g.shown(0));
    try std.testing.expectEqual(@as(f32, 30), g.dy());
    g.cancel(1);
    g.progress_to(80, 130, 0.9); // stale: the gesture is over
    try std.testing.expect(g.shown(1.05).? < 0.5);
    try std.testing.expectEqual(@as(?f32, null), g.shown(1.2));
    g.start(10, 100, 0.2, 1);
    g.commit();
    try std.testing.expectEqual(@as(?f32, 0.2), g.take_commit());
    try std.testing.expectEqual(@as(?f32, null), g.take_commit());
    g.commit(); // a back key with no gesture: nothing to carry on from
    try std.testing.expectEqual(@as(?f32, null), g.take_commit());
}

test "back at the root drops a gesture whose end never came" {
    var pc: PaintContext = undefined;
    pc.nav_depth = 1;
    pc.back_pressed = false;
    pc.back_gesture = .{};
    pc.back_gesture.start(0, 0, 0.6, 0);
    try std.testing.expect(!back_thunk(&pc));
    try std.testing.expect(!pc.back_gesture.active);
    try std.testing.expect(!pc.back_pressed);
}
