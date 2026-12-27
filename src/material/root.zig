// Material: the Android (and desktop) design language. Reach for these on a screen that is
// never iOS; zigui.adaptive picks per platform.

const std = @import("std");
const frame_ctx = @import("../frame_ctx.zig");
const node = @import("../node.zig");
const geometry = @import("../geometry.zig");
const builder = @import("../render/builder.zig");
const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const callbacks = @import("../callbacks.zig");
const custom_paint = @import("../window/paint.zig");
const types = @import("../window/types.zig");
const app_bar_kit = @import("app_bar.zig");
const semantics = @import("../semantics.zig");

// The app bar's height; content below it sizes against it.
pub const app_bar_height = app_bar_kit.BAR_H;

pub const AppBarAction = app_bar_kit.Action;

pub const AppBar = struct {
    show_back: bool = false, // a back arrow raising the back request handle_back pops
    subtitle: []const u8 = "", // a line under the title
    actions: []const AppBarAction = &.{}, // icon buttons at the end; a null ctx: the run state
    end_room: f32 = 0, // kept clear past the actions, for a control the caller places there
    on_title: ?callbacks.ClickFn = null, // a tappable title with a chevron (a switcher)
    title_ctx: ?*anyopaque = null, // defaults to the run state
    back_label: []const u8 = "", // the back arrow's name for a screen reader (else "Back")
};

const AppBarSpec = struct {
    theme: *const types.Theme,
    paint: *custom_paint.PaintContext,
    title: []const u8,
    o: AppBar,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *AppBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.title.len < std.math.maxInt(u32));
        std.debug.assert(app_bar_kit.BAR_H > 0);
        return geometry.SizeF.init(0, app_bar_kit.BAR_H);
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: geometry.BoundsF) RenderError!void {
        const self: *AppBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        try app_bar_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.title, self.theme, .{
            .show_back = self.o.show_back,
            .subtitle = self.o.subtitle,
            .actions = self.o.actions,
            .end_room = self.o.end_room,
            .paint = self.paint,
            .on_title = self.o.on_title,
            .title_ctx = self.o.title_ctx,
        });
    }

    fn emit(ctx: *anyopaque, r: geometry.BoundsF, sink: *semantics.Sink) void {
        const self: *AppBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        std.debug.assert(self.title.len < std.math.maxInt(u32));
        app_bar_kit.emit(sink, r, self.title, .{
            .show_back = self.o.show_back,
            .subtitle = self.o.subtitle,
            .actions = self.o.actions,
            .end_room = self.o.end_room,
            .paint = self.paint,
            .on_title = self.o.on_title,
            .title_ctx = self.o.title_ctx,
            .back_label = self.o.back_label,
        });
    }
};

// The flat app bar: takes app_bar_height at the top of the page.
pub fn app_bar(title: []const u8, o: AppBar) *node.Node {
    const fc = frame_ctx.get();
    const spec = fc.arena.create(AppBarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = fc.theme, .paint = fc.paint, .title = title, .o = o };
    if (spec.o.title_ctx == null) spec.o.title_ctx = fc.state;
    spec.o.actions = with_state(fc.arena, o.actions, fc.state);
    std.debug.assert(spec.o.title_ctx != null or spec.o.on_title == null);
    const bar = node.leaf(fc.arena, AppBarSpec.measure, AppBarSpec.draw, spec);
    // Drawn in one leaf: it writes its back arrow, title and actions for screen readers itself.
    return node.with_semantics(fc.arena, bar, &.{ .role = .none, .emit = AppBarSpec.emit });
}

// The actions with a null ctx given the run state, as the title's: copied into the frame, so
// the bar's draw never reads the caller's slice.
fn with_state(
    a: std.mem.Allocator,
    src: []const AppBarAction,
    state: ?*anyopaque,
) []const AppBarAction {
    std.debug.assert(src.len <= 8);
    if (src.len == 0) return src;
    std.debug.assert(state != null);
    const out = a.alloc(AppBarAction, src.len) catch return &.{};
    for (src, out) |s, *d| {
        d.* = s;
        if (d.ctx == null) d.ctx = state;
    }
    return out;
}

const list_kit = @import("list.zig");
const Rgba = @import("../color.zig").Rgba;
pub const ListTile = list_kit.Tile;
pub const ListSection = list_kit.Section;

// A settings section: an accent label over a soft rounded card of tiles.
pub fn list_section(o: ListSection, tiles: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(tiles.len > 0);
    std.debug.assert(o.header == null or o.header.?.len > 0);
    return list_kit.section(fc.arena, fc.theme, o, tiles);
}

// One row of a list section: a tinted glyph, the title and an optional summary line.
pub fn list_tile(o: ListTile) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null);
    var oo = o;
    oo.ctx = oo.ctx orelse fc.state;
    return list_kit.tile(fc.arena, fc.theme, oo);
}

// The page color behind list sections.
pub fn list_background() Rgba {
    const fc = frame_ctx.get();
    std.debug.assert(fc.theme.background.a >= 0);
    return list_kit.grouped_background(fc.theme);
}

// The Material 3 switch, visual only: put it in a tile's `trailing`.
pub fn toggle(on: bool) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(fc.theme.primary.a >= 0);
    const n = list_kit.toggle(fc.arena, fc.theme, on);
    return node.with_semantics(fc.arena, n, &.{
        .role = .switch_,
        .flags = .{ .checked = if (on) .on else .off },
    });
}

const tab_kit = @import("../kit/floating_tab_bar.zig");
pub const TabBar = tab_kit.Options;
pub const TabBarItem = tab_kit.Item;
pub const TabBarState = tab_kit.State;

const nav_bar = @import("navigation_bar.zig");

// The M3 navigation bar docked to the bottom edge, as a full-size layer for `layers`.
pub fn tab_bar(f: anytype, o: TabBar) *node.Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.active < o.items.len);
    return nav_bar.overlay(f, o);
}

pub const tab_bar_geometry = nav_bar.geometry;

// The navigation bar's active pill color, for an M3 navigation rail drawn beside it.
pub const nav_pill_color = nav_bar.pill_color;

// The empty space a scroll view under the tab bar ends with, above the safe area.
pub fn tab_bar_clearance() f32 {
    const c = nav_bar.clearance();
    std.debug.assert(c > nav_bar.HEIGHT);
    std.debug.assert(c < 200);
    return c;
}

const sheet_kit = @import("../kit/bottom_sheet.zig");
pub const Sheet = sheet_kit.Options;
pub const SheetState = sheet_kit.State;

// The M3 modal bottom sheet: flush to the bottom and sides, 28dp top corners, a 32x4 drag
// handle 22dp from the top, a 32% scrim.
const sheet_metrics = sheet_kit.Metrics{
    .inset = 0,
    .radius_top = 28,
    .radius_bottom = 0,
    .max_w = 640,
    .top_gap = 72,
    .grabber_w = 32,
    .grabber_h = 4,
    .grabber_top = 22,
    .header = 48,
    .scrim = 0.32,
    .glass = false,
    // On Android, the platform's own sheet motion: in over 400 ms on emphasized decelerate,
    // out over 200 ms on emphasized accelerate (M3 medium4 and short4), the release read from
    // the touch's velocity with MDC's thresholds (half the height, or 500 pixels per second
    // down: BottomSheetBehavior compares it unscaled). Elsewhere the sheet keeps its ease-out.
    .open_s = if (android) 0.4 else 0.3,
    .close_s = if (android) 0.2 else 0,
    .open_curve = if (android) .emphasized_decelerate else .out_cubic,
    .close_curve = if (android) .emphasized_accelerate else .out_cubic,
    .dismiss_frac = if (android) 0.5 else 0.3,
    .flick = if (android) 500 else 800,
    .flick_px = android,
    .predictive_back = android,
    .tracked_release = android,
    // A content height change: M3's medium2 on emphasized decelerate on Android.
    .resize_s = if (android) 0.3 else 0.25,
    .resize_curve = if (android) .emphasized_decelerate else .out_cubic,
};

const android = @import("builtin").abi.isAndroid();

// The modal bottom sheet, as a full-size layer for `layers`.
pub fn sheet(f: anytype, o: Sheet) *node.Node {
    std.debug.assert(o.state.t >= 0);
    std.debug.assert(o.state.t <= 1);
    return sheet_kit.overlay(f, sheet_metrics, o);
}

// The tallest content a sheet holds on this screen; taller content should scroll.
pub fn sheet_room(f: anytype) f32 {
    const h = sheet_kit.room(f, sheet_metrics);
    std.debug.assert(h > 0);
    std.debug.assert(h <= @max(f.size.height, 1));
    return h;
}

pub fn sheet_width(f: anytype) f32 {
    return sheet_kit.width(f, sheet_metrics);
}

// Starts a sheet's close; its `on_dismiss` runs once it is gone.
pub const sheet_dismiss = sheet_kit.dismiss;

// How far a sheet's panel stands above the screen's bottom edge, as last drawn.
pub fn sheet_cover(st: *const SheetState) f32 {
    const c = sheet_kit.cover(st, sheet_metrics);
    std.debug.assert(c >= 0);
    std.debug.assert(!std.math.isNan(c));
    return c;
}

const alert_kit = @import("alert.zig");

// The Android alert dialog (see alert.zig), taking the iOS alert's options.
pub fn alert(f: anytype, o: alert_kit.Options) *node.Node {
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.title.len > 0);
    return alert_kit.overlay(f, o);
}

const capsule_kit = @import("../kit/capsule_button.zig");
pub const Button = capsule_kit.Options;
pub const ButtonStyle = capsule_kit.Style;
pub const ButtonSize = capsule_kit.Size;

// The platform's capsule button (see kit/capsule_button.zig).
pub fn button(o: Button) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.label.len > 0);
    // As zigui.button does: a tap with no context of its own gets the run state, which is
    // what zigui.on handlers expect.
    var oo = o;
    oo.ctx = oo.ctx orelse fc.state;
    return capsule_kit.view(fc.arena, fc.theme, .material, oo);
}

const main_switch_kit = @import("main_switch.zig");
pub const MainSwitch = main_switch_kit.Options;

// Settings' feature switch bar (see main_switch.zig): a tinted, rounded bar holding the
// feature's name and its switch, the whole bar taking the tap.
pub fn main_switch(o: MainSwitch) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.title.len > 0);
    std.debug.assert(fc.theme.primary.a > 0);
    return main_switch_kit.bar(fc.arena, fc.theme, o);
}

// A page's closing note under an info glyph, as Settings explains a feature at its foot.
pub fn footer_note(text: []const u8) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(text.len > 0);
    std.debug.assert(fc.theme.muted_foreground.a > 0);
    return main_switch_kit.footer_note(fc.arena, fc.theme, text);
}

const RADIO: f32 = 20;
const RADIO_DOT: f32 = 10;

// The Material 3 radio button, visual only: a 20dp ring at 2dp, filled at its center when
// chosen. The card or row it sits in takes the tap.
pub fn radio(selected: bool, disabled: bool) *node.Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(t.primary.a > 0);
    std.debug.assert(RADIO > RADIO_DOT);
    const tr = @import("../kit/theme_resolve.zig");
    const a: f32 = if (disabled) tr.DISABLED_ALPHA else 1;
    const ring = tr.fade(if (selected) t.primary else t.muted_foreground, a);
    return node.col(fc.arena, .{
        .width = RADIO,
        .height = RADIO,
        .shrink = 0,
        .radius = RADIO / 2,
        .semantics = &.{
            .role = .radio,
            .flags = .{ .selected = selected, .disabled = disabled },
        },
        .border = ring,
        .border_width = 2,
        .justify = .center,
        .cross = .center,
    }, &.{
        node.col(fc.arena, .{
            .width = RADIO_DOT,
            .height = RADIO_DOT,
            .radius = RADIO_DOT / 2,
            .bg = if (selected) ring else null,
        }, &.{}),
    });
}

const segmented_button_kit = @import("segmented_button.zig");
pub const SegmentedButton = segmented_button_kit.Options;

// The M3 segmented button, single select (see segmented_button.zig).
pub fn segmented_button(o: SegmentedButton) *node.Node {
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.selected < o.items.len);
    return segmented_button_kit.view(o);
}
