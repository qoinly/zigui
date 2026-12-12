// Android text via android.graphics (the platform text stack, the way macOS uses
// CoreText and Linux uses FreeType). NDK apps cannot dlopen the private system
// freetype/harfbuzz, so glyphs are rasterized through Paint + Canvas into an
// ALPHA_8 Bitmap, whose coverage bytes are read back with libjnigraphics and
// packed into the shared Vulkan atlas. A code point that may be a colour font's
// (an emoji) is drawn into an ARGB_8888 Bitmap instead and, when it has colour,
// goes to the colour atlas (glyph_color.zig). The glyph id is the Unicode
// codepoint: each codepoint is measured and drawn on its own, so there is no
// cross-cluster shaping (ligatures/kerning, emoji sequences) - enough for Latin
// UI text and single emoji.
//
// All JNI runs on the NativeActivity main thread (where the paint loop lives), so
// no thread attach is needed. Class/instance handles are global refs cached at
// init; per-glyph String/Bitmap/Canvas are local refs freed immediately.

const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const jni = @import("jni.zig");
const utf8 = @import("napi/utf8.zig");
const glyph_color = @import("glyph_color.zig");

const Allocator = std.mem.Allocator;
const MAX_GLYPHS = 4096; // a longer line is truncated, not crashed
const MAX_GLYPH_PIXELS = 1024 * 1024; // one rasterized glyph's pixel budget
const WHITE: jni.jint = @bitCast(@as(u32, 0xFFFFFFFF)); // ALPHA_8 keeps only the alpha

const Refs = struct {
    bitmap_cls: jni.jobject,
    canvas_cls: jni.jobject,
    paint: jni.jobject, // a reused Paint (text size set per call)
    rect: jni.jobject, // a reused Rect for getTextBounds
    fm: jni.jobject, // a reused Paint.FontMetrics
    alpha8: jni.jobject, // Bitmap.Config.ALPHA_8
    argb8888: jni.jobject, // Bitmap.Config.ARGB_8888, for a glyph that may be a colour one
    set_size: jni.jmethodID,
    set_typeface: jni.jmethodID,
    measure: jni.jmethodID,
    get_bounds: jni.jmethodID,
    get_fm: jni.jmethodID,
    canvas_ctor: jni.jmethodID,
    draw_text: jni.jmethodID,
    create_bitmap: jni.jmethodID,
    recycle: jni.jmethodID,
    r_left: jni.jfieldID,
    r_top: jni.jfieldID,
    r_right: jni.jfieldID,
    r_bottom: jni.jfieldID,
    fm_ascent: jni.jfieldID,
    fm_descent: jni.jfieldID,
    fm_leading: jni.jfieldID,
};

// Bundled app fonts loaded as Android Typefaces, keyed by their file stem (e.g.
// "Inter-SemiBold"). Process-global, like the other backends' register_app_font; the
// text system selects one per family+weight in font_id_impl and binds it to the shared
// Paint before measuring/drawing. Without this, every glyph renders in the one system
// font (the app's Inter/Geist never take effect).
const MAX_APP_FONTS = 8;
const AppFont = struct { key: [48]u8 = undefined, key_len: usize = 0, typeface: jni.jobject };
var g_fonts: [MAX_APP_FONTS]AppFont = undefined;
var g_font_count: usize = 0;

pub fn register_app_font(path: []const u8) bool {
    if (g_font_count >= MAX_APP_FONTS) return false;
    const e = jni.thread_env() orelse return false;
    const t = e.*;
    var stem = path; // strip the directory and the ".ttf" extension to get the key
    if (std.mem.lastIndexOfScalar(u8, stem, '/')) |s| stem = stem[s + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, stem, '.')) |d| stem = stem[0..d];
    if (stem.len == 0 or stem.len > 48) return false;

    var pathz: [512]u8 = undefined;
    if (path.len >= pathz.len) return false;
    @memcpy(pathz[0..path.len], path);
    pathz[path.len] = 0;
    const jpath = t.NewStringUTF(e, @ptrCast(&pathz)) orelse {
        t.ExceptionClear(e); // an OutOfMemoryError is pending when there is no string
        return false;
    };
    defer t.DeleteLocalRef(e, jpath);

    const tf_cls = t.FindClass(e, "android/graphics/Typeface") orelse return false;
    defer t.DeleteLocalRef(e, tf_cls);
    const create = t.GetStaticMethodID(e, tf_cls, "createFromFile", "(Ljava/lang/String;)Landroid/graphics/Typeface;") orelse return false;
    var a = [_]jni.jvalue{.{ .l = jpath }};
    const tf_local = t.CallStaticObjectMethodA(e, tf_cls, create, &a) orelse return false;
    defer t.DeleteLocalRef(e, tf_local);
    const tf_global = t.NewGlobalRef(e, tf_local) orelse return false;

    const f = &g_fonts[g_font_count];
    @memcpy(f.key[0..stem.len], stem);
    f.key_len = stem.len;
    f.typeface = tf_global;
    g_font_count += 1;
    return true;
}

// Map a family + weight to a registered Typeface index+1 (0 = the system default). The
// key is the family with spaces removed plus a weight suffix, matching the file stems:
// ("Inter", normal) -> "Inter-Regular", ("Geist Mono", semi_bold) -> "GeistMono-SemiBold".
fn find_app_font(family: []const u8, semi_bold: bool) ts.FontId {
    var kb: [64]u8 = undefined;
    var kl: usize = 0;
    for (family) |c| {
        if (c == ' ') continue;
        if (kl >= kb.len) return 0;
        kb[kl] = c;
        kl += 1;
    }
    const suffix = if (semi_bold) "-SemiBold" else "-Regular";
    if (kl + suffix.len > kb.len) return 0;
    @memcpy(kb[kl .. kl + suffix.len], suffix);
    kl += suffix.len;
    for (g_fonts[0..g_font_count], 0..) |rf, i| {
        if (std.mem.eql(u8, rf.key[0..rf.key_len], kb[0..kl])) return @intCast(i + 1);
    }
    return 0;
}

pub const AndroidTextSystem = struct {
    allocator: Allocator,
    loaded: bool = false,
    env: jni.JNIEnv = undefined,
    refs: Refs = undefined,
    run_buffer: std.ArrayListUnmanaged(ts.ShapedRun) = .empty,
    glyph_buffer: std.ArrayListUnmanaged(ts.ShapedGlyph) = .empty,
    bitmap_buffer: std.ArrayListUnmanaged(u8) = .empty,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        var self = Self{ .allocator = allocator };
        self.setup() catch return self; // loaded stays false; glyphs degrade to none
        return self;
    }

    fn setup(self: *Self) !void {
        const e = jni.thread_env() orelse return error.NoEnv;
        const t = e.*;

        const paint_cls = t.FindClass(e, "android/graphics/Paint") orelse return error.Jni;
        const canvas_cls = t.FindClass(e, "android/graphics/Canvas") orelse return error.Jni;
        const bitmap_cls = t.FindClass(e, "android/graphics/Bitmap") orelse return error.Jni;
        const config_cls = t.FindClass(e, "android/graphics/Bitmap$Config") orelse return error.Jni;
        const rect_cls = t.FindClass(e, "android/graphics/Rect") orelse return error.Jni;
        const fm_cls = t.FindClass(e, "android/graphics/Paint$FontMetrics") orelse return error.Jni;

        const paint_ctor = t.GetMethodID(e, paint_cls, "<init>", "()V") orelse return error.Jni;
        const set_aa = t.GetMethodID(e, paint_cls, "setAntiAlias", "(Z)V") orelse return error.Jni;
        const set_color = t.GetMethodID(e, paint_cls, "setColor", "(I)V") orelse return error.Jni;
        const rect_ctor = t.GetMethodID(e, rect_cls, "<init>", "()V") orelse return error.Jni;
        const fm_ctor = t.GetMethodID(e, fm_cls, "<init>", "()V") orelse return error.Jni;
        const a8_fid = t.GetStaticFieldID(
            e,
            config_cls,
            "ALPHA_8",
            "Landroid/graphics/Bitmap$Config;",
        ) orelse return error.Jni;
        const a8_local = t.GetStaticObjectField(e, config_cls, a8_fid) orelse return error.Jni;
        const argb_fid = t.GetStaticFieldID(
            e,
            config_cls,
            "ARGB_8888",
            "Landroid/graphics/Bitmap$Config;",
        ) orelse return error.Jni;
        const argb_local = t.GetStaticObjectField(e, config_cls, argb_fid) orelse return error.Jni;

        // The Paint is configured once: anti-aliased, opaque white so ALPHA_8
        // coverage is the glyph's own alpha.
        const paint_local = t.NewObjectA(e, paint_cls, paint_ctor, null) orelse return error.Jni;
        var on = [_]jni.jvalue{.{ .z = 1 }};
        t.CallVoidMethodA(e, paint_local, set_aa, &on);
        var col = [_]jni.jvalue{.{ .i = WHITE }};
        t.CallVoidMethodA(e, paint_local, set_color, &col);
        const rect_local = t.NewObjectA(e, rect_cls, rect_ctor, null) orelse return error.Jni;
        const fm_local = t.NewObjectA(e, fm_cls, fm_ctor, null) orelse return error.Jni;

        self.refs = .{
            .bitmap_cls = t.NewGlobalRef(e, bitmap_cls) orelse return error.Jni,
            .canvas_cls = t.NewGlobalRef(e, canvas_cls) orelse return error.Jni,
            .paint = t.NewGlobalRef(e, paint_local) orelse return error.Jni,
            .rect = t.NewGlobalRef(e, rect_local) orelse return error.Jni,
            .fm = t.NewGlobalRef(e, fm_local) orelse return error.Jni,
            .alpha8 = t.NewGlobalRef(e, a8_local) orelse return error.Jni,
            .argb8888 = t.NewGlobalRef(e, argb_local) orelse return error.Jni,
            .set_size = t.GetMethodID(e, paint_cls, "setTextSize", "(F)V") orelse return error.Jni,
            .set_typeface = t.GetMethodID(e, paint_cls, "setTypeface", "(Landroid/graphics/Typeface;)Landroid/graphics/Typeface;") orelse return error.Jni,
            .measure = t.GetMethodID(e, paint_cls, "measureText", "(Ljava/lang/String;)F") orelse
                return error.Jni,
            .get_bounds = t.GetMethodID(
                e,
                paint_cls,
                "getTextBounds",
                "(Ljava/lang/String;IILandroid/graphics/Rect;)V",
            ) orelse return error.Jni,
            .get_fm = t.GetMethodID(
                e,
                paint_cls,
                "getFontMetrics",
                "(Landroid/graphics/Paint$FontMetrics;)F",
            ) orelse return error.Jni,
            .canvas_ctor = t.GetMethodID(
                e,
                canvas_cls,
                "<init>",
                "(Landroid/graphics/Bitmap;)V",
            ) orelse return error.Jni,
            .draw_text = t.GetMethodID(
                e,
                canvas_cls,
                "drawText",
                "(Ljava/lang/String;FFLandroid/graphics/Paint;)V",
            ) orelse return error.Jni,
            .create_bitmap = t.GetStaticMethodID(
                e,
                bitmap_cls,
                "createBitmap",
                "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;",
            ) orelse return error.Jni,
            .recycle = t.GetMethodID(e, bitmap_cls, "recycle", "()V") orelse return error.Jni,
            .r_left = t.GetFieldID(e, rect_cls, "left", "I") orelse return error.Jni,
            .r_top = t.GetFieldID(e, rect_cls, "top", "I") orelse return error.Jni,
            .r_right = t.GetFieldID(e, rect_cls, "right", "I") orelse return error.Jni,
            .r_bottom = t.GetFieldID(e, rect_cls, "bottom", "I") orelse return error.Jni,
            .fm_ascent = t.GetFieldID(e, fm_cls, "ascent", "F") orelse return error.Jni,
            .fm_descent = t.GetFieldID(e, fm_cls, "descent", "F") orelse return error.Jni,
            .fm_leading = t.GetFieldID(e, fm_cls, "leading", "F") orelse return error.Jni,
        };
        self.env = e;
        self.loaded = true;
    }

    pub fn deinit(self: *Self) void {
        if (self.loaded) {
            const t = self.env.*;
            t.DeleteGlobalRef(self.env, self.refs.bitmap_cls);
            t.DeleteGlobalRef(self.env, self.refs.canvas_cls);
            t.DeleteGlobalRef(self.env, self.refs.paint);
            t.DeleteGlobalRef(self.env, self.refs.rect);
            t.DeleteGlobalRef(self.env, self.refs.fm);
            t.DeleteGlobalRef(self.env, self.refs.alpha8);
            t.DeleteGlobalRef(self.env, self.refs.argb8888);
        }
        self.run_buffer.deinit(self.allocator);
        self.glyph_buffer.deinit(self.allocator);
        self.bitmap_buffer.deinit(self.allocator);
    }

    pub fn platform_text_system(self: *Self) ts.PlatformTextSystem {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = ts.PlatformTextSystem.VTable{
        .font_id = font_id_impl,
        .font_metrics = font_metrics_impl,
        .layout_line = layout_line_impl,
        .rasterize_glyph = rasterize_glyph_impl,
        .glyph_raster_bounds = glyph_raster_bounds_impl,
    };

    // Select a registered app Typeface by family + weight, or 0 (the system font).
    fn font_id_impl(ptr: *anyopaque, family: []const u8, weight: ts.FontWeight) ts.FontId {
        _ = ptr;
        return find_app_font(family, @backingInt(weight) >= @backingInt(ts.FontWeight.semi_bold));
    }

    // Bind the Paint to the font_id's Typeface (or the system default for 0) so the
    // measure/metrics/draw that follow render in the selected family.
    fn set_font(self: *Self, font_id: ts.FontId) void {
        const tf: jni.jobject = if (font_id > 0 and @as(usize, @intCast(font_id)) - 1 < g_font_count)
            g_fonts[@as(usize, @intCast(font_id)) - 1].typeface
        else
            null;
        var a = [_]jni.jvalue{.{ .l = tf }};
        _ = self.env.*.CallObjectMethodA(self.env, self.refs.paint, self.refs.set_typeface, &a);
    }

    fn set_text_size(self: *Self, px: f32) void {
        std.debug.assert(px > 0);
        var a = [_]jni.jvalue{.{ .f = px }};
        self.env.*.CallVoidMethodA(self.env, self.refs.paint, self.refs.set_size, &a);
    }

    // Builds a Java String for one codepoint, in JNI's modified UTF-8: a code point outside the
    // BMP goes as its surrogate pair. Caller frees the local ref.
    fn jstring(self: *Self, cp: u21) ?jni.jobject {
        var plain: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &plain) catch return null;
        var buf: [16]u8 = undefined;
        std.debug.assert(buf.len >= utf8.modified_cap(n));
        const z = utf8.to_modified(plain[0..n], &buf) orelse return null;
        const str = self.env.*.NewStringUTF(self.env, z.ptr);
        // No string means an OutOfMemoryError is pending: cleared, so the caller's next JNI call
        // is not made with it.
        if (str == null) self.env.*.ExceptionClear(self.env);
        return str;
    }

    // getTextBounds(str) -> the glyph ink box {left, top (negative above baseline),
    // right, bottom} at the Paint's current text size. `cp` is the string's one code point: the
    // box is asked for all its UTF-16 units, two outside the BMP.
    fn text_bounds(self: *Self, str: jni.jobject, cp: u21) [4]i32 {
        const e = self.env;
        const t = e.*;
        var args = [_]jni.jvalue{
            .{ .l = str },
            .{ .i = 0 },
            .{ .i = glyph_color.utf16_units(cp) },
            .{ .l = self.refs.rect },
        };
        t.CallVoidMethodA(e, self.refs.paint, self.refs.get_bounds, &args);
        return .{
            t.GetIntField(e, self.refs.rect, self.refs.r_left),
            t.GetIntField(e, self.refs.rect, self.refs.r_top),
            t.GetIntField(e, self.refs.rect, self.refs.r_right),
            t.GetIntField(e, self.refs.rect, self.refs.r_bottom),
        };
    }

    fn font_metrics_impl(ptr: *anyopaque, font_id: ts.FontId, font_size: f32) ts.FontMetrics {
        const self: *Self = @ptrCast(@alignCast(ptr));
        std.debug.assert(font_size > 0);
        if (!self.loaded) return std.mem.zeroes(ts.FontMetrics);
        self.set_font(font_id);
        const m = self.read_metrics(font_size);
        return .{
            .units_per_em = 1000, // metrics are already in points; not divided downstream
            .ascent = m.ascent,
            .descent = m.descent,
            .line_gap = m.line_gap,
            .cap_height = m.ascent * 0.7, // unused by the kit; a plausible stand-in
            .x_height = m.ascent * 0.5,
        };
    }

    const Metrics = struct { ascent: f32, descent: f32, line_gap: f32 };

    // Paint.FontMetrics.ascent is negative (above baseline); flip it to the
    // positive-up convention the kit expects.
    fn read_metrics(self: *Self, font_size: f32) Metrics {
        const e = self.env;
        const t = e.*;
        self.set_text_size(font_size);
        var a = [_]jni.jvalue{.{ .l = self.refs.fm }};
        _ = t.CallFloatMethodA(e, self.refs.paint, self.refs.get_fm, &a);
        return .{
            .ascent = -t.GetFloatField(e, self.refs.fm, self.refs.fm_ascent),
            .descent = t.GetFloatField(e, self.refs.fm, self.refs.fm_descent),
            .line_gap = t.GetFloatField(e, self.refs.fm, self.refs.fm_leading),
        };
    }

    fn layout_line_impl(
        ptr: *anyopaque,
        text: []const u8,
        font_size: f32,
        font_id: ts.FontId,
    ) ts.LineLayout {
        const self: *Self = @ptrCast(@alignCast(ptr));
        std.debug.assert(font_size > 0);
        if (!self.loaded) return empty_layout();
        self.set_font(font_id);
        const m = self.read_metrics(font_size); // also sets the text size for measure/bounds
        const e = self.env;
        const t = e.*;

        self.glyph_buffer.clearRetainingCapacity();
        self.run_buffer.clearRetainingCapacity();
        var pen: f32 = 0;
        var ink_top: f32 = 0; // points above baseline (positive)
        var ink_bottom: f32 = 0;
        var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            if (self.glyph_buffer.items.len >= MAX_GLYPHS) break;
            const seq_len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
            const byte_index = it.i - seq_len; // it.i already moved past this codepoint
            const str = self.jstring(cp) orelse continue;
            defer t.DeleteLocalRef(e, str);
            var ma = [_]jni.jvalue{.{ .l = str }};
            const advance = t.CallFloatMethodA(e, self.refs.paint, self.refs.measure, &ma);
            const b = self.text_bounds(str, cp);
            self.glyph_buffer.append(self.allocator, .{
                .id = cp,
                .position = .{ .x = pen, .y = 0 },
                .index = byte_index,
                .is_emoji = false,
            }) catch break;
            pen += advance;
            ink_top = @max(ink_top, @as(f32, @floatFromInt(-b[1])));
            ink_bottom = @max(ink_bottom, @as(f32, @floatFromInt(b[3])));
        }
        self.run_buffer.append(self.allocator, .{
            .font_id = font_id,
            .glyphs = self.glyph_buffer.items,
        }) catch {};

        // Cap height stands in when nothing inked (whitespace), so stacked rows
        // keep a real height instead of collapsing.
        const ink_ascent = if (ink_top > 0) ink_top else m.ascent * 0.7;
        std.debug.assert(ink_ascent >= 0);
        std.debug.assert(ink_bottom >= 0);
        return .{
            .width = pen,
            .ascent = m.ascent,
            .descent = m.descent,
            .ink_ascent = ink_ascent,
            .ink_descent = ink_bottom,
            .runs = self.run_buffer.items,
        };
    }

    fn empty_layout() ts.LineLayout {
        return .{
            .width = 0,
            .ascent = 0,
            .descent = 0,
            .ink_ascent = 0,
            .ink_descent = 0,
            .runs = &.{},
        };
    }

    fn rasterize_glyph_impl(ptr: *anyopaque, params: ts.RenderGlyphParams) ?ts.GlyphBitmap {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (!self.loaded) return null;
        std.debug.assert(params.font_size > 0);
        std.debug.assert(params.scale_factor > 0);
        const e = self.env;
        const t = e.*;
        const px = params.font_size * params.scale_factor;
        self.set_font(params.font_id);
        self.set_text_size(px);

        const cp: u21 = @intCast(params.glyph_id);
        const str = self.jstring(cp) orelse return null;
        defer t.DeleteLocalRef(e, str);
        const tight = self.text_bounds(str, cp);
        // An empty box is no ink at this size: a space, a format character, a variation
        // selector. A failure to measure is null above.
        if (tight[2] <= tight[0] or tight[3] <= tight[1]) return ts.NO_INK;
        const b = pad_bounds(tight);
        const w: u32 = @intCast(b[2] - b[0]);
        const h: u32 = @intCast(b[3] - b[1]);
        std.debug.assert(@as(u64, w) * @as(u64, h) <= MAX_GLYPH_PIXELS);

        // A code point that may be a colour font's is drawn with colour kept, and looked at
        // below; any other into coverage alone.
        const rgba = glyph_color.candidate(cp);
        const bmp = self.draw_glyph(str, b, rgba) orelse return null;
        defer t.DeleteLocalRef(e, bmp);
        // Its pixels are copied out below: they are given back now, not when the collector
        // gets to the Bitmap. Runs after the unlock, before the local ref goes.
        defer t.CallVoidMethodA(e, bmp, self.refs.recycle, null);

        var info: jni.AndroidBitmapInfo = .{};
        if (jni.AndroidBitmap_getInfo(e, bmp, &info) != 0) return null;
        const a8 = jni.ANDROID_BITMAP_FORMAT_A_8;
        if (info.format != if (rgba) jni.ANDROID_BITMAP_FORMAT_RGBA_8888 else a8) return null;
        var pixels: ?*anyopaque = null;
        if (jni.AndroidBitmap_lockPixels(e, bmp, &pixels) != 0) return null;
        defer _ = jni.AndroidBitmap_unlockPixels(e, bmp);
        const base: [*]const u8 = @ptrCast(pixels orelse return null);
        const src = base[0 .. @as(usize, info.stride) * h];
        if (!rgba) return self.keep_coverage(src, w, h, info.stride);
        std.debug.assert(info.stride >= w * 4);
        if (!glyph_color.has_color(src, w, h, info.stride)) {
            // A text font's glyph after all: its alpha is the coverage.
            self.bitmap_buffer.resize(self.allocator, w * h) catch return null;
            const dst = self.bitmap_buffer.items;
            glyph_color.copy_alpha(dst, src, w, h, info.stride);
            return .{ .width = w, .height = h, .data = dst, .is_colored = false };
        }
        // RGBA_8888 is premultiplied red, green, blue, alpha in memory, as the colour atlas takes.
        self.bitmap_buffer.resize(self.allocator, w * h * 4) catch return null;
        const dst = self.bitmap_buffer.items;
        glyph_color.copy_rgba(dst, src, w, h, info.stride);
        return .{ .width = w, .height = h, .data = dst, .is_colored = true };
    }

    // The glyph drawn into a new Bitmap the size of its padded box `b`, in ARGB_8888 when its
    // colour is wanted and ALPHA_8 otherwise. Caller frees the local ref.
    fn draw_glyph(self: *Self, str: jni.jobject, b: [4]i32, rgba: bool) ?jni.jobject {
        const e = self.env;
        const t = e.*;
        var cb = [_]jni.jvalue{
            .{ .i = b[2] - b[0] },
            .{ .i = b[3] - b[1] },
            .{ .l = if (rgba) self.refs.argb8888 else self.refs.alpha8 },
        };
        // createBitmap throws when there is no memory for it (a colour bitmap is four times a
        // coverage one): the exception is cleared so the next JNI call is not made with one
        // pending, and the glyph is asked for again.
        const bmp = t.CallStaticObjectMethodA(
            e,
            self.refs.bitmap_cls,
            self.refs.create_bitmap,
            &cb,
        ) orelse {
            t.ExceptionClear(e);
            return null;
        };
        if (t.ExceptionCheck(e) != 0) {
            t.ExceptionClear(e);
            self.drop_bitmap(bmp);
            return null;
        }
        var cc = [_]jni.jvalue{.{ .l = bmp }};
        const canvas = t.NewObjectA(e, self.refs.canvas_cls, self.refs.canvas_ctor, &cc) orelse {
            t.ExceptionClear(e);
            self.drop_bitmap(bmp);
            return null;
        };
        defer t.DeleteLocalRef(e, canvas);
        // Shift the glyph's ink box to the bitmap origin (its left/top are the
        // bearings relative to the pen on the baseline).
        var dt = [_]jni.jvalue{
            .{ .l = str },
            .{ .f = @floatFromInt(-b[0]) },
            .{ .f = @floatFromInt(-b[1]) },
            .{ .l = self.refs.paint },
        };
        t.CallVoidMethodA(e, canvas, self.refs.draw_text, &dt);
        if (t.ExceptionCheck(e) != 0) {
            t.ExceptionClear(e);
            self.drop_bitmap(bmp);
            return null;
        }
        return bmp;
    }

    // A Bitmap that will not be read: its pixels are given back now and its local ref freed.
    fn drop_bitmap(self: *Self, bmp: jni.jobject) void {
        const e = self.env;
        const t = e.*;
        t.CallVoidMethodA(e, bmp, self.refs.recycle, null);
        if (t.ExceptionCheck(e) != 0) t.ExceptionClear(e);
        t.DeleteLocalRef(e, bmp);
    }

    fn keep_coverage(self: *Self, src: []const u8, w: u32, h: u32, stride: u32) ?ts.GlyphBitmap {
        std.debug.assert(stride >= w); // the per-row copy reads `w` of `stride`
        self.bitmap_buffer.resize(self.allocator, w * h) catch return null;
        const dst = self.bitmap_buffer.items;
        var row: u32 = 0;
        while (row < h) : (row += 1) {
            @memcpy(dst[row * w ..][0..w], src[row * stride ..][0..w]);
        }
        std.debug.assert(dst.len == w * h);
        return .{ .width = w, .height = h, .data = dst, .is_colored = false };
    }

    fn glyph_raster_bounds_impl(
        ptr: *anyopaque,
        params: ts.RenderGlyphParams,
    ) geometry.Bounds(i32) {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (!self.loaded) return geometry.Bounds(i32).init(0, 0, 0, 0);
        const px = params.font_size * params.scale_factor;
        self.set_font(params.font_id);
        self.set_text_size(px);
        const cp: u21 = @intCast(params.glyph_id);
        const str = self.jstring(cp) orelse return geometry.Bounds(i32).init(0, 0, 0, 0);
        defer self.env.*.DeleteLocalRef(self.env, str);
        const tight = self.text_bounds(str, cp);
        if (tight[2] <= tight[0] or tight[3] <= tight[1]) return geometry.Bounds(i32).init(0, 0, 0, 0);
        const b = pad_bounds(tight);
        // top is already negative-above-baseline (the y-down sprite origin).
        return geometry.Bounds(i32).init(b[0], b[1], b[2] - b[0], b[3] - b[1]);
    }
};

// getTextBounds under-reports the ink drawText lays down (a pixel or more past its top at
// 45px, plus antialiasing), so a bitmap sized to it shears off the edge rows: flat glyph tops.
const GLYPH_MARGIN: i32 = 3;
fn pad_bounds(b: [4]i32) [4]i32 {
    return .{ b[0] - GLYPH_MARGIN, b[1] - GLYPH_MARGIN, b[2] + GLYPH_MARGIN, b[3] + GLYPH_MARGIN };
}
