const std = @import("std");
const primitives = @import("../../primitives.zig");
const layers = @import("../../render/layers.zig");

const Primitive = primitives.Primitive;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;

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
    prims_drawn: u32 = 0,

    pub const Error = error{};

    pub fn init(surface: *anyopaque) Error!Renderer {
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
        _: ClearColor,
        prims: []const Primitive,
        _: []const MonochromeSprite,
        _: ?*anyopaque,
        _: []const PolychromeSprite,
        _: ?*anyopaque,
    ) void {
        if (!self.dirty) return;
        std.debug.assert(self.layer_marks.len <= layers.MAX);
        self.prims_drawn = @intCast(prims.len);
        self.dirty = false;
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
