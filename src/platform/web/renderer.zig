const std = @import("std");
const primitives = @import("../../primitives.zig");
const layers = @import("../../render/layers.zig");
const host = @import("host.zig");
const Surface = @import("custom_shell.zig").Surface;

const Primitive = primitives.Primitive;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;
const Quad = primitives.Quad;

const QUAD_CEIL: usize = 1 << 18; // 32 MiB of quads
const QUAD_CHUNK: usize = 128;
const QUAD_WGSL = @embedFile("shaders/quad.wgsl");

comptime {
    std.debug.assert(@sizeOf(Quad) == 128);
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
        host.create_quad_pipeline(QUAD_WGSL.ptr, QUAD_WGSL.len);
        return .{ .surface = surface };
    }

    pub fn deinit(_: *Renderer) void {}

    pub fn get_device(self: *Renderer) *anyopaque {
        return self.surface;
    }

    pub fn request_redraw(self: *Renderer) void {
        self.dirty = true;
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
        _: []const MonochromeSprite,
        _: ?*anyopaque,
        _: []const PolychromeSprite,
        _: ?*anyopaque,
    ) void {
        if (!self.dirty) return;
        std.debug.assert(self.layer_marks.len <= layers.MAX);
        const surface: *const Surface = @ptrCast(@alignCast(self.surface));
        const quads = @min(count_quads(prims), QUAD_CEIL);
        const rgba = clear.rgba;
        host.begin_frame(
            rgba[0],
            rgba[1],
            rgba[2],
            surface.width,
            surface.height,
            surface.scale,
            @intCast(quads),
        );
        draw_quads(prims, quads);
        host.end_frame();
        self.dirty = false;
    }

    fn count_quads(prims: []const Primitive) usize {
        var count: usize = 0;
        for (prims) |prim| count += @intFromBool(prim == .quad);
        std.debug.assert(count <= prims.len);
        return count;
    }

    fn draw_quads(prims: []const Primitive, quads_max: usize) void {
        std.debug.assert(quads_max <= prims.len);
        var drawn: usize = 0;
        var held: usize = 0;
        for (prims) |prim| {
            if (prim != .quad) continue;
            if (drawn + held == quads_max) break;
            g_quad_chunk[held] = prim.quad;
            held += 1;
            if (held < QUAD_CHUNK) continue;
            host.draw_quads(@ptrCast(&g_quad_chunk), QUAD_CHUNK);
            drawn += held;
            held = 0;
        }
        if (held > 0) host.draw_quads(@ptrCast(&g_quad_chunk), @intCast(held));
        std.debug.assert(drawn + held == quads_max);
    }

    pub fn draw_frame_modal(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        _: f32,
    ) void {
        std.debug.assert(split_prims <= prims.len);
        std.debug.assert(split_sprites <= sprites.len);
        std.debug.assert(split_color <= color_sprites.len);
        self.draw_frame(clear, prims, sprites, mono_atlas, color_sprites, color_atlas);
    }

    pub fn draw_frame_frost(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        frosts: []const [6]f32,
    ) void {
        std.debug.assert(frosts.len > 0);
        std.debug.assert(split_prims <= prims.len);
        std.debug.assert(split_sprites <= sprites.len);
        std.debug.assert(split_color <= color_sprites.len);
        self.draw_frame(clear, prims, sprites, mono_atlas, color_sprites, color_atlas);
    }
};
