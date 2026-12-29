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

const Image = extern struct { bounds: [4]f32, clip_bounds: [4]f32, opacity: f32, _pad: [3]f32 };
// A box that shows the picture behind it, sharp or blurred.
const Glass = extern struct {
    bounds: [4]f32,
    corner: f32 = 0,
    strength: f32 = 1,
    _pad: [2]f32 = .{ 0, 0 },
};
const BlurAcross = extern struct { step: f32, sigma: f32, spread: f32 };
const BlurDown = extern struct { step: f32, sigma: f32 };

const Kind = struct { Instance: type, wgsl: []const u8, max: usize, textured: bool = false };

// Instances past `max` in a frame are not drawn.
fn kind_of(comptime batch: host.Batch) Kind {
    return switch (batch) {
        .quads => .{ .Instance = Quad, .wgsl = @embedFile("shaders/quad.wgsl"), .max = 1 << 18 },
        .sprites => .{
            .Instance = MonochromeSprite,
            .wgsl = @embedFile("shaders/sprite.wgsl"),
            .max = 1 << 20,
            .textured = true,
        },
        .color_sprites => .{
            .Instance = PolychromeSprite,
            .wgsl = @embedFile("shaders/color_sprite.wgsl"),
            .max = 1 << 16,
            .textured = true,
        },
        .lines => .{
            .Instance = primitives.LineSegment,
            .wgsl = @embedFile("shaders/line.wgsl"),
            .max = 1 << 18,
        },
        .areas => .{
            .Instance = primitives.Polyline,
            .wgsl = @embedFile("shaders/area.wgsl"),
            .max = 1 << 18,
        },
        .rings => .{
            .Instance = primitives.RingChart,
            .wgsl = @embedFile("shaders/ring.wgsl"),
            .max = 1 << 14,
        },
        .images => .{
            .Instance = Image,
            .wgsl = @embedFile("shaders/image.wgsl"),
            .max = 1 << 12,
            .textured = true,
        },
        .glasses => .{
            .Instance = Glass,
            .wgsl = @embedFile("shaders/glass.wgsl"),
            .max = layers.MAX_FROST + 2,
            .textured = true,
        },
        .blurs_across => .{
            .Instance = BlurAcross,
            .wgsl = @embedFile("shaders/blur_across.wgsl"),
            .max = 1,
            .textured = true,
        },
        .blurs_down => .{
            .Instance = BlurDown,
            .wgsl = @embedFile("shaders/blur_down.wgsl"),
            .max = 1,
            .textured = true,
        },
    };
}

const Counts = std.enums.EnumArray(host.Batch, u32);
const SceneIndex = [3]usize;
const Scene = struct {
    prims: []const Primitive,
    sprites: []const MonochromeSprite,
    color_sprites: []const PolychromeSprite,

    fn end(self: Scene) SceneIndex {
        return .{ self.prims.len, self.sprites.len, self.color_sprites.len };
    }
};
// What is drawn before `split` is blurred, below all of the frame or under its frosted boxes.
const Backdrop = struct {
    split: SceneIndex,
    crisp_top: f32 = 0,
    frosts: []const [6]f32 = &.{},
};

const BLUR_SIGMA_PT: f32 = 6;
const BLUR_SHRINK: u32 = 4;
// Frosted glass blurs harder than what is behind a dialog: its taps are further apart.
const FROST_SPREAD: f32 = 2;
// Every device has textures of this size with WebGPU.
const IMAGE_SIDE_MAX: u32 = 8192;

// Prims are a tagged union, so their payloads are packed here before the host copies them out.
const CHUNK_BYTES: usize = 16 * 1024;
var g_chunk: [CHUNK_BYTES]u8 align(16) = undefined;
var g_images_made: u32 = 0;
var g_image_side_logged = false;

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
    frost_marks: []const layers.Mark = &.{},
    pipelines: std.enums.EnumSet(host.Batch) = .empty,
    budget: Counts = .initFill(0),
    scale: f32 = 1,
    width: u32 = 0,
    height: u32 = 0,
    // The size of the textures behind the blur, 0 while there are none.
    blur_width: u32 = 0,
    blur_height: u32 = 0,
    // The picture they hold, so that a dialog's own animation does not blur it again.
    backdrop_key: ?u64 = null,

    pub const Error = error{};

    pub fn init(surface: *anyopaque) Error!Renderer {
        return .{ .surface = surface };
    }

    pub fn deinit(self: *Renderer) void {
        self.drop_blur();
    }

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

    // Image handles are the host's texture ids, never followed as pointers.
    pub fn create_image_texture(
        _: *Renderer,
        bgra: []const u8,
        width: u32,
        height: u32,
    ) ?*anyopaque {
        if (width == 0 or height == 0) return null;
        if (@max(width, height) > IMAGE_SIDE_MAX) {
            // An image that is not made is asked for again by every frame.
            if (!g_image_side_logged) std.log.scoped(.zigui_image).warn(
                "an image of {d}x{d} is not drawn: {d} is the longest side",
                .{ width, height, IMAGE_SIDE_MAX },
            );
            g_image_side_logged = true;
            return null;
        }
        if (bgra.len < @as(usize, width) * height * 4) return null;
        const id: host.Texture = @fromBackingInt(host.first_image + g_images_made);
        g_images_made += 1;
        host.create_texture(id, .bgra8, width, height);
        host.write_texture(id, 0, 0, width, height, bgra.ptr);
        return @ptrFromInt(@backingInt(id));
    }

    fn image_id(texture: *anyopaque) host.Texture {
        const id: u32 = @intCast(@intFromPtr(texture));
        std.debug.assert(id >= host.first_image);
        std.debug.assert(id < host.first_image + g_images_made);
        return @fromBackingInt(id);
    }

    // The app is loaded anew after its GPU is lost, and its images with it.
    pub fn image_texture_lost(_: *anyopaque) bool {
        return false;
    }

    pub fn image_texture_view(texture: *anyopaque) *anyopaque {
        return texture;
    }

    pub fn destroy_image_texture(texture: *anyopaque) void {
        host.destroy_texture(image_id(texture));
    }

    // Glyphs of the picture behind the blur may have moved.
    pub fn atlas_rebuilt(self: *Renderer) void {
        self.backdrop_key = null;
    }

    pub fn draw_frame(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        _: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        _: ?*anyopaque,
    ) void {
        const scene: Scene = .{
            .prims = prims,
            .sprites = sprites,
            .color_sprites = color_sprites,
        };
        self.draw_scene(clear, scene, null);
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
        crisp_top: f32,
    ) void {
        const scene: Scene = .{
            .prims = prims,
            .sprites = sprites,
            .color_sprites = color_sprites,
        };
        self.draw_scene(clear, scene, .{
            .split = .{ split_prims, split_sprites, split_color },
            .crisp_top = crisp_top,
        });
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
        const scene: Scene = .{
            .prims = prims,
            .sprites = sprites,
            .color_sprites = color_sprites,
        };
        self.draw_scene(clear, scene, .{
            .split = .{ split_prims, split_sprites, split_color },
            .frosts = frosts[0..@min(frosts.len, layers.MAX_FROST)],
        });
    }

    fn draw_scene(self: *Renderer, clear: ClearColor, scene: Scene, backdrop: ?Backdrop) void {
        if (!self.dirty) return;
        std.debug.assert(self.layer_marks.len <= layers.MAX);
        const surface: *const Surface = @ptrCast(@alignCast(self.surface));
        self.scale = surface.scale;
        self.width = pixels_of(surface.width, surface.scale);
        self.height = pixels_of(surface.height, surface.scale);
        self.prepare(scene, backdrop);
        host.begin_frame(self.width, self.height, self.scale, &self.budget.values);
        const rgb = clear.rgba;
        if (backdrop) |back| {
            self.draw_over(clear, scene, back);
        } else {
            self.drop_blur();
            host.begin_pass(.screen, rgb[0], rgb[1], rgb[2]);
            self.draw_range(scene, .{ 0, 0, 0 }, scene.end());
            host.end_pass();
        }
        host.end_frame();
        self.dirty = false;
    }

    fn pixels_of(points: f32, scale: f32) u32 {
        std.debug.assert(points >= 0);
        std.debug.assert(scale > 0);
        return @intFromFloat(@max(@round(points * scale), 1));
    }

    fn prepare(self: *Renderer, scene: Scene, backdrop: ?Backdrop) void {
        var counts: Counts = .initFill(0);
        for (scene.prims) |prim| {
            const batch = batch_of(prim) orelse continue;
            counts.getPtr(batch).* += 1;
        }
        counts.set(.sprites, @intCast(scene.sprites.len));
        counts.set(.color_sprites, @intCast(scene.color_sprites.len));
        if (backdrop) |back| {
            counts.set(.glasses, @intCast(back.frosts.len + 2));
            counts.set(.blurs_across, 1);
            counts.set(.blurs_down, 1);
        }
        inline for (comptime std.enums.values(host.Batch)) |batch| {
            const kind = comptime kind_of(batch);
            const count = @min(counts.get(batch), kind.max);
            self.budget.set(batch, count);
            if (count > 0) self.make_pipeline(batch);
        }
    }

    fn make_pipeline(self: *Renderer, comptime batch: host.Batch) void {
        if (self.pipelines.contains(batch)) return;
        const kind = comptime kind_of(batch);
        const stride = @sizeOf(kind.Instance);
        host.create_pipeline(batch, kind.wgsl.ptr, kind.wgsl.len, stride, kind.textured);
        self.pipelines.insert(batch);
    }

    fn batch_of(prim: Primitive) ?host.Batch {
        return switch (prim) {
            .quad => .quads,
            .line_segment => .lines,
            .polyline => .areas,
            .ring_chart => .rings,
            // Video comes in two planes, which a page has no source for.
            .frame => |frame| if (frame.tex == null or frame.tex_cbcr != null) null else .images,
        };
    }

    fn draw_over(self: *Renderer, clear: ClearColor, scene: Scene, back: Backdrop) void {
        std.debug.assert(back.split[0] <= scene.prims.len);
        std.debug.assert(back.split[1] <= scene.sprites.len);
        std.debug.assert(back.split[2] <= scene.color_sprites.len);
        const key = self.backdrop_hash(clear, scene, back);
        if (key != self.backdrop_key) self.blur_backdrop(clear, scene, back);
        self.backdrop_key = key;

        const rgb = clear.rgba;
        host.begin_pass(.screen, rgb[0], rgb[1], rgb[2]);
        const width = as_f32(self.width) / self.scale;
        const height = as_f32(self.height) / self.scale;
        const is_modal = back.frosts.len == 0;
        const all: Glass = .{ .bounds = .{ 0, 0, width, height } };
        self.draw_one(.glasses, &all, if (is_modal) .blurred else .sharp);
        if (is_modal and back.crisp_top > 0) {
            const strip: Glass = .{ .bounds = .{ 0, 0, width, @min(back.crisp_top, height) } };
            self.draw_one(.glasses, &strip, .sharp);
        }
        self.draw_frosted(scene, back);
        host.end_pass();
    }

    // Each frosted box is drawn at its place in the order: a menu's glass covers a bar that was
    // drawn before it.
    fn draw_frosted(self: *Renderer, scene: Scene, back: Backdrop) void {
        std.debug.assert(back.frosts.len <= layers.MAX_FROST);
        const end = scene.end();
        var from = back.split;
        for (back.frosts, 0..) |frost, index| {
            var to = from;
            if (index < self.frost_marks.len) for (&to, 0..) |*at, list| {
                at.* = std.math.clamp(self.frost_marks[index][list], from[list], end[list]);
            };
            self.draw_range(scene, from, to);
            from = to;
            const glass: Glass = .{
                .bounds = frost[0..4].*,
                .corner = frost[4],
                .strength = frost[5],
            };
            self.draw_one(.glasses, &glass, .blurred);
        }
        self.draw_range(scene, from, end);
    }

    fn blur_backdrop(self: *Renderer, clear: ClearColor, scene: Scene, back: Backdrop) void {
        self.fit_blur();
        const rgb = clear.rgba;
        host.begin_pass(.sharp, rgb[0], rgb[1], rgb[2]);
        self.draw_range(scene, .{ 0, 0, 0 }, back.split);
        host.end_pass();

        const spread = if (back.frosts.len > 0) FROST_SPREAD else 1;
        const shrink = as_f32(BLUR_SHRINK);
        const sigma = @max(BLUR_SIGMA_PT * self.scale / shrink, 0.5);
        const across: BlurAcross = .{
            .step = spread * shrink / as_f32(self.width),
            .sigma = sigma,
            .spread = shrink / 4 / as_f32(self.height),
        };
        host.begin_pass(.half_blurred, 0, 0, 0);
        self.draw_one(.blurs_across, &across, .sharp);
        host.end_pass();
        const down: BlurDown = .{
            .step = spread / as_f32(@max(self.height / BLUR_SHRINK, 1)),
            .sigma = sigma,
        };
        host.begin_pass(.blurred, 0, 0, 0);
        self.draw_one(.blurs_down, &down, .half_blurred);
        host.end_pass();
    }

    fn fit_blur(self: *Renderer) void {
        std.debug.assert(self.width > 0);
        std.debug.assert(self.height > 0);
        if (self.blur_width == self.width and self.blur_height == self.height) return;
        const width = @max(self.width / BLUR_SHRINK, 1);
        const height = @max(self.height / BLUR_SHRINK, 1);
        host.create_texture(.sharp, .target, self.width, self.height);
        host.create_texture(.half_blurred, .target, width, height);
        host.create_texture(.blurred, .target, width, height);
        self.blur_width = self.width;
        self.blur_height = self.height;
    }

    fn drop_blur(self: *Renderer) void {
        if (self.blur_width == 0) return;
        host.destroy_texture(.sharp);
        host.destroy_texture(.half_blurred);
        host.destroy_texture(.blurred);
        self.blur_width = 0;
        self.blur_height = 0;
        self.backdrop_key = null;
    }

    // Of all that the blurred picture is made from. An image's handle stands for its pixels: they
    // are written once, and no handle is given out twice.
    fn backdrop_hash(self: *const Renderer, clear: ClearColor, scene: Scene, back: Backdrop) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (scene.prims[0..back.split[0]]) |prim| switch (prim) {
            inline else => |payload, tag| {
                hash.update(std.mem.asBytes(&tag));
                hash.update(std.mem.asBytes(&payload));
            },
        };
        hash.update(std.mem.sliceAsBytes(scene.sprites[0..back.split[1]]));
        hash.update(std.mem.sliceAsBytes(scene.color_sprites[0..back.split[2]]));
        hash.update(std.mem.sliceAsBytes(self.layer_marks));
        hash.update(std.mem.asBytes(&clear));
        hash.update(std.mem.asBytes(&[_]u32{ self.width, self.height, @bitCast(self.scale) }));
        hash.update(&.{@intFromBool(back.frosts.len > 0)});
        return hash.final();
    }

    fn draw_range(self: *Renderer, scene: Scene, lo: SceneIndex, hi: SceneIndex) void {
        std.debug.assert(hi[0] <= scene.prims.len);
        std.debug.assert(hi[1] <= scene.sprites.len);
        var cuts: [layers.MAX + 1]layers.Range = undefined;
        const count = layers.split(self.layer_marks, lo, hi, &cuts);
        for (cuts[0..count]) |cut| {
            self.draw_prims(scene.prims[cut.lo[0]..cut.hi[0]]);
            const sprites = scene.sprites[cut.lo[1]..cut.hi[1]];
            self.draw_list(.sprites, sprites, .glyphs);
            const color_sprites = scene.color_sprites[cut.lo[2]..cut.hi[2]];
            self.draw_list(.color_sprites, color_sprites, .color_glyphs);
        }
    }

    fn draw_prims(self: *Renderer, prims: []const Primitive) void {
        var at: usize = 0;
        while (at < prims.len) {
            const tag = std.meta.activeTag(prims[at]);
            const from = at;
            while (at < prims.len and prims[at] == tag) at += 1;
            std.debug.assert(at > from);
            const run = prims[from..at];
            switch (tag) {
                .quad => self.draw_run(.quads, "quad", run),
                .line_segment => self.draw_run(.lines, "line_segment", run),
                .polyline => self.draw_run(.areas, "polyline", run),
                .ring_chart => self.draw_run(.rings, "ring_chart", run),
                .frame => for (run) |*prim| self.draw_image(&prim.frame),
            }
        }
    }

    fn draw_run(
        self: *Renderer,
        comptime batch: host.Batch,
        comptime field: []const u8,
        run: []const Primitive,
    ) void {
        const Instance = comptime kind_of(batch).Instance;
        const chunk: *[chunk_len(Instance)]Instance = @ptrCast(&g_chunk);
        var at: usize = 0;
        while (at < run.len) {
            const count = @min(run.len - at, chunk.len);
            for (chunk[0..count], run[at..][0..count]) |*to, *prim| to.* = @field(prim, field);
            self.draw_list(batch, chunk[0..count], host.no_texture);
            at += count;
        }
        std.debug.assert(at == run.len);
    }

    fn chunk_len(comptime Instance: type) usize {
        return CHUNK_BYTES / @sizeOf(Instance);
    }

    fn draw_image(self: *Renderer, frame: *const primitives.Frame) void {
        const texture = frame.tex orelse return;
        if (frame.tex_cbcr != null) return;
        const image: Image = .{
            .bounds = frame.bounds,
            .clip_bounds = frame.clip_bounds,
            .opacity = frame.opacity,
            ._pad = @splat(0),
        };
        self.draw_one(.images, &image, image_id(texture));
    }

    fn draw_one(
        self: *Renderer,
        comptime batch: host.Batch,
        instance: *const kind_of(batch).Instance,
        texture: host.Texture,
    ) void {
        self.draw_list(batch, instance[0..1], texture);
    }

    fn draw_list(
        self: *Renderer,
        comptime batch: host.Batch,
        instances: []const kind_of(batch).Instance,
        texture: host.Texture,
    ) void {
        const left = self.budget.getPtr(batch);
        const count: u32 = @intCast(@min(instances.len, left.*));
        if (count == 0) return;
        left.* -= count;
        host.draw(batch, @ptrCast(instances.ptr), count, texture);
    }
};

fn as_f32(value: u32) f32 {
    return @floatFromInt(value);
}
