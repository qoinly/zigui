const std = @import("std");
const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;
const geometry = @import("geometry.zig");
const color = @import("color.zig");
const primitives = @import("primitives.zig");

const Allocator = std.mem.Allocator;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;

pub const FontId = u32;
pub const GlyphId = u32;

pub const FontWeight = enum(u16) {
    thin = 100,
    extra_light = 200,
    light = 300,
    normal = 400,
    medium = 500,
    semi_bold = 600,
    bold = 700,
    extra_bold = 800,
    black = 900,

    pub fn to_f32(self: FontWeight) f32 {
        return @floatFromInt(@backingInt(self));
    }
};

pub const TextDecoration = enum {
    none,
    underline,
    strikethrough,
    underline_wavy,
};

pub const TextOverflow = union(enum) {
    wrap,
    ellipsis: []const u8,
    truncate,

    pub const default_ellipsis = "...";

    pub fn is_ellipsis(self: TextOverflow) bool {
        return switch (self) {
            .ellipsis => true,
            else => false,
        };
    }
};

pub const WhiteSpace = enum { normal, nowrap };

pub const FontMetrics = struct {
    units_per_em: u32,
    ascent: f32,
    descent: f32,
    line_gap: f32,
    cap_height: f32,
    x_height: f32,
};

pub const LineLayout = struct {
    width: f32,
    ascent: f32,
    descent: f32,
    // Glyph-ink extent above/below the baseline (points). Tracks real drawn
    // ink, not the font line box, so centering on it is exact for any casing.
    ink_ascent: f32,
    ink_descent: f32,
    runs: []const ShapedRun,
};

pub const ShapedLine = struct {
    text: []const u8,
    font_size: f32,
    width: f32,
    ascent: f32,
    descent: f32,
    ink_ascent: f32,
    ink_descent: f32,
    runs: []const ShapedRun,

    pub fn line_height(self: ShapedLine) f32 {
        return self.ascent + self.descent;
    }

    pub fn height(self: ShapedLine, multiplier: f32) f32 {
        return self.line_height() * multiplier;
    }
};

pub const ShapedRun = struct {
    font_id: FontId,
    glyphs: []const ShapedGlyph,
};

pub const ShapedGlyph = struct {
    id: GlyphId,
    position: geometry.Point(f32),
    index: usize,
    is_emoji: bool = false,
};

pub const RenderGlyphParams = struct {
    font_id: FontId,
    glyph_id: GlyphId,
    font_size: f32,
    subpixel_variant: geometry.Point(u8),
    scale_factor: f32,
    is_emoji: bool = false,
};

pub const GlyphBitmap = struct {
    width: u32,
    height: u32,
    data: []const u8,
    is_colored: bool = false, // true = RGBA8, false = alpha8

    pub fn bytes_per_pixel(self: GlyphBitmap) u32 {
        return if (self.is_colored) 4 else 1;
    }

    pub fn bytes_per_row(self: GlyphBitmap) u32 {
        return self.width * self.bytes_per_pixel();
    }
};

// Hashed as raw bytes, so the layout is fixed and the padding a named zero: an undefined pad
// byte would make the same glyph hash differently from one call site to the next, so it
// would be rasterized and uploaded again.
pub const GlyphKey = extern struct {
    font_id: FontId,
    glyph_id: GlyphId,
    font_size_bits: u32,
    subpixel_x: u8,
    subpixel_y: u8,
    is_emoji: bool,
    padding: u8 = 0,

    comptime {
        std.debug.assert(@sizeOf(GlyphKey) == 16);
    }

    pub fn from_params(params: RenderGlyphParams) GlyphKey {
        return .{
            .font_id = params.font_id,
            .glyph_id = params.glyph_id,
            .font_size_bits = @bitCast(params.font_size * params.scale_factor),
            .subpixel_x = params.subpixel_variant.x,
            .subpixel_y = params.subpixel_variant.y,
            .is_emoji = params.is_emoji,
        };
    }

    // Seed 0 = glyph domain in the shared atlas; IconSystem uses 1.
    pub fn hash(self: GlyphKey) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self));
    }
};

// What a rasteriser returns for a glyph that has no ink, as apart from null for a failure.
pub const NO_INK: GlyphBitmap = .{ .width = 0, .height = 0, .data = &.{} };

// The glyphs known to have no ink, by the key the atlases use (font, glyph, size, scale), so a
// space is not rasterised again every frame it is on screen: the atlases only hold tiles with
// pixels. A glyph enters when its rasteriser returned a bitmap with no pixels, never when it
// returned nothing: a failure remembered would leave a glyph that has ink blank for good.
pub const NoInk = struct {
    keys: std.AutoHashMapUnmanaged(u64, void) = .empty,
    // The atlas generation the keys were learnt in. Nothing a rebuild does changes whether a
    // glyph has ink; starting over with the atlas keeps one rule for both: what was learnt
    // from a rasteriser lasts until the tiles learnt from it are dropped.
    generation: u32 = 0,

    // A few glyphs (space, no-break space, tab) per font and size in use come to tens of keys.
    // At the limit the set starts over; the keys still in use cost one rasterise each again.
    pub const LIMIT: u32 = 1024;

    pub fn deinit(self: *NoInk, allocator: Allocator) void {
        self.keys.deinit(allocator);
    }

    pub fn has(self: *NoInk, key: u64, generation: u32) bool {
        if (generation != self.generation) {
            self.keys.clearRetainingCapacity();
            self.generation = generation;
        }
        std.debug.assert(self.keys.count() <= LIMIT);
        return self.keys.contains(key);
    }

    // What the rasteriser answered for `key`. True when the glyph has no ink: there is
    // nothing to draw, now or the next time.
    pub fn learn(self: *NoInk, allocator: Allocator, key: u64, bitmap: ?GlyphBitmap) bool {
        const b = bitmap orelse return false;
        if (b.width > 0 and b.height > 0) return false;
        if (self.keys.count() >= LIMIT) self.keys.clearRetainingCapacity();
        // Not kept when there is no memory: it is rasterised again next time.
        self.keys.put(allocator, key, {}) catch {};
        std.debug.assert(self.keys.count() <= LIMIT);
        return true;
    }
};

pub const AtlasTile = struct {
    texture_id: u32,
    bounds: geometry.Bounds(u32),
    raster_origin: geometry.Point(i32),
    is_colored: bool = false,
};

pub const PlatformTextSystem = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        font_id: *const fn (ptr: *anyopaque, family: []const u8, weight: FontWeight) FontId,
        font_metrics: *const fn (ptr: *anyopaque, font_id: FontId, font_size: f32) FontMetrics,
        layout_line: *const fn (
            ptr: *anyopaque,
            text: []const u8,
            font_size: f32,
            font_id: FontId,
        ) LineLayout,
        // Null: the glyph could not be rasterised now (no font yet, no memory); it is asked
        // for again the next frame. NO_INK, or any bitmap with no width or no height: the
        // glyph has no ink at this size (a space), which is remembered, so say it only when
        // it is so. Otherwise its pixels.
        rasterize_glyph: *const fn (ptr: *anyopaque, params: RenderGlyphParams) ?GlyphBitmap,
        glyph_raster_bounds: *const fn (
            ptr: *anyopaque,
            params: RenderGlyphParams,
        ) geometry.Bounds(i32),
    };

    pub fn font_id(self: PlatformTextSystem, family: []const u8, weight: FontWeight) FontId {
        return self.vtable.font_id(self.ptr, family, weight);
    }

    pub fn font_metrics(self: PlatformTextSystem, id: FontId, font_size: f32) FontMetrics {
        return self.vtable.font_metrics(self.ptr, id, font_size);
    }

    pub fn layout_line(
        self: PlatformTextSystem,
        text: []const u8,
        font_size: f32,
        id: FontId,
    ) LineLayout {
        return self.vtable.layout_line(self.ptr, text, font_size, id);
    }

    pub fn rasterize_glyph(self: PlatformTextSystem, params: RenderGlyphParams) ?GlyphBitmap {
        return self.vtable.rasterize_glyph(self.ptr, params);
    }

    pub fn glyph_raster_bounds(
        self: PlatformTextSystem,
        params: RenderGlyphParams,
    ) geometry.Bounds(i32) {
        return self.vtable.glyph_raster_bounds(self.ptr, params);
    }
};

pub const TextStyle = struct {
    color: ?color.Rgba = null,
    font_size: ?f32 = null,
    font_weight: ?FontWeight = null,
    line_height: ?f32 = null,
    font_family: ?[]const u8 = null,
    decoration: ?TextDecoration = null,
    decoration_color: ?color.Rgba = null,
    overflow: ?TextOverflow = null,
    white_space: ?WhiteSpace = null,
    line_clamp: ?u32 = null,

    pub fn merge_with(self: TextStyle, inherited: TextStyle) TextStyle {
        var result: TextStyle = .{};
        inline for (@typeInfo(TextStyle).@"struct".field_names) |field| {
            @field(result, field) =
                @field(self, field) orelse @field(inherited, field);
        }
        return result;
    }

    pub const default_style = TextStyle{
        .color = color.Rgba.white,
        .font_size = 14.0,
        .font_weight = .normal,
        .line_height = 1.3,
        .font_family = null,
        .decoration = .none,
        .decoration_color = null,
        .overflow = .wrap,
        .white_space = .normal,
        .line_clamp = null,
    };
};

// Android (os.tag == .linux) cannot dlopen the private system freetype/harfbuzz,
// so it rasterizes through android.graphics instead; the GPU atlas below is
// backend-neutral and stays shared with Linux.
const native_text_mod = if (builtin.abi.isAndroid())
    @import("platform/android/text_system.zig")
else if (is_web)
    @import("platform/web/text_system.zig")
else switch (builtin.os.tag) {
    .macos, .ios => @import("platform/macos/text_system.zig"),
    .windows => @import("platform/windows/text_system.zig"),
    .linux => @import("platform/linux/text_system.zig"),
    else => @compileError("zigui: unsupported OS for TextSystem"),
};

const NativeText = if (builtin.abi.isAndroid())
    native_text_mod.AndroidTextSystem
else if (is_web)
    native_text_mod.WebTextSystem
else switch (builtin.os.tag) {
    .macos, .ios => native_text_mod.MacTextSystem,
    .windows => native_text_mod.WinTextSystem,
    .linux => native_text_mod.LinuxTextSystem,
    else => @compileError("zigui: unsupported OS for TextSystem"),
};

// Register a bundled font FILE (process-global) so it resolves by family name
// through the normal pipeline. Returns false on backends that don't support it.
pub fn register_app_font(path: []const u8) bool {
    if (@hasDecl(native_text_mod, "register_app_font"))
        return native_text_mod.register_app_font(path);
    return false;
}

// Enable/disable ligatures + contextual alternates for all shaping. No-op on
// backends that don't support it.
pub fn set_ligatures(on: bool) void {
    if (@hasDecl(native_text_mod, "set_ligatures")) native_text_mod.set_ligatures(on);
    shaping_epoch_value +%= 1;
}

// Changes whenever a process-wide shaping setting does, so a layout pass that kept last
// frame's text sizes (they are measured inputs, see node.text_inputs) measures again.
var shaping_epoch_value: u32 = 0;
pub fn shaping_epoch() u32 {
    return shaping_epoch_value;
}

const NativeAtlas = if (is_web)
    @import("platform/web/atlas.zig").MonoAtlas
else switch (builtin.os.tag) {
    .macos => @import("platform/macos/mono_atlas.zig").MetalMonoAtlas,
    .ios => @import("platform/macos/mono_atlas.zig").MetalMonoAtlas,
    .windows => @import("platform/windows/atlas.zig").WinMonoAtlas,
    .linux => @import("platform/linux/atlas.zig").LinuxMonoAtlas,
    else => @compileError("zigui: unsupported OS for mono atlas"),
};

// The RGBA atlas for color glyphs (emoji). Same type the app-icon path uses, so glyphs and icons
// share one color texture; the two key with different seeds so they can't collide.
pub const ColorAtlas = if (is_web)
    @import("platform/web/atlas.zig").ColorAtlas
else switch (builtin.os.tag) {
    .macos => @import("platform/macos/mono_atlas.zig").MetalColorAtlas,
    .ios => @import("platform/macos/mono_atlas.zig").MetalColorAtlas,
    .windows => @import("platform/windows/atlas.zig").WinColorAtlas,
    .linux => @import("platform/linux/atlas.zig").LinuxColorAtlas,
    else => @compileError("zigui: unsupported OS for color atlas"),
};

pub const MonoAtlas = NativeAtlas;

const UNSET_FONT_ID: FontId = std.math.maxInt(FontId);

// layout_line returns runs/glyphs in reused scratch buffers, so this cache
// must own copies. Most labels are static across frames, so caching turns
// near-all per-frame reshaping into a hash hit.
// `epoch` is shaping_epoch() when the line was shaped: a line shaped before ligatures were
// switched has other glyphs and widths, so it must not answer for the line after.
const ShapeKey = struct { text: []const u8, size: f32, fid: FontId, epoch: u32 };

const ShapeKeyCtx = struct {
    pub fn hash(_: ShapeKeyCtx, k: ShapeKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.text);
        h.update(std.mem.asBytes(&k.size));
        h.update(std.mem.asBytes(&k.fid));
        h.update(std.mem.asBytes(&k.epoch));
        return h.final();
    }
    pub fn eql(_: ShapeKeyCtx, a: ShapeKey, b: ShapeKey) bool {
        return a.fid == b.fid and a.size == b.size and a.epoch == b.epoch and
            std.mem.eql(u8, a.text, b.text);
    }
};

const ShapeEntry = struct {
    slab: []align(SLAB_ALIGN) u8, // the one allocation: runs, then glyphs, then the text
    text: []const u8, // in the slab; also the key's text backing
    runs: []ShapedRun, // in the slab
    width: f32,
    ascent: f32,
    descent: f32,
    ink_ascent: f32,
    ink_descent: f32,
    used: u32, // the frame that last read it; a line handed out this frame is never evicted
};

const ShapeCache = std.HashMap(
    ShapeKey,
    ShapeEntry,
    ShapeKeyCtx,
    std.hash_map.default_max_load_percentage,
);
// The bytes shaped lines may hold: their slabs plus every slot of the map, empty or not.
// Past it, a line not read for EVICT_IDLE_FRAMES goes first, then any not read this frame;
// a frame whose own lines fill the budget shapes the rest without keeping them. Measured on
// a dashboard of real rows: 300 rows held 1,030 lines in 0.31 MB of slabs, 3,000 rows 6,430
// lines in 1.95 MB; 8 MiB leaves about three times that with the map's slots. A clear-all
// at 4,096 lines instead re-shapes every string every frame in such a view (layout 1.3 s a
// frame at 3,000 rows, against 0.28 s with this budget).
pub const SHAPE_CACHE_BYTES: usize = 8 * 1024 * 1024;
const EVICT_IDLE_FRAMES: u32 = 120;
const SLAB_ALIGN = @max(@alignOf(ShapedRun), @alignOf(ShapedGlyph));
// One slot of the map (key, value, metadata byte): the map's capacity counts against the budget,
// so ten thousand short strings count too, and a map grown once keeps counting.
const SLOT_BYTES: usize = @sizeOf(ShapeKey) + @sizeOf(ShapeEntry) + 1;

pub const TextSystem = struct {
    allocator: Allocator,
    native: NativeText,
    atlas: NativeAtlas,
    default_font_id: FontId = UNSET_FONT_ID,
    shape_cache: ShapeCache,
    shape_bytes: usize = 0, // the lines' slabs; with the map's slots, held against shape_budget
    shape_budget: usize = SHAPE_CACHE_BYTES,
    frame: u32 = 1, // advanced by next_frame; entries remember the last one that read them
    swept: u32 = 0, // the frame of the last eviction sweep: at most one a frame
    no_ink: NoInk = .{},

    pub fn init(allocator: Allocator, device: *anyopaque) TextSystem {
        return .{
            .allocator = allocator,
            .native = NativeText.init(allocator),
            .atlas = NativeAtlas.init(allocator, device),
            .shape_cache = ShapeCache.init(allocator),
        };
    }

    pub fn deinit(self: *TextSystem) void {
        self.clear_shape_cache();
        self.shape_cache.deinit();
        self.no_ink.deinit(self.allocator);
        self.atlas.deinit();
        self.native.deinit();
    }

    fn clear_shape_cache(self: *TextSystem) void {
        var it = self.shape_cache.iterator();
        while (it.next()) |e| self.allocator.free(e.value_ptr.slab);
        self.shape_cache.clearRetainingCapacity();
        self.shape_bytes = 0;
    }

    // The map's footprint once it holds `count` lines: its slots at the capacity it has, or
    // the doubled one a put past the max load would grow it to.
    fn map_bytes(self: *const TextSystem, count: usize) usize {
        const cap: usize = self.shape_cache.capacity();
        const load = std.hash_map.default_max_load_percentage;
        const fits = count * 100 <= cap * load;
        const grown = std.math.ceilPowerOfTwoAssert(usize, count * 100 / load + 1);
        const slots = if (fits) cap else @max(8, grown);
        std.debug.assert(slots >= cap);
        return slots * SLOT_BYTES;
    }

    fn total_bytes(self: *const TextSystem, extra_slab: usize, extra_lines: usize) usize {
        const lines = self.shape_cache.count() + extra_lines;
        return self.shape_bytes + extra_slab + self.map_bytes(lines);
    }

    // A new frame begins: lines read from now on are this frame's, and may not be evicted
    // until the next one.
    pub fn next_frame(self: *TextSystem) void {
        std.debug.assert(self.shape_bytes <= self.shape_budget);
        self.frame +%= 1;
        if (self.frame == 0) self.frame = 1; // 0 never names a frame
        std.debug.assert(self.frame != 0);
    }

    // Frees cached lines until a line of `slab` bytes fits: first those idle for
    // EVICT_IDLE_FRAMES, then any this frame has not read. False when this frame's own lines
    // fill the budget. A sweep that removed lines rehashes, since removal leaves tombstones and
    // a map that only evicts never grows to clear them: lookups of missing strings would end
    // up probing the whole table.
    fn make_room(self: *TextSystem, slab: usize) bool {
        std.debug.assert(slab > 0);
        if (self.total_bytes(slab, 1) <= self.shape_budget) return true;
        if (self.swept == self.frame) return false; // one O(n) sweep a frame at most
        self.swept = self.frame;
        var removed: usize = 0;
        defer if (removed > 0) self.shape_cache.rehash();
        for ([_]u32{ EVICT_IDLE_FRAMES, 1 }) |idle| {
            var it = self.shape_cache.iterator();
            while (it.next()) |e| {
                if (self.frame -% e.value_ptr.used < idle) continue;
                self.shape_bytes -= e.value_ptr.slab.len;
                self.allocator.free(e.value_ptr.slab);
                self.shape_cache.removeByPtr(e.key_ptr);
                removed += 1;
            }
            if (self.total_bytes(slab, 1) <= self.shape_budget) return true;
        }
        std.debug.assert(self.shape_bytes <= self.shape_budget);
        return false;
    }

    pub fn platform(self: *TextSystem) PlatformTextSystem {
        return self.native.platform_text_system();
    }

    pub fn ensure_default_font(self: *TextSystem) void {
        if (self.default_font_id == UNSET_FONT_ID) {
            self.default_font_id = self.platform().font_id(".AppleSystemUIFont", .normal);
        }
    }

    pub fn shape_text(
        self: *TextSystem,
        text: []const u8,
        font_size: f32,
        font_id: ?FontId,
    ) ShapedLine {
        std.debug.assert(font_size > 0);
        self.ensure_default_font();
        const fid = font_id orelse self.default_font_id;

        std.debug.assert(std.math.isFinite(font_size)); // a key of NaN would never match
        if (self.lookup_line(text, font_size, fid)) |line| return line;

        const layout = self.platform().layout_line(text, font_size, fid);

        const cached = self.cache_line(text, font_size, fid, layout) catch {
            // Alloc failed: hand back the scratch-backed layout. Valid only
            // until the next shape call, which is how the caller consumes it.
            return .{
                .text = text,
                .font_size = font_size,
                .width = layout.width,
                .ascent = layout.ascent,
                .descent = layout.descent,
                .ink_ascent = layout.ink_ascent,
                .ink_descent = layout.ink_descent,
                .runs = layout.runs,
            };
        };
        return cached;
    }

    // The line as shaped earlier at this size, font and shaping setting, marked read.
    fn lookup_line(self: *TextSystem, text: []const u8, font_size: f32, fid: FontId) ?ShapedLine {
        std.debug.assert(font_size > 0);
        const epoch = shaping_epoch();
        const key: ShapeKey = .{ .text = text, .size = font_size, .fid = fid, .epoch = epoch };
        const e = self.shape_cache.getPtr(key) orelse return null;
        e.used = self.frame;
        std.debug.assert(e.text.len == text.len);
        return .{
            .text = e.text,
            .font_size = font_size,
            .width = e.width,
            .ascent = e.ascent,
            .descent = e.descent,
            .ink_ascent = e.ink_ascent,
            .ink_descent = e.ink_descent,
            .runs = e.runs,
        };
    }

    fn cache_line(
        self: *TextSystem,
        text: []const u8,
        font_size: f32,
        fid: FontId,
        layout: LineLayout,
    ) !ShapedLine {
        var total: usize = 0;
        for (layout.runs) |r| total += r.glyphs.len;
        // One slab per line: its runs, its glyphs (aligned after them), then its text.
        const runs_end = layout.runs.len * @sizeOf(ShapedRun);
        const glyphs_at = std.mem.alignForward(usize, runs_end, @alignOf(ShapedGlyph));
        const text_at = glyphs_at + total * @sizeOf(ShapedGlyph);
        const size = text_at + text.len;
        if (!self.make_room(size)) return error.OutOfMemory; // shaped, not kept

        const slab = try self.allocator.alignedAlloc(u8, .fromByteUnits(SLAB_ALIGN), size);
        errdefer self.allocator.free(slab);
        const runs: []ShapedRun = @alignCast(std.mem.bytesAsSlice(ShapedRun, slab[0..runs_end]));
        const glyph_bytes = slab[glyphs_at..text_at];
        const glyphs: []ShapedGlyph = @alignCast(std.mem.bytesAsSlice(ShapedGlyph, glyph_bytes));
        const owned_text = slab[text_at..];
        @memcpy(owned_text, text);

        var gi: usize = 0;
        for (layout.runs, 0..) |r, i| {
            const start = gi;
            @memcpy(glyphs[start .. start + r.glyphs.len], r.glyphs);
            gi += r.glyphs.len;
            runs[i] = .{ .font_id = r.font_id, .glyphs = glyphs[start..gi] };
        }
        std.debug.assert(gi == total);

        const key: ShapeKey = .{
            .text = owned_text,
            .size = font_size,
            .fid = fid,
            .epoch = shaping_epoch(),
        };
        try self.shape_cache.put(key, .{
            .slab = slab,
            .text = owned_text,
            .runs = runs,
            .width = layout.width,
            .ascent = layout.ascent,
            .descent = layout.descent,
            .ink_ascent = layout.ink_ascent,
            .ink_descent = layout.ink_descent,
            .used = self.frame,
        });
        self.shape_bytes += size;
        std.debug.assert(self.total_bytes(0, 0) <= self.shape_budget);

        return .{
            .text = owned_text,
            .font_size = font_size,
            .width = layout.width,
            .ascent = layout.ascent,
            .descent = layout.descent,
            .ink_ascent = layout.ink_ascent,
            .ink_descent = layout.ink_descent,
            .runs = runs,
        };
    }

    pub fn get_font_id(self: *TextSystem, family: []const u8, weight: FontWeight) FontId {
        return self.platform().font_id(family, weight);
    }

    pub fn get_font_metrics(self: *TextSystem, font_id: FontId, font_size: f32) FontMetrics {
        return self.platform().font_metrics(font_id, font_size);
    }

    pub fn mono_atlas_texture(self: *TextSystem) ?*anyopaque {
        return self.atlas.get_texture();
    }

    pub fn mono_atlas(self: *TextSystem) *NativeAtlas {
        return &self.atlas;
    }

    // The pixel geometry a glyph tile maps to on screen (shared by the mono and color sprite builds).
    const SpriteGeom = struct { sx: f32, sy: f32, w: f32, h: f32, u0: f32, v0: f32, uw: f32, vh: f32 };

    fn sprite_geom(t: AtlasTile, atlas_size_px: f32, gx: f32, origin_x: f32, origin_y: f32, scale_factor: f32) SpriteGeom {
        const tw_px: f32 = @floatFromInt(t.bounds.size.width);
        const th_px: f32 = @floatFromInt(t.bounds.size.height);
        const ox_px: f32 = @floatFromInt(t.bounds.origin.x);
        const oy_px: f32 = @floatFromInt(t.bounds.origin.y);
        const raster_x_pt: f32 = @as(f32, @floatFromInt(t.raster_origin.x)) / scale_factor;
        const raster_y_pt: f32 = @as(f32, @floatFromInt(t.raster_origin.y)) / scale_factor;
        var sx = origin_x + gx + raster_x_pt;
        var sy = origin_y + raster_y_pt;
        // At 1x a fractional position drags the glyph through the linear sampler half a pixel out of
        // phase (visible blur). At 2x+ subpixel placement is finer than the eye; leave it.
        if (scale_factor == 1.0) {
            sx = @round(sx);
            sy = @round(sy);
        }
        return .{
            .sx = sx,
            .sy = sy,
            .w = tw_px / scale_factor,
            .h = th_px / scale_factor,
            .u0 = ox_px / atlas_size_px,
            .v0 = oy_px / atlas_size_px,
            .uw = tw_px / atlas_size_px,
            .vh = th_px / atlas_size_px,
        };
    }

    // origin_{x,y} = baseline position in point coords (top-left viewport). Emoji (color-bitmap) glyphs
    // go to the color atlas + color_sprites, drawn RGBA without a tint; everything else stays mono.
    pub fn sprites_for_line(
        self: *TextSystem,
        line: ShapedLine,
        origin_x: f32,
        origin_y: f32,
        rgba: color.Rgba,
        scale_factor: f32,
        sprites: *std.ArrayListUnmanaged(MonochromeSprite),
        color_atlas: *ColorAtlas,
        color_sprites: *std.ArrayListUnmanaged(PolychromeSprite),
        out_allocator: Allocator,
    ) !void {
        std.debug.assert(scale_factor > 0);
        const mono_size_px: f32 = @floatFromInt(self.atlas.get_texture_size());
        const color_size_px: f32 = @floatFromInt(color_atlas.get_texture_size());

        for (line.runs) |run| {
            for (run.glyphs) |g| {
                const params = RenderGlyphParams{
                    .font_id = run.font_id,
                    .glyph_id = g.id,
                    .font_size = line.font_size,
                    .subpixel_variant = .{ .x = 0, .y = 0 },
                    .scale_factor = scale_factor,
                    .is_emoji = false,
                };
                const key = GlyphKey.from_params(params);
                const key_hash = key.hash();
                // Seed 2 = color-glyph domain in the shared color atlas (icons use their own keys).
                const color_hash = std.hash.Wyhash.hash(2, std.mem.asBytes(&key));

                if (self.atlas.get(key_hash)) |t| {
                    const s = sprite_geom(t, mono_size_px, g.position.x, origin_x, origin_y, scale_factor);
                    try sprites.append(out_allocator, .{ .position = .{ s.sx, s.sy }, .size = .{ s.w, s.h }, .uv_origin = .{ s.u0, s.v0 }, .uv_size = .{ s.uw, s.vh }, .sprite_color = .{ rgba.r, rgba.g, rgba.b, rgba.a } });
                    continue;
                }
                if (color_atlas.get(color_hash)) |t| {
                    const s = sprite_geom(t, color_size_px, g.position.x, origin_x, origin_y, scale_factor);
                    try color_sprites.append(out_allocator, .{ .position = .{ s.sx, s.sy }, .size = .{ s.w, s.h }, .uv_origin = .{ s.u0, s.v0 }, .uv_size = .{ s.uw, s.vh } });
                    continue;
                }

                if (self.no_ink.has(key_hash, self.atlas.generation())) continue;
                // An atlas that refused this glyph and has gained no room since would refuse
                // it again: it is not rasterised only for that.
                if (comptime @hasDecl(NativeAtlas, "refused")) {
                    if (self.atlas.refused(key_hash) or color_atlas.refused(color_hash)) continue;
                }

                // First encounter: rasterize and route by whether it came back as a color bitmap.
                const bitmap = self.platform().rasterize_glyph(params);
                if (self.no_ink.learn(self.allocator, key_hash, bitmap)) continue;
                if (bitmap == null) continue;
                const bounds = self.platform().glyph_raster_bounds(params);
                const colored = if (bitmap) |bm| bm.is_colored else false;
                if (colored) {
                    const t = color_atlas.get_or_insert(color_hash, bitmap, bounds.origin) orelse continue;
                    const s = sprite_geom(t, color_size_px, g.position.x, origin_x, origin_y, scale_factor);
                    try color_sprites.append(out_allocator, .{ .position = .{ s.sx, s.sy }, .size = .{ s.w, s.h }, .uv_origin = .{ s.u0, s.v0 }, .uv_size = .{ s.uw, s.vh } });
                } else {
                    const t = self.atlas.get_or_insert(key_hash, bitmap, bounds.origin) orelse continue;
                    const s = sprite_geom(t, mono_size_px, g.position.x, origin_x, origin_y, scale_factor);
                    try sprites.append(out_allocator, .{ .position = .{ s.sx, s.sy }, .size = .{ s.w, s.h }, .uv_origin = .{ s.u0, s.v0 }, .uv_size = .{ s.uw, s.vh }, .sprite_color = .{ rgba.r, rgba.g, rgba.b, rgba.a } });
                }
            }
        }
    }
};

test "FontWeight toF32" {
    try std.testing.expect(FontWeight.normal.to_f32() == 400);
    try std.testing.expect(FontWeight.bold.to_f32() == 700);
}

test "TextStyle.mergeWith inherits when null" {
    const a: TextStyle = .{ .font_size = 16 };
    const b: TextStyle = .{ .font_size = 14, .font_weight = .bold };
    const m = a.merge_with(b);
    try std.testing.expect(m.font_size.? == 16);
    try std.testing.expect(m.font_weight.? == .bold);
}

test "a glyph is known to have no ink only once its rasteriser said so, never after a failure" {
    const a = std.testing.allocator;
    var set: NoInk = .{};
    defer set.deinit(a);
    // The rasteriser failed (fonts not ready): asked again, however often it fails.
    try std.testing.expect(!set.learn(a, 7, null));
    try std.testing.expect(!set.learn(a, 7, null));
    try std.testing.expect(!set.has(7, 0));
    // It has ink: nothing to remember here, the atlas holds its tile.
    const pixels: [15]u8 = @splat(0xff);
    const ink: GlyphBitmap = .{ .width = 3, .height = 5, .data = &pixels };
    try std.testing.expect(!set.learn(a, 7, ink));
    try std.testing.expect(!set.has(7, 0));
    // No ink, said with a bitmap of no pixels: remembered under its own key only.
    try std.testing.expect(set.learn(a, 8, NO_INK));
    try std.testing.expect(set.learn(a, 9, .{ .width = 4, .height = 0, .data = &.{} }));
    try std.testing.expect(set.has(8, 0) and set.has(9, 0));
    try std.testing.expect(!set.has(7, 0) and !set.has(10, 0));
    // An atlas rebuild starts the set over.
    try std.testing.expect(!set.has(8, 1));
    try std.testing.expect(!set.has(9, 1));
    try std.testing.expectEqual(@as(u32, 0), set.keys.count());
}

test "the set of glyphs with no ink starts over at its limit instead of growing" {
    const a = std.testing.allocator;
    var set: NoInk = .{};
    defer set.deinit(a);
    var key: u64 = 0;
    while (key < NoInk.LIMIT) : (key += 1) try std.testing.expect(set.learn(a, key, NO_INK));
    try std.testing.expectEqual(NoInk.LIMIT, set.keys.count());
    try std.testing.expect(set.has(0, 0) and set.has(NoInk.LIMIT - 1, 0));
    try std.testing.expect(set.learn(a, NoInk.LIMIT, NO_INK));
    try std.testing.expectEqual(@as(u32, 1), set.keys.count());
    // A key dropped there is only rasterised once more, and found again.
    try std.testing.expect(!set.has(0, 0));
    try std.testing.expect(set.learn(a, 0, NO_INK));
    try std.testing.expect(set.has(0, 0));
}

test "GlyphKey.fromParams bit-casts font_size" {
    const params = RenderGlyphParams{
        .font_id = 1,
        .glyph_id = 42,
        .font_size = 16.0,
        .subpixel_variant = .{ .x = 0, .y = 0 },
        .scale_factor = 2.0,
        .is_emoji = false,
    };
    const key = GlyphKey.from_params(params);
    try std.testing.expect(key.font_id == 1 and key.glyph_id == 42);
    try std.testing.expect(key.font_size_bits == @as(u32, @bitCast(@as(f32, 32.0))));
}

// A cache over native text it never calls: cache_line and the lookup are all a test needs.
fn test_cache(gpa: Allocator, budget: usize) TextSystem {
    return .{
        .allocator = gpa,
        .native = undefined,
        .atlas = undefined,
        .shape_cache = ShapeCache.init(gpa),
        .shape_budget = budget,
    };
}

fn ts_epoch() u32 {
    return shaping_epoch();
}

fn test_line(ts: *TextSystem, text: []const u8) !ShapedLine {
    const glyphs = [_]ShapedGlyph{
        .{ .id = 1, .position = .{ .x = 0, .y = 0 }, .index = 0 },
        .{ .id = 2, .position = .{ .x = 7, .y = 0 }, .index = 1 },
    };
    const runs = [_]ShapedRun{.{ .font_id = 3, .glyphs = &glyphs }};
    const layout: LineLayout = .{
        .width = 14,
        .ascent = 10,
        .descent = 3,
        .ink_ascent = 9,
        .ink_descent = 2,
        .runs = &runs,
    };
    return ts.cache_line(text, 13, 3, layout);
}

test "the shape cache evicts idle lines under its byte budget, never one read this frame" {
    const gpa = std.testing.allocator;
    var ts = test_cache(gpa, 4096);
    defer {
        ts.clear_shape_cache();
        ts.shape_cache.deinit();
    }
    // One slab per line holds its runs, glyphs and text, and the line points into it.
    const first = try test_line(&ts, "alpha");
    try std.testing.expectEqualStrings("alpha", first.text);
    try std.testing.expectEqual(@as(usize, 2), first.runs[0].glyphs.len);
    try std.testing.expectEqual(@as(f32, 7), first.runs[0].glyphs[1].position.x);
    // Fill the budget within one frame: past it, lines shape but are not kept.
    var buf: [16]u8 = undefined;
    var kept: usize = 1;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const t = try std.fmt.bufPrint(&buf, "line {d}", .{i});
        if (test_line(&ts, t)) |_| kept += 1 else |_| {}
    }
    try std.testing.expect(kept < 200);
    try std.testing.expect(ts.shape_bytes <= ts.shape_budget);
    try std.testing.expectEqual(kept, ts.shape_cache.count()); // nothing read this frame went
    // A later frame keeps what it reads and makes room by dropping the rest.
    ts.next_frame();
    const alpha: ShapeKey = .{ .text = "alpha", .size = 13, .fid = 3, .epoch = ts_epoch() };
    ts.shape_cache.getPtr(alpha).?.used = ts.frame; // read this frame, as shape_text marks it
    _ = try test_line(&ts, "a new one");
    try std.testing.expect(ts.shape_cache.getPtr(alpha) != null);
    const fresh: ShapeKey = .{ .text = "a new one", .size = 13, .fid = 3, .epoch = ts_epoch() };
    try std.testing.expect(ts.shape_cache.getPtr(fresh) != null);
    try std.testing.expect(ts.shape_bytes <= ts.shape_budget);
}

test "a cache that keeps evicting keeps free slots, so a miss stops early" {
    const gpa = std.testing.allocator;
    var ts = test_cache(gpa, 16 * 1024);
    defer {
        ts.clear_shape_cache();
        ts.shape_cache.deinit();
    }
    var buf: [24]u8 = undefined;
    var frame: u32 = 0;
    while (frame < 2000) : (frame += 1) {
        ts.next_frame();
        var k: u32 = 0;
        while (k < 8) : (k += 1) {
            const t = try std.fmt.bufPrint(&buf, "f{d} s{d}", .{ frame, k });
            _ = test_line(&ts, t) catch {};
        }
        // Rehashing after a sweep clears the tombstones its removals left, so the map keeps
        // room within the budget and this frame's lines are still kept.
        try std.testing.expect(free_slots(&ts.shape_cache) > 0);
        try std.testing.expect(ts.total_bytes(0, 0) <= ts.shape_budget);
        const last_text = try std.fmt.bufPrint(&buf, "f{d} s7", .{frame});
        const last: ShapeKey = .{ .text = last_text, .size = 13, .fid = 3, .epoch = ts_epoch() };
        try std.testing.expect(ts.shape_cache.getPtr(last) != null);
    }
}

// Slots neither holding a line nor a tombstone: a lookup that misses stops at the first one,
// so with none left it probes the whole table.
fn free_slots(map: *const ShapeCache) usize {
    const meta = map.unmanaged.metadata orelse return 0;
    var n: usize = 0;
    for (meta[0..map.capacity()]) |m| {
        if (m.isFree()) n += 1;
    }
    return n;
}

test "a line shaped before ligatures were switched is not the line after" {
    const gpa = std.testing.allocator;
    var ts = test_cache(gpa, 64 * 1024);
    defer {
        ts.clear_shape_cache();
        ts.shape_cache.deinit();
    }
    _ = try test_line(&ts, "a => b"); // 14 wide, as shaped now
    try std.testing.expectEqual(@as(f32, 14), ts.lookup_line("a => b", 13, 3).?.width);
    set_ligatures(true); // the default, so the native shaping stays as it was
    // The width shaped before the switch no longer answers: the next shape_text shapes anew.
    try std.testing.expect(ts.lookup_line("a => b", 13, 3) == null);
    const glyphs = [_]ShapedGlyph{.{ .id = 9, .position = .{ .x = 0, .y = 0 }, .index = 0 }};
    const runs = [_]ShapedRun{.{ .font_id = 3, .glyphs = &glyphs }};
    const one_glyph: LineLayout = .{
        .width = 20,
        .ascent = 10,
        .descent = 3,
        .ink_ascent = 9,
        .ink_descent = 2,
        .runs = &runs,
    };
    _ = try ts.cache_line("a => b", 13, 3, one_glyph);
    try std.testing.expectEqual(@as(f32, 20), ts.lookup_line("a => b", 13, 3).?.width);
    try std.testing.expectEqual(@as(usize, 2), ts.shape_cache.count()); // the old one ages out
}

test "a glyph key hashes the same whatever the memory it was built in held" {
    const params = RenderGlyphParams{
        .font_id = 3,
        .glyph_id = 41,
        .font_size = 13,
        .subpixel_variant = .{ .x = 0, .y = 0 },
        .scale_factor = 2,
        .is_emoji = false,
    };
    var dirty: GlyphKey = undefined;
    @memset(std.mem.asBytes(&dirty), 0xAA);
    dirty = GlyphKey.from_params(params);
    var clean: GlyphKey = undefined;
    @memset(std.mem.asBytes(&clean), 0);
    clean = GlyphKey.from_params(params);
    try std.testing.expectEqual(clean.hash(), dirty.hash());
}
