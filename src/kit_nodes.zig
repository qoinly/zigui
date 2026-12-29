// Kit components as Node-tree builders: each returns a *Node leaf carrying a
// measure + draw adapter and an arena-stored Options payload. The
// @ptrCast(@alignCast(ctx)) back to the real Spec type lives only in these
// adapters - the single bridge between the type-erased leaf and the typed kit
// render.

const std = @import("std");
const field_hint = @import("field_hint.zig");
const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;
const node = @import("node.zig");
const semantics = @import("semantics.zig");
const kit = @import("kit/root.zig");
const types = @import("window/types.zig");
const geometry = @import("geometry.zig");
const builder = @import("render/builder.zig");
const button_kit = @import("kit/button.zig");
const badge_kit = @import("kit/badge.zig");
const avatar_kit = @import("kit/avatar.zig");
const checkbox_kit = @import("kit/checkbox.zig");
const radio_kit = @import("kit/radio.zig");
const switch_kit = @import("kit/switch.zig");
const kbd_kit = @import("kit/kbd.zig");
const code_input_kit = @import("kit/code_input.zig");
const toggle_button_kit = @import("kit/toggle_button.zig");
const separator_kit = @import("kit/separator.zig");
const skeleton_kit = @import("kit/skeleton.zig");
const progress_kit = @import("kit/progress.zig");
const spinner_kit = @import("kit/spinner.zig");
const input_kit = @import("kit/input.zig");
const editable_kit = @import("kit/editable.zig");
const textarea_kit = @import("kit/textarea.zig");
const alert_kit = @import("kit/alert.zig");
const tabs_kit = @import("kit/tabs.zig");
const bottom_bar_kit = @import("kit/bottom_bar.zig");
const toggle_group_kit = @import("kit/toggle_group.zig");
const slider_kit = @import("kit/slider.zig");
const select_kit = @import("kit/select.zig");
const chart_kit = @import("kit/chart.zig");
const dialog_kit = @import("kit/dialog.zig");
const sidebar_kit = @import("kit/sidebar.zig");
const tabbar_kit = @import("kit/tabbar.zig");
const menu_kit = @import("kit/menu.zig");
const resizable_kit = @import("kit/resizable.zig");
const toast_kit = @import("kit/toast.zig");
const tooltip_kit = @import("kit/tooltip.zig");
const navigator_kit = @import("kit/navigator.zig");
const popover_kit = @import("kit/popover.zig");
const sheet_kit = @import("kit/sheet.zig");
const label_render = @import("render/label.zig");
const icon_render = @import("render/icon.zig");
const color = @import("color.zig");
const callbacks = @import("callbacks.zig");
const custom_paint = @import("window/paint.zig");
const custom_shell = @import("custom_shell.zig");
const field_size = @import("field_size.zig");
const text_words = @import("text_words.zig");
const theme_resolve = @import("kit/theme_resolve.zig");
const primitives = @import("primitives.zig");
const frame_mod = @import("frame.zig");
const image_mod = @import("image_source.zig");
const frame_ctx = @import("frame_ctx.zig");

const Node = node.Node;
const Theme = types.Theme;
const Variant = types.Variant;
const Size = types.Size;
const Rgba = color.Rgba;
const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const SizeF = geometry.SizeF;
const BoundsF = geometry.BoundsF;
const A = std.mem.Allocator;

pub const Btn = struct {
    variant: Variant = .default,
    size: Size = .default,
    disabled: bool = false,
    icon: ?icon_render.Icon = null,
    loading: bool = false,
    // spin_phase is caller-owned rotation in cycles; advance it each frame to animate.
    spin_phase: f32 = 0,
    // Wire all three to make the button live: paint enables hover + the click
    // hitbox, on_click fires on release, ctx is handed back to it.
    paint: ?*custom_paint.PaintContext = null,
    on_click: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
    // Laid-out box rect, only known post-layout; lets a caller anchor an overlay
    // (popover, menu, tooltip) to the trigger.
    rect_out: ?*[4]f32 = null,
    // Take the width the parent gives instead of the label's width, so the button
    // stretches across a column or fills a grow cell. The label stays centered.
    fill: bool = false,
    // What a screen reader says for an icon-only button (drawn with no text); never drawn.
    // Empty uses the text, then the icon's name.
    a11y_label: []const u8 = "",
};

const ButtonSpec = struct {
    theme: *const Theme,
    text: []const u8,
    o: Btn,
    fn opts(self: *const ButtonSpec) button_kit.ButtonOptions {
        return .{
            .variant = self.o.variant,
            .size = self.o.size,
            .disabled = self.o.disabled,
            .icon = self.o.icon,
            .loading = self.o.loading,
            .spin_phase = self.o.spin_phase,
            .paint = self.o.paint,
            .on_click = self.o.on_click,
            .ctx = self.o.ctx,
            .theme = self.theme,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *ButtonSpec = @ptrCast(@alignCast(ctx));
        const m = button_kit.measure(b, .{}, self.text, self.opts());
        // A measured 0 leaves the width auto, so layout stretches or grows it.
        return if (self.o.fill) SizeF.init(0, m.height) else m;
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ButtonSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        if (r.size.width <= 0) return; // button_kit.render hard-asserts w>0; no-op unsized parent
        _ = try button_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.text, self.opts());
        if (self.o.rect_out) |ro| {
            ro.* = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
        }
    }
};

pub fn button(a: A, theme: *const Theme, text: []const u8, o: Btn) *Node {
    const spec = a.create(ButtonSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .text = text, .o = o };
    const n = node.leaf(a, ButtonSpec.measure, ButtonSpec.draw, spec);
    return node.with_semantics(a, n, &.{
        .role = .button,
        .label = if (text.len > 0) text else o.a11y_label,
        .key = semantics.key_of(if (text.len > 0) text else o.a11y_label),
        .key_derived = true,
        .fallback = if (o.icon) |ic| @tagName(ic) else "",
        // Without paint the button takes no taps; loading, it ignores them.
        .flags = .{ .disabled = o.disabled or o.paint == null, .busy = o.loading },
        .actions = .{ .activate = if (o.loading) null else o.on_click, .ctx = o.ctx },
    });
}

const BadgeSpec = struct {
    theme: *const Theme,
    text: []const u8,
    variant: Variant,
    fn opts(self: *const BadgeSpec) badge_kit.BadgeOptions {
        return .{ .variant = self.variant, .theme = self.theme };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *BadgeSpec = @ptrCast(@alignCast(ctx));
        return badge_kit.measure(b, .{}, self.text, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *BadgeSpec = @ptrCast(@alignCast(ctx));
        _ = try badge_kit.render(b, r.origin.x, r.origin.y, self.text, self.opts());
    }
};

pub fn badge(a: A, theme: *const Theme, text: []const u8, variant: Variant) *Node {
    const spec = a.create(BadgeSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .text = text, .variant = variant };
    const n = node.leaf_pure(a, BadgeSpec.measure, BadgeSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .text, .label = text });
}

const AvatarSpec = struct {
    theme: *const Theme,
    initials: []const u8,
    size: f32,
    fn opts(self: *const AvatarSpec) avatar_kit.AvatarOptions {
        return .{ .initials = self.initials, .theme = self.theme, .size = self.size };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *AvatarSpec = @ptrCast(@alignCast(ctx));
        return avatar_kit.measure(b, .{}, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *AvatarSpec = @ptrCast(@alignCast(ctx));
        _ = try avatar_kit.render(b, r.origin.x, r.origin.y, self.opts());
    }
};

pub fn avatar(a: A, theme: *const Theme, initials: []const u8, size: f32) *Node {
    const spec = a.create(AvatarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .initials = initials, .size = size };
    const n = node.leaf_pure(a, AvatarSpec.measure, AvatarSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .image, .label = initials });
}

// Shared wiring for the simple toggle/select leaves (checkbox, switch, radio):
// paint enables the hitbox + hover, on_change fires the gesture, ctx is handed
// straight back to it.
pub const Wire = struct {
    paint: ?*custom_paint.PaintContext = null,
    on_change: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
    // What a screen reader says for a control drawn with no label of its own (its label sits
    // beside it in the row); never drawn. Empty uses the drawn label.
    a11y_label: []const u8 = "",
};

const CheckboxSpec = struct {
    theme: *const Theme,
    checked: bool,
    label: []const u8,
    w: Wire,
    fn opts(self: *const CheckboxSpec) checkbox_kit.CheckboxOptions {
        return .{
            .checked = self.checked,
            .label = self.label,
            .theme = self.theme,
            .paint = self.w.paint,
            .on_toggle = self.w.on_change,
            .ctx = self.w.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *CheckboxSpec = @ptrCast(@alignCast(ctx));
        return checkbox_kit.measure(b, .{}, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *CheckboxSpec = @ptrCast(@alignCast(ctx));
        _ = try checkbox_kit.render(b, r.origin.x, r.origin.y, self.opts());
    }
};

pub fn checkbox(a: A, theme: *const Theme, checked: bool, label: []const u8, w: Wire) *Node {
    const spec = a.create(CheckboxSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .checked = checked, .label = label, .w = w };
    const n = node.leaf(a, CheckboxSpec.measure, CheckboxSpec.draw, spec);
    return node.with_semantics(a, n, &mark_semantics(.checkbox, checked, label, w));
}

const RadioSpec = struct {
    theme: *const Theme,
    selected: bool,
    label: []const u8,
    w: Wire,
    fn opts(self: *const RadioSpec) radio_kit.RadioOptions {
        return .{
            .selected = self.selected,
            .label = self.label,
            .theme = self.theme,
            .paint = self.w.paint,
            .on_select = self.w.on_change,
            .ctx = self.w.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *RadioSpec = @ptrCast(@alignCast(ctx));
        return radio_kit.measure(b, .{}, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *RadioSpec = @ptrCast(@alignCast(ctx));
        _ = try radio_kit.render(b, r.origin.x, r.origin.y, self.opts());
    }
};

pub fn radio(a: A, theme: *const Theme, selected: bool, label: []const u8, w: Wire) *Node {
    const spec = a.create(RadioSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .selected = selected, .label = label, .w = w };
    const n = node.leaf(a, RadioSpec.measure, RadioSpec.draw, spec);
    var sem = mark_semantics(.radio, selected, label, w);
    sem.flags.selected = selected;
    return node.with_semantics(a, n, &sem);
}

// Switch, exposed as `toggle` because switch is a keyword.
const ToggleSpec = struct {
    theme: *const Theme,
    on: bool,
    label: []const u8,
    w: Wire,
    fn opts(self: *const ToggleSpec) switch_kit.SwitchOptions {
        return .{
            .on = self.on,
            .label = self.label,
            .theme = self.theme,
            .paint = self.w.paint,
            .on_toggle = self.w.on_change,
            .ctx = self.w.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *ToggleSpec = @ptrCast(@alignCast(ctx));
        return switch_kit.measure(b, .{}, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ToggleSpec = @ptrCast(@alignCast(ctx));
        _ = try switch_kit.render(b, r.origin.x, r.origin.y, self.opts());
    }
};

pub fn toggle(a: A, theme: *const Theme, on: bool, label: []const u8, w: Wire) *Node {
    const spec = a.create(ToggleSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .on = on, .label = label, .w = w };
    const n = node.leaf(a, ToggleSpec.measure, ToggleSpec.draw, spec);
    return node.with_semantics(a, n, &mark_semantics(.switch_, on, label, w));
}

// A checkbox, radio or switch leaf: its label, its state, and its change as the activation.
// Without paint the leaf takes no taps, so it is read but does not act.
fn mark_semantics(role: semantics.Role, on: bool, label: []const u8, w: Wire) semantics.Semantics {
    std.debug.assert(role == .checkbox or role == .radio or role == .switch_);
    std.debug.assert(label.len <= semantics.label_bytes_max * 64);
    const live = w.paint != null;
    const said = if (w.a11y_label.len > 0) w.a11y_label else label;
    return .{
        .role = role,
        .label = said,
        .key = semantics.key_of(said),
        .key_derived = true,
        .flags = .{ .checked = if (on) .on else .off, .disabled = !live },
        .actions = .{ .activate = if (live) w.on_change else null, .ctx = w.ctx },
    };
}

// keys borrowed by ptr+len; the literal must outlive the frame (string literals
// are static, so a `&.{"\u{2318}", "K"}` call-site is safe).
const KbdSpec = struct {
    theme: *const Theme,
    keys: []const []const u8,
    fn opts(self: *const KbdSpec) kbd_kit.KbdOptions {
        return .{ .theme = self.theme };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *KbdSpec = @ptrCast(@alignCast(ctx));
        return kbd_kit.measure(b, .{}, self.keys, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *KbdSpec = @ptrCast(@alignCast(ctx));
        _ = try kbd_kit.render(b, r.origin.x, r.origin.y, self.keys, self.opts());
    }
};

pub fn kbd(a: A, theme: *const Theme, keys: []const []const u8) *Node {
    const spec = a.create(KbdSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .keys = keys };
    return node.leaf_pure(a, KbdSpec.measure, KbdSpec.draw, spec);
}

pub const ToggleBtn = struct {
    on: bool = false,
    variant: toggle_button_kit.ToggleVariant = .default,
    size: Size = .default,
    icon: ?icon_render.Icon = null,
    paint: ?*custom_paint.PaintContext = null,
    on_toggle: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

const ToggleButtonSpec = struct {
    theme: *const Theme,
    text: []const u8,
    o: ToggleBtn,
    fn opts(self: *const ToggleButtonSpec) toggle_button_kit.ToggleButtonOptions {
        return .{
            .on = self.o.on,
            .variant = self.o.variant,
            .size = self.o.size,
            .icon = self.o.icon,
            .paint = self.o.paint,
            .on_toggle = self.o.on_toggle,
            .ctx = self.o.ctx,
            .theme = self.theme,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *ToggleButtonSpec = @ptrCast(@alignCast(ctx));
        return toggle_button_kit.measure(b, .{}, self.text, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ToggleButtonSpec = @ptrCast(@alignCast(ctx));
        // An icon-only toggle measured square, a labelled one to content, so the
        // laid-out rect width is the right paint width.
        const x = r.origin.x;
        const y = r.origin.y;
        _ = try toggle_button_kit.render(b, x, y, r.size.width, self.text, self.opts());
    }
};

pub fn toggle_button(a: A, theme: *const Theme, text: []const u8, o: ToggleBtn) *Node {
    const spec = a.create(ToggleButtonSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .text = text, .o = o };
    return node.leaf(a, ToggleButtonSpec.measure, ToggleButtonSpec.draw, spec);
}

// Icon node options. source null = the engine default (so set_source wins);
// set it to force native (the OS's own set) or bundled (Lucide, portable).
pub const IconOpts = struct {
    size: f32 = 16,
    color: Rgba = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
    source: ?icon_render.IconSource = null,
    filled: bool = false, // a solid mark, e.g. the selected tab (bundled set)
    // What a screen reader says for it. Empty: decorative, though a button holding only this
    // icon reads its name and the semantics lint flags it.
    label: []const u8 = "",
};

const IconSpec = struct {
    glyph: icon_render.Icon,
    opts: IconOpts,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *IconSpec = @ptrCast(@alignCast(ctx));
        // A glyph's drawn extent is only known after raster; reserve a square
        // point_size slot and centre the real sprite inside it at draw.
        std.debug.assert(self.opts.size > 0);
        return SizeF.init(self.opts.size, self.opts.size);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *IconSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        std.debug.assert(r.size.height >= 0);
        const sty = icon_render.Style{
            .point_size = self.opts.size,
            .color = self.opts.color,
            .source = self.opts.source,
            .filled = self.opts.filled,
        };
        const o = r.origin;
        const s = r.size;
        const ic = self.glyph;
        _ = try icon_render.render_icon_centered_xy(b, o.x, o.y, s.width, s.height, ic, sty);
    }
};

// The one icon node: a portable Icon enum member drawn from the chosen source
// (native = the OS's own set, bundled = Lucide everywhere). A member with no
// glyph in that source logs one dev warning and draws nothing.
pub fn icon(a: A, ic: icon_render.Icon, opts: IconOpts) *Node {
    const spec = a.create(IconSpec) catch @panic("node arena oom");
    spec.* = .{ .glyph = ic, .opts = opts };
    const n = node.leaf_pure(a, IconSpec.measure, IconSpec.draw, spec);
    // Tested first: off, the icon names table (@tagName) stays out of the binary.
    if (!semantics.building()) return n;
    return node.with_semantics(a, n, &.{
        .role = if (opts.label.len > 0) .image else null,
        .label = opts.label,
        .fallback = @tagName(ic),
    });
}

const SeparatorSpec = struct {
    theme: *const Theme,
    orientation: separator_kit.Orientation,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *SeparatorSpec = @ptrCast(@alignCast(ctx));
        // 0 on the long axis: the hairline fills its container's cross axis via
        // stretch at layout time (horizontal in a col, vertical in a row), never
        // inflating intrinsics. THICKNESS pins the short axis.
        return switch (self.orientation) {
            .horizontal => SizeF.init(0, separator_kit.THICKNESS),
            .vertical => SizeF.init(separator_kit.THICKNESS, 0),
        };
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SeparatorSpec = @ptrCast(@alignCast(ctx));
        const len = switch (self.orientation) {
            .horizontal => r.size.width,
            .vertical => r.size.height,
        };
        std.debug.assert(len >= 0);
        if (len <= 0) return; // unsized parent: nothing to draw (render asserts len>0)
        _ = try separator_kit.render(b, r.origin.x, r.origin.y, len, .{
            .orientation = self.orientation,
            .theme = self.theme,
        });
    }
};

pub fn separator(a: A, theme: *const Theme, orientation: separator_kit.Orientation) *Node {
    const spec = a.create(SeparatorSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .orientation = orientation };
    return node.leaf_pure(a, SeparatorSpec.measure, SeparatorSpec.draw, spec);
}

const FrameSpec = struct {
    source: *frame_mod.FrameSource,
    opts: frame_mod.FrameOpts,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        // Zero intrinsic size: the frame fills its cell (grow + cross-stretch) and
        // draw() letterboxes the source within it via fit. A reported size would
        // block the cross-axis stretch and pin the frame to its native pixels.
        return SizeF.init(0, 0);
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *FrameSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        std.debug.assert(r.size.height >= 0);
        const cur = self.source.acquire() orelse return; // no frame yet: draw nothing
        const box = fit_rect(r, cur.width, cur.height, self.opts.fit);
        try b.append_frame(.{
            .bounds = box,
            .clip_bounds = .{ r.origin.x, r.origin.y, r.size.width, r.size.height },
            .tex = cur.tex,
            .tex_cbcr = cur.tex_cbcr,
            .csc = cur.csc,
            .opacity = self.opts.opacity,
        });
    }
};

// Map a source-sized frame into rect r per Fit, as {x, y, w, h} in points.
fn fit_rect(r: BoundsF, src_w: f32, src_h: f32, fit: frame_mod.Fit) [4]f32 {
    const rw = r.size.width;
    const rh = r.size.height;
    if (src_w <= 0 or src_h <= 0 or fit == .fill) {
        return .{ r.origin.x, r.origin.y, rw, rh };
    }
    const scale: f32 = switch (fit) {
        .contain => @min(rw / src_w, rh / src_h),
        .cover => @max(rw / src_w, rh / src_h),
        .native => 1.0,
        .fill => unreachable, // handled above
    };
    const w = src_w * scale;
    const h = src_h * scale;
    return .{ r.origin.x + (rw - w) / 2, r.origin.y + (rh - h) / 2, w, h };
}

// A live external frame (remote screen / video). Fills its layout cell (grow 1);
// opts.fit controls aspect within the cell. The texture is owned by `source`; this
// node only references the current frame.
pub fn frame(a: A, source: *frame_mod.FrameSource, opts: frame_mod.FrameOpts) *Node {
    const spec = a.create(FrameSpec) catch @panic("node arena oom");
    spec.* = .{ .source = source, .opts = opts };
    const n = node.leaf(a, FrameSpec.measure, FrameSpec.draw, spec);
    n.style.flex_grow = 1;
    return n;
}

const ImageSpec = struct {
    source: *image_mod.ImageSource,
    opts: frame_mod.FrameOpts,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills its cell; draw() letterboxes per fit
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ImageSpec = @ptrCast(@alignCast(ctx));
        const rend = &frame_ctx.get().paint.renderer;
        const tex = self.source.acquire(rend) orelse return; // not ready / unsupported backend
        const d = self.source.dims();
        const box = fit_rect(r, d[0], d[1], self.opts.fit);
        try b.append_frame(.{
            .bounds = box,
            .clip_bounds = .{ r.origin.x, r.origin.y, r.size.width, r.size.height },
            .tex = tex,
            .opacity = self.opts.opacity, // tex_cbcr null + csc zero: the frame_rgba path
        });
    }
};

// A static decoded image (PNG/JPEG), uploaded once. Fills its cell (grow 1); opts.fit controls
// aspect. The texture is owned by `source`; this node only references it. Unlike frame(), it
// does not keep the loop animating - a still image needs no per-frame repaint.
pub fn image(a: A, source: *image_mod.ImageSource, opts: frame_mod.FrameOpts) *Node {
    const spec = a.create(ImageSpec) catch @panic("node arena oom");
    spec.* = .{ .source = source, .opts = opts };
    const n = node.leaf(a, ImageSpec.measure, ImageSpec.draw, spec);
    n.style.flex_grow = 1;
    return n;
}

// One picture at 1x, 2x and 3x the size it is shown at. The smallest one at or above the
// screen's density is drawn: enlarging a smaller one comes out soft, and a texture far larger
// than its box, scaled down by the GPU's linear filter without mipmaps, comes out soft too. Any
// may be left out; the nearest one there is drawn instead.
pub const ImageSet = struct {
    x1: ?*image_mod.ImageSource = null,
    x2: ?*image_mod.ImageSource = null,
    x3: ?*image_mod.ImageSource = null,

    pub fn pick(self: ImageSet, scale: f32) ?*image_mod.ImageSource {
        const order: [3]?*image_mod.ImageSource = if (scale > 2)
            .{ self.x3, self.x2, self.x1 }
        else if (scale > 1)
            .{ self.x2, self.x3, self.x1 }
        else
            .{ self.x1, self.x2, self.x3 };
        for (order) |s| if (s) |p| return p;
        return null;
    }
};

const ImageSetSpec = struct {
    set: ImageSet,
    opts: frame_mod.FrameOpts,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills its cell, like image()
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ImageSetSpec = @ptrCast(@alignCast(ctx));
        const source = self.set.pick(b.scale_factor) orelse return;
        const rend = &frame_ctx.get().paint.renderer;
        const tex = source.acquire(rend) orelse return;
        const d = source.dims();
        const box = fit_rect(r, d[0], d[1], self.opts.fit);
        try b.append_frame(.{
            .bounds = box,
            .clip_bounds = .{ r.origin.x, r.origin.y, r.size.width, r.size.height },
            .tex = tex,
            .opacity = self.opts.opacity,
        });
    }
};

// image() for a picture kept at more than one density; see ImageSet.
pub fn image_set(a: A, set: ImageSet, opts: frame_mod.FrameOpts) *Node {
    std.debug.assert(set.x1 != null or set.x2 != null or set.x3 != null);
    const spec = a.create(ImageSetSpec) catch @panic("node arena oom");
    spec.* = .{ .set = set, .opts = opts };
    const n = node.leaf(a, ImageSetSpec.measure, ImageSetSpec.draw, spec);
    n.style.flex_grow = 1;
    return n;
}

test "an image set draws the density nearest the screen's, then the next one there" {
    var s1: image_mod.ImageSource = undefined;
    var s2: image_mod.ImageSource = undefined;
    var s3: image_mod.ImageSource = undefined;
    const full: ImageSet = .{ .x1 = &s1, .x2 = &s2, .x3 = &s3 };
    try std.testing.expectEqual(&s1, full.pick(1).?);
    try std.testing.expectEqual(&s2, full.pick(2).?);
    try std.testing.expectEqual(&s3, full.pick(3).?);
    // Between densities, the next one up: shrunk a little rather than enlarged.
    try std.testing.expectEqual(&s2, full.pick(1.25).?);
    try std.testing.expectEqual(&s2, full.pick(1.5).?);
    try std.testing.expectEqual(&s3, full.pick(2.25).?);
    try std.testing.expectEqual(&s3, full.pick(2.625).?);
    const two: ImageSet = .{ .x2 = &s2, .x3 = &s3 };
    try std.testing.expectEqual(&s2, two.pick(1).?);
    try std.testing.expectEqual(&s3, two.pick(3).?);
    try std.testing.expect((ImageSet{}).pick(2) == null);
}

const SkeletonSpec = struct {
    theme: *const Theme,
    w: f32,
    h: f32,
    radius: f32,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *SkeletonSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.w > 0);
        std.debug.assert(self.h > 0);
        return SizeF.init(self.w, self.h);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SkeletonSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width > 0);
        std.debug.assert(r.size.height > 0);
        _ = try skeleton_kit.render(b, r.origin.x, r.origin.y, r.size.width, r.size.height, .{
            .theme = self.theme,
            .radius = self.radius,
        });
    }
};

pub fn skeleton(a: A, theme: *const Theme, w: f32, h: f32, radius: f32) *Node {
    const spec = a.create(SkeletonSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .w = w, .h = h, .radius = radius };
    return node.leaf_pure(a, SkeletonSpec.measure, SkeletonSpec.draw, spec);
}

const ProgressSpec = struct {
    theme: *const Theme,
    value: f32,
    height: f32,
    indeterminate: bool = false,
    paint: ?*custom_paint.PaintContext = null, // for the indeterminate phase clock
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *ProgressSpec = @ptrCast(@alignCast(ctx));
        // 0 width: the track fills its parent via cross-stretch (put it in a col
        // or a width-sized box); height is the fixed bar thickness.
        std.debug.assert(self.height > 0);
        return SizeF.init(0, self.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ProgressSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        var phase: f32 = 0;
        if (self.indeterminate) if (self.paint) |p| {
            p.animating = true;
            phase = @floatCast(@mod(p.now_s * 0.6, 1.0));
        };
        _ = try progress_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.value, .{
            .theme = self.theme,
            .height = self.height,
            .indeterminate = self.indeterminate,
            .phase = phase,
        });
    }
};

pub fn progress(a: A, theme: *const Theme, value: f32, height: f32) *Node {
    const spec = a.create(ProgressSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .value = value, .height = height };
    // Determinate: no clock, so a culled bar is skipped; the indeterminate one keeps ticking.
    const n = node.leaf_pure(a, ProgressSpec.measure, ProgressSpec.draw, spec);
    const now = std.math.clamp(value, 0, 1);
    const range: semantics.Range = .{ .min = 0, .max = 1, .now = now };
    return node.with_semantics(a, n, &.{ .role = .progress, .range = range });
}

pub fn progress_indeterminate(
    a: A,
    theme: *const Theme,
    height: f32,
    paint: *custom_paint.PaintContext,
) *Node {
    const spec = a.create(ProgressSpec) catch @panic("node arena oom");
    spec.* = .{
        .theme = theme,
        .value = 0,
        .height = height,
        .indeterminate = true,
        .paint = paint,
    };
    const n = node.leaf(a, ProgressSpec.measure, ProgressSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .progress, .flags = .{ .busy = true } });
}

const SpinnerSpec = struct {
    radius: f32,
    color: Rgba,
    paint: *custom_paint.PaintContext,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *SpinnerSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.radius > 0);
        // Pad past 2*radius by the dot extent so the comet dots stay inside the rect.
        const d = self.radius * 2 + self.radius * 0.52;
        return SizeF.init(d, d);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SpinnerSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width > 0);
        std.debug.assert(r.size.height > 0);
        const cx = r.origin.x + r.size.width / 2;
        const cy = r.origin.y + r.size.height / 2;
        // Phase from the frame clock; animating=true keeps the redraw loop alive.
        const phase: f32 = @floatCast(@mod(self.paint.now_s * 1.2, 1.0));
        self.paint.animating = true;
        try spinner_kit.render(b, cx, cy, self.radius, .{ .color = self.color, .phase = phase });
    }
};

pub fn spinner(a: A, paint: *custom_paint.PaintContext, radius: f32, c: Rgba) *Node {
    const spec = a.create(SpinnerSpec) catch @panic("node arena oom");
    spec.* = .{ .radius = radius, .color = c, .paint = paint };
    return node.leaf(a, SpinnerSpec.measure, SpinnerSpec.draw, spec);
}

// The kit draws the box; the consumer owns the editor. on_focus reports the
// click, the focused input writes its laid-out box rect to rect_out (only known
// after layout) so the consumer overlays the native editor on it. disabled also
// suppresses the focus hitbox.
pub const InputWire = struct {
    paint: ?*custom_paint.PaintContext = null,
    on_focus: ?callbacks.FocusFn = null,
    ctx: ?*anyopaque = null,
    focused: bool = false,
    disabled: bool = false,
    invalid: bool = false,
    rect_out: ?*[4]f32 = null,
};

const InputSpec = struct {
    theme: *const Theme,
    value: []const u8,
    placeholder: []const u8,
    size: Size,
    w: InputWire,
    fn opts(self: *const InputSpec) input_kit.InputOptions {
        return .{
            .value = self.value,
            .placeholder = self.placeholder,
            .size = self.size,
            .focused = self.w.focused,
            .disabled = self.w.disabled,
            .invalid = self.w.invalid,
            .theme = self.theme,
            .paint = self.w.paint,
            .on_focus = self.w.on_focus,
            .ctx = self.w.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *InputSpec = @ptrCast(@alignCast(ctx));
        // 0 width: fills the parent via cross-stretch; must not inflate the parent's
        // intrinsic width or it forces a wrap. Height comes from the size.
        return SizeF.init(0, input_kit.height_for(self.size));
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *InputSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        if (r.size.width <= 0) return; // unsized parent: render asserts w>0
        _ = try input_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.opts());
        if (self.w.focused) if (self.w.rect_out) |ro| {
            ro.* = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
        };
    }
};

pub fn input(
    a: A,
    theme: *const Theme,
    value: []const u8,
    placeholder: []const u8,
    size: Size,
    w: InputWire,
) *Node {
    const spec = a.create(InputSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .value = value, .placeholder = placeholder, .size = size, .w = w };
    return node.leaf(a, InputSpec.measure, InputSpec.draw, spec);
}

// Click-to-edit text. Reuses InputWire (disabled/invalid unused): idle is a plain
// label, focused is an input box reporting its rect via rect_out for the native
// overlay, like input.
const EditableSpec = struct {
    theme: *const Theme,
    value: []const u8,
    placeholder: []const u8,
    w: InputWire,
    fn opts(self: *const EditableSpec) editable_kit.EditableOptions {
        return .{
            .value = self.value,
            .placeholder = self.placeholder,
            .focused = self.w.focused,
            .theme = self.theme,
            .paint = self.w.paint,
            .on_focus = self.w.on_focus,
            .ctx = self.w.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, editable_kit.height_for());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *EditableSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        if (r.size.width <= 0) return;
        _ = try editable_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.opts());
        if (self.w.focused) if (self.w.rect_out) |ro| {
            ro.* = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
        };
    }
};

pub fn editable_text(
    a: A,
    theme: *const Theme,
    value: []const u8,
    placeholder: []const u8,
    w: InputWire,
) *Node {
    const spec = a.create(EditableSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .value = value, .placeholder = placeholder, .w = w };
    return node.leaf(a, EditableSpec.measure, EditableSpec.draw, spec);
}

// The caller owns the TextAreaState (cross-frame) + its backing buffer; the kit
// manages its own internal scroll, caret, and key draining.
pub const Ta = struct {
    // The facade fills this; a direct kit_nodes caller must set it.
    paint: ?*custom_paint.PaintContext = null,
    spans: []const textarea_kit.TextSpan = &.{},
    span_fn: ?textarea_kit.SpanFn = null, // spans for the rows in view, each drawn frame
    // Fixed pixel height, or set grow > 0 to fill the flex parent's remaining main
    // axis instead (height is then ignored). Growing avoids the one-frame lag of
    // feeding back a measured rect: the editor reads its laid-out height directly.
    height: f32 = 132,
    grow: f32 = 0,
    read_only: bool = false,
    wrap: bool = true,
    wrap_indent: bool = false, // hanging indent for wrapped continuation rows
    bordered: bool = true,
    line_numbers: bool = false,
    match_ranges: []const [2]u32 = &.{},
    active_match: i32 = -1,
    error_ranges: []const [2]u32 = &.{},
    error_messages: []const []const u8 = &.{},
    code_edits: bool = false,
    comments: textarea_kit.CommentSyntax = .{},
    folding: bool = false,
    font_family: []const u8 = "SF Mono",
    font_size: f32 = 13,
    // What a screen reader calls an editable textarea, a text field; the press script finds it by.
    label: []const u8 = "",
    on_focus: ?callbacks.FocusFn = null,
    // Fired on a fresh click with the clicked byte offset (a read-only viewer can act on the token
    // under the cursor, e.g. turn a JSON value into an assertion). ctx is the one on_focus gets.
    on_pick: ?*const fn (ctx: ?*anyopaque, offset: usize) void = null,
    // Maps the byte offset under the pointer to the [start,end) range to hover-highlight (a
    // clickable token), or null.
    hover_span_fn: ?*const fn (ctx: ?*anyopaque, offset: usize) ?[2]u32 = null,
    ctx: ?*anyopaque = null,
    caret_out: ?*[4]f32 = null, // window-abs caret rect, for anchoring a completion popup
    completion: ?*textarea_kit.Completion = null, // an open completion popup's nav state
    snippet: ?*textarea_kit.Snippet = null, // active snippet tabstops (Tab/Esc navigation)
};

const TextareaSpec = struct {
    theme: *const Theme,
    state: *textarea_kit.TextAreaState,
    o: Ta,
    fn opts(self: *const TextareaSpec) textarea_kit.TextAreaOptions {
        return .{
            .state = self.state,
            .spans = self.o.spans,
            .span_fn = self.o.span_fn,
            .theme = self.theme,
            .paint = self.o.paint.?, // the facade always sets it before draw
            .read_only = self.o.read_only,
            .wrap = self.o.wrap,
            .wrap_indent = self.o.wrap_indent,
            .bordered = self.o.bordered,
            .line_numbers = self.o.line_numbers,
            .match_ranges = self.o.match_ranges,
            .active_match = self.o.active_match,
            .error_ranges = self.o.error_ranges,
            .error_messages = self.o.error_messages,
            .code_edits = self.o.code_edits,
            .comments = self.o.comments,
            .folding = self.o.folding,
            .font_family = self.o.font_family,
            .font_size = self.o.font_size,
            .on_focus = self.o.on_focus,
            .on_pick = self.o.on_pick,
            .hover_span_fn = self.o.hover_span_fn,
            .ctx = self.o.ctx,
            .caret_out = self.o.caret_out,
            .completion = self.o.completion,
            .snippet = self.o.snippet,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *TextareaSpec = @ptrCast(@alignCast(ctx));
        // grow: measure 0 on both axes so the height stays .auto and flex_grow fills
        // it; otherwise pin the fixed height. Width is always fill (measure 0).
        return SizeF.init(0, if (self.o.grow > 0) 0 else self.o.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TextareaSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        if (self.o.paint == null) return; // the facade always sets it
        // No animating here: the editor schedules a frame at each caret blink edge itself, and
        // a key or a click wakes the loop, so a focused editor at rest draws twice a second.
        // The laid-out extent, not o.height: identical for a pinned height, but for a
        // grown editor it is the space flex just handed us, correct on the first frame.
        _ = try textarea_kit.render(
            b,
            r.origin.x,
            r.origin.y,
            r.size.width,
            r.size.height,
            self.opts(),
        );
    }
    fn emit_rows(ctx: *anyopaque, r: BoundsF, sink: *semantics.Sink) void {
        const self: *TextareaSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.read_only);
        std.debug.assert(r.size.width >= 0);
        textarea_kit.emit_rows(self.state, r, sink);
    }
};

pub const CodeInputState = code_input_kit.CodeInputState;

pub const CodeOpts = struct {
    paint: ?*custom_paint.PaintContext = null, // the facade fills it
    length: usize = 6,
    group: usize = 3,
    accept: code_input_kit.AcceptFn = code_input_kit.alnum_upper,
    size: code_input_kit.CodeSize = .default,
    center: bool = false,
    invalid: bool = false,
    font_family: ?[]const u8 = null,
    reveal_below: f32 = 0,
    on_focus: ?callbacks.FocusFn = null,
    on_change: ?callbacks.ClickFn = null,
    on_submit: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

const CodeInputSpec = struct {
    theme: *const Theme,
    state: *CodeInputState,
    o: CodeOpts,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *CodeInputSpec = @ptrCast(@alignCast(ctx));
        const w = if (self.o.center) 0 else code_input_kit.width_for(self.o.size, self.o.length, self.o.group);
        return SizeF.init(w, code_input_kit.height_for(self.o.size));
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *CodeInputSpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        _ = try code_input_kit.render(b, r.origin.x, r.origin.y, r.size.width, .{
            .state = self.state,
            .theme = self.theme,
            .paint = o.paint.?,
            .length = o.length,
            .group = o.group,
            .accept = o.accept,
            .size = o.size,
            .center = o.center,
            .invalid = o.invalid,
            .font_family = o.font_family,
            .reveal_below = o.reveal_below,
            .on_focus = o.on_focus,
            .on_change = o.on_change,
            .on_submit = o.on_submit,
            .ctx = o.ctx,
        });
    }
};

pub fn code_input(a: A, theme: *const Theme, state: *CodeInputState, o: CodeOpts) *Node {
    const spec = a.create(CodeInputSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .state = state, .o = o };
    return node.leaf(a, CodeInputSpec.measure, CodeInputSpec.draw, spec);
}

pub fn textarea(a: A, theme: *const Theme, state: *textarea_kit.TextAreaState, o: Ta) *Node {
    const spec = a.create(TextareaSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .state = state, .o = o };
    const n = node.leaf(a, TextareaSpec.measure, TextareaSpec.draw, spec);
    if (o.grow > 0) n.style.flex_grow = o.grow; // fill the flex parent's remaining main axis
    if (o.read_only) return node.with_semantics(a, n, &.{
        .role = .scroll_area,
        .label = o.label,
        .scroll = .{ .y = &state.scroll_y, .max = textarea_kit.scroll_max(state) },
        .emit = TextareaSpec.emit_rows,
    });
    std.debug.assert(!o.read_only);
    return node.with_semantics(a, n, &.{
        .role = .text_field,
        .label = o.label,
        .key = @intFromPtr(state),
        .flags = .{ .focused = state.focused },
    });
}

pub const AlertOpt = struct {
    description: []const u8 = "",
    variant: alert_kit.AlertVariant = .default,
    icon: ?icon_render.Icon = .info,
};

const AlertSpec = struct {
    theme: *const Theme,
    title: []const u8,
    o: AlertOpt,
    fn opts(self: *const AlertSpec) alert_kit.AlertOptions {
        return .{
            .title = self.title,
            .description = self.o.description,
            .variant = self.o.variant,
            .icon = self.o.icon,
            .theme = self.theme,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *AlertSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, alert_kit.measure(b, .{}, self.opts()).height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *AlertSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        _ = try alert_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.opts());
    }
};

pub fn alert(a: A, theme: *const Theme, title: []const u8, o: AlertOpt) *Node {
    const spec = a.create(AlertSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .title = title, .o = o };
    return node.leaf(a, AlertSpec.measure, AlertSpec.draw, spec);
}

pub const Tabs = struct {
    selected: usize = 0,
    height: f32 = 36,
    paint: ?*custom_paint.PaintContext = null,
    on_select: ?callbacks.SelectFn = null,
    ctx: ?*anyopaque = null,
};

const TabsSpec = struct {
    theme: *const Theme,
    labels: []const []const u8,
    state: *tabs_kit.TabsState,
    o: Tabs,
    fn opts(self: *const TabsSpec) tabs_kit.TabsOptions {
        return .{
            .tabs = self.labels,
            .selected = self.o.selected,
            .height = self.o.height,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_select = self.o.on_select,
            .ctx = self.o.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *TabsSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.o.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TabsSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        _ = try tabs_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.state, self.opts());
    }
};

pub fn tabs(
    a: A,
    theme: *const Theme,
    labels: []const []const u8,
    state: *tabs_kit.TabsState,
    o: Tabs,
) *Node {
    const spec = a.create(TabsSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .labels = labels, .state = state, .o = o };
    return node.leaf(a, TabsSpec.measure, TabsSpec.draw, spec);
}

pub const BottomBar = struct {
    active: usize = 0,
    style: bottom_bar_kit.Style = .standard,
    indicator: bool = true,
    safe_bottom: f32 = 0,
    surface: ?bottom_bar_kit.Rgba = null,
    active_color: ?bottom_bar_kit.Rgba = null,
    inactive_color: ?bottom_bar_kit.Rgba = null,
    indicator_color: ?bottom_bar_kit.Rgba = null,
    paint: ?*custom_paint.PaintContext = null,
    on_select: ?callbacks.SelectFn = null,
    ctx: ?*anyopaque = null,
};

const BottomBarSpec = struct {
    theme: *const Theme,
    items: []const bottom_bar_kit.Item,
    state: *bottom_bar_kit.State,
    o: BottomBar,
    fn opts(self: *const BottomBarSpec) bottom_bar_kit.Options {
        return .{
            .items = self.items,
            .active = self.o.active,
            .style = self.o.style,
            .indicator = self.o.indicator,
            .safe_bottom = self.o.safe_bottom,
            .surface = self.o.surface,
            .active_color = self.o.active_color,
            .inactive_color = self.o.inactive_color,
            .indicator_color = self.o.indicator_color,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_select = self.o.on_select,
            .ctx = self.o.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *BottomBarSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, bottom_bar_kit.height(self.o.style));
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *BottomBarSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        const r0 = r.origin;
        _ = try bottom_bar_kit.render(b, r0.x, r0.y, r.size.width, self.state, self.opts());
    }
};

pub fn bottom_bar(
    a: A,
    theme: *const Theme,
    items: []const bottom_bar_kit.Item,
    state: *bottom_bar_kit.State,
    o: BottomBar,
) *Node {
    const spec = a.create(BottomBarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .items = items, .state = state, .o = o };
    return node.leaf(a, BottomBarSpec.measure, BottomBarSpec.draw, spec);
}

pub const ToggleGrp = struct {
    variant: toggle_group_kit.ToggleVariant = .default,
    size: Size = .default,
    connected: bool = false,
    paint: ?*custom_paint.PaintContext = null,
};

const ToggleGroupSpec = struct {
    theme: *const Theme,
    items: []const toggle_group_kit.ToggleGroupItem,
    o: ToggleGrp,
    fn opts(self: *const ToggleGroupSpec) toggle_group_kit.ToggleGroupOptions {
        return .{
            .items = self.items,
            .variant = self.o.variant,
            .size = self.o.size,
            .connected = self.o.connected,
            .theme = self.theme,
            .paint = self.o.paint,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        const self: *ToggleGroupSpec = @ptrCast(@alignCast(ctx));
        return toggle_group_kit.measure(b, .{}, self.opts());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ToggleGroupSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        _ = try toggle_group_kit.render(b, r.origin.x, r.origin.y, self.opts());
    }
};

pub fn toggle_group(
    a: A,
    theme: *const Theme,
    items: []const toggle_group_kit.ToggleGroupItem,
    o: ToggleGrp,
) *Node {
    // Copy into the arena: draw runs after build returns, so a caller's stack
    // literal would dangle.
    const copy = a.dupe(toggle_group_kit.ToggleGroupItem, items) catch @panic("node arena oom");
    const spec = a.create(ToggleGroupSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .items = copy, .o = o };
    return node.leaf(a, ToggleGroupSpec.measure, ToggleGroupSpec.draw, spec);
}

// The caller owns the SliderState (geometry snapshot for the drag thunk) + the
// values slice; on_change(ctx, index, value) reports a moved thumb and the caller
// stores values[index] = value.
pub const Slider = struct {
    // What a screen reader calls it ("Volume"); the value it reads is the thumb's position.
    label: []const u8 = "",
    paint: ?*custom_paint.PaintContext = null,
    step: f32 = 0,
    disabled: bool = false,
    height: f32 = 22,
    on_change: ?slider_kit.ChangeAtFn = null,
    ctx: ?*anyopaque = null,
};

const SliderSpec = struct {
    theme: *const Theme,
    values: []const f32,
    state: *slider_kit.SliderState,
    o: Slider,
    fn opts(self: *const SliderSpec) slider_kit.SliderOptions {
        return .{
            .values = self.values,
            .step = self.o.step,
            .disabled = self.o.disabled,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_change = self.o.on_change,
            .ctx = self.o.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *SliderSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.o.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SliderSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        // centre the thumb band within the (possibly taller) row
        const ty = r.origin.y + (r.size.height - slider_kit.THUMB) / 2;
        try slider_kit.render(b, r.origin.x, ty, r.size.width, self.state, self.opts());
    }
};

pub fn slider(
    a: A,
    theme: *const Theme,
    values: []const f32,
    state: *slider_kit.SliderState,
    o: Slider,
) *Node {
    const spec = a.create(SliderSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .values = values, .state = state, .o = o };
    const n = node.leaf(a, SliderSpec.measure, SliderSpec.draw, spec);
    // One thumb adjusts by a step from a screen reader; a range reads its ends only.
    if (!semantics.building() or values.len != 1) return n;
    const step = a.create(SliderStep) catch @panic("node arena oom");
    step.* = .{ .value = values[0], .step = if (o.step > 0) o.step else 0.1, .o = o };
    const live = o.on_change != null and o.paint != null and !o.disabled;
    return node.with_semantics(a, n, &.{
        .role = .slider,
        .label = o.label,
        .key = @intFromPtr(state),
        .key_derived = true,
        .range = .{ .min = 0, .max = 1, .now = std.math.clamp(values[0], 0, 1) },
        .flags = .{ .disabled = !live },
        .actions = .{
            .increment = if (live) SliderStep.up else null,
            .decrement = if (live) SliderStep.down else null,
            .ctx = step,
        },
    });
}

// A screen reader's step on a one-thumb slider: the arena record its increment and decrement
// carry, since a semantics action takes only a ctx.
const SliderStep = struct {
    value: f32,
    step: f32,
    o: Slider,

    fn up(ctx: ?*anyopaque) void {
        move(ctx, 1);
    }

    fn down(ctx: ?*anyopaque) void {
        move(ctx, -1);
    }

    fn move(ctx: ?*anyopaque, direction: f32) void {
        const self: *SliderStep = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(self.step > 0);
        std.debug.assert(direction == 1 or direction == -1);
        const cb = self.o.on_change orelse return;
        cb(self.o.ctx, 0, std.math.clamp(self.value + direction * self.step, 0, 1));
    }
};

// The clickable trigger box; the dropdown panel is select.content, drawn by the
// consumer in its overlay layer at the rect this writes to rect_out.
pub const Sel = struct {
    open: bool = false,
    placeholder: bool = false,
    disabled: bool = false,
    invalid: bool = false,
    paint: ?*custom_paint.PaintContext = null,
    on_click: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
    rect_out: ?*[4]f32 = null,
};

const SelectSpec = struct {
    theme: *const Theme,
    label: []const u8,
    o: Sel,
    fn opts(self: *const SelectSpec) select_kit.SelectOptions {
        return .{
            .label = self.label,
            .open = self.o.open,
            .placeholder = self.o.placeholder,
            .disabled = self.o.disabled,
            .invalid = self.o.invalid,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_click = self.o.on_click,
            .ctx = self.o.ctx,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, select_kit.H);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SelectSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.width >= 0);
        if (r.size.width <= 0) return;
        _ = try select_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.opts());
        if (self.o.rect_out) |ro| {
            ro.* = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
        }
    }
};

pub fn select(a: A, theme: *const Theme, label: []const u8, o: Sel) *Node {
    const spec = a.create(SelectSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .label = label, .o = o };
    return node.leaf(a, SelectSpec.measure, SelectSpec.draw, spec);
}

// The open dropdown panel for a select, drawn in the overlay region. Anchored to
// the trigger's laid-out rect (its Sel.rect_out), not modal: it masks the body
// glyphs behind the panel instead of frosting, and rings the panel with dismiss
// hitboxes so an outside click closes while rows + the search field stay live.
pub const SelectOverlay = struct {
    groups: []const select_kit.SelectGroup,
    selected_id: []const u8 = "",
    state: *select_kit.SelectState,
    trigger: *const [4]f32, // read at draw, after the trigger wrote it this frame
    position: select_kit.SelectPosition = .item_aligned,
    scroll: *f32, // caller-owned offset; the wheel re-clamps it each frame
    width: f32 = 0, // panel width; 0 = match the trigger width
    max_height: f32 = 280,
    search: bool = false,
    search_field: ?*TextField = null, // non-null only for the combobox variant
    on_select: ?callbacks.SelectIdFn = null,
    on_scroll: ?select_kit.ScrollDeltaFn = null,
    on_dismiss: ?callbacks.ClickFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

// Distinct from the form-field ids (1-4) so the singleton editor re-seeds on open.
const SELECT_SEARCH_ID: u32 = 7000;

// A panel quad can't mask text (the renderer flushes glyphs over every quad), so
// zero the clip on body glyphs sitting behind the panel rect r.
fn mask_behind(b: *RenderBuilder, body_end: [2]usize, r: [4]f32) void {
    std.debug.assert(r[2] >= 0);
    std.debug.assert(r[3] >= 0);
    const runs = .{ b.sprites.items[0..body_end[0]], b.color_sprites.items[0..body_end[1]] };
    inline for (runs) |run| for (run) |*s| {
        const sx = s.position[0];
        const sy = s.position[1];
        const hit = sx + s.size[0] > r[0] and sx < r[0] + r[2] and
            sy + s.size[1] > r[1] and sy < r[1] + r[3];
        if (hit) s.clip_bounds = .{ 0, 0, 0, 0 };
    };
}

// Dismiss hitboxes AROUND the panel rect r, not over it, so clicks inside (rows,
// the search field) stay live while outside clicks close. Registered after the
// panel's own hitboxes, which win in their rect (hit-test walks newest-first).
fn dismiss_around(
    pc: *custom_paint.PaintContext,
    w: f32,
    h: f32,
    r: [4]f32,
    cb: callbacks.ClickFn,
    ctx: ?*anyopaque,
) !void {
    std.debug.assert(w >= 0);
    std.debug.assert(h >= 0);
    const add = struct {
        fn one(
            p: *custom_paint.PaintContext,
            x: f32,
            y: f32,
            bw: f32,
            bh: f32,
            c: callbacks.ClickFn,
            cx: ?*anyopaque,
        ) !void {
            std.debug.assert(bw >= 0); // callers @max the side that can go negative
            std.debug.assert(bh >= 0);
            try p.add_hitbox(.{ .x = x, .y = y, .w = bw, .h = bh, .on_click = c, .ctx = cx });
        }
    };
    try add.one(pc, 0, 0, w, @max(0, r[1]), cb, ctx);
    try add.one(pc, 0, r[1] + r[3], w, @max(0, h - r[1] - r[3]), cb, ctx);
    try add.one(pc, 0, r[1], @max(0, r[0]), r[3], cb, ctx);
    try add.one(pc, r[0] + r[2], r[1], @max(0, w - r[0] - r[2]), r[3], cb, ctx);
}

const SelectOverlaySpec = struct {
    theme: *const Theme,
    o: SelectOverlay,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills the overlay; the panel anchors in draw
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SelectOverlaySpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        const pc = o.paint orelse return;
        const theme = self.theme;
        std.debug.assert(o.max_height > 0);
        std.debug.assert(o.groups.len <= select_kit.MAX_GROUPS);
        std.debug.assert(r.size.width >= 0);
        const search_h: f32 = if (o.search) select_kit.SEARCH_H else 0;
        const max = @max(0, select_kit.measure_height(o.groups) - (o.max_height - search_h));
        o.scroll.* = std.math.clamp(o.scroll.* - pc.wheel_dy, 0, max);
        // Wherever the pointer is.
        pc.note_wheel(.{ 0, 0, pc.last_pane_w, pc.last_pane_h }, 1, o.scroll.*, max);

        const tg = o.trigger.*;
        const query = if (o.search_field) |fld| fld.slice() else "";
        const body_end = .{ b.sprites.items.len, b.color_sprites.items.len };
        const panel = try select_kit.content(b, o.state, .{
            .groups = o.groups,
            .selected_id = o.selected_id,
            .theme = theme,
            .paint = pc,
            .on_select = o.on_select,
            .ctx = o.ctx,
            .position = o.position,
            .trigger_x = tg[0],
            .trigger_y = tg[1],
            .trigger_w = tg[2],
            .width = o.width,
            .max_height = o.max_height,
            .scroll = o.scroll.*,
            .on_scroll = o.on_scroll,
            .search = o.search,
            .query = query,
        });
        if (o.search) if (o.search_field) |fld| {
            const sr = select_kit.search_rect(panel);
            const shown = pc.show_text_field(
                sr[0],
                sr[1],
                sr[2],
                sr[3],
                fld.slice(),
                theme.font_size,
                theme.foreground,
                false,
                false,
                false,
                SELECT_SEARCH_ID,
            );
            if (shown) {
                field_frames(pc);
                pull_value(pc, fld);
                if (!custom_shell.text_field_native_paint) {
                    try draw_field_overlay(
                        b,
                        pc,
                        sr[0],
                        sr[1],
                        sr[2],
                        sr[3],
                        fld.slice(),
                        &fld.scroll,
                        theme,
                        &.{},
                        null, // font
                        null, // caret_out
                        null, // caret_index_out
                    );
                }
            }
        };
        if (o.on_dismiss) |cb|
            try dismiss_around(pc, r.size.width, r.size.height, panel, cb, o.ctx);
        mask_behind(b, body_end, panel);
    }
};

pub fn select_overlay(a: A, theme: *const Theme, o: SelectOverlay) *Node {
    const spec = a.create(SelectOverlaySpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    return node.leaf(a, SelectOverlaySpec.measure, SelectOverlaySpec.draw, spec);
}

// Charts are immediate-mode (draw at x/y/w/h); these leaves give them a fixed
// height and a flex-filled width so they sit in a col/row/grid like any node.
// The caller owns the kit options (theme + paint + data slices).

const LineChartSpec = struct {
    o: chart_kit.LineChartOptions,
    height: f32,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *LineChartSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *LineChartSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        try chart_kit.line_chart(b, r.origin.x, r.origin.y, r.size.width, self.height, self.o);
    }
};

pub fn line_chart(a: A, o: chart_kit.LineChartOptions, height: f32) *Node {
    const spec = a.create(LineChartSpec) catch @panic("node arena oom");
    spec.* = .{ .o = o, .height = height };
    return node.leaf_pure(a, LineChartSpec.measure, LineChartSpec.draw, spec);
}

const BarChartSpec = struct {
    o: chart_kit.BarChartOptions,
    height: f32,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *BarChartSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *BarChartSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        try chart_kit.bar_chart(b, r.origin.x, r.origin.y, r.size.width, self.height, self.o);
    }
};

pub fn bar_chart(a: A, o: chart_kit.BarChartOptions, height: f32) *Node {
    const spec = a.create(BarChartSpec) catch @panic("node arena oom");
    spec.* = .{ .o = o, .height = height };
    return node.leaf_pure(a, BarChartSpec.measure, BarChartSpec.draw, spec);
}

const DonutSpec = struct {
    o: chart_kit.DonutChartOptions,
    height: f32,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *DonutSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.height);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *DonutSpec = @ptrCast(@alignCast(ctx));
        // Fits the smaller dimension and centres: a wide cell leaves side gaps, a
        // narrow one shrinks below height. Neither is a layout bug.
        const size = @min(r.size.width, r.size.height);
        if (size <= 0) return;
        const cx = r.origin.x + r.size.width / 2;
        const cy = r.origin.y + r.size.height / 2;
        try chart_kit.donut(b, cx, cy, size, self.o);
    }
};

pub fn donut(a: A, o: chart_kit.DonutChartOptions, height: f32) *Node {
    const spec = a.create(DonutSpec) catch @panic("node arena oom");
    spec.* = .{ .o = o, .height = height };
    return node.leaf_pure(a, DonutSpec.measure, DonutSpec.draw, spec);
}

// An overlay dialog. The leaf fills the overlay region; draw frosts everything
// already emitted (blur_modal), tints a scrim, centers the kit.dialog card, and
// adds an outside-dismiss hitbox. ctx is handed to every action + the dismiss.
pub const DialogAction = struct {
    label: []const u8,
    variant: Variant = .default,
    on_click: ?callbacks.ClickFn = null,
};

pub const Dialog = struct {
    title: []const u8,
    description: ?[]const u8 = null,
    actions: []const DialogAction = &.{},
    width: f32 = 420,
    // A floor for the card; null fits it to the title, the description and the actions, so a
    // short question has no empty band above its buttons.
    height: ?f32 = null,
    on_dismiss: ?callbacks.ClickFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const MAX_DIALOG_ACTIONS = 4;

fn dialog_absorb(_: ?*anyopaque) void {}

const DialogSpec = struct {
    theme: *const Theme,
    o: Dialog,
    // What draw put where, for the screen reader (semantics are collected after the draw).
    card: [4]f32 = .{ 0, 0, 0, 0 },
    placed: dialog_kit.Placed = .{},

    // A modal named by its title: the title, the description, then each action as a button;
    // escape or back is the dismiss. What sits behind it is hidden while it is up.
    fn emit(ctx: *anyopaque, _: BoundsF, sink: *semantics.Sink) void {
        const self: *DialogSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.actions.len <= self.placed.actions.len);
        if (self.card[2] <= 0) return; // not drawn yet
        sink.add(&.{
            .role = .dialog,
            .label = self.o.title,
            .flags = .{ .modal = true },
            .actions = .{ .dismiss = self.o.on_dismiss, .ctx = self.o.ctx },
        }, bounds_of(self.card));
        sink.add(&.{ .role = .heading, .label = self.o.title }, bounds_of(self.placed.title));
        if (self.o.description) |d| sink.add(&.{ .role = .text, .label = d }, bounds_of(self.placed.description));
        for (self.o.actions, 0..) |act, i| sink.add(&.{
            .role = .button,
            .label = act.label,
            .key = semantics.key_of(act.label),
            .key_derived = true,
            .actions = .{ .activate = act.on_click, .ctx = self.o.ctx },
        }, bounds_of(self.placed.actions[i]));
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills the overlay; the card centers in draw
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *DialogSpec = @ptrCast(@alignCast(ctx));
        const pc = self.o.paint orelse return;
        std.debug.assert(self.o.width > 0);
        std.debug.assert(self.o.height == null or self.o.height.? > 0);
        // Frost everything drawn so far (body + titlebar); the renderer keeps the
        // band crisp and draws this layer crisp on top.
        pc.blur_modal = true;
        pc.backdrop_prims = @intCast(b.prims.items.len);
        pc.backdrop_sprites = @intCast(b.sprites.items.len);
        pc.backdrop_color = @intCast(b.color_sprites.items.len);
        var tint = primitives.Quad.init(r.origin.x, r.origin.y, r.size.width, r.size.height);
        _ = tint.set_background(.{ .r = 0, .g = 0, .b = 0, .a = 0.4 });
        try b.append_quad(tint);
        if (self.o.on_dismiss) |cb| try pc.add_hitbox(.{
            .x = r.origin.x,
            .y = r.origin.y,
            .w = r.size.width,
            .h = r.size.height,
            .on_click = cb,
            .ctx = self.o.ctx,
        });
        const h = dialog_kit.fit_height(b, self.theme, self.o.title, self.o.description, self.o.width, self.o.actions.len > 0, self.o.height orelse 0);
        const cx = r.origin.x + (r.size.width - self.o.width) / 2;
        const cy = r.origin.y + (r.size.height - h) / 2;
        self.card = .{ cx, cy, self.o.width, h };
        // Absorb clicks on the card so they don't reach the dismiss behind it.
        try pc.add_hitbox(.{
            .x = cx,
            .y = cy,
            .w = self.o.width,
            .h = h,
            .on_click = dialog_absorb,
            .ctx = self.o.ctx,
        });
        var acts: [MAX_DIALOG_ACTIONS]dialog_kit.DialogAction = undefined;
        std.debug.assert(self.o.actions.len <= acts.len);
        const n = @min(self.o.actions.len, acts.len);
        for (self.o.actions[0..n], 0..) |act, i| acts[i] = .{
            .label = act.label,
            .variant = act.variant,
            .on_click = act.on_click,
            .ctx = self.o.ctx,
        };
        _ = try dialog_kit.render(b, cx, cy, .{
            .title = self.o.title,
            .description = self.o.description,
            .actions = acts[0..n],
            .width = self.o.width,
            .height = h,
            .theme = self.theme,
            .paint = pc,
            .placed = &self.placed,
        });
    }
};

// A zero-size leaf that lifts everything drawn after it into the modal top layer:
// it records the current backdrop counts (so the renderer frosts the body+scrim
// drawn before it and draws the following content crisp on top): the same
// mechanism kit.dialog uses internally, exposed so a facade-composed modal (with
// arbitrary children) can render above the body instead of losing the z-order to
// deeply-nested body nodes. Place it as the first child of the modal's root, after
// the scrim; the card follows and renders on top.
const ModalBackdropSpec = struct {
    paint: ?*custom_paint.PaintContext = null,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        _ = r;
        const self: *ModalBackdropSpec = @ptrCast(@alignCast(ctx));
        const pc = self.paint orelse return;
        pc.blur_modal = true;
        pc.backdrop_prims = @intCast(b.prims.items.len);
        pc.backdrop_sprites = @intCast(b.sprites.items.len);
        pc.backdrop_color = @intCast(b.color_sprites.items.len);
    }
};

// Fades everything already drawn under its box toward `color` by `amount` (0 = untouched,
// 1 = a solid fill). A plain translucent fill can't do this: quads draw before all glyphs,
// so text would show through at full strength. This scales the earlier glyphs' alpha by
// (1 - amount) and lays the fill over the earlier quads, so the whole region crossfades.
// Color-emoji sprites carry no alpha, so they hide past the midpoint instead.
const FadeVeilSpec = struct {
    color: color.Rgba,
    amount: f32,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills its slot
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *FadeVeilSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.amount >= 0 and self.amount <= 1);
        if (self.amount <= 0) return;
        const keep = 1 - self.amount;
        const x0 = r.origin.x;
        const y0 = r.origin.y;
        const x1 = x0 + r.size.width;
        const y1 = y0 + r.size.height;
        for (b.sprites.items) |*s| {
            if (s.position[0] + s.size[0] > x0 and s.position[0] < x1 and
                s.position[1] + s.size[1] > y0 and s.position[1] < y1) s.sprite_color[3] *= keep;
        }
        if (self.amount > 0.5) for (b.color_sprites.items) |*s| {
            if (s.position[0] + s.size[0] > x0 and s.position[0] < x1 and
                s.position[1] + s.size[1] > y0 and s.position[1] < y1) s.clip_bounds = .{ 0, 0, 0, 0 };
        };
        var c = self.color;
        c.a *= self.amount;
        var q = primitives.Quad.init(x0, y0, r.size.width, r.size.height);
        _ = q.set_background(c);
        try b.append_quad(q);
    }
};

pub fn fade_veil(a: A, c: color.Rgba, amount: f32) *Node {
    const spec = a.create(FadeVeilSpec) catch @panic("node arena oom");
    spec.* = .{ .color = c, .amount = std.math.clamp(amount, 0, 1) };
    const n = node.leaf(a, FadeVeilSpec.measure, FadeVeilSpec.draw, spec);
    n.style.flex_grow = 1;
    return n;
}

pub fn modal_backdrop(a: A, pc: ?*custom_paint.PaintContext) *Node {
    const spec = a.create(ModalBackdropSpec) catch @panic("node arena oom");
    spec.* = .{ .paint = pc };
    return node.leaf(a, ModalBackdropSpec.measure, ModalBackdropSpec.draw, spec);
}

pub fn dialog(a: A, theme: *const Theme, o: Dialog) *Node {
    std.debug.assert(o.actions.len <= MAX_DIALOG_ACTIONS);
    // Copy actions into the arena: a `&.{...}` struct-array literal is a stack
    // temporary that dies when the caller's view() returns, but draw runs later.
    var oo = o;
    oo.actions = a.dupe(DialogAction, o.actions) catch @panic("node arena oom");
    const spec = a.create(DialogSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = oo };
    const n = node.leaf(a, DialogSpec.measure, DialogSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .none, .emit = DialogSpec.emit });
}

// The nav sidebar (disclosure tree, scroll, resize handle, mini-collapse). The
// caller owns the SidebarState + the scroll position (cross-frame); the leaf
// fills its column slot and consumes the wheel while hovered.
pub const Sidebar = struct {
    items: []const types.SidebarEntry,
    state: *sidebar_kit.SidebarState,
    scroll: *f32,
    width: f32 = 260,
    collapsed: bool = false,
    on_select: ?callbacks.SelectIdFn = null,
    on_disclose: ?callbacks.DiscloseFn = null,
    on_resize: ?callbacks.DragFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const SidebarSpec = struct {
    theme: *const Theme,
    o: Sidebar,
    fn opts(self: *const SidebarSpec) sidebar_kit.SidebarOptions {
        return .{
            .items = self.o.items,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_select = self.o.on_select,
            .on_disclose = self.o.on_disclose,
            .on_resize = self.o.on_resize,
            .ctx = self.o.ctx,
            .collapsed = self.o.collapsed,
            .scroll_y = self.o.scroll.*,
        };
    }
    fn take_scroll(self: *const SidebarSpec, r: BoundsF) void {
        const pc = self.o.paint orelse return;
        std.debug.assert(!std.math.isNan(self.o.scroll.*));
        const view: [4]f32 = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
        const is_over = pc.pointer_over(view[0], view[1], view[2], view[3]);
        // Measuring the items is only worth it for a wheel, or for the page that asks first.
        if (!is_over and !is_web) return;
        const max = sidebar_kit.max_scroll(self.opts(), view[3]);
        const step = if (is_over and !pc.last_over.is_past) pc.wheel_dy else 0;
        const before = self.o.scroll.*;
        self.o.scroll.* = std.math.clamp(before - step, 0, max);
        // The scrolls around it do not give while this one moves, or may be about to.
        const is_inner = is_over and max > 0 and (step == 0 or self.o.scroll.* != before);
        if (is_inner) pc.over.inner[1] = @intFromPtr(self.o.scroll);
        pc.note_wheel(view, 1, self.o.scroll.*, max);
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *SidebarSpec = @ptrCast(@alignCast(ctx));
        const w = if (self.o.collapsed) sidebar_kit.COLLAPSED_W else self.o.width;
        return SizeF.init(w, 0); // width pins; height fills the row's cross axis
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SidebarSpec = @ptrCast(@alignCast(ctx));
        const w = r.size.width;
        const h = r.size.height;
        self.take_scroll(r);
        _ = try sidebar_kit.render(b, r.origin.x, r.origin.y, w, h, self.o.state, self.opts());
    }
};

// A live single-line text field: the caller owns the buffer; when focused the
// node drives the native editor over its rect and polls the typed value back.
pub const TextField = struct {
    buf: [field_size.BYTES]u8 = undefined,
    len: usize = 0,
    // How far the focused field's text is scrolled left, in points: kept from frame to frame
    // and moved only when the caret would leave the box, so a click or an arrow inside the
    // visible text does not slide the text under the pointer.
    scroll: f32 = 0,

    pub fn slice(self: *const TextField) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn set(self: *TextField, text: []const u8) void {
        std.debug.assert(text.len <= self.buf.len);
        const n = @min(text.len, self.buf.len);
        @memcpy(self.buf[0..n], text[0..n]);
        self.len = n;
    }
};

// Native editor height (the NSTextField overlaid on a focused input).
const EDITOR_H: f32 = 18;

// Where a focused field's editor line sits: the box's text inset, centered.
const EditLine = struct { x: f32, y: f32, w: f32, h: f32 };

fn edit_line(r: BoundsF, h: f32) EditLine {
    std.debug.assert(h > 0);
    std.debug.assert(r.size.height >= 0);
    return .{
        .x = r.origin.x + input_kit.PAD, // editor text aligns with the box text
        .y = r.origin.y + (r.size.height - h) / 2,
        .w = @max(0, r.size.width - input_kit.PAD * 2),
        .h = h,
    };
}

// Drive the shared native editor over a focused field's rect and poll the value.
fn edit_native(
    b: *RenderBuilder,
    pc: *custom_paint.PaintContext,
    r: BoundsF,
    field: *TextField,
    theme: *const Theme,
    id: u32,
    spans: []const textarea_kit.TextSpan,
    font: ?[]const u8,
    secure: bool,
    numeric: bool,
    caret_out: ?*[4]f32,
    caret_index_out: ?*usize,
) RenderError!void {
    std.debug.assert(id != 0); // 0 is the native editor's inactive sentinel
    std.debug.assert(r.size.width >= 0);
    const line = edit_line(r, EDITOR_H);
    if (!edit_begin(pc, r, line, field, theme, id, secure, secure, numeric)) return;
    try edit_finish(b, pc, line, field, theme, spans, font, secure, caret_out, caret_index_out);
}

// The frames a shown native field needs. Android, Linux and Windows push every edit and
// caret move and wake the loop, so only the caret's blink needs one, at its next half-second
// edge: two a second instead of a full-rate redraw while the field holds focus. iOS and macOS
// draw their own caret and push each edit and caret move, so a slow poll is only a backstop
// for a change a platform does not report.
const CARET_HALF_S: f64 = 0.5;
const PUSHED_POLL_S: f64 = if (builtin.os.tag == .macos) 1 else 0.5;

fn field_frames(pc: *custom_paint.PaintContext) void {
    std.debug.assert(pc.now_s >= 0);
    if (pc.occluded() or !custom_shell.shows_caret(pc.handle)) return;
    if (comptime builtin.os.tag == .ios or builtin.os.tag == .macos) {
        std.debug.assert(PUSHED_POLL_S > 0);
        pc.request_redraw_after(PUSHED_POLL_S);
    } else {
        const wait = CARET_HALF_S - @mod(pc.now_s, CARET_HALF_S);
        std.debug.assert(wait > 0 and wait <= CARET_HALF_S);
        pc.request_redraw_after(wait);
    }
}

// Shows the editor and pulls its value into `field`; false when this window does not own
// it. A caller that draws the box after this draws this frame's value, so a first
// keystroke never shows the placeholder under it.
fn edit_begin(
    pc: *custom_paint.PaintContext,
    r: BoundsF,
    line: EditLine,
    field: *TextField,
    theme: *const Theme,
    id: u32,
    password: bool,
    secure: bool,
    numeric: bool,
) bool {
    std.debug.assert(id != 0); // 0 is the native editor's inactive sentinel
    std.debug.assert(line.h > 0);
    std.debug.assert(password or !secure); // only a password is ever masked
    const shown = pc.show_text_field(
        line.x,
        line.y,
        line.w,
        line.h,
        field.slice(),
        theme.font_size,
        theme.foreground,
        password,
        secure,
        numeric,
        id,
    );
    // A background window does not own the editor, so it neither animates a caret
    // nor reads the value (that would pull the other window's text into this one).
    if (!shown) return false;
    // Keep the whole box above a soft keyboard, not just the text line inside it.
    pc.focused_field_rect = .{ r.origin.x, r.origin.y, r.size.width, r.size.height };
    field_frames(pc);
    pull_value(pc, field);
    return true;
}

// The editor is read while drawing, after the view was built from the old value. A changed
// value asks for one more frame, so what the view derives from it (search results, a
// filtered list) catches up now instead of at the next caret blink or input.
fn pull_value(pc: *custom_paint.PaintContext, field: *TextField) void {
    var tmp: [field_size.BYTES]u8 = undefined;
    const value = pc.text_field_value(&tmp);
    defer std.crypto.secureZero(u8, &tmp); // the value may be a password
    std.debug.assert(value.len <= tmp.len);
    std.debug.assert(field.len <= field.buf.len);
    if (!std.mem.eql(u8, value, field.slice())) pc.request_redraw_after(0);
    field.set(value);
}

// Draws what the editor shows over the box: the overlay's text and caret, or on a
// native-painted backend the caret's place and the token colors.
fn edit_finish(
    b: *RenderBuilder,
    pc: *custom_paint.PaintContext,
    line: EditLine,
    field: *TextField,
    theme: *const Theme,
    spans: []const textarea_kit.TextSpan,
    font: ?[]const u8,
    secure: bool,
    caret_out: ?*[4]f32,
    caret_index_out: ?*usize,
) RenderError!void {
    std.debug.assert(line.h > 0);
    std.debug.assert(line.w >= 0);
    if (!custom_shell.text_field_native_paint) {
        const l = line;
        return draw_field_overlay(
            b,
            pc,
            l.x,
            l.y,
            l.w,
            l.h,
            field.slice(),
            &field.scroll,
            theme,
            spans,
            font,
            caret_out,
            caret_index_out,
        );
    }
    // draw_field_overlay never runs on a native-painted backend, so publish the
    // caret (byte offset + window-abs rect) from the native field itself for
    // anchoring a completion popup at the caret.
    if (caret_index_out) |ci| ci.* = custom_shell.text_field_caret();
    if (caret_out) |co| {
        if (custom_shell.text_field_caret_rect()) |cr| co.* = cr;
    }
    // A face of its own (a mono URL) needs the native editor too, colored tokens or not.
    if ((spans.len > 0 or font != null) and !secure) {
        // Native-painted backends (macOS) draw the text themselves, so the overlay
        // path can't reach it; hand the token colors to the native editor instead.
        // Flatten to the platform span type (no weight; native coloring is fg-only).
        var fs: [64]types.FieldSpan = undefined;
        var n: usize = 0;
        for (spans) |sp| {
            if (n >= fs.len) break;
            fs[n] = .{ .start = sp.start, .end = sp.end, .color = sp.color };
            n += 1;
        }
        pc.color_text_field(field.slice(), fs[0..n], theme.foreground, font, theme.font_size);
    }
}

// On a backend whose editor is state-only (no native control to float), the
// overlay's pixels are drawn here, where the text tooling lives: the live
// value, the selection band, and a blinking caret, scrolled to keep the
// caret inside the box and clipped to it.
fn draw_field_overlay(
    b: *RenderBuilder,
    pc: *custom_paint.PaintContext,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    value: []const u8,
    scroll: *f32,
    theme: *const Theme,
    spans: []const textarea_kit.TextSpan,
    font: ?[]const u8,
    caret_out: ?*[4]f32,
    caret_index_out: ?*usize,
) RenderError!void {
    std.debug.assert(!custom_shell.text_field_native_paint);
    // A hidden editor that lays the text out itself (Windows) does it in the face drawn here.
    custom_shell.text_field_face(font);
    // A secure field must never paint its plaintext; bullets carry the same
    // caret/selection offsets because the mask is per-codepoint.
    var mask_buf: [field_size.BYTES * 3]u8 = undefined;
    const secure = custom_shell.text_field_secure();
    const shown_value = if (secure)
        field_mask(value, &mask_buf)
    else
        value;
    var sty = label_render.Style{ .font_size = theme.font_size, .color = theme.foreground };
    if (font) |ff| sty.font_family = ff;
    // An empty value measures zero; a reference glyph keeps the caret's
    // vertical metrics stable while the field is empty.
    const m = label_render.measure(b, if (shown_value.len == 0) "M" else shown_value, sty);
    // A press or a drag in the box places the caret from the glyphs drawn last frame, so it
    // lands under the pointer at the scroll the user saw.
    try field_pointer_place(b, pc, x, y, w, h, value, shown_value, secure, sty, scroll.*);
    const caret = @min(mask_offset(value, custom_shell.text_field_caret(), shown_value), shown_value.len);
    const raw_sel = custom_shell.text_field_selection();
    const sel = [2]usize{
        mask_offset(value, raw_sel[0], shown_value),
        mask_offset(value, raw_sel[1], shown_value),
    };
    const caret_x = label_render.measure(b, shown_value[0..caret], sty).width;
    // The buffer's address names the field, as in g_field_pointer.
    const preedit = if (secure) "" else custom_shell.ime_preedit(@intFromPtr(value.ptr));
    const composed_w = if (preedit.len > 0) label_render.measure(b, preedit, sty).width else 0;
    const shift = field_scroll(scroll.*, caret_x + composed_w, m.width + composed_w, w);
    scroll.* = shift;
    const top = label_render.centered_top(y, h, m);
    const line_h = @max(m.ascent + m.descent, theme.font_size);
    const clip: [4]f32 = .{ x, y - 2, w, h + 4 }; // caret may stand taller than glyphs

    // Publish the caret (window-abs rect + raw byte offset) for anchoring a completion popup.
    if (caret_index_out) |ci| ci.* = custom_shell.text_field_caret();
    const caret_rect: [4]f32 = .{ x - shift + caret_x, top, 1.5, line_h };
    if (caret_out) |co| co.* = caret_rect;
    if (!secure) custom_shell.set_ime_spot(.{ .id = @intFromPtr(value.ptr), .rect = caret_rect });
    custom_shell.place_text_caret(caret_rect);

    const has_caret = custom_shell.shows_caret(pc.handle);
    if (has_caret and sel[0] != sel[1] and sel[1] <= shown_value.len) {
        // The textarea's selection recipe, so the two editors read as one family.
        var band_color = theme_resolve.mix(theme.background, theme.ring, 0.5);
        band_color.a = 0.30;
        const ax = label_render.measure(b, shown_value[0..sel[0]], sty).width;
        const bx = label_render.measure(b, shown_value[0..sel[1]], sty).width;
        var band = primitives.Quad.init(x - shift + ax, top, bx - ax, line_h);
        _ = band.set_background(band_color).set_clip_bounds(clip);
        try b.append_quad(band);
    }

    const caret_end = caret_rect[0] + composed_w;
    // Never colored token runs on a secure field: its plaintext must not leak, and the mask
    // offsets would not line up with the value's spans.
    const runs = if (secure) &.{} else spans;
    if (preedit.len > 0) {
        try draw_field_text(b, x - shift, top, shown_value[0..caret], sty, &.{}, clip);
        try draw_field_text(b, caret_rect[0], top, preedit, sty, &.{}, clip);
        try draw_field_text(b, caret_end, top, shown_value[caret..], sty, &.{}, clip);
        var line = primitives.Quad.init(caret_rect[0], top + line_h - 1, composed_w, 1);
        _ = line.set_background(theme.foreground).set_clip_bounds(clip);
        try b.append_quad(line);
    } else {
        try draw_field_text(b, x - shift, top, shown_value, sty, runs, clip);
    }

    if (has_caret and @mod(pc.now_s, 1.0) < 0.5) {
        var caret_q = primitives.Quad.init(caret_end, top, 1.5, line_h);
        _ = caret_q.set_background(theme.foreground).set_clip_bounds(clip);
        try b.append_quad(caret_q);
    }
}

fn draw_field_text(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    text: []const u8,
    sty: label_render.Style,
    spans: []const textarea_kit.TextSpan,
    clip: [4]f32,
) RenderError!void {
    const t0 = b.sprites.items.len;
    const color0 = b.color_sprites.items.len;
    if (spans.len > 0) {
        try render_field_runs(b, x, y, text, sty, spans);
    } else {
        _ = try label_render.render(b, x, y, text, sty);
    }
    inline for (.{ b.sprites.items[t0..], b.color_sprites.items[color0..] }) |run| for (run) |*sp| {
        sp.clip_bounds = theme_resolve.clip_intersect(sp.clip_bounds, clip);
    };
}

// The pointer in the focused one-line field. A press or a drag only records where it went;
// the next draw, which has the field's glyphs, turns that into a caret or a selection and
// hands it to the platform's editor. One field holds focus at a time, so one state serves.
const FieldPointer = struct {
    key: usize = 0, // the field it belongs to (its value buffer's address)
    window: usize = 0, // the window whose box took the press (its PaintContext's address)
    pending: ?FieldPress = null, // a press the next draw places
    held: bool = false, // the button is down since a press in the field
    drag_x: ?f32 = null, // where a held pointer is now (window points)
    anchor: usize = 0, // the value offset a press fixed, for a drag to extend from
    clicks: u8 = 0, // 1 caret, 2 word, 3 all
};
const FieldPress = struct { x: f32, shift: bool, clicks: u8 };
var g_field_pointer: FieldPointer = .{};

// The box's hitbox carries its window, so a press is placed only by that window's next draw.
fn field_point(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = y;
    const pc: *custom_paint.PaintContext = @ptrCast(@alignCast(ctx orelse return));
    const fp = &g_field_pointer;
    // The kit calls this on the press before it records the capture, and on each drag after.
    if (pc.drag_cb == &field_point and fp.held) {
        fp.drag_x = x;
    } else {
        // The window counts presses that follow one another, so the press that focused this
        // field (it fell on the idle box, before this hitbox was there) is the first.
        fp.clicks = if (custom_shell.touching()) 1 else @max(pc.press_run, 1);
        fp.held = true;
        fp.drag_x = null;
        fp.window = @intFromPtr(pc);
        fp.pending = .{ .x = x, .shift = custom_shell.current_shift_down(), .clicks = fp.clicks };
    }
    pc.request_redraw();
}

fn field_point_end(ctx: ?*anyopaque) void {
    _ = ctx;
    const fp = &g_field_pointer;
    fp.held = false;
    fp.drag_x = null;
}

// The boundary nearest `x` among `n` boundaries at increasing widths: a point in a glyph's
// right half goes after it. `width(ctx, i)` is the text's width up to boundary i.
fn nearest_boundary(
    n: usize,
    ctx: anytype,
    comptime width: fn (@TypeOf(ctx), usize) f32,
    x: f32,
) usize {
    std.debug.assert(n >= 1);
    if (x <= 0) return 0;
    if (x >= width(ctx, n - 1)) return n - 1;
    var lo: usize = 0; // width(lo) < x
    var hi: usize = n - 1; // width(hi) >= x
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (width(ctx, mid) < x) lo = mid else hi = mid;
    }
    const before = width(ctx, lo);
    const after = width(ctx, hi);
    std.debug.assert(before < x and x <= after);
    return if (x - before >= after - x) hi else lo;
}

test "a point maps to the nearest boundary: a glyph's right half goes after it" {
    const Mono = struct {
        fn w(advance: f32, i: usize) f32 {
            return advance * @as(f32, @floatFromInt(i));
        }
    };
    // Ten glyphs 8 wide: boundaries at 0, 8, 16, ... 80.
    try std.testing.expectEqual(@as(usize, 0), nearest_boundary(11, @as(f32, 8), Mono.w, -5));
    try std.testing.expectEqual(@as(usize, 0), nearest_boundary(11, @as(f32, 8), Mono.w, 3.9));
    try std.testing.expectEqual(@as(usize, 1), nearest_boundary(11, @as(f32, 8), Mono.w, 4));
    try std.testing.expectEqual(@as(usize, 5), nearest_boundary(11, @as(f32, 8), Mono.w, 41));
    try std.testing.expectEqual(@as(usize, 6), nearest_boundary(11, @as(f32, 8), Mono.w, 45));
    try std.testing.expectEqual(@as(usize, 10), nearest_boundary(11, @as(f32, 8), Mono.w, 500));
    // Empty text has the one place.
    try std.testing.expectEqual(@as(usize, 0), nearest_boundary(1, @as(f32, 8), Mono.w, 50));
}

test "a drag held past the right edge scrolls a step each frame until the text's end" {
    const Mono = struct {
        fn w(advance: f32, i: usize) f32 {
            return advance * @as(f32, @floatFromInt(i));
        }
    };
    // 100 glyphs 8 wide (800 of text) in a 200-wide box; the pointer is held 40 past its
    // right edge.
    const n: usize = 101;
    const box_w: f32 = 200;
    const past: f32 = box_w + 40;
    var shift: f32 = 0;
    var last: f32 = -1;
    var frames: usize = 0;
    while (frames < 100) : (frames += 1) {
        const at = nearest_boundary(n, @as(f32, 8), Mono.w, past + shift);
        const next = field_scroll(shift, Mono.w(8, at), Mono.w(8, n - 1), box_w);
        try std.testing.expect(next >= shift); // never back
        if (next == shift) break;
        last = shift;
        shift = next;
    }
    try std.testing.expectEqual(@as(f32, 600), shift); // the end shows, flush right
    try std.testing.expect(frames > 3 and frames < 30); // steps, not one jump, and it stops
    try std.testing.expect(last < shift);
}

// The start of each character in `text` and its end: the places a caret can stand.
fn char_bounds(text: []const u8, out: []u16) []u16 {
    std.debug.assert(out.len >= 1);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n + 1 < out.len) {
        out[n] = @intCast(i);
        n += 1;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @max(1, @min(len, text.len - i));
    }
    out[n] = @intCast(@min(i, text.len));
    return out[0 .. n + 1];
}

test "caret places are character starts and the end" {
    var buf: [16]u16 = undefined;
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 4, 5 }, char_bounds("a\u{4E2D}b", &buf));
    try std.testing.expectEqualSlices(u16, &.{0}, char_bounds("", &buf));
}

// A value offset for a place in the shown string: the same unless masked, where each
// character shows as one three-byte bullet.
fn unmask_offset(value: []const u8, shown_at: usize, masked: bool) usize {
    if (!masked) return @min(shown_at, value.len);
    var chars = shown_at / 3;
    var i: usize = 0;
    while (i < value.len and chars > 0) : (chars -= 1) {
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        i += @max(1, @min(len, value.len - i));
    }
    return i;
}

test "a bullet place maps back to the character it stands for" {
    // After two characters.
    try std.testing.expectEqual(@as(usize, 4), unmask_offset("a\u{4E2D}b", 6, true));
    try std.testing.expectEqual(@as(usize, 5), unmask_offset("a\u{4E2D}b", 99, true));
    try std.testing.expectEqual(@as(usize, 3), unmask_offset("abcdef", 3, false));
}

const FieldGlyphs = struct {
    b: *RenderBuilder,
    shown: []const u8,
    bounds: []const u16,
    sty: label_render.Style,
    fn width(self: *const FieldGlyphs, i: usize) f32 {
        return label_render.measure(self.b, self.shown[0..self.bounds[i]], self.sty).width;
    }
};

// Turns the pointer's press or drag into the field's caret or selection, and adds the box's
// pointer hitbox. `shift` is the scroll the field was last drawn at.
fn field_pointer_place(
    b: *RenderBuilder,
    pc: *custom_paint.PaintContext,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    value: []const u8,
    shown: []const u8,
    secure: bool,
    sty: label_render.Style,
    shift: f32,
) RenderError!void {
    std.debug.assert(w >= 0 and h >= 0);
    if (comptime !custom_shell.text_field_pointer) return;
    const fp = &g_field_pointer;
    const key = @intFromPtr(value.ptr);
    if (fp.key != key) fp.* = .{ .key = key };
    try pc.add_hitbox(.{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .on_point = field_point,
        .on_drag_end = field_point_end,
        // A finger that starts on the field may be scrolling what it is in; a held one selects.
        .hold_to_drag = is_web,
        .cursor = .text,
        .ctx = pc,
    });
    if (fp.window != @intFromPtr(pc)) return; // a press another window took is its own
    const dragging = fp.held and fp.drag_x != null and pc.drag_cb == &field_point;
    if (fp.pending == null and !dragging) return;
    var bounds_buf: [field_size.BYTES + 1]u16 = undefined;
    const glyphs = FieldGlyphs{
        .b = b,
        .shown = shown,
        .bounds = char_bounds(shown, &bounds_buf),
        .sty = sty,
    };
    if (fp.pending) |press| {
        fp.pending = null;
        const at = field_offset_at(&glyphs, value, secure, press.x - x + shift);
        const sel = custom_shell.text_field_selection();
        const caret_now = custom_shell.text_field_caret();
        const span: [2]usize = switch (press.clicks) {
            1 => .{ if (press.shift) (if (caret_now == sel[0]) sel[1] else sel[0]) else at, at },
            2 => if (secure) .{ 0, value.len } else text_words.around(u8, value, at),
            else => .{ 0, value.len },
        };
        fp.anchor = span[0];
        custom_shell.text_field_set_selection(span[0], span[1]);
    } else if (fp.clicks < 3) {
        const px = fp.drag_x.?;
        const at = field_offset_at(&glyphs, value, secure, px - x + shift);
        custom_shell.text_field_set_selection(fp.anchor, at);
        // Held past an edge, the text keeps scrolling under the pointer: the caret goes past
        // what shows and the scroll follows it, a step each frame until the pointer comes back.
        if (px < x or px > x + w) pc.request_redraw_after(AUTO_SCROLL_S);
    }
}

const AUTO_SCROLL_S: f64 = 0.05;

// The value offset for a point `local` across the field's text (0 at its start, scroll included).
fn field_offset_at(glyphs: *const FieldGlyphs, value: []const u8, secure: bool, local: f32) usize {
    const i = nearest_boundary(glyphs.bounds.len, glyphs, FieldGlyphs.width, local);
    const shown_at = glyphs.bounds[i];
    const at = unmask_offset(value, shown_at, secure);
    std.debug.assert(at <= value.len);
    return at;
}

// The scroll a one-line field keeps: last frame's, moved only as far as keeps the caret inside
// the box, and never past where the text's end would leave room on the right.
fn field_scroll(kept: f32, caret_x: f32, text_w: f32, box_w: f32) f32 {
    std.debug.assert(box_w >= 0);
    var s = kept;
    if (caret_x - s > box_w) s = caret_x - box_w;
    if (caret_x - s < 0) s = caret_x;
    s = std.math.clamp(s, 0, @max(0, text_w - box_w));
    std.debug.assert(s >= 0);
    return s;
}

test "a field's scroll moves only when the caret would leave the box" {
    // Text 1000 wide in a 300 box, scrolled to its end: a caret moved back inside the box
    // keeps the scroll; one moved past the left edge brings the text along to it.
    try std.testing.expectEqual(@as(f32, 700), field_scroll(700, 900, 1000, 300));
    try std.testing.expectEqual(@as(f32, 600), field_scroll(700, 600, 1000, 300));
    // Past the right edge it scrolls just enough.
    try std.testing.expectEqual(@as(f32, 50), field_scroll(0, 350, 1000, 300));
    // Short text never scrolls, and a kept scroll shrinks when the text gets shorter.
    try std.testing.expectEqual(@as(f32, 0), field_scroll(0, 100, 200, 300));
    try std.testing.expectEqual(@as(f32, 100), field_scroll(700, 400, 400, 300));
}

// Render `value` as base-colored text with `spans` recolored, left to right. Spans
// are expected sorted and non-overlapping; offsets are clamped to the value, and a
// span that starts before the pen (overlap/out-of-order) is skipped, so bad input
// degrades to plain text rather than misdrawing.
fn render_field_runs(
    b: *RenderBuilder,
    x: f32,
    top: f32,
    value: []const u8,
    base: label_render.Style,
    spans: []const textarea_kit.TextSpan,
) RenderError!void {
    var pen = x;
    var i: usize = 0; // byte cursor into value
    for (spans) |sp| {
        const s = @min(@as(usize, sp.start), value.len);
        const e = @min(@as(usize, sp.end), value.len);
        if (e <= s or s < i) continue;
        if (s > i) pen += try label_render.render(b, pen, top, value[i..s], base);
        var run = base;
        run.color = sp.color;
        run.weight = sp.weight;
        pen += try label_render.render(b, pen, top, value[s..e], run);
        i = e;
    }
    if (i < value.len) _ = try label_render.render(b, pen, top, value[i..], base);
}

// One U+2022 (3 bytes) per codepoint; a field's own size caps the buffer.
fn field_mask(value: []const u8, buf: *[field_size.BYTES * 3]u8) []const u8 {
    const dot = "\u{2022}";
    const n = std.unicode.utf8CountCodepoints(value) catch value.len;
    const count = @min(n, field_size.BYTES);
    var i: usize = 0;
    while (i < count) : (i += 1) @memcpy(buf[i * 3 .. i * 3 + 3], dot);
    return buf[0 .. count * 3];
}

// Map a byte offset in the real value onto the shown string: identity when
// unmasked, codepoints-times-three when bullets replaced the text.
fn mask_offset(value: []const u8, at: usize, shown: []const u8) usize {
    if (shown.ptr == value.ptr) return @min(at, shown.len);
    const clamped = @min(at, value.len);
    const n = std.unicode.utf8CountCodepoints(value[0..clamped]) catch clamped;
    return @min(n * 3, shown.len);
}

pub const TextInputOpts = struct {
    placeholder: []const u8 = "",
    // What a screen reader names the field when its name is drawn beside it, not inside it
    // (a form label above a field with no placeholder); never drawn. Empty uses the placeholder.
    a11y_label: []const u8 = "",
    size: Size = .default,
    focused: bool = false,
    invalid: bool = false, // draw the destructive error border
    frameless: bool = false, // skip the box (bg + border) for an inline/borderless field
    id: u32 = 1, // distinct per field so the singleton editor re-seeds on switch
    on_focus: ?callbacks.FocusFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
    // Optional token/syntax coloring of the value while editing (single-line
    // highlight, e.g. {{var}} in a URL). Offsets index the value's bytes and are
    // clamped to it; empty = plain foreground. Honored where the kit draws the text
    // (overlay backends, incl. Linux); native-painted fields (macOS/Windows) draw
    // plain until their native side adopts spans.
    spans: []const textarea_kit.TextSpan = &.{},
    // Window-abs caret rect [x,y,w,h] + the caret's byte offset, written every focused frame
    // (zeroed/untouched when unfocused), for anchoring a {{var}} completion popup at the caret
    // and reading the text before it. Like a node's rect_out: the value lands during render, so
    // the popup reads it the next frame. Overlay backends (Linux) only; native-painted fields
    // (macOS/Windows) leave them untouched until their native side reports the caret.
    caret_out: ?*[4]f32 = null,
    caret_index_out: ?*usize = null,
    // Editor overlay font; null keeps the theme UI font. A URL/code field passes a
    // mono family so the idle and editing text read as one.
    font_family: ?[]const u8 = null,
    // The text's size, idle and editing alike; null keeps the theme's. A field that must
    // match a platform's own (iOS search at 17pt) sets it.
    font_size: ?f32 = null,
    // Field kind. `.password` masks the value (bullets idle, a secure native editor
    // when focused - NSSecureTextField on macOS - and never reaches the clipboard);
    // `.number` rejects non-numeric keystrokes in the native editor. The eye toggle
    // (password) and steppers (number) render only when their handler is supplied.
    kind: input_kit.InputKind = .text,
    reveal: bool = false, // password: show the plaintext (caller-owned toggle state)
    on_reveal_toggle: ?callbacks.ToggleFn = null,
    on_increment: ?callbacks.ClickFn = null,
    on_decrement: ?callbacks.ClickFn = null,
    // What the field holds, for a soft keyboard (Android): its layout, suggestions and the
    // Return key's action. Desktop backends ignore it.
    keyboard: field_hint.Keyboard = .text,
    // A password manager may fill the field and offer to save what is typed into it. Turn it
    // off for a secret that is the app's own and no login (a recovery phrase, an invite link).
    password_manager: bool = true,
};

const TextInputSpec = struct {
    theme: *const Theme,
    field: *TextField,
    o: TextInputOpts,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *TextInputSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, input_kit.height_for(self.o.size));
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TextInputSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.id != 0);
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        // A size of its own rides on a copy of the theme, so every text path takes it.
        var sized = self.theme.*;
        if (self.o.font_size) |fs| sized.font_size = fs;
        const theme: *const Theme = &sized;
        // A field at its own size gets a line to fit; the theme's own keeps the usual one.
        const line_h = if (self.o.font_size) |fs| @max(EDITOR_H, @round(fs * 1.3)) else EDITOR_H;
        // The editor stops short of the eye or steppers, which keep their taps while it is up.
        const slot = input_kit.trailing_slot(.{
            .value = "",
            .kind = self.o.kind,
            .theme = theme,
            .on_reveal_toggle = self.o.on_reveal_toggle,
            .on_increment = self.o.on_increment,
            .on_decrement = self.o.on_decrement,
        });
        var line = edit_line(r, line_h);
        line.w = @max(0, line.w - slot);
        // A revealed password shows plaintext, so its focused editor is not secure.
        const secure = self.o.kind == .password and !self.o.reveal;
        // The editor's value comes in before the box is drawn, so the box draws it.
        var editing = false;
        if (self.o.focused) if (self.o.paint) |pc| {
            const numeric = self.o.kind == .number;
            field_hint.next = self.o.keyboard; // read when the backend raises its keyboard
            field_hint.password_manager = self.o.password_manager;
            const password = self.o.kind == .password;
            const id = self.o.id;
            editing = edit_begin(pc, r, line, self.field, theme, id, password, secure, numeric);
        };
        _ = try input_kit.render(b, r.origin.x, r.origin.y, r.size.width, .{
            .value = self.field.slice(),
            .placeholder = self.o.placeholder,
            .size = self.o.size,
            .kind = self.o.kind,
            .reveal = self.o.reveal,
            .focused = self.o.focused,
            .invalid = self.o.invalid,
            .frameless = self.o.frameless,
            .theme = theme,
            .paint = self.o.paint,
            .on_focus = self.o.on_focus,
            .on_reveal_toggle = self.o.on_reveal_toggle,
            .on_increment = self.o.on_increment,
            .on_decrement = self.o.on_decrement,
            .ctx = self.o.ctx,
        });
        if (!editing) return;
        const pc = self.o.paint.?;
        const o = self.o;
        try edit_finish(
            b,
            pc,
            line,
            self.field,
            theme,
            o.spans,
            o.font_family,
            secure,
            o.caret_out,
            o.caret_index_out,
        );
    }
};

// The show/hide eye of a password field is drawn inside the field's own leaf, so the leaf
// names it for the screen reader: a button over the eye's slot, which does what a tap does.
fn input_emit_eye(ctx: *anyopaque, r: BoundsF, sink: *semantics.Sink) void {
    const self: *TextInputSpec = @ptrCast(@alignCast(ctx));
    const flip = self.o.on_reveal_toggle orelse return;
    std.debug.assert(self.o.kind == .password);
    const slot = input_kit.trailing_slot(.{
        .value = "",
        .kind = .password,
        .theme = self.theme,
        .on_reveal_toggle = flip,
    });
    if (slot <= 0 or r.size.width < slot) return;
    sink.add(&.{
        .role = .button,
        .label = if (self.o.reveal) "Hide password" else "Show password",
        .actions = .{ .activate = flip, .ctx = self.o.ctx },
    }, .{
        .origin = .{ .x = r.origin.x + r.size.width - slot, .y = r.origin.y },
        .size = .{ .width = slot, .height = r.size.height },
    });
}

fn input_label(o: TextInputOpts) []const u8 {
    return if (o.a11y_label.len > 0) o.a11y_label else o.placeholder;
}

pub fn text_input(a: A, theme: *const Theme, field: *TextField, o: TextInputOpts) *Node {
    if (o.font_size) |fs| {
        std.debug.assert(fs > 0);
        std.debug.assert(std.math.isFinite(fs));
    }
    const spec = a.create(TextInputSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .field = field, .o = o };
    const n = node.leaf(a, TextInputSpec.measure, TextInputSpec.draw, spec);
    const secret = o.kind == .password and !o.reveal;
    // A copy: drawing pulls the editor's text into the field's buffer in place, and the tree
    // is read after that, so a slice of the buffer would read the new text with the old
    // text's length.
    const kept = secret or !semantics.building();
    const said: []const u8 = if (kept) "" else a.dupe(u8, field.slice()) catch "";
    return node.with_semantics(a, n, &.{
        .role = .text_field,
        .label = input_label(o),
        .value = said,
        .key = @intFromPtr(field),
        .flags = .{ .focused = o.focused, .sensitive = o.kind == .password, .masked = secret },
        .emit = if (o.kind == .password and o.on_reveal_toggle != null) input_emit_eye else null,
    });
}

// A click-to-edit text label: idle is a plain label, focused becomes an editable
// box driving the shared native editor. Shares TextField with text_input.
pub const EditableOpts = struct {
    placeholder: []const u8 = "",
    focused: bool = false,
    id: u32 = 1,
    on_focus: ?callbacks.FocusFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const TextEditableSpec = struct {
    theme: *const Theme,
    field: *TextField,
    o: EditableOpts,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, editable_kit.height_for());
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TextEditableSpec = @ptrCast(@alignCast(ctx));
        if (r.size.width <= 0) return;
        _ = try editable_kit.render(b, r.origin.x, r.origin.y, r.size.width, .{
            .value = self.field.slice(),
            .placeholder = self.o.placeholder,
            .focused = self.o.focused,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_focus = self.o.on_focus,
            .ctx = self.o.ctx,
        });
        if (self.o.focused) if (self.o.paint) |pc| {
            try edit_native(b, pc, r, self.field, self.theme, self.o.id, &.{}, null, false, false, null, null);
        };
    }
};

pub fn text_editable(a: A, theme: *const Theme, field: *TextField, o: EditableOpts) *Node {
    const spec = a.create(TextEditableSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .field = field, .o = o };
    return node.leaf(a, TextEditableSpec.measure, TextEditableSpec.draw, spec);
}

pub fn sidebar(a: A, theme: *const Theme, o: Sidebar) *Node {
    // Dupe the top-level item list: a `&.{...}` literal is a stack temporary;
    // each entry's static `children` slice stays valid as-is.
    var oo = o;
    oo.items = a.dupe(types.SidebarEntry, o.items) catch @panic("node arena oom");
    const spec = a.create(SidebarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = oo };
    return node.leaf(a, SidebarSpec.measure, SidebarSpec.draw, spec);
}

// A horizontal tab strip: closeable, reorderable tabs
// with an optional trailing + button. state is caller-owned and must keep a stable
// address (hitbox shims back-point into it); scroll_x is caller-owned too - the
// leaf clamps it and pans on a wheel-over.
pub const Tabbar = struct {
    tabs: []const tabbar_kit.TabItem,
    state: *tabbar_kit.TabBarState,
    scroll_x: *f32,
    active: usize = 0,
    height: f32 = 36,
    on_select: ?tabbar_kit.TabSelectFn = null,
    on_close: ?tabbar_kit.TabCloseFn = null,
    on_new: ?tabbar_kit.TabNewFn = null,
    on_move: ?tabbar_kit.TabMoveFn = null,
    on_pin: ?tabbar_kit.TabPinFn = null,
    on_context: ?tabbar_kit.TabContextFn = null,
    label_size: f32 = 0, // 0 = theme font size
    // Tab width bounds. Tabs shrink to fill the strip down to min_tab_w, then it
    // scrolls; they never grow past max_tab_w. Set min == max for a fixed tab
    // width (opening a tab never resizes the others; the strip just scrolls).
    min_tab_w: f32 = 120,
    max_tab_w: f32 = 220,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const TabbarSpec = struct {
    theme: *const Theme,
    o: Tabbar,
    a: A,
    // Each drawn tab as a tab named by its title and prefix ("List Posts, GET"), the active one
    // selected, and its close button as "Close List Posts". Read after draw, from its slots.
    fn emit(ctx: *anyopaque, r: BoundsF, sink: *semantics.Sink) void {
        const self: *TabbarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.tabs.len <= tabbar_kit.MAX_TABS);
        var k: usize = 0;
        while (tabbar_kit.shown_at(self.o.state, k)) |sh| : (k += 1) {
            if (sh.index >= self.o.tabs.len) continue;
            const tab = self.o.tabs[sh.index];
            const name = if (tab.prefix.len == 0) tab.title else std.fmt.allocPrint(self.a, "{s}, {s}", .{ tab.title, tab.prefix }) catch tab.title;
            const key = semantics.key_of(tab.id);
            sink.add(&.{
                .role = .tab,
                .label = name,
                .key = key,
                .flags = .{ .selected = sh.index == self.o.active },
                .actions = .{ .activate = tabbar_kit.select_click, .ctx = sh.select },
            }, BoundsF.init(sh.x, r.origin.y, sh.w, self.o.height));
            if (self.o.on_close == null or tab.pinned) continue;
            const size = tabbar_kit.CLOSE_SIZE;
            sink.add(&.{
                .role = .button,
                .label = std.fmt.allocPrint(self.a, "Close {s}", .{tab.title}) catch "Close",
                .key = key +% 1,
                .actions = .{ .activate = tabbar_kit.close_click, .ctx = sh.close },
            }, BoundsF.init(sh.close_x, r.origin.y + (self.o.height - size) / 2, size, size));
        }
        std.debug.assert(k <= tabbar_kit.MAX_TABS);
    }
    fn opts(self: *const TabbarSpec) tabbar_kit.TabBarOptions {
        return .{
            .tabs = self.o.tabs,
            .active = self.o.active,
            .theme = self.theme,
            .paint = self.o.paint,
            .on_select = self.o.on_select,
            .on_close = self.o.on_close,
            .on_new = self.o.on_new,
            .on_move = self.o.on_move,
            .on_pin = self.o.on_pin,
            .on_context = self.o.on_context,
            .ctx = self.o.ctx,
            .height = self.o.height,
            .scroll_x = self.o.scroll_x.*,
            .label_size = self.o.label_size,
            .min_tab_w = self.o.min_tab_w,
            .max_tab_w = self.o.max_tab_w,
        };
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *TabbarSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.o.height); // width fills; height pins
    }
    fn take_scroll(self: *const TabbarSpec, r: BoundsF, max: f32) void {
        std.debug.assert(max >= 0);
        if (self.o.paint) |pc| {
            const view: [4]f32 = .{ r.origin.x, r.origin.y, r.size.width, self.o.height };
            if (pc.pointer_over(view[0], view[1], view[2], view[3])) {
                self.o.scroll_x.* -= pc.wheel_across();
            }
            if (max > 0) pc.note_hscroll(view);
        }
        // Clamp unconditionally so a null-paint caller's stale offset can't stick.
        self.o.scroll_x.* = std.math.clamp(self.o.scroll_x.*, 0, max);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TabbarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.height > 0);
        std.debug.assert(self.o.tabs.len <= tabbar_kit.MAX_TABS);
        var o = self.opts();
        // Still rendered with no width, so the strip drops last frame's tabs and any drag.
        if (r.size.width <= 0) {
            _ = try tabbar_kit.render(b, r.origin.x, r.origin.y, 0, self.o.state, o);
            return;
        }
        const max = tabbar_kit.max_scroll_x(o, r.size.width);
        self.take_scroll(r, max);
        o.scroll_x = self.o.scroll_x.*;
        if (self.o.paint) |pc| {
            const view = .{ r.origin.x, r.origin.y, r.size.width, self.o.height };
            for ([_]u2{ 0, 2 }) |axis| pc.note_wheel(view, axis, o.scroll_x, max);
        }
        _ = try tabbar_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.o.state, o);
    }
};

test "a sidebar and a tab bar scroll under a finger, and not under a dialog" {
    var pc: custom_paint.PaintContext = undefined;
    pc.mouse_inside = true;
    pc.mouse_x = 50;
    pc.mouse_y = 20;
    pc.hover_suppressed = true; // as a finger's drag leaves it
    pc.wheel_by_finger = true;
    pc.hscroll_n = 0;
    pc.hit_clip = null;
    pc.last_over = .{};
    pc.over = .{};
    const items: [40]types.SidebarEntry = @splat(.{ .kind = .item, .id = "a", .label = "A" });
    var side_y: f32 = 0;
    var tab_x: f32 = 0;
    const side: SidebarSpec = .{ .theme = undefined, .o = .{
        .items = &items,
        .state = undefined,
        .scroll = &side_y,
        .paint = &pc,
    } };
    const bar: TabbarSpec = .{ .theme = undefined, .a = undefined, .o = .{
        .tabs = &.{},
        .state = undefined,
        .scroll_x = &tab_x,
        .paint = &pc,
    } };
    const box = BoundsF.init(0, 0, 100, 100);
    for ([_]bool{ true, false }, [_]f32{ 0, 30 }) |under_dialog, moved| {
        pc.block_hover = under_dialog;
        pc.wheel_dx = 0;
        pc.wheel_dy = -30;
        side.take_scroll(box);
        bar.take_scroll(box, 200);
        try std.testing.expectEqual(moved, side_y);
        try std.testing.expectEqual(0, tab_x); // the finger goes down
        pc.wheel_dx = -30;
        bar.take_scroll(box, 200);
        try std.testing.expectEqual(moved, tab_x);
        try std.testing.expectEqual(under_dialog, pc.hscroll_n == 0);
    }
}

pub fn tabbar(a: A, theme: *const Theme, o: Tabbar) *Node {
    // Dupe the item list: a `&.{...}` / app-scratch slice may not outlive draw.
    var oo = o;
    oo.tabs = a.dupe(tabbar_kit.TabItem, o.tabs) catch @panic("node arena oom");
    const spec = a.create(TabbarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = oo, .a = a };
    const n = node.leaf(a, TabbarSpec.measure, TabbarSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .none, .emit = TabbarSpec.emit });
}

const MENU_GAP: f32 = 6; // panel sits this far below the trigger

// The open dropdown menu, drawn in the overlay region, anchored below the trigger
// (its rect_out). The menu kit registers its own panel swallow-hitbox, so one
// full-window absorber underneath closes on an outside click (panel hitboxes are
// newer and win in their rect).
pub const MenuOverlay = struct {
    items: []const menu_kit.MenuEntry,
    state: *menu_kit.MenuState,
    trigger: *const [4]f32, // read at draw, after the trigger wrote it this frame
    view_y: f32 = 0, // body inset (content top) for edge-flip + clip
    view_h: f32 = 0, // content height; 0 disables vertical flip/clip
    min_width: f32 = 200, // panel floor; lower it for a menu that should hug short content
    hug: bool = false, // unmarked plain items left-align + don't pad the panel (short pickers)
    on_select: ?callbacks.SelectIdFn = null,
    on_dismiss: ?callbacks.ClickFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const MenuOverlaySpec = struct {
    theme: *const Theme,
    o: MenuOverlay,
    panel: [4]f32 = .{ 0, 0, 0, 0 }, // as draw placed it; the rows are in o.state

    // A modal list (what is behind it can't be reached while it is open, as with a finger),
    // escape or back its dismiss, and each row drawn: an item a button, a checkbox or radio
    // with its state, a submenu with whether it is open, a section label as a heading.
    fn emit(ctx: *anyopaque, _: BoundsF, sink: *semantics.Sink) void {
        const self: *MenuOverlaySpec = @ptrCast(@alignCast(ctx));
        const st = self.o.state;
        std.debug.assert(st.rows_len <= st.rows.len);
        if (self.panel[2] <= 0) return; // not drawn yet
        sink.add(&.{
            .role = .list,
            .flags = .{ .modal = true },
            .actions = .{ .dismiss = self.o.on_dismiss, .ctx = self.o.ctx },
        }, bounds_of(self.panel));
        for (st.rows[0..st.rows_len]) |*row| {
            const it = row.entry;
            var sem: semantics.Semantics = .{
                .role = switch (it.kind) {
                    .checkbox => .checkbox,
                    .radio => .radio,
                    .label => .heading,
                    else => .button,
                },
                .label = it.label,
                .value = it.shortcut,
                .key = semantics.key_of(it.id),
                .key_derived = true,
                .flags = .{ .disabled = it.disabled },
            };
            if (it.kind == .checkbox) sem.flags.checked = if (it.checked) .on else .off;
            if (it.kind == .radio) sem.flags.selected = it.checked;
            if (it.kind == .submenu) sem.flags.expanded = if (is_open(st, it.id)) .on else .off;
            if (row.shim) |sh| sem.actions = .{ .activate = menu_kit.activate, .ctx = @constCast(sh) };
            sink.add(&sem, bounds_of(row.rect));
        }
    }

    fn is_open(st: *const menu_kit.MenuState, id: []const u8) bool {
        for (st.open_path) |p| if (p.len > 0 and std.mem.eql(u8, p, id)) return true;
        return false;
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills the overlay; the panel anchors in draw
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *MenuOverlaySpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        const pc = o.paint orelse return;
        std.debug.assert(o.items.len > 0);
        std.debug.assert(r.size.width >= 0);
        const tg = o.trigger.*;
        // Outside-click absorber first; the panel's own hitboxes are newer and win.
        if (o.on_dismiss) |cb| try pc.add_hitbox(.{
            .x = 0,
            .y = 0,
            .w = r.size.width,
            .h = r.size.height,
            .on_click = cb,
            .ctx = o.ctx,
        });
        const body_end = .{ b.sprites.items.len, b.color_sprites.items.len };
        const mr = try menu_kit.render(b, tg[0], tg[1] + tg[3] + MENU_GAP, o.state, .{
            .items = o.items,
            .theme = self.theme,
            .paint = pc,
            .on_select = o.on_select,
            .ctx = o.ctx,
            .min_width = o.min_width,
            .hug = o.hug,
            .view_x = 0,
            .view_y = o.view_y,
            .view_w = r.size.width,
            .view_h = o.view_h,
        });
        self.panel = mr;
        mask_behind(b, body_end, mr);
    }
};

pub fn menu_overlay(a: A, theme: *const Theme, o: MenuOverlay) *Node {
    // Dupe the top-level entries: the page builds them on its stack each frame
    // (the .checked field reads live state). Submenu children, if any, are static.
    var oo = o;
    oo.items = a.dupe(menu_kit.MenuEntry, o.items) catch @panic("node arena oom");
    const spec = a.create(MenuOverlaySpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = oo };
    const n = node.leaf(a, MenuOverlaySpec.measure, MenuOverlaySpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .none, .emit = MenuOverlaySpec.emit });
}

// The whole Resizable demo as one leaf: a bordered card split left/right by a
// vertical divider, the right half split top/bottom by a horizontal one, a label
// centered in each region. One immediate-draw leaf is the faithful port - the
// T-junction tie-break needs sibling geometry the kit can't see on its own.
pub const ResizableSnap = struct {
    h_x: f32 = 0,
    h_w: f32 = 1,
    v_y: f32 = 0,
    v_h: f32 = 1,
};

pub const ResizableDemo = struct {
    h: *f32, // left/right split fraction (caller-owned)
    v: *f32, // top/bottom split of the right region
    snap: *ResizableSnap, // geometry the drag thunk maps a cursor point against
    height: f32 = 420,
    max_width: f32 = 640,
    on_resize_h: ?callbacks.DragFn = null,
    on_resize_v: ?callbacks.DragFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const ResizableDemoSpec = struct {
    theme: *const Theme,
    o: ResizableDemo,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *ResizableDemoSpec = @ptrCast(@alignCast(ctx));
        return SizeF.init(0, self.o.height); // width fills; height pins
    }
    fn rs_label(
        b: *RenderBuilder,
        theme: *const Theme,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        txt: []const u8,
    ) RenderError!void {
        std.debug.assert(w >= 0);
        std.debug.assert(h >= 0);
        const sty = label_render.Style{
            .font_size = 19,
            .weight = .semi_bold,
            .color = theme.foreground,
        };
        const m = label_render.measure(b, txt, sty);
        const lx = x + (w - m.width) / 2;
        const ly = y + (h - (m.ascent + m.descent)) / 2;
        _ = try label_render.render(b, lx, ly, txt, sty);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ResizableDemoSpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        if (r.size.width <= 0) return;
        const theme = self.theme;
        const aw = @min(r.size.width, o.max_width);
        const ah = o.height;
        const ax = r.origin.x;
        const ay = r.origin.y;
        std.debug.assert(aw > 0);
        std.debug.assert(ah > 0);
        var card = primitives.Quad.init(ax, ay, aw, ah);
        _ = card.set_background(theme.card)
            .set_corner_radius(theme.radius)
            .set_border_color(theme.border)
            .set_border_width(1);
        try b.append_quad(card);
        // Stash the area so the drag thunks can map a cursor point to a split.
        o.snap.* = .{ .h_x = ax, .h_w = aw, .v_y = ay, .v_h = ah };
        const sx = ax + aw * o.h.*;
        const rw = ax + aw - sx;
        const svy = ay + ah * o.v.*;
        try rs_label(b, theme, ax, ay, sx - ax, ah, "One");
        try rs_label(b, theme, sx, ay, rw, svy - ay, "Two");
        try rs_label(b, theme, sx, svy, rw, ay + ah - svy, "Three");
        // T-junction: the inner (vertical) divider wins; suppress the outer's hover.
        var outer_hov = false;
        if (o.paint) |p| {
            const inner_hov = resizable_kit.hovered(p, .vertical, sx, svy, rw);
            outer_hov = resizable_kit.hovered(p, .horizontal, sx, ay, ah) and !inner_hov;
        }
        _ = try resizable_kit.render(b, sx, ay, ah, .{
            .orientation = .horizontal,
            .kind = .line,
            .show_hover = outer_hov,
            .theme = theme,
            .paint = o.paint,
            .on_drag = o.on_resize_h,
            .ctx = o.ctx,
        });
        _ = try resizable_kit.render(b, sx, svy, rw, .{
            .orientation = .vertical,
            .kind = .line,
            .theme = theme,
            .paint = o.paint,
            .on_drag = o.on_resize_v,
            .ctx = o.ctx,
        });
    }
};

pub fn resizable_demo(a: A, theme: *const Theme, o: ResizableDemo) *Node {
    const spec = a.create(ResizableDemoSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    return node.leaf(a, ResizableDemoSpec.measure, ResizableDemoSpec.draw, spec);
}

// One queued toast. The layer stamps start_s on first render (a click callback has
// no frame clock) and the slot self-expires by the wall clock.
pub const ToastSlot = struct {
    active: bool = false,
    started: bool = false,
    start_s: f64 = 0,
    text: []const u8 = "", // a static literal; the layer borrows it across frames
    variant: toast_kit.ToastVariant = .default,
    // An action at the toast's right edge ("Undo"). Tapping it fires on_action and dismisses
    // the toast; a toast with an action stays up longer so there is time to reach it.
    action: []const u8 = "",
    on_action: ?callbacks.ClickFn = null,
    action_ctx: ?*anyopaque = null,
    // The post order: a later post carries a higher number. The iOS banner shows one message
    // at a time and picks the latest by it; 0 leaves it to the start order.
    seq: u32 = 0,
};

// The widest a desktop toast may be asked to be, whatever min_width and max_width say: a line
// longer than this is hard to read in a corner of the window.
pub const TOAST_W_LIMIT: f32 = 560;
const TOAST_GAP: f32 = 10;
const TOAST_MARGIN: f32 = 24;
const TOAST_ENTER: f64 = 0.18;
const TOAST_VIS: f64 = 2.6;
// A longer message stays up long enough to read: a second plus 60ms a byte (a character, in
// the ASCII most messages are), past the floor above and short of the action toast's time.
const TOAST_VIS_PER_BYTE: f64 = 0.06;
const TOAST_VIS_ACTION: f64 = 6.0;
const TOAST_EXIT: f64 = 0.22;

fn toast_icon(v: toast_kit.ToastVariant) icon_render.Icon {
    return switch (v) {
        .success => .check_circle,
        .destructive => .close_circle,
        .default => .bell,
    };
}

// The floating toast stack (bottom-right), drawn in the non-modal hud region. No
// hitboxes - dismiss is timer-only; keeps the loop ticking while any toast lives.
pub const Toasts = struct {
    slots: []ToastSlot, // caller-owned, cross-frame
    paint: ?*custom_paint.PaintContext = null,
    // Extra space reserved at the bottom of the hud region, so the stack floats
    // above a footer/status bar the hud draws over (the hud fills the whole window).
    // The bottom margin is then measured from the top of that reserved band.
    bottom_inset: f32 = 0,
    // Phone layout: a bottom-centered stack of the given width instead of the desktop
    // bottom-right corner.
    center: bool = false,
    // Every toast this wide (phones). Null sizes them by `sizing` below.
    width: ?f32 = null,
    // With no `width`: .fit makes each toast as wide as its text on one line, between min_width
    // and max_width, wrapping past max_width; .fixed makes every toast min_width wide. Both
    // widths are held to TOAST_W_LIMIT and to the window less its margins.
    sizing: ToastSizing = .fit,
    min_width: f32 = 280,
    max_width: f32 = 480,
};

pub const ToastSizing = enum { fit, fixed };

const ToastsSpec = struct {
    theme: *const Theme,
    o: Toasts,
    // What draw put where, for the screen reader (semantics are collected after the draw).
    shown: [16]Shown = undefined,
    shown_len: u8 = 0,

    const Shown = struct { t: *ToastSlot, rect: [4]f32, action: ?[4]f32 };

    // Each toast as a live text, read out when it appears, and its action as a button.
    fn emit(ctx: *anyopaque, _: BoundsF, sink: *semantics.Sink) void {
        const self: *ToastsSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.shown_len <= self.shown.len);
        for (self.shown[0..self.shown_len]) |*sh| {
            const live: semantics.Live = if (sh.t.variant == .destructive) .assertive else .polite;
            sink.add(&.{
                .role = .text,
                .label = sh.t.text,
                .key = @intFromPtr(sh.t),
                .flags = .{ .live = live },
            }, bounds_of(sh.rect));
            const ar = sh.action orelse continue;
            sink.add(&.{
                .role = .button,
                .label = sh.t.action,
                .key = @intFromPtr(sh.t) +% 1,
                .actions = .{ .activate = fire_toast_action, .ctx = sh.t },
            }, bounds_of(ar));
        }
    }
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0); // fills the hud region; positions in draw
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *ToastsSpec = @ptrCast(@alignCast(ctx));
        const pc = self.o.paint orelse return;
        std.debug.assert(self.o.slots.len <= 16);
        std.debug.assert(r.size.width >= 0);
        // Glyphs flush over every quad, so body text behind a toast bleeds through
        // its panel. Snapshot the body sprite count, then mask those glyphs per
        // toast rect (as select and tooltip do); toast glyphs land after body_end.
        const body_end = .{ b.sprites.items.len, b.color_sprites.items.len };
        var stack: f32 = 0;
        var any = false;
        self.shown_len = 0;
        for (self.o.slots) |*t| {
            if (!t.active) continue;
            if (!t.started) {
                t.start_s = pc.now_s;
                t.started = true;
            }
            const el = pc.now_s - t.start_s;
            const vis = toast_visible_s(t);
            var opacity: f32 = 1;
            var off: f32 = 0;
            if (el < TOAST_ENTER) {
                const e: f32 = @floatCast(el / TOAST_ENTER);
                const s = e * (2 - e);
                opacity = s;
                off = (1 - s) * 16;
            } else if (el < TOAST_ENTER + vis) {
                opacity = 1;
            } else if (el < TOAST_ENTER + vis + TOAST_EXIT) {
                const e: f32 = @floatCast((el - TOAST_ENTER - vis) / TOAST_EXIT);
                const s = e * (2 - e);
                opacity = 1 - s;
                off = s * 8;
            } else {
                t.active = false;
                continue;
            }
            any = true;
            const opts: toast_kit.ToastOptions = .{
                .title = t.text,
                .variant = t.variant,
                .icon = toast_icon(t.variant),
                .theme = self.theme,
                .opacity = opacity,
                .action = if (t.on_action != null) t.action else "",
            };
            const w = toast_width(b, &self.o, r.size.width, opts);
            const tx = if (self.o.center)
                (r.size.width - w) / 2
            else
                r.size.width - w - TOAST_MARGIN;
            const th = toast_kit.height(b, w, opts);
            const ty = r.size.height - self.o.bottom_inset - TOAST_MARGIN - th - stack + off;
            const sz = try toast_kit.render(b, tx, ty, w, opts);
            var action: ?[4]f32 = null;
            if (t.on_action != null) {
                const ar = toast_kit.action_rect;
                try pc.add_hitbox(.{ .x = ar[0], .y = ar[1], .w = ar[2], .h = ar[3], .on_click = fire_toast_action, .ctx = t });
                action = ar;
            }
            self.shown[self.shown_len] = .{ .t = t, .rect = .{ tx, ty, sz.width, sz.height }, .action = action };
            self.shown_len += 1;
            mask_behind(b, body_end, .{ tx, ty, sz.width, sz.height });
            stack += sz.height + TOAST_GAP;
        }
        if (any) pc.animating = true;
    }
};

// How long a toast stays up, past its fade in: longer for a longer message. The iOS banner
// holds by the same rule.
pub fn toast_visible_s(t: *const ToastSlot) f64 {
    if (t.on_action != null) return TOAST_VIS_ACTION;
    const n: f64 = @floatFromInt(t.text.len);
    const s = std.math.clamp(1.0 + n * TOAST_VIS_PER_BYTE, TOAST_VIS, TOAST_VIS_ACTION);
    std.debug.assert(s >= TOAST_VIS);
    std.debug.assert(s <= TOAST_VIS_ACTION);
    return s;
}

// The width of one toast in a stack `room` wide: the stack's given width, else by its sizing.
fn toast_width(b: *RenderBuilder, o: *const Toasts, room: f32, opts: toast_kit.ToastOptions) f32 {
    if (o.width) |w| return @max(1, @min(w, room));
    const hi = std.math.clamp(o.max_width, 1, TOAST_W_LIMIT);
    const lo = std.math.clamp(o.min_width, 1, hi);
    const want = switch (o.sizing) {
        .fit => std.math.clamp(toast_kit.natural_width(b, opts), lo, hi),
        .fixed => lo,
    };
    return @max(1, @min(want, room - TOAST_MARGIN * 2));
}

test "a toast keeps to the limit and the window whatever the stack asks" {
    var b: RenderBuilder = undefined; // a fixed or given width never measures text
    const opts: toast_kit.ToastOptions = .{ .title = "Saved", .theme = undefined };
    const eq = std.testing.expectEqual;
    const wide: Toasts = .{ .slots = &.{}, .sizing = .fixed, .min_width = 900, .max_width = 900 };
    const fixed: Toasts = .{ .slots = &.{}, .sizing = .fixed };
    const given: Toasts = .{ .slots = &.{}, .width = 700 };
    try eq(TOAST_W_LIMIT, toast_width(&b, &wide, 2000, opts));
    try eq(@as(f32, 280), toast_width(&b, &fixed, 2000, opts));
    try eq(200 - TOAST_MARGIN * 2, toast_width(&b, &fixed, 200, opts));
    try eq(@as(f32, 700), toast_width(&b, &given, 2000, opts));
}

// When a toast that is up has gone from the screen, its fade out done, on the frame clock
// (paint.now_s); null for a slot that is not up. An app drawing around the stack schedules
// its one redraw for then instead of copying the timing.
pub fn toast_end_s(t: *const ToastSlot) ?f64 {
    if (!t.active or !t.started) return null;
    const vis = toast_visible_s(t);
    // Bounds on the inputs, not on `end - start_s`: summing onto a large start_s rounds, so that
    // difference can land an ulp past the exact sum.
    std.debug.assert(vis <= TOAST_VIS_ACTION);
    const end = t.start_s + TOAST_ENTER + vis + TOAST_EXIT;
    std.debug.assert(end >= t.start_s);
    return end;
}

test "a control's a11y_label is what it is announced as, its drawn label otherwise" {
    const plain = mark_semantics(.checkbox, true, "Accept", .{});
    try std.testing.expectEqualStrings("Accept", plain.label);
    const named = mark_semantics(.checkbox, false, "", .{ .a11y_label = "get-post.toml" });
    try std.testing.expectEqualStrings("get-post.toml", named.label);
    try std.testing.expectEqual(semantics.key_of("get-post.toml"), named.key);
    try std.testing.expect(named.flags.checked == .off);
}

test "a field is announced by its a11y_label, else its placeholder" {
    try std.testing.expectEqualStrings("Search", input_label(.{ .placeholder = "Search" }));
    try std.testing.expectEqualStrings("Passphrase", input_label(.{ .a11y_label = "Passphrase" }));
    try std.testing.expectEqualStrings("Passphrase", input_label(.{ .placeholder = "x", .a11y_label = "Passphrase" }));
}

test "toasts read out as live text where they are drawn, and an action as a button" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    const testing_layout = @import("testing.zig");
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 800);
    defer t.deinit();
    t.begin(null);
    const Undo = struct {
        var hits: u32 = 0;
        fn hit(_: ?*anyopaque) void {
            hits += 1;
        }
    };
    var slots = [_]ToastSlot{
        .{ .active = true, .started = true, .text = "Saved" },
        .{ .active = true, .started = true, .text = "Deleted Production", .variant = .destructive, .action = "Undo", .on_action = Undo.hit },
    };
    const a = t.fc.arena;
    const n = toasts(a, &t.theme, .{ .slots = &slots });
    const spec: *ToastsSpec = @ptrCast(@alignCast(n.leaf_ctx)); // as its draw leaves it
    spec.shown[0] = .{ .t = &slots[0], .rect = .{ 100, 700, 280, 48 }, .action = null };
    spec.shown[1] = .{ .t = &slots[1], .rect = .{ 100, 640, 280, 48 }, .action = .{ 320, 650, 50, 28 } };
    spec.shown_len = 2;
    try t.layout(n);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 3), s.count);
    try std.testing.expectEqualStrings("Saved", s.string(s.elements[0].label));
    try std.testing.expect(s.elements[0].flags.live == .polite);
    try std.testing.expectEqualSlices(f32, &.{ 100, 700, 280, 48 }, &s.elements[0].rect);
    try std.testing.expectEqualStrings("Deleted Production", s.string(s.elements[1].label));
    try std.testing.expect(s.elements[1].flags.live == .assertive);
    try std.testing.expect(s.elements[2].role == .button);
    try std.testing.expectEqualStrings("Undo", s.string(s.elements[2].label));
    const undo = s.elements[2];
    try std.testing.expect(semantics.perform(&t.semantics_state, undo.id, .activate, undo.identity));
    try std.testing.expectEqual(@as(u32, 1), Undo.hits);
    try std.testing.expect(!slots[1].active);
}

test "a dialog reads as a modal named by its title, its text, then its buttons" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    const testing_layout = @import("testing.zig");
    var t = testing_layout.Layout.init(std.testing.allocator, 800, 600);
    defer t.deinit();
    t.begin(null);
    const Hit = struct {
        var deletes: u32 = 0;
        var dismisses: u32 = 0;
        fn delete(_: ?*anyopaque) void {
            deletes += 1;
        }
        fn dismiss(_: ?*anyopaque) void {
            dismisses += 1;
        }
    };
    const a = t.fc.arena;
    const behind = node.text(a, "Behind", .{});
    const dlg = dialog(a, &t.theme, .{
        .title = "Delete \"Get Post\"?",
        .description = "This can't be undone.",
        .actions = &.{
            .{ .label = "Cancel", .on_click = Hit.dismiss },
            .{ .label = "Delete", .variant = .destructive, .on_click = Hit.delete },
        },
        .on_dismiss = Hit.dismiss,
    });
    const spec: *DialogSpec = @ptrCast(@alignCast(dlg.leaf_ctx)); // as its draw leaves it
    spec.card = .{ 176, 225, 448, 150 };
    spec.placed.title = .{ 198, 247, 404, 20 };
    spec.placed.description = .{ 198, 273, 404, 18 };
    spec.placed.actions[0] = .{ 444, 317, 75, 36 };
    spec.placed.actions[1] = .{ 527, 317, 75, 36 };
    try t.layout(node.col(a, .{}, &.{ behind, dlg }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    const from = s.exposed_start();
    try std.testing.expectEqual(@as(u16, 5), s.count - from); // the text behind it is hidden
    try std.testing.expect(s.elements[from].role == .dialog);
    try std.testing.expectEqualStrings("Delete \"Get Post\"?", s.string(s.elements[from].label));
    try std.testing.expect(s.elements[from + 1].role == .heading);
    try std.testing.expectEqualStrings("This can't be undone.", s.string(s.elements[from + 2].label));
    const del = s.elements[from + 4];
    try std.testing.expectEqualStrings("Delete", s.string(del.label));
    try std.testing.expectEqualSlices(f32, &.{ 527, 317, 75, 36 }, &del.rect);
    try std.testing.expect(semantics.perform(&t.semantics_state, del.id, .activate, del.identity));
    try std.testing.expectEqual(@as(u32, 1), Hit.deletes);
    const box = s.elements[from];
    try std.testing.expect(semantics.perform(&t.semantics_state, box.id, .dismiss, box.identity));
    try std.testing.expectEqual(@as(u32, 1), Hit.dismisses);
}

test "an open menu reads as a modal list of its rows, each acting as its tap does" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    const testing_layout = @import("testing.zig");
    var t = testing_layout.Layout.init(std.testing.allocator, 800, 600);
    defer t.deinit();
    t.begin(null);
    const Pick = struct {
        var got: []const u8 = "";
        var closed: u32 = 0;
        fn select(_: ?*anyopaque, id: []const u8) void {
            got = id;
        }
        fn dismiss(_: ?*anyopaque) void {
            closed += 1;
        }
    };
    const items = [_]menu_kit.MenuEntry{
        .{ .id = "open", .label = "Open" },
        .{ .kind = .separator },
        .{ .kind = .checkbox, .id = "wrap", .label = "Wrap lines", .checked = true },
        .{ .id = "delete", .label = "Delete", .destructive = true },
        .{ .id = "move", .label = "Move", .disabled = true },
    };
    var st: menu_kit.MenuState = .{};
    const trigger = [4]f32{ 200, 100, 24, 24 };
    const a = t.fc.arena;
    const n = menu_overlay(a, &t.theme, .{ .items = &items, .state = &st, .trigger = &trigger, .on_select = Pick.select, .on_dismiss = Pick.dismiss });
    const spec: *MenuOverlaySpec = @ptrCast(@alignCast(n.leaf_ctx)); // as its draw leaves it
    spec.panel = .{ 200, 128, 200, 130 };
    const ids = [_]usize{ 0, 2, 3, 4 };
    for (ids, 0..) |i, k| {
        const y: f32 = 132 + @as(f32, @floatFromInt(k)) * 30;
        const live = !items[i].disabled;
        if (live) st.shims[st.shim_len] = .{ .on_select = Pick.select, .ctx = null, .id = items[i].id };
        st.rows[k] = .{ .entry = items[i], .rect = .{ 204, y, 192, 28 }, .shim = if (live) &st.shims[st.shim_len] else null };
        if (live) st.shim_len += 1;
    }
    st.rows_len = ids.len;
    try t.layout(node.col(a, .{}, &.{ node.text(a, "Behind", .{}), n }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    const from = s.exposed_start();
    try std.testing.expectEqual(@as(u16, 5), s.count - from); // the page behind is hidden
    try std.testing.expect(s.elements[from].role == .list);
    try std.testing.expectEqualStrings("Open", s.string(s.elements[from + 1].label));
    const wrap = s.elements[from + 2];
    try std.testing.expect(wrap.role == .checkbox and wrap.flags.checked == .on);
    const del = s.elements[from + 3];
    try std.testing.expectEqualStrings("Delete", s.string(del.label));
    try std.testing.expectEqualSlices(f32, &.{ 204, 192, 192, 28 }, &del.rect);
    try std.testing.expect(s.elements[from + 4].flags.disabled);
    try std.testing.expect(semantics.perform(&t.semantics_state, del.id, .activate, del.identity));
    try std.testing.expectEqualStrings("delete", Pick.got);
    const moved = s.elements[from + 4];
    try std.testing.expect(!semantics.perform(&t.semantics_state, moved.id, .activate, moved.identity));
    const list = s.elements[from];
    try std.testing.expect(semantics.perform(&t.semantics_state, list.id, .dismiss, list.identity));
    try std.testing.expectEqual(@as(u32, 1), Pick.closed);
}

test "a toast ends after its fade in, its time up and its fade out" {
    var t: ToastSlot = .{ .active = true, .started = true, .start_s = 10, .text = "Saved" };
    const plain: f64 = 10 + TOAST_ENTER + TOAST_VIS + TOAST_EXIT;
    try std.testing.expectEqual(@as(?f64, plain), toast_end_s(&t));
    t.on_action = fire_toast_action; // an action keeps it up longer
    const with_action: f64 = 10 + TOAST_ENTER + TOAST_VIS_ACTION + TOAST_EXIT;
    try std.testing.expectEqual(@as(?f64, with_action), toast_end_s(&t));
    t.started = false; // queued, not drawn yet: no end to wait for
    try std.testing.expectEqual(@as(?f64, null), toast_end_s(&t));
}

// The frame clock runs from boot, so start_s may be anything from 0 to days of uptime: every
// toast, plain or with an action, has an end, after it started, within its fade and time up.
test "toast_end_s holds for start times across the clock's range" {
    var prng = std.Random.DefaultPrng.init(0x70A57);
    const rng = prng.random();
    for (0..20_000) |i| {
        // Up to 1 s, 10 s, ... 10^7 s (about four months).
        const start = rng.float(f64) * std.math.pow(f64, 10, @floatFromInt(i % 8));
        var t: ToastSlot = .{ .active = true, .started = true, .start_s = start, .text = "Saved" };
        if (i % 2 == 0) t.on_action = fire_toast_action; // the 6 s action toasts
        const end = toast_end_s(&t).?;
        try std.testing.expect(end > start);
        const slack = end * std.math.floatEps(f64) * 4; // three roundings, each half an ulp of end
        try std.testing.expect(end - start <= TOAST_ENTER + TOAST_VIS_ACTION + TOAST_EXIT + slack);
    }
}

// The slot is caller-owned and lives across frames, so it is a stable click context.
fn fire_toast_action(ctx: ?*anyopaque) void {
    const t: *ToastSlot = @ptrCast(@alignCast(ctx.?));
    const cb = t.on_action orelse return;
    t.active = false;
    cb(t.action_ctx);
}

pub fn toasts(a: A, theme: *const Theme, o: Toasts) *Node {
    const spec = a.create(ToastsSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    const n = node.leaf(a, ToastsSpec.measure, ToastsSpec.draw, spec);
    return node.with_semantics(a, n, &.{ .role = .none, .emit = ToastsSpec.emit });
}

fn bounds_of(r: [4]f32) BoundsF {
    return .{ .origin = .{ .x = r[0], .y = r[1] }, .size = .{ .width = @max(r[2], 0), .height = @max(r[3], 0) } };
}

const TOOLTIP_DY: f32 = 34; // bubble baseline above the trigger
const TOOLTIP_PAD_X: f32 = 18; // matches the kit's horizontal padding (PAD_X * 2)

// A hover hint anchored above a trigger, drawn in the non-modal hud region. Shown
// only while the trigger rect is hovered; masks the body glyphs behind the bubble.
pub const TooltipOverlay = struct {
    text: []const u8,
    trigger: *const [4]f32, // the trigger's rect_out, read at draw
    paint: ?*custom_paint.PaintContext = null,
};

const TooltipOverlaySpec = struct {
    theme: *const Theme,
    o: TooltipOverlay,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *TooltipOverlaySpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.text.len > 0);
        std.debug.assert(r.size.width >= 0);
        const pc = self.o.paint orelse return;
        const tg = self.o.trigger.*;
        if (tg[2] <= 0 or !pc.is_hovered(tg[0], tg[1], tg[2], tg[3])) return;
        const sty = label_render.Style{
            .font_size = self.theme.font_size - 2,
            .weight = .medium,
            .color = self.theme.foreground,
        };
        const m = label_render.measure(b, self.o.text, sty);
        const tw = m.width + TOOLTIP_PAD_X;
        const tx = tg[0] + (tg[2] - tw) / 2;
        const ty = tg[1] - TOOLTIP_DY;
        const body_end = .{ b.sprites.items.len, b.color_sprites.items.len };
        const tip = try tooltip_kit.render(b, tx, ty, self.o.text, .{ .theme = self.theme });
        mask_behind(b, body_end, tip);
    }
};

pub fn tooltip_overlay(a: A, theme: *const Theme, o: TooltipOverlay) *Node {
    const spec = a.create(TooltipOverlaySpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    return node.leaf(a, TooltipOverlaySpec.measure, TooltipOverlaySpec.draw, spec);
}

const POPOVER_W: f32 = 300;
const POPOVER_H: f32 = 152;
const POPOVER_GAP: f32 = 6;
const POPOVER_PAD: f32 = 16;

// A floating panel anchored below a trigger (its rect_out), drawn in the overlay
// region. Like menu_overlay: a full-window dismiss absorber sits under the panel;
// an outside click closes. Draws its own title + description and masks the body.
pub const PopoverOverlay = struct {
    title: []const u8,
    description: []const u8 = "",
    trigger: *const [4]f32,
    view_y: f32 = 0, // body inset (content top) for the flip-above clamp
    view_h: f32 = 0, // content height; 0 disables the flip
    on_dismiss: ?callbacks.ClickFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const PopoverOverlaySpec = struct {
    theme: *const Theme,
    o: PopoverOverlay,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *PopoverOverlaySpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        const pc = o.paint orelse return;
        std.debug.assert(o.title.len > 0);
        std.debug.assert(r.size.width >= 0);
        const tg = o.trigger.*;
        if (o.on_dismiss) |cb| try pc.add_hitbox(.{
            .x = 0,
            .y = 0,
            .w = r.size.width,
            .h = r.size.height,
            .on_click = cb,
            .ctx = o.ctx,
        });
        // Keep x on-screen; flip above the trigger if there's no room below.
        const margin: f32 = 12;
        const px = std.math.clamp(tg[0], margin, @max(margin, r.size.width - POPOVER_W - margin));
        var py = tg[1] + tg[3] + POPOVER_GAP;
        if (o.view_h > 0 and py + POPOVER_H > (o.view_y + o.view_h) - margin) {
            py = @max(o.view_y, tg[1] - POPOVER_H - POPOVER_GAP);
        }
        const body_end = .{ b.sprites.items.len, b.color_sprites.items.len };
        const pr = try popover_kit.render(b, px, py, .{
            .theme = self.theme,
            .width = POPOVER_W,
            .height = POPOVER_H,
        });
        const title_sty = label_render.Style{
            .font_size = 14,
            .weight = .semi_bold,
            .color = self.theme.foreground,
        };
        const tx = pr[0] + POPOVER_PAD;
        _ = try label_render.render(b, tx, pr[1] + POPOVER_PAD, o.title, title_sty);
        if (o.description.len > 0) {
            const desc_sty = label_render.Style{
                .font_size = 12,
                .weight = .normal,
                .color = self.theme.muted_foreground,
            };
            _ = try label_render.render(b, tx, pr[1] + POPOVER_PAD + 22, o.description, desc_sty);
        }
        mask_behind(b, body_end, pr);
    }
};

pub fn popover_overlay(a: A, theme: *const Theme, o: PopoverOverlay) *Node {
    const spec = a.create(PopoverOverlaySpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    return node.leaf(a, PopoverOverlaySpec.measure, PopoverOverlaySpec.draw, spec);
}

// A modal panel sliding in from an edge, drawn in the overlay region. The caller
// owns the eased open_t; the leaf frosts the backdrop, scrims the body (the
// titlebar stays crisp via top_inset), and ticks the loop while mid-slide.
pub const Sheet = struct {
    side: sheet_kit.SheetSide = .right,
    size: f32 = 360,
    open_t: f32 = 1, // caller-eased slide progress 0..1
    top_inset: f32 = 0,
    title: []const u8 = "",
    description: []const u8 = "",
    scrim_alpha: f32 = 0.18,
    dismiss: bool = true, // wire the scrim outside-click only while opening/open
    on_close: ?callbacks.ClickFn = null,
    paint: ?*custom_paint.PaintContext = null,
    ctx: ?*anyopaque = null,
};

const SheetSpec = struct {
    theme: *const Theme,
    o: Sheet,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(0, 0);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *SheetSpec = @ptrCast(@alignCast(ctx));
        const o = self.o;
        const pc = o.paint orelse return;
        std.debug.assert(o.size > 0);
        std.debug.assert(r.size.width >= 0);
        if (o.open_t <= 0.001) return;
        const inset = o.top_inset;
        if (r.size.height - inset <= 100) return; // the kit asserts a min body height
        // Frost everything drawn so far; the renderer keeps the band crisp.
        pc.blur_modal = true;
        pc.backdrop_prims = @intCast(b.prims.items.len);
        pc.backdrop_sprites = @intCast(b.sprites.items.len);
        pc.backdrop_color = @intCast(b.color_sprites.items.len);
        // Body-only scrim (the title strip stays crisp + live), fading with open_t.
        var scrim = primitives.Quad.init(0, inset, r.size.width, r.size.height - inset);
        _ = scrim.set_background(.{ .r = 0, .g = 0, .b = 0, .a = o.scrim_alpha * o.open_t });
        try b.append_quad(scrim);
        if (o.dismiss) if (o.on_close) |cb| try pc.add_hitbox(.{
            .x = 0,
            .y = inset,
            .w = r.size.width,
            .h = r.size.height - inset,
            .on_click = cb,
            .ctx = o.ctx,
        });
        _ = try sheet_kit.render(b, r.size.width, r.size.height, .{
            .side = o.side,
            .size = o.size,
            .open_t = o.open_t,
            .top_inset = inset,
            .title = o.title,
            .description = o.description,
            .theme = self.theme,
            .paint = pc,
            .on_close = o.on_close,
            .ctx = o.ctx,
        });
        if (o.open_t < 0.999) pc.move(); // keep ticking mid-slide
    }
};

pub fn sheet(a: A, theme: *const Theme, o: Sheet) *Node {
    const spec = a.create(SheetSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = theme, .o = o };
    return node.leaf(a, SheetSpec.measure, SheetSpec.draw, spec);
}
