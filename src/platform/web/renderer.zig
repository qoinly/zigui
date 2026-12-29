const std = @import("std");
const primitives = @import("../../primitives.zig");
const layers = @import("../../render/layers.zig");
const display_link = @import("display_link.zig");
const host = @import("host.zig");
const Surface = @import("custom_shell.zig").Surface;

const Primitive = primitives.Primitive;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;
const Quad = primitives.Quad;

const QUAD_CEIL: usize = 1 << 18; // 32 MiB of quads
const QUAD_CHUNK: usize = 128;
const SPRITE_CEIL: usize = 1 << 20; // 64 MiB of glyphs
const QUAD_WGSL = @embedFile("shaders/quad.wgsl");
const SPRITE_WGSL = @embedFile("shaders/sprite.wgsl");

const SceneIndex = [3]usize;
const Budget = struct { quads: usize, sprites: usize };

comptime {
    std.debug.assert(@sizeOf(Quad) == 128);
    std.debug.assert(@sizeOf(MonochromeSprite) == 64);
}

// Prims are a tagged union, so quads are packed here before the host copies them out.
var g_quad_chunk: [QUAD_CHUNK]Quad = undefined;

pub const max_frames_in_flight: u32 = 1;

pub const FrameSurface = void;

pub const ClearColor = extern struct {
    rgba: [4]f32,

    pub fn init(r: f32, g: f32, b: f32, a: f32) ClearColor {
        return .{ .rgba = .{ r, g, b, a } };
    }
};

pub const Renderer = struct {
    surface: *anyopaque,
    dirty: bool = true,
    layer_marks: []const layers.Mark = &.{},

    pub const Error = error{};

    pub fn init(surface: *anyopaque) Error!Renderer {
        host.create_pipeline(.quads, QUAD_WGSL.ptr, QUAD_WGSL.len);
        host.create_pipeline(.sprites, SPRITE_WGSL.ptr, SPRITE_WGSL.len);
        return .{ .surface = surface };
    }

    pub fn deinit(_: *Renderer) void {}

    pub fn get_device(self: *Renderer) *anyopaque {
        return self.surface;
    }

    pub fn request_redraw(self: *Renderer) void {
        self.dirty = true;
        display_link.wake_any();
    }

    pub const Nv12Textures = struct {
        luma: *anyopaque,
        chroma: ?*anyopaque,
        cv_luma: *anyopaque,
        cv_chroma: ?*anyopaque,
        width: u32,
        height: u32,
    };

    pub fn import_nv12(_: *Renderer, _: *anyopaque) ?Nv12Textures {
        return null;
    }

    pub fn flush_texture_cache(_: *Renderer) void {}
    pub fn release_cv_texture(_: *anyopaque) void {}
    pub fn retain_surface(_: *anyopaque) void {}
    pub fn release_surface(_: *anyopaque) void {}

    pub fn create_image_texture(_: *Renderer, _: []const u8, _: u32, _: u32) ?*anyopaque {
        return null;
    }

    pub fn image_texture_lost(_: *anyopaque) bool {
        return false;
    }

    pub fn image_texture_view(texture: *anyopaque) *anyopaque {
        return texture;
    }

    pub fn destroy_image_texture(_: *anyopaque) void {}

    pub fn draw_frame(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        _: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        _: ?*anyopaque,
    ) void {
        self.draw_split(clear, prims, sprites, color_sprites.len, .{ 0, 0, 0 });
    }

    // What comes after `split` is drawn over everything before it, glyphs included.
    fn draw_split(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        color_sprites_len: usize,
        split: SceneIndex,
    ) void {
        if (!self.dirty) return;
        std.debug.assert(self.layer_marks.len <= layers.MAX);
        const surface: *const Surface = @ptrCast(@alignCast(self.surface));
        const quads = @min(count_quads(prims), QUAD_CEIL);
        const glyphs = @min(sprites.len, SPRITE_CEIL);
        const rgba = clear.rgba;
        host.begin_frame(
            rgba[0],
            rgba[1],
            rgba[2],
            surface.width,
            surface.height,
            surface.scale,
            @intCast(quads),
            @intCast(glyphs),
        );
        var budget: Budget = .{ .quads = quads, .sprites = glyphs };
        const end: SceneIndex = .{ prims.len, sprites.len, color_sprites_len };
        self.draw_range(prims, sprites, .{ 0, 0, 0 }, split, &budget);
        self.draw_range(prims, sprites, split, end, &budget);
        host.end_frame();
        self.dirty = false;
    }

    fn draw_range(
        self: *Renderer,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        lo: SceneIndex,
        hi: SceneIndex,
        budget: *Budget,
    ) void {
        std.debug.assert(hi[0] <= prims.len);
        std.debug.assert(hi[1] <= sprites.len);
        var cuts: [layers.MAX + 1]layers.Range = undefined;
        const count = layers.split(self.layer_marks, lo, hi, &cuts);
        for (cuts[0..count]) |cut| {
            draw_quads(prims[cut.lo[0]..cut.hi[0]], budget);
            draw_sprites(sprites[cut.lo[1]..cut.hi[1]], budget);
        }
    }

    fn count_quads(prims: []const Primitive) usize {
        var count: usize = 0;
        for (prims) |prim| count += @intFromBool(prim == .quad);
        std.debug.assert(count <= prims.len);
        return count;
    }

    fn draw_quads(prims: []const Primitive, budget: *Budget) void {
        var held: usize = 0;
        for (prims) |prim| {
            if (prim != .quad) continue;
            if (budget.quads == 0) break;
            budget.quads -= 1;
            g_quad_chunk[held] = prim.quad;
            held += 1;
            if (held < QUAD_CHUNK) continue;
            host.draw(.quads, @ptrCast(&g_quad_chunk), QUAD_CHUNK);
            held = 0;
        }
        std.debug.assert(held < QUAD_CHUNK);
        if (held > 0) host.draw(.quads, @ptrCast(&g_quad_chunk), @intCast(held));
    }

    fn draw_sprites(sprites: []const MonochromeSprite, budget: *Budget) void {
        const count = @min(sprites.len, budget.sprites);
        if (count == 0) return;
        budget.sprites -= count;
        host.draw(.sprites, @ptrCast(sprites.ptr), @intCast(count));
    }

    pub fn draw_frame_modal(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        _: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        _: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        _: f32,
    ) void {
        std.debug.assert(split_prims <= prims.len);
        std.debug.assert(split_sprites <= sprites.len);
        std.debug.assert(split_color <= color_sprites.len);
        const split: SceneIndex = .{ split_prims, split_sprites, split_color };
        self.draw_split(clear, prims, sprites, color_sprites.len, split);
    }

    pub fn draw_frame_frost(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        _: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        _: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        frosts: []const [6]f32,
    ) void {
        std.debug.assert(frosts.len > 0);
        std.debug.assert(split_prims <= prims.len);
        std.debug.assert(split_sprites <= sprites.len);
        std.debug.assert(split_color <= color_sprites.len);
        const split: SceneIndex = .{ split_prims, split_sprites, split_color };
        self.draw_split(clear, prims, sprites, color_sprites.len, split);
    }
};
