// The Node-tree DSL. Components are builder FUNCTIONS that return a *Node value;
// children are arena-owned slices passed as a nested literal. Foldable braces, no
// method chaining:
//
//   const body = col(a, .{ .gap = 16, .pad = 24 }, &.{
//       text(a, "Title", .{ .size = 22, .weight = .semi_bold }),
//       row(a, .{ .gap = 8 }, &.{
//           button_like,
//           spacer(a),
//       }),
//   });
//   try render(&eng, &b, &theme, body, viewport);
//
// Build a fresh tree into the per-frame arena each frame, lay out, draw, discard
// (the arena resets). The builders do the engine work; render() drives the passes.
// Text colour resolves at DRAW time from the theme, so builders stay theme-light;
// box bg/border are explicit Rgba (the caller already holds the theme).

const std = @import("std");
const fling_mod = @import("fling.zig");
// The pointer shapes a box can ask for while the pointer is over it.
pub const Cursor = custom_shell.CursorKind;
const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;
const custom_shell = @import("custom_shell.zig");
const layout = @import("layout.zig");
const tokens = @import("theme.zig");
const styles = @import("style.zig");
const geometry = @import("geometry.zig");
const color = @import("color.zig");
const primitives = @import("primitives.zig");
const types = @import("window/types.zig");
const text_system = @import("text_system.zig");
const label = @import("render/label.zig");
const builder = @import("render/builder.zig");
const callbacks = @import("callbacks.zig");
const paint = @import("window/paint.zig");
const debug = @import("debug.zig");
const semantics = @import("semantics.zig");

// Development-only (see debug.zig): one record per laid-out node, captured in draw_tree at
// its resolved absolute rect, then drawn as an overlay / dumped to the log after the tree.
const DbgRec = struct { x: f32, y: f32, w: f32, h: f32, depth: u16, kind: u8, text: []const u8, name: []const u8 };
var dbg_buf: [8192]DbgRec = undefined;
var dbg_n: usize = 0;

const Style = styles.Style;
const Length = styles.Length;
const Edges = styles.Edges;
const FlexDirection = styles.FlexDirection;
const LayoutEngine = layout.LayoutEngine;
const LayoutId = layout.LayoutId;
const MAX_DEPTH = layout.MAX_LAYOUT_DEPTH;
const Quad = primitives.Quad;
const Rgba = color.Rgba;
const Theme = types.Theme;
const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const SizeF = geometry.SizeF;
const BoundsF = geometry.BoundsF;
const A = std.mem.Allocator;

pub const FontWeight = text_system.FontWeight;

const Kind = enum { box, text, leaf };

// A kit component as a tree leaf. measure() sizes it (it carries `b` already, so
// no engine MeasureFunc needed); draw() paints it at the laid-out rect. ctx is the
// component's Options payload, arena-owned; the @ptrCast back to its real type
// lives only in the per-component adapter that paired these fns with it.
const LeafMeasure = *const fn (b: *RenderBuilder, ctx: *anyopaque) SizeF;
const LeafDraw = *const fn (b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void;

pub const Node = struct {
    kind: Kind,
    style: Style = .{},
    // box surface (a box with neither bg nor border draws nothing - layout only)
    bg: ?Rgba = null,
    // Fill swapped in while the pointer is over the box (ghost-button-style hover
    // for a composed clickable container); null = no hover feedback.
    hover_bg: ?Rgba = null,
    border: ?Rgba = null,
    radius: f32 = 0,
    border_width: f32 = 1,
    // text (colour resolved at draw: explicit override, else muted/foreground)
    text: []const u8 = "",
    // The text's family and weight, resolved once a frame by shape_node for every measure
    // and the draw (null: not resolved, as in layout_rects).
    font_id: ?text_system.FontId = null,
    color: ?Rgba = null,
    muted: bool = false,
    font_size: f32 = 14,
    weight: FontWeight = .normal,
    leaf_measure: ?LeafMeasure = null,
    leaf_draw: ?LeafDraw = null,
    leaf_ctx: *anyopaque = undefined,
    // The leaf's draw has no effect off screen: culled, it is skipped whole. Unset, a
    // leaf counts as having effects (focus, an editor, an animation clock) and still draws.
    leaf_pure: bool = false,
    // Whether anything in this subtree must still run off screen (a rect_out, a leaf that
    // is not pure); set by register_tree each frame, read by draw_culled.
    cull_walk: bool = false,
    // Buttons self-wire via their own paint option (for hover); this is for plain
    // boxes/leaves.
    on_click: ?callbacks.ClickFn = null,
    click_ctx: ?*anyopaque = null,
    // A text node clamps to one line with a trailing ellipsis instead of wrapping.
    truncate: bool = false,
    // Clip children to this node's box at draw time, WITHOUT the scroll viewport's layout override
    // (min-size 0 / natural-height child). Layout (incl. flex_grow) is unchanged, so a grow child
    // still fills the box; only what overflows the box is clipped. Use for a fixed/flex region whose
    // content must not bleed past its bounds (e.g. a resizable pane) but that still grows to fit.
    clip: bool = false,
    children: []const *Node = &.{},
    // nil until register; a stray draw before register then reads benign-empty
    // bounds instead of UB.
    id: LayoutId = LayoutId.nil,
    // The fields few nodes set, kept out of line so a frame of plain boxes and text
    // writes and walks less memory. In the frame arena with the node: never kept
    // across frames. Read through ext().
    extra: ?*const NodeExtra = null,

    pub fn ext(n: *const Node) *const NodeExtra {
        return n.extra orelse &no_extra;
    }
};

const no_extra: NodeExtra = .{};

pub const NodeExtra = struct {
    corner_radii: ?[4]f32 = null, // per-corner tl,tr,bl,br; overrides `radius` when set
    border_dash: [2]f32 = .{ 0, 0 }, // dash px, gap px; (0,0) = solid
    shadow: ?Shadow = null, // drawn under the box, in its shape
    // Empty = the label default (system font / theme default resolved by the
    // facade). Set to a registered family name to override per text node (mono).
    font_family: []const u8 = "",
    // Make this box draggable (e.g. a sidebar row): on_drag fires on press and each
    // pointer move with (x, y), on_drag_end on release, both with click_ctx. A drag
    // capture supersedes on_click, so do a plain-click action inside on_drag_end when
    // no movement happened (distinguish via a small threshold), the way the tabbar does.
    on_drag: ?*const fn (ctx: ?*anyopaque, x: f32, y: f32) void = null,
    on_drag_end: ?*const fn (ctx: ?*anyopaque) void = null,
    // Touch: runs instead of on_drag_end when the drag ends without being the box's (the
    // system took the touch, or it yielded to a scroll), so the box undoes what it began.
    on_drag_cancel: ?*const fn (ctx: ?*anyopaque) void = null,
    // Touch: a press that leaves the slop vertically early, before it moved across, goes to
    // the scroll under the box instead, as UIKit's scroll views hold a touch back.
    yield_vertical: bool = false,
    // Touch long-press (held still ~0.45s), with click_ctx; the release then skips on_click.
    on_long_press: ?callbacks.ClickFn = null,
    // A secondary (right) click, with click_ctx and where it landed, to open a context menu
    // there. It reaches the nearest box under the pointer that has one, past clickable kids.
    on_context: ?callbacks.PointFn = null,
    // A stable id recorded as "hovered" while the pointer is over this box; the
    // frame exposes the topmost one so a view can reveal-on-hover without a callback.
    hover_id: []const u8 = "",
    // The pointer's shape while this box is the topmost hitbox under it; null is the arrow.
    cursor: ?Cursor = null,
    // A label for the debug layout dump and overlay, so a node can be found by name.
    // Layout and drawing ignore it.
    name: []const u8 = "",
    ink_center: bool = false, // a text node centers its glyph ink in its box (Txt.ink_center)
    // Laid-out absolute rect written at draw; lets a container anchor an overlay
    // (menu/popover) to itself, the way the kit triggers expose their rect_out.
    rect_out: ?*[4]f32 = null,
    // Hides text-sprites drawn before this node (the body) behind its rect, so a
    // custom overlay's fill renders crisp without the frost a modal backdrop adds
    // (the quads-then-sprites renderer otherwise lets body text bleed over an
    // overlay's fill). The same mask the menu/select overlays apply internally.
    backdrop_mask: bool = false,
    // Blur what was drawn behind this box, inside its (rounded) rect: a translucent fill
    // then reads as frosted glass. Renderers without a blur draw it as a plain box.
    frost: bool = false,
    // This box and everything drawn after it cover all drawn before, text included: for an
    // overlay's scrim, which the text under it would otherwise show through.
    layer: bool = false,
    // A scroll viewport: clips its child to its box and offsets it by state.y.
    scroll: ?*ScrollState = null,
    scroll_bar: ScrollBar = .hidden,
    scroll_across: bool = false, // the scroll pans horizontally, by state.x
    // What a screen reader reads and does here; set only while the window collects semantics.
    semantics: ?*const semantics.Semantics = null,
    // A slide viewport (the navigator page transition): clips its children to its box
    // and offsets them horizontally by slide_px. The children are a row of full-width
    // pages, so a negative slide_px reveals the next page. null = not a slide.
    slide_px: ?f32 = null,
    // A push transition: two full-width pages [base, pushed]; the base parallaxes left and
    // dims while pushed slides in over it. The eased progress 0..1. null = not a parallax.
    parallax_t: ?f32 = null,
    // Android's predictive back: two full-width pages [under, top]; the top one drawn shrunk
    // and shifted (kit.navigator.peek_transform) over the one under, as a rounded card.
    peek: ?PeekDraw = null,
    // Draw the one child scaled about a pivot (see ScaledDraw): a sheet following Android's
    // predictive back. Input keeps the unscaled layout.
    scaled: ?ScaledDraw = null,
};

pub const ScaledDraw = struct {
    sx: f32,
    sy: f32,
    // The pivot, as fractions of the box.
    px: f32,
    py: f32,
    // Everything after the child's own first shape (its backing) keeps its shape: it is
    // scaled by sx both ways, from the backing's new top. A sheet's text stays unsquashed.
    keep_content: bool = false,
};

pub const PeekDraw = struct {
    scale: f32,
    dx: f32,
    dy: f32,
    radius: f32, // the card's corners
};

// Wrap a kit component as a leaf node. The component's adapter passes its measure
// + draw thunks + the arena-stored Options pointer; this is the only bridge.
pub fn leaf(a: A, m: LeafMeasure, d: LeafDraw, ctx: *anyopaque) *Node {
    return make(a, .{ .kind = .leaf, .leaf_measure = m, .leaf_draw = d, .leaf_ctx = ctx });
}

// A leaf whose draw has no effect that must run off screen (no hit box, focus, editor,
// animation clock or app state; caches it warms do not count), so a culled one is
// skipped instead of drawn and discarded.
pub fn leaf_pure(a: A, m: LeafMeasure, d: LeafDraw, ctx: *anyopaque) *Node {
    const n = leaf(a, m, d, ctx);
    n.leaf_pure = true;
    std.debug.assert(n.kind == .leaf);
    std.debug.assert(n.leaf_draw != null);
    return n;
}

// Terse container config, turned into an engine Style. `align` is a keyword, so the cross-axis
// field is `cross`. Spacing tokens (.gap = .md) read intent; `.px = N` escapes to
// an exact value. min/max_width feed the engine clamp (a fluid cell: .width=null
// + .min_width/.max_width to bound a flex/wrap track between two widths).
pub const Cfg = struct {
    gap: tokens.Spacing = .none,
    row_gap: ?tokens.Spacing = null,
    col_gap: ?tokens.Spacing = null,
    pad: tokens.Spacing = .none,
    grow: f32 = 0,
    // Shrink weight when the row/col overflows (CSS flex-shrink). Default 1 lets a
    // box give up space; 0 pins it at its natural size so siblings absorb the
    // overflow instead (e.g. a fixed action cluster while a label area shrinks).
    shrink: f32 = 1,
    // Flex-basis (main-axis start size before grow/shrink). null = auto (content).
    // basis = 0 with grow lets siblings split the row EQUALLY regardless of content
    // (two content-based grow cells otherwise drift by their content width).
    basis: ?f32 = null,
    width: ?f32 = null,
    height: ?f32 = null,
    min_width: ?f32 = null,
    max_width: ?f32 = null,
    wrap: bool = false,
    grid_cols: ?tokens.GridCols = null,
    justify: styles.JustifyContent = .flex_start,
    cross: styles.AlignItems = .stretch,
    bg: ?Rgba = null,
    hover_bg: ?Rgba = null,
    border: ?Rgba = null,
    radius: f32 = 0,
    // Per-corner radius (tl, tr, bl, br); overrides `radius` when set. For a bottom-
    // rounded footer / top-rounded header flush inside a rounded card.
    radii: ?[4]f32 = null,
    border_width: f32 = 1,
    border_dash: [2]f32 = .{ 0, 0 }, // dash px, gap px; (0,0) = solid border
    shadow: ?Shadow = null, // a soft drop shadow in the box's shape
    on_click: ?callbacks.ClickFn = null,
    click_ctx: ?*anyopaque = null,
    on_drag: ?*const fn (ctx: ?*anyopaque, x: f32, y: f32) void = null,
    on_drag_end: ?*const fn (ctx: ?*anyopaque) void = null,
    on_drag_cancel: ?*const fn (ctx: ?*anyopaque) void = null,
    yield_vertical: bool = false,
    on_long_press: ?callbacks.ClickFn = null,
    on_context: ?callbacks.PointFn = null,
    hover_id: []const u8 = "",
    // The pointer's shape while this box is the topmost hitbox under it (desktop): `.text`
    // for a box that is pressed to edit text. null is the default arrow.
    cursor: ?Cursor = null,
    rect_out: ?*[4]f32 = null,
    // Crisp custom overlay: mask body text-sprites behind this box (see Node).
    backdrop_mask: bool = false,
    // Frosted glass behind this box; see NodeExtra.frost.
    frost: bool = false,
    // Starts a z-order layer here; see NodeExtra.layer.
    layer: bool = false,
    // Clip children to this box at draw time (layout/grow unchanged); see Node.clip.
    clip: bool = false,
    // Shows up in the debug layout dump and overlay; see docs/debugging.md.
    name: []const u8 = "",
    // What a screen reader reads and does with this box (role, label, state, key). Read only
    // while a screen reader is on; see docs/semantics.md. Copied, so a `&.{...}` literal is fine.
    semantics: ?*const semantics.Semantics = null,
};

// A soft drop shadow in the box's shape: `blur` is how far its edge fades each way, `y`
// how far down it falls.
pub const Shadow = struct {
    color: Rgba,
    blur: f32,
    y: f32 = 0,
};

pub const Txt = struct {
    size: f32 = 14,
    weight: FontWeight = .normal,
    muted: bool = false,
    color: ?Rgba = null,
    // Clamp to one line with a trailing ellipsis instead of wrapping.
    truncate: bool = false,
    // Center the glyph ink across the text's box instead of its advance width: for a
    // short label centered in a badge or avatar, where side bearings would leave it off
    // center (a "P" carries more space on its left than a "W" on its right).
    ink_center: bool = false,
    // Override the font family for this text (e.g. a mono family for code/URLs).
    // Empty inherits the theme's font_family (resolved by the facade).
    font_family: []const u8 = "",
    // A screen reader announces it as a heading (and can jump between headings).
    heading: bool = false,
};

const heading_semantics: semantics.Semantics = .{ .role = .heading };

// Shift glyph sprites so their ink is centered across [x, x + w]. Each glyph's sprite pads
// its ink by the same margin on both sides, so the sprites' span shares the ink's center.
// Vertically the label already centers the ink (by ink ascent), so only x moves.
fn center_ink(sprites: []primitives.MonochromeSprite, x: f32, w: f32) void {
    if (sprites.len == 0) return;
    var x0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    for (sprites) |sp| {
        x0 = @min(x0, sp.position[0]);
        x1 = @max(x1, sp.position[0] + sp.size[0]);
    }
    const dx = (x + w / 2) - (x0 + x1) / 2;
    for (sprites) |*sp| sp.position[0] += dx;
}

fn style_of(cfg: Cfg, dir: FlexDirection) Style {
    return .{
        .flex_direction = dir,
        .flex_wrap = if (cfg.wrap) .wrap else .no_wrap,
        .justify_content = cfg.justify,
        .align_items = cfg.cross,
        .flex_grow = cfg.grow,
        .flex_shrink = cfg.shrink,
        .flex_basis = if (cfg.basis) |b| .{ .px = b } else .auto,
        .width = if (cfg.width) |w| .{ .px = w } else .auto,
        .height = if (cfg.height) |h| .{ .px = h } else .auto,
        .min_width = if (cfg.min_width) |w| .{ .px = w } else .auto,
        .max_width = if (cfg.max_width) |w| .{ .px = w } else .auto,
        .row_gap = .{ .px = (cfg.row_gap orelse cfg.gap).resolve() },
        .column_gap = .{ .px = (cfg.col_gap orelse cfg.gap).resolve() },
        .padding = Edges(Length).all(.{ .px = cfg.pad.resolve() }),
        .grid_cols = cfg.grid_cols,
    };
}

// A per-frame arena create is the alloc strategy; OOM on a per-frame arena is a
// programmer error (under-sized arena), so panic rather than thread !T through
// every builder and pollute the call-site literal with `try`.
fn make(a: A, n: Node) *Node {
    const p = a.create(Node) catch @panic("node arena oom");
    p.* = n;
    return p;
}

// The out-of-line fields in the arena, for a node that sets at least one of them:
// the builders test their options first, so most nodes carry no extra at all.
fn extra_of(a: A, e: NodeExtra) *const NodeExtra {
    const p = a.create(NodeExtra) catch @panic("node arena oom");
    p.* = e;
    std.debug.assert(p != &no_extra);
    std.debug.assert(!std.meta.eql(p.*, no_extra));
    return p;
}

// A semantics pointer from an options literal points at a stack temporary; keep a copy in the
// arena, and none at all while the window is not collecting.
fn own_semantics(
    a: A,
    s: ?*const semantics.Semantics,
    click_ctx: ?*anyopaque,
) ?*const semantics.Semantics {
    const src = s orelse return null;
    if (!semantics.building()) return null;
    const p = a.create(semantics.Semantics) catch @panic("node arena oom");
    p.* = src.*;
    p.actions = semantics.with_default_ctx(src.actions, click_ctx);
    std.debug.assert(p != src);
    std.debug.assert(p.role == src.role);
    return p;
}

// Attach semantics to a node a builder already made (a kit leaf): a no-op while the window is
// not collecting, so the caller passes its literal unconditionally.
pub fn with_semantics(a: A, n: *Node, s: *const semantics.Semantics) *Node {
    if (!semantics.building()) return n;
    var e = n.ext().*;
    e.semantics = own_semantics(a, s, null);
    n.extra = extra_of(a, e);
    std.debug.assert(n.ext().semantics != null);
    return n;
}

// A `&.{...}` children literal is a stack temporary that dies with the caller's
// expression; dupe into the arena so the returned node owns it (else it dangles).
fn own_kids(a: A, kids: []const *Node) []const *Node {
    return a.dupe(*Node, kids) catch @panic("node arena oom");
}

// Whether a box sets any field that lives in NodeExtra. Empty strings count as unset
// whatever their address, so a plain row allocates nothing beyond its Node.
fn box_has_extra(cfg: *const Cfg) bool {
    // A field added to either struct must be weighed here: Cfg fields that land in
    // NodeExtra need a term below, or the box drops them.
    comptime std.debug.assert(@typeInfo(NodeExtra).@"struct".field_names.len == 26);
    comptime std.debug.assert(@typeInfo(Cfg).@"struct".field_names.len == 40);
    const dash = cfg.border_dash[0] != 0 or cfg.border_dash[1] != 0;
    const drag = cfg.on_drag != null or cfg.on_drag_end != null or cfg.on_drag_cancel != null;
    const draw = cfg.radii != null or dash or cfg.shadow != null or cfg.frost or cfg.layer;
    const touch = drag or cfg.yield_vertical or cfg.on_long_press != null or cfg.on_context != null;
    const tags = cfg.hover_id.len > 0 or cfg.name.len > 0 or cfg.rect_out != null or
        cfg.cursor != null;
    const read = cfg.semantics != null and semantics.building();
    return draw or touch or tags or read or cfg.backdrop_mask;
}

fn box(a: A, dir: FlexDirection, cfg: Cfg, kids: []const *Node) *Node {
    // Built in place in the arena: a Node is a few hundred bytes, and a table writes
    // tens of thousands a frame.
    const n = a.create(Node) catch @panic("node arena oom");
    n.* = .{
        .kind = .box,
        .style = style_of(cfg, dir),
        .bg = cfg.bg,
        .hover_bg = cfg.hover_bg,
        .border = cfg.border,
        .radius = cfg.radius,
        .border_width = cfg.border_width,
        .on_click = cfg.on_click,
        .click_ctx = cfg.click_ctx,
        .clip = cfg.clip,
        .children = own_kids(a, kids),
    };
    if (box_has_extra(&cfg)) n.extra = extra_of(a, .{
        .corner_radii = cfg.radii,
        .border_dash = cfg.border_dash,
        .shadow = cfg.shadow,
        .on_drag = cfg.on_drag,
        .on_drag_end = cfg.on_drag_end,
        .on_drag_cancel = cfg.on_drag_cancel,
        .yield_vertical = cfg.yield_vertical,
        .on_long_press = cfg.on_long_press,
        .on_context = cfg.on_context,
        .hover_id = cfg.hover_id,
        .cursor = cfg.cursor,
        .rect_out = cfg.rect_out,
        .backdrop_mask = cfg.backdrop_mask,
        .frost = cfg.frost,
        .layer = cfg.layer,
        .name = cfg.name,
        .semantics = own_semantics(a, cfg.semantics, cfg.click_ctx),
    });
    std.debug.assert(n.children.len == kids.len);
    std.debug.assert(n.ext().rect_out == cfg.rect_out);
    return n;
}

pub fn col(a: A, cfg: Cfg, kids: []const *Node) *Node {
    return box(a, .column, cfg, kids);
}

pub fn row(a: A, cfg: Cfg, kids: []const *Node) *Node {
    return box(a, .row, cfg, kids);
}

// Z-stack: children overlap at the same full box, drawn in order (last on top).
// For layered overlays, e.g. a dropdown menu above an open modal.
pub fn layers(a: A, kids: []const *Node) *Node {
    return make(a, .{
        .kind = .box,
        .style = .{ .layers = true, .flex_grow = 1 },
        .children = own_kids(a, kids),
    });
}

// Greedy wrap row: children size themselves and wrap by width. For a fixed or
// responsive column count, use grid_cols instead.
pub fn grid(a: A, cfg: Cfg, kids: []const *Node) *Node {
    var c = cfg;
    c.wrap = true;
    return box(a, .row, c, kids);
}

// Responsive column grid: N equal tracks resolved from the container width
// (spec.base + breakpoint overrides). Unlike grid(), the column count is fixed
// per breakpoint, not greedy; wrap is implied and each child fills one track.
pub fn grid_cols(a: A, spec: tokens.GridCols, cfg: Cfg, kids: []const *Node) *Node {
    var c = cfg;
    c.wrap = true;
    c.grid_cols = spec;
    return box(a, .row, c, kids);
}

pub fn text(a: A, s: []const u8, o: Txt) *Node {
    const n = a.create(Node) catch @panic("node arena oom"); // in place, as box
    n.* = .{
        .kind = .text,
        .text = s,
        .font_size = o.size,
        .weight = o.weight,
        .muted = o.muted,
        .color = o.color,
        .truncate = o.truncate,
    };
    const heading = o.heading and semantics.building();
    if (o.ink_center or o.font_family.len > 0 or heading) {
        n.extra = extra_of(a, .{
            .ink_center = o.ink_center,
            .font_family = o.font_family,
            .semantics = if (heading) &heading_semantics else null,
        });
    }
    std.debug.assert(n.text.ptr == s.ptr);
    std.debug.assert(n.ext().font_family.len == o.font_family.len);
    return n;
}

pub fn spacer(a: A) *Node {
    return make(a, .{ .kind = .box, .style = .{ .flex_grow = 1 } });
}

// Caller-owned scroll position; the scroll node clamps it to the content each
// frame. Keep one per scroll region in your state, like the other kit states.
// vel/t back the iOS flick momentum + rubber-band spring (unused elsewhere).
pub const ScrollState = struct {
    y: f32 = 0,
    x: f32 = 0, // a horizontal scroll's offset (ScrollOpts.axis = .horizontal); y stays 0 there
    vel: f32 = 0, // points/sec, the coast velocity a flick leaves behind
    t_prev_s: f64 = 0, // previous frame's time, for the momentum/spring dt
    // The viewport height draw_scroll laid out last frame (0 until first draw).
    // A consumer building thousands of uniform rows windows them to y..y+viewport_h
    // (real rows for the visible slice, spacers for the rest) instead of building
    // nodes the clip would discard - and stays under the layout children cap.
    viewport_h: f32 = 0,
    // iOS: a resting scroll inside (0, snap_top) settles to whichever end is nearer, as a
    // large title never stops half collapsed. cupertino.nav_bar's .large style sets it.
    snap_top: f32 = 0,
    // Set by virtual_list: the content was built for last frame's offset, so a frame that
    // moves the offset or resizes the viewport asks for one more to build the rows now shown.
    // Never cleared: the state belongs to that one list for its life.
    windowed: bool = false,
    // Where the content ended last frame: the largest y (the soft keyboard adds what it covers),
    // the height left above the keyboard, and whether y was there. Content that fits is at its
    // end wherever y is.
    end_y: f32 = 0,
    usable_h: f32 = 0,
    at_end: bool = false,
    seen_y: f32 = 0, // y as last drawn: another y now is the app's own jump
    jumped: bool = false, // by a jump to a row, until the next draw: new rows don't pull it down
    // While at the end, stay there as the content or the viewport changes size.
    follow_end: bool = false,
    // Android and the web: the coast a release left (fling.zig), and the touch that last dragged
    // this scroll, which claims that touch's release velocity once.
    fling: fling_mod.Fling = .{},
    edge: fling_mod.Edge = .{}, // the stretch at either end (Android 12 and later)
    drag_seq: u32 = 0,
    dragged: bool = false,
    past_end: bool = false, // an iPhone's browser: pulled or coasted beyond an end
};

// hidden: wheel-scrollable but no thumb drawn. auto: thumb shows while overflowing.
pub const ScrollBar = enum { hidden, auto };

// Which way a scroll pans: down its content (the default), or across a row wider than it.
pub const ScrollAxis = enum { vertical, horizontal };

pub const ScrollOpts = struct {
    grow: f32 = 0,
    width: ?f32 = null,
    height: ?f32 = null,
    bg: ?Rgba = null,
    bar: ScrollBar = .hidden,
    axis: ScrollAxis = .vertical,
};

// A scroll viewport around `child`. The child keeps its natural size along the axis
// (flex_shrink 0, never squashed to the viewport); the node clips it to its own
// box, offsets by state.y (or state.x across), takes the wheel or a finger's drag
// along its axis when hovered, and (bar = .auto) draws a thumb once it overflows.
pub fn scroll(a: A, state: *ScrollState, o: ScrollOpts, child: *Node) *Node {
    child.style.flex_shrink = 0;
    const across = o.axis == .horizontal;
    const cfg = Cfg{ .grow = o.grow, .width = o.width, .height = o.height };
    var style = style_of(cfg, if (across) .row else .column);
    // A scroll viewport clips its child, so it may shrink below the child's size on its
    // axis (CSS overflow:scroll implies min-size:0 on the scroll axis). Without this its
    // min-content size is the child's, so a bounded ancestor can't bound it and the
    // content overflows the container instead of scrolling within it.
    if (across) style.min_width = .{ .px = 0 } else style.min_height = .{ .px = 0 };
    const n = make(a, .{
        .kind = .box,
        .style = style,
        .bg = o.bg,
        .extra = extra_of(a, .{ .scroll = state, .scroll_bar = o.bar, .scroll_across = across }),
        .children = own_kids(a, &.{child}),
    });
    std.debug.assert(n.ext().scroll == state);
    std.debug.assert(n.children.len == 1);
    return n;
}

pub const SlideOpts = struct {
    // The viewport (page) width: the box clips to it and each child is pinned to it,
    // so the full-width pages line up side by side.
    width: f32,
    // Horizontal offset applied to the children before clipping; -i*width shows the
    // i-th child (the navigator slides between 2, the carousel pages across N).
    dx: f32,
};

// A horizontal slide viewport: a row of full-width page children, clipped to a
// `width`-wide box and offset by `dx`. Each child is pinned to `width` and never
// shrinks, so the pages line up and dx slides between them (the navigator transition
// uses 2; the carousel uses N). The box fills its height; the row's cross-stretch
// sizes the pages to it.
pub fn slide(a: A, o: SlideOpts, kids: []const *Node) *Node {
    std.debug.assert(o.width > 0); // the clip + the children's pinned width need a real page width
    std.debug.assert(kids.len >= 1); // a slide needs at least one page
    for (kids) |k| {
        k.style.width = .{ .px = o.width };
        k.style.flex_shrink = 0;
    }
    return make(a, .{
        .kind = .box,
        .style = style_of(.{ .grow = 1, .width = o.width }, .row),
        .extra = extra_of(a, .{ .slide_px = o.dx }),
        .children = own_kids(a, kids),
    });
}

// A push-transition viewport: two full-width pages [base, pushed] laid side by side (the
// slide layout), but drawn with the native iOS push - the base parallaxes left and dims
// while pushed slides in over it. `t` is the eased progress (0 = base, 1 = pushed).
pub fn parallax(a: A, width: f32, t: f32, base: *Node, pushed: *Node) *Node {
    std.debug.assert(width > 0);
    std.debug.assert(t >= 0 and t <= 1);
    base.style.width = .{ .px = width };
    base.style.flex_shrink = 0;
    pushed.style.width = .{ .px = width };
    pushed.style.flex_shrink = 0;
    return make(a, .{
        .kind = .box,
        .style = style_of(.{ .grow = 1, .width = width }, .row),
        .extra = extra_of(a, .{ .parallax_t = t }),
        .children = own_kids(a, &.{ base, pushed }),
    });
}

// `child` drawn scaled as `sc` says.
pub fn scaled(a: A, child: *Node, sc: ScaledDraw) *Node {
    std.debug.assert(sc.sx > 0);
    std.debug.assert(sc.sy > 0);
    return make(a, .{
        .kind = .box,
        .style = style_of(.{ .shrink = 0 }, .column),
        .extra = extra_of(a, .{ .scaled = sc }),
        .children = own_kids(a, &.{child}),
    });
}

// The predictive back viewport: [under, top] laid side by side like a parallax, the top page
// drawn over the one under at `pk`'s scale and offset, on a rounded backing.
pub fn peek(a: A, width: f32, pk: PeekDraw, under: *Node, top: *Node) *Node {
    std.debug.assert(width > 0);
    std.debug.assert(pk.scale > 0);
    std.debug.assert(pk.scale <= 1);
    // Each page exactly `width` wide, whatever grow or basis it came with (a pane's sheet).
    for ([_]*Node{ under, top }) |k| {
        k.style.width = .{ .px = width };
        k.style.flex_shrink = 0;
        k.style.flex_grow = 0;
        k.style.flex_basis = .auto;
    }
    return make(a, .{
        .kind = .box,
        .style = style_of(.{ .grow = 1, .width = width }, .row),
        .extra = extra_of(a, .{ .peek = pk }),
        .children = own_kids(a, &.{ under, top }),
    });
}

// Two passes, register (shapes each node, builds the engine tree) then draw. Both recurse
// over children; each carries a depth bounded by the engine's own cap (release-safe
// return), single-sourced from layout.MAX_LAYOUT_DEPTH.

// Resolves a text node's font and pins a measured leaf's size, for this node only:
// register_tree runs it on the way down, so one walk of the tree shapes and registers.
fn shape_node(b: *RenderBuilder, n: *Node) void {
    std.debug.assert(b.scale_factor > 0);
    switch (n.kind) {
        // Text wraps to the width it is handed at layout, so the engine
        // MeasureFunc (register_tree) reports its size - nothing to pin here.
        .text => n.font_id = b.text_system.get_font_id(text_family(n), n.weight),
        .leaf => if (n.leaf_measure) |m| {
            // A measured 0 on an axis = "fill this axis": leave it .auto so the
            // parent's cross-stretch (or the leaf's own flex_grow) sizes it, then
            // draw() reads the laid-out extent. Pinning .px = 0 would defeat
            // stretch. A non-zero axis is intrinsic and pins exactly.
            const s = m(b, n.leaf_ctx);
            if (s.width > 0) n.style.width = .{ .px = s.width };
            if (s.height > 0) n.style.height = .{ .px = s.height };
            // An intrinsic-sized leaf is atomic: hold the pinned extent, don't let
            // a flex sibling's overflow squish it (a fixed-width sidebar must not
            // narrow because a content page reports a wide basis).
            if (s.width > 0 or s.height > 0) n.style.flex_shrink = 0;
        },
        .box => {},
    }
    std.debug.assert(n.kind != .text or n.font_id != null);
}

// The builder the engine MeasureFunc shapes text through. render_at sets it for
// the span of one synchronous layout (the UI is single-threaded; save/restore
// keeps it safe under any nesting). The text node itself is the measure ctx, so
// the hot path allocates nothing per text node.
var measure_b: ?*RenderBuilder = null;

pub fn text_width(b: *RenderBuilder, s: []const u8, o: Txt) f32 {
    var sty = label.Style{ .font_size = o.size, .weight = o.weight };
    if (o.font_family.len > 0) sty.font_family = o.font_family;
    return label.measure(b, s, sty).width;
}

fn text_measure(ctx: *anyopaque, proposal: geometry.SizeProposal) geometry.Size(f32) {
    const n: *Node = @ptrCast(@alignCast(ctx));
    std.debug.assert(n.kind == .text);
    const b = measure_b orelse return approx_text(n, proposal);
    var sty = label.Style{ .font_size = n.font_size, .weight = n.weight, .font_id = n.font_id };
    if (n.ext().font_family.len > 0) sty.font_family = n.ext().font_family;
    // A truncating label is a single clamped line, never wrapped: report a
    // single-line height (so flex cross-centering keeps it vertically centered
    // instead of top-anchored inside a two-line box) and a 0 min-content (free to
    // shrink; draw() clamps it to the granted width with an ellipsis).
    if (n.truncate) {
        const m = label.measure(b, n.text, sty);
        const line_h = m.ascent + m.descent;
        if (proposal.min_content) return .{ .width = 0, .height = line_h };
        const w = if (proposal.width) |pw| @min(m.width, pw) else m.width;
        return .{ .width = w, .height = line_h };
    }
    if (proposal.min_content) {
        const mc = label.min_content_width(b, n.text, sty);
        const wr = label.measure_wrapped(b, n.text, sty, mc);
        return .{ .width = mc, .height = wr.height };
    }
    if (proposal.width) |w| {
        const m = label.measure_wrapped(b, n.text, sty, w);
        return .{ .width = m.width, .height = m.height };
    }
    const m = label.measure(b, n.text, sty);
    return .{ .width = m.width, .height = m.ascent + m.descent };
}

// Text metrics without a font, for layout_rects: a fixed advance per byte and a fixed line
// height. Close enough to test how boxes size around text, not to test the text itself.
pub const APPROX_ADVANCE: f32 = 0.55; // of the font size, per byte
pub const APPROX_LINE: f32 = 1.25; // of the font size
fn approx_text(n: *const Node, proposal: geometry.SizeProposal) geometry.Size(f32) {
    const adv = n.font_size * APPROX_ADVANCE;
    const line = n.font_size * APPROX_LINE;
    const full = adv * @as(f32, @floatFromInt(n.text.len));
    if (n.truncate) {
        if (proposal.min_content) return .{ .width = 0, .height = line };
        const w = if (proposal.width) |pw| @min(full, pw) else full;
        return .{ .width = w, .height = line };
    }
    if (proposal.min_content) {
        var longest: usize = 0;
        var it = std.mem.tokenizeScalar(u8, n.text, ' ');
        while (it.next()) |word| longest = @max(longest, word.len);
        const mc = adv * @as(f32, @floatFromInt(longest));
        const lines = if (mc > 0) @ceil(full / mc) else 1;
        return .{ .width = mc, .height = line * @max(lines, 1) };
    }
    if (proposal.width) |w| if (w > 0 and full > w) {
        return .{ .width = w, .height = line * @ceil(full / w) };
    };
    return .{ .width = full, .height = line };
}

// One laid-out node, as layout_rects reports it.
pub const Rect = struct {
    name: []const u8,
    kind: []const u8,
    text: []const u8,
    depth: u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

// Lay a tree out against `size` without drawing it: no window, GPU, or fonts. Text uses
// approx_text, and kit widgets (leaves) are not measured, so they only take the size the
// layout gives them. Positions ignore scroll offsets.
pub fn layout_rects(eng: *LayoutEngine, a: A, root: *Node, size: SizeF, out: *std.ArrayList(Rect)) !void {
    const prev = measure_b;
    measure_b = null;
    defer measure_b = prev;
    try register_tree(eng, null, root, 0);
    eng.set_root(root.id);
    eng.compute(size);
    try collect(eng, a, root, 0, out);
}

fn collect(eng: *LayoutEngine, a: A, n: *Node, depth: u32, out: *std.ArrayList(Rect)) !void {
    if (depth > MAX_DEPTH) return;
    const r = eng.get_bounds(n.id);
    try out.append(a, .{
        .name = n.ext().name,
        .kind = kind_name(@backingInt(n.kind)),
        .text = n.text,
        .depth = depth,
        .x = r.origin.x,
        .y = r.origin.y,
        .w = r.size.width,
        .h = r.size.height,
    });
    for (n.children) |child| try collect(eng, a, child, depth + 1, out);
}

// `b` null (layout_rects): no fonts, so text keeps its approximate metrics and leaves
// are not measured.
fn register_tree(eng: *LayoutEngine, b: ?*RenderBuilder, n: *Node, depth: u32) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(measure_b == b); // text_measure shapes through the builder that shaped
    if (depth > MAX_DEPTH) return;
    if (b) |rb| shape_node(rb, n);
    if (n.kind == .text and n.text.len > 0) {
        const in = text_inputs(n);
        const parts = [_][]const u8{ std.mem.asBytes(&in), n.text, n.ext().font_family };
        // At its one-line width or wider, text measures to that line whatever the width.
        n.id = try eng.add_width_bounded_node(n.style, text_measure, n, &parts);
    } else {
        n.id = try eng.add_node(n.style);
    }
    // Each child's subtree first, then this node's children together, so they land as one
    // run in the engine's kids array without moving.
    for (n.children) |child| try register_tree(eng, b, child, depth + 1);
    for (n.children) |child| try eng.add_child(n.id, child.id);
    n.cull_walk = needs_cull_walk(n);
}

// Everything text_measure reads besides the text and the family: equal inputs measure equal.
const TextInputs = extern struct {
    font_size: f32,
    scale: f32, // 0: no builder, the approximate metrics of layout_rects
    font_id: u32,
    shaping: u32, // text_system.shaping_epoch: ligatures switched since change widths
    weight: u16,
    truncate: u8,
    has_font_id: u8,
};

fn text_inputs(n: *const Node) TextInputs {
    std.debug.assert(n.kind == .text);
    comptime std.debug.assert(@sizeOf(TextInputs) == 20); // no padding bytes to compare
    return .{
        .font_size = n.font_size,
        .scale = if (measure_b) |b| b.scale_factor else 0,
        .font_id = n.font_id orelse 0,
        .shaping = text_system.shaping_epoch(),
        .weight = @backingInt(n.weight),
        .truncate = @intFromBool(n.truncate),
        .has_font_id = @intFromBool(n.font_id != null),
    };
}

fn text_color(theme: *const Theme, n: *const Node) Rgba {
    if (n.color) |c| return c;
    return if (n.muted) theme.muted_foreground else theme.foreground;
}

// ox/oy translate the whole tree (engine bounds are viewport-relative; the
// caller offsets the tree below a titlebar band by passing the body origin).
fn draw_tree(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    ox: f32,
    oy: f32,
    pc: ?*paint.PaintContext,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH);
    if (depth > MAX_DEPTH) return;
    const r = eng.get_bounds(n.id);
    const e = n.ext();
    const x = r.origin.x + ox;
    const y = r.origin.y + oy;
    if (g_cull) |c| if (!cull_overlaps(c, .{ x, y, r.size.width, r.size.height })) {
        return draw_culled(b, eng, n, depth, ox, oy, pc);
    };
    // For a backdrop-masking box: everything in the sprite buffer now is "behind"
    // (the body); after this node's subtree draws, hide those sprites under its rect.
    const mask_from: [2]usize = .{ b.sprites.items.len, b.color_sprites.items.len };
    if (e.layer) if (pc) |p| p.mark_layer(b);
    // Register the click target before recursing so a clickable child (added
    // later) wins over a clickable parent in the newest-first hit walk.
    const target = n.on_click != null or e.on_drag != null or e.on_long_press != null or e.on_context != null;
    if (pc) |p| if (target or e.hover_id.len > 0 or e.cursor != null) {
        try p.add_hitbox(.{
            .x = x,
            .y = y,
            .w = r.size.width,
            .h = r.size.height,
            // A drag capture (on_point) supersedes on_click in the press dispatch, so a
            // draggable box does its click via on_drag_end (no-movement release).
            .on_click = if (e.on_drag == null) n.on_click else null,
            .on_point = e.on_drag,
            .on_drag_end = e.on_drag_end,
            .on_drag_cancel = e.on_drag_cancel,
            .yield_vertical = e.yield_vertical,
            .on_long_press = e.on_long_press,
            .on_context = e.on_context,
            .hover_id = e.hover_id,
            .cursor = e.cursor,
            .ctx = n.click_ctx,
        });
    };
    if (e.rect_out) |ro| ro.* = .{ x, y, r.size.width, r.size.height };
    if (e.frost) if (pc) |p| frost(p, b, n, .{ x, y, r.size.width, r.size.height });
    if (comptime debug.tools) {
        if (debug.any_on() and dbg_n < dbg_buf.len) {
            dbg_buf[dbg_n] = .{
                .x = x,
                .y = y,
                .w = r.size.width,
                .h = r.size.height,
                .depth = @intCast(@min(depth, 65535)),
                .kind = @backingInt(n.kind),
                .text = n.text,
                .name = e.name,
            };
            dbg_n += 1;
        }
    }
    const hover_fill: ?Rgba = if (n.hover_bg) |hb| blk: {
        const on = if (pc) |p| p.is_hovered(x, y, r.size.width, r.size.height) else false;
        break :blk if (on) hb else null;
    } else null;
    switch (n.kind) {
        .box => {
            if (e.shadow) |sh| {
                if (sh.blur > 0) try draw_shadow(b, n, sh, .{ x, y, r.size.width, r.size.height });
            }
            const fill = hover_fill orelse n.bg;
            if (fill != null or n.border != null) {
                var q = Quad.init(x, y, r.size.width, r.size.height);
                if (fill) |bg| _ = q.set_background(bg);
                if (e.corner_radii) |cr| {
                    _ = q.set_corner_radii(cr[0], cr[1], cr[2], cr[3]);
                } else {
                    _ = q.set_corner_radius(n.radius);
                }
                if (n.border) |bc| {
                    _ = q.set_border_color(bc).set_border_width(n.border_width);
                    const dash = e.border_dash;
                    if (dash[0] > 0) _ = q.set_border_dash(dash[0], dash[1]);
                }
                try b.append_quad(q);
            }
        },
        .text => {
            var sty = label.Style{
                .font_size = n.font_size,
                .weight = n.weight,
                .color = text_color(theme, n),
                .font_id = n.font_id,
            };
            if (e.font_family.len > 0) sty.font_family = e.font_family;
            const spr0 = b.sprites.items.len;
            if (n.truncate) {
                _ = try label.render_clamped(b, x, y, n.text, r.size.width, sty);
            } else {
                _ = try label.render_wrapped(b, x, y, n.text, sty, r.size.width);
            }
            if (e.ink_center) center_ink(b.sprites.items[spr0..], x, r.size.width);
        },
        .leaf => if (n.leaf_draw) |d| {
            try d(b, n.leaf_ctx, .{ .origin = .{ .x = x, .y = y }, .size = r.size });
        },
    }
    if (e.scroll) |st| {
        const view = [4]f32{ x, y, r.size.width, r.size.height };
        if (e.scroll_across) {
            try draw_hscroll(b, eng, theme, n, depth, ox, oy, pc, view, st);
        } else {
            try draw_scroll(b, eng, theme, n, depth, ox, oy, pc, view, st);
        }
        if (e.backdrop_mask) mask_backdrop(b, mask_from, view);
        return;
    }
    if (e.slide_px) |dx| {
        const view = [4]f32{ x, y, r.size.width, r.size.height };
        try draw_slide(b, eng, theme, n, depth, ox, oy, view, dx);
        if (e.backdrop_mask) mask_backdrop(b, mask_from, view);
        return;
    }
    if (e.parallax_t) |t| {
        const view = [4]f32{ x, y, r.size.width, r.size.height };
        try draw_parallax(b, eng, theme, n, depth, .{ ox, oy }, view, t, pc);
        if (e.backdrop_mask) mask_backdrop(b, mask_from, view);
        return;
    }
    if (e.scaled) |sc| {
        const p0 = b.prims.items.len;
        const s0 = b.sprites.items.len;
        const c0 = b.color_sprites.items.len;
        for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox, oy, pc);
        const pivot = [2]f32{ x + r.size.width * sc.px, y + r.size.height * sc.py };
        transform_since(b, .{ p0, s0, c0 }, pivot, .{ sc.sx, sc.sy }, .{ 0, 0 });
        if (sc.keep_content and b.prims.items.len > p0) {
            const top = pivot[1] + (y - pivot[1]) * sc.sy;
            const ky = sc.sx / sc.sy;
            transform_since(b, .{ p0 + 1, s0, c0 }, .{ pivot[0], top }, .{ 1, ky }, .{ 0, 0 });
        }
        if (e.backdrop_mask) mask_backdrop(b, mask_from, .{ x, y, r.size.width, r.size.height });
        return;
    }
    if (e.peek) |pk| {
        const view = [4]f32{ x, y, r.size.width, r.size.height };
        try draw_peek(b, eng, theme, n, depth, .{ ox, oy }, view, pk, pc);
        if (e.backdrop_mask) mask_backdrop(b, mask_from, view);
        return;
    }
    if (n.clip) {
        // Draw children with the normal layout (no scroll offset), then clip everything they emitted
        // to this box: a plain overflow:hidden. Unlike scroll, layout is untouched, so a flex_grow
        // child fills the box; only what spills past the box edges is clipped.
        const view = [4]f32{ x, y, r.size.width, r.size.height };
        const prim0 = b.prims.items.len;
        const spr0 = b.sprites.items.len;
        const cspr0 = b.color_sprites.items.len;
        const prev_clip = if (pc) |p| p.push_hit_clip(view) else null;
        for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox, oy, pc);
        if (pc) |p| p.pop_hit_clip(prev_clip);
        for (b.prims.items[prim0..]) |*p| switch (p.*) {
            inline else => |*v| {
                v.clip_bounds = clip_isect(v.clip_bounds, view);
            },
        };
        for (b.sprites.items[spr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
        for (b.color_sprites.items[cspr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
        if (e.backdrop_mask) mask_backdrop(b, mask_from, view);
        return;
    }
    for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox, oy, pc);
    if (e.backdrop_mask) mask_backdrop(b, mask_from, .{ x, y, r.size.width, r.size.height });
}

// A frost takes one corner radius. A box whose top and bottom corners differ (a sheet: its
// top rounded less than the screen's corners it follows) gets two frosts, the top part with
// the top radius and the bottom part with the bottom one, overlapping in the middle: both
// sample the same backdrop, so the overlap reads as one. One frost with the larger radius
// would leave the smaller corners' edges unfrosted. The bottom part goes first: the top part then
// covers the glass highlight a frost draws along its top edge, which would otherwise show as
// a line across the box where the bottom part starts.
fn frost(p: *paint.PaintContext, b: *const RenderBuilder, n: *const Node, rect: [4]f32) void {
    std.debug.assert(rect[2] >= 0);
    std.debug.assert(rect[3] >= 0);
    const one = [6]f32{ rect[0], rect[1], rect[2], rect[3], n.radius, 1 };
    const cr = n.ext().corner_radii orelse return p.add_frost(b, one);
    const top = @max(cr[0], cr[1]);
    const bottom = @max(cr[2], cr[3]);
    // Too short for two to cover its sides between the corners: one frost, the larger radius.
    if (top == bottom or rect[3] <= 2 * (top + bottom)) {
        return p.add_frost(b, .{ rect[0], rect[1], rect[2], rect[3], @max(top, bottom), 1 });
    }
    p.add_frost(b, .{ rect[0], rect[1] + top, rect[2], rect[3] - top, bottom, 1 });
    p.add_frost(b, .{ rect[0], rect[1], rect[2], rect[3] - bottom, top, 1 });
}

// After the frost has taken its backdrop, so a frosted box does not blur its own shadow.
fn draw_shadow(b: *RenderBuilder, n: *const Node, sh: Shadow, rect: [4]f32) RenderError!void {
    std.debug.assert(sh.blur > 0);
    std.debug.assert(rect[2] >= 0);
    const e = sh.blur;
    var q = Quad.init(rect[0] - e, rect[1] + sh.y - e, rect[2] + 2 * e, rect[3] + 2 * e);
    _ = q.set_background(sh.color).set_shadow(sh.blur, sh.y);
    if (n.ext().corner_radii) |cr| {
        _ = q.set_corner_radii(cr[0], cr[1], cr[2], cr[3]);
    } else {
        _ = q.set_corner_radius(n.radius);
    }
    try b.append_quad(q);
}

// Hide (clip to nothing) the text-sprites before `end` (plain, color) that fall under
// `rect` (the body sprites drawn before a backdrop_mask box), so the box's fill
// renders crisp over them without the full-window frost a modal backdrop adds. The
// same mask the menu/select overlays apply to their own panels.
fn mask_backdrop(b: *RenderBuilder, end: [2]usize, rect: [4]f32) void {
    b.mask_under(.{ 0, 0 }, end, rect);
}

// The slide-viewport draw: render the page children translated by dx and clip the
// primitives they emit to the view box (the draw_scroll pattern, horizontal). Input
// is suppressed during the slide (pc = null), so a half-slid page is never clickable;
// the transition is brief and the settled page re-renders with its hitboxes.
fn draw_slide(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    ox: f32,
    oy: f32,
    view: [4]f32,
    dx: f32,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH); // the cap draw_tree relies on, before recursing
    std.debug.assert(n.children.len >= 1); // a slide always has at least one page
    std.debug.assert(view[2] >= 0 and view[3] >= 0); // the clip box never has negative extent
    const prim0 = b.prims.items.len;
    const spr0 = b.sprites.items.len;
    const cspr0 = b.color_sprites.items.len;
    const prev_cull = cull_push(view);
    for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox + dx, oy, null);
    g_cull = prev_cull;
    clip_since(b, view, prim0, spr0, cspr0);
}

// Clip every primitive emitted since the given buffer lengths to `view` (a slide /
// parallax viewport box), the way draw_scroll clips a scrolled child.
fn clip_since(b: *RenderBuilder, view: [4]f32, prim0: usize, spr0: usize, cspr0: usize) void {
    for (b.prims.items[prim0..]) |*p| switch (p.*) {
        inline else => |*v| {
            v.clip_bounds = clip_isect(v.clip_bounds, view);
        },
    };
    for (b.sprites.items[spr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
    for (b.color_sprites.items[cspr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
}

// The predictive back draw: the page under as it is, then the top page on its rounded backing,
// scaled and moved as `pk` says and kept inside the view. Input is off (pc = null): the system
// holds the touch for the gesture, and the settled page re-renders with its hitboxes.
fn draw_peek(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    origin: [2]f32,
    view: [4]f32,
    pk: PeekDraw,
    pc: ?*paint.PaintContext,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(n.children.len == 2); // [under, top]
    const ox = origin[0];
    const oy = origin[1];
    const w = view[2];
    const p0 = b.prims.items.len;
    const s0 = b.sprites.items.len;
    const c0 = b.color_sprites.items.len;
    try draw_tree(b, eng, theme, n.children[0], depth + 1, ox, oy, null);
    clip_since(b, view, p0, s0, c0);
    if (pc) |p| p.mark_layer(b);
    const p1 = b.prims.items.len;
    const s1 = b.sprites.items.len;
    const c1 = b.color_sprites.items.len;
    const bg = theme.background;
    var back = Quad.init(view[0], view[1], w, view[3]);
    _ = back.set_background(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = 1 });
    _ = back.set_corner_radius(pk.radius / @max(pk.scale, 0.01)); // the radius after the shrink
    try b.append_quad(back);
    try draw_tree(b, eng, theme, n.children[1], depth + 1, ox - w, oy, null);
    clip_since(b, view, p1, s1, c1);
    const cx = view[0] + w / 2;
    const cy = view[1] + view[3] / 2;
    transform_since(b, .{ p1, s1, c1 }, .{ cx, cy }, .{ pk.scale, pk.scale }, .{ pk.dx, pk.dy });
    clip_since(b, view, p1, s1, c1); // a page leaving a pane stays out of the one beside it
}

// Scales everything drawn since the given buffer lengths by `scale` about `center`, then moves
// it by `offset`: positions, sizes, corner radii and clips together.
fn transform_since(
    b: *RenderBuilder,
    from: [3]usize,
    center: [2]f32,
    scale: [2]f32,
    offset: [2]f32,
) void {
    std.debug.assert(scale[0] > 0);
    std.debug.assert(scale[1] > 0);
    const T = struct {
        fn pt(v: f32, c: f32, k: f32, d: f32) f32 {
            return c + (v - c) * k + d;
        }
        fn rect(r: *[4]f32, c: [2]f32, k: [2]f32, d: [2]f32) void {
            r[0] = pt(r[0], c[0], k[0], d[0]);
            r[1] = pt(r[1], c[1], k[1], d[1]);
            r[2] *= k[0];
            r[3] *= k[1];
        }
        fn pos(v: *[2]f32, c: [2]f32, k: [2]f32, d: [2]f32) void {
            v[0] = pt(v[0], c[0], k[0], d[0]);
            v[1] = pt(v[1], c[1], k[1], d[1]);
        }
    };
    const k_min = @min(scale[0], scale[1]);
    for (b.prims.items[from[0]..]) |*pr| switch (pr.*) {
        .quad => |*q| {
            T.rect(&q.bounds, center, scale, offset);
            T.rect(&q.clip_bounds, center, scale, offset);
            for (&q.corner_radii) |*cr| cr.* *= k_min;
        },
        .ring_chart => |*r| {
            T.rect(&r.bounds, center, scale, offset);
            T.rect(&r.clip_bounds, center, scale, offset);
        },
        .frame => |*f| {
            T.rect(&f.bounds, center, scale, offset);
            T.rect(&f.clip_bounds, center, scale, offset);
        },
        .polyline => |*l| {
            T.pos(&l.pos_a, center, scale, offset);
            T.pos(&l.pos_b, center, scale, offset);
            T.rect(&l.clip_bounds, center, scale, offset);
        },
        .line_segment => |*l| {
            T.pos(&l.pos_a, center, scale, offset);
            T.pos(&l.pos_b, center, scale, offset);
            T.rect(&l.clip_bounds, center, scale, offset);
        },
    };
    for (b.sprites.items[from[1]..]) |*sp| {
        T.pos(&sp.position, center, scale, offset);
        sp.size[0] *= scale[0];
        sp.size[1] *= scale[1];
        T.rect(&sp.clip_bounds, center, scale, offset);
    }
    for (b.color_sprites.items[from[2]..]) |*sp| {
        T.pos(&sp.position, center, scale, offset);
        sp.size[0] *= scale[0];
        sp.size[1] *= scale[1];
        T.rect(&sp.clip_bounds, center, scale, offset);
    }
}

// The push-transition draw (the native iOS feel): the leaving page parallaxes ~30% left
// and dims while the arriving page slides in over it from the right, on an opaque backing
// so it hides the page behind in the overlap. `t` is the eased progress (0 = base shown,
// 1 = pushed shown). Input is suppressed mid-slide (pc = null); the settled page
// re-renders with its hitboxes.
fn draw_parallax(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    origin: [2]f32,
    view: [4]f32,
    t: f32,
    pc: ?*paint.PaintContext,
) RenderError!void {
    const ox = origin[0];
    const oy = origin[1];
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(n.children.len == 2); // [base, pushed]
    std.debug.assert(view[2] >= 0 and view[3] >= 0);
    const tt = std.math.clamp(t, 0, 1);
    const w = view[2];
    // The leaving page: parallax left, then a dim deepening as the push completes.
    const p0 = b.prims.items.len;
    const s0 = b.sprites.items.len;
    const c0 = b.color_sprites.items.len;
    try draw_tree(b, eng, theme, n.children[0], depth + 1, ox - 0.3 * tt * w, oy, null);
    if (tt > 0.001) {
        var dim = Quad.init(view[0], view[1], w, view[3]);
        _ = dim.set_background(.{ .r = 0, .g = 0, .b = 0, .a = 0.1 * tt }); // iOS 27: ~7% at 0.7
        try b.append_quad(dim);
    }
    clip_since(b, view, p0, s0, c0);
    // The arriving page covers the leaving one's text too, not only its shapes.
    if (pc) |p| p.mark_layer(b);
    // The arriving page on an opaque backing (covers the page behind in the overlap),
    // both sliding in from the right.
    const p1 = b.prims.items.len;
    const s1 = b.sprites.items.len;
    const c1 = b.color_sprites.items.len;
    const bg = theme.background;
    var back = Quad.init(view[0] + (1 - tt) * w, view[1], w, view[3]);
    _ = back.set_background(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = 1 });
    try b.append_quad(back);
    try draw_tree(b, eng, theme, n.children[1], depth + 1, ox - tt * w, oy, null);
    clip_since(b, view, p1, s1, c1);
}

const clip_isect = builder.clip_intersect;

// Where a finger's release sets a scroll coasting as Android's do (fling.zig).
const flings = is_web or builtin.abi.isAndroid();

// iOS scroll feel tuning (points, seconds), named like the SCROLLBAR_* chrome
// constants below since they are tuned together.
const SCROLL_DT_MAX: f32 = 0.1; // a stalled frame falls back to one 60Hz step
const SCROLL_RUBBER_STIFFNESS: f32 = 4.0; // higher = the edge resists harder
const SCROLL_VEL_SMOOTH: f32 = 0.6; // EMA weight kept from the prior velocity
const SCROLL_SPRING_RATE: f32 = 16.0; // per-second pull back to the edge
const SCROLL_COAST_MIN_VEL: f32 = 12.0; // below this the coast stops (points/sec)
const SCROLL_FLICK_DECEL: f32 = 5.0; // per-second exponential decay of the coast
const SCROLL_SNAP_EPS: f32 = 0.5; // within this of the edge, snap and stop

fn scroll_overscroll(y: f32, max_y: f32) f32 {
    std.debug.assert(max_y >= 0);
    if (y < 0) return y;
    if (y > max_y) return y - max_y;
    return 0;
}

// Android scroll feel, as its own lists have it, and a finger's in a browser: the finger drags
// the content, and on release it coasts on the drag's velocity along OverScroller's spline
// (fling.zig), stopping at the content's end. A press on the scroll stops its coast. `axis` is 0
// for x, 1 for y; `delta` is this frame's drag along it. The coast keeps the frame loop awake
// until it ends.
fn scroll_step_fling(
    p: *paint.PaintContext,
    st: *ScrollState,
    pos: *f32,
    delta: f32,
    axis: u1,
    max: f32,
    view: [4]f32,
) void {
    std.debug.assert(max >= 0);
    std.debug.assert(!std.math.isNan(pos.*));
    const is_over = p.pointer_over(view[0], view[1], view[2], view[3]);
    if (is_web and !custom_shell.touching() and is_over and delta != 0) {
        // The wheel of a mouse: it stops a coast, and has no release to set one off.
        st.fling.active = false;
        st.dragged = false;
        pos.* = std.math.clamp(pos.* + delta, 0, max);
        return;
    }
    const len = view[2 + @as(usize, axis)];
    if (is_web and p.scrolls_as_ios) {
        return scroll_step_bounce(p, st, pos, delta, axis, max, len, is_over);
    }
    const stretchy = !is_web and len > 0 and p.stretch_ends;
    // A press on something drawn over a coasting scroll (a tab bar) is not on the scroll: the
    // coast runs on under it. Only a press its own content caught stops it.
    const over_other = st.fling.active and p.caught != @intFromPtr(st);
    if (custom_shell.touching() and is_over and !over_other) {
        st.fling.active = false; // the finger caught it
        const before = pos.*;
        var d = delta;
        // A stretch takes the drag first: further out, or back to rest before the content moves.
        if (stretchy and st.edge.distance != 0) d -= st.edge.pull(d, len);
        const want = pos.* + d;
        pos.* = std.math.clamp(want, 0, max);
        if (stretchy and want != pos.*) _ = st.edge.pull(want - pos.*, len);
        if (delta != 0) {
            st.dragged = true;
            st.drag_seq = p.touch_seq;
            // Drawn after any scroll it sits in, the innermost scroll the drag moves is the last
            // to write: it is the one the release flings. One already at its end leaves it to
            // the scroll around it that did move.
            if (pos.* != before) p.touch_owner = @intFromPtr(st);
        }
        return;
    }
    if (stretchy) st.edge.release(len, p.now_s);
    if (st.dragged and p.release_seq == st.drag_seq) {
        st.dragged = false;
        // One velocity per touch: the scroll it belongs to takes it, the ones around it stay.
        if (p.touch_owner == @intFromPtr(st)) {
            p.touch_owner = 0;
            st.fling = p.coast(pos.*, -p.release_v[axis]);
        }
    }
    // A press on this scroll since its coast set off caught it, even a tap too quick to be
    // seen over it on a frame of its own. A press elsewhere leaves it coasting.
    if (st.fling.active and p.touch_seq != st.drag_seq and p.caught == @intFromPtr(st)) {
        st.fling.active = false;
    }
    if (st.fling.active) {
        const step = fling_mod.at(st.fling, p.now_s);
        pos.* = std.math.clamp(step.pos, 0, max);
        const at_start = step.pos <= 0 and step.velocity <= 0;
        const at_end = step.pos >= max and step.velocity >= 0;
        if (step.done or at_start or at_end) {
            st.fling.active = false;
            // Run into an end, the coast's speed goes into the stretch there.
            if (stretchy and !step.done) st.edge.absorb(step.velocity, p.now_s);
        } else {
            p.move();
        }
    }
    if (stretchy and st.edge.active()) {
        st.edge.step(len, p.now_s);
        if (st.edge.active()) {
            p.move();
            p.scroll_settling = true;
        }
    }
    pos.* = std.math.clamp(pos.*, 0, max);
    std.debug.assert(pos.* >= 0);
    std.debug.assert(pos.* <= max);
}

test "a finger drags a list with it, and the list coasts on the same way" {
    const was_finger = custom_shell.finger_in_test;
    custom_shell.finger_in_test = true;
    defer custom_shell.finger_in_test = was_finger;
    var p: paint.PaintContext = undefined;
    p.scrolls_as_ios = false;
    p.stretch_ends = false;
    p.block_hover = false;
    p.mouse_inside = true;
    p.mouse_x = 50;
    p.mouse_y = 50;
    p.caught = 0;
    p.touch_owner = 0;
    p.touch_seq = 1;
    p.release_seq = 0;
    p.last_drawn_s = 1;
    p.now_s = 1;
    const view: [4]f32 = .{ 0, 0, 100, 100 };
    var st: ScrollState = .{};
    var pos: f32 = 100;
    for (0..3) |_| scroll_step_fling(&p, &st, &pos, 20, 1, 5000, view);
    try std.testing.expectEqual(@as(f32, 160), pos);
    try std.testing.expectEqual(@intFromPtr(&st), p.touch_owner);

    p.mouse_inside = false;
    p.release_seq = 1;
    p.release_v = .{ 0, -1200 };
    for (0..5) |_| {
        const before = pos;
        p.last_drawn_s = p.now_s;
        p.now_s += 0.016;
        scroll_step_fling(&p, &st, &pos, 0, 1, 5000, view);
        try std.testing.expect(pos > before);
    }

    p.mouse_inside = true;
    p.touch_seq = 2;
    p.caught = @intFromPtr(&st);
    const held = pos;
    scroll_step_fling(&p, &st, &pos, 0, 1, 5000, view);
    try std.testing.expect(!st.fling.active);
    try std.testing.expectEqual(held, pos);
}

test "a list's coast covers the frame of the release" {
    var p: paint.PaintContext = undefined;
    p.scrolls_as_ios = false;
    p.stretch_ends = false;
    p.mouse_inside = false;
    p.caught = 0;
    p.touch_seq = 1;
    p.release_seq = 1;
    p.release_v = .{ 0, -3000 };
    p.last_drawn_s = 1;
    p.now_s = 1.016;
    var st: ScrollState = .{ .dragged = true, .drag_seq = 1 };
    p.touch_owner = @intFromPtr(&st);
    var pos: f32 = 100;
    scroll_step_fling(&p, &st, &pos, 0, 1, 5000, .{ 0, 0, 100, 100 });
    try std.testing.expect(st.fling.active);
    try std.testing.expect(pos > 110);
}

// A finger's scroll in an iPhone's browser, as UIScrollView has it (fling.zig): past an end the
// content follows the finger ever less, and a spring takes it back when the finger lifts or a
// coast runs into the end.
fn scroll_step_bounce(
    p: *paint.PaintContext,
    st: *ScrollState,
    pos: *f32,
    delta: f32,
    axis: u1,
    max: f32,
    len: f32,
    is_over: bool,
) void {
    std.debug.assert(max >= 0);
    std.debug.assert(!std.math.isNan(pos.*));
    // What fits does not give, and content that got shorter is not pulled.
    if (max == 0 or len <= 0) st.past_end = false;
    if (!st.past_end) pos.* = std.math.clamp(pos.*, 0, max);
    if (max == 0 or len <= 0) {
        st.fling.active = false;
        st.dragged = false;
        return;
    }
    const self = @intFromPtr(st);
    const over_other = st.fling.active and p.caught != self;
    // One pulled past its end keeps the finger, wherever that goes.
    const is_held = st.past_end and st.dragged and st.drag_seq == p.touch_seq;
    if (custom_shell.touching() and (is_held or (is_over and !over_other))) {
        st.fling.active = false; // the finger caught it
        st.drag_seq = p.touch_seq;
        // Of those one inside the other only the innermost gives, the last to come here in a
        // frame, once none around it moves. The others wait until it is back.
        const is_inner = p.last_over.inner[axis] == self and !p.over.has_moved;
        const gives = st.past_end or is_inner;
        p.over.inner[axis] = self;
        p.over.is_past |= st.past_end;
        if (delta == 0 or (p.last_over.is_past and !st.past_end)) return;
        const before = pos.*;
        pos.* = fling_mod.pull_rubber(before, delta, max, len);
        if (!gives) pos.* = std.math.clamp(pos.*, 0, max);
        st.past_end = pos.* < 0 or pos.* > max;
        st.dragged = true;
        if (pos.* != before) {
            p.touch_owner = self;
            p.over.has_moved = true;
        }
        p.over.is_past |= st.past_end;
        return;
    }
    if (st.dragged and p.release_seq == st.drag_seq) {
        st.dragged = false;
        if (p.touch_owner == self) {
            p.touch_owner = 0;
            const v = -p.release_v[axis];
            if (st.past_end) {
                const end = std.math.clamp(pos.*, 0, max);
                const left = fling_mod.rubber_velocity(pos.*, v, max, len);
                st.fling = fling_mod.start_spring(pos.*, end, left, p.now_s);
            } else st.fling = p.coast(pos.*, v);
        }
    }
    if (st.fling.active and p.touch_seq != st.drag_seq and p.caught == self) {
        st.fling.active = false;
        st.drag_seq = p.touch_seq; // caught once: `caught` stays until the next press
    }
    // Let go of without a release of its own: another finger's, or one the browser took away.
    if (st.past_end and !st.fling.active) {
        st.fling = fling_mod.start_spring(pos.*, std.math.clamp(pos.*, 0, max), 0, p.now_s);
    }
    if (st.fling.active) coast_bounce(p, st, pos, max);
}

fn coast_bounce(p: *paint.PaintContext, st: *ScrollState, pos: *f32, max: f32) void {
    std.debug.assert(st.fling.active);
    std.debug.assert(max >= 0);
    var step = fling_mod.at(st.fling, p.now_s);
    const end = std.math.clamp(step.pos, 0, max);
    const target = st.fling.from + st.fling.distance;
    if (st.fling.law == .decay and step.pos != end) {
        // Content that got shorter can leave a coast outside on its way back in, and then it
        // meets the end only later than this frame.
        const meets = fling_mod.end_time(st.fling, end);
        const met = @min(p.now_s, @max(meets, p.coast_start()));
        const velocity = fling_mod.at(st.fling, met).velocity;
        st.fling = fling_mod.start_spring(end, end, velocity, met);
        step = fling_mod.at(st.fling, p.now_s);
    } else if (st.fling.law == .spring and @abs(target - end) > 0.5) {
        // Thrown back within the ends, or the content got longer or shorter meanwhile.
        if (step.pos == end) {
            st.fling = fling_mod.start_decay(end, step.velocity, p.now_s);
            step.done = !st.fling.active;
        } else {
            st.fling = fling_mod.start_spring(step.pos, end, step.velocity, p.now_s);
        }
    }
    pos.* = if (step.done) end else step.pos;
    st.fling.active = !step.done;
    st.past_end = pos.* < 0 or pos.* > max;
    if (st.fling.active) p.move();
}

test "a coast goes on past the end in the frame that it meets it" {
    var p: paint.PaintContext = undefined;
    var st: ScrollState = .{ .fling = fling_mod.start_decay(960, 6000, 1) };
    const met = fling_mod.end_time(st.fling, 1000);
    p.last_drawn_s = 1;
    p.now_s = 1.016;
    try std.testing.expect(met > p.last_drawn_s and met < p.now_s);
    const speed = fling_mod.at(st.fling, met).velocity;
    const spring = fling_mod.start_spring(1000, 1000, speed, met);
    var pos: f32 = 960;
    coast_bounce(&p, &st, &pos, 1000);
    try std.testing.expectApproxEqAbs(fling_mod.at(spring, p.now_s).pos, pos, 0.01);
    try std.testing.expect(pos > 1040);
}

test "a coast back in moves at once when its content got shorter" {
    var p: paint.PaintContext = undefined;
    var st: ScrollState = .{ .fling = fling_mod.start_decay(1000, -600, 1) };
    p.last_drawn_s = 1;
    p.now_s = 1.016;
    var pos: f32 = 1000;
    coast_bounce(&p, &st, &pos, 900);
    for (0..3) |_| {
        const before = pos;
        p.last_drawn_s = p.now_s;
        p.now_s += 0.016;
        coast_bounce(&p, &st, &pos, 900);
        try std.testing.expect(pos < before);
    }
}

test "a coast after a long frame gives the spring no more than its reach" {
    var p: paint.PaintContext = undefined;
    var st: ScrollState = .{ .fling = fling_mod.start_decay(960, 6000, 1) };
    p.last_drawn_s = 1;
    p.now_s = 1.5;
    var pos: f32 = 960;
    coast_bounce(&p, &st, &pos, 1000);
    try std.testing.expectApproxEqAbs(p.coast_start(), st.fling.t0, 1e-9);
}

// A scroll's content pulled past its end stretches away from that end: the start's stretch
// is anchored at the viewport's start, the end's at its end.
fn draw_stretch(
    b: *RenderBuilder,
    st: *const ScrollState,
    axis: u1,
    view: [4]f32,
    from: [3]usize,
) void {
    if (is_web or st.edge.distance == 0) return;
    const i: usize = axis;
    const anchor = if (st.edge.distance < 0) view[i] else view[i] + view[i + 2];
    stretch_since(b, axis, anchor, 1 + st.edge.stretch(), from);
}

// Stretches everything drawn since the given buffer lengths along one axis by `scale`, about
// `anchor` on that axis: the content pulled past a scroll's end, as Android 12 draws it.
fn stretch_since(
    b: *RenderBuilder,
    axis: u1,
    anchor: f32,
    scale: f32,
    from: [3]usize,
) void {
    std.debug.assert(scale >= 1);
    std.debug.assert(scale < 2);
    const i: usize = axis;
    const S = struct {
        fn pos(v: f32, a: f32, k: f32) f32 {
            return a + (v - a) * k;
        }
        fn rect(r: *[4]f32, ax: usize, a: f32, k: f32) void {
            r[ax] = pos(r[ax], a, k);
            r[ax + 2] *= k;
        }
    };
    // Clips stretch with what they clip, so content clipped inside the scroll stays inside its
    // clip (the no-clip sentinel only grows, which is harmless).
    for (b.prims.items[from[0]..]) |*pr| switch (pr.*) {
        .quad => |*q| {
            S.rect(&q.bounds, i, anchor, scale);
            S.rect(&q.clip_bounds, i, anchor, scale);
        },
        .ring_chart => |*r| {
            S.rect(&r.bounds, i, anchor, scale);
            S.rect(&r.clip_bounds, i, anchor, scale);
        },
        .frame => |*f| {
            S.rect(&f.bounds, i, anchor, scale);
            S.rect(&f.clip_bounds, i, anchor, scale);
        },
        .polyline => |*l| {
            l.pos_a[i] = S.pos(l.pos_a[i], anchor, scale);
            l.pos_b[i] = S.pos(l.pos_b[i], anchor, scale);
            S.rect(&l.clip_bounds, i, anchor, scale);
        },
        .line_segment => |*l| {
            l.pos_a[i] = S.pos(l.pos_a[i], anchor, scale);
            l.pos_b[i] = S.pos(l.pos_b[i], anchor, scale);
            S.rect(&l.clip_bounds, i, anchor, scale);
        },
    };
    for (b.sprites.items[from[1]..]) |*sp| {
        sp.position[i] = S.pos(sp.position[i], anchor, scale);
        sp.size[i] *= scale;
        S.rect(&sp.clip_bounds, i, anchor, scale);
    }
    for (b.color_sprites.items[from[2]..]) |*sp| {
        sp.position[i] = S.pos(sp.position[i], anchor, scale);
        sp.size[i] *= scale;
        S.rect(&sp.clip_bounds, i, anchor, scale);
    }
}

// iOS scroll feel: a flick coasts (momentum) and the edges rubber-band, then
// spring back. Run per frame off pc.now_s and the drag delta (-wheel_dy);
// animating is re-armed so the loop keeps ticking through the coast and spring.
// Other platforms keep the plain clamped drag.
fn scroll_step_ios(
    p: *paint.PaintContext,
    st: *ScrollState,
    max_y: f32,
    vh: f32,
    view: [4]f32,
) void {
    std.debug.assert(max_y >= 0);
    std.debug.assert(vh >= 0);
    // The difference is taken in f64, whose step stays fine however long the process runs.
    const now: f64 = p.now_s;
    var dt: f32 = @floatCast(now - st.t_prev_s);
    if (!(dt > 0) or dt > SCROLL_DT_MAX) dt = 1.0 / 60.0; // first frame or a stall
    st.t_prev_s = now;
    std.debug.assert(dt > 0);

    if (p.pointer_over(view[0], view[1], view[2], view[3])) {
        const delta = -p.wheel_dy;
        const over = scroll_overscroll(st.y, max_y);
        // Past an edge the finger meets rising resistance (the rubber band).
        const damp: f32 = if (over == 0)
            1.0
        else
            1.0 / (1.0 + @abs(over) / @max(vh, 1) * SCROLL_RUBBER_STIFFNESS);
        st.y += delta * damp;
        st.vel = st.vel * SCROLL_VEL_SMOOTH + (delta / dt) * (1.0 - SCROLL_VEL_SMOOTH);
        st.y = std.math.clamp(st.y, -vh, max_y + vh); // backstop the rubber band
        return;
    }

    // Released: spring back from an overscroll, else coast on the flick velocity.
    const over = scroll_overscroll(st.y, max_y);
    if (over != 0) {
        const target = st.y - over;
        st.y += (target - st.y) * @min(@as(f32, 1.0), dt * SCROLL_SPRING_RATE);
        st.vel = 0;
        if (@abs(st.y - target) > SCROLL_SNAP_EPS) p.move() else st.y = target;
    } else if (@abs(st.vel) >= SCROLL_COAST_MIN_VEL) {
        st.y += st.vel * dt;
        st.vel *= @exp(-dt * SCROLL_FLICK_DECEL);
        st.y = std.math.clamp(st.y, -vh, max_y + vh);
        p.move();
    } else {
        st.vel = 0;
        scroll_snap(p, st, max_y, dt);
    }
}

// The iOS scroll feel on one axis, as scroll_step_ios has it for y: while the finger is on the
// box its drag moves `pos` (resisted past an end) and feeds the velocity; once it lifts, an
// overscroll springs back and a flick coasts down. Returns whether another frame is needed.
// Pure (no paint context), so the feel is tested off iOS.
fn coast_step(
    st: *ScrollState,
    pos: *f32,
    now: f64,
    hover: bool,
    delta: f32,
    max: f32,
    len: f32,
) bool {
    std.debug.assert(max >= 0);
    std.debug.assert(len >= 0);
    var dt: f32 = @floatCast(now - st.t_prev_s);
    if (!(dt > 0) or dt > SCROLL_DT_MAX) dt = 1.0 / 60.0; // first frame or a stall
    st.t_prev_s = now;
    std.debug.assert(dt > 0);
    if (hover) {
        const over = scroll_overscroll(pos.*, max);
        const stretch = @abs(over) / @max(len, 1) * SCROLL_RUBBER_STIFFNESS;
        const damp: f32 = if (over == 0) 1.0 else 1.0 / (1.0 + stretch);
        pos.* += delta * damp;
        st.vel = st.vel * SCROLL_VEL_SMOOTH + (delta / dt) * (1.0 - SCROLL_VEL_SMOOTH);
        pos.* = std.math.clamp(pos.*, -len, max + len); // backstop the rubber band
        return false;
    }
    const over = scroll_overscroll(pos.*, max);
    if (over != 0) {
        const target = pos.* - over;
        pos.* += (target - pos.*) * @min(@as(f32, 1.0), dt * SCROLL_SPRING_RATE);
        st.vel = 0;
        if (@abs(pos.* - target) > SCROLL_SNAP_EPS) return true;
        pos.* = target;
        return false;
    }
    if (@abs(st.vel) >= SCROLL_COAST_MIN_VEL) {
        pos.* += st.vel * dt;
        st.vel *= @exp(-dt * SCROLL_FLICK_DECEL);
        pos.* = std.math.clamp(pos.*, -len, max + len);
        return true;
    }
    st.vel = 0;
    return false;
}

test "a flick across coasts and stops; dragged past an end it resists and springs back" {
    var st: ScrollState = .{};
    // A drag of 10pt per 60Hz frame inside, then the finger lifts: it coasts on, slower each frame.
    var t: f64 = 0;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        t += 1.0 / 60.0;
        try std.testing.expect(!coast_step(&st, &st.x, t, true, 10, 1000, 300));
    }
    try std.testing.expectEqual(@as(f32, 50), st.x);
    t += 1.0 / 60.0;
    try std.testing.expect(coast_step(&st, &st.x, t, false, 0, 1000, 300));
    const after_one = st.x;
    try std.testing.expect(after_one > 50);
    var frames: usize = 0;
    while (coast_step(&st, &st.x, t + 1.0 / 60.0, false, 0, 1000, 300)) : (frames += 1) {
        t += 1.0 / 60.0;
        try std.testing.expect(frames < 600); // the coast ends
    }
    try std.testing.expect(st.x > after_one and st.x <= 1000);
    try std.testing.expectEqual(@as(f32, 0), st.vel);

    // Once past the start, each pt dragged moves it less than a pt, and released it springs to 0.
    var e: ScrollState = .{ .x = 0, .t_prev_s = 0 };
    _ = coast_step(&e, &e.x, 1.0 / 60.0, true, -30, 1000, 300);
    try std.testing.expectEqual(@as(f32, -30), e.x); // up to the edge the drag is 1:1
    _ = coast_step(&e, &e.x, 2.0 / 60.0, true, -30, 1000, 300);
    try std.testing.expect(e.x < -30 and e.x > -60); // past it, resisted
    e.vel = 0;
    var s: f64 = 2.0 / 60.0;
    var n: usize = 0;
    while (coast_step(&e, &e.x, s + 1.0 / 60.0, false, 0, 1000, 300)) : (n += 1) {
        s += 1.0 / 60.0;
        try std.testing.expect(n < 600);
    }
    try std.testing.expectEqual(@as(f32, 0), e.x);
}

// A scroll at rest part-way into its snap zone springs to the nearer end of it.
fn scroll_snap(p: *paint.PaintContext, st: *ScrollState, max_y: f32, dt: f32) void {
    std.debug.assert(max_y >= 0);
    std.debug.assert(dt > 0);
    const zone = @min(st.snap_top, max_y);
    if (!(zone > 0) or st.y <= 0 or st.y >= zone) return;
    const target: f32 = if (st.y < zone / 2) 0 else zone;
    st.y += (target - st.y) * @min(@as(f32, 1.0), dt * SCROLL_SPRING_RATE);
    if (@abs(st.y - target) > SCROLL_SNAP_EPS) p.move() else st.y = target;
}

fn kbd_line(p: *const paint.PaintContext) f32 {
    return p.kbd_line();
}

// Culling: a scroll (or slide) draws only the children its viewport shows. Its content can
// be thousands of rows; drawing them all and clipping on the GPU emits every quad and glyph
// each frame (15k quads and 100k glyphs for 3000 table rows, past the renderer's per-frame
// budget). The rect is the viewport, intersected through nested scrolls.
var g_cull: ?[4]f32 = null;

// How far past the viewport a subtree still draws: a shadow or a hover outline spills out of
// its box, and one cut at the edge would show.
const CULL_MARGIN: f32 = 64;

fn cull_push(view: [4]f32) ?[4]f32 {
    std.debug.assert(view[2] >= 0);
    std.debug.assert(view[3] >= 0);
    const prev = g_cull;
    g_cull = if (prev) |c| clip_isect(c, view) else view;
    return prev;
}

fn cull_overlaps(c: [4]f32, rect: [4]f32) bool {
    std.debug.assert(rect[2] >= 0);
    std.debug.assert(rect[3] >= 0);
    return rect[0] + rect[2] >= c[0] - CULL_MARGIN and rect[0] <= c[0] + c[2] + CULL_MARGIN and
        rect[1] + rect[3] >= c[1] - CULL_MARGIN and rect[1] <= c[1] + c[3] + CULL_MARGIN;
}

// A subtree outside the viewport: nothing of it is seen, but what it tells the app still
// holds. Its rect_out boxes are written, so an overlay anchored to a row scrolled away keeps
// following it; a custom leaf still draws, so a focused field keeps its editor and an
// animation its frames, but its geometry is dropped. Boxes and text, the bulk, are skipped.
fn draw_culled(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    n: *Node,
    depth: u32,
    ox: f32,
    oy: f32,
    pc: ?*paint.PaintContext,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(g_cull != null);
    if (depth > MAX_DEPTH) return;
    if (!n.cull_walk) return; // nothing below writes a rect or has effects: skip it whole
    const r = eng.get_bounds(n.id);
    const x = r.origin.x + ox;
    const y = r.origin.y + oy;
    if (n.ext().rect_out) |ro| ro.* = .{ x, y, r.size.width, r.size.height };
    if (n.kind == .leaf) if (n.leaf_draw) |d| {
        const prims = b.prims.items.len;
        const sprites = b.sprites.items.len;
        const colors = b.color_sprites.items.len;
        try d(b, n.leaf_ctx, .{ .origin = .{ .x = x, .y = y }, .size = r.size });
        b.prims.shrinkRetainingCapacity(prims);
        b.sprites.shrinkRetainingCapacity(sprites);
        b.color_sprites.shrinkRetainingCapacity(colors);
    };
    // The children sit where draw_tree would put them: a scroll's under its offset, a
    // slide's beside its page. A parallax's depend on its clock, so they keep the box's.
    const e = n.ext();
    const sx: f32 = if (e.scroll) |st| (if (e.scroll_across) st.x else 0) else 0;
    const sy: f32 = if (e.scroll) |st| (if (e.scroll_across) 0 else st.y) else 0;
    const cx = ox + (e.slide_px orelse 0) - sx;
    const cy = oy - sy;
    for (n.children) |child| try draw_culled(b, eng, child, depth + 1, cx, cy, pc);
}

// After the children: whether draw_culled must enter this subtree.
fn needs_cull_walk(n: *const Node) bool {
    if (n.ext().rect_out != null) return true;
    if (n.kind == .leaf and n.leaf_draw != null and !n.leaf_pure) return true;
    for (n.children) |child| if (child.cull_walk) return true;
    return false;
}

// Whether a windowed scroll moved or resized this frame and so needs one more frame: its
// rows were built for the old offset. One frame per change, never more: once the offset
// and the viewport hold, it stops.
// Reaching or leaving the end counts: what the app shows for it was built before the draw.
fn windowed_moved(st: *const ScrollState, was_y: f32, was_vh: f32, was_at_end: bool) bool {
    std.debug.assert(st.viewport_h >= 0);
    std.debug.assert(was_vh >= 0);
    return st.windowed and
        (st.y != was_y or st.viewport_h != was_vh or st.at_end != was_at_end);
}

test "a windowed scroll asks for a frame only when its offset or viewport changed" {
    var st: ScrollState = .{ .y = 40, .viewport_h = 200 };
    try std.testing.expect(!windowed_moved(&st, 0, 200, false)); // not windowed: never
    st.windowed = true;
    try std.testing.expect(windowed_moved(&st, 0, 200, false)); // scrolled
    try std.testing.expect(windowed_moved(&st, 40, 100, false)); // resized
    try std.testing.expect(!windowed_moved(&st, 40, 200, false)); // settled: no more frames
    try std.testing.expect(windowed_moved(&st, 40, 200, true)); // left the end
}

const END_EPS: f32 = 2; // rounding, and a finger resting on the end, still count as there

pub fn scroll_at_end(st: *const ScrollState) bool {
    return st.at_end and !st.jumped and st.y == st.seen_y;
}

// Move y by `dy` without the coast in progress noticing.
pub fn scroll_shift(st: *ScrollState, dy: f32) void {
    st.y += dy;
    st.seen_y += dy;
    if (st.fling.active) st.fling.from += dy;
}

// The end is now at `end_y`: go along with it. What a finger already moved, or an iOS
// overscroll, is kept, so a slow drag still gets away while rows stream in.
pub fn scroll_follow_end(st: *ScrollState, end_y: f32) void {
    std.debug.assert(end_y >= 0);
    if (st.follow_end and scroll_at_end(st) and end_y != st.end_y) {
        const off = st.y - st.end_y;
        // Before the end: the content fitted. More than a viewport past it is no overscroll: the
        // list was cleared while scrolled away.
        const to = end_y + if (off < -END_EPS or off > st.viewport_h) 0 else off;
        scroll_shift(st, to - st.y);
        st.y = to;
        st.seen_y = to;
    }
    st.end_y = end_y;
}

pub fn scroll_note_end(st: *ScrollState) void {
    st.at_end = st.end_y <= END_EPS or st.y >= st.end_y - END_EPS;
    st.seen_y = st.y;
    st.jumped = false;
}

test "a followed end takes the offset along, a scroll away stays put" {
    var st: ScrollState = .{ .follow_end = true, .viewport_h = 100 };
    scroll_follow_end(&st, 0);
    scroll_note_end(&st);
    try std.testing.expect(st.at_end); // fits
    st.y = -30; // pulled past the top on iOS while it fits
    scroll_note_end(&st);
    scroll_follow_end(&st, 100);
    scroll_note_end(&st);
    try std.testing.expectEqual(@as(f32, 100), st.y);
    scroll_follow_end(&st, 40); // the viewport grew
    scroll_note_end(&st);
    try std.testing.expectEqual(@as(f32, 40), st.y);
    st.y = 52; // overscrolled past the bottom
    scroll_note_end(&st);
    scroll_follow_end(&st, 60);
    try std.testing.expectEqual(@as(f32, 72), st.y);

    // A drag of 1 pt a frame gets away though the end moves every frame.
    st.y = 60;
    for (1..5) |i| {
        scroll_note_end(&st);
        scroll_follow_end(&st, 60 + @as(f32, @floatFromInt(i)) * 20);
        st.y -= 1;
    }
    scroll_note_end(&st);
    try std.testing.expect(!st.at_end);

    // The app moved it: the next end leaves it alone.
    st = .{ .follow_end = true, .at_end = true, .end_y = 500, .seen_y = 500, .y = 0 };
    scroll_follow_end(&st, 600);
    try std.testing.expectEqual(@as(f32, 0), st.y);

    st = .{ .at_end = true, .end_y = 500, .seen_y = 500, .y = 500 }; // not following
    scroll_follow_end(&st, 600);
    try std.testing.expectEqual(@as(f32, 500), st.y);
}

// The child kept its natural height (flex_shrink 0), so its laid-out height is
// the real content extent to clamp the scroll against.
fn draw_scroll(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    ox: f32,
    oy: f32,
    pc: ?*paint.PaintContext,
    view: [4]f32,
    st: *ScrollState,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH); // the cap draw_tree relies on, before recursing
    std.debug.assert(n.children.len == 1);
    const vw = view[2];
    const vh = view[3];
    std.debug.assert(vw >= 0);
    std.debug.assert(vh >= 0);
    const content_h = eng.get_bounds(n.children[0].id).size.height;
    const max_y = @max(0, content_h - vh);
    // When the soft keyboard covers the bottom of this viewport, allow scrolling the content
    // up past it, so a focused field down there can be revealed (otherwise content that fits
    // the full height but not the keyboard-reduced height would be unscrollable).
    var eff_max_y = max_y;
    st.usable_h = vh;
    if (pc) |p| {
        const vb = view[1] + vh;
        const line = kbd_line(p);
        if (line < vb) {
            const usable = @max(1, vh - (vb - line));
            eff_max_y = @max(0, content_h - usable);
            st.usable_h = usable;
        }
    }
    const was_y = st.y;
    const was_vh = st.viewport_h;
    const was_at_end = st.at_end;
    st.viewport_h = vh;
    scroll_follow_end(st, eff_max_y);
    if (builtin.os.tag == .ios) {
        if (pc) |p| scroll_step_ios(p, st, eff_max_y, vh, view);
    } else if (comptime flings) {
        if (pc) |p| scroll_step_fling(p, st, &st.y, -p.wheel_dy, 1, eff_max_y, view);
    } else {
        if (pc) |p| if (p.pointer_over(view[0], view[1], vw, vh)) {
            st.y -= p.wheel_dy;
        };
        st.y = std.math.clamp(st.y, 0, eff_max_y);
    }
    if (pc) |p| p.note_wheel(view, 1, st.y, eff_max_y);
    // Keyboard-aware scroll: when a text field is focused and the soft keyboard would cover
    // it (its bottom is below the keyboard line), nudge this scroll so the field sits just
    // above the keyboard - once per focus, so it never fights the user's own scrolling. The
    // field rect is from the prior frame (show_text_field runs as a child), so it converges
    // in a frame.
    if (pc) |p| if (p.focused_field_rect) |fr| {
        const fcx = fr[0] + fr[2] * 0.5;
        const inside = fcx >= view[0] and fcx <= view[0] + vw and fr[1] >= view[1] - 1 and fr[1] <= view[1] + vh;
        if (inside) {
            // A new field, or the same one asking for more room below it (a message
            // appeared under a code input): adjust once more.
            if (p.focused_field_id != p.kbd_scrolled_id or fr[3] > p.kbd_scrolled_h) {
                p.kbd_scrolled_id = p.focused_field_id;
                p.kbd_scrolled_top = 1e9;
            }
            p.kbd_scrolled_h = fr[3];
            // The keyboard appeared or is still rising: keep the field just above it.
            const line = kbd_line(p);
            if (line < p.kbd_scrolled_top) {
                const field_bottom = fr[1] + fr[3];
                const margin: f32 = 14;
                if (field_bottom > line - margin and eff_max_y > 0) {
                    st.y = std.math.clamp(st.y + (field_bottom - (line - margin)), 0, eff_max_y);
                }
                p.kbd_scrolled_top = line;
            }
        }
    };
    scroll_note_end(st);
    // After the keyboard nudge too: it moves y as much as a scroll, and the rows near the field
    // were built for the old offset.
    if (windowed_moved(st, was_y, was_vh, was_at_end)) if (pc) |p| {
        p.animating = true;
    };

    const prim0 = b.prims.items.len;
    const spr0 = b.sprites.items.len;
    const cspr0 = b.color_sprites.items.len;
    const hit0 = if (pc) |p| p.hitboxes.items.len else 0; // the content's own hitboxes
    const prev_clip = if (pc) |p| p.push_hit_clip(view) else null;
    const prev_cull = cull_push(view);
    for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox, oy - st.y, pc);
    g_cull = prev_cull;
    if (pc) |p| p.pop_hit_clip(prev_clip);
    if (comptime flings) {
        draw_stretch(b, st, 1, view, .{ prim0, spr0, cspr0 });
        if (pc) |p| if (st.fling.active) p.note_coast(view, @intFromPtr(st), hit0);
    }
    for (b.prims.items[prim0..]) |*p| switch (p.*) {
        inline else => |*v| {
            v.clip_bounds = clip_isect(v.clip_bounds, view);
        },
    };
    for (b.sprites.items[spr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
    for (b.color_sprites.items[cspr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);

    const bar = n.ext().scroll_bar;
    if (max_y > 0 and bar == .auto) {
        const shown = if (is_web) std.math.clamp(st.y, 0, max_y) else st.y;
        try draw_scrollbar(b, theme, view, content_h, shown);
    }
}

const SCROLLBAR_W: f32 = 6;
const SCROLLBAR_INSET: f32 = 2;
const SCROLLBAR_THUMB_MIN: f32 = 24;
const SCROLLBAR_THUMB_ALPHA: f32 = 0.4; // no theme token for chrome alpha; named here

// A horizontal scroll: the same viewport as draw_scroll, panning across a row wider than it by
// state.x. The wheel's or trackpad's horizontal delta moves it while hovered, and so does a
// finger dragged across it (the touch backends lock a drag to the axis it set off along).
fn draw_hscroll(
    b: *RenderBuilder,
    eng: *LayoutEngine,
    theme: *const Theme,
    n: *Node,
    depth: u32,
    ox: f32,
    oy: f32,
    pc: ?*paint.PaintContext,
    view: [4]f32,
    st: *ScrollState,
) RenderError!void {
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(n.children.len == 1);
    const vw = view[2];
    std.debug.assert(vw >= 0);
    std.debug.assert(view[3] >= 0);
    const content_w = eng.get_bounds(n.children[0].id).size.width;
    const max_x = @max(0, content_w - vw);
    if (builtin.os.tag == .ios) {
        // iOS: a flick coasts and the ends rubber-band, as its vertical scroll does.
        if (pc) |p| {
            const now: f64 = p.now_s;
            const hover = p.pointer_over(view[0], view[1], vw, view[3]);
            if (coast_step(st, &st.x, now, hover, -p.wheel_dx, max_x, vw)) p.move();
        }
    } else if (comptime flings) {
        if (pc) |p| scroll_step_fling(p, st, &st.x, -p.wheel_dx, 0, max_x, view);
    } else {
        if (pc) |p| if (p.pointer_over(view[0], view[1], vw, view[3])) {
            st.x -= p.wheel_dx;
        };
        st.x = std.math.clamp(st.x, 0, max_x);
        std.debug.assert(st.x >= 0);
        std.debug.assert(st.x <= max_x);
    }
    if (pc) |p| p.note_hscroll(.{ view[0], view[1], vw, view[3] });
    if (pc) |p| p.note_wheel(view, 0, st.x, max_x);

    const prim0 = b.prims.items.len;
    const spr0 = b.sprites.items.len;
    const cspr0 = b.color_sprites.items.len;
    const hit0 = if (pc) |p| p.hitboxes.items.len else 0; // the content's own hitboxes
    const prev_clip = if (pc) |p| p.push_hit_clip(view) else null;
    const prev_cull = cull_push(view);
    for (n.children) |child| try draw_tree(b, eng, theme, child, depth + 1, ox - st.x, oy, pc);
    g_cull = prev_cull;
    if (pc) |p| p.pop_hit_clip(prev_clip);
    if (comptime flings) {
        draw_stretch(b, st, 0, view, .{ prim0, spr0, cspr0 });
        if (pc) |p| if (st.fling.active) p.note_coast(view, @intFromPtr(st), hit0);
    }
    for (b.prims.items[prim0..]) |*p| switch (p.*) {
        inline else => |*v| {
            v.clip_bounds = clip_isect(v.clip_bounds, view);
        },
    };
    for (b.sprites.items[spr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);
    for (b.color_sprites.items[cspr0..]) |*s| s.clip_bounds = clip_isect(s.clip_bounds, view);

    if (max_x > 0 and n.ext().scroll_bar == .auto) {
        const track = @max(0, vw - SCROLLBAR_INSET * 2);
        const thumb_min = @min(track, SCROLLBAR_THUMB_MIN);
        const thumb = @max(thumb_min, track * vw / content_w);
        const shown = if (is_web) std.math.clamp(st.x, 0, max_x) else st.x;
        const thumb_x = view[0] + SCROLLBAR_INSET + (shown / max_x) * (track - thumb);
        const thumb_y = view[1] + view[3] - SCROLLBAR_W - SCROLLBAR_INSET;
        var q = Quad.init(thumb_x, thumb_y, thumb, SCROLLBAR_W);
        var bar = theme.muted_foreground;
        bar.a = SCROLLBAR_THUMB_ALPHA;
        _ = q.set_background(bar).set_corner_radius(SCROLLBAR_W / 2);
        try b.append_quad(q);
    }
}

// Appended after the content clip so the thumb stays visible (unclipped).
fn draw_scrollbar(
    b: *RenderBuilder,
    theme: *const Theme,
    view: [4]f32,
    content_h: f32,
    sy: f32,
) RenderError!void {
    std.debug.assert(content_h > 0);
    std.debug.assert(view[3] >= 0);
    const vh = view[3];
    const track = @max(0, vh - SCROLLBAR_INSET * 2);
    const thumb = @max(@min(track, SCROLLBAR_THUMB_MIN), track * vh / content_h);
    const span = @max(1, content_h - vh);
    const thumb_y = view[1] + SCROLLBAR_INSET + (sy / span) * (track - thumb);
    const tx = view[0] + view[2] - SCROLLBAR_W - SCROLLBAR_INSET;
    var q = Quad.init(tx, thumb_y, SCROLLBAR_W, thumb);
    var bar = theme.muted_foreground;
    bar.a = SCROLLBAR_THUMB_ALPHA;
    _ = q.set_background(bar).set_corner_radius(SCROLLBAR_W / 2);
    try b.append_quad(q);
}

// Draws top-down (parent before child = correct z-order). The caller resets the
// arena + eng.clear() before building the tree.
pub fn render(
    eng: *LayoutEngine,
    b: *RenderBuilder,
    theme: *const Theme,
    root: *Node,
    viewport: SizeF,
    pc: ?*paint.PaintContext,
) RenderError!void {
    try render_at(eng, b, theme, root, .{ .origin = .{ .x = 0, .y = 0 }, .size = viewport }, pc);
}

// Lay out against body.size and draw translated to body.origin. The shell hands
// the consumer a body rect inset below the default titlebar; pass it here and the
// whole tree sits below the band with zero coordinate math at the call site.
pub fn render_at(
    eng: *LayoutEngine,
    b: *RenderBuilder,
    theme: *const Theme,
    root: *Node,
    body: BoundsF,
    pc: ?*paint.PaintContext,
) RenderError!void {
    try render_fitted(eng, b, theme, root, body, pc, false);
}

// With `is_fitted` the window is made as high as the tree wants to be, as far as it can.
pub fn render_fitted(
    eng: *LayoutEngine,
    b: *RenderBuilder,
    theme: *const Theme,
    root: *Node,
    bounds: BoundsF,
    pc: ?*paint.PaintContext,
    is_fitted: bool,
) RenderError!void {
    var body = bounds;
    const prev_measure_b = measure_b;
    measure_b = b;
    defer measure_b = prev_measure_b;
    debug.poll(if (pc) |p| p.now_s else null);
    if (comptime debug.tools) {
        if (debug.any_on()) dbg_n = 0;
    }
    const prev_cull = g_cull;
    g_cull = null; // a tree starts unculled; only a scroll or slide viewport narrows it
    defer g_cull = prev_cull;
    try register_tree(eng, b, root, 0);
    eng.set_root(root.id);
    if (is_fitted) {
        const top = body.origin.y;
        const height = custom_shell.fit_height(top + eng.natural_height(body.size.width));
        body.size.height = @max(height - top, 0);
    }
    eng.compute(body.size);
    try draw_tree(b, eng, theme, root, 0, body.origin.x, body.origin.y, pc);
    if (comptime semantics.enabled) if (pc) |p| if (p.semantics.collecting) {
        const from = semantics.count(&p.semantics);
        semantics.collect(&p.semantics, eng, root, .{ body.origin.x, body.origin.y });
        const area = [4]f32{ body.origin.x, body.origin.y, body.size.width, body.size.height };
        try semantics.draw_ring(&p.semantics, b, from, theme.primary, area);
        if (comptime debug.tools) {
            if (debug.semantics_on()) try semantics.draw_overlay(&p.semantics, b, from);
        }
    };
    if (comptime debug.tools) {
        if (debug.any_on()) try debug_flush(b, body);
    }
}

// Development-only: after the whole tree has drawn (so the overlay sits on top), emit the
// box outlines + self-describing labels and/or dump the layout to the log.
fn debug_flush(b: *RenderBuilder, region: BoundsF) RenderError!void {
    const recs = dbg_buf[0..dbg_n];
    if (debug.mode.dump) dump_layout(recs, region);
    if (debug.mode.boxes) {
        for (recs) |rc| {
            var q = Quad.init(rc.x, rc.y, rc.w, rc.h);
            _ = q.set_border_color(overlay_color(rc.depth)).set_border_width(1);
            try b.append_quad(q);
        }
    }
    if (debug.mode.labels) {
        const sty = label.Style{ .font_size = 9, .weight = .medium, .color = Rgba.from_hex(0xffef5a) };
        for (recs) |rc| {
            if (rc.w < 22 or rc.h < 11) continue; // skip nodes too small to annotate legibly
            var buf: [96]u8 = undefined;
            const s = if (rc.name.len > 0)
                std.fmt.bufPrint(&buf, "{s} {d:.1},{d:.1} {d:.1}x{d:.1}", .{ rc.name[0..@min(rc.name.len, 32)], rc.x, rc.y, rc.w, rc.h }) catch continue
            else
                std.fmt.bufPrint(&buf, "{d:.1},{d:.1} {d:.1}x{d:.1}", .{ rc.x, rc.y, rc.w, rc.h }) catch continue;
            const m = label.measure(b, s, sty);
            var bg = Quad.init(rc.x, rc.y, m.width + 4, sty.font_size + 4);
            _ = bg.set_background(.{ .r = 0, .g = 0, .b = 0, .a = 0.72 });
            b.append_quad(bg) catch {};
            _ = label.render(b, rc.x + 2, rc.y + 1, s, sty) catch {};
        }
    }
    dbg_n = 0;
}

fn overlay_color(depth: u16) Rgba {
    return switch (depth % 5) {
        0 => Rgba.from_hex(0xff3b30),
        1 => Rgba.from_hex(0x34c759),
        2 => Rgba.from_hex(0x0a84ff),
        3 => Rgba.from_hex(0xff9f0a),
        else => Rgba.from_hex(0xbf5af2),
    };
}

fn dump_layout(recs: []const DbgRec, region: BoundsF) void {
    const log = std.log.scoped(.zigui_dbg);
    log.info("layout dump begin: {d} nodes in the region at {d:.1},{d:.1} {d:.1}x{d:.1}", .{
        recs.len, region.origin.x, region.origin.y, region.size.width, region.size.height,
    });
    for (recs) |rc| {
        var tb: [48]u8 = undefined;
        var nb: [48]u8 = undefined;
        const t = json_text(&tb, rc.text);
        const nm = json_text(&nb, rc.name);
        log.info("{{\"d\":{d},\"k\":\"{s}\",\"n\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1},\"w\":{d:.1},\"h\":{d:.1},\"t\":\"{s}\"}}", .{
            rc.depth, kind_name(rc.kind), nm, rc.x, rc.y, rc.w, rc.h, t,
        });
    }
    log.info("layout dump end", .{});
}

fn kind_name(k: u8) []const u8 {
    return switch (@as(Kind, @fromBackingInt(@intCast(k)))) {
        .box => "box",
        .text => "text",
        .leaf => "leaf",
    };
}

// Copy text into buf, capped and with JSON-breaking bytes neutralised, for the dump.
fn json_text(buf: []u8, s: []const u8) []const u8 {
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |c, i| {
        buf[i] = switch (c) {
            '"', '\\' => '\'',
            '\n', '\r', '\t' => ' ',
            else => c,
        };
    }
    return buf[0..n];
}

const CullProbe = struct {
    draws: u32 = 0,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        std.debug.assert(@intFromPtr(b) != 0);
        std.debug.assert(@intFromPtr(ctx) != 0);
        return SizeF.init(10, 10);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        std.debug.assert(r.size.width >= 0);
        std.debug.assert(r.size.height >= 0);
        const self: *CullProbe = @ptrCast(@alignCast(ctx));
        self.draws += 1;
        const q = primitives.Quad.init(r.origin.x, r.origin.y, r.size.width, r.size.height);
        try b.append_quad(q);
    }
};

test "a scroll draws its visible rows; culled rect_out and effect leaves run, pure ones skip" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 2000;
    var kids: [rows]*Node = undefined;
    var last_rect: [4]f32 = .{ -1, -1, -1, -1 };
    var probe: CullProbe = .{};
    var pure_probe: CullProbe = .{};
    for (&kids, 0..) |*k, i| {
        const fill = Rgba{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 };
        const ro: ?*[4]f32 = if (i == rows - 1) &last_rect else null;
        k.* = col(a, .{ .height = 20, .bg = fill, .rect_out = ro }, &.{});
    }
    // The last row holds a leaf, as a focused field would: far below the viewport.
    kids[rows - 1].children = &.{leaf(a, CullProbe.measure, CullProbe.draw, &probe)};
    // A row away with a leaf that only draws: culled, so never called.
    kids[rows - 50].children = &.{leaf_pure(a, CullProbe.measure, CullProbe.draw, &pure_probe)};
    // A flex container lays out at most MAX_FLEX_CHILDREN: groups of 100, as an app nests them.
    var groups: [rows / 100]*Node = undefined;
    for (&groups, 0..) |*g, i| g.* = col(a, .{}, kids[i * 100 ..][0..100]);
    var st: ScrollState = .{};
    const root = scroll(a, &st, .{ .height = 200, .width = 300 }, col(a, .{}, &groups));
    var eng = LayoutEngine.init(gpa);
    defer eng.deinit();
    var prims: std.ArrayListUnmanaged(primitives.Primitive) = .empty;
    defer prims.deinit(gpa);
    var sprites: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty;
    var colors: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty;
    var b = RenderBuilder{
        .prims = &prims,
        .sprites = &sprites,
        .color_sprites = &colors,
        .color_atlas = undefined, // boxes only: no text is shaped or drawn
        .text_system = undefined,
        .allocator = gpa,
        .scale_factor = 2,
    };
    const theme = Theme.default_light();
    const body: BoundsF = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 300, .height = 200 },
    };
    try render_at(&eng, &b, &theme, root, body, null);
    // About 200/20 rows plus the margin each side, not 2000.
    try std.testing.expect(prims.items.len < 40);
    try std.testing.expect(prims.items.len >= 10);
    try std.testing.expectEqual(@as(f32, (rows - 1) * 20), last_rect[1]);
    try std.testing.expectEqual(@as(u32, 1), probe.draws); // drawn, its quad dropped
    try std.testing.expectEqual(@as(u32, 0), pure_probe.draws);
    try std.testing.expect(!kids[10].cull_walk); // a plain culled row is not entered
    try std.testing.expect(kids[rows - 1].cull_walk and root.cull_walk);
    try std.testing.expect(g_cull == null); // the tree's rect does not leak to the next one
}

test "a horizontal scroll clamps its x, offsets its row and draws only the columns in view" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cols = 100;
    var kids: [cols]*Node = undefined;
    var first_rect: [4]f32 = .{ -1, -1, -1, -1 };
    var last_rect: [4]f32 = .{ -1, -1, -1, -1 };
    for (&kids, 0..) |*k, i| {
        const fill = Rgba{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 };
        const ro: ?*[4]f32 = if (i == 0) &first_rect else if (i == cols - 1) &last_rect else null;
        k.* = col(a, .{ .width = 50, .height = 40, .bg = fill, .rect_out = ro }, &.{});
    }
    var st: ScrollState = .{ .x = 1e9 }; // past the end: clamped to the last column
    const opts: ScrollOpts = .{ .width = 300, .height = 40, .axis = .horizontal };
    const root = scroll(a, &st, opts, row(a, .{}, &kids));
    var eng = LayoutEngine.init(gpa);
    defer eng.deinit();
    var prims: std.ArrayListUnmanaged(primitives.Primitive) = .empty;
    defer prims.deinit(gpa);
    var sprites: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty;
    var colors: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty;
    var b = RenderBuilder{
        .prims = &prims,
        .sprites = &sprites,
        .color_sprites = &colors,
        .color_atlas = undefined, // boxes only: no text is shaped or drawn
        .text_system = undefined,
        .allocator = gpa,
        .scale_factor = 2,
    };
    const theme = Theme.default_light();
    const body: BoundsF = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 300, .height = 40 },
    };
    try render_at(&eng, &b, &theme, root, body, null);
    try std.testing.expectEqual(@as(f32, cols * 50 - 300), st.x);
    try std.testing.expectEqual(@as(f32, 0), st.y);
    try std.testing.expectEqual(@as(f32, 250), last_rect[0]); // the last column ends at the edge
    try std.testing.expectEqual(@as(f32, -(cols * 50 - 300)), first_rect[0]);
    try std.testing.expect(prims.items.len < 20); // the visible six and the margin, not 100
    try std.testing.expect(g_cull == null);
}

// The family a text node draws in: its own, or the label default.
fn text_family(n: *const Node) []const u8 {
    std.debug.assert(n.kind == .text);
    const default = (label.Style{}).font_family;
    std.debug.assert(default.len > 0);
    return if (n.ext().font_family.len > 0) n.ext().font_family else default;
}

test "switching ligatures changes every text node's measure inputs" {
    var n = Node{ .kind = .text, .text = "a => b" };
    const before = text_inputs(&n);
    text_system.set_ligatures(true); // the default, so the shaping itself stays as it was
    const after = text_inputs(&n);
    try std.testing.expect(before.shaping != after.shaping);
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&after)));
}

test "a plain box or text carries no extra, a box with a rare field carries one" {
    comptime std.debug.assert(@sizeOf(Node) <= 336); // the hot part a frame writes per node
    var buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const plain = col(a, .{ .pad = .md, .bg = .{ .r = 1, .g = 1, .b = 1, .a = 1 } }, &.{});
    try std.testing.expect(plain.extra == null);
    try std.testing.expectEqual(@as(?*[4]f32, null), plain.ext().rect_out);
    const label_node = text(a, "x", .{});
    try std.testing.expect(label_node.extra == null);
    var rect: [4]f32 = .{ 0, 0, 0, 0 };
    const anchored = row(a, .{ .rect_out = &rect, .name = "anchor" }, &.{label_node});
    try std.testing.expect(anchored.extra != null);
    try std.testing.expectEqual(@as(?*[4]f32, &rect), anchored.ext().rect_out);
    try std.testing.expectEqualStrings("anchor", anchored.ext().name);
    const mono = text(a, "y", .{ .font_family = "mono" });
    try std.testing.expectEqualStrings("mono", mono.ext().font_family);
}

test "every box option that lives in NodeExtra makes the box carry one" {
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const S = struct {
        fn drag(_: ?*anyopaque, _: f32, _: f32) void {}
        fn end(_: ?*anyopaque) void {}
        fn press(_: ?*anyopaque) void {}
        fn point(_: ?*anyopaque, _: f32, _: f32) void {}
    };
    var rect: [4]f32 = .{ 0, 0, 0, 0 };
    const black: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    const one_each = [_]Cfg{
        .{ .radii = .{ 1, 1, 1, 1 } }, .{ .border_dash = .{ 2, 0 } },
        .{ .border_dash = .{ 0, 2 } }, .{ .shadow = .{ .color = black, .blur = 2 } },
        .{ .on_drag = S.drag },        .{ .on_drag_end = S.end },
        .{ .on_drag_cancel = S.end },  .{ .yield_vertical = true },
        .{ .on_long_press = S.press }, .{ .hover_id = "h" },
        .{ .rect_out = &rect },        .{ .backdrop_mask = true },
        .{ .frost = true },            .{ .layer = true },
        .{ .name = "n" },              .{ .on_context = S.point },
    };
    for (one_each) |cfg| try std.testing.expect(col(a, cfg, &.{}).extra != null);
    try std.testing.expect(col(a, .{ .on_context = S.point }, &.{}).ext().on_context == S.point);
    try std.testing.expect(col(a, .{ .name = "", .hover_id = "" }, &.{}).extra == null);
}
