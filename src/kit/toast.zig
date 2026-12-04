const std = @import("std");
const types = @import("../window/types.zig");
const color = @import("../color.zig");
const builder = @import("../render/builder.zig");
const RenderError = builder.RenderError;
const label = @import("../render/label.zig");
const icon = @import("../render/icon.zig");
const primitives = @import("../primitives.zig");
const tr = @import("theme_resolve.zig");

pub const RenderBuilder = builder.RenderBuilder;
pub const Theme = types.Theme;
pub const Quad = primitives.Quad;
pub const Rgba = color.Rgba;
pub const SizeF = @import("../geometry.zig").SizeF;
pub const SizeProposal = @import("../geometry.zig").SizeProposal;

pub const ToastVariant = enum { default, success, destructive };

pub const ToastOptions = struct {
    title: []const u8,
    description: []const u8 = "",
    variant: ToastVariant = .default,
    icon: ?icon.Icon = null,
    theme: *const Theme,
    opacity: f32 = 1, // for the shell's enter/exit fade
    // A text button at the right edge (e.g. "Undo"); the shell owns its hitbox, at action_rect.
    action: []const u8 = "",
};

// Where render drew the action label's tap area, window-absolute [x, y, w, h]; zero without one.
pub var action_rect: [4]f32 = .{ 0, 0, 0, 0 };
const ACTION_PAD: f32 = 12; // the action's tap area reaches this far past its ink on each side

pub const HEIGHT_PLAIN: f32 = 44;
pub const HEIGHT_DESC: f32 = 62;
// A title too long for one line wraps onto a second, in the description's height.
pub const HEIGHT_WRAP: f32 = 62;
comptime {
    std.debug.assert(HEIGHT_WRAP <= HEIGHT_DESC); // the tallest a toast gets is a description's
}

const PAD: f32 = 14;
const ICON_COL: f32 = 26; // icon box + gap before the text
const DESC_GAP: f32 = 4;
const LINE_GAP: f32 = 2;
const ICON_PT: f32 = 16;
const ELEVATION: f32 = 0.05;

fn title_style(theme: *const Theme, op: f32) label.Style {
    std.debug.assert(op >= 0);
    std.debug.assert(op <= 1);
    const ink = tr.fade(theme.popover_foreground, op);
    return .{ .font_size = theme.font_size, .weight = .semi_bold, .color = ink };
}

fn action_style(theme: *const Theme, op: f32) label.Style {
    std.debug.assert(op >= 0);
    std.debug.assert(op <= 1);
    const ink = tr.fade(theme.primary, op);
    return .{ .font_size = theme.font_size, .weight = .semi_bold, .color = ink };
}

// The text's room in a toast `w` wide: the left edge past the icon, the right edge short of
// the action, and where an overlong title breaks onto its second line.
const Layout = struct { tx: f32, right: f32, brk: ?usize, h: f32 };

fn layout(b: *RenderBuilder, x: f32, w: f32, opts: ToastOptions) Layout {
    std.debug.assert(w > 0);
    const tx = x + PAD + (if (opts.icon != null) ICON_COL else 0);
    var right = x + w - PAD;
    if (opts.action.len > 0) {
        const aw = label.measure(b, opts.action, action_style(opts.theme, 1)).width;
        right -= aw + ACTION_PAD;
    }
    const has_desc = opts.description.len > 0;
    const sty = title_style(opts.theme, 1);
    const brk = if (has_desc) null else wrap_at(b, opts.title, right - tx, sty);
    const h: f32 = if (has_desc) HEIGHT_DESC else if (brk != null) HEIGHT_WRAP else HEIGHT_PLAIN;
    std.debug.assert(h >= HEIGHT_PLAIN);
    return .{ .tx = tx, .right = right, .brk = brk, .h = h };
}

// The space after the last word that still fits `max_w`, for a title wider than that; null
// when it fits as is, or its first word alone does not (it then ellipsizes on one line). A
// space with no word before it or none after leaves a line blank, so it is never the break.
fn wrap_at(b: *RenderBuilder, text: []const u8, max_w: f32, sty: label.Style) ?usize {
    if (max_w <= 0 or label.measure(b, text, sty).width <= max_w) return null;
    const last_word = std.mem.trimEnd(u8, text, " ").len;
    var best: ?usize = null;
    var from: usize = 0;
    var guard: u32 = 0;
    while (std.mem.indexOfScalarPos(u8, text, from, ' ')) |sp| : (from = sp + 1) {
        guard += 1;
        std.debug.assert(guard <= text.len); // one step per space
        if (sp >= last_word) break;
        if (label.measure(b, text[0..sp], sty).width > max_w) break;
        if (std.mem.trim(u8, text[0..sp], " ").len > 0) best = sp;
    }
    std.debug.assert(best == null or best.? < text.len);
    return best;
}

// The height a toast `w` wide takes with these options: one line, two, or a description.
pub fn height(b: *RenderBuilder, w: f32, opts: ToastOptions) f32 {
    std.debug.assert(w > 0);
    const h = layout(b, 0, w, opts).h;
    std.debug.assert(h <= HEIGHT_DESC);
    return h;
}

pub fn measure(b: *RenderBuilder, proposal: SizeProposal, opts: ToastOptions) SizeF {
    const w = proposal.width orelse 0;
    std.debug.assert(w >= 0);
    const bare: f32 = if (opts.description.len > 0) HEIGHT_DESC else HEIGHT_PLAIN;
    const h: f32 = if (w > 0) height(b, w, opts) else bare;
    std.debug.assert(h >= HEIGHT_PLAIN);
    return SizeF.init(w, h);
}

// Shell owns placement, stacking, and enter/exit timing; opacity drives the fade.
pub fn render(b: *RenderBuilder, x: f32, y: f32, w: f32, opts: ToastOptions) RenderError!SizeF {
    std.debug.assert(w > 0);
    const theme = opts.theme;
    const op = opts.opacity;
    const lay = layout(b, x, w, opts);
    const h = lay.h;
    std.debug.assert(op >= 0);

    var card = Quad.init(x, y, w, h);
    _ = card.set_background(tr.fade(tr.elevate(theme, ELEVATION), op))
        .set_corner_radius(theme.radius)
        .set_border_color(tr.fade(theme.border, op))
        .set_border_width(1);
    try b.append_quad(card);

    const title_sty = title_style(theme, op);
    const desc_sty = label.Style{
        .font_size = theme.font_size - 1,
        .weight = .normal,
        .color = tr.fade(theme.muted_foreground, op),
    };
    const tm = label.measure(b, opts.title, title_sty);
    const title_h = tm.ascent + tm.descent;
    const below_h: f32 = if (opts.description.len > 0) blk: {
        const dm = label.measure(b, opts.description, desc_sty);
        break :blk DESC_GAP + dm.ascent + dm.descent;
    } else if (lay.brk != null) LINE_GAP + title_h else 0;
    const block_top = y + (h - title_h - below_h) / 2;
    // Icon and action center on the first line, not the block, so the glyph and its label
    // share one optical mid-line.
    const title_cy = block_top + title_h / 2;
    try draw_edges(b, x, y, w, h, title_cy, opts);

    const max_w = lay.right - lay.tx;
    const line1 = if (lay.brk) |k| opts.title[0..k] else opts.title;
    _ = try label.render_clamped(b, lay.tx, block_top, line1, max_w, title_sty);
    if (lay.brk) |k| {
        const y2 = block_top + title_h + LINE_GAP;
        const rest = std.mem.trimStart(u8, opts.title[k + 1 ..], " ");
        _ = try label.render_clamped(b, lay.tx, y2, rest, max_w, title_sty);
    } else if (opts.description.len > 0) {
        const y2 = block_top + title_h + DESC_GAP;
        _ = try label.render_clamped(b, lay.tx, y2, opts.description, max_w, desc_sty);
    }
    return SizeF.init(w, h);
}

// The variant's icon at the left and the action's label at the right, on the first line.
fn draw_edges(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    cy: f32,
    opts: ToastOptions,
) RenderError!void {
    std.debug.assert(h >= HEIGHT_PLAIN);
    std.debug.assert(cy > y);
    const theme = opts.theme;
    const op = opts.opacity;
    const accent = switch (opts.variant) {
        .default => theme.foreground,
        .success => theme.success,
        .destructive => theme.destructive,
    };
    if (opts.icon) |ic| _ = try icon.render_icon_centered_y(b, x + PAD, cy, 0, ic, .{
        .point_size = ICON_PT,
        .color = tr.fade(accent, op),
    });
    action_rect = .{ 0, 0, 0, 0 };
    if (opts.action.len == 0) return;
    const act_sty = action_style(theme, op);
    const am = label.measure(b, opts.action, act_sty);
    const ax = x + w - PAD - am.width;
    _ = try label.render(b, ax, cy - (am.ascent + am.descent) / 2, opts.action, act_sty);
    action_rect = .{ ax - ACTION_PAD, y, am.width + ACTION_PAD + PAD, h };
}
