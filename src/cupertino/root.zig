// Cupertino: the iOS design language, drawn the way the built-in iOS apps look (measured on
// them). Reach for these on an iOS-only screen; zigui.adaptive picks per platform.

const std = @import("std");
const frame_ctx = @import("../frame_ctx.zig");
const node = @import("../node.zig");
const semantics = @import("../semantics.zig");
const geometry = @import("../geometry.zig");
const builder = @import("../render/builder.zig");
const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const callbacks = @import("../callbacks.zig");
const custom_paint = @import("../window/paint.zig");
const types = @import("../window/types.zig");
const nav_bar_kit = @import("nav_bar.zig");

pub const NavBarStyle = nav_bar_kit.Style;
// Where content under the nav bar starts, below f.body.origin.y: it floats over the body.
pub const nav_bar_inset = nav_bar_kit.content_inset;
// The nav row's height (its buttons and inline title center in it), below f.body.origin.y.
pub const nav_row_height = nav_bar_kit.IOS_NAV_H;

pub const NavBarAction = nav_bar_kit.Action;
pub const nav_bar_max_actions = nav_bar_kit.MAX_ACTIONS;

pub const NavBar = struct {
    subtitle: []const u8 = "", // a second line under the inline title (navigationItem.subtitle)
    style: NavBarStyle = .inline_,
    scroll: ?*nav_bar_kit.ScrollState = null, // the body under it: collapse + scroll edge
    frost: bool = true,
    search: ?[]const u8 = null,
    show_back: bool = false, // a glass back button raising the back request handle_back pops
    on_back: ?callbacks.ClickFn = null, // or one calling the app's own handler (no NavStack)
    on_action: ?callbacks.ClickFn = null,
    action_icon: ?nav_bar_kit.Icon = null,
    actions: []const nav_bar_kit.Action = &.{}, // the trailing group, one glass capsule
    end_room: f32 = 0, // kept clear past the group, for a control the caller places there
    ctx: ?*anyopaque = null, // for on_back / on_action; defaults to the run state
    // The back and the single action button's names for a screen reader, in the app's words
    // (each of `actions` carries its own `label`).
    back_label: []const u8 = "",
    action_label: []const u8 = "",
};

const NavBarSpec = struct {
    theme: *const types.Theme,
    paint: *custom_paint.PaintContext,
    title: []const u8,
    o: NavBar,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *NavBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(!(self.o.show_back and self.o.on_back != null));
        std.debug.assert(nav_bar_kit.height() >= 0);
        return geometry.SizeF.init(0, nav_bar_kit.height());
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: geometry.BoundsF) RenderError!void {
        const self: *NavBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        _ = try nav_bar_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.options());
    }

    // The bar to a screen reader: back, title, actions, where draw puts them.
    fn emit(ctx: *anyopaque, r: geometry.BoundsF, sink: *semantics.Sink) void {
        const self: *NavBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        nav_bar_kit.emit_semantics(sink, r.origin.x, r.size.width, self.options(), self.paint);
    }

    fn options(self: *const NavBarSpec) nav_bar_kit.Options {
        std.debug.assert(self.title.len < 1 << 16);
        return .{
            .title = self.title,
            .subtitle = self.o.subtitle,
            .style = self.o.style,
            .scroll = self.o.scroll,
            .frost = self.o.frost,
            .search = self.o.search,
            .show_back = self.o.show_back,
            .on_back = self.o.on_back,
            .on_action = self.o.on_action,
            .action_icon = self.o.action_icon,
            .actions = self.o.actions,
            .end_room = self.o.end_room,
            .ctx = self.o.ctx,
            .theme = self.theme,
            .paint = self.paint,
            .back_label = self.o.back_label,
            .action_label = self.o.action_label,
        };
    }
};

// The iOS nav bar: floats over the body (no layout space) with a frosted scroll edge.
pub fn nav_bar(title: []const u8, o: NavBar) *node.Node {
    std.debug.assert(!(o.show_back and o.on_back != null)); // one back button, one handler
    const fc = frame_ctx.get();
    const spec = fc.arena.create(NavBarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = fc.theme, .paint = fc.paint, .title = title, .o = o };
    if (spec.o.ctx == null) spec.o.ctx = fc.state;
    const n = node.leaf(fc.arena, NavBarSpec.measure, NavBarSpec.draw, spec);
    // Built over the body (a later layer), read before it, as UIKit's bar is.
    return node.with_semantics(fc.arena, n, &.{ .emit = NavBarSpec.emit, .order_first = true });
}

const list_kit = @import("list.zig");
const Rgba = @import("../color.zig").Rgba;
const Icon = @import("../icon.zig").Icon;
pub const ListTile = list_kit.Tile;
pub const ListSection = list_kit.Section;

// An inset-grouped section (Settings): an optional header over a rounded card of tiles.
pub fn list_section(o: ListSection, tiles: []const *node.Node) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(tiles.len > 0);
    std.debug.assert(o.header == null or o.header.?.len > 0);
    return list_kit.section(fc.arena, fc.theme, o, tiles);
}

// One 52pt row of a list section.
pub fn list_tile(o: ListTile) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null);
    var oo = o;
    oo.ctx = oo.ctx orelse fc.state;
    if (oo.switch_state) |st| {
        // The switch takes the taps; the row itself is inert, as in Settings.
        const flip = oo.on_click orelse @panic("a switch row needs on_click to flip its value");
        oo.trailing = switch_control(.{
            .on = oo.switch_on,
            .state = st,
            .on_toggle = flip,
            .ctx = oo.ctx,
        });
        oo.on_click = null;
        // To a screen reader the row is the switch: its title, its state, and a flip.
        const row = list_kit.tile(fc.arena, fc.theme, oo);
        return node.with_semantics(fc.arena, row, &.{
            .role = .switch_,
            .key = if (o.key != 0) o.key else semantics.key_of(o.title),
            .key_derived = o.key == 0,
            .flags = .{ .checked = if (o.switch_on) .on else .off },
            .actions = .{ .activate = flip, .ctx = oo.ctx },
        });
    }
    return list_kit.tile(fc.arena, fc.theme, oo);
}

// The page color behind list sections.
pub fn list_background() Rgba {
    const fc = frame_ctx.get();
    std.debug.assert(fc.theme.background.a >= 0);
    return list_kit.grouped_background(fc.theme);
}

// A white glyph on a colored rounded square, the leading icon of a Settings row.
pub fn icon_tile(ic: Icon, color: Rgba) *node.Node {
    std.debug.assert(color.a >= 0);
    std.debug.assert(color.a <= 1);
    return list_kit.icon_tile(frame_ctx.get().arena, ic, color);
}

const switch_kit = @import("switch.zig");
pub const SwitchState = switch_kit.State;
pub const Switch = switch_kit.Options;

// The interactive switch: a press shows the glass lens, a tap or a drag flips it through
// `on_toggle`, and it animates to the app's value. Keep its state across frames.
pub fn switch_control(o: Switch) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.state.lens >= 0);
    std.debug.assert(o.state.lens <= 1);
    const spec = fc.arena.create(switch_kit.Spec) catch @panic("node arena oom");
    var oo = o;
    oo.ctx = oo.ctx orelse fc.state;
    oo.state.on_toggle = oo.on_toggle; // the input callbacks reach the handler through it
    oo.state.ctx = oo.ctx;
    switch_kit.advance(oo.state, fc.paint, oo.on);
    spec.* = .{ .theme = fc.theme, .paint = fc.paint, .o = oo };
    return node.leaf(fc.arena, switch_kit.Spec.measure, switch_kit.Spec.draw, spec);
}

// The capsule switch, visual only: put it in a tile's `trailing` and let the tile take the tap.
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

// Measured on iOS 27's Files and Photos: a 62pt capsule whose bottom sits 21pt above the
// screen edge (in the home-indicator band, so the layer must reach the edge), a pill inset 4pt.
const tab_metrics = tab_kit.Metrics{
    .height = 62,
    .pad = 4,
    .side = 12,
    .min_w = 86,
    .label = 11,
    .icon = 27,
    .icon_gap = 1,
    .edge = 21,
    .lift = 21,
};

// The floating Liquid Glass tab bar, as a full-size layer for `layers`.
pub fn tab_bar(f: anytype, o: TabBar) *node.Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.active < o.items.len);
    return tab_kit.overlay(f, tab_metrics, o);
}

pub const tab_bar_geometry = tab_kit.geometry(tab_metrics);

// The empty space a scroll view under the tab bar ends with.
pub fn tab_bar_clearance() f32 {
    const c = tab_kit.clearance(tab_metrics);
    std.debug.assert(c > tab_metrics.height);
    std.debug.assert(c < 200);
    return c;
}

const sheet_kit = @import("../kit/bottom_sheet.zig");
pub const Sheet = sheet_kit.Options;
pub const SheetState = sheet_kit.State;

// Measured on iOS 27's share sheet: a frosted panel floating 9pt off the sides and bottom,
// 30pt top corners and bottom ones concentric with the screen's, a 36x5 grabber.
const sheet_metrics = sheet_kit.Metrics{
    .inset = 9,
    .radius_top = 30,
    .radius_bottom = 52,
    .max_w = 560,
    .top_gap = 10,
    .grabber_w = 36,
    .grabber_h = 5,
    .grabber_top = 5,
    .header = 18,
    .scrim = 0.25,
    .glass = true,
    .open_s = 0.38,
};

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

const pull_down_kit = @import("pull_down.zig");
pub const PullDown = pull_down_kit.Options;
pub const PullDownItem = pull_down_kit.Item;
pub const PullDownState = pull_down_kit.State;
pub const pull_down_max = pull_down_kit.MAX_ITEMS; // rows a pull-down holds

// The pull-down menu a button opens, as a full-size layer for `layers`: it grows out of the
// button at `anchor` and reports the picked row through `on_close` once it has gone.
pub fn pull_down(f: anytype, o: PullDown) *node.Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.anchor[2] >= 0);
    return pull_down_kit.overlay(f, o);
}

// Closes a pull-down without a pick; its `on_close` runs once it is gone.
pub const pull_down_dismiss = pull_down_kit.dismiss;

const context_menu_kit = @import("context_menu.zig");
pub const ContextMenu = context_menu_kit.Options;

// The menu a long press opens, as a full-size layer for `layers`: the held row lifts out of
// the dimmed page into a preview and the menu grows out of it; it shares the pull-down's
// items and state, and `pull_down_dismiss` closes it.
pub fn context_menu(f: anytype, o: ContextMenu) *node.Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.source[2] > 0);
    return context_menu_kit.overlay(f, o);
}

const alert_kit = @import("alert.zig");
pub const Alert = alert_kit.Options;
pub const AlertAction = alert_kit.Action;
pub const AlertField = alert_kit.Field;
pub const alert_max = alert_kit.MAX_ACTIONS; // actions an alert holds

// The iOS alert (see alert.zig): a full-size layer for `layers`. It takes a PullDownState
// (reset to .{} each time it opens); only an action closes it.
pub fn alert(f: anytype, o: Alert) *node.Node {
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= alert_max);
    return alert_kit.overlay(f, o);
}

const stepper_kit = @import("stepper.zig");
pub const Stepper = stepper_kit.Options;
pub const StepperState = stepper_kit.State;

// The iOS stepper (see stepper.zig): minus and plus in one capsule, a held side repeating.
pub fn stepper(f: anytype, o: Stepper) *node.Node {
    std.debug.assert(f.time >= 0);
    std.debug.assert(o.can_dec or o.can_inc);
    return stepper_kit.view(f, o);
}

const segmented_kit = @import("segmented.zig");
pub const Segmented = segmented_kit.Options;
pub const Segment = segmented_kit.Segment;
pub const SegmentedState = segmented_kit.State;
pub const segmented_max = segmented_kit.MAX_SEGMENTS;

// The iOS segmented control (see segmented.zig): equal segments, a sliding thumb.
pub fn segmented(f: anytype, o: Segmented) *node.Node {
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.selected < o.items.len);
    return segmented_kit.view(f, o);
}

const banner_kit = @import("banner.zig");
pub const Banners = banner_kit.Options;
pub const BannerState = banner_kit.State;

// The iOS banner (see banner.zig): the newest toast slot as a glass card under the status
// bar; null when none is up. Takes the slots `toasts` takes.
pub fn banners(f: anytype, o: Banners) ?*node.Node {
    std.debug.assert(o.slots.len > 0);
    std.debug.assert(o.top >= 0);
    return banner_kit.view(f, o);
}

// How far a sheet's panel stands above the screen's bottom edge, as last drawn.
pub fn sheet_cover(st: *const SheetState) f32 {
    const c = sheet_kit.cover(st, sheet_metrics);
    std.debug.assert(c >= 0);
    std.debug.assert(!std.math.isNan(c));
    return c;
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
    return capsule_kit.view(fc.arena, fc.theme, .cupertino, oo);
}

const CHOICE: f32 = 22;
const CHOICE_CHECK: f32 = 14;

// The mark of a choosable card or row, as iOS pickers draw it: a filled accent circle holding
// a check when chosen, an empty gray ring when not. The card or row takes the tap.
pub fn choice(selected: bool, disabled: bool) *node.Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(t.primary.a > 0);
    std.debug.assert(CHOICE > CHOICE_CHECK);
    const fade = @import("../kit/theme_resolve.zig").fade;
    const a: f32 = if (disabled) @import("../kit/theme_resolve.zig").DISABLED_ALPHA else 1;
    const kit_nodes = @import("../kit_nodes.zig");
    const ink = fade(t.primary_foreground, a);
    const mark: []const *node.Node = if (selected)
        &.{kit_nodes.icon(fc.arena, .check, .{ .size = CHOICE_CHECK, .color = ink })}
    else
        &.{};
    return node.col(fc.arena, .{
        .width = CHOICE,
        .height = CHOICE,
        .shrink = 0,
        .radius = CHOICE / 2,
        .bg = if (selected) fade(t.primary, a) else null,
        .border = if (selected) null else fade(t.muted_foreground, 0.6 * a),
        .border_width = 1.5,
        .justify = .center,
        .cross = .center,
        .semantics = &.{
            .role = .radio,
            .flags = .{ .selected = selected, .disabled = disabled },
        },
    }, mark);
}
