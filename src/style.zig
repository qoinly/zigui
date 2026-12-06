const geometry = @import("geometry.zig");
const tokens = @import("theme.zig");

pub const Length = union(enum) {
    auto,
    px: f32,
    percent: f32,

    pub const zero = Length{ .px = 0 };
};

// Escape hatch for hand-building a Style directly; the facade wraps these.
pub fn px(v: f32) Length {
    return .{ .px = v };
}
pub fn pct(v: f32) Length {
    return .{ .percent = v };
}
pub fn pad(v: f32) Edges(Length) {
    return Edges(Length).all(.{ .px = v });
}

pub const Display = enum { block, flex, none };

pub const FlexDirection = enum {
    row,
    row_reverse,
    column,
    column_reverse,

    pub fn is_row(self: FlexDirection) bool {
        return self == .row or self == .row_reverse;
    }

    pub fn is_reverse(self: FlexDirection) bool {
        return self == .row_reverse or self == .column_reverse;
    }
};

pub const FlexWrap = enum { no_wrap, wrap, wrap_reverse };

pub const JustifyContent = enum {
    flex_start,
    flex_end,
    center,
    space_between,
    space_around,
    space_evenly,
};

pub const AlignItems = enum {
    flex_start,
    flex_end,
    center,
    stretch,
    baseline,
};

pub const AlignSelf = enum {
    auto,
    flex_start,
    flex_end,
    center,
    stretch,
    baseline,
};

// Distinct from geometry.Edges (extern, numeric): non-extern, takes Length.
pub fn Edges(comptime T: type) type {
    return struct {
        top: T,
        right: T,
        bottom: T,
        left: T,

        const Self = @This();

        pub fn all(value: T) Self {
            return .{ .top = value, .right = value, .bottom = value, .left = value };
        }

        pub fn symmetric(vertical: T, horizontal: T) Self {
            return .{
                .top = vertical,
                .right = horizontal,
                .bottom = vertical,
                .left = horizontal,
            };
        }

        pub fn zero() Self {
            if (T == Length) return all(Length.zero);
            if (T == f32) return all(0);
            @compileError("Edges.zero() requires Length or f32; got " ++ @typeName(T));
        }
    };
}

// What the flex engine lays a node out by; a node's paint (fill, border, radius, shadow)
// is on the Node. Fields marked NYI are honored only as their comment says. Every field is
// copied into the engine and compared each frame, so position, overflow, margin, inset and a
// second set of paint fields, which nothing read, went.
pub const Style = struct {
    display: Display = .flex,
    // Z-stack: lay out every child at this node's full content box (overlapping),
    // drawn in order (later child on top). For layered overlays (a menu above a modal).
    layers: bool = false,

    flex_direction: FlexDirection = .row, // reverse: no-wrap flips order; wrap ignores it (NYI)
    flex_wrap: FlexWrap = .no_wrap, // wrap ok; wrap_reverse NYI (== wrap)
    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch, // baseline NYI (falls back to flex_start)

    align_self: AlignSelf = .auto,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1, // overflow shrinks by shrink*base, floored at min size
    flex_basis: Length = .auto,

    width: Length = .auto,
    height: Length = .auto,
    min_width: Length = .auto, // clamps resolved width (min wins over max)
    min_height: Length = .auto, // clamps resolved height (min wins over max)
    max_width: Length = .auto,
    max_height: Length = .auto,

    padding: Edges(Length) = Edges(Length).zero(), // px only (percent NYI)

    row_gap: Length = Length.zero, // px only (percent NYI)
    column_gap: Length = Length.zero, // px only (percent NYI)

    // Honored only on a wrap row: the engine slices the row into N equal tracks
    // (N resolved from the container width) instead of greedy width packing.
    grid_cols: ?tokens.GridCols = null,
};
