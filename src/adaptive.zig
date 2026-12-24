// Adaptive: one call that picks the design language at compile time, cupertino on iOS and
// material elsewhere (Flutter's .adaptive), so an app's screens carry no platform branches.

const std = @import("std");
const builtin = @import("builtin");
const frame_ctx = @import("frame_ctx.zig");
const node = @import("node.zig");
const semantics = @import("semantics.zig");
const cupertino = @import("cupertino/root.zig");
const material = @import("material/root.zig");

const is_cupertino = builtin.os.tag == .ios;

// A bar button at the page's top end: cupertino groups them in one glass capsule, material
// sets them as icon buttons at the app bar's end. rect_out: where a menu it opens anchors.
pub const BarAction = cupertino.NavBarAction;

pub const Bar = struct {
    title: []const u8,
    // A line under the title: cupertino draws it as iOS's navigationItem.subtitle, material as
    // M3 Expressive's small app bar subtitle.
    subtitle: []const u8 = "",
    large: bool = false, // cupertino's large title, collapsing with `scroll`; material has one
    scroll: ?*node.ScrollState = null,
    show_back: bool = false, // raises the back request handle_back pops, on either bar
    back_label: []const u8 = "", // the back button's name for a screen reader (else "Back")
    trailing: ?*node.Node = null, // a control at the bar's end, centered in its row
    actions: []const BarAction = &.{}, // bar buttons (at most 3), before `trailing` if both
    // The trailing control's width: with both set, the actions end this far (plus a gap)
    // before the bar's end, so the two stand side by side instead of on top of each other.
    trailing_width: f32 = 0,
    // 0..1: how far the bar has gone for a view that wants the room (a code editor typing over
    // a short window): material slides it up out of its band, cupertino drops it once gone.
    hidden: f32 = 0,
};

// Between the actions and a trailing control beside them: on iOS two separate glass items with
// a sliver of page between; material's 48dp slots carry their own spacing.
const CUPERTINO_SPLIT: f32 = 8;

// A page under its bar. Cupertino floats the bar over the body, which scrolls under it and
// starts its content at body_inset; material stacks the bar above the body.
pub fn page(f: anytype, bar: Bar, body: *node.Node) *node.Node {
    const fc = frame_ctx.get();
    const whole = page_nodes(f, bar, body);
    // A page is a screen: showing another one starts the screen reader over on it.
    return node.with_semantics(fc.arena, whole, &.{
        .screen = true,
        .key = semantics.key_of(bar.title),
        .key_derived = true,
    });
}

fn page_nodes(f: anytype, bar: Bar, body: *node.Node) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(bar.actions.len <= cupertino.nav_bar_max_actions);
    // Both at once: the actions need the trailing control's width to step aside for it.
    const both = bar.actions.len > 0 and bar.trailing != null;
    if (both) std.debug.assert(bar.trailing_width > 0);
    std.debug.assert(bar.trailing_width >= 0);
    if (comptime is_cupertino) {
        const nav = cupertino.nav_bar(bar.title, .{
            .subtitle = bar.subtitle,
            .style = if (bar.large) .large else .inline_,
            .scroll = bar.scroll,
            .show_back = bar.show_back,
            .actions = bar.actions,
            .end_room = if (both) bar.trailing_width + CUPERTINO_SPLIT else 0,
            .back_label = bar.back_label,
        });
        if (bar.hidden >= 1) return body;
        const end = bar.trailing orelse return node.layers(fc.arena, &.{ body, nav });
        const top: f32 = f.body.origin.y;
        std.debug.assert(top >= 0);
        const row = trailing_row(top, cupertino.nav_row_height, cupertino_edge, end);
        // In the bar, so read with it: after the bar's own buttons, before the page.
        const end_row = node.with_semantics(fc.arena, row, &.{ .order_first = true });
        return node.layers(fc.arena, &.{ body, nav, end_row });
    }
    const app_bar = material.app_bar(bar.title, .{
        .show_back = bar.show_back,
        .subtitle = bar.subtitle,
        .actions = material_actions(fc.arena, bar.actions, fc.state),
        .end_room = if (both) bar.trailing_width + material_edge else 0,
        .back_label = bar.back_label,
    });
    const head = if (bar.trailing) |end| node.layers(fc.arena, &.{
        app_bar,
        trailing_row(0, material.app_bar_height - 1, material_edge, end),
    }) else app_bar;
    // A hidden bar slides up out of its own band as the band closes.
    const hidden = std.math.clamp(bar.hidden, 0, 1);
    return node.col(fc.arena, .{ .grow = 1 }, &.{
        node.col(fc.arena, .{
            .height = material.app_bar_height * (1 - hidden),
            .shrink = 0,
            .clip = hidden > 0,
            .justify = .flex_end,
        }, &.{node.col(fc.arena, .{ .height = material.app_bar_height, .shrink = 0 }, &.{head})}),
        node.col(fc.arena, .{ .grow = 1 }, &.{body}),
    });
}

fn material_actions(
    a: std.mem.Allocator,
    src: []const BarAction,
    state: ?*anyopaque,
) []const material.AppBarAction {
    std.debug.assert(src.len <= cupertino.nav_bar_max_actions);
    if (src.len > 0) std.debug.assert(state != null); // the run state every bar defaults to
    const out = a.alloc(material.AppBarAction, src.len) catch return &.{};
    for (src, out) |s, *d| d.* = .{
        .icon = s.icon,
        .on_click = s.on_click,
        .ctx = s.ctx orelse state, // as cupertino's bar defaults it
        .rect_out = s.rect_out,
        .label = s.label,
    };
    return out;
}

// The room a body leaves at its top for its bar, from the frame's top: the safe area plus
// the floating cupertino bar; 0 under material's stacked one, which takes its own space.
pub fn body_inset(f: anytype, large: bool) f32 {
    if (comptime !is_cupertino) return 0;
    const top: f32 = f.body.origin.y;
    std.debug.assert(top >= 0);
    return top + cupertino.nav_bar_inset(if (large) .large else .inline_, false);
}

// A trailing control's gap to the screen edge: iOS's 16pt glass-button inset; material's
// controls carry their own 48dp touch box, so the bar adds less.
const cupertino_edge: f32 = 16;
const material_edge: f32 = 8;

// A row of `height` at `top`, its control at the end, `edge` in from the screen edge.
fn trailing_row(top: f32, height: f32, edge: f32, control: *node.Node) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(height > 0);
    std.debug.assert(top >= 0);
    std.debug.assert(edge >= 0);
    return node.col(fc.arena, .{}, &.{
        node.col(fc.arena, .{ .height = top, .shrink = 0 }, &.{}),
        node.row(fc.arena, .{ .height = height, .cross = .center, .justify = .flex_end }, &.{
            control,
            node.col(fc.arena, .{ .width = edge, .shrink = 0 }, &.{}),
        }),
    });
}

pub const ListSection = struct {
    header: ?[]const u8 = null,
    first: bool = false, // the page's first section
    // A first section whose space above it the caller sets (it sits under the caller's own
    // padded controls): material then adds none, as cupertino never does.
    flush: bool = false,
    // cupertino: where the dividers start from the card's left edge, at the label. Null
    // keeps the icon rows' 60; rows with no icon pass 20, a custom leading view its own.
    divider_inset: ?f32 = null,
    // The section sits on a screen's plain background instead of list_background() (a form
    // under the screen's own controls): its card is raised_surface(), so it still reads.
    raised: bool = false,
};

// The interactive switch's state (cupertino's; material keeps none, its row takes the tap).
pub const SwitchState = @import("cupertino/switch.zig").State;

pub const ListTile = struct {
    title: []const u8,
    subtitle: []const u8 = "", // a second line on either platform
    summary: []const u8 = "", // material only: Android Settings explains a row under its title
    icon: ?@import("icon.zig").Icon = null, // cupertino: a colored tile; material: a tinted glyph
    icon_color: @import("color.zig").Rgba = .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 },
    leading: ?*node.Node = null,
    value: []const u8 = "",
    trailing: ?*node.Node = null,
    navigates: bool = false, // opens a detail screen: cupertino adds the chevron
    // A row that is a setting: set switch_state (kept across frames) and switch_on; on_click
    // flips the value. cupertino: an interactive switch takes the taps and the row is inert,
    // as in Settings; material: the whole row toggles and the switch only shows the value.
    switch_state: ?*SwitchState = null,
    switch_on: bool = false,
    // cupertino: 0..1, the row stays selected while the page it opened covers it (pass
    // NavStack.above's `shown` for this row's page). Material rows ignore it.
    highlight: f32 = 0,
    on_click: ?@import("callbacks.zig").ClickFn = null,
    on_long_press: ?@import("callbacks.zig").ClickFn = null, // the row's context menu
    rect_out: ?*[4]f32 = null, // the row's frame, where that menu anchors
    // The record this row stands for (its id), for screen readers: an action held on the row
    // keeps its target when rows are inserted. 0: keyed by the title.
    key: u64 = 0,
    ctx: ?*anyopaque = null,
};

const NOTE_SIDE: f32 = if (is_cupertino) 36 else 32; // the rows' label start
const NOTE_TOP: f32 = 8;
const NOTE_SIZE: f32 = 13;

// A line or two under a section (what it does, why a row is off), at the rows' label start
// and in the platform's font as the rows are: not the app's own font, as `zigui.text` gives.
pub fn section_note(text: []const u8) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(text.len > 0);
    std.debug.assert(fc.theme.muted_foreground.a > 0);
    const words = node.text(fc.arena, text, .{ .size = NOTE_SIZE, .color = fc.theme.muted_foreground });
    return node.col(fc.arena, .{ .pad = .{ .px = 0 } }, &.{
        node.col(fc.arena, .{ .height = NOTE_TOP, .shrink = 0 }, &.{}),
        node.row(fc.arena, .{}, &.{
            node.col(fc.arena, .{ .width = NOTE_SIDE, .shrink = 0 }, &.{}),
            node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{words}),
            node.col(fc.arena, .{ .width = NOTE_SIDE, .shrink = 0 }, &.{}),
        }),
    });
}

test "a section note keeps the platform's font, not the app's" {
    const t = @import("testing.zig");
    var l = t.Layout.init(std.testing.allocator, 400, 200);
    defer l.deinit();
    var theme = @import("window/types.zig").Theme.default_dark();
    theme.font_family = "AppFont";
    l.begin(null);
    frame_ctx.get().theme = &theme;
    const n = section_note("Use your account.");
    const words = n.children[1].children[1].children[0];
    try std.testing.expectEqualStrings("", words.ext().font_family);
}

// A settings-style section: cupertino's inset-grouped card, material's labeled card.
pub fn list_section(o: ListSection, tiles: []const *node.Node) *node.Node {
    std.debug.assert(tiles.len > 0);
    std.debug.assert(o.header == null or o.header.?.len > 0);
    if (comptime is_cupertino) {
        var c: cupertino.ListSection = .{
            .header = o.header,
            .first = o.first,
            .raised = o.raised,
        };
        if (o.divider_inset) |d| c.divider_inset = d;
        return cupertino.list_section(c, tiles);
    }
    const m: material.ListSection = .{
        .header = o.header,
        .first = o.first,
        .flush = o.flush,
        .raised = o.raised,
    };
    return material.list_section(m, tiles);
}

// The fill of a raised section's card, for a surface of the app's own beside one (a picker
// card on the same plain background).
pub fn raised_surface() @import("color.zig").Rgba {
    const fc = frame_ctx.get();
    const c = if (comptime is_cupertino)
        @import("cupertino/list.zig").raised_color(fc.theme)
    else
        @import("material/list.zig").raised_color(fc.theme);
    std.debug.assert(c.a >= 0);
    std.debug.assert(c.a <= 1);
    return c;
}

pub fn list_tile(o: ListTile) *node.Node {
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null);
    std.debug.assert(o.switch_state == null or o.trailing == null); // the switch is the trailing
    if (comptime is_cupertino) return cupertino.list_tile(.{
        .title = o.title,
        .subtitle = o.subtitle,
        .icon = o.icon,
        .icon_color = o.icon_color,
        .leading = o.leading,
        .value = o.value,
        .trailing = o.trailing,
        .chevron = o.navigates,
        .highlight = o.highlight,
        .switch_state = o.switch_state,
        .switch_on = o.switch_on,
        .on_click = o.on_click,
        .on_long_press = o.on_long_press,
        .rect_out = o.rect_out,
        .key = o.key,
        .ctx = o.ctx,
    });
    const shown = if (o.switch_state != null) material.toggle(o.switch_on) else o.trailing;
    return material.list_tile(.{
        .title = o.title,
        .subtitle = if (o.subtitle.len > 0) o.subtitle else o.summary,
        .icon = o.icon,
        .icon_color = o.icon_color,
        .leading = o.leading,
        .value = o.value,
        .trailing = shown,
        .on_click = o.on_click,
        .on_long_press = o.on_long_press,
        .rect_out = o.rect_out,
        .key = o.key,
        .ctx = o.ctx,
    });
}

pub fn list_background() @import("color.zig").Rgba {
    const c = if (comptime is_cupertino)
        cupertino.list_background()
    else
        material.list_background();
    std.debug.assert(c.a >= 0);
    std.debug.assert(c.a <= 1);
    return c;
}

pub const Button = cupertino.Button;
pub const ButtonStyle = cupertino.ButtonStyle;
pub const ButtonSize = cupertino.ButtonSize;

// The platform's button: iOS 26's capsule (filled, gray, plain, destructive) or Material 3's
// full-radius filled, tonal and text buttons, from the same options.
pub fn button(o: Button) *node.Node {
    std.debug.assert(o.label.len > 0);
    std.debug.assert(o.on_click != null or o.disabled or o.ctx == null);
    if (comptime is_cupertino) return cupertino.button(o);
    return material.button(o);
}

// The platform switch, visual only: put it in a tile's `trailing`.
pub fn toggle(on: bool) *node.Node {
    const n = if (comptime is_cupertino) cupertino.toggle(on) else material.toggle(on);
    std.debug.assert(n.kind == .box);
    std.debug.assert(n.children.len == 1); // the thumb
    return n;
}

const tab_kit = @import("kit/floating_tab_bar.zig");
pub const TabBar = tab_kit.Options;
pub const TabBarItem = tab_kit.Item;
pub const TabBarState = tab_kit.State;

// The platform's tab bar, as a full-size layer for `layers`: the floating capsule on iOS,
// which floats in the home-indicator band, so the layer runs to the screen's bottom edge;
// the M3 navigation bar elsewhere, which runs the body to the bottom edge itself.
pub fn tab_bar(f: anytype, o: TabBar) *node.Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.active < o.items.len);
    if (comptime is_cupertino) return cupertino.tab_bar(f, o);
    return material.tab_bar(f, o);
}

// True where the tab bar is docked full width to the bottom edge (Material) rather than
// floating over the content (cupertino): a layout puts its panes above a docked bar.
pub const tab_bar_docked = !is_cupertino;

pub const tab_bar_geometry = if (is_cupertino)
    cupertino.tab_bar_geometry
else
    material.tab_bar_geometry;

pub fn tab_bar_clearance() f32 {
    const c = if (comptime is_cupertino)
        cupertino.tab_bar_clearance()
    else
        material.tab_bar_clearance();
    std.debug.assert(c > 0);
    std.debug.assert(c < 200);
    return c;
}

const sheet_kit = @import("kit/bottom_sheet.zig");
pub const Sheet = sheet_kit.Options;
pub const SheetState = sheet_kit.State;

// The platform's modal bottom sheet, as a full-size layer for `layers`. Reset its state
// (`.{}`) each time it opens; it rises on its first frame.
pub fn sheet(f: anytype, o: Sheet) *node.Node {
    std.debug.assert(o.state.t >= 0);
    std.debug.assert(o.state.t <= 1);
    if (comptime is_cupertino) return cupertino.sheet(f, o);
    return material.sheet(f, o);
}

// The tallest content a sheet holds on this screen; taller content should scroll.
pub fn sheet_room(f: anytype) f32 {
    const h = if (comptime is_cupertino) cupertino.sheet_room(f) else material.sheet_room(f);
    std.debug.assert(h > 0);
    std.debug.assert(h <= @max(f.size.height, 1));
    return h;
}

// How wide a sheet's panel is on this screen, for content laid out to its width.
pub fn sheet_width(f: anytype) f32 {
    const w = if (comptime is_cupertino) cupertino.sheet_width(f) else material.sheet_width(f);
    std.debug.assert(w >= 0);
    std.debug.assert(w <= @max(f.size.width, 0));
    return w;
}

// Starts a sheet's close; its `on_dismiss` runs once it is gone. Act on a row's tap there.
pub const sheet_dismiss = sheet_kit.dismiss;

// How far a sheet's panel stands above the screen's bottom edge, as last drawn: a tab bar in
// that band is behind the panel and can stop drawing.
pub fn sheet_cover(st: *const SheetState) f32 {
    const c = if (comptime is_cupertino) cupertino.sheet_cover(st) else material.sheet_cover(st);
    std.debug.assert(c >= 0);
    std.debug.assert(!std.math.isNan(c));
    return c;
}

pub const Alert = cupertino.Alert;
pub const AlertAction = cupertino.AlertAction;
pub const AlertField = cupertino.AlertField;

// The platform's alert as a full-size layer for `layers`: the iOS alert, or Android's alert
// dialog, from the same options (title, message, actions, an optional text field).
pub fn alert(f: anytype, o: Alert) *node.Node {
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.title.len > 0);
    if (comptime is_cupertino) return cupertino.alert(f, o);
    return material.alert(f, o);
}

pub const Segmented = cupertino.Segmented;
pub const Segment = cupertino.Segment;
pub const SegmentedState = cupertino.SegmentedState;
pub const segmented_max = cupertino.segmented_max;

// The platform's single-select segments: the iOS segmented control (a sliding thumb) or the
// Material 3 segmented button (an outlined pill, the chosen segment filled and checked).
pub fn segmented(f: anytype, o: Segmented) *node.Node {
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.selected < o.items.len);
    if (comptime is_cupertino) return cupertino.segmented(f, o);
    return material.segmented_button(o);
}

pub const Choice = struct {
    selected: bool,
    disabled: bool = false,
};

// The mark that shows whether a card or row among several is the chosen one: iOS's filled
// checkmark circle (an empty ring when not), or the Material 3 radio button. Visual only;
// the card or row takes the tap.
pub fn choice(o: Choice) *node.Node {
    const n = if (comptime is_cupertino)
        cupertino.choice(o.selected, o.disabled)
    else
        material.radio(o.selected, o.disabled);
    std.debug.assert(n.kind == .box);
    std.debug.assert(n.radius > 0);
    return n;
}
