// zigui.adaptive.segmented and zigui.adaptive.choice side by side on a light and a dark
// theme. On a desktop they draw the Material look; the iOS example's Kit tab shows the
// cupertino one.
const std = @import("std");
const zigui = @import("zigui");

const App = struct {
    period: usize = 1,
    plan: usize = 0,
    seg: [2]zigui.adaptive.SegmentedState = .{ .{}, .{} },
};

var state: App = .{};

pub fn main() !void {
    var app = try zigui.App.init(.{ .title = "Adaptive controls", .size = .{ 820, 520 } });
    defer app.deinit();
    try app.run(&state, .{ .body = render });
}

fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    const light = f.arena.create(zigui.Theme) catch @panic("oom");
    light.* = zigui.Theme.default_light();
    const dark = f.arena.create(zigui.Theme) catch @panic("oom");
    dark.* = zigui.Theme.default_dark();
    return zigui.row(.{ .grow = 1 }, &.{
        panel(f, app, light, 0),
        panel(f, app, dark, 1),
    });
}

fn panel(f: *zigui.Frame, app: *App, t: *const zigui.Theme, i: usize) *zigui.Node {
    const prev = zigui.use_theme(t);
    defer _ = zigui.use_theme(prev);
    const keep = f.theme;
    f.theme = t;
    defer f.theme = keep;
    return zigui.col(.{ .grow = 1, .basis = 0, .pad = .lg, .gap = .md, .bg = zigui.adaptive.list_background() }, &.{
        zigui.text("Choose a plan", .{ .size = 22, .weight = .semi_bold, .color = t.foreground }),
        zigui.adaptive.segmented(f, .{
            .state = &app.seg[i],
            .items = &.{ .{ .label = "Monthly" }, .{ .label = "Yearly, save 16%" } },
            .selected = app.period,
            .on_select = pick_period,
        }),
        card(f, "Solo", "For you, on all your devices", app.plan == 0, false, zigui.on(App, solo)),
        card(f, "Team 5", "For up to 5 people", app.plan == 1, false, zigui.on(App, team)),
        card(f, "Enterprise", "Not offered here", false, true, null),
    });
}

fn card(f: *zigui.Frame, name: []const u8, who: []const u8, on: bool, disabled: bool, click: ?zigui.ClickFn) *zigui.Node {
    const t = f.theme;
    return zigui.row(.{
        .pad = .{ .px = 16 },
        .gap = .{ .px = 14 },
        .cross = .center,
        .radius = 16,
        .bg = zigui.adaptive.raised_surface(),
        .border = if (on) t.primary else t.border,
        .border_width = if (on) 2 else 1,
        .on_click = click,
    }, &.{
        zigui.adaptive.choice(.{ .selected = on, .disabled = disabled }),
        zigui.col(.{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{
            zigui.text(name, .{ .size = 17, .weight = .semi_bold, .color = t.foreground }),
            zigui.text(who, .{ .size = 14, .color = t.muted_foreground }),
        }),
    });
}

fn pick_period(ctx: ?*anyopaque, index: usize) void {
    const app: *App = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(index < 2);
    app.period = index;
}

fn solo(app: *App) void {
    app.plan = 0;
}

fn team(app: *App) void {
    app.plan = 1;
}
