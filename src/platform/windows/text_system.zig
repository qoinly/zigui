// WinTextSystem: the MacTextSystem analogue over DirectWrite. Shaping is a plain
// per-codepoint advance walk - enough for UI labels, not real text layout. Glyph
// coverage arrives as cleartype-3x1 subpixel and is averaged to grayscale, since
// the atlas is single-channel alpha. A colour emoji is such a coverage per layer,
// blended to one RGBA tile for the colour atlas.

const std = @import("std");
const win32 = @import("win32.zig");
const com = @import("com.zig");
const dwrite = @import("dwrite.zig");
const wide_char = @import("wide_char.zig");
const glyph_color = @import("glyph_color.zig");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");

const Allocator = std.mem.Allocator;
const FontId = ts.FontId;
const FontWeight = ts.FontWeight;
const FontMetrics = ts.FontMetrics;
const LineLayout = ts.LineLayout;
const ShapedRun = ts.ShapedRun;
const ShapedGlyph = ts.ShapedGlyph;
const RenderGlyphParams = ts.RenderGlyphParams;
const GlyphBitmap = ts.GlyphBitmap;
const PlatformTextSystem = ts.PlatformTextSystem;

const FALLBACK_FAMILY = "Segoe UI";
const MAX_GLYPHS = 4096; // shaped-run cap; a longer line is truncated, not crashed

// The system families asked, in order, for a character the line's own font lacks: symbols
// before emoji (a check mark stays a text symbol), then Japanese, Chinese and Korean, then the
// scripts Segoe UI leaves to its siblings. A family this machine doesn't have is passed over.
// A character that is an emoji first asks EMOJI_SLOT before all of them.
const FALLBACK_CHAIN = [_][]const u8{
    "Segoe UI",
    "Segoe UI Symbol",
    "Segoe UI Emoji",
    "Yu Gothic UI",
    "Microsoft YaHei",
    "Malgun Gothic",
    "Microsoft JhengHei",
    "Nirmala UI",
    "Leelawadee UI",
    "Ebrima",
    "Segoe UI Historic",
};

const EMOJI_SLOT = 2;
comptime {
    std.debug.assert(std.mem.eql(u8, FALLBACK_CHAIN[EMOJI_SLOT], "Segoe UI Emoji"));
}

// A character's glyph in a fallback font; `font` is null when no family in the chain has one.
const Fallback = struct { font: ?FontId, gid: u16, metrics: dwrite.DWRITE_GLYPH_METRICS };
const FallbackKey = struct { cp: u32, emoji_first: bool };
const FALLBACK_CACHE_MAX = 4096;
const MAX_GLYPH_PIXELS = 1024 * 1024; // one rasterized glyph's pixel budget
const COLOR_LAYERS_MAX = 256; // a glyph that reaches it is drawn as text is

// App fonts live in their own DirectWrite collection built from the registered
// files (GDI AddFontResourceEx, even FR_PRIVATE, never reaches DirectWrite
// enumeration, so the collection must be built explicitly). Family lookup
// consults this collection before the system one. Process-global like the
// CoreText/fontconfig registrations on the other backends.
var g_app_fonts_added = false; // family caches drop on the next lookup
var g_app_collection: ?*dwrite.IDWriteFontCollection = null;
var g_app_files: [16]?*anyopaque = @splat(null); // IDWriteFontFile refs, kept for rebuilds
var g_app_file_count: usize = 0;

// Register a bundled font file so it resolves by family name. Requires
// IDWriteFactory5 (Win10 1703+); on older runtimes this reports unsupported
// and text falls back to the system families.
pub fn register_app_font(path: []const u8) bool {
    if (g_app_file_count == g_app_files.len) return false;

    var factory_raw: ?*anyopaque = null;
    if (com.failed(dwrite.DWriteCreateFactory(
        dwrite.DWRITE_FACTORY_TYPE_SHARED,
        &dwrite.IID_IDWriteFactory,
        &factory_raw,
    )) or factory_raw == null) return false;
    const factory: *dwrite.IDWriteFactory = @ptrCast(@alignCast(factory_raw.?));
    defer factory.release();

    var wbuf: [1024]u16 = undefined;
    if (!wide_char.fits(path, wbuf.len - 1)) return false; // a path cut short names another file
    const wlen = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], path) catch return false;
    wbuf[wlen] = 0;
    var file: ?*anyopaque = null;
    if (com.failed(factory.create_font_file_reference(@ptrCast(&wbuf), &file)) or file == null)
        return false;

    g_app_files[g_app_file_count] = file;
    g_app_file_count += 1;
    if (!rebuild_app_collection(factory)) {
        g_app_file_count -= 1;
        com.release(&g_app_files[g_app_file_count]);
        return false;
    }
    g_app_fonts_added = true;
    // GDI too, private to this process: the focused field's hidden EDIT lays its text out in
    // the field's own face, so its caret and the IME window line up with what the kit draws.
    // A failure only leaves the EDIT on its fallback face.
    _ = win32.AddFontResourceExW(@ptrCast(&wbuf), win32.FR_PRIVATE, null);
    return true;
}

fn rebuild_app_collection(factory: *dwrite.IDWriteFactory) bool {
    var f5_raw: ?*anyopaque = null;
    if (com.failed(com.query_interface(factory, &dwrite.IID_IDWriteFactory5, &f5_raw)) or
        f5_raw == null) return false;
    defer com.release(&f5_raw);
    const f5: *dwrite.IDWriteFactory5 = @ptrCast(@alignCast(f5_raw.?));

    var builder: ?*dwrite.IDWriteFontSetBuilder1 = null;
    if (com.failed(f5.create_font_set_builder(&builder)) or builder == null) return false;
    defer builder.?.release();

    for (g_app_files[0..g_app_file_count]) |file| {
        if (com.failed(builder.?.add_font_file(file.?))) return false;
    }
    var set: ?*anyopaque = null;
    if (com.failed(builder.?.create_font_set(&set)) or set == null) return false;
    defer com.release(&set);

    var coll: ?*dwrite.IDWriteFontCollection = null;
    if (com.failed(f5.create_font_collection_from_font_set(set.?, &coll)) or coll == null)
        return false;
    if (g_app_collection) |old| old.release();
    g_app_collection = coll;
    return true;
}

const FontEntry = struct {
    face: *dwrite.IDWriteFontFace,
    units_per_em: f32,
    ascent: f32,
    descent: f32,
    line_gap: f32,
    cap_height: f32,
    x_height: f32,
    has_color: bool,
};

// A colour glyph's layers, bottom first. Each analysis holds a reference until release().
const ColorLayers = struct {
    len: usize = 0,
    analyses: [COLOR_LAYERS_MAX]*dwrite.IDWriteGlyphRunAnalysis = undefined,
    layers: [COLOR_LAYERS_MAX]glyph_color.Layer = undefined,

    fn release(self: *ColorLayers) void {
        std.debug.assert(self.len <= COLOR_LAYERS_MAX);
        for (self.analyses[0..self.len]) |analysis| analysis.release();
        self.len = 0;
    }
};

pub const WinTextSystem = struct {
    allocator: Allocator,
    factory: ?*dwrite.IDWriteFactory = null,
    factory5: ?*dwrite.IDWriteFactory5 = null, // null before Windows 10 1703: no colour glyphs
    collection: ?*dwrite.IDWriteFontCollection = null,

    fonts: std.ArrayListUnmanaged(FontEntry) = .empty,
    font_cache: std.StringHashMapUnmanaged(FontId) = .empty,

    run_buffer: std.ArrayListUnmanaged(ShapedRun) = .empty,
    glyph_buffer: std.ArrayListUnmanaged(ShapedGlyph) = .empty,
    bitmap_buffer: std.ArrayListUnmanaged(u8) = .empty,
    codepoints: std.ArrayListUnmanaged(u32) = .empty,
    gids: std.ArrayListUnmanaged(u16) = .empty,
    gmetrics: std.ArrayListUnmanaged(dwrite.DWRITE_GLYPH_METRICS) = .empty,
    // The font each glyph of the line comes from: the line's own, or a fallback.
    gfonts: std.ArrayListUnmanaged(FontId) = .empty,
    // The chain's faces, made the first time a character needs them.
    fallback_fonts: [FALLBACK_CHAIN.len]?FontId = @splat(null),
    fallback_asked: [FALLBACK_CHAIN.len]bool = @splat(false),
    fallback_cache: std.AutoHashMapUnmanaged(FallbackKey, Fallback) = .empty,
    // The last glyph drawn in colour and its box, so that asking for the box after the pixels
    // does not lay out the layers again.
    color_drawn: ?struct { params: RenderGlyphParams, area: win32.RECT } = null,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        var self = Self{ .allocator = allocator };
        var factory: ?*anyopaque = null;
        if (com.succeeded(dwrite.DWriteCreateFactory(
            dwrite.DWRITE_FACTORY_TYPE_SHARED,
            &dwrite.IID_IDWriteFactory,
            &factory,
        ))) {
            self.factory = @ptrCast(@alignCast(factory.?));
            var factory5: ?*anyopaque = null;
            if (com.succeeded(com.query_interface(
                factory.?,
                &dwrite.IID_IDWriteFactory5,
                &factory5,
            ))) self.factory5 = @ptrCast(@alignCast(factory5));
            var collection: ?*dwrite.IDWriteFontCollection = null;
            if (com.succeeded(self.factory.?.get_system_font_collection(
                &collection,
                win32.FALSE,
            ))) {
                self.collection = collection;
            }
        }
        return self;
    }

    pub fn deinit(self: *Self) void {
        var it = self.font_cache.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.font_cache.deinit(self.allocator);
        for (self.fonts.items) |entry| entry.face.release();
        self.fonts.deinit(self.allocator);
        self.run_buffer.deinit(self.allocator);
        self.glyph_buffer.deinit(self.allocator);
        self.bitmap_buffer.deinit(self.allocator);
        self.codepoints.deinit(self.allocator);
        self.gids.deinit(self.allocator);
        self.gmetrics.deinit(self.allocator);
        self.gfonts.deinit(self.allocator);
        self.fallback_cache.deinit(self.allocator);
        if (self.collection) |c| c.release();
        com.release(&self.factory5);
        if (self.factory) |f| f.release();
    }

    pub fn platform_text_system(self: *Self) PlatformTextSystem {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = PlatformTextSystem.VTable{
        .font_id = font_id_impl,
        .font_metrics = font_metrics_impl,
        .layout_line = layout_line_impl,
        .rasterize_glyph = rasterize_glyph_impl,
        .glyph_raster_bounds = glyph_raster_bounds_impl,
    };

    fn font_id_impl(ptr: *anyopaque, family: []const u8, weight: FontWeight) FontId {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.get_or_create_font(family, weight);
    }

    fn font_metrics_impl(ptr: *anyopaque, font_id: FontId, font_size: f32) FontMetrics {
        const self: *Self = @ptrCast(@alignCast(ptr));
        std.debug.assert(font_id < self.fonts.items.len);
        const e = self.fonts.items[font_id];
        std.debug.assert(e.units_per_em > 0);
        const scale = font_size / e.units_per_em;
        return .{
            .units_per_em = @intFromFloat(e.units_per_em),
            .ascent = e.ascent * scale,
            .descent = e.descent * scale,
            .line_gap = e.line_gap * scale,
            .cap_height = e.cap_height * scale,
            .x_height = e.x_height * scale,
        };
    }

    fn layout_line_impl(
        ptr: *anyopaque,
        text: []const u8,
        font_size: f32,
        font_id: FontId,
    ) LineLayout {
        const self: *Self = @ptrCast(@alignCast(ptr));
        std.debug.assert(font_id < self.fonts.items.len);
        const e = self.fonts.items[font_id];
        std.debug.assert(e.units_per_em > 0);
        self.shape_codepoints(text, font_id) catch {};
        const n = self.gids.items.len;
        std.debug.assert(n <= MAX_GLYPHS);
        std.debug.assert(self.gfonts.items.len == n);

        self.glyph_buffer.clearRetainingCapacity();
        self.run_buffer.clearRetainingCapacity();
        // Room for the whole line first: the runs below are slices of this buffer.
        self.glyph_buffer.ensureTotalCapacity(self.allocator, n) catch {
            return empty_line(e, font_size);
        };
        var pen_x: f32 = 0;
        // Tight ink extent above/below the baseline across the line's glyphs, in px (each
        // glyph scaled by its own font's units). The Mac backend reads this
        // from CTLineGetImageBounds; here it comes from each glyph's black-box side
        // bearings, so centered_top centers identically on both platforms. Copying
        // the font ascent/descent (the line box) instead pushes short labels off
        // center.
        var ink_top: f32 = 0;
        var ink_bottom: f32 = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            self.glyph_buffer.appendAssumeCapacity(.{
                .id = self.gids.items[i],
                .position = .{ .x = pen_x, .y = 0 },
                .index = i,
                .is_emoji = false,
            });
            // A fallback glyph is measured in its own font's units.
            const scale = font_size / self.fonts.items[self.gfonts.items[i]].units_per_em;
            const gm = self.gmetrics.items[i];
            pen_x += @as(f32, @floatFromInt(gm.advanceWidth)) * scale;
            const advance_height: i32 = @intCast(gm.advanceHeight);
            const glyph_top: i32 = gm.verticalOriginY - gm.topSideBearing;
            const glyph_bottom: i32 = advance_height - gm.verticalOriginY - gm.bottomSideBearing;
            ink_top = @max(ink_top, @as(f32, @floatFromInt(glyph_top)) * scale);
            ink_bottom = @max(ink_bottom, @as(f32, @floatFromInt(glyph_bottom)) * scale);
        }

        // One run per stretch of glyphs from the same font.
        var start: usize = 0;
        while (start < n) {
            const run_font = self.gfonts.items[start];
            var end = start + 1;
            while (end < n and self.gfonts.items[end] == run_font) end += 1;
            self.run_buffer.append(self.allocator, .{
                .font_id = run_font,
                .glyphs = self.glyph_buffer.items[start..end],
            }) catch break;
            start = end;
        }
        if (n == 0) {
            const none: ShapedRun = .{ .font_id = font_id, .glyphs = &.{} };
            self.run_buffer.append(self.allocator, none) catch {};
        }

        const line_scale = font_size / e.units_per_em;
        const ascent = e.ascent * line_scale;
        const descent = e.descent * line_scale;
        // Whitespace-only lines have no black box; fall back to cap height so
        // centering does not collapse the baseline onto the region center.
        const ink_ascent = if (ink_top > 0) ink_top else e.cap_height * line_scale;
        const ink_descent = if (ink_bottom > 0) ink_bottom else 0;
        std.debug.assert(ink_ascent >= 0);
        std.debug.assert(ink_descent >= 0);
        return .{
            .width = pen_x,
            .ascent = ascent,
            .descent = descent,
            .ink_ascent = ink_ascent,
            .ink_descent = ink_descent,
            .runs = self.run_buffer.items,
        };
    }

    // A line with nothing in it, for when its glyphs could not be held.
    fn empty_line(e: FontEntry, font_size: f32) LineLayout {
        std.debug.assert(e.units_per_em > 0);
        std.debug.assert(font_size >= 0);
        const scale = font_size / e.units_per_em;
        return .{
            .width = 0,
            .ascent = e.ascent * scale,
            .descent = e.descent * scale,
            .ink_ascent = e.cap_height * scale,
            .ink_descent = 0,
            .runs = &.{},
        };
    }

    fn rasterize_glyph_impl(ptr: *anyopaque, params: RenderGlyphParams) ?GlyphBitmap {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.rasterize_color(params)) |bitmap| return bitmap;
        var rect: win32.RECT = undefined;
        const analysis = self.glyph_analysis(params, &rect) orelse return null;
        defer analysis.release();

        const w: u32 = @intCast(@max(rect.right - rect.left, 0));
        const h: u32 = @intCast(@max(rect.bottom - rect.top, 0));
        // The analysis worked and its box is empty: no ink at this size (a space). Null is
        // only for a failure, which is asked again.
        if (w == 0 or h == 0) return ts.NO_INK;
        if (@as(u64, w) * h > MAX_GLYPH_PIXELS) return null;

        const rgb_len = w * h * 3;
        self.bitmap_buffer.resize(self.allocator, rgb_len) catch return null;
        const buf = self.bitmap_buffer.items;
        if (com.failed(analysis.create_alpha_texture(
            dwrite.DWRITE_TEXTURE_CLEARTYPE_3x1,
            &rect,
            buf.ptr,
            rgb_len,
        ))) {
            return null;
        }

        // Folded into the front of the same buffer: dst index <= src index always
        // holds for 3:1 compression, so the in-place overwrite is safe.
        var p: u32 = 0;
        while (p < w * h) : (p += 1) {
            const r: u32 = buf[p * 3];
            const g: u32 = buf[p * 3 + 1];
            const b: u32 = buf[p * 3 + 2];
            buf[p] = @intCast((r + g + b) / 3);
        }

        return .{
            .width = w,
            .height = h,
            .data = buf[0 .. w * h],
            .is_colored = false,
        };
    }

    fn glyph_raster_bounds_impl(ptr: *anyopaque, params: RenderGlyphParams) geometry.Bounds(i32) {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.color_drawn) |drawn| {
            if (std.meta.eql(drawn.params, params)) return bounds_of(drawn.area);
        }
        var rect: win32.RECT = undefined;
        const analysis = self.glyph_analysis(params, &rect) orelse
            return geometry.Bounds(i32).init(0, 0, 0, 0);
        defer analysis.release();
        return bounds_of(rect);
    }

    fn bounds_of(rect: win32.RECT) geometry.Bounds(i32) {
        return geometry.Bounds(i32).init(
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
        );
    }

    // The glyph in its font's own colours. Null when it has none or any part of it fails: it
    // is drawn as text is then, whole and tinted, and no partial tile gets into the atlas.
    fn rasterize_color(self: *Self, params: RenderGlyphParams) ?GlyphBitmap {
        self.color_drawn = null;
        if (params.font_id >= self.fonts.items.len) return null;
        if (!self.fonts.items[params.font_id].has_color) return null;
        var color: ColorLayers = .{};
        defer color.release();
        if (!self.collect_color_layers(params, &color)) return null;
        const layers = color.layers[0..color.len];
        const area = glyph_color.tile_area(layers) orelse return null;
        const w: u32 = @intCast(area.right - area.left);
        const h: u32 = @intCast(area.bottom - area.top);
        const pixels = @as(u64, w) * h;
        if (pixels > MAX_GLYPH_PIXELS) return null;

        // The tile, then room for one layer's coverage, which is never larger than the tile.
        self.bitmap_buffer.resize(self.allocator, @intCast(pixels * (4 + 3))) catch return null;
        const tile = self.bitmap_buffer.items[0..@intCast(pixels * 4)];
        @memset(tile, 0);
        for (layers, color.analyses[0..color.len]) |layer, analysis| {
            const layer_w: u32 = @intCast(layer.area.right - layer.area.left);
            const layer_h: u32 = @intCast(layer.area.bottom - layer.area.top);
            const coverage = self.bitmap_buffer.items[tile.len..][0 .. layer_w * layer_h * 3];
            if (com.failed(analysis.create_alpha_texture(
                dwrite.DWRITE_TEXTURE_CLEARTYPE_3x1,
                &layer.area,
                coverage.ptr,
                @intCast(coverage.len),
            ))) return null;
            glyph_color.blend(tile, area, layer, coverage);
        }
        glyph_color.unpremultiply(tile);
        self.color_drawn = .{ .params = params, .area = area };
        return .{ .width = w, .height = h, .data = tile, .is_colored = true };
    }

    // False when the glyph has no layers, too many, or one that DirectWrite fails on.
    fn collect_color_layers(self: *Self, params: RenderGlyphParams, out: *ColorLayers) bool {
        std.debug.assert(out.len == 0);
        const factory5 = self.factory5 orelse return false;
        var ids: [1]u16 = undefined;
        const base = self.glyph_run(params, &ids);
        var runs: ?*dwrite.IDWriteColorGlyphRunEnumerator = null;
        if (com.failed(factory5.translate_color_glyph_run(&base, &runs))) return false;
        defer com.release(&runs);
        const it = runs orelse return false;
        for (0..COLOR_LAYERS_MAX) |_| {
            var has_run: win32.BOOL = win32.FALSE;
            if (com.failed(it.move_next(&has_run))) return false;
            if (has_run == win32.FALSE) return true;
            var current: ?*const dwrite.DWRITE_COLOR_GLYPH_RUN = null;
            if (com.failed(it.get_current_run(&current))) return false;
            const run = current orelse return false;
            var area: win32.RECT = undefined;
            // Smoothed on both axes: steps left by one layer show against the next.
            const analysis = self.run_analysis(
                &run.glyphRun,
                dwrite.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
                .{ .x = run.baselineOriginX, .y = run.baselineOriginY },
                &area,
            ) orelse return false;
            if (area.right <= area.left or area.bottom <= area.top) {
                analysis.release();
                continue;
            }
            const own = run.paletteIndex != dwrite.DWRITE_NO_PALETTE_INDEX;
            out.analyses[out.len] = analysis;
            out.layers[out.len] = .{
                .area = area,
                .color = if (own) glyph_color.rgba8(run.runColor) else null,
            };
            out.len += 1;
        }
        return false;
    }

    // The one-glyph run for `params`, which must name a font. It points at `ids`.
    fn glyph_run(self: *Self, params: RenderGlyphParams, ids: *[1]u16) dwrite.DWRITE_GLYPH_RUN {
        std.debug.assert(params.font_id < self.fonts.items.len);
        std.debug.assert(params.glyph_id <= std.math.maxInt(u16));
        ids[0] = @intCast(params.glyph_id);
        return .{
            .fontFace = self.fonts.items[params.font_id].face,
            .fontEmSize = params.font_size * params.scale_factor,
            .glyphCount = 1,
            .glyphIndices = ids,
            .glyphAdvances = null,
            .glyphOffsets = null,
            .isSideways = win32.FALSE,
            .bidiLevel = 0,
        };
    }

    fn glyph_analysis(
        self: *Self,
        params: RenderGlyphParams,
        out_rect: *win32.RECT,
    ) ?*dwrite.IDWriteGlyphRunAnalysis {
        if (params.font_id >= self.fonts.items.len) return null;
        var ids: [1]u16 = undefined;
        const run = self.glyph_run(params, &ids);
        const mode = dwrite.DWRITE_RENDERING_MODE_NATURAL;
        return self.run_analysis(&run, mode, .{ .x = 0, .y = 0 }, out_rect);
    }

    fn run_analysis(
        self: *Self,
        run: *const dwrite.DWRITE_GLYPH_RUN,
        rendering_mode: u32,
        baseline: geometry.Point(f32),
        out_rect: *win32.RECT,
    ) ?*dwrite.IDWriteGlyphRunAnalysis {
        const factory = self.factory orelse return null;
        var analysis: ?*dwrite.IDWriteGlyphRunAnalysis = null;
        if (com.failed(factory.create_glyph_run_analysis(
            run,
            1.0,
            rendering_mode,
            dwrite.DWRITE_MEASURING_MODE_NATURAL,
            baseline.x,
            baseline.y,
            &analysis,
        ))) return null;
        const a = analysis orelse return null;
        if (com.failed(a.get_alpha_texture_bounds(dwrite.DWRITE_TEXTURE_CLEARTYPE_3x1, out_rect))) {
            a.release();
            return null;
        }
        return a;
    }

    fn shape_codepoints(self: *Self, text: []const u8, font_id: FontId) !void {
        const face = self.fonts.items[font_id].face;
        // Any failure route must leave the buffers empty, never the previous run's
        // glyphs, so the caller (which reads gids.len after `catch {}`) draws
        // nothing. errdefer covers the error returns; the void UTF-8 exit clears
        // explicitly since errdefer does not fire on a non-error return.
        errdefer {
            self.gids.clearRetainingCapacity();
            self.gmetrics.clearRetainingCapacity();
            self.gfonts.clearRetainingCapacity();
        }
        self.codepoints.clearRetainingCapacity();
        const view = std.unicode.Utf8View.init(text) catch {
            self.gids.clearRetainingCapacity();
            self.gmetrics.clearRetainingCapacity();
            self.gfonts.clearRetainingCapacity();
            return;
        };
        var it = view.iterator();
        // Cap the shaped run: a UI line past MAX_GLYPHS is degraded (truncated),
        // not crashed, matching the renderer's drop-overflow behavior.
        while (it.nextCodepoint()) |cp| {
            if (self.codepoints.items.len >= MAX_GLYPHS) break;
            try self.codepoints.append(self.allocator, cp);
        }

        const n = self.codepoints.items.len;
        std.debug.assert(n <= MAX_GLYPHS);
        try self.gids.resize(self.allocator, n);
        try self.gmetrics.resize(self.allocator, n);
        try self.gfonts.resize(self.allocator, n);
        @memset(self.gfonts.items, font_id);
        if (n == 0) return;
        const gi = face.get_glyph_indices(
            self.codepoints.items.ptr,
            @intCast(n),
            self.gids.items.ptr,
        );
        const gm = face.get_design_glyph_metrics(
            self.gids.items.ptr,
            @intCast(n),
            self.gmetrics.items.ptr,
        );
        // A failed shape leaves indeterminate gid/metric buffers; errdefer empties
        // them so the caller renders nothing rather than garbage glyphs.
        if (com.failed(gi) or com.failed(gm)) {
            return error.ShapeFailed;
        }
        // A character the line's font lacks (glyph 0) is asked of the system's fonts. A joiner
        // or selector takes no room and draws nothing instead, whether the font has it or not:
        // glyph 0 would draw the font's missing-glyph box, and a font may map it to a visible
        // mark (Segoe UI and its siblings draw U+200D as a bar of zero advance).
        for (self.gids.items, 0..) |gid, i| {
            const cp = self.codepoints.items[i];
            const blank = cp <= 0x10FFFF and wide_char.draws_nothing(@intCast(cp));
            if (blank) {
                self.gmetrics.items[i] = std.mem.zeroes(dwrite.DWRITE_GLYPH_METRICS);
                var space = [1]u32{' '};
                var space_gid = [1]u16{0};
                _ = face.get_glyph_indices(&space, 1, &space_gid);
                self.gids.items[i] = space_gid[0];
                continue;
            }
            const next = if (i + 1 < n) self.codepoints.items[i + 1] else 0;
            const hit = self.replacement(font_id, gid, cp, next) orelse continue;
            self.gids.items[i] = hit.gid;
            self.gmetrics.items[i] = hit.metrics;
            self.gfonts.items[i] = hit.font.?;
        }
    }

    // What to draw for `cp` in place of the line's own glyph `gid`, null to keep that one. A
    // glyph the line has only gives way to an emoji that is asked for by U+FE0F.
    fn replacement(self: *Self, line_font: FontId, gid: u16, cp: u32, next: u32) ?Fallback {
        std.debug.assert(line_font < self.fonts.items.len);
        if (gid != 0) {
            if (next != 0xFE0F) return null;
            if (cp < 0x80) return null; // a digit, # or * of a keycap
            if (self.fonts.items[line_font].has_color) return null; // its own emoji
        }
        const hit = self.fallback_for(cp, next);
        const font = hit.font orelse return null;
        std.debug.assert(hit.gid != 0);
        if (gid != 0 and font != self.fallback_fonts[EMOJI_SLOT]) return null;
        return hit;
    }

    // Where `cp`, with `next` after it, can be drawn from when the line's font has no glyph for
    // it. Remembered, a miss included, so a line full of such characters asks each font once.
    fn fallback_for(self: *Self, cp: u32, next: u32) Fallback {
        std.debug.assert(self.fallback_cache.count() <= FALLBACK_CACHE_MAX);
        const key: FallbackKey = .{ .cp = cp, .emoji_first = glyph_color.emoji_first(cp, next) };
        if (self.fallback_cache.get(key)) |known| return known;
        var found: Fallback = .{ .font = null, .gid = 0, .metrics = undefined };
        // Step 0 is the emoji font's turn before the chain.
        for (@intFromBool(!key.emoji_first)..FALLBACK_CHAIN.len + 1) |step| {
            const slot = if (step == 0) EMOJI_SLOT else step - 1;
            const fid = self.fallback_font(slot) orelse continue;
            const face = self.fonts.items[fid].face;
            var one = [1]u32{cp};
            var gid = [1]u16{0};
            if (com.failed(face.get_glyph_indices(&one, 1, &gid))) continue;
            if (gid[0] == 0) continue;
            var m: [1]dwrite.DWRITE_GLYPH_METRICS = undefined;
            if (com.failed(face.get_design_glyph_metrics(&gid, 1, &m))) continue;
            std.debug.assert(fid < self.fonts.items.len);
            found = .{ .font = fid, .gid = gid[0], .metrics = m[0] };
            break;
        }
        if (self.fallback_cache.count() >= FALLBACK_CACHE_MAX) {
            self.fallback_cache.clearRetainingCapacity();
        }
        self.fallback_cache.put(self.allocator, key, found) catch {};
        return found;
    }

    // The chain's font at `slot`, made on first use; null when this machine lacks the family.
    fn fallback_font(self: *Self, slot: usize) ?FontId {
        std.debug.assert(slot < FALLBACK_CHAIN.len);
        if (self.fallback_asked[slot]) return self.fallback_fonts[slot];
        self.fallback_asked[slot] = true;
        const collection = self.collection orelse return null;
        const entry = create_face_in(collection, FALLBACK_CHAIN[slot], .normal) orelse return null;
        const id: FontId = @intCast(self.fonts.items.len);
        self.fonts.append(self.allocator, entry) catch {
            entry.face.release();
            return null;
        };
        self.fallback_fonts[slot] = id;
        return id;
    }

    fn get_or_create_font(self: *Self, family: []const u8, weight: FontWeight) FontId {
        // Families cached before an app font landed may point at fallback faces;
        // drop the cache so they re-resolve. Existing FontIds stay valid (the
        // fonts list is untouched, re-resolved families append new entries).
        if (g_app_fonts_added) {
            g_app_fonts_added = false;
            var it = self.font_cache.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            self.font_cache.clearRetainingCapacity();
        }
        const lookup = if (family.len == 0 or std.mem.eql(u8, family, ".AppleSystemUIFont"))
            FALLBACK_FAMILY
        else
            family;

        var key_buf: [256]u8 = undefined;
        // The key must always carry the weight, else two weights of a long family
        // name collide. Font family names are far under this bound.
        std.debug.assert(lookup.len < key_buf.len - 12);
        const key = std.fmt.bufPrint(
            &key_buf,
            "{s}:{d}",
            .{ lookup, @backingInt(weight) },
        ) catch unreachable;
        if (self.font_cache.get(key)) |id| return id;

        const entry = self.create_face(lookup, weight) orelse
            self.create_face(FALLBACK_FAMILY, weight);
        const face = entry orelse return 0;

        const id: FontId = @intCast(self.fonts.items.len);
        self.fonts.append(self.allocator, face) catch {
            face.face.release();
            return 0;
        };
        const owned_key = self.allocator.dupe(u8, key) catch return id;
        self.font_cache.put(self.allocator, owned_key, id) catch self.allocator.free(owned_key);
        return id;
    }

    fn create_face(self: *Self, family: []const u8, weight: FontWeight) ?FontEntry {
        if (g_app_collection) |ac| {
            if (create_face_in(ac, family, weight)) |entry| return entry;
        }
        const collection = self.collection orelse return null;
        return create_face_in(collection, family, weight);
    }

    fn create_face_in(collection: *dwrite.IDWriteFontCollection, family: []const u8, weight: FontWeight) ?FontEntry {
        var wbuf: [128]u16 = undefined;
        if (!wide_char.fits(family, wbuf.len - 1)) return null; // no family has such a name
        const wlen = std.unicode.utf8ToUtf16Le(&wbuf, family) catch return null;
        if (wlen >= wbuf.len) return null;
        wbuf[wlen] = 0;
        const wname: [*:0]const u16 = @ptrCast(&wbuf);

        var index: u32 = 0;
        var exists: win32.BOOL = win32.FALSE;
        if (com.failed(collection.find_family_name(wname, &index, &exists))) return null;
        if (exists == win32.FALSE) return null;

        var family_obj: ?*dwrite.IDWriteFontFamily = null;
        if (com.failed(collection.get_font_family(index, &family_obj))) return null;
        const fam = family_obj orelse return null;
        defer fam.release();

        var font_obj: ?*dwrite.IDWriteFont = null;
        if (com.failed(fam.get_first_matching_font(
            @backingInt(weight),
            dwrite.DWRITE_FONT_STRETCH_NORMAL,
            dwrite.DWRITE_FONT_STYLE_NORMAL,
            &font_obj,
        ))) return null;
        const font = font_obj orelse return null;
        defer font.release();

        var face_obj: ?*dwrite.IDWriteFontFace = null;
        if (com.failed(font.create_font_face(&face_obj))) return null;
        const face = face_obj orelse return null;

        var m: dwrite.DWRITE_FONT_METRICS = undefined;
        face.get_metrics(&m);
        return .{
            .face = face,
            .units_per_em = @floatFromInt(m.designUnitsPerEm),
            .ascent = @floatFromInt(m.ascent),
            .descent = @floatFromInt(m.descent),
            .line_gap = @floatFromInt(m.lineGap),
            .cap_height = @floatFromInt(m.capHeight),
            .x_height = @floatFromInt(m.xHeight),
            .has_color = has_color(face),
        };
    }

    fn has_color(face: *dwrite.IDWriteFontFace) bool {
        var face2: ?*anyopaque = null;
        if (com.failed(com.query_interface(face, &dwrite.IID_IDWriteFontFace2, &face2)))
            return false;
        defer com.release(&face2);
        const typed: *dwrite.IDWriteFontFace2 = @ptrCast(@alignCast(face2 orelse return false));
        return typed.is_color_font();
    }
};

// DirectWrite as far as shaping a line and drawing a glyph reach it, so both run on any host.
const Fake = struct {
    const Call = enum { none, translate, move, current, analyse, bounds, texture };
    const Object = extern struct {
        vtable: *const anyopaque,
        index: usize = 0,
        x: i32 = 0,
        y: i32 = 0,
    };
    // The colour glyph is a red layer, a smaller one half covered over it and an empty one, all
    // moved by ORIGIN; the last box is its plain outline.
    const AREAS = [_]win32.RECT{
        .{ .left = 0, .top = -2, .right = 2, .bottom = 0 },
        .{ .left = 1, .top = -3, .right = 2, .bottom = -1 },
        .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
        .{ .left = 0, .top = -1, .right = 1, .bottom = 0 },
    };
    const ORIGIN = 5;
    const OUTLINE = AREAS.len - 1;
    const LINE_FONT = 0;
    const SYMBOL_FONT = 1;
    const EMOJI_FONT = 2;

    var fails: Call = .none;
    var fails_at: usize = 0; // the layer whose call fails
    var layer: usize = 0; // the one being read, OUTLINE outside the walk over the layers
    var held: i32 = 0; // references handed out and not given back
    var translated: u32 = 0;
    var palette: [OUTLINE]u16 = undefined;
    var areas: [AREAS.len]win32.RECT = undefined;
    var current: dwrite.DWRITE_COLOR_GLYPH_RUN = undefined;
    var analyses: [AREAS.len]Object = undefined;
    var faces: [3]Object = undefined;
    var runs: Object = undefined;
    var factory: Object = undefined;
    var factory5: Object = undefined;
    var face_table: dwrite.IDWriteFontFace.VTable = undefined;
    var runs_table: dwrite.IDWriteColorGlyphRunEnumerator.VTable = undefined;
    var analysis_table: dwrite.IDWriteGlyphRunAnalysis.VTable = undefined;
    var factory_table: dwrite.IDWriteFactory.VTable = undefined;
    var factory5_table: dwrite.IDWriteFactory5.VTable = undefined;

    fn failing(call: Call, at: usize) bool {
        return fails == call and at == fails_at;
    }
    fn release(_: *anyopaque) callconv(.winapi) u32 {
        held -= 1;
        return 0;
    }
    fn translate(
        _: *dwrite.IDWriteFactory5,
        _: f32,
        _: f32,
        base: *const dwrite.DWRITE_GLYPH_RUN,
        _: ?*const anyopaque,
        _: u32,
        _: ?*const anyopaque,
        _: u32,
        out: *?*dwrite.IDWriteColorGlyphRunEnumerator,
    ) callconv(.winapi) win32.HRESULT {
        translated += 1;
        if (failing(.translate, 0)) return -1;
        current.glyphRun = base.*;
        current.runColor = .{ 1, 0, 0, 1 };
        current.baselineOriginX = ORIGIN;
        current.baselineOriginY = -ORIGIN;
        layer = std.math.maxInt(usize);
        held += 1;
        out.* = @ptrCast(&runs);
        return 0;
    }
    fn move(
        _: *dwrite.IDWriteColorGlyphRunEnumerator,
        has_run: *win32.BOOL,
    ) callconv(.winapi) win32.HRESULT {
        layer +%= 1;
        if (failing(.move, layer)) return -1;
        has_run.* = @intFromBool(layer < OUTLINE);
        return 0;
    }
    fn get_current(
        _: *dwrite.IDWriteColorGlyphRunEnumerator,
        out: *?*const dwrite.DWRITE_COLOR_GLYPH_RUN,
    ) callconv(.winapi) win32.HRESULT {
        if (failing(.current, layer)) return -1;
        current.paletteIndex = palette[layer];
        out.* = &current;
        return 0;
    }
    fn analyse(
        _: *dwrite.IDWriteFactory,
        run: *const dwrite.DWRITE_GLYPH_RUN,
        _: f32,
        _: ?*const anyopaque,
        _: u32,
        _: u32,
        x: f32,
        y: f32,
        out: *?*dwrite.IDWriteGlyphRunAnalysis,
    ) callconv(.winapi) win32.HRESULT {
        const of = if (run == &current.glyphRun) layer else OUTLINE;
        if (failing(.analyse, of)) return -1;
        analyses[of].x = @intFromFloat(x);
        analyses[of].y = @intFromFloat(y);
        held += 1;
        out.* = @ptrCast(&analyses[of]);
        return 0;
    }
    fn bounds(
        self: *dwrite.IDWriteGlyphRunAnalysis,
        _: u32,
        out: *win32.RECT,
    ) callconv(.winapi) win32.HRESULT {
        const of: *const Object = @ptrCast(@alignCast(self));
        if (failing(.bounds, of.index)) return -1;
        const area = areas[of.index];
        out.* = .{
            .left = area.left + of.x,
            .top = area.top + of.y,
            .right = area.right + of.x,
            .bottom = area.bottom + of.y,
        };
        return 0;
    }
    fn texture(
        self: *dwrite.IDWriteGlyphRunAnalysis,
        _: u32,
        _: *const win32.RECT,
        out: [*]u8,
        size: u32,
    ) callconv(.winapi) win32.HRESULT {
        const of = @as(*const Object, @ptrCast(@alignCast(self))).index;
        if (failing(.texture, of)) return -1;
        @memset(out[0..size], if (of == 1) 128 else 255);
        return 0;
    }
    // The line's font has Latin, the other two everything else, and all three a star. The
    // emoji font has digits too, and lacks the check mark, which the line has.
    fn glyph_indices(
        self: *dwrite.IDWriteFontFace,
        cps: [*]const u32,
        count: u32,
        out: [*]u16,
    ) callconv(.winapi) win32.HRESULT {
        const index = @as(*const Object, @ptrCast(@alignCast(self))).index;
        for (cps[0..count], out[0..count]) |cp, *gid| {
            gid.* = @intFromBool(switch (cp) {
                0x2B50 => true,
                '0'...'9' => index != SYMBOL_FONT,
                0x2713 => index != EMOJI_FONT,
                else => (cp < 0x80) == (index == LINE_FONT),
            });
        }
        return 0;
    }
    fn glyph_metrics(
        _: *dwrite.IDWriteFontFace,
        _: [*]const u16,
        count: u32,
        out: [*]dwrite.DWRITE_GLYPH_METRICS,
        _: win32.BOOL,
    ) callconv(.winapi) win32.HRESULT {
        @memset(out[0..count], std.mem.zeroes(dwrite.DWRITE_GLYPH_METRICS));
        return 0;
    }

    fn text_system() !WinTextSystem {
        fails = .none;
        held = 0;
        translated = 0;
        palette = @splat(0);
        areas = AREAS;
        face_table.Release = @ptrCast(&release);
        face_table.GetGlyphIndices = glyph_indices;
        face_table.GetDesignGlyphMetrics = glyph_metrics;
        runs_table.Release = @ptrCast(&release);
        runs_table.MoveNext = move;
        runs_table.GetCurrentRun = get_current;
        analysis_table.Release = @ptrCast(&release);
        analysis_table.GetAlphaTextureBounds = bounds;
        analysis_table.CreateAlphaTexture = texture;
        factory_table.Release = @ptrCast(&release);
        factory_table.CreateGlyphRunAnalysis = analyse;
        factory5_table.Release = @ptrCast(&release);
        factory5_table.TranslateColorGlyphRun = translate;
        runs = .{ .vtable = &runs_table };
        factory = .{ .vtable = &factory_table };
        factory5 = .{ .vtable = &factory5_table };
        for (&analyses, 0..) |*a, i| a.* = .{ .vtable = &analysis_table, .index = i };

        var self: WinTextSystem = .{ .allocator = std.testing.allocator };
        errdefer self.deinit();
        for (&faces, 0..) |*f, i| {
            f.* = .{ .vtable = &face_table, .index = i };
            try self.fonts.append(self.allocator, .{
                .face = @ptrCast(f),
                .units_per_em = 1,
                .ascent = 1,
                .descent = 0,
                .line_gap = 0,
                .cap_height = 1,
                .x_height = 1,
                .has_color = i == EMOJI_FONT,
            });
        }
        self.factory = @ptrCast(&factory);
        self.factory5 = @ptrCast(&factory5);
        self.fallback_asked = @splat(true);
        self.fallback_fonts[EMOJI_SLOT - 1] = SYMBOL_FONT;
        self.fallback_fonts[EMOJI_SLOT] = EMOJI_FONT;
        return self;
    }

    fn glyph(font: FontId) RenderGlyphParams {
        return .{
            .font_id = font,
            .glyph_id = 1,
            .font_size = 16,
            .subpixel_variant = .{ .x = 0, .y = 0 },
            .scale_factor = 1,
        };
    }
};

test "a glyph is drawn from all its colour layers, or as a tinted outline when one fails" {
    var self = try Fake.text_system();
    defer self.deinit();
    const platform = self.platform_text_system();
    const emoji = Fake.glyph(Fake.EMOJI_FONT);
    _ = platform.rasterize_glyph(emoji).?;
    @memset(self.bitmap_buffer.items, 0xEE); // what an earlier glyph leaves behind
    Fake.translated = 0;
    const colored = platform.rasterize_glyph(emoji).?;
    try std.testing.expect(colored.is_colored);
    try std.testing.expectEqual([2]u32{ 2, 3 }, .{ colored.width, colored.height });
    var want: [2 * 3][4]u8 = @splat(.{ 255, 0, 0, 255 });
    want[0] = @splat(0); // no layer reaches it
    want[1][3] = 128;
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&want), colored.data);
    const box = geometry.Bounds(i32).init(Fake.ORIGIN, -3 - Fake.ORIGIN, 2, 3);
    try std.testing.expectEqual(box, platform.glyph_raster_bounds(emoji));
    try std.testing.expectEqual(@as(u32, 1), Fake.translated); // the box came with the pixels
    try std.testing.expectEqual(@as(i32, 0), Fake.held);

    // The box kept is for this very glyph: at another size or offset it is asked for.
    const outline = geometry.Bounds(i32).init(0, -1, 1, 1);
    var other = emoji;
    other.font_size += 1;
    try std.testing.expectEqual(outline, platform.glyph_raster_bounds(other));
    other = emoji;
    other.subpixel_variant.x = 1;
    try std.testing.expectEqual(outline, platform.glyph_raster_bounds(other));

    for (std.enums.values(Fake.Call)[1..]) |call| {
        for (0..2) |at| {
            if (call == .translate and at > 0) continue;
            Fake.fails = call;
            Fake.fails_at = at;
            const plain = platform.rasterize_glyph(emoji).?;
            try std.testing.expect(!plain.is_colored);
            try std.testing.expectEqualSlices(u8, &.{255}, plain.data);
            try std.testing.expectEqual(outline, platform.glyph_raster_bounds(emoji));
            try std.testing.expectEqual(@as(i32, 0), Fake.held);
        }
    }
    // Past the pixel cap no tile is made, nor an outline.
    Fake.fails = .none;
    Fake.areas[0].right = MAX_GLYPH_PIXELS;
    try std.testing.expect(!platform.rasterize_glyph(emoji).?.is_colored);
    Fake.areas[Fake.OUTLINE].right = MAX_GLYPH_PIXELS + 1;
    try std.testing.expect(platform.rasterize_glyph(emoji) == null);
    Fake.areas = Fake.AREAS;
    // Every layer left to the text colour: the outline takes it, a tile could not.
    Fake.palette = @splat(dwrite.DWRITE_NO_PALETTE_INDEX);
    try std.testing.expect(!platform.rasterize_glyph(emoji).?.is_colored);
    // A font without colour is never asked for layers.
    Fake.translated = 0;
    try std.testing.expect(!platform.rasterize_glyph(Fake.glyph(Fake.LINE_FONT)).?.is_colored);
    try std.testing.expectEqual(@as(u32, 0), Fake.translated);
}

test "a missing character comes from the emoji or the symbol font, one the line has stays" {
    var self = try Fake.text_system();
    defer self.deinit();
    // a, a star, a watch, one as text, one more; a heart, one as emoji, one more; pause.
    const text = "a\u{2B50}\u{231A}\u{231A}\u{FE0E}\u{231A}" ++
        "\u{2764}\u{2764}\u{FE0F}\u{2764}\u{23F8}";
    try self.shape_codepoints(text, Fake.LINE_FONT);
    const L = Fake.LINE_FONT;
    const S = Fake.SYMBOL_FONT;
    const E = Fake.EMOJI_FONT;
    const want = [_]FontId{ L, L, E, S, L, E, S, E, L, S, S };
    try std.testing.expectEqualSlices(FontId, &want, self.gfonts.items);
}

test "U+FE0F takes a character the line has to the emoji font, if that has it" {
    var self = try Fake.text_system();
    defer self.deinit();
    // A star, one as text, one as emoji; a digit and a check mark, both asked for as emoji.
    const text = "\u{2B50}\u{2B50}\u{FE0E}\u{2B50}\u{FE0F}1\u{FE0F}\u{2713}\u{FE0F}";
    try self.shape_codepoints(text, Fake.LINE_FONT);
    const L = Fake.LINE_FONT;
    const want = [_]FontId{ L, L, L, Fake.EMOJI_FONT, L, L, L, L, L };
    try std.testing.expectEqualSlices(FontId, &want, self.gfonts.items);
    // A colour font on the line keeps every glyph it has.
    self.fonts.items[L].has_color = true;
    try self.shape_codepoints(text, L);
    try std.testing.expectEqualSlices(FontId, &@as([9]FontId, @splat(L)), self.gfonts.items);
}
