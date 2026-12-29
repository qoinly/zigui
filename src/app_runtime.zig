const std = @import("std");
const builtin = @import("builtin");
const platform_app = @import("app.zig");
const window = @import("window.zig");
const paint = @import("window/paint.zig");
const types = @import("window/types.zig");
const layout = @import("layout.zig");
const node = @import("node.zig");
const geometry = @import("geometry.zig");
const display_link = @import("display_link.zig");
const frame_ctx = @import("frame_ctx.zig");
const semantics = @import("semantics.zig");
const debug = @import("debug.zig");
const dev_type = @import("dev_type.zig");
const dev_scroll = @import("dev_scroll.zig");
const background = @import("background.zig");
const custom_shell = @import("custom_shell.zig");
const fold_mod = @import("fold.zig");
const is_web = @import("web.zig").is_web;

// Material-style window width buckets (in logical points), for responsive layout: a phone
// (or a folded/narrow window) is compact; an unfolded foldable / small tablet is medium; a
// tablet / desktop / unfolded-landscape is expanded. A view switches layout on these
// (single-pane nav on compact, a list-detail two-pane on expanded) and re-flows for free
// when the window resizes, since the tree is rebuilt every frame.
pub const SizeClass = enum { compact, medium, expanded };
pub const FoldPosture = fold_mod.Posture;

// What `render` receives each frame. Read it for layout; do not retain it - the
// arena is reset on the next frame.
pub const Frame = struct {
    size: geometry.SizeF,
    body: geometry.BoundsF, // content rect below the title band
    titlebar: geometry.BoundsF, // the title band's content rect (past the traffic lights)
    theme: *const types.Theme,
    arena: std.mem.Allocator,
    time: f64, // monotonic seconds, for time-based animation (with zigui.animate)
    hovered_id: []const u8 = "", // topmost hover-id box under the pointer (reveal-on-hover)
    fold: FoldPosture = .flat, // foldable posture from the hinge sensor; flat on non-foldables
    // The corner an iPad window's system controls (iPadOS 26+ windowed apps) take beyond the
    // body: in the top bar's row, leading content starts `.left` past `body.origin.x`, or the
    // row moves `.top` down. Zero on every other platform and in a full-screen scene.
    window_controls: geometry.Insets = .{},
    measurer: ?*anyopaque = null,

    // A label's single-line width, for views that size around their text at build time.
    pub fn text_width(self: Frame, s: []const u8, o: node.Txt) f32 {
        const b = self.measurer orelse return 0;
        return node.text_width(@ptrCast(@alignCast(b)), s, o);
    }

    pub fn size_class(self: Frame) SizeClass {
        const w = self.size.width;
        return if (w < 600) .compact else if (w < 840) .medium else .expanded;
    }

    // True when there is room for a side-by-side two-pane layout.
    pub fn is_expanded(self: Frame) bool {
        return self.size.width >= 840;
    }
};

// The window's region views. titlebar/overlay/hud are optional. The lib always
// draws the band and repositions the traffic lights (titlebar fills its content);
// overlay is the modal/anchored layer (it blocks the body), hud is the non-modal
// layer drawn last over everything (toasts, hover tooltips).
pub fn Views(comptime State: type) type {
    return struct {
        body: *const fn (*Frame, State) *node.Node,
        titlebar: ?*const fn (*Frame, State) *node.Node = null,
        // null return = nothing floating this frame (so the body stays interactive).
        overlay: ?*const fn (*Frame, State) ?*node.Node = null,
        // Non-modal top layer above the overlay (toasts, hover tooltips). Never
        // blocks body hover - it renders last and leaves block_hover untouched.
        hud: ?*const fn (*Frame, State) ?*node.Node = null,
    };
}

// Everything scoped to one window, kept apart from the process-level platform app
// and run loop that live on App.
// Max title bytes a window owns. A window copies its title so the view can read
// it back without the caller keeping the string alive.
const TITLE_MAX = 128;

// Smallest a window may shrink to when the caller sets no min, kept well under
// common opening sizes so a window can always resize down rather than snap up.
const MIN_W: f32 = 320;
const MIN_H: f32 = 240;

pub const Window = struct {
    handle: window.CustomShellHandle,
    pc: paint.PaintContext,
    eng: layout.LayoutEngine,
    arena: std.heap.ArenaAllocator,
    theme: types.Theme,
    alloc: std.mem.Allocator,
    dl: ?display_link.DisplayLink = null,
    // Owns this window's render-loop state so the display link drives it without a
    // shared global; each window gets an independent vsync loop.
    run_state: paint.RunState = undefined,
    user_state: ?*anyopaque = null,
    id: u32 = 1, // window identity a shared view reads via window_id(); first is 1
    title: []const u8 = "", // slice into title_buf
    title_buf: [TITLE_MAX]u8 = undefined,
    // The engine's trim ratio, kept until the frame arena can follow it (no ctx held).
    arena_trim: ?f32 = null,

    fn set_title(self: *Window, s: []const u8) void {
        const n = @min(s.len, self.title_buf.len);
        @memcpy(self.title_buf[0..n], s[0..n]);
        self.title = self.title_buf[0..n];
    }

    pub fn deinit(self: *Window) void {
        if (self.dl) |*dl| dl.stop(); // stop the link before the paint context it drives
        self.pc.deinit();
        self.eng.deinit();
        self.arena.deinit();
        self.handle.deinit();
    }

    // Teardown on the user-close path. The OS releases the NSWindow itself once
    // the close finishes, so this frees everything except the handle and fully
    // tears the link down (cancel, not just stop) before its context goes away.
    fn close_teardown(self: *Window) void {
        std.debug.assert(self.dl != null); // close only fires on a looped window
        std.debug.assert(@intFromPtr(self.handle.window) != 0);
        if (self.dl) |*dl| dl.deinit();
        self.dl = null;
        self.pc.deinit();
        self.eng.deinit();
        self.arena.deinit();
    }
};

// A desktop app opens a handful of windows; cap the set so its growth stays
// bounded and asserted rather than open-ended.
const WINDOWS_MAX: usize = 64;

// Extra windows past the first, tracked so the app tears them down. Allocated
// lazily on the second window so a single-window app pays for none of this.
const WindowSet = struct {
    items: std.ArrayListUnmanaged(*Window) = .empty,

    fn deinit(self: *WindowSet, alloc: std.mem.Allocator) void {
        for (self.items.items) |w| {
            w.deinit();
            alloc.destroy(w);
        }
        self.items.deinit(alloc);
    }
};

// A theme swap requested at runtime (e.g. a light/dark toggle from a click
// handler, which runs between frames). Applied to the window at the top of the
// next frame so f.theme reflects it immediately; a null means no change pending.
pub var pending_theme: ?types.Theme = null;
// The last swap that was applied, so a window rebuilt later (Android recreates it
// when the app returns from the background) keeps it instead of the launch theme.
pub var applied_theme: ?types.Theme = null;

// The allocator of every window's layout engine, frame arena and text system. The page
// allocator gives each small block (a node's children list, a shaped line) a page of its own and
// an mmap call: 136 MB of children lists and 26 MB of shaped lines at 3,000 table rows, where the
// data is a tenth of that. Pure Zig and thread-safe, so the same on every native OS.
pub const gpa = @import("heap.zig").gpa;

// The ratio to shrink the frame arena by this frame: the engine's trim, or one kept from a
// frame that could not apply it because a ctx pointer was held across frames then.
fn arena_ratio(pending: *?f32, trimmed: ?f32, held: bool) ?f32 {
    if (trimmed) |r| pending.* = @min(pending.* orelse r, r);
    if (held) return null;
    const r = pending.*;
    pending.* = null;
    std.debug.assert(pending.* == null);
    std.debug.assert(r == null or r.? < 1);
    return r;
}

// Keeps the arena's capacity, or after the engine shrank its pool to `ratio` of it, shrinks
// the arena alike, with room to spare (the arena also holds the frame's strings and lists,
// which need not track the node count exactly; too little only costs one more grow).
fn reset_frame_arena(arena: *std.heap.ArenaAllocator, ratio: ?f32) void {
    const r = ratio orelse {
        _ = arena.reset(.retain_capacity);
        return;
    };
    std.debug.assert(r >= 0 and r < 1);
    const cap: f32 = @floatFromInt(arena.queryCapacity());
    const limit: usize = @intFromFloat(@min(cap, cap * r * 1.5));
    _ = arena.reset(.{ .retain_with_limit = @max(limit, 1) });
    std.debug.assert(arena.queryCapacity() <= @max(limit, 1));
}

fn titlebar_options(height: ?f32, in_fullscreen: bool) types.TitlebarOptions {
    if (height) |h| std.debug.assert(h >= 0);
    const tbar: types.TitlebarOptions = .{
        .height = if (height) |h| h else (types.TitlebarOptions{}).height,
        .keep_in_fullscreen = in_fullscreen,
    };
    std.debug.assert(tbar.enabled);
    return tbar;
}

// The per-frame render bridge for one window, specialized on the view set. The
// display link hands back the *Window as its context, so every callback drives
// exactly the window it belongs to (no shared current-window global). Public so
// the Android app runtime can reuse the identical bridge over its own lifecycle.
pub fn WindowRunner(comptime State: type, comptime views: Views(State)) type {
    comptime std.debug.assert(State == void or @typeInfo(State) == .pointer);
    return struct {
        pub fn cb(
            ctx: *anyopaque,
            pc: *paint.PaintContext,
            raw: paint.Frame,
        ) paint.PaintError!void {
            const w: *Window = @ptrCast(@alignCast(ctx));
            // Apply a runtime theme swap before the frame reads it. Update BOTH the
            // window theme (view content, via f.theme) and the shell handle theme
            // (the chrome: titlebar band, separator, caption buttons): the renderer
            // paints the band from pc.handle.theme, a separate copy.
            if (pending_theme) |th| {
                w.theme = th;
                w.handle.theme = th;
                pc.handle.theme = th;
                custom_shell.theme_applied(th);
                applied_theme = th;
                pending_theme = null;
            }
            // High-water pools: reset both before building this frame's tree. When the
            // engine has given back most of its pool (a big tree left a while ago), the frame
            // arena, which holds the views' nodes, gives back as much.
            // Before the arena reset: from here the last frame's table is stale, so a screen
            // reader's action can no longer reach a ctx pointer into the arena.
            const collecting = semantics.begin_frame(&pc.semantics, pc);
            w.eng.clock_s = pc.now_s;
            w.eng.clear();
            // A held press, back swipe or focused field keeps a ctx pointer across frames,
            // which may point into the arena: shrink it only once none is held.
            const held = pc.drag_ctx != null or pc.back_swipe_ctx != null or
                pc.text_focus_ctx != null;
            reset_frame_arena(&w.arena, arena_ratio(&w.arena_trim, w.eng.trimmed, held));
            // An idle window draws rarely: one frame when its quiet spell has lasted long
            // enough lets it trim (no periodic wakeup).
            if (w.eng.trim_due_in()) |s| pc.request_redraw_after(s + 0.05);
            pc.blur_modal = false; // an overlay re-arms it each frame while open
            pc.frost_count = 0; // the bars append their frost rects each frame
            pc.layer_count = 0; // so do the overlays their layer marks
            pc.back_swipe_cb = null; // a navigator that can pop offers it again
            pc.text_field_active = false; // a focused input re-arms it below
            pc.text_focus_ctx = null; // the focused editor re-arms it during its render
            pc.text_focus_blur = null;
            // Clear the redraw-again flag too: whatever still needs continuous
            // frames (animate(), a focused editor) re-arms it during the build, so
            // an idle window stops driving its loop instead of spinning forever.
            pc.animating = false;
            pc.motion = false;
            pc.body_to_bottom = false;
            keyboard_frame_start(pc, raw.height);
            // A typed key joins this frame's key queue before the views read it, as a real
            // key from between frames does (the queue is cleared once the frame is built).
            if (comptime debug.tools) {
                dev_type.step(pc, semantics.press_pending(), semantics.press_type_at());
            }
            if (comptime debug.tools) {
                dev_scroll.step(pc, semantics.press_finished() and dev_type.done());
            }
            var fc = frame_ctx.FrameCtx{
                .arena = w.arena.allocator(),
                .theme = &w.theme,
                .paint = pc,
                .state = w.user_state,
                .window_id = w.id,
                .window_title = w.title,
                .semantics = collecting,
            };
            var f = Frame{
                .size = .{ .width = raw.width, .height = raw.height },
                .body = raw.body,
                .titlebar = raw.titlebar,
                .theme = &w.theme,
                .arena = w.arena.allocator(),
                .time = pc.now_s,
                .hovered_id = pc.hovered_id,
                .fold = blk: {
                    fold_mod.poll();
                    break :blk fold_mod.posture();
                },
                .window_controls = custom_shell.window_controls_inset(),
            };
            // non-null whenever State != void (the loop is started from a real pointer)
            const st: State = if (State == void) {} else @ptrCast(@alignCast(w.user_state.?));
            frame_ctx.enter(&fc);
            defer frame_ctx.leave();
            var builder = raw.builder;
            f.measurer = &builder;
            // Build the overlay first: a non-null tree means a modal is up, so
            // the body behind it must be inert (no hover) as well as covered.
            const ov_root: ?*node.Node = if (views.overlay) |overlay_view|
                overlay_view(&f, st)
            else
                null;
            pc.block_hover = ov_root != null;
            pc.block_keys = ov_root != null; // a modal owns the keyboard; body text areas go inert
            // The hovered id is last frame's: on the frame a modal opens it still names a body box.
            const hovered = f.hovered_id;
            if (ov_root != null) f.hovered_id = "";
            // No band this frame (fullscreen drops it): the view would lay out in an
            // empty rect and spill over the body, so it is not built at all.
            const band_shown = raw.titlebar.size.width > 0 and raw.titlebar.size.height > 0;
            if (views.titlebar) |titlebar_view| {
                if (band_shown) {
                    const tb_root = titlebar_view(&f, st);
                    try node.render_at(&w.eng, &builder, &w.theme, tb_root, raw.titlebar, pc);
                }
            }
            const body_root = views.body(&f, st);
            // iOS content is edge-to-edge per Apple's HIG: render the body into the full
            // surface and let the consumer inset with f.body (the safe-area rect). The
            // other platforms keep the body carved to the safe area.
            const body_bounds = if (builtin.os.tag == .ios)
                geometry.BoundsF{ .origin = .{ .x = 0, .y = 0 }, .size = f.size }
            else if (pc.body_to_bottom)
                geometry.BoundsF{ .origin = raw.body.origin, .size = .{ .width = raw.body.size.width, .height = f.size.height - raw.body.origin.y } }
            else
                raw.body;
            if (is_web and custom_shell.fits_content()) {
                const theme = &w.theme;
                try node.render_fitted(&w.eng, &builder, theme, body_root, body_bounds, pc, true);
                f.size.height = @floatCast(w.handle.sync_drawable_size().height);
            } else {
                try node.render_at(&w.eng, &builder, &w.theme, body_root, body_bounds, pc);
            }
            if (ov_root) |root| {
                pc.block_hover = false; // the modal layer itself is live
                pc.block_keys = false; // a text field inside the modal still types
                const full = geometry.BoundsF{ .origin = .{ .x = 0, .y = 0 }, .size = f.size };
                try node.render_at(&w.eng, &builder, &w.theme, root, full, pc);
            }
            // Non-modal layer on top; block_hover stays as-is so the body keeps
            // its hover (a tooltip needs its trigger live to stay visible).
            f.hovered_id = hovered;
            if (views.hud) |hud_view| if (hud_view(&f, st)) |hud_root| {
                const full = geometry.BoundsF{ .origin = .{ .x = 0, .y = 0 }, .size = f.size };
                try node.render_at(&w.eng, &builder, &w.theme, hud_root, full, pc);
            };
            if (fc.warm) |root| try render_warm(w, &builder, pc, root, fc.warm_size);
            // No focused input claimed the singleton editor this frame: hide it.
            if (!pc.text_field_active) pc.hide_text_field();
            // Every hitbox is registered now; record the hovered id for next frame.
            pc.refresh_hover();
            semantics.end_frame(&pc.semantics);
        }
    };
}

// The warm pass (zigui.warm): laid out and recorded like any tree, then every quad, glyph and
// hitbox it added is dropped, the frame state it may have set is put back, and the screen reader
// never sees it. What stays is what it cost to make them the first time: fonts, shaped lines,
// glyphs in the atlas, grown pools. Keys, wheel and hover are kept from it while it runs.
fn render_warm(
    w: *Window,
    builder: *paint.RenderBuilder,
    pc: *paint.PaintContext,
    root: *node.Node,
    size: geometry.SizeF,
) paint.PaintError!void {
    std.debug.assert(size.width > 0 and size.height > 0);
    const kept = WarmKept.save(builder, pc);
    defer kept.restore(builder, pc);
    pc.semantics.collecting = false;
    pc.block_hover = true;
    pc.block_keys = true;
    pc.warm_pass = true;
    defer pc.warm_pass = false;
    pc.wheel_dx = 0;
    pc.wheel_dy = 0;
    const bounds = geometry.BoundsF{ .origin = .{ .x = 0, .y = 0 }, .size = size };
    try node.render_at(&w.eng, builder, &w.theme, root, bounds, pc);
    std.debug.assert(builder.prims.items.len >= kept.prims);
}

// What a warm pass could change in the frame it runs in: list lengths (shrunk back, never
// replaced, as the lists may have grown) and the per-frame flags and marks the kit sets.
const WarmKept = struct {
    prims: usize,
    sprites: usize,
    color_sprites: usize,
    hitboxes: usize,
    collecting: bool,
    block_hover: bool,
    block_keys: bool,
    wheel_dx: f32,
    wheel_dy: f32,
    animating: bool,
    // What the 120 Hz vote reads (draw_frame): a warm pass's motion must not stand after it.
    motion: bool,
    coast_n: u8,
    scroll_settling: bool,
    code_focus: bool,
    redraw_at: ?f64,
    cursor: custom_shell.CursorKind,
    blur_modal: bool,
    backdrop: [3]u32,
    frost_count: u32,
    layer_count: u32,
    text_field_active: bool,
    text_focus_ctx: ?*anyopaque,
    text_focus_blur: ?*const fn (*anyopaque) void,
    kbd_riders: f32,

    fn save(builder: *const paint.RenderBuilder, pc: *const paint.PaintContext) WarmKept {
        std.debug.assert(pc.frost_count <= pc.frost_marks.len);
        std.debug.assert(pc.layer_count <= pc.layer_marks.len);
        return .{
            .prims = builder.prims.items.len,
            .sprites = builder.sprites.items.len,
            .color_sprites = builder.color_sprites.items.len,
            .hitboxes = pc.hitboxes.items.len,
            .collecting = pc.semantics.collecting,
            .block_hover = pc.block_hover,
            .block_keys = pc.block_keys,
            .wheel_dx = pc.wheel_dx,
            .wheel_dy = pc.wheel_dy,
            .animating = pc.animating,
            .motion = pc.motion,
            .coast_n = pc.coast_n,
            .scroll_settling = pc.scroll_settling,
            .code_focus = pc.code_focus,
            .redraw_at = pc.redraw_at,
            .cursor = pc.cursor,
            .blur_modal = pc.blur_modal,
            .backdrop = .{ pc.backdrop_prims, pc.backdrop_sprites, pc.backdrop_color },
            .frost_count = pc.frost_count,
            .layer_count = pc.layer_count,
            .text_field_active = pc.text_field_active,
            .text_focus_ctx = pc.text_focus_ctx,
            .text_focus_blur = pc.text_focus_blur,
            .kbd_riders = pc.kbd_riders,
        };
    }

    fn restore(self: WarmKept, builder: *paint.RenderBuilder, pc: *paint.PaintContext) void {
        builder.prims.shrinkRetainingCapacity(self.prims);
        builder.sprites.shrinkRetainingCapacity(self.sprites);
        builder.color_sprites.shrinkRetainingCapacity(self.color_sprites);
        pc.hitboxes.shrinkRetainingCapacity(self.hitboxes);
        pc.semantics.collecting = self.collecting;
        pc.block_hover = self.block_hover;
        pc.block_keys = self.block_keys;
        pc.wheel_dx = self.wheel_dx;
        pc.wheel_dy = self.wheel_dy;
        pc.animating = self.animating;
        pc.motion = self.motion;
        pc.coast_n = self.coast_n;
        pc.scroll_settling = self.scroll_settling;
        pc.code_focus = self.code_focus;
        pc.redraw_at = self.redraw_at;
        pc.cursor = self.cursor;
        pc.blur_modal = self.blur_modal;
        pc.backdrop_prims, pc.backdrop_sprites, pc.backdrop_color = self.backdrop;
        pc.frost_count = self.frost_count;
        pc.layer_count = self.layer_count;
        pc.text_field_active = self.text_field_active;
        pc.text_focus_ctx = self.text_focus_ctx;
        pc.text_focus_blur = self.text_focus_blur;
        pc.kbd_riders = self.kbd_riders;
        std.debug.assert(builder.prims.items.len == self.prims);
    }
};

// The one public entry: opens a custom-rendered window and owns the render loop.
pub const App = struct {
    rt: platform_app.App,
    win: Window,
    alloc: std.mem.Allocator,
    // Windows past the first; null until open_window is called a first time.
    windows: ?*WindowSet = null,
    // Defaults an extra window inherits when its options leave them unset.
    main_size: [2]f32 = .{ 0, 0 },
    main_min: [2]f32 = .{ MIN_W, MIN_H },
    // Options.app_id, kept for the windows opened later.
    app_id_buf: [types.MAX_APP_ID]u8 = undefined,
    app_id_len: usize = 0,
    next_id: u32 = 2, // the first id auto-assigned to an opened window (main is 1)
    // Fires when a non-main window closes, so the app can drop per-window state.
    closed_cb: ?*const fn (?*anyopaque, u32) void = null,

    pub const Options = struct {
        title: []const u8 = "",
        // The app's id on Wayland (xdg_toplevel app_id), for every window it opens: name it as
        // the app's .desktop file is named, e.g. "app.example.notes", so the dock shows its icon
        // and Linux notifications and the unread badge find the app.
        app_id: []const u8 = "zigui",
        size: [2]f32,
        min_size: ?[2]f32 = null,
        theme: ?types.Theme = null,
        feel: types.Feel = .liquid_glass,
        titlebar_height: ?f32 = null,
        // Keep the title band in fullscreen (an app whose toolbar lives there).
        titlebar_in_fullscreen: bool = false,
    };

    // What open_window takes: just the window's identity. Its state + views come
    // alongside. An empty title / zero id let the engine fill a default; a null
    // size inherits the main window's. A caller-set id should be unique (it is the
    // value window_id() reports); 0 lets the engine assign a fresh one.
    pub const WindowOptions = struct {
        title: []const u8 = "",
        id: u32 = 0,
        size: ?[2]f32 = null,
        min_size: ?[2]f32 = null,
        theme: ?types.Theme = null,
        titlebar_height: ?f32 = null,
        // Keep the title band in fullscreen (an app whose toolbar lives there).
        titlebar_in_fullscreen: bool = false,
        feel: types.Feel = .liquid_glass,
    };

    pub fn init(opts: Options) !*App {
        std.debug.assert(opts.size[0] > 0);
        std.debug.assert(opts.size[1] > 0);
        const size = debug.window_size() orelse opts.size;
        const alloc = gpa;
        const self = try alloc.create(App);
        errdefer alloc.destroy(self);

        var rt = try platform_app.App.init();
        errdefer rt.deinit();
        rt.set_activation_policy(.regular);
        rt.quit_on_last_window_closed();
        rt.install_edit_menu();

        const theme = opts.theme orelse types.Theme.default_dark();
        const handle = try window.open_custom_shell(.{
            .title = opts.title,
            .app_id = opts.app_id,
            .width = @floatCast(size[0]),
            .height = @floatCast(size[1]),
            .min_width = if (opts.min_size) |m| @floatCast(m[0]) else MIN_W,
            .min_height = if (opts.min_size) |m| @floatCast(m[1]) else MIN_H,
            .chrome = .custom,
            .feel = opts.feel,
            .theme = theme,
            .titlebar = titlebar_options(opts.titlebar_height, opts.titlebar_in_fullscreen),
        });
        errdefer handle.deinit();

        self.* = .{
            .rt = rt,
            .alloc = alloc,
            .win = .{
                .handle = handle,
                .pc = undefined,
                .eng = layout.LayoutEngine.init(alloc),
                .arena = std.heap.ArenaAllocator.init(alloc),
                .theme = theme,
                .alloc = alloc,
            },
        };
        errdefer self.win.arena.deinit();
        errdefer self.win.eng.deinit();

        try self.win.pc.init(self.win.handle, alloc);
        self.win.pc.icon_system.set_source(.bundled);
        self.win.id = 1;
        self.win.set_title(opts.title);
        self.main_size = size;
        if (opts.min_size) |m| self.main_min = m;
        self.app_id_len = @min(opts.app_id.len, self.app_id_buf.len); // a longer one is cut
        @memcpy(self.app_id_buf[0..self.app_id_len], opts.app_id[0..self.app_id_len]);
        return self;
    }

    // The app id every window of this app carries (Options.app_id, cut to MAX_APP_ID).
    pub fn app_id(self: *const App) []const u8 {
        std.debug.assert(self.app_id_len <= self.app_id_buf.len);
        std.debug.assert(self.app_id_buf.len == types.MAX_APP_ID);
        return self.app_id_buf[0..self.app_id_len];
    }

    // views.body builds the body tree each frame; views.titlebar (optional) fills
    // the title band. The free builders read the per-frame context this sets, so
    // the views need no allocator.
    pub fn run(self: *App, state: anytype, comptime views: Views(@TypeOf(state))) !void {
        std.debug.assert(self.win.dl == null);
        std.debug.assert(g_running == null); // one app runs at a time
        g_running = self;
        defer g_running = null;
        const StateArg = @TypeOf(state);
        comptime std.debug.assert(StateArg == void or @typeInfo(StateArg) == .pointer);
        self.win.user_state = if (StateArg == void) null else @ptrCast(state);
        custom_shell.register_window_close(on_window_close, @ptrCast(self));
        self.win.dl = try paint.start_paint_loop(
            &self.win.run_state,
            &self.win.pc,
            @ptrCast(&self.win),
            WindowRunner(StateArg, views).cb,
        );
        self.win.pc.request_redraw();
        self.win.handle.focus();
        self.rt.run_forever();
        // Only the Linux backends can lose their display server while running.
        if (comptime @hasDecl(platform_app.App, "lost_display")) {
            if (self.rt.lost_display()) return error.DisplayLost;
        }
    }

    // Registers a handler called (with the user state + window id) when a non-main
    // window closes, so the app can forget that window's state.
    pub fn on_window_closed(self: *App, cb: *const fn (?*anyopaque, u32) void) void {
        self.closed_cb = cb;
    }

    // request_quit's target: the app inside run(), null outside it.
    var g_running: ?*App = null;

    // Quits the app the way closing its main window does. On Linux and Windows the loop ends
    // and run() returns; on macOS terminate: ends the process inside the call, so run() never
    // returns there (nor on a close). UI thread only: Windows posts the quit to the calling
    // thread's queue. Outside run() it does nothing.
    pub fn request_quit() void {
        const self = g_running orelse return;
        self.rt.quit();
    }

    // Fired from the window's close: the main window quits the whole app (it is the
    // app's root and cannot be torn down on its own); an extra window stops its
    // loop, drops out of the set, and frees - the OS releases the window itself.
    fn on_window_close(ctx: *anyopaque, ns_window: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const target = @intFromPtr(ns_window orelse return);
        if (@intFromPtr(self.win.handle.window) == target) {
            self.rt.quit();
            return;
        }
        const set = self.windows orelse return;
        for (set.items.items, 0..) |w, i| {
            if (@intFromPtr(w.handle.window) != target) continue;
            if (self.closed_cb) |cb| cb(self.win.user_state, w.id);
            w.close_teardown();
            _ = set.items.orderedRemove(i);
            self.alloc.destroy(w);
            return;
        }
    }

    // Opens an additional window onto the already-running app. Its display link
    // joins the main loop, so this returns at once rather than blocking like run.
    // Call it while run is pumping (e.g. from a click), each window with its own
    // state + views; the identity (title/id/size) rides in opts. Platform
    // backends route input by native window so callbacks reach the right state.
    pub fn open_window(
        self: *App,
        opts: WindowOptions,
        state: anytype,
        comptime views: Views(@TypeOf(state)),
    ) !void {
        const StateArg = @TypeOf(state);
        comptime std.debug.assert(StateArg == void or @typeInfo(StateArg) == .pointer);

        const id = if (opts.id != 0) opts.id else blk: {
            const next = self.next_id;
            self.next_id += 1;
            break :blk next;
        };
        var name_buf: [TITLE_MAX]u8 = undefined;
        const title = if (opts.title.len > 0)
            opts.title
        else
            std.fmt.bufPrint(&name_buf, "Window {d}", .{id}) catch "Window";
        const size = opts.size orelse self.main_size;
        const min = opts.min_size orelse self.main_min;
        std.debug.assert(size[0] > 0);
        std.debug.assert(size[1] > 0);

        const theme = opts.theme orelse types.Theme.default_dark();
        const handle = try window.open_custom_shell(.{
            .title = title,
            .app_id = self.app_id(),
            .width = @floatCast(size[0]),
            .height = @floatCast(size[1]),
            .min_width = @floatCast(min[0]),
            .min_height = @floatCast(min[1]),
            .chrome = .custom,
            .feel = opts.feel,
            .theme = theme,
            .titlebar = titlebar_options(opts.titlebar_height, opts.titlebar_in_fullscreen),
        });
        errdefer handle.deinit();

        const w = try self.alloc.create(Window);
        errdefer self.alloc.destroy(w);
        w.* = .{
            .handle = handle,
            .pc = undefined,
            .eng = layout.LayoutEngine.init(self.alloc),
            .arena = std.heap.ArenaAllocator.init(self.alloc),
            .theme = theme,
            .alloc = self.alloc,
            .user_state = if (StateArg == void) null else @ptrCast(state),
            .id = id,
        };
        w.set_title(title);
        errdefer w.arena.deinit();
        errdefer w.eng.deinit();
        try w.pc.init(w.handle, self.alloc);
        errdefer w.pc.deinit();
        w.pc.icon_system.set_source(.bundled);

        w.dl = try paint.start_paint_loop(
            &w.run_state,
            &w.pc,
            @ptrCast(w),
            WindowRunner(StateArg, views).cb,
        );
        errdefer if (w.dl) |*dl| dl.stop();

        // Track w only once it is fully live, so no error branch above can leave a
        // freed pointer in the set for deinit to free a second time.
        if (self.windows == null) {
            const set = try self.alloc.create(WindowSet);
            set.* = .{};
            self.windows = set;
        }
        std.debug.assert(self.windows.?.items.items.len < WINDOWS_MAX);
        try self.windows.?.items.append(self.alloc, w);

        w.pc.request_redraw();
        w.handle.focus();
    }

    pub fn deinit(self: *App) void {
        background.drain(); // let any detached job finish before its Task memory goes
        if (self.windows) |set| {
            set.deinit(self.alloc);
            self.alloc.destroy(set);
        }
        self.win.deinit();
        self.rt.deinit();
        self.alloc.destroy(self);
    }
};

// The keyboard line (absolute Y) for this frame's keyboard-aware scrolls, huge when hidden,
// and last frame's riders (keyboard_riders) handed to them.
fn keyboard_frame_start(pc: *paint.PaintContext, height: f32) void {
    std.debug.assert(height >= 0);
    std.debug.assert(pc.kbd_riders >= 0);
    const kbd = custom_shell.keyboard_inset();
    pc.kbd_top_y = if (kbd > 0) height - kbd else 1e9;
    // A closed keyboard forgets the line it last revealed above, so the same field focused
    // again is revealed again as the keyboard rises.
    if (kbd <= 0) pc.kbd_scrolled_top = 1e9;
    pc.kbd_riders_last = pc.kbd_riders;
    pc.kbd_riders = 0;
    pc.code_focus_last = pc.code_focus;
    pc.code_focus = false;
    // A redraw asked for mid-build is cleared by draw_frame, so a moving keyboard
    // keeps the loop going this way instead.
    if (custom_shell.keyboard_moving()) pc.move();
}

test "the frame arena keeps its room, or shrinks as far as the engine's pool did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 1 << 20);
    reset_frame_arena(&arena, null);
    const full = arena.queryCapacity();
    try std.testing.expect(full >= 1 << 20);
    _ = try arena.allocator().alloc(u8, 1 << 20);
    reset_frame_arena(&arena, 0.1);
    try std.testing.expect(arena.queryCapacity() <= full * 15 / 100 + 1);
    try std.testing.expect(arena.queryCapacity() > 0);
}

test "the arena waits for a held press to end before it shrinks, then shrinks once" {
    var pending: ?f32 = null;
    try std.testing.expect(arena_ratio(&pending, null, false) == null);
    try std.testing.expect(arena_ratio(&pending, 0.2, true) == null); // a drag holds a ctx
    try std.testing.expect(arena_ratio(&pending, null, true) == null);
    try std.testing.expectEqual(@as(?f32, 0.2), arena_ratio(&pending, null, false));
    try std.testing.expect(arena_ratio(&pending, null, false) == null); // applied once
}

test "a warm pass's motion, coasts and spring-back do not outlive it" {
    var prims: std.ArrayListUnmanaged(@import("primitives.zig").Primitive) = .empty;
    var sprites: std.ArrayListUnmanaged(@import("primitives.zig").MonochromeSprite) = .empty;
    var color: std.ArrayListUnmanaged(@import("primitives.zig").PolychromeSprite) = .empty;
    var builder: paint.RenderBuilder = undefined;
    builder.prims = &prims;
    builder.sprites = &sprites;
    builder.color_sprites = &color;
    var pc: paint.PaintContext = undefined;
    pc.hitboxes = .empty;
    pc.semantics.collecting = false;
    pc.block_hover = false;
    pc.block_keys = false;
    pc.wheel_dx = 0;
    pc.wheel_dy = 0;
    pc.animating = false;
    pc.motion = false;
    pc.coast_n = 0;
    pc.scroll_settling = false;
    pc.code_focus = false;
    pc.redraw_at = null;
    pc.cursor = .default;
    pc.blur_modal = false;
    pc.backdrop_prims = 0;
    pc.backdrop_sprites = 0;
    pc.backdrop_color = 0;
    pc.frost_count = 0;
    pc.layer_count = 0;
    pc.text_field_active = false;
    pc.text_focus_ctx = null;
    pc.text_focus_blur = null;
    pc.kbd_riders = 0;
    const kept = WarmKept.save(&builder, &pc);
    // The warm pass draws a sheet sliding in and a list coasting.
    pc.move();
    pc.coast_n = 1;
    pc.scroll_settling = true;
    kept.restore(&builder, &pc);
    try std.testing.expect(!pc.animating);
    try std.testing.expect(!pc.motion);
    try std.testing.expectEqual(@as(u8, 0), pc.coast_n);
    try std.testing.expect(!pc.scroll_settling);
}
