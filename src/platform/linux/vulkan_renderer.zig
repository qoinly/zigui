// Vulkan renderer over the Wayland custom shell (the d3d11_renderer.zig
// analogue). Same architecture: instance data streamed into per-class storage
// buffers, the unit square expanded by gl_VertexIndex, one instanced draw per
// batch. Every primitive class has a pipeline (quads, mono + color sprites,
// polylines, line segments, ring charts, external frames), and modal frames
// frost their backdrop through the offscreen separable-blur passes.

const std = @import("std");
const builtin = @import("builtin");
const display_link = @import("../../display_link.zig");
const vk = @import("vulkan.zig");
// The renderer is shared by Linux and Android; the window-system seam
// (surface + window accessors) is the one backend-specific piece, picked at
// comptime. Zig only compiles the taken arm, so the wayland/x11 backend never
// reaches the Android binary and vice versa.
const backend = if (builtin.abi.isAndroid())
    @import("../android/backend.zig")
else
    @import("backend.zig");
const primitives = @import("../../primitives.zig");
const layers = @import("../../render/layers.zig");

const Primitive = primitives.Primitive;
const Quad = primitives.Quad;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;
const Polyline = primitives.Polyline;
const LineSegment = primitives.LineSegment;
const RingChart = primitives.RingChart;

pub const max_frames_in_flight: u32 = 3;
const FENCE_WAIT_NS: u64 = 250 * std.time.ns_per_ms;

// Quads and glyphs a frame starts with room for. A frame that needs more grows its buffer to
// the next power of two, up to the ceiling, instead of skipping a batch (which would blank a
// large view); only past the ceiling does a batch still drop for the frame.
const MAX_QUADS: u32 = 1024;
const MAX_SPRITES: u32 = 4096;
const QUAD_CEIL: u32 = 1 << 18; // 32 MiB of quads
const SPRITE_CEIL: u32 = 1 << 20;
const MAX_COLOR_SPRITES: u32 = 256;
const MAX_POLYLINES: u32 = 1024;
const MAX_LINES: u32 = 1024;
const MAX_RINGS: u32 = 256;
const MAX_FRAMES: u32 = 8;
const MAX_FRAME_DIM: u32 = 8192;
const MAX_SWAPCHAIN_IMAGES: u32 = 8;
const MAX_PHYSICAL_DEVICES: u32 = 16;
const MAX_QUEUE_FAMILIES: u32 = 32;
const ACQUIRE_ATTEMPTS_MAX: u32 = 2;
// Modal-backdrop blur radius in points; scaled to pixels at draw time so the
// frost reads the same at every output scale (the d3d11 constant).
const BLUR_SIGMA_PT: f32 = 6.0;
// The backdrop blur runs at quarter size on each axis, as on Metal: a blur this wide
// loses nothing there, at a sixteenth of the fill and memory.
const BLUR_DOWNSAMPLE: u32 = 4;
// Frames drawn without a modal before the offscreen targets are released; the next
// modal recreates them in its first frame.
const OFFSCREEN_IDLE_FRAMES: u32 = 8;

pub const ClearColor = extern struct {
    rgba: [4]f32,

    pub fn init(r: f32, g: f32, b: f32, a: f32) ClearColor {
        std.debug.assert(a >= 0);
        std.debug.assert(a <= 1);
        return .{ .rgba = .{ r, g, b, a } };
    }
};

// Renderer generations: each renderer takes the next one at init and gives it back at deinit;
// the ones alive now are kept here, one per window, so a surface tells a gone device from its
// own number alone. A u64 count never wraps. Windows are made and torn down on one thread, but
// lost() may be asked from any (a decode thread checking its surface), so each slot is atomic.
const LIVE_RENDERERS_MAX = 64; // 8 bytes a slot
var g_last_generation = std.atomic.Value(u64).init(0);
var g_live_generations: [LIVE_RENDERERS_MAX]std.atomic.Value(u64) =
    @splat(std.atomic.Value(u64).init(0));

// The next generation, held live; null when every slot is taken (the window then fails to open).
fn take_generation() ?u64 {
    const gen = g_last_generation.fetchAdd(1, .acq_rel) + 1;
    std.debug.assert(gen != 0); // 0 means none
    for (&g_live_generations) |*slot| {
        if (slot.cmpxchgStrong(0, gen, .acq_rel, .acquire) == null) return gen;
    }
    return null;
}

fn drop_generation(gen: u64) void {
    std.debug.assert(gen != 0);
    for (&g_live_generations) |*slot| {
        if (slot.cmpxchgStrong(gen, 0, .acq_rel, .acquire) == null) return;
    }
    unreachable; // a generation is dropped once, by the renderer that took it
}

fn generation_live(gen: u64) bool {
    if (gen == 0) return false;
    for (&g_live_generations) |*slot| if (slot.load(.acquire) == gen) return true;
    return false;
}

// Outside-buffer surfaces one renderer holds by handle before their first draw.
const UNCLAIMED_MAX = 64;

// A surface's GPU objects by handle, for destroying them without the surface.
const PlaneSet = struct {
    luma: FramePlane,
    chroma: FramePlane,
    staging: vk.Buffer,
    staging_memory: vk.DeviceMemory,

    fn of(surface: *const FrameSurface) PlaneSet {
        return .{
            .luma = surface.state.luma,
            .chroma = surface.state.chroma,
            .staging = surface.state.staging,
            .staging_memory = surface.state.staging_memory,
        };
    }
};

// Frame surfaces (images and video frames) one renderer holds at a time: far more than an app
// shows, at 8 bytes a slot. Past it a new one is refused, with a warning, rather than grow.
const FRAME_SURFACES_MAX = 256;
const SurfaceSlots = [FRAME_SURFACES_MAX]?*FrameSurface;

fn surface_slot(slots: *const SurfaceSlots) ?usize {
    for (slots, 0..) |s, i| if (s == null) return i;
    return null;
}

fn surface_find(slots: *const SurfaceSlots, surface: *const FrameSurface) ?usize {
    for (slots, 0..) |s, i| if (s == surface) return i;
    return null;
}

// Embedded SPIR-V must reach Vulkan 4-byte aligned; @embedFile alone is not.
const quad_vert_spv align(@alignOf(u32)) = @embedFile("shaders/quad.vert.spv").*;
const quad_frag_spv align(@alignOf(u32)) = @embedFile("shaders/quad.frag.spv").*;
const text_vert_spv align(@alignOf(u32)) = @embedFile("shaders/text.vert.spv").*;
const text_frag_spv align(@alignOf(u32)) = @embedFile("shaders/text.frag.spv").*;
const frame_vert_spv align(@alignOf(u32)) = @embedFile("shaders/frame.vert.spv").*;
const frame_rgba_frag_spv align(@alignOf(u32)) = @embedFile("shaders/frame_rgba.frag.spv").*;
const frame_nv12_frag_spv align(@alignOf(u32)) = @embedFile("shaders/frame_nv12.frag.spv").*;
const frame_ycbcr_frag_spv align(@alignOf(u32)) = @embedFile("shaders/frame_ycbcr.frag.spv").*;
const color_vert_spv align(@alignOf(u32)) = @embedFile("shaders/color_sprite.vert.spv").*;
const color_frag_spv align(@alignOf(u32)) = @embedFile("shaders/color_sprite.frag.spv").*;
const polyline_vert_spv align(@alignOf(u32)) = @embedFile("shaders/polyline.vert.spv").*;
const polyline_frag_spv align(@alignOf(u32)) = @embedFile("shaders/polyline.frag.spv").*;
const line_vert_spv align(@alignOf(u32)) = @embedFile("shaders/line.vert.spv").*;
const line_frag_spv align(@alignOf(u32)) = @embedFile("shaders/line.frag.spv").*;
const ring_vert_spv align(@alignOf(u32)) = @embedFile("shaders/ring.vert.spv").*;
const ring_frag_spv align(@alignOf(u32)) = @embedFile("shaders/ring.frag.spv").*;
const blit_vert_spv align(@alignOf(u32)) = @embedFile("shaders/blit.vert.spv").*;
const blit_frag_spv align(@alignOf(u32)) = @embedFile("shaders/blit.frag.spv").*;
const blur_h_frag_spv align(@alignOf(u32)) = @embedFile("shaders/blur_h.frag.spv").*;
const blur_v_frag_spv align(@alignOf(u32)) = @embedFile("shaders/blur_v.frag.spv").*;
const quad_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/quad.vert.fragment_clip.spv").*;
const quad_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/quad.frag.fragment_clip.spv").*;
const text_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/text.vert.fragment_clip.spv").*;
const text_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/text.frag.fragment_clip.spv").*;
const frame_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/frame.vert.fragment_clip.spv").*;
const frame_rgba_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/frame_rgba.frag.fragment_clip.spv").*;
const frame_nv12_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/frame_nv12.frag.fragment_clip.spv").*;
const frame_ycbcr_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/frame_ycbcr.frag.fragment_clip.spv").*;
const color_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/color_sprite.vert.fragment_clip.spv").*;
const color_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/color_sprite.frag.fragment_clip.spv").*;
const polyline_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/polyline.vert.fragment_clip.spv").*;
const polyline_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/polyline.frag.fragment_clip.spv").*;
const line_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/line.vert.fragment_clip.spv").*;
const line_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/line.frag.fragment_clip.spv").*;
const ring_vert_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/ring.vert.fragment_clip.spv").*;
const ring_frag_fragment_clip_spv align(@alignOf(u32)) =
    @embedFile("shaders/ring.frag.fragment_clip.spv").*;

// gl_ClipDistance needs the optional shaderClipDistance feature, which some mobile GPUs lack.
// Without it the clipped pipelines use the fragment_clip builds, which discard outside the
// clip rect in the fragment stage and never declare gl_ClipDistance.
const ClipMode = enum { clip_distance, fragment };

const ShaderSet = struct {
    quad_vert: []const u8,
    quad_frag: []const u8,
    text_vert: []const u8,
    text_frag: []const u8,
    frame_vert: []const u8,
    frame_rgba_frag: []const u8,
    frame_nv12_frag: []const u8,
    frame_ycbcr_frag: []const u8,
    color_vert: []const u8,
    color_frag: []const u8,
    polyline_vert: []const u8,
    polyline_frag: []const u8,
    line_vert: []const u8,
    line_frag: []const u8,
    ring_vert: []const u8,
    ring_frag: []const u8,
};

const clip_distance_shaders = ShaderSet{
    .quad_vert = &quad_vert_spv,
    .quad_frag = &quad_frag_spv,
    .text_vert = &text_vert_spv,
    .text_frag = &text_frag_spv,
    .frame_vert = &frame_vert_spv,
    .frame_rgba_frag = &frame_rgba_frag_spv,
    .frame_nv12_frag = &frame_nv12_frag_spv,
    .frame_ycbcr_frag = &frame_ycbcr_frag_spv,
    .color_vert = &color_vert_spv,
    .color_frag = &color_frag_spv,
    .polyline_vert = &polyline_vert_spv,
    .polyline_frag = &polyline_frag_spv,
    .line_vert = &line_vert_spv,
    .line_frag = &line_frag_spv,
    .ring_vert = &ring_vert_spv,
    .ring_frag = &ring_frag_spv,
};

const fragment_clip_shaders = ShaderSet{
    .quad_vert = &quad_vert_fragment_clip_spv,
    .quad_frag = &quad_frag_fragment_clip_spv,
    .text_vert = &text_vert_fragment_clip_spv,
    .text_frag = &text_frag_fragment_clip_spv,
    .frame_vert = &frame_vert_fragment_clip_spv,
    .frame_rgba_frag = &frame_rgba_frag_fragment_clip_spv,
    .frame_nv12_frag = &frame_nv12_frag_fragment_clip_spv,
    .frame_ycbcr_frag = &frame_ycbcr_frag_fragment_clip_spv,
    .color_vert = &color_vert_fragment_clip_spv,
    .color_frag = &color_frag_fragment_clip_spv,
    .polyline_vert = &polyline_vert_fragment_clip_spv,
    .polyline_frag = &polyline_frag_fragment_clip_spv,
    .line_vert = &line_vert_fragment_clip_spv,
    .line_frag = &line_frag_fragment_clip_spv,
    .ring_vert = &ring_vert_fragment_clip_spv,
    .ring_frag = &ring_frag_fragment_clip_spv,
};

// stderr goes nowhere on Android, so std.log there never reaches logcat.
fn log_renderer(comptime level: std.log.Level, comptime format: []const u8, args: anytype) void {
    if (comptime builtin.abi.isAndroid()) {
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrintSentinel(&buffer, "vulkan: " ++ format, args, 0) catch
            return;
        const priority: c_int = switch (level) {
            .err => 6,
            .warn => 5,
            .info => 4,
            .debug => 3,
        };
        _ = __android_log_write(priority, "zigui", line);
        return;
    }
    switch (level) {
        .err => std.log.err("zigui: vulkan: " ++ format, args),
        .warn => std.log.warn("zigui: vulkan: " ++ format, args),
        .info => std.log.info("zigui: vulkan: " ++ format, args),
        .debug => std.log.debug("zigui: vulkan: " ++ format, args),
    }
}

extern fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

fn clip_mode_supported(supported: *const vk.PhysicalDeviceFeatures) ClipMode {
    std.debug.assert(supported.shader_clip_distance <= 1);
    return if (supported.shader_clip_distance == 1) .clip_distance else .fragment;
}

fn clip_mode_features(mode: ClipMode) vk.PhysicalDeviceFeatures {
    const features: vk.PhysicalDeviceFeatures = switch (mode) {
        .clip_distance => .{ .shader_clip_distance = 1 },
        .fragment => .{},
    };
    std.debug.assert(features.shader_cull_distance == 0);
    return features;
}

fn clip_mode_shaders(mode: ClipMode) *const ShaderSet {
    return switch (mode) {
        .clip_distance => &clip_distance_shaders,
        .fragment => &fragment_clip_shaders,
    };
}

// What get_device() hands the atlas/text layers on this backend: enough of the
// renderer to allocate and upload GPU resources, never a bare VkDevice.
pub const DeviceContext = struct {
    device: *vk.Device,
    dfns: *const vk.DeviceFns,
    queue: *vk.Queue,
    upload_cmd: *vk.CommandBuffer,
    mem_props: vk.PhysicalDeviceMemoryProperties,
    max_image_dim: u32, // the device's maxImageDimension2D

    pub fn find_memory_type(self: *const DeviceContext, type_bits: u32, wanted: u32) ?u32 {
        std.debug.assert(wanted != 0);
        std.debug.assert(self.mem_props.memory_type_count <= 32);
        var index: u32 = 0;
        while (index < self.mem_props.memory_type_count) : (index += 1) {
            const bit = @as(u32, 1) << @intCast(index);
            if (type_bits & bit == 0) continue;
            if (self.mem_props.memory_types[index].property_flags & wanted == wanted)
                return index;
        }
        return null;
    }
};

// Push-constant mirror of the HLSL FrameParams cbuffer plus the viewport the
// other vertex stages take: 112 bytes, inside the 128-byte push-constant floor
// every Vulkan device guarantees, so frames need no per-draw buffer traffic.
const FramePush = extern struct {
    viewport: [2]f32,
    rot: [2]f32 = .{ 1, 0 },
    bounds: [4]f32,
    clip_bounds: [4]f32,
    opacity_pad: [4]f32,
    csc: [3][4]f32,

    comptime {
        std.debug.assert(@sizeOf(FramePush) == 112);
        std.debug.assert(@offsetOf(FramePush, "csc") == 64);
    }
};

const SurfaceFormat = enum { bgra, nv12, shared_nv12, dmabuf_nv12, ahb_nv12 };

// "Shared" surfaces own no CPU pixels; the pixel field still points somewhere
// non-null so pointer-shape checks cannot trip over this format (the d3d11 convention).
const shared_frame_pixel: u8 = 0;

const FramePlane = struct {
    image: vk.Image = vk.NULL_HANDLE,
    memory: vk.DeviceMemory = vk.NULL_HANDLE,
    view: vk.ImageView = vk.NULL_HANDLE,
};

const FrameSurfaceState = struct {
    luma: FramePlane = .{},
    chroma: FramePlane = .{},
    staging: vk.Buffer = vk.NULL_HANDLE,
    staging_memory: vk.DeviceMemory = vk.NULL_HANDLE,
    staging_mapped: ?[*]u8 = null,
    // The renderer that allocated the planes; deinit needs its device. A renderer torn down
    // first (an Android surface lost) destroys the planes itself and clears this: the surface
    // is then lost (lost()), and a CPU-fed one makes its planes again on its next draw.
    renderer: ?*Renderer = null,
    // The generation of the renderer that made the planes (0: none yet). Compared with the
    // renderers alive now, it tells a surface whose device is gone without reading a renderer
    // that may be freed, or rebuilt in the same storage.
    generation: u64 = 0,
    uploaded: bool = false,
    // Owner + mailbox + GPU ring share this; producer writes only at owner ref.
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
};

// External frame surface (the d3d11 FrameSurface analogue). CPU-backed formats
// wrap caller pixels uploaded on import; shared_nv12 owns renderer-created
// planes filled through update_shared_nv12_surface. There is no cross-device
// handle on this backend, so "shared" keeps only the API name and semantics.
// Must not move after import: consumers hold pointers into state (the plane
// views and the refcount), so keep it at a stable address for its lifetime.
pub const FrameSurface = struct {
    format: SurfaceFormat,
    width: u32,
    height: u32,
    stride: u32,
    pixels: [*]const u8,
    chroma_stride: u32 = 0,
    chroma_pixels: ?[*]const u8 = null,
    state: FrameSurfaceState = .{},

    pub fn init_bgra(width: u32, height: u32, stride: u32, pixels: [*]const u8) FrameSurface {
        std.debug.assert(width > 0);
        std.debug.assert(height > 0);
        std.debug.assert(width <= MAX_FRAME_DIM);
        std.debug.assert(height <= MAX_FRAME_DIM);
        std.debug.assert(stride >= width * 4);
        return .{
            .format = .bgra,
            .width = width,
            .height = height,
            .stride = stride,
            .pixels = pixels,
        };
    }

    pub fn init_nv12(
        width: u32,
        height: u32,
        y_stride: u32,
        y_pixels: [*]const u8,
        uv_stride: u32,
        uv_pixels: [*]const u8,
    ) FrameSurface {
        std.debug.assert(width > 0);
        std.debug.assert(height > 0);
        std.debug.assert(width <= MAX_FRAME_DIM);
        std.debug.assert(height <= MAX_FRAME_DIM);
        std.debug.assert(width % 2 == 0);
        std.debug.assert(height % 2 == 0);
        std.debug.assert(y_stride >= width);
        std.debug.assert(uv_stride >= width);
        return .{
            .format = .nv12,
            .width = width,
            .height = height,
            .stride = y_stride,
            .pixels = y_pixels,
            .chroma_stride = uv_stride,
            .chroma_pixels = uv_pixels,
        };
    }

    pub fn available(self: *const FrameSurface) bool {
        std.debug.assert(self.state.refs.load(.acquire) >= 1);
        return self.state.refs.load(.acquire) == 1;
    }

    pub fn deinit(self: *FrameSurface) void {
        // Planes made by a renderer gone since went with its device, and so did the frame ring
        // that held references to the surface: nothing is left to destroy or to wait for.
        if (!self.made_live()) return self.forget_gpu();
        std.debug.assert(self.state.refs.load(.acquire) == 1);
        const r = self.state.renderer.?;
        std.debug.assert(r.generation == self.state.generation);
        r.untrack_surface(self);
        self.drop_gpu();
    }

    // Whether the planes are on a renderer alive now.
    fn made_live(self: *const FrameSurface) bool {
        return self.state.generation != 0 and generation_live(self.state.generation);
    }

    // Forgets planes whose device is gone: the handles are dropped, never destroyed (they went
    // with that device, or its renderer destroyed them), and a CPU-fed surface makes new ones.
    fn forget_gpu(self: *FrameSurface) void {
        std.debug.assert(!self.made_live());
        self.state.luma = .{};
        self.state.chroma = .{};
        self.state.staging = vk.NULL_HANDLE;
        self.state.staging_memory = vk.NULL_HANDLE;
        self.state.staging_mapped = null;
        self.state.uploaded = false;
        self.state.renderer = null;
    }

    // Whether the GPU device this surface was made on is gone with its renderer. A surface the
    // app feeds pixels to (bgra, nv12) needs nothing: its next draw makes its planes again. One
    // bound to an outside buffer (shared, dmabuf, AHardwareBuffer) draws nothing from then on,
    // and its owner makes a new one on the renderer there is now.
    pub fn lost(self: *const FrameSurface) bool {
        return switch (self.format) {
            .bgra, .nv12 => false,
            .shared_nv12, .dmabuf_nv12, .ahb_nv12 => !self.made_live(),
        };
    }

    // Destroys the planes and staging on the device they were made on and leaves the surface
    // with no GPU side. Its renderer calls it for every surface it still holds before it
    // destroys the device, whatever the surface's references (a frame may still sit in the ring).
    fn drop_gpu(self: *FrameSurface) void {
        const r = self.state.renderer orelse return;
        const device = r.device orelse return;
        // Drain the queue so no in-flight draw still samples the planes being destroyed (the
        // atlas deinit contract).
        _ = r.dfns.vkDeviceWaitIdle(device);
        destroy_frame_plane(r, &self.state.luma);
        destroy_frame_plane(r, &self.state.chroma);
        if (self.state.staging != vk.NULL_HANDLE)
            r.dfns.vkDestroyBuffer(device, self.state.staging, null);
        if (self.state.staging_memory != vk.NULL_HANDLE)
            r.dfns.vkFreeMemory(device, self.state.staging_memory, null);
        self.state.staging = vk.NULL_HANDLE;
        self.state.staging_memory = vk.NULL_HANDLE;
        self.state.staging_mapped = null;
        self.state.uploaded = false;
        self.state.renderer = null;
        self.state.generation = 0;
    }

    // The renderer that makes this surface's planes, from now on.
    fn bind(self: *FrameSurface, r: *Renderer) void {
        std.debug.assert(r.generation != 0);
        self.state.renderer = r;
        self.state.generation = r.generation;
    }
};

fn destroy_frame_plane(r: *Renderer, plane: *FramePlane) void {
    const device = r.device orelse return;
    if (plane.view != vk.NULL_HANDLE) r.dfns.vkDestroyImageView(device, plane.view, null);
    if (plane.image != vk.NULL_HANDLE) r.dfns.vkDestroyImage(device, plane.image, null);
    if (plane.memory != vk.NULL_HANDLE) r.dfns.vkFreeMemory(device, plane.memory, null);
    plane.* = .{};
}

// One instanced primitive class beyond the founding quad/text pair: its
// persistently mapped storage buffer, descriptors, and pipeline.
const PrimPipe = struct {
    pipeline: vk.Pipeline = vk.NULL_HANDLE,
    layout: vk.PipelineLayout = vk.NULL_HANDLE,
    dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    dset: vk.DescriptorSet = vk.NULL_HANDLE,
    buffer: vk.Buffer = vk.NULL_HANDLE,
    memory: vk.DeviceMemory = vk.NULL_HANDLE,
    mapped: ?[*]u8 = null,
};

// Per-frame instance-buffer cursors, shared by every encode call in the
// frame (see encode_layers).
const EncodeOffsets = struct {
    quad: u32 = 0,
    frame: u32 = 0,
    polyline: u32 = 0,
    line: u32 = 0,
    ring: u32 = 0,
    sprite: u32 = 0,
    color: u32 = 0,
};

// An offscreen color target usable as both a render target and a sampled
// texture: the modal blur ping-pongs between these (the d3d11 shape).
const Offscreen = struct {
    image: vk.Image = vk.NULL_HANDLE,
    memory: vk.DeviceMemory = vk.NULL_HANDLE,
    view: vk.ImageView = vk.NULL_HANDLE,
    framebuffer: vk.Framebuffer = vk.NULL_HANDLE,
    extent: vk.Extent2D = .{ .width = 0, .height = 0 },
};

// Vulkan ICD filter (Linux desktop).
// The loader dlopen()s every installed ICD at vkCreateInstance to enumerate
// devices. On Mesa systems that drags in the software lavapipe/RADV drivers and
// their ~40 MB libLLVM even though rendering runs on the hardware ICD, and on a
// hybrid laptop the second vendor's driver adds as much again. We pin
// VK_LOADER_DRIVERS_SELECT to the ICD of the GPU that renders; init() falls back
// to the unfiltered loader if the pin yields no usable device, so an unusual box
// never loses rendering. A user-set VK_LOADER_DRIVERS_SELECT, or an offload
// request (DRI_PRIME, __NV_PRIME_RENDER_OFFLOAD, MESA_VK_DEVICE_SELECT), always
// wins untouched.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn open(path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
// `close` is already declared file-scope (dmabuf path); reused here.
const ICD_ENV = "VK_LOADER_DRIVERS_SELECT";
const OFFLOAD_ENVS = [_][*:0]const u8{
    "DRI_PRIME",
    "__NV_PRIME_RENDER_OFFLOAD",
    "MESA_VK_DEVICE_SELECT",
};
const RENDER_NODE_FIRST: u32 = 128;
const RENDER_NODE_COUNT: u32 = 8;

const HwVendor = enum {
    intel,
    amd,
    nvidia,
    fn glob(self: HwVendor) [*:0]const u8 {
        return switch (self) {
            .intel => "*intel*",
            .amd => "*radeon*",
            .nvidia => "*nvidia*,*nouveau*",
        };
    }
};

// A short sysfs attribute, trimmed; empty when it cannot be read.
fn read_attribute(path: [*:0]const u8, buf: *[16]u8) []const u8 {
    const fd = open(path, 0); // O_RDONLY
    if (fd < 0) return "";
    defer _ = close(fd);
    const got = read(fd, buf, buf.len);
    if (got <= 0) return "";
    std.debug.assert(got <= buf.len);
    return std.mem.trim(u8, buf[0..@intCast(got)], " \n\r\t");
}

fn drm_vendor(node: u32) ?HwVendor {
    std.debug.assert(node >= RENDER_NODE_FIRST);
    std.debug.assert(node < RENDER_NODE_FIRST + RENDER_NODE_COUNT);
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(
        &path_buf,
        "/sys/class/drm/renderD{d}/device/vendor",
        .{node},
        0,
    ) catch return null;
    var buf: [16]u8 = undefined;
    const s = read_attribute(path.ptr, &buf);
    if (std.mem.eql(u8, s, "0x8086")) return .intel;
    if (std.mem.eql(u8, s, "0x1002")) return .amd;
    if (std.mem.eql(u8, s, "0x10de")) return .nvidia;
    return null;
}

// The GPU the firmware lit the display with: on a hybrid laptop the one that
// drives the panel, which the compositor presents from.
fn drm_boot_display(node: u32) bool {
    std.debug.assert(node >= RENDER_NODE_FIRST);
    std.debug.assert(node < RENDER_NODE_FIRST + RENDER_NODE_COUNT);
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(
        &path_buf,
        "/sys/class/drm/renderD{d}/device/boot_vga",
        .{node},
        0,
    ) catch return false;
    var buf: [16]u8 = undefined;
    return std.mem.eql(u8, read_attribute(path.ptr, &buf), "1");
}

// The ICD glob for the only HW vendor across the DRM render nodes, or on a box
// with two vendors the one driving the boot display. Null on an unknown or
// GPU-less box (stay unfiltered rather than pin the wrong one).
fn hw_icd_glob() ?[*:0]const u8 {
    var found: ?HwVendor = null;
    var boot: ?HwVendor = null;
    var mixed = false;
    var node: u32 = RENDER_NODE_FIRST;
    while (node < RENDER_NODE_FIRST + RENDER_NODE_COUNT) : (node += 1) {
        const v = drm_vendor(node) orelse continue;
        if (found) |f| {
            if (f != v) mixed = true;
        } else found = v;
        if (boot == null and drm_boot_display(node)) boot = v;
    }
    std.debug.assert(found != null or !mixed);
    const pick = if (mixed) boot else found;
    return if (pick) |v| v.glob() else null;
}

// Returns true when a filter was applied (so a later no-device failure is worth
// one unfiltered retry). No-op on Android (no loader env) and when the user set
// the variable themselves or asked for an offload GPU.
fn apply_icd_filter() bool {
    if (builtin.abi.isAndroid()) return false;
    if (getenv(ICD_ENV) != null) return false;
    for (OFFLOAD_ENVS) |name| {
        if (getenv(name) != null) return false;
    }
    const glob = hw_icd_glob() orelse return false;
    return setenv(ICD_ENV, glob, 1) == 0;
}

fn clear_icd_filter() void {
    _ = unsetenv(ICD_ENV);
}

pub const Renderer = struct {
    win: *anyopaque,
    // This frame's z-order cuts (see render/layers.zig), set by the paint loop.
    layer_marks: []const layers.Mark = &.{},
    instance: ?*vk.Instance = null,
    ifns: vk.InstanceFns = undefined,
    physical_device: ?*vk.PhysicalDevice = null,
    device: ?*vk.Device = null,
    dfns: vk.DeviceFns = undefined,
    queue: ?*vk.Queue = null,
    queue_family: u32 = 0,
    // Settled at device create from the GPU's features; picks every clipped pipeline's shaders.
    clip_mode: ClipMode = .clip_distance,
    surface: vk.SurfaceKHR = vk.NULL_HANDLE,

    swapchain: vk.SwapchainKHR = vk.NULL_HANDLE,
    format: u32 = vk.FORMAT_B8G8R8A8_UNORM,
    color_space: u32 = vk.COLOR_SPACE_SRGB_NONLINEAR_KHR,
    images: [MAX_SWAPCHAIN_IMAGES]vk.Image = @splat(vk.NULL_HANDLE),
    views: [MAX_SWAPCHAIN_IMAGES]vk.ImageView =
        @splat(vk.NULL_HANDLE),
    framebuffers: [MAX_SWAPCHAIN_IMAGES]vk.Framebuffer =
        @splat(vk.NULL_HANDLE),
    render_finished: [MAX_SWAPCHAIN_IMAGES]vk.Semaphore =
        @splat(vk.NULL_HANDLE),
    image_count: u32 = 0,
    extent: vk.Extent2D = .{ .width = 0, .height = 0 },
    // display/layout dims and the ndc divisor; equals extent unless a 90/270 rotation transposes the image.
    logical_extent: vk.Extent2D = .{ .width = 0, .height = 0 },
    transform: u32 = vk.SURFACE_TRANSFORM_IDENTITY_BIT_KHR,
    skipped_layouts: u8 = 0, // Android: frames not drawn in a row for a stale layout
    // Android: rebuilds that failed since the resize numbered failed_seq; past a few the
    // renderer stops trying until the next resize.
    failed_rebuilds: u8 = 0,
    failed_seq: u32 = 0,

    render_pass: vk.RenderPass = vk.NULL_HANDLE,
    cmd_pool: vk.CommandPool = vk.NULL_HANDLE,
    cmd_buf: ?*vk.CommandBuffer = null,
    image_available: vk.Semaphore = vk.NULL_HANDLE,
    in_flight: vk.Fence = vk.NULL_HANDLE,

    quad_pipeline_layout: vk.PipelineLayout = vk.NULL_HANDLE,
    quad_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    quad_dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    descriptor_pool: vk.DescriptorPool = vk.NULL_HANDLE,
    quad_dset: vk.DescriptorSet = vk.NULL_HANDLE,
    quad_buffer: vk.Buffer = vk.NULL_HANDLE,
    quad_memory: vk.DeviceMemory = vk.NULL_HANDLE,
    quad_mapped: ?[*]Quad = null,
    quad_cap: u32 = MAX_QUADS, // the quads quad_buffer holds; grows with fit_buffers

    text_pipeline_layout: vk.PipelineLayout = vk.NULL_HANDLE,
    text_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    text_dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    text_dset: vk.DescriptorSet = vk.NULL_HANDLE,
    sprite_buffer: vk.Buffer = vk.NULL_HANDLE,
    sprite_memory: vk.DeviceMemory = vk.NULL_HANDLE,
    sprite_mapped: ?[*]MonochromeSprite = null,
    sprite_cap: u32 = MAX_SPRITES, // the glyphs sprite_buffer holds; grows with fit_buffers
    sampler: vk.Sampler = vk.NULL_HANDLE,
    // The frame surfaces with planes on this device (an ImageSource's texture, a FrameSource's
    // frames), their GPU side destroyed with it before the device goes: they are app-owned and
    // outlive a renderer torn down with its surface (Android), so they read as lost then
    // instead of sampling views of a device that is gone.
    // Render thread only: the thread that draws reads and writes this table.
    frame_surfaces: SurfaceSlots = @splat(null),
    // Outside-buffer surfaces made here but not drawn yet: their planes, kept by handle (the
    // surface itself was returned by value, its address unknown until a draw hands it over),
    // so the teardown destroys them too.
    unclaimed: [UNCLAIMED_MAX]?PlaneSet = @splat(null),
    surfaces_full_warned: bool = false,
    unclaimed_full_warned: bool = false,
    generation: u64 = 0, // this renderer's, from the process-wide count
    bound_atlas_view: vk.ImageView = vk.NULL_HANDLE,
    bound_color_view: vk.ImageView = vk.NULL_HANDLE,

    color_pipe: PrimPipe = .{},
    polyline_pipe: PrimPipe = .{},
    line_pipe: PrimPipe = .{},
    ring_pipe: PrimPipe = .{},

    offscreen_pass: vk.RenderPass = vk.NULL_HANDLE,
    scene_target: Offscreen = .{},
    blur_target: Offscreen = .{},
    // The finished backdrop blur, kept across frames: a caret blink or a fade in the
    // modal layer reuses it instead of blurring the whole screen again.
    blurred_target: Offscreen = .{},
    backdrop_key: ?u64 = null,
    offscreen_idle_frames: u32 = 0,
    blit_layout: vk.PipelineLayout = vk.NULL_HANDLE,
    blit_dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    blit_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    blur_h_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    blur_v_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    scene_dset: vk.DescriptorSet = vk.NULL_HANDLE,
    aux_dset: vk.DescriptorSet = vk.NULL_HANDLE,
    blurred_dset: vk.DescriptorSet = vk.NULL_HANDLE,

    frame_pipeline_layout: vk.PipelineLayout = vk.NULL_HANDLE,
    frame_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    frame_nv12_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    frame_dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    // One set per frame slot: each set is written then bound at most once per
    // recording, so updates never touch a set the command buffer already holds.
    frame_dsets: [MAX_FRAMES]vk.DescriptorSet = @splat(vk.NULL_HANDLE),

    // Dmabuf zero-copy import: present only when the loader speaks 1.1 and
    // the device carries the external-memory + drm-modifier extensions. The
    // entry points resolve by name (a plain device has no such symbols).
    dmabuf_capable: bool = false,
    instance_11: bool = false,
    fn_create_ycbcr: ?vk.CreateSamplerYcbcrConversionFn = null,
    fn_destroy_ycbcr: ?vk.DestroySamplerYcbcrConversionFn = null,
    fn_memory_fd_props: ?vk.GetMemoryFdPropertiesFn = null,
    ycbcr_conversion: vk.SamplerYcbcrConversion = vk.NULL_HANDLE,
    ycbcr_sampler: vk.Sampler = vk.NULL_HANDLE,
    ycbcr_dsl: vk.DescriptorSetLayout = vk.NULL_HANDLE,
    ycbcr_pipeline_layout: vk.PipelineLayout = vk.NULL_HANDLE,
    ycbcr_pipeline: vk.Pipeline = vk.NULL_HANDLE,
    ycbcr_dsets: [MAX_FRAMES]vk.DescriptorSet = @splat(vk.NULL_HANDLE),
    // AHardwareBuffer zero-copy import (the Android dmabuf analogue). Its ycbcr
    // pipeline shares the fields above, but is built lazily on the first import:
    // the buffer's pixel format (often an opaque external one) is unknown until a
    // real buffer arrives, so the conversion is created from its reported props.
    ahb_capable: bool = false,
    ycbcr_ready: bool = false,
    fn_ahb_props: ?vk.GetAndroidHardwareBufferPropertiesFn = null,
    // The external format the lazy ycbcr set was built for (0 = a concrete
    // VkFormat); a later buffer that reports a different one is unsupported here.
    ahb_external_format: u64 = 0,

    // The buffer scale the current swapchain + surface state were built for.
    applied_scale: f32 = 1,

    upload_cmd: ?*vk.CommandBuffer = null,
    mem_props: vk.PhysicalDeviceMemoryProperties = undefined,
    max_image_dim: u32 = 0,
    device_ctx: DeviceContext = undefined,

    dirty: bool = true,

    pub const Error = error{
        LoaderMissing,
        SurfaceCreateFailed,
        DeviceCreateFailed,
        SwapchainCreateFailed,
        PipelineCreateFailed,
        BufferCreateFailed,
        SyncCreateFailed,
        // More renderers alive at once than LIVE_RENDERERS_MAX: this window fails to open.
        TooManyRenderers,
    };

    pub fn init(target: *anyopaque) Error!Renderer {
        // target is the backend window behind CustomShellHandle.metal_layer;
        // backend.zig knows which arm opened it.
        std.debug.assert(backend.window_in_use(target));
        // Pin the loader to the HW ICD before it scans drivers (avoids lavapipe +
        // its libLLVM). Set before vk.load()/create_instance so the loader reads it.
        const icd_filtered = apply_icd_filter();
        vk.load() catch return error.LoaderMissing;

        var self = Renderer{ .win = target };
        errdefer self.deinit();

        try self.create_instance();
        try self.create_surface();
        self.pick_device() catch |err| {
            // The pinned ICD produced no usable device (mis-probe / unusual setup);
            // drop the filter and retry with the full loader set so rendering is
            // never lost. Without a filter the failure is real and propagates.
            if (!icd_filtered) return err;
            clear_icd_filter();
            self.destroy_pre_device();
            try self.create_instance();
            try self.create_surface();
            try self.pick_device();
        };
        try self.create_device();
        // Settle the surface format before any consumer reads self.format - the
        // render pass, swapchain views, and offscreen pass must all agree.
        self.pick_surface_format();
        try self.create_render_pass();
        try self.create_swapchain();
        try self.create_commands_and_sync();
        try self.build_quad_buffer();
        try self.build_quad_pipeline();
        try self.build_text_pipeline();
        try self.build_frame_pipelines();
        const shaders = clip_mode_shaders(self.clip_mode);
        try self.build_prim_pipe(
            &self.color_pipe,
            PolychromeSprite,
            MAX_COLOR_SPRITES,
            shaders.color_vert,
            shaders.color_frag,
            true,
        );
        try self.build_prim_pipe(
            &self.polyline_pipe,
            Polyline,
            MAX_POLYLINES,
            shaders.polyline_vert,
            shaders.polyline_frag,
            false,
        );
        try self.build_prim_pipe(
            &self.line_pipe,
            LineSegment,
            MAX_LINES,
            shaders.line_vert,
            shaders.line_frag,
            false,
        );
        try self.build_prim_pipe(
            &self.ring_pipe,
            RingChart,
            MAX_RINGS,
            shaders.ring_vert,
            shaders.ring_frag,
            false,
        );
        try self.build_blit_pipelines();

        self.generation = take_generation() orelse return error.TooManyRenderers;
        backend.renderer_takeover(target);
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        const device = self.device orelse {
            self.destroy_pre_device();
            return;
        };
        _ = self.dfns.vkDeviceWaitIdle(device);
        self.lose_frame_surfaces();
        self.lose_unclaimed();
        if (self.generation != 0) drop_generation(self.generation);
        self.generation = 0;
        self.destroy_swapchain_objects();
        if (self.swapchain != vk.NULL_HANDLE)
            self.dfns.vkDestroySwapchainKHR(device, self.swapchain, null);
        if (self.quad_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.quad_pipeline, null);
        if (self.quad_pipeline_layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, self.quad_pipeline_layout, null);
        if (self.descriptor_pool != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorPool(device, self.descriptor_pool, null);
        if (self.quad_dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, self.quad_dsl, null);
        if (self.quad_buffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyBuffer(device, self.quad_buffer, null);
        if (self.quad_memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, self.quad_memory, null);
        if (self.text_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.text_pipeline, null);
        if (self.text_pipeline_layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, self.text_pipeline_layout, null);
        if (self.text_dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, self.text_dsl, null);
        self.destroy_offscreen(&self.scene_target);
        self.destroy_offscreen(&self.blur_target);
        self.destroy_offscreen(&self.blurred_target);
        if (self.offscreen_pass != vk.NULL_HANDLE)
            self.dfns.vkDestroyRenderPass(device, self.offscreen_pass, null);
        if (self.blit_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.blit_pipeline, null);
        if (self.blur_h_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.blur_h_pipeline, null);
        if (self.blur_v_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.blur_v_pipeline, null);
        if (self.blit_layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, self.blit_layout, null);
        if (self.blit_dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, self.blit_dsl, null);
        self.destroy_prim_pipe(&self.color_pipe);
        self.destroy_prim_pipe(&self.polyline_pipe);
        self.destroy_prim_pipe(&self.line_pipe);
        self.destroy_prim_pipe(&self.ring_pipe);
        if (self.frame_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.frame_pipeline, null);
        if (self.frame_nv12_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.frame_nv12_pipeline, null);
        if (self.frame_pipeline_layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, self.frame_pipeline_layout, null);
        if (self.frame_dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, self.frame_dsl, null);
        if (self.ycbcr_pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, self.ycbcr_pipeline, null);
        if (self.ycbcr_pipeline_layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, self.ycbcr_pipeline_layout, null);
        if (self.ycbcr_dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, self.ycbcr_dsl, null);
        if (self.ycbcr_sampler != vk.NULL_HANDLE)
            self.dfns.vkDestroySampler(device, self.ycbcr_sampler, null);
        if (self.ycbcr_conversion != vk.NULL_HANDLE) {
            if (self.fn_destroy_ycbcr) |destroy| destroy(device, self.ycbcr_conversion, null);
        }
        if (self.sprite_buffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyBuffer(device, self.sprite_buffer, null);
        if (self.sprite_memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, self.sprite_memory, null);
        if (self.sampler != vk.NULL_HANDLE)
            self.dfns.vkDestroySampler(device, self.sampler, null);
        if (self.image_available != vk.NULL_HANDLE)
            self.dfns.vkDestroySemaphore(device, self.image_available, null);
        if (self.in_flight != vk.NULL_HANDLE)
            self.dfns.vkDestroyFence(device, self.in_flight, null);
        if (self.cmd_pool != vk.NULL_HANDLE)
            self.dfns.vkDestroyCommandPool(device, self.cmd_pool, null);
        if (self.render_pass != vk.NULL_HANDLE)
            self.dfns.vkDestroyRenderPass(device, self.render_pass, null);
        self.dfns.vkDestroyDevice(device, null);
        self.device = null;
        self.destroy_pre_device();
    }

    fn destroy_pre_device(self: *Renderer) void {
        const instance = self.instance orelse return;
        if (self.surface != vk.NULL_HANDLE) {
            self.ifns.vkDestroySurfaceKHR(instance, self.surface, null);
            self.surface = vk.NULL_HANDLE;
        }
        self.ifns.vkDestroyInstance(instance, null);
        self.instance = null;
    }

    fn destroy_swapchain_objects(self: *Renderer) void {
        const device = self.device orelse return;
        // The blur targets are extent-sized; the next modal frame recreates them.
        self.destroy_offscreen(&self.scene_target);
        self.destroy_offscreen(&self.blur_target);
        self.destroy_offscreen(&self.blurred_target);
        std.debug.assert(self.image_count <= MAX_SWAPCHAIN_IMAGES);
        var index: u32 = 0;
        while (index < self.image_count) : (index += 1) {
            if (self.framebuffers[index] != vk.NULL_HANDLE)
                self.dfns.vkDestroyFramebuffer(device, self.framebuffers[index], null);
            if (self.views[index] != vk.NULL_HANDLE)
                self.dfns.vkDestroyImageView(device, self.views[index], null);
            if (self.render_finished[index] != vk.NULL_HANDLE)
                self.dfns.vkDestroySemaphore(device, self.render_finished[index], null);
            self.framebuffers[index] = vk.NULL_HANDLE;
            self.views[index] = vk.NULL_HANDLE;
            self.render_finished[index] = vk.NULL_HANDLE;
        }
        self.image_count = 0;
    }

    fn create_instance(self: *Renderer) Error!void {
        std.debug.assert(self.instance == null);
        const extensions = [_][*:0]const u8{ "VK_KHR_surface", backend.vk_surface_extension() };
        // 1.1 unlocks the ycbcr-conversion core the dmabuf path samples
        // through; a 1.0 loader rejects the higher apiVersion, so ask first.
        const api_version = if (vk.instance_api_version() >= vk.API_VERSION_1_1)
            vk.API_VERSION_1_1
        else
            vk.API_VERSION_1_0;
        self.instance_11 = api_version >= vk.API_VERSION_1_1;
        const app_info = vk.ApplicationInfo{
            .application_name = "zigui",
            .api_version = api_version,
        };
        const info = vk.InstanceCreateInfo{
            .application_info = &app_info,
            .enabled_extension_count = extensions.len,
            .enabled_extension_names = &extensions,
        };
        var instance: *vk.Instance = undefined;
        if (vk.global.vkCreateInstance(&info, null, &instance) != vk.SUCCESS)
            return error.DeviceCreateFailed;
        self.instance = instance;
        vk.load_instance_fns(instance, &self.ifns) catch return error.LoaderMissing;
    }

    fn create_surface(self: *Renderer) Error!void {
        std.debug.assert(self.instance != null);
        std.debug.assert(self.surface == vk.NULL_HANDLE);
        // The window-system surface is the backend's to build (wayland/xcb on
        // Linux, ANativeWindow on Android); the renderer stays backend-neutral.
        self.surface = backend.create_vk_surface(self.instance.?, self.win) orelse
            return error.SurfaceCreateFailed;
    }

    fn pick_device(self: *Renderer) Error!void {
        std.debug.assert(self.instance != null);
        var count: u32 = MAX_PHYSICAL_DEVICES;
        var devices: [MAX_PHYSICAL_DEVICES]*vk.PhysicalDevice = undefined;
        const rc = self.ifns.vkEnumeratePhysicalDevices(self.instance.?, &count, &devices);
        if (rc != vk.SUCCESS or count == 0) return error.DeviceCreateFailed;
        std.debug.assert(count <= MAX_PHYSICAL_DEVICES);
        var device_index: u32 = 0;
        while (device_index < count) : (device_index += 1) {
            const candidate = devices[device_index];
            if (self.graphics_present_family(candidate)) |family| {
                self.physical_device = candidate;
                self.queue_family = family;
                return;
            }
        }
        return error.DeviceCreateFailed;
    }

    fn graphics_present_family(self: *Renderer, device: *vk.PhysicalDevice) ?u32 {
        std.debug.assert(self.surface != vk.NULL_HANDLE);
        var count: u32 = MAX_QUEUE_FAMILIES;
        var families: [MAX_QUEUE_FAMILIES]vk.QueueFamilyProperties = undefined;
        self.ifns.vkGetPhysicalDeviceQueueFamilyProperties(device, &count, &families);
        std.debug.assert(count <= MAX_QUEUE_FAMILIES);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            if (families[index].queue_flags & vk.QUEUE_GRAPHICS_BIT == 0) continue;
            var supported: vk.Bool32 = 0;
            const rc = self.ifns.vkGetPhysicalDeviceSurfaceSupportKHR(
                device,
                index,
                self.surface,
                &supported,
            );
            if (rc == vk.SUCCESS and supported == 1) return index;
        }
        return null;
    }

    fn create_device(self: *Renderer) Error!void {
        std.debug.assert(self.physical_device != null);
        std.debug.assert(self.device == null);
        var supported: vk.PhysicalDeviceFeatures = .{};
        self.ifns.vkGetPhysicalDeviceFeatures(self.physical_device.?, &supported);
        self.clip_mode = clip_mode_supported(&supported);
        if (self.clip_mode == .fragment) {
            log_renderer(.info, "no shaderClipDistance, clipping in the fragment stage", .{});
        }
        // The dmabuf-capable device is an attempt, never a requirement: when
        // the create fails (missing extension or feature on this driver) the
        // plain device serves everything except zero-copy import.
        if (self.instance_11 and self.ycbcr_feature_present()) {
            if (self.try_create_device(true) == vk.SUCCESS) {
                if (builtin.abi.isAndroid()) {
                    self.ahb_capable = self.resolve_ahb_fns();
                } else {
                    self.dmabuf_capable = self.resolve_dmabuf_fns();
                }
                return self.finish_device_setup();
            }
        }
        const rc = self.try_create_device(false);
        if (rc != vk.SUCCESS) {
            log_renderer(.err, "vkCreateDevice failed: VkResult {d}", .{rc});
            return error.DeviceCreateFailed;
        }
        return self.finish_device_setup();
    }

    // samplerYcbcrConversion is a feature bit, not an extension: it must be
    // queried through features2 and explicitly enabled at device create.
    fn ycbcr_feature_present(self: *Renderer) bool {
        const instance = self.instance orelse return false;
        const proc = vk.get_instance_proc_addr(instance, "vkGetPhysicalDeviceFeatures2") orelse
            return false;
        const get_features2: vk.GetPhysicalDeviceFeatures2Fn = @ptrCast(proc);
        var ycbcr = vk.PhysicalDeviceSamplerYcbcrConversionFeatures{};
        var features2 = vk.PhysicalDeviceFeatures2{ .p_next = &ycbcr };
        get_features2(self.physical_device.?, &features2);
        return ycbcr.sampler_ycbcr_conversion == 1;
    }

    fn try_create_device(self: *Renderer, with_dmabuf: bool) vk.Result {
        std.debug.assert(self.device == null);
        const priorities = [_]f32{1.0};
        const queue_info = vk.DeviceQueueCreateInfo{
            .queue_family_index = self.queue_family,
            .queue_priorities = &priorities,
        };
        const plain_exts = [_][*:0]const u8{"VK_KHR_swapchain"};
        // The zero-copy extension set differs per platform: Android imports an
        // AHardwareBuffer, Linux a dmabuf fd. Both ride the same ycbcr sampler.
        const external_exts = if (builtin.abi.isAndroid()) [_][*:0]const u8{
            "VK_KHR_swapchain",
            "VK_ANDROID_external_memory_android_hardware_buffer",
            "VK_EXT_queue_family_foreign",
            "VK_KHR_external_memory",
            "VK_KHR_sampler_ycbcr_conversion",
        } else [_][*:0]const u8{
            "VK_KHR_swapchain",
            "VK_KHR_external_memory_fd",
            "VK_EXT_external_memory_dma_buf",
            "VK_EXT_image_drm_format_modifier",
            "VK_EXT_queue_family_foreign",
        };
        const features = clip_mode_features(self.clip_mode);
        var ycbcr = vk.PhysicalDeviceSamplerYcbcrConversionFeatures{
            .sampler_ycbcr_conversion = 1,
        };
        const ext_names: [*]const [*:0]const u8 = if (with_dmabuf) &external_exts else &plain_exts;
        const ext_count: u32 = if (with_dmabuf) external_exts.len else plain_exts.len;
        const info = vk.DeviceCreateInfo{
            .p_next = if (with_dmabuf) @as(?*const anyopaque, &ycbcr) else null,
            .queue_create_infos = @ptrCast(&queue_info),
            .enabled_extension_count = ext_count,
            .enabled_extension_names = ext_names,
            .enabled_features = &features,
        };
        var device: *vk.Device = undefined;
        const rc = self.ifns.vkCreateDevice(self.physical_device.?, &info, null, &device);
        if (rc != vk.SUCCESS) return rc;
        self.device = device;
        return rc;
    }

    fn resolve_dmabuf_fns(self: *Renderer) bool {
        const device = self.device.?;
        const gdpa = self.ifns.vkGetDeviceProcAddr;
        const create = gdpa(device, "vkCreateSamplerYcbcrConversion") orelse return false;
        const destroy = gdpa(device, "vkDestroySamplerYcbcrConversion") orelse return false;
        const fd_props = gdpa(device, "vkGetMemoryFdPropertiesKHR") orelse return false;
        self.fn_create_ycbcr = @ptrCast(create);
        self.fn_destroy_ycbcr = @ptrCast(destroy);
        self.fn_memory_fd_props = @ptrCast(fd_props);
        return true;
    }

    fn resolve_ahb_fns(self: *Renderer) bool {
        const device = self.device.?;
        const gdpa = self.ifns.vkGetDeviceProcAddr;
        const create = gdpa(device, "vkCreateSamplerYcbcrConversion") orelse return false;
        const destroy = gdpa(device, "vkDestroySamplerYcbcrConversion") orelse return false;
        const ahb = gdpa(device, "vkGetAndroidHardwareBufferPropertiesANDROID") orelse return false;
        self.fn_create_ycbcr = @ptrCast(create);
        self.fn_destroy_ycbcr = @ptrCast(destroy);
        self.fn_ahb_props = @ptrCast(ahb);
        return true;
    }

    fn finish_device_setup(self: *Renderer) Error!void {
        const device = self.device.?;
        vk.load_device_fns(device, self.ifns.vkGetDeviceProcAddr, &self.dfns) catch
            return error.LoaderMissing;
        var queue: *vk.Queue = undefined;
        self.dfns.vkGetDeviceQueue(device, self.queue_family, 0, &queue);
        self.queue = queue;
        self.ifns.vkGetPhysicalDeviceMemoryProperties(self.physical_device.?, &self.mem_props);
        var props: vk.PhysicalDeviceProperties = .{};
        self.ifns.vkGetPhysicalDeviceProperties(self.physical_device.?, &props);
        self.max_image_dim = props.max_image_dimension_2d;
    }

    fn create_render_pass(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        std.debug.assert(self.render_pass == vk.NULL_HANDLE);
        const attachment = vk.AttachmentDescription{
            .format = self.format,
            .load_op = vk.ATTACHMENT_LOAD_OP_CLEAR,
            .store_op = vk.ATTACHMENT_STORE_OP_STORE,
            .initial_layout = vk.IMAGE_LAYOUT_UNDEFINED,
            .final_layout = vk.IMAGE_LAYOUT_PRESENT_SRC_KHR,
        };
        const color_ref = vk.AttachmentReference{};
        const subpass = vk.SubpassDescription{ .color_attachments = @ptrCast(&color_ref) };
        const dependency = vk.SubpassDependency{};
        const info = vk.RenderPassCreateInfo{
            .attachments = @ptrCast(&attachment),
            .subpasses = @ptrCast(&subpass),
            .dependencies = @ptrCast(&dependency),
        };
        const rc = self.dfns.vkCreateRenderPass(self.device.?, &info, null, &self.render_pass);
        if (rc != vk.SUCCESS) return error.SwapchainCreateFailed;
    }

    fn pixel_extent(self: *const Renderer) vk.Extent2D {
        const px = backend.window_size_px(self.win);
        return .{ .width = px[0], .height = px[1] };
    }

    // Desktop outputs report an integer scale, Android a fractional density (dp).
    fn scale_f32(v: anytype) f32 {
        return switch (@typeInfo(@TypeOf(v))) {
            .int, .comptime_int => @floatFromInt(v),
            else => v,
        };
    }

    fn is_rotated(t: u32) bool {
        return (t & (vk.SURFACE_TRANSFORM_ROTATE_90_BIT_KHR |
            vk.SURFACE_TRANSFORM_ROTATE_270_BIT_KHR)) != 0;
    }

    // (cos, sin) of the transform's own angle, applied about +Z to bring content upright.
    fn scene_rot(t: u32) [2]f32 {
        return switch (t) {
            vk.SURFACE_TRANSFORM_ROTATE_90_BIT_KHR => .{ 0, 1 },
            vk.SURFACE_TRANSFORM_ROTATE_180_BIT_KHR => .{ -1, 0 },
            vk.SURFACE_TRANSFORM_ROTATE_270_BIT_KHR => .{ 0, -1 },
            else => .{ 1, 0 },
        };
    }

    // After a fold/unfold resize the emulator's caps still report the old surface size while
    // the window already has the new one, and a swapchain at the stale size gets squeezed into
    // the window. Android accepts any extent within min..max (the compositor scales), so build
    // at the window's real size. A swap of width and height under a 90 or 270 transform is the
    // pre-rotation the caps report, so they are right then. Under no turn it is a window that
    // turned without them: a foldable's outer screen keeps reporting the old size and no
    // transform, and building at it leaves the frame squeezed into the turned window.
    fn android_extent(caps: vk.SurfaceCapabilitiesKHR, px: [2]u32) vk.Extent2D {
        const c = caps.current_extent;
        if (px[0] == c.width and px[1] == c.height) return c;
        const turned = px[0] == c.height and px[1] == c.width;
        if (turned and is_rotated(caps.current_transform)) return c;
        if (px[0] < caps.min_image_extent.width or px[0] > caps.max_image_extent.width) return c;
        if (px[1] < caps.min_image_extent.height or px[1] > caps.max_image_extent.height) return c;
        return .{ .width = px[0], .height = px[1] };
    }

    // Android: the swapchain follows the surface caps, never the ANativeWindow's own size (a
    // rotated swapchain transposes it). After a resize the caps are read again at once and
    // for a few frames more, since some drivers report a turn late and present does not
    // always say the swapchain went stale. A frame laid out at another size than the
    // swapchain's is not drawn: the layout runs again first, so a turn never shows the old
    // layout squeezed into the new window. True: skip this frame.
    fn follow_android_window(self: *Renderer) bool {
        const unknown = backend.extent_unknown(self.win);
        const settling = backend.take_settle(self.win);
        if (unknown or settling) {
            var caps: vk.SurfaceCapabilitiesKHR = undefined;
            const rc = self.ifns.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(
                self.physical_device.?,
                self.surface,
                &caps,
            );
            // Unread caps rebuild anyway when the extent is unknown: nothing else would.
            const ce = if (rc == vk.SUCCESS) self.surface_extent(caps) else self.logical_extent;
            const t = if (rc == vk.SUCCESS) caps.current_transform else self.transform;
            const stale = rc != vk.SUCCESS and unknown;
            const seq = backend.resize_seq(self.win);
            if (seq != self.failed_seq) self.failed_rebuilds = 0;
            const given_up = self.failed_rebuilds >= REBUILD_TRIES;
            const moved = swapchain_moved(self.logical_extent, self.transform, ce, t);
            if (!given_up and (stale or moved)) {
                self.recreate_swapchain() catch {
                    self.failed_rebuilds += 1;
                    self.failed_seq = seq;
                    backend.request_relayout(self.win); // try again next frame
                    return true;
                };
                self.failed_rebuilds = 0;
                self.dirty = true;
            } else if (unknown) {
                // The bars moved, the surface did not: the same extent goes back to layout. A
                // window whose own size does not fit the swapchain has turned and the caps
                // have not caught up: they are read again next frame instead.
                const raw = backend.raw_window_px(self.win);
                const fits = window_fits(raw, self.logical_extent, self.transform);
                if (fits or !settling)
                    backend.publish_logical_extent(self.win, self.logical_extent);
            }
        }
        const laid = backend.laid_out_px(self.win);
        if (!skip_stale_layout(laid, self.logical_extent, &self.skipped_layouts)) return false;
        backend.request_relayout(self.win);
        return true;
    }

    const SKIPS_MAX: u8 = 4;
    const REBUILD_TRIES: u8 = 8;

    // Whether a window `raw` pixels in its own terms matches a swapchain at `logical` with
    // transform `t` (a turned one may report its size either way round).
    fn window_fits(raw: [2]u32, logical: vk.Extent2D, t: u32) bool {
        if (raw[0] == logical.width and raw[1] == logical.height) return true;
        return is_rotated(t) and raw[0] == logical.height and raw[1] == logical.width;
    }

    // Whether caps reporting `ce` and `t` call for a new swapchain over one built at `built`.
    fn swapchain_moved(built: vk.Extent2D, built_t: u32, ce: vk.Extent2D, t: u32) bool {
        return ce.width != built.width or ce.height != built.height or t != built_t;
    }

    // Whether a frame laid out at `laid` pixels must wait for a layout at the swapchain's
    // `logical` size: a few frames in a row at most (`skipped` counts them; an emulated turn's
    // caps come three frames late), so a frame always comes.
    fn skip_stale_layout(laid: [2]u32, logical: vk.Extent2D, skipped: *u8) bool {
        const same = laid[0] == logical.width and laid[1] == logical.height;
        if (same or skipped.* >= SKIPS_MAX) {
            skipped.* = 0;
            return false;
        }
        skipped.* += 1;
        return true;
    }

    fn surface_extent(self: *Renderer, caps: vk.SurfaceCapabilitiesKHR) vk.Extent2D {
        // 0xFFFFFFFF means the surface size is whatever the client picks; the
        // shell's configured size (scaled to buffer pixels) is the truth.
        if (caps.current_extent.width != 0xFFFFFFFF) {
            if (comptime builtin.abi.isAndroid())
                return android_extent(caps, backend.raw_window_px(self.win));
            return caps.current_extent;
        }
        const want = self.pixel_extent();
        return .{
            .width = std.math.clamp(
                want.width,
                caps.min_image_extent.width,
                caps.max_image_extent.width,
            ),
            .height = std.math.clamp(
                want.height,
                caps.min_image_extent.height,
                caps.max_image_extent.height,
            ),
        };
    }

    // Honor the surface's preferred format/colorspace (its first entry): weston
    // leads with BGRA, the Android emulator with RGBA, and presenting through
    // the wrong channel order swaps red and blue. UNDEFINED means "any", so the
    // BGRA default stands.
    fn pick_surface_format(self: *Renderer) void {
        std.debug.assert(self.physical_device != null);
        std.debug.assert(self.surface != vk.NULL_HANDLE);
        var count: u32 = 0;
        _ = self.ifns.vkGetPhysicalDeviceSurfaceFormatsKHR(
            self.physical_device.?,
            self.surface,
            &count,
            null,
        );
        if (count == 0) return;
        var formats: [32]vk.SurfaceFormatKHR = undefined;
        if (count > formats.len) count = formats.len;
        const rc = self.ifns.vkGetPhysicalDeviceSurfaceFormatsKHR(
            self.physical_device.?,
            self.surface,
            &count,
            &formats,
        );
        if (rc != vk.SUCCESS or count == 0) return;
        if (formats[0].format == vk.FORMAT_UNDEFINED) return;
        self.format = formats[0].format;
        self.color_space = formats[0].color_space;

        // The UI shaders output already-sRGB colors, so an _SRGB swapchain would
        // gamma-encode them a second time and everything renders too bright. Pick
        // the _UNORM twin of the surface's preferred channel order instead.
        const format_b8g8r8a8_srgb: u32 = 50;
        const format_r8g8b8a8_srgb: u32 = 43;
        const want: u32 = switch (self.format) {
            format_b8g8r8a8_srgb, vk.FORMAT_B8G8R8A8_UNORM => vk.FORMAT_B8G8R8A8_UNORM,
            format_r8g8b8a8_srgb, vk.FORMAT_R8G8B8A8_UNORM => vk.FORMAT_R8G8B8A8_UNORM,
            else => return,
        };
        if (want == self.format) return;
        for (formats[0..count]) |f| {
            if (f.format == want) {
                self.format = want;
                return;
            }
        }
    }

    // The window is opaque, so OPAQUE where the surface offers it. An Android surface may offer
    // only INHERIT (the window's own alpha setting); failing both, the first mode it does offer.
    fn composite_alpha(supported: u32) u32 {
        std.debug.assert(supported != 0); // the spec guarantees at least one mode
        const opaque_bit = vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
        const inherit_bit = vk.COMPOSITE_ALPHA_INHERIT_BIT_KHR;
        if (supported & opaque_bit != 0) return opaque_bit;
        if (supported & inherit_bit != 0) return inherit_bit;
        const first = supported & (~supported +% 1); // the lowest set bit
        std.debug.assert(first != 0);
        std.debug.assert(supported & first != 0);
        return first;
    }

    fn create_swapchain(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        std.debug.assert(self.surface != vk.NULL_HANDLE);
        var caps: vk.SurfaceCapabilitiesKHR = undefined;
        const caps_rc = self.ifns.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(
            self.physical_device.?,
            self.surface,
            &caps,
        );
        if (caps_rc != vk.SUCCESS) return error.SwapchainCreateFailed;
        self.transform = caps.current_transform;
        const ce = self.surface_extent(caps);
        self.logical_extent = ce;
        // scanout is the native panel; a 90/270 rotation transposes it while layout stays logical.
        self.extent = if (is_rotated(self.transform))
            .{ .width = ce.height, .height = ce.width }
        else
            ce;
        backend.publish_logical_extent(self.win, self.logical_extent);

        var image_count: u32 = caps.min_image_count + 1;
        if (caps.max_image_count > 0 and image_count > caps.max_image_count)
            image_count = caps.max_image_count;
        const old = self.swapchain;
        const info = vk.SwapchainCreateInfoKHR{
            .surface = self.surface,
            .min_image_count = image_count,
            .image_format = self.format,
            .image_color_space = self.color_space,
            .image_extent = self.extent,
            .pre_transform = caps.current_transform,
            .composite_alpha = composite_alpha(caps.supported_composite_alpha),
            .old_swapchain = old,
        };
        var swapchain: vk.SwapchainKHR = vk.NULL_HANDLE;
        if (self.dfns.vkCreateSwapchainKHR(self.device.?, &info, null, &swapchain) != vk.SUCCESS)
            return error.SwapchainCreateFailed;
        if (old != vk.NULL_HANDLE) self.dfns.vkDestroySwapchainKHR(self.device.?, old, null);
        self.swapchain = swapchain;
        try self.create_swapchain_objects();
    }

    fn create_swapchain_objects(self: *Renderer) Error!void {
        std.debug.assert(self.swapchain != vk.NULL_HANDLE);
        std.debug.assert(self.image_count == 0);
        var count: u32 = MAX_SWAPCHAIN_IMAGES;
        const rc = self.dfns.vkGetSwapchainImagesKHR(
            self.device.?,
            self.swapchain,
            &count,
            &self.images,
        );
        if (rc != vk.SUCCESS or count == 0) return error.SwapchainCreateFailed;
        std.debug.assert(count <= MAX_SWAPCHAIN_IMAGES);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const view_info = vk.ImageViewCreateInfo{
                .image = self.images[index],
                .format = self.format,
            };
            var ok = self.dfns.vkCreateImageView(
                self.device.?,
                &view_info,
                null,
                &self.views[index],
            );
            if (ok != vk.SUCCESS) return error.SwapchainCreateFailed;
            const fb_info = vk.FramebufferCreateInfo{
                .render_pass = self.render_pass,
                .attachments = @ptrCast(&self.views[index]),
                .width = self.extent.width,
                .height = self.extent.height,
            };
            ok = self.dfns.vkCreateFramebuffer(
                self.device.?,
                &fb_info,
                null,
                &self.framebuffers[index],
            );
            if (ok != vk.SUCCESS) return error.SwapchainCreateFailed;
            const sem_info = vk.SemaphoreCreateInfo{};
            ok = self.dfns.vkCreateSemaphore(
                self.device.?,
                &sem_info,
                null,
                &self.render_finished[index],
            );
            if (ok != vk.SUCCESS) return error.SwapchainCreateFailed;
            self.image_count = index + 1;
        }
    }

    fn recreate_swapchain(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        _ = self.dfns.vkDeviceWaitIdle(self.device.?);
        const kept = .{ self.extent, self.logical_extent, self.transform };
        const old = self.swapchain;
        self.destroy_swapchain_objects();
        self.create_swapchain() catch |err| {
            // A build that failed before replacing the old swapchain still retired it (it was
            // the old_swapchain): its images come back for this frame's bookkeeping, and the
            // next acquire, out of date, goes back to a rebuild.
            if (old != vk.NULL_HANDLE and self.swapchain == old) {
                self.extent = kept[0];
                self.logical_extent = kept[1];
                self.transform = kept[2];
                backend.publish_logical_extent(self.win, self.logical_extent);
                self.create_swapchain_objects() catch {};
            }
            return err;
        };
    }

    // After a failed submit the fence is reset but never signals, and image_available was
    // signaled by the acquire but never waited on. Reusing either would hang the next frame
    // or break the next acquire, so swap in fresh ones (the fence starts signaled).
    fn reset_frame_sync(self: *Renderer) void {
        std.debug.assert(self.in_flight != vk.NULL_HANDLE);
        std.debug.assert(self.image_available != vk.NULL_HANDLE);
        // The dropped submission may have held the only write of the cached blur.
        self.backdrop_key = null;
        const device = self.device orelse return;
        _ = self.dfns.vkDeviceWaitIdle(device);
        var sem: vk.Semaphore = vk.NULL_HANDLE;
        var fence: vk.Fence = vk.NULL_HANDLE;
        const sem_info = vk.SemaphoreCreateInfo{};
        if (self.dfns.vkCreateSemaphore(device, &sem_info, null, &sem) != vk.SUCCESS) return;
        const fence_info = vk.FenceCreateInfo{};
        if (self.dfns.vkCreateFence(device, &fence_info, null, &fence) != vk.SUCCESS) {
            self.dfns.vkDestroySemaphore(device, sem, null);
            return;
        }
        self.dfns.vkDestroySemaphore(device, self.image_available, null);
        self.dfns.vkDestroyFence(device, self.in_flight, null);
        self.image_available = sem;
        self.in_flight = fence;
        self.dirty = true;
    }

    fn create_commands_and_sync(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        const pool_info = vk.CommandPoolCreateInfo{ .queue_family_index = self.queue_family };
        if (self.dfns.vkCreateCommandPool(self.device.?, &pool_info, null, &self.cmd_pool) !=
            vk.SUCCESS) return error.SyncCreateFailed;
        const alloc_info = vk.CommandBufferAllocateInfo{
            .command_pool = self.cmd_pool,
            .command_buffer_count = 2,
        };
        var cmd_bufs: [2]*vk.CommandBuffer = undefined;
        if (self.dfns.vkAllocateCommandBuffers(self.device.?, &alloc_info, &cmd_bufs) !=
            vk.SUCCESS) return error.SyncCreateFailed;
        self.cmd_buf = cmd_bufs[0];
        self.upload_cmd = cmd_bufs[1];
        const sem_info = vk.SemaphoreCreateInfo{};
        if (self.dfns.vkCreateSemaphore(self.device.?, &sem_info, null, &self.image_available) !=
            vk.SUCCESS) return error.SyncCreateFailed;
        const fence_info = vk.FenceCreateInfo{};
        if (self.dfns.vkCreateFence(self.device.?, &fence_info, null, &self.in_flight) !=
            vk.SUCCESS) return error.SyncCreateFailed;
    }

    fn find_memory_type(self: *Renderer, type_bits: u32, wanted: u32) ?u32 {
        std.debug.assert(self.mem_props.memory_type_count <= 32);
        var index: u32 = 0;
        while (index < self.mem_props.memory_type_count) : (index += 1) {
            const bit = @as(u32, 1) << @intCast(index);
            if (type_bits & bit == 0) continue;
            if (self.mem_props.memory_types[index].property_flags & wanted == wanted)
                return index;
        }
        return null;
    }

    // One persistently mapped host-visible buffer of quad_cap quads, written in
    // place each frame.
    fn build_quad_buffer(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        std.debug.assert(self.quad_buffer == vk.NULL_HANDLE);
        const size: vk.DeviceSize = @sizeOf(Quad) * @as(vk.DeviceSize, self.quad_cap);
        const info = vk.BufferCreateInfo{
            .size = size,
            .usage = vk.BUFFER_USAGE_STORAGE_BUFFER_BIT,
        };
        if (self.dfns.vkCreateBuffer(self.device.?, &info, null, &self.quad_buffer) != vk.SUCCESS)
            return error.BufferCreateFailed;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetBufferMemoryRequirements(self.device.?, self.quad_buffer, &requirements);
        const wanted = vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const type_index = self.find_memory_type(requirements.memory_type_bits, wanted) orelse
            return error.BufferCreateFailed;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(self.device.?, &alloc, null, &self.quad_memory) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        if (self.dfns.vkBindBufferMemory(self.device.?, self.quad_buffer, self.quad_memory, 0) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        var mapped: *anyopaque = undefined;
        if (self.dfns.vkMapMemory(self.device.?, self.quad_memory, 0, size, 0, &mapped) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        self.quad_mapped = @ptrCast(@alignCast(mapped));
    }

    fn make_shader_module(self: *Renderer, code: []const u8) Error!vk.ShaderModule {
        std.debug.assert(code.len % 4 == 0);
        std.debug.assert(code.len > 0);
        const info = vk.ShaderModuleCreateInfo{
            .code_size = code.len,
            .code = @ptrCast(@alignCast(code.ptr)),
        };
        var module: vk.ShaderModule = vk.NULL_HANDLE;
        if (self.dfns.vkCreateShaderModule(self.device.?, &info, null, &module) != vk.SUCCESS)
            return error.PipelineCreateFailed;
        return module;
    }

    fn build_quad_descriptors(self: *Renderer) Error!void {
        std.debug.assert(self.quad_buffer != vk.NULL_HANDLE);
        std.debug.assert(self.descriptor_pool == vk.NULL_HANDLE);
        const binding = vk.DescriptorSetLayoutBinding{
            .binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = 1,
            .bindings = @ptrCast(&binding),
        };
        if (self.dfns.vkCreateDescriptorSetLayout(self.device.?, &dsl_info, null, &self.quad_dsl) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        // Storage buffers: quad + text + the four PrimPipe classes. Samplers:
        // the mono and color atlases, the three blur sources, two (luma + chroma)
        // per frame set, plus the ycbcr (dmabuf) frame sets. The ycbcr binding is
        // an immutable-sampler combined-image-sampler over a multi-planar (NV12)
        // format, so on strict drivers it draws combinedImageSamplerDescriptorCount
        // samplers - up to one per plane (2 for NV12) - not one; budget two per
        // ycbcr set so the dmabuf path allocates on NVIDIA, not just Mesa (which
        // reports one). Sets count one each; the surplus is headroom.
        const pool_sizes = [_]vk.DescriptorPoolSize{
            .{ .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptor_count = 6 },
            .{
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .descriptor_count = 5 + 4 * MAX_FRAMES,
            },
        };
        const pool_info = vk.DescriptorPoolCreateInfo{
            .max_sets = 8 + 4 * MAX_FRAMES,
            .pool_size_count = pool_sizes.len,
            .pool_sizes = &pool_sizes,
        };
        const pool_rc = self.dfns.vkCreateDescriptorPool(
            self.device.?,
            &pool_info,
            null,
            &self.descriptor_pool,
        );
        if (pool_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .set_layouts = @ptrCast(&self.quad_dsl),
        };
        const set_rc = self.dfns.vkAllocateDescriptorSets(
            self.device.?,
            &set_info,
            @ptrCast(&self.quad_dset),
        );
        if (set_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        const range = @sizeOf(Quad) * @as(vk.DeviceSize, self.quad_cap);
        self.write_buffer_descriptor(self.quad_dset, self.quad_buffer, range);
    }

    // Points binding 0 of `set` (the instance storage buffer) at `buffer`.
    fn write_buffer_descriptor(
        self: *Renderer,
        set: vk.DescriptorSet,
        buffer: vk.Buffer,
        range: vk.DeviceSize,
    ) void {
        std.debug.assert(buffer != vk.NULL_HANDLE);
        std.debug.assert(range > 0);
        const buffer_info = vk.DescriptorBufferInfo{ .buffer = buffer, .range = range };
        const write = vk.WriteDescriptorSet{
            .dst_set = set,
            .dst_binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .buffer_info = @ptrCast(&buffer_info),
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, 1, @ptrCast(&write), 0, null);
    }

    fn build_quad_pipeline(self: *Renderer) Error!void {
        std.debug.assert(self.render_pass != vk.NULL_HANDLE);
        std.debug.assert(self.quad_pipeline == vk.NULL_HANDLE);
        try self.build_quad_descriptors();

        const shaders = clip_mode_shaders(self.clip_mode);
        const vert = try self.make_shader_module(shaders.quad_vert);
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        const frag = try self.make_shader_module(shaders.quad_frag);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag, null);

        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            .size = 16, // vec2 viewport_size + vec2 rot
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&self.quad_dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        const layout_rc = self.dfns.vkCreatePipelineLayout(
            self.device.?,
            &layout_info,
            null,
            &self.quad_pipeline_layout,
        );
        if (layout_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        self.quad_pipeline = try self.make_pipeline(vert, frag, self.quad_pipeline_layout);
    }

    fn build_sprite_buffer(self: *Renderer) Error!void {
        std.debug.assert(self.device != null);
        std.debug.assert(self.sprite_buffer == vk.NULL_HANDLE);
        const size: vk.DeviceSize = @sizeOf(MonochromeSprite) * @as(vk.DeviceSize, self.sprite_cap);
        const info = vk.BufferCreateInfo{
            .size = size,
            .usage = vk.BUFFER_USAGE_STORAGE_BUFFER_BIT,
        };
        if (self.dfns.vkCreateBuffer(self.device.?, &info, null, &self.sprite_buffer) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetBufferMemoryRequirements(self.device.?, self.sprite_buffer, &requirements);
        const wanted = vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const type_index = self.find_memory_type(requirements.memory_type_bits, wanted) orelse
            return error.BufferCreateFailed;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(self.device.?, &alloc, null, &self.sprite_memory) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        if (self.dfns.vkBindBufferMemory(
            self.device.?,
            self.sprite_buffer,
            self.sprite_memory,
            0,
        ) != vk.SUCCESS) return error.BufferCreateFailed;
        var mapped: *anyopaque = undefined;
        if (self.dfns.vkMapMemory(self.device.?, self.sprite_memory, 0, size, 0, &mapped) !=
            vk.SUCCESS) return error.BufferCreateFailed;
        self.sprite_mapped = @ptrCast(@alignCast(mapped));
    }

    fn build_text_descriptors(self: *Renderer) Error!void {
        std.debug.assert(self.sprite_buffer != vk.NULL_HANDLE);
        std.debug.assert(self.descriptor_pool != vk.NULL_HANDLE);
        const bindings = [_]vk.DescriptorSetLayoutBinding{
            .{
                .binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER,
                .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            },
            .{
                .binding = 1,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            },
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = bindings.len,
            .bindings = &bindings,
        };
        if (self.dfns.vkCreateDescriptorSetLayout(self.device.?, &dsl_info, null, &self.text_dsl) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .set_layouts = @ptrCast(&self.text_dsl),
        };
        const set_rc = self.dfns.vkAllocateDescriptorSets(
            self.device.?,
            &set_info,
            @ptrCast(&self.text_dset),
        );
        if (set_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        const range = @sizeOf(MonochromeSprite) * @as(vk.DeviceSize, self.sprite_cap);
        self.write_buffer_descriptor(self.text_dset, self.sprite_buffer, range);
    }

    fn build_text_pipeline(self: *Renderer) Error!void {
        std.debug.assert(self.render_pass != vk.NULL_HANDLE);
        std.debug.assert(self.text_pipeline == vk.NULL_HANDLE);
        try self.build_sprite_buffer();
        try self.build_text_descriptors();

        const sampler_info = vk.SamplerCreateInfo{};
        if (self.dfns.vkCreateSampler(self.device.?, &sampler_info, null, &self.sampler) !=
            vk.SUCCESS) return error.PipelineCreateFailed;

        const shaders = clip_mode_shaders(self.clip_mode);
        const vert = try self.make_shader_module(shaders.text_vert);
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        const frag = try self.make_shader_module(shaders.text_frag);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag, null);

        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            .size = 16, // vec2 viewport_size + vec2 rot
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&self.text_dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        const layout_rc = self.dfns.vkCreatePipelineLayout(
            self.device.?,
            &layout_info,
            null,
            &self.text_pipeline_layout,
        );
        if (layout_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        self.text_pipeline = try self.make_pipeline(vert, frag, self.text_pipeline_layout);
    }

    fn build_frame_descriptors(self: *Renderer) Error!void {
        std.debug.assert(self.descriptor_pool != vk.NULL_HANDLE);
        std.debug.assert(self.frame_dsl == vk.NULL_HANDLE);
        const bindings = [_]vk.DescriptorSetLayoutBinding{
            .{
                .binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            },
            .{
                .binding = 1,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            },
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = bindings.len,
            .bindings = &bindings,
        };
        const dsl_rc = self.dfns.vkCreateDescriptorSetLayout(
            self.device.?,
            &dsl_info,
            null,
            &self.frame_dsl,
        );
        if (dsl_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        const layouts: [MAX_FRAMES]vk.DescriptorSetLayout = @splat(self.frame_dsl);
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .descriptor_set_count = MAX_FRAMES,
            .set_layouts = &layouts,
        };
        const set_rc = self.dfns.vkAllocateDescriptorSets(
            self.device.?,
            &set_info,
            &self.frame_dsets,
        );
        if (set_rc != vk.SUCCESS) return error.PipelineCreateFailed;
    }

    fn build_frame_pipelines(self: *Renderer) Error!void {
        std.debug.assert(self.render_pass != vk.NULL_HANDLE);
        std.debug.assert(self.frame_pipeline == vk.NULL_HANDLE);
        try self.build_frame_descriptors();

        const shaders = clip_mode_shaders(self.clip_mode);
        const vert = try self.make_shader_module(shaders.frame_vert);
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        const frag_rgba = try self.make_shader_module(shaders.frame_rgba_frag);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag_rgba, null);
        const frag_nv12 = try self.make_shader_module(shaders.frame_nv12_frag);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag_nv12, null);

        // One range over the whole 112-byte block: the vertex stage reads the
        // geometry half, the fragment stage the opacity + CSC half.
        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT | vk.SHADER_STAGE_FRAGMENT_BIT,
            .size = @sizeOf(FramePush),
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&self.frame_dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        const layout_rc = self.dfns.vkCreatePipelineLayout(
            self.device.?,
            &layout_info,
            null,
            &self.frame_pipeline_layout,
        );
        if (layout_rc != vk.SUCCESS) return error.PipelineCreateFailed;
        self.frame_pipeline = try self.make_pipeline(vert, frag_rgba, self.frame_pipeline_layout);
        self.frame_nv12_pipeline = try self.make_pipeline(
            vert,
            frag_nv12,
            self.frame_pipeline_layout,
        );
        if (self.dmabuf_capable) {
            const conv_info = vk.SamplerYcbcrConversionCreateInfo{};
            try self.build_ycbcr_pipeline(vert, &conv_info);
        }
    }

    // The dmabuf pipeline differs from the staging pair in one structural
    // way: ycbcr conversion lives in an immutable sampler baked into the
    // descriptor layout (the spec forbids a mutable one), so it needs its
    // own DSL, layout, and descriptor sets - the push block stays shared.
    fn build_ycbcr_pipeline(
        self: *Renderer,
        vert: vk.ShaderModule,
        conv_info: *const vk.SamplerYcbcrConversionCreateInfo,
    ) Error!void {
        std.debug.assert(self.dmabuf_capable or self.ahb_capable);
        std.debug.assert(self.ycbcr_pipeline == vk.NULL_HANDLE);
        const device = self.device.?;
        const create_conversion = self.fn_create_ycbcr.?;
        if (create_conversion(device, conv_info, null, &self.ycbcr_conversion) != vk.SUCCESS)
            return error.PipelineCreateFailed;
        const conv_chain = vk.SamplerYcbcrConversionInfo{ .conversion = self.ycbcr_conversion };
        const sampler_info = vk.SamplerCreateInfo{ .p_next = &conv_chain };
        if (self.dfns.vkCreateSampler(device, &sampler_info, null, &self.ycbcr_sampler) !=
            vk.SUCCESS) return error.PipelineCreateFailed;

        const binding = vk.DescriptorSetLayoutBinding{
            .binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            .immutable_samplers = @ptrCast(&self.ycbcr_sampler),
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = 1,
            .bindings = @ptrCast(&binding),
        };
        if (self.dfns.vkCreateDescriptorSetLayout(device, &dsl_info, null, &self.ycbcr_dsl) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        const layouts: [MAX_FRAMES]vk.DescriptorSetLayout = @splat(self.ycbcr_dsl);
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .descriptor_set_count = MAX_FRAMES,
            .set_layouts = &layouts,
        };
        if (self.dfns.vkAllocateDescriptorSets(device, &set_info, &self.ycbcr_dsets) !=
            vk.SUCCESS) return error.PipelineCreateFailed;

        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT | vk.SHADER_STAGE_FRAGMENT_BIT,
            .size = @sizeOf(FramePush),
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&self.ycbcr_dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        if (self.dfns.vkCreatePipelineLayout(
            device,
            &layout_info,
            null,
            &self.ycbcr_pipeline_layout,
        ) != vk.SUCCESS) return error.PipelineCreateFailed;
        const frag_code = clip_mode_shaders(self.clip_mode).frame_ycbcr_frag;
        const frag = try self.make_shader_module(frag_code);
        defer self.dfns.vkDestroyShaderModule(device, frag, null);
        self.ycbcr_pipeline = try self.make_pipeline(vert, frag, self.ycbcr_pipeline_layout);
    }

    fn destroy_prim_pipe(self: *Renderer, pipe: *PrimPipe) void {
        const device = self.device orelse return;
        if (pipe.pipeline != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipeline(device, pipe.pipeline, null);
        if (pipe.layout != vk.NULL_HANDLE)
            self.dfns.vkDestroyPipelineLayout(device, pipe.layout, null);
        if (pipe.dsl != vk.NULL_HANDLE)
            self.dfns.vkDestroyDescriptorSetLayout(device, pipe.dsl, null);
        if (pipe.buffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyBuffer(device, pipe.buffer, null);
        if (pipe.memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, pipe.memory, null);
        pipe.* = .{};
    }

    fn build_prim_buffer(self: *Renderer, pipe: *PrimPipe, size: vk.DeviceSize) Error!void {
        std.debug.assert(self.device != null);
        std.debug.assert(pipe.buffer == vk.NULL_HANDLE);
        const info = vk.BufferCreateInfo{
            .size = size,
            .usage = vk.BUFFER_USAGE_STORAGE_BUFFER_BIT,
        };
        if (self.dfns.vkCreateBuffer(self.device.?, &info, null, &pipe.buffer) != vk.SUCCESS)
            return error.BufferCreateFailed;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetBufferMemoryRequirements(self.device.?, pipe.buffer, &requirements);
        const wanted = vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const type_index = self.find_memory_type(requirements.memory_type_bits, wanted) orelse
            return error.BufferCreateFailed;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(self.device.?, &alloc, null, &pipe.memory) != vk.SUCCESS)
            return error.BufferCreateFailed;
        if (self.dfns.vkBindBufferMemory(self.device.?, pipe.buffer, pipe.memory, 0) != vk.SUCCESS)
            return error.BufferCreateFailed;
        var mapped: *anyopaque = undefined;
        if (self.dfns.vkMapMemory(self.device.?, pipe.memory, 0, size, 0, &mapped) != vk.SUCCESS)
            return error.BufferCreateFailed;
        pipe.mapped = @ptrCast(@alignCast(mapped));
    }

    fn build_prim_descriptors(
        self: *Renderer,
        pipe: *PrimPipe,
        size: vk.DeviceSize,
        with_sampler: bool,
    ) Error!void {
        std.debug.assert(pipe.buffer != vk.NULL_HANDLE);
        std.debug.assert(self.descriptor_pool != vk.NULL_HANDLE);
        const bindings = [_]vk.DescriptorSetLayoutBinding{
            .{
                .binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER,
                .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            },
            .{
                .binding = 1,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            },
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = if (with_sampler) bindings.len else 1,
            .bindings = &bindings,
        };
        if (self.dfns.vkCreateDescriptorSetLayout(self.device.?, &dsl_info, null, &pipe.dsl) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .set_layouts = @ptrCast(&pipe.dsl),
        };
        if (self.dfns.vkAllocateDescriptorSets(self.device.?, &set_info, @ptrCast(&pipe.dset)) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        const buffer_info = vk.DescriptorBufferInfo{ .buffer = pipe.buffer, .range = size };
        const write = vk.WriteDescriptorSet{
            .dst_set = pipe.dset,
            .dst_binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .buffer_info = @ptrCast(&buffer_info),
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, 1, @ptrCast(&write), 0, null);
    }

    fn build_prim_pipe(
        self: *Renderer,
        pipe: *PrimPipe,
        comptime T: type,
        max: u32,
        vert_code: []const u8,
        frag_code: []const u8,
        with_sampler: bool,
    ) Error!void {
        std.debug.assert(pipe.pipeline == vk.NULL_HANDLE);
        std.debug.assert(max > 0);
        const size: vk.DeviceSize = @sizeOf(T) * max;
        try self.build_prim_buffer(pipe, size);
        try self.build_prim_descriptors(pipe, size, with_sampler);

        const vert = try self.make_shader_module(vert_code);
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        const frag = try self.make_shader_module(frag_code);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag, null);

        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_VERTEX_BIT,
            .size = 16, // vec2 viewport_size + vec2 rot
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&pipe.dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        if (self.dfns.vkCreatePipelineLayout(self.device.?, &layout_info, null, &pipe.layout) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        pipe.pipeline = try self.make_pipeline(vert, frag, pipe.layout);
    }

    // The offscreen pass renders into a sampled target: same format and
    // subpass shape as the main pass (so every pipeline is compatible with
    // both), but the image ends SHADER_READ_ONLY for the next blur tap.
    fn create_offscreen_pass(self: *Renderer) Error!void {
        std.debug.assert(self.offscreen_pass == vk.NULL_HANDLE);
        const attachment = vk.AttachmentDescription{
            .format = self.format,
            .load_op = vk.ATTACHMENT_LOAD_OP_CLEAR,
            .store_op = vk.ATTACHMENT_STORE_OP_STORE,
            .initial_layout = vk.IMAGE_LAYOUT_UNDEFINED,
            .final_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const color_ref = vk.AttachmentReference{};
        const subpass = vk.SubpassDescription{ .color_attachments = @ptrCast(&color_ref) };
        const dependency = vk.SubpassDependency{};
        const info = vk.RenderPassCreateInfo{
            .attachments = @ptrCast(&attachment),
            .subpasses = @ptrCast(&subpass),
            .dependencies = @ptrCast(&dependency),
        };
        const rc = self.dfns.vkCreateRenderPass(self.device.?, &info, null, &self.offscreen_pass);
        if (rc != vk.SUCCESS) return error.PipelineCreateFailed;
    }

    fn build_blit_pipelines(self: *Renderer) Error!void {
        std.debug.assert(self.render_pass != vk.NULL_HANDLE);
        std.debug.assert(self.blit_pipeline == vk.NULL_HANDLE);
        try self.create_offscreen_pass();
        const binding = vk.DescriptorSetLayoutBinding{
            .binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
        };
        const dsl_info = vk.DescriptorSetLayoutCreateInfo{
            .binding_count = 1,
            .bindings = @ptrCast(&binding),
        };
        if (self.dfns.vkCreateDescriptorSetLayout(self.device.?, &dsl_info, null, &self.blit_dsl) !=
            vk.SUCCESS) return error.PipelineCreateFailed;
        const layouts = [_]vk.DescriptorSetLayout{ self.blit_dsl, self.blit_dsl, self.blit_dsl };
        const set_info = vk.DescriptorSetAllocateInfo{
            .descriptor_pool = self.descriptor_pool,
            .descriptor_set_count = layouts.len,
            .set_layouts = &layouts,
        };
        var sets: [layouts.len]vk.DescriptorSet = undefined;
        if (self.dfns.vkAllocateDescriptorSets(self.device.?, &set_info, &sets) != vk.SUCCESS)
            return error.PipelineCreateFailed;
        self.scene_dset = sets[0];
        self.aux_dset = sets[1];
        self.blurred_dset = sets[2];

        const push_range = vk.PushConstantRange{
            .stage_flags = vk.SHADER_STAGE_FRAGMENT_BIT,
            .size = 16, // texel vec2 + sigma + pad
        };
        const layout_info = vk.PipelineLayoutCreateInfo{
            .set_layout_count = 1,
            .set_layouts = @ptrCast(&self.blit_dsl),
            .push_constant_range_count = 1,
            .push_constant_ranges = @ptrCast(&push_range),
        };
        const layout_rc = self.dfns.vkCreatePipelineLayout(
            self.device.?,
            &layout_info,
            null,
            &self.blit_layout,
        );
        if (layout_rc != vk.SUCCESS) return error.PipelineCreateFailed;

        const vert = try self.make_shader_module(&blit_vert_spv);
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        const frag_blit = try self.make_shader_module(&blit_frag_spv);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag_blit, null);
        const frag_h = try self.make_shader_module(&blur_h_frag_spv);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag_h, null);
        const frag_v = try self.make_shader_module(&blur_v_frag_spv);
        defer self.dfns.vkDestroyShaderModule(self.device.?, frag_v, null);
        self.blit_pipeline = try self.make_pipeline(vert, frag_blit, self.blit_layout);
        self.blur_h_pipeline = try self.make_pipeline(vert, frag_h, self.blit_layout);
        self.blur_v_pipeline = try self.make_pipeline(vert, frag_v, self.blit_layout);
    }

    fn destroy_offscreen(self: *Renderer, target: *Offscreen) void {
        std.debug.assert(target.framebuffer == vk.NULL_HANDLE or target.view != vk.NULL_HANDLE);
        std.debug.assert(target.view == vk.NULL_HANDLE or target.image != vk.NULL_HANDLE);
        const device = self.device orelse return;
        if (target.framebuffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyFramebuffer(device, target.framebuffer, null);
        if (target.view != vk.NULL_HANDLE)
            self.dfns.vkDestroyImageView(device, target.view, null);
        if (target.image != vk.NULL_HANDLE)
            self.dfns.vkDestroyImage(device, target.image, null);
        if (target.memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, target.memory, null);
        target.* = .{};
        self.backdrop_key = null; // the cached blur lived in one of these
    }

    fn create_offscreen(self: *Renderer, target: *Offscreen, extent: vk.Extent2D) bool {
        std.debug.assert(target.image == vk.NULL_HANDLE);
        std.debug.assert(extent.width > 0 and extent.height > 0);
        const device = self.device orelse return false;
        target.extent = extent;
        const info = vk.ImageCreateInfo{
            .format = self.format,
            .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
            .usage = vk.IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.IMAGE_USAGE_SAMPLED_BIT,
        };
        if (self.dfns.vkCreateImage(device, &info, null, &target.image) != vk.SUCCESS)
            return false;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetImageMemoryRequirements(device, target.image, &requirements);
        const type_index = self.find_memory_type(
            requirements.memory_type_bits,
            vk.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
        ) orelse return false;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(device, &alloc, null, &target.memory) != vk.SUCCESS)
            return false;
        if (self.dfns.vkBindImageMemory(device, target.image, target.memory, 0) != vk.SUCCESS)
            return false;
        const view_info = vk.ImageViewCreateInfo{ .image = target.image, .format = self.format };
        if (self.dfns.vkCreateImageView(device, &view_info, null, &target.view) != vk.SUCCESS)
            return false;
        const fb_info = vk.FramebufferCreateInfo{
            .render_pass = self.offscreen_pass,
            .attachments = @ptrCast(&target.view),
            .width = extent.width,
            .height = extent.height,
        };
        return self.dfns.vkCreateFramebuffer(device, &fb_info, null, &target.framebuffer) ==
            vk.SUCCESS;
    }

    // A closed modal hands its targets' memory back; the next one rebuilds them.
    fn release_offscreen(self: *Renderer) void {
        std.debug.assert(self.scene_target.framebuffer != vk.NULL_HANDLE);
        std.debug.assert(self.offscreen_idle_frames >= OFFSCREEN_IDLE_FRAMES);
        self.destroy_offscreen(&self.scene_target);
        self.destroy_offscreen(&self.blur_target);
        self.destroy_offscreen(&self.blurred_target);
        self.offscreen_idle_frames = 0;
    }

    // Extent-sized lazily: a window that never opens a modal never pays for
    // them. The crisp backdrop is full size; the two blur targets are
    // BLUR_DOWNSAMPLE smaller on each axis. Commits nothing on failure so the
    // modal path can fall back to crisp and retry next frame.
    fn ensure_offscreen(self: *Renderer) bool {
        std.debug.assert(self.extent.width > 0 and self.extent.height > 0);
        if (self.scene_target.framebuffer != vk.NULL_HANDLE) return true;
        const small = vk.Extent2D{
            .width = @max(1, self.extent.width / BLUR_DOWNSAMPLE),
            .height = @max(1, self.extent.height / BLUR_DOWNSAMPLE),
        };
        if (!self.create_offscreen(&self.scene_target, self.extent) or
            !self.create_offscreen(&self.blur_target, small) or
            !self.create_offscreen(&self.blurred_target, small))
        {
            self.destroy_offscreen(&self.scene_target);
            self.destroy_offscreen(&self.blur_target);
            self.destroy_offscreen(&self.blurred_target);
            return false;
        }
        std.debug.assert(self.backdrop_key == null);
        const infos = [_]vk.DescriptorImageInfo{
            .{ .sampler = self.sampler, .image_view = self.scene_target.view },
            .{ .sampler = self.sampler, .image_view = self.blur_target.view },
            .{ .sampler = self.sampler, .image_view = self.blurred_target.view },
        };
        const writes = [_]vk.WriteDescriptorSet{
            .{
                .dst_set = self.scene_dset,
                .dst_binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .image_info = infos[0..1].ptr,
            },
            .{
                .dst_set = self.aux_dset,
                .dst_binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .image_info = infos[1..2].ptr,
            },
            .{
                .dst_set = self.blurred_dset,
                .dst_binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .image_info = infos[2..3].ptr,
            },
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, writes.len, &writes, 0, null);
        return true;
    }

    // The shared fixed-function recipe: every stage pair differs only by layout.
    fn make_pipeline(
        self: *Renderer,
        vert: vk.ShaderModule,
        frag: vk.ShaderModule,
        layout: vk.PipelineLayout,
    ) Error!vk.Pipeline {
        std.debug.assert(layout != vk.NULL_HANDLE);
        const stages = [_]vk.PipelineShaderStageCreateInfo{
            .{ .stage = vk.SHADER_STAGE_VERTEX_BIT, .module = vert },
            .{ .stage = vk.SHADER_STAGE_FRAGMENT_BIT, .module = frag },
        };
        const vertex_input = vk.PipelineVertexInputStateCreateInfo{};
        const input_assembly = vk.PipelineInputAssemblyStateCreateInfo{};
        const viewport_state = vk.PipelineViewportStateCreateInfo{};
        const raster = vk.PipelineRasterizationStateCreateInfo{};
        const multisample = vk.PipelineMultisampleStateCreateInfo{};
        const blend_attachment = vk.PipelineColorBlendAttachmentState{};
        const blend = vk.PipelineColorBlendStateCreateInfo{
            .attachments = @ptrCast(&blend_attachment),
        };
        const dynamic_states = [_]u32{ vk.DYNAMIC_STATE_VIEWPORT, vk.DYNAMIC_STATE_SCISSOR };
        const dynamic = vk.PipelineDynamicStateCreateInfo{
            .dynamic_state_count = dynamic_states.len,
            .dynamic_states = &dynamic_states,
        };
        const info = vk.GraphicsPipelineCreateInfo{
            .stages = &stages,
            .vertex_input_state = &vertex_input,
            .input_assembly_state = &input_assembly,
            .viewport_state = &viewport_state,
            .rasterization_state = &raster,
            .multisample_state = &multisample,
            .color_blend_state = &blend,
            .dynamic_state = &dynamic,
            .layout = layout,
            .render_pass = self.render_pass,
        };
        var pipeline: vk.Pipeline = vk.NULL_HANDLE;
        const rc = self.dfns.vkCreateGraphicsPipelines(
            self.device.?,
            vk.NULL_HANDLE,
            1,
            @ptrCast(&info),
            null,
            @ptrCast(&pipeline),
        );
        if (rc != vk.SUCCESS) return error.PipelineCreateFailed;
        return pipeline;
    }

    // On this backend the "device" is a DeviceContext (see its doc), built here
    // because dfns must point at the renderer's final storage, not init's copy.
    pub fn get_device(self: *Renderer) *anyopaque {
        std.debug.assert(self.device != null);
        std.debug.assert(self.upload_cmd != null);
        self.device_ctx = .{
            .device = self.device.?,
            .dfns = &self.dfns,
            .queue = self.queue.?,
            .upload_cmd = self.upload_cmd.?,
            .mem_props = self.mem_props,
            .max_image_dim = self.max_image_dim,
        };
        return @ptrCast(&self.device_ctx);
    }

    // An atlas dropped its tiles, and may have a new image. Its view is bound again whatever
    // its handle (a driver may hand a new image the handle of one destroyed two rebuilds ago,
    // which the descriptor still names), and the kept blur was keyed on sprite bytes that no
    // longer say which pixels they show.
    pub fn atlas_rebuilt(self: *Renderer) void {
        self.bound_atlas_view = vk.NULL_HANDLE;
        self.bound_color_view = vk.NULL_HANDLE;
        self.backdrop_key = null;
    }

    pub fn request_redraw(self: *Renderer) void {
        self.dirty = true;
        display_link.wake_any(); // resume a mobile link paused while idle; no-op elsewhere
    }

    pub fn draw_frame(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas: ?*anyopaque,
    ) void {
        self.draw_frame_impl(clear, prims, sprites, mono_atlas, color_sprites, color_atlas);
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
        crisp_top: f32,
    ) void {
        self.draw_frame_with(clear, prims, sprites, mono_atlas, color_sprites, color_atlas, .{
            .split_prims = split_prims,
            .split_sprites = split_sprites,
            .split_color = split_color,
            .crisp_top = crisp_top,
        });
    }

    // The backdrop (up to the split) renders crisp, then each frost region is overwritten
    // with the blurred backdrop; the rest draws crisp on top.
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
        self.draw_frame_with(clear, prims, sprites, mono_atlas, color_sprites, color_atlas, .{
            .split_prims = split_prims,
            .split_sprites = split_sprites,
            .split_color = split_color,
            .crisp_top = 0,
            .frosts = frosts,
        });
    }

    // The blur split: everything before the indices is the backdrop (frosted),
    // the rest draws crisp on top; crisp_top points stay unblurred so the
    // title bar never frosts (the d3d11 Modal contract).
    const Modal = struct {
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        crisp_top: f32,
        // Non-empty: blur only inside these regions (x, y, w, h, corner in points).
        frosts: []const [6]f32 = &.{},
    };

    // Grows the quad and glyph buffers to hold this frame. The previous frame's fence has
    // signalled, so no command buffer still reads them; a failed grow keeps the old size, and
    // a buffer a failed rebuild left without memory is built again next frame. Buffers never
    // shrink: a view that needed the room once is likely to need it again.
    fn fit_buffers(
        self: *Renderer,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
    ) void {
        var quads: usize = 0;
        for (prims) |p| {
            if (p == .quad) quads += 1;
        }
        const quads_short = quads > self.quad_cap and self.quad_cap < QUAD_CEIL;
        if (quads_short or self.quad_buffer == vk.NULL_HANDLE) self.grow_quads(quads);
        const glyphs = sprites.len;
        const glyphs_short = glyphs > self.sprite_cap and self.sprite_cap < SPRITE_CEIL;
        if (glyphs_short or self.sprite_buffer == vk.NULL_HANDLE) self.grow_sprites(glyphs);
        std.debug.assert(self.quad_cap >= MAX_QUADS and self.quad_cap <= QUAD_CEIL);
        std.debug.assert(self.sprite_cap >= MAX_SPRITES and self.sprite_cap <= SPRITE_CEIL);
    }

    fn grown_cap(need: usize, floor: u32, ceil: u32) u32 {
        std.debug.assert(floor <= ceil);
        const want = std.math.ceilPowerOfTwo(usize, @max(need, floor)) catch ceil;
        const cap: u32 = @intCast(@min(want, ceil));
        std.debug.assert(cap <= ceil);
        return cap;
    }

    fn grow_quads(self: *Renderer, need: usize) void {
        const device = self.device orelse return;
        const old = self.quad_cap;
        std.debug.assert(need > old or self.quad_buffer == vk.NULL_HANDLE);
        _ = self.dfns.vkDeviceWaitIdle(device); // the descriptor and buffer may not be in use
        self.free_quad_buffer(device);
        self.quad_cap = grown_cap(need, old, QUAD_CEIL);
        self.build_quad_buffer() catch {
            self.free_quad_buffer(device);
            self.quad_cap = old;
            self.build_quad_buffer() catch return self.free_quad_buffer(device); // draws no quads
        };
        const range = @sizeOf(Quad) * @as(vk.DeviceSize, self.quad_cap);
        self.write_buffer_descriptor(self.quad_dset, self.quad_buffer, range);
        std.debug.assert(self.quad_cap >= old);
    }

    fn grow_sprites(self: *Renderer, need: usize) void {
        const device = self.device orelse return;
        const old = self.sprite_cap;
        std.debug.assert(need > old or self.sprite_buffer == vk.NULL_HANDLE);
        _ = self.dfns.vkDeviceWaitIdle(device);
        self.free_sprite_buffer(device);
        self.sprite_cap = grown_cap(need, old, SPRITE_CEIL);
        self.build_sprite_buffer() catch {
            self.free_sprite_buffer(device);
            self.sprite_cap = old;
            self.build_sprite_buffer() catch return self.free_sprite_buffer(device); // no glyphs
        };
        const range = @sizeOf(MonochromeSprite) * @as(vk.DeviceSize, self.sprite_cap);
        self.write_buffer_descriptor(self.text_dset, self.sprite_buffer, range);
        std.debug.assert(self.sprite_cap >= old);
    }

    fn free_quad_buffer(self: *Renderer, device: *vk.Device) void {
        if (self.quad_buffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyBuffer(device, self.quad_buffer, null);
        if (self.quad_memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, self.quad_memory, null);
        self.quad_buffer = vk.NULL_HANDLE;
        self.quad_memory = vk.NULL_HANDLE;
        self.quad_mapped = null; // freeing the memory unmapped it
    }

    fn free_sprite_buffer(self: *Renderer, device: *vk.Device) void {
        if (self.sprite_buffer != vk.NULL_HANDLE)
            self.dfns.vkDestroyBuffer(device, self.sprite_buffer, null);
        if (self.sprite_memory != vk.NULL_HANDLE)
            self.dfns.vkFreeMemory(device, self.sprite_memory, null);
        self.sprite_buffer = vk.NULL_HANDLE;
        self.sprite_memory = vk.NULL_HANDLE;
        self.sprite_mapped = null;
    }

    fn draw_frame_impl(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas: ?*anyopaque,
    ) void {
        self.draw_frame_with(clear, prims, sprites, mono_atlas, color_sprites, color_atlas, null);
    }

    fn draw_frame_with(
        self: *Renderer,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas: ?*anyopaque,
        modal: ?Modal,
    ) void {
        const device = self.device orelse return;
        if (comptime builtin.abi.isAndroid()) {
            if (self.follow_android_window()) return;
        } else {
            const want = self.pixel_extent();
            const l = self.logical_extent;
            if (want.width != l.width or want.height != l.height) {
                self.recreate_swapchain() catch return;
                self.dirty = true;
            }
        }
        const raw_scale = backend.window_scale(self.win);
        const scale = @max(scale_f32(raw_scale), 1);
        if (scale != self.applied_scale) {
            // On Wayland this is double-buffered surface state, applied by
            // the present's commit with the first buffer at the new scale.
            backend.apply_buffer_scale(self.win, raw_scale);
            self.applied_scale = scale;
            self.dirty = true;
        }
        if (!self.dirty) return;

        // Bounded: a stalled GPU (seen on the Android emulator across a config change) would
        // otherwise hold the main thread until the OS kills the app. A miss skips the frame;
        // dirty stays set, so the next tick tries again.
        if (self.dfns.vkWaitForFences(device, 1, @ptrCast(&self.in_flight), 1, FENCE_WAIT_NS) !=
            vk.SUCCESS) return;
        const image_index = self.acquire_image() orelse return;
        std.debug.assert(image_index < self.image_count);
        _ = self.dfns.vkResetFences(device, 1, @ptrCast(&self.in_flight));
        self.fit_buffers(prims, sprites);

        self.bind_atlas(mono_atlas);
        self.bind_color_atlas(color_atlas);
        var drew_modal = false;
        if (modal) |m| {
            drew_modal =
                self.record_modal_scene(image_index, clear, prims, sprites, color_sprites, m);
            self.offscreen_idle_frames = 0;
        } else if (self.scene_target.framebuffer != vk.NULL_HANDLE) {
            // The previous frame's commands may still sample the targets; the fence
            // waited above, so they are idle by now.
            self.offscreen_idle_frames += 1;
            if (self.offscreen_idle_frames >= OFFSCREEN_IDLE_FRAMES) self.release_offscreen();
        }
        std.debug.assert(self.offscreen_idle_frames < OFFSCREEN_IDLE_FRAMES);
        if (!drew_modal) self.record_scene(image_index, clear, prims, sprites, color_sprites);
        self.submit_and_present(image_index);
        self.dirty = false;
    }

    // The blurred backdrop composited under the modal layer, drawn crisp on top. The blur
    // itself is redone only when the backdrop changed (blur_backdrop), so a caret blink or
    // a fade inside the modal costs a copy, not a full-screen blur. Returns false (the
    // caller falls back to a plain crisp frame) when the splits are stale or the offscreen
    // targets cannot be built.
    fn record_modal_scene(
        self: *Renderer,
        image_index: u32,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        color_sprites: []const PolychromeSprite,
        m: Modal,
    ) bool {
        std.debug.assert(self.extent.width > 0);
        std.debug.assert(self.applied_scale >= 1);
        if (m.split_prims > prims.len or m.split_sprites > sprites.len or
            m.split_color > color_sprites.len) return false;
        if (self.blit_pipeline == vk.NULL_HANDLE) return false;
        if (!self.ensure_offscreen()) return false;
        const all: Scene = .{ prims, sprites, color_sprites };
        const split = [3]usize{ m.split_prims, m.split_sprites, m.split_color };
        var offsets = EncodeOffsets{};
        const cmd = self.cmd_buf.?;
        const begin = vk.CommandBufferBeginInfo{};
        _ = self.dfns.vkBeginCommandBuffer(cmd, &begin);

        const key = self.backdrop_fingerprint(clear, all, split, m);
        if (key == null or key != self.backdrop_key) {
            self.blur_backdrop(cmd, clear, all, split, m, &offsets);
            self.backdrop_key = key;
        }

        // Backbuffer: the blur (or, for frosted regions, the crisp backdrop with the blur
        // inside each region), the crisp strip re-blit, then the modal layer on top.
        const copy = BlurPush{ .texel = .{ 0, 0 }, .sigma = 1 };
        self.begin_pass(cmd, self.render_pass, self.framebuffers[image_index], self.extent, clear);
        if (m.frosts.len > 0) {
            self.fullscreen_pass(cmd, self.blit_pipeline, self.scene_dset, copy);
            for (m.frosts) |fr| self.frost_region(cmd, fr, copy);
            const full = vk.Rect2D{ .extent = self.extent };
            self.dfns.vkCmdSetScissor(cmd, 0, 1, @ptrCast(&full));
        } else self.fullscreen_pass(cmd, self.blit_pipeline, self.blurred_dset, copy);
        const top_px = m.crisp_top * self.applied_scale;
        if (top_px >= 1) {
            const strip = vk.Rect2D{ .extent = .{
                .width = self.extent.width,
                .height = @intFromFloat(@min(top_px, @as(f32, @floatFromInt(self.extent.height)))),
            } };
            self.dfns.vkCmdSetScissor(cmd, 0, 1, @ptrCast(&strip));
            self.fullscreen_pass(cmd, self.blit_pipeline, self.scene_dset, copy);
            const full = vk.Rect2D{ .extent = self.extent };
            self.dfns.vkCmdSetScissor(cmd, 0, 1, @ptrCast(&full));
        }
        const ends = [3]usize{ prims.len, sprites.len, color_sprites.len };
        self.encode_range(cmd, all, split, ends, &offsets);
        self.dfns.vkCmdEndRenderPass(cmd);
        _ = self.dfns.vkEndCommandBuffer(cmd);
        return true;
    }

    // Everything the blurred backdrop depends on, hashed; null when it cannot be trusted
    // across frames: a frame primitive (video, or an image node) can change its pixels
    // without changing its bytes, so such a backdrop is blurred again each frame.
    // An atlas tile is not rewritten until the atlas is rebuilt, and a rebuild drops
    // backdrop_key (atlas_rebuilt), so until then a sprite's bytes pin its pixels.
    fn backdrop_fingerprint(
        self: *const Renderer,
        clear: ClearColor,
        all: Scene,
        split: [3]usize,
        m: Modal,
    ) ?u64 {
        std.debug.assert(split[0] <= all[0].len);
        std.debug.assert(split[1] <= all[1].len and split[2] <= all[2].len);
        var h = std.hash.Wyhash.init(0);
        for (all[0][0..split[0]]) |p| switch (p) {
            .frame => return null,
            inline else => |v, tag| {
                h.update(std.mem.asBytes(&tag));
                h.update(std.mem.asBytes(&v));
            },
        };
        h.update(std.mem.sliceAsBytes(all[1][0..split[1]]));
        h.update(std.mem.sliceAsBytes(all[2][0..split[2]]));
        h.update(std.mem.sliceAsBytes(self.layer_marks)); // they set the draw order
        const frosted = m.frosts.len > 0;
        const views = [2]vk.ImageView{ self.bound_atlas_view, self.bound_color_view };
        h.update(std.mem.asBytes(&clear));
        h.update(std.mem.asBytes(&self.extent));
        h.update(std.mem.asBytes(&self.applied_scale));
        h.update(std.mem.asBytes(&frosted));
        h.update(std.mem.asBytes(&views));
        return h.final();
    }

    // The backdrop crisp into the scene target, then a separable blur at reduced size
    // into the blurred target. Both passes space their taps one reduced pixel apart with
    // sigma in reduced pixels, as Metal does, so the two axes blur alike at every scale.
    fn blur_backdrop(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        clear: ClearColor,
        all: Scene,
        split: [3]usize,
        m: Modal,
        offsets: *EncodeOffsets,
    ) void {
        std.debug.assert(self.blur_target.extent.width > 0);
        std.debug.assert(self.blurred_target.framebuffer != vk.NULL_HANDLE);
        // Frosted glass blurs harder than a modal backdrop. The shader's tap radius is fixed,
        // so the taps spread wider apart instead (linear filtering fills between them).
        const spread: f32 = if (m.frosts.len > 0) FROST_SPREAD else 1;
        const down: f32 = @floatFromInt(BLUR_DOWNSAMPLE);
        const sigma = @max(BLUR_SIGMA_PT * self.applied_scale / down, 0.5);
        const small = self.blur_target.extent;
        const full_w: f32 = @floatFromInt(self.extent.width);
        const small_h: f32 = @floatFromInt(small.height);

        const scene_fb = self.scene_target.framebuffer;
        self.begin_pass(cmd, self.offscreen_pass, scene_fb, self.extent, clear);
        self.encode_range(cmd, all, .{ 0, 0, 0 }, split, offsets);
        self.dfns.vkCmdEndRenderPass(cmd);
        self.offscreen_read_barrier(cmd, self.scene_target.image);

        self.begin_pass(cmd, self.offscreen_pass, self.blur_target.framebuffer, small, clear);
        const full_h: f32 = @floatFromInt(self.extent.height);
        const h_push = BlurPush{
            .texel = .{ spread * down / full_w, 0 },
            .sigma = sigma,
            // One full pixel either side of the output row's center: each bilinear sample
            // then averages two source rows, and the pair covers all four.
            .prefilter = down / 4 / full_h,
        };
        self.fullscreen_pass(cmd, self.blur_h_pipeline, self.scene_dset, h_push);
        self.dfns.vkCmdEndRenderPass(cmd);
        self.offscreen_read_barrier(cmd, self.blur_target.image);

        self.begin_pass(cmd, self.offscreen_pass, self.blurred_target.framebuffer, small, clear);
        const v_push = BlurPush{ .texel = .{ 0, spread / small_h }, .sigma = sigma };
        self.fullscreen_pass(cmd, self.blur_v_pipeline, self.aux_dset, v_push);
        self.dfns.vkCmdEndRenderPass(cmd);
        self.offscreen_read_barrier(cmd, self.blurred_target.image);
    }

    // Scissors are rectangles, so a rounded region is covered by horizontal bands, each
    // inset to where the corner arc is at its outer edge: the blur never leaks past the
    // curve, and the sliver it misses inside the curve is under the box's own fill.
    const FROST_BANDS = 6;
    const FROST_SPREAD: f32 = 2;

    fn frost_region(self: *Renderer, cmd: *vk.CommandBuffer, fr: [6]f32, push: BlurPush) void {
        const s = self.applied_scale;
        const x = fr[0] * s;
        const y = fr[1] * s;
        const w = fr[2] * s;
        const h = fr[3] * s;
        if (w < 1 or h < 1) return;
        const r = @min(fr[4] * s, @min(w, h) / 2);
        if (r < 1) return self.frost_band(cmd, x, y, w, h, push);
        const bh = r / FROST_BANDS;
        for (0..FROST_BANDS) |i| {
            const fi: f32 = @floatFromInt(i);
            const dy = r - fi * bh;
            const inset = r - @sqrt(@max(r * r - dy * dy, 0));
            self.frost_band(cmd, x + inset, y + fi * bh, w - 2 * inset, bh, push);
            self.frost_band(cmd, x + inset, y + h - (fi + 1) * bh, w - 2 * inset, bh, push);
        }
        self.frost_band(cmd, x, y + r, w, h - 2 * r, push);
    }

    // One blurred band, given in logical pixels: mapped through the same display rotation
    // the scene shaders apply, since the scissor works in the native framebuffer.
    fn frost_band(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        push: BlurPush,
    ) void {
        std.debug.assert(self.blurred_dset != vk.NULL_HANDLE);
        std.debug.assert(self.extent.width > 0);
        if (w <= 0 or h <= 0) return;
        const lw: f32 = @floatFromInt(self.logical_extent.width);
        const lh: f32 = @floatFromInt(self.logical_extent.height);
        const nw: f32 = @floatFromInt(self.extent.width);
        const nh: f32 = @floatFromInt(self.extent.height);
        const rot = scene_rot(self.transform);
        var lo = [2]f32{ nw, nh };
        var hi = [2]f32{ 0, 0 };
        for ([2]f32{ x, x + w }) |px| for ([2]f32{ y, y + h }) |py| {
            const ax = px / lw * 2 - 1;
            const ay = py / lh * 2 - 1;
            const qx = ((ax * rot[0] - ay * rot[1]) + 1) / 2 * nw;
            const qy = ((ax * rot[1] + ay * rot[0]) + 1) / 2 * nh;
            lo = .{ @min(lo[0], qx), @min(lo[1], qy) };
            hi = .{ @max(hi[0], qx), @max(hi[1], qy) };
        };
        const x0 = std.math.clamp(@ceil(lo[0]), 0, nw);
        const y0 = std.math.clamp(@ceil(lo[1]), 0, nh);
        const x1 = std.math.clamp(@floor(hi[0]), 0, nw);
        const y1 = std.math.clamp(@floor(hi[1]), 0, nh);
        if (x1 <= x0 or y1 <= y0) return;
        const rect = vk.Rect2D{
            .offset = .{ .x = @intFromFloat(x0), .y = @intFromFloat(y0) },
            .extent = .{ .width = @intFromFloat(x1 - x0), .height = @intFromFloat(y1 - y0) },
        };
        self.dfns.vkCmdSetScissor(cmd, 0, 1, @ptrCast(&rect));
        self.fullscreen_pass(cmd, self.blit_pipeline, self.blurred_dset, push);
    }

    const BlurPush = extern struct {
        texel: [2]f32,
        sigma: f32,
        // blur_h only: the vertical offset of its block samples from each tap, in uv.
        prefilter: f32 = 0,
    };

    fn begin_pass(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        pass: vk.RenderPass,
        framebuffer: vk.Framebuffer,
        extent: vk.Extent2D,
        clear: ClearColor,
    ) void {
        std.debug.assert(framebuffer != vk.NULL_HANDLE);
        std.debug.assert(extent.width > 0 and extent.height > 0);
        const clear_value = vk.ClearValue{ .color = .{ .float32 = clear.rgba } };
        const pass_begin = vk.RenderPassBeginInfo{
            .render_pass = pass,
            .framebuffer = framebuffer,
            .render_area = .{ .extent = extent },
            .clear_values = @ptrCast(&clear_value),
        };
        self.dfns.vkCmdBeginRenderPass(cmd, &pass_begin, vk.SUBPASS_CONTENTS_INLINE);
        const viewport = vk.Viewport{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(extent.width),
            .height = @floatFromInt(extent.height),
            .min_depth = 0,
            .max_depth = 1,
        };
        self.dfns.vkCmdSetViewport(cmd, 0, 1, @ptrCast(&viewport));
        const scissor = vk.Rect2D{ .extent = extent };
        self.dfns.vkCmdSetScissor(cmd, 0, 1, @ptrCast(&scissor));
    }

    fn fullscreen_pass(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        pipeline: vk.Pipeline,
        dset: vk.DescriptorSet,
        push: BlurPush,
    ) void {
        std.debug.assert(pipeline != vk.NULL_HANDLE);
        self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        self.dfns.vkCmdBindDescriptorSets(
            cmd,
            vk.PIPELINE_BIND_POINT_GRAPHICS,
            self.blit_layout,
            0,
            1,
            @ptrCast(&dset),
            0,
            null,
        );
        self.dfns.vkCmdPushConstants(
            cmd,
            self.blit_layout,
            vk.SHADER_STAGE_FRAGMENT_BIT,
            0,
            @sizeOf(BlurPush),
            @ptrCast(&push),
        );
        self.dfns.vkCmdDraw(cmd, 6, 1, 0, 0);
    }

    // Execution + visibility between an offscreen pass's color writes and the
    // next pass sampling it; the layout itself was settled by the pass's
    // final layout.
    fn offscreen_read_barrier(self: *Renderer, cmd: *vk.CommandBuffer, image: vk.Image) void {
        std.debug.assert(image != vk.NULL_HANDLE);
        const b = vk.ImageMemoryBarrier{
            .src_access_mask = vk.ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dst_access_mask = vk.ACCESS_SHADER_READ_BIT,
            .old_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .new_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .image = image,
        };
        const one: [*]const vk.ImageMemoryBarrier = @ptrCast(&b);
        self.dfns.vkCmdPipelineBarrier(
            cmd,
            vk.PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
            0,
            0,
            null,
            0,
            null,
            1,
            one,
        );
    }

    fn acquire_image(self: *Renderer) ?u32 {
        var attempts: u32 = 0;
        while (attempts < ACQUIRE_ATTEMPTS_MAX) : (attempts += 1) {
            var image_index: u32 = 0;
            const rc = self.dfns.vkAcquireNextImageKHR(
                self.device.?,
                self.swapchain,
                ~@as(u64, 0),
                self.image_available,
                vk.NULL_HANDLE,
                &image_index,
            );
            if (rc == vk.SUCCESS or rc == vk.SUBOPTIMAL_KHR) return image_index;
            if (rc != vk.ERROR_OUT_OF_DATE_KHR) return null;
            self.recreate_swapchain() catch return null;
        }
        std.debug.assert(attempts == ACQUIRE_ATTEMPTS_MAX);
        return null;
    }

    // Points the text descriptor at the atlas view; deferred to right after the
    // fence wait so the update never races a command buffer in flight.
    fn bind_atlas(self: *Renderer, mono_atlas: ?*anyopaque) void {
        const raw = mono_atlas orelse return;
        const view_ptr: *const vk.ImageView = @ptrCast(@alignCast(raw));
        const view = view_ptr.*;
        std.debug.assert(view != vk.NULL_HANDLE);
        if (view == self.bound_atlas_view) return;
        const image_info = vk.DescriptorImageInfo{ .sampler = self.sampler, .image_view = view };
        const write = vk.WriteDescriptorSet{
            .dst_set = self.text_dset,
            .dst_binding = 1,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .image_info = @ptrCast(&image_info),
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, 1, @ptrCast(&write), 0, null);
        self.bound_atlas_view = view;
    }

    // The color-atlas twin of bind_atlas, feeding the color-sprite pipeline.
    fn bind_color_atlas(self: *Renderer, color_atlas: ?*anyopaque) void {
        const raw = color_atlas orelse return;
        const view_ptr: *const vk.ImageView = @ptrCast(@alignCast(raw));
        const view = view_ptr.*;
        std.debug.assert(view != vk.NULL_HANDLE);
        if (view == self.bound_color_view) return;
        const image_info = vk.DescriptorImageInfo{ .sampler = self.sampler, .image_view = view };
        const write = vk.WriteDescriptorSet{
            .dst_set = self.color_pipe.dset,
            .dst_binding = 1,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .image_info = @ptrCast(&image_info),
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, 1, @ptrCast(&write), 0, null);
        self.bound_color_view = view;
    }

    fn record_scene(
        self: *Renderer,
        image_index: u32,
        clear: ClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        color_sprites: []const PolychromeSprite,
    ) void {
        std.debug.assert(image_index < self.image_count);
        std.debug.assert(self.extent.width > 0);
        const cmd = self.cmd_buf.?;
        const begin = vk.CommandBufferBeginInfo{};
        _ = self.dfns.vkBeginCommandBuffer(cmd, &begin);
        self.begin_pass(cmd, self.render_pass, self.framebuffers[image_index], self.extent, clear);

        var offsets = EncodeOffsets{};
        self.encode_range(
            cmd,
            .{ prims, sprites, color_sprites },
            .{ 0, 0, 0 },
            .{ prims.len, sprites.len, color_sprites.len },
            &offsets,
        );

        self.dfns.vkCmdEndRenderPass(cmd);
        _ = self.dfns.vkEndCommandBuffer(cmd);
    }

    const Scene = struct { []const Primitive, []const MonochromeSprite, []const PolychromeSprite };

    // The scene's [lo, hi) run, one batch per z-order layer inside it.
    fn encode_range(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        all: Scene,
        lo: [3]usize,
        hi: [3]usize,
        offsets: *EncodeOffsets,
    ) void {
        std.debug.assert(hi[0] <= all[0].len);
        std.debug.assert(hi[1] <= all[1].len);
        var cuts: [layers.MAX + 1]layers.Range = undefined;
        const n = layers.split(self.layer_marks, lo, hi, &cuts);
        for (cuts[0..n]) |c| self.encode_layers(
            cmd,
            all[0][c.lo[0]..c.hi[0]],
            all[1][c.lo[1]..c.hi[1]],
            all[2][c.lo[2]..c.hi[2]],
            offsets,
        );
    }

    // One scene layer (a prim list + its sprite overlays). The offsets carry
    // across layers within a frame: the instance buffers are persistently
    // mapped, so a second layer must append, never restart at zero - the GPU
    // reads the first layer's rows only at execution time.
    fn encode_layers(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        color_sprites: []const PolychromeSprite,
        offsets: *EncodeOffsets,
    ) void {
        self.encode_scene(cmd, prims, offsets);
        if (sprites.len > 0 and self.bound_atlas_view != vk.NULL_HANDLE)
            self.encode_sprites(cmd, sprites, &offsets.sprite);
        if (color_sprites.len > 0 and self.bound_color_view != vk.NULL_HANDLE)
            self.encode_color_sprites(cmd, color_sprites, &offsets.color);
    }

    // The point-unit viewport the shaders divide by: instance data is in
    // points while the extent is buffer pixels (points * buffer scale).
    fn viewport_points(self: *const Renderer) [2]f32 {
        std.debug.assert(self.applied_scale >= 1);
        const scale = self.applied_scale;
        return .{
            @as(f32, @floatFromInt(self.logical_extent.width)) / scale,
            @as(f32, @floatFromInt(self.logical_extent.height)) / scale,
        };
    }

    // viewport divisor plus the display-rotation (cos, sin), packed as the vertex push.
    fn scene_push(self: *const Renderer) [4]f32 {
        const vp = self.viewport_points();
        const r = scene_rot(self.transform);
        return .{ vp[0], vp[1], r[0], r[1] };
    }

    fn encode_scene(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        prims: []const Primitive,
        offsets: *EncodeOffsets,
    ) void {
        var i: usize = 0;
        while (i < prims.len) {
            const start = i;
            const tag = std.meta.activeTag(prims[i]);
            while (i < prims.len and std.meta.activeTag(prims[i]) == tag) i += 1;
            std.debug.assert(i > start);
            const batch = prims[start..i];
            switch (tag) {
                .quad => self.encode_quad_batch(cmd, batch, &offsets.quad),
                .frame => self.encode_frame_batch(cmd, batch, &offsets.frame),
                .polyline => self.encode_prim_batch(
                    Polyline,
                    "polyline",
                    cmd,
                    &self.polyline_pipe,
                    MAX_POLYLINES,
                    batch,
                    &offsets.polyline,
                ),
                .line_segment => self.encode_prim_batch(
                    LineSegment,
                    "line_segment",
                    cmd,
                    &self.line_pipe,
                    MAX_LINES,
                    batch,
                    &offsets.line,
                ),
                .ring_chart => self.encode_prim_batch(
                    RingChart,
                    "ring_chart",
                    cmd,
                    &self.ring_pipe,
                    MAX_RINGS,
                    batch,
                    &offsets.ring,
                ),
            }
        }
    }

    // The d3d11 encode_prim_batch shape: copy the run's payloads into the
    // class buffer at the running offset, one instanced draw for the run.
    fn encode_prim_batch(
        self: *Renderer,
        comptime T: type,
        comptime field: []const u8,
        cmd: *vk.CommandBuffer,
        pipe: *const PrimPipe,
        max: u32,
        batch: []const Primitive,
        offset: *u32,
    ) void {
        std.debug.assert(batch.len > 0);
        const raw = pipe.mapped orelse return;
        const mapped: [*]T = @ptrCast(@alignCast(raw));
        // The cap is a soft budget: a batch that does not fit is skipped whole
        // for this frame, the same trade-off as the other encoders.
        if (offset.* + batch.len > max) return;
        const first = offset.*;
        for (batch, 0..) |prim, index| mapped[first + index] = @field(prim, field);
        offset.* = first + @as(u32, @intCast(batch.len));
        std.debug.assert(offset.* <= max);

        self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, pipe.pipeline);
        self.dfns.vkCmdBindDescriptorSets(
            cmd,
            vk.PIPELINE_BIND_POINT_GRAPHICS,
            pipe.layout,
            0,
            1,
            @ptrCast(&pipe.dset),
            0,
            null,
        );
        const scene_pc = self.scene_push();
        self.dfns.vkCmdPushConstants(
            cmd,
            pipe.layout,
            vk.SHADER_STAGE_VERTEX_BIT,
            0,
            16,
            @ptrCast(&scene_pc),
        );
        self.dfns.vkCmdDraw(cmd, 6, @intCast(batch.len), 0, first);
    }

    fn encode_color_sprites(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        color_sprites: []const PolychromeSprite,
        offset: *u32,
    ) void {
        std.debug.assert(color_sprites.len > 0);
        const raw = self.color_pipe.mapped orelse return;
        const mapped: [*]PolychromeSprite = @ptrCast(@alignCast(raw));
        // Same soft budget as the other encoders: an over-cap batch is skipped
        // whole for the frame.
        if (offset.* + color_sprites.len > MAX_COLOR_SPRITES) return;
        const first = offset.*;
        @memcpy(mapped[first .. first + color_sprites.len], color_sprites);
        offset.* = first + @as(u32, @intCast(color_sprites.len));

        self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, self.color_pipe.pipeline);
        self.dfns.vkCmdBindDescriptorSets(
            cmd,
            vk.PIPELINE_BIND_POINT_GRAPHICS,
            self.color_pipe.layout,
            0,
            1,
            @ptrCast(&self.color_pipe.dset),
            0,
            null,
        );
        const scene_pc = self.scene_push();
        self.dfns.vkCmdPushConstants(
            cmd,
            self.color_pipe.layout,
            vk.SHADER_STAGE_VERTEX_BIT,
            0,
            16,
            @ptrCast(&scene_pc),
        );
        self.dfns.vkCmdDraw(cmd, 6, @intCast(color_sprites.len), 0, first);
    }

    fn encode_frame_batch(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        batch: []const Primitive,
        frame_offset: *u32,
    ) void {
        std.debug.assert(batch.len > 0);
        // Same soft budget as the other encoders: an over-cap batch is skipped
        // whole for the frame.
        if (frame_offset.* + batch.len > MAX_FRAMES) return;
        const viewport_pt = self.viewport_points();
        for (batch) |prim| {
            const f = prim.frame;
            const raw = f.tex orelse continue;
            const luma_ptr: *const vk.ImageView = @ptrCast(@alignCast(raw));
            const luma_view = luma_ptr.*;
            if (luma_view == vk.NULL_HANDLE) continue;
            // A dmabuf/AHB frame and a bgra frame both carry a null chroma, so
            // the owning surface's format tag is the only honest router. The
            // single-view ycbcr formats share one pipeline.
            const fmt = frame_surface_of(luma_ptr).format;
            const is_ycbcr = fmt == .dmabuf_nv12 or fmt == .ahb_nv12;
            const nv12 = f.tex_cbcr != null;
            const pipeline = if (is_ycbcr)
                self.ycbcr_pipeline
            else if (nv12)
                self.frame_nv12_pipeline
            else
                self.frame_pipeline;
            if (pipeline == vk.NULL_HANDLE) continue;
            const layout = if (is_ycbcr)
                self.ycbcr_pipeline_layout
            else
                self.frame_pipeline_layout;
            // RGBA never samples binding 1; aliasing it to luma keeps the set
            // fully written so both staging pipelines share one layout.
            const chroma_view = if (f.tex_cbcr) |c|
                @as(*const vk.ImageView, @ptrCast(@alignCast(c))).*
            else
                luma_view;
            std.debug.assert(frame_offset.* < MAX_FRAMES);
            const dset = if (is_ycbcr)
                self.ycbcr_dsets[frame_offset.*]
            else
                self.frame_dsets[frame_offset.*];
            frame_offset.* += 1;
            if (is_ycbcr) {
                self.write_ycbcr_dset(dset, luma_view);
            } else {
                self.write_frame_dset(dset, luma_view, chroma_view);
            }

            self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, pipeline);
            self.dfns.vkCmdBindDescriptorSets(
                cmd,
                vk.PIPELINE_BIND_POINT_GRAPHICS,
                layout,
                0,
                1,
                @ptrCast(&dset),
                0,
                null,
            );
            const push = FramePush{
                .viewport = viewport_pt,
                .rot = scene_rot(self.transform),
                .bounds = f.bounds,
                .clip_bounds = f.clip_bounds,
                .opacity_pad = .{ f.opacity, 0, 0, 0 },
                .csc = f.csc,
            };
            self.dfns.vkCmdPushConstants(
                cmd,
                layout,
                vk.SHADER_STAGE_VERTEX_BIT | vk.SHADER_STAGE_FRAGMENT_BIT,
                0,
                @sizeOf(FramePush),
                @ptrCast(&push),
            );
            self.dfns.vkCmdDraw(cmd, 6, 1, 0, 0);
        }
    }

    // Every Linux import path hands the scene `&state.luma.view` as the luma
    // texture pointer, so the owning surface is recoverable from it; the
    // walk is what lets the encode read the format tag without widening the
    // cross-platform frame primitive.
    fn frame_surface_of(view_ptr: *const vk.ImageView) *const FrameSurface {
        const plane: *const FramePlane = @fieldParentPtr("view", view_ptr);
        const state: *const FrameSurfaceState = @fieldParentPtr("luma", plane);
        return @fieldParentPtr("state", state);
    }

    // Writing right before the set's only bind in this freshly begun recording
    // is legal: the in_flight fence wait in draw_frame_impl guarantees the
    // previous use of the set has retired before record_scene starts.
    fn write_frame_dset(
        self: *Renderer,
        dset: vk.DescriptorSet,
        luma_view: vk.ImageView,
        chroma_view: vk.ImageView,
    ) void {
        std.debug.assert(luma_view != vk.NULL_HANDLE);
        std.debug.assert(chroma_view != vk.NULL_HANDLE);
        const image_infos = [_]vk.DescriptorImageInfo{
            .{ .sampler = self.sampler, .image_view = luma_view },
            .{ .sampler = self.sampler, .image_view = chroma_view },
        };
        const writes = [_]vk.WriteDescriptorSet{
            .{
                .dst_set = dset,
                .dst_binding = 0,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .image_info = image_infos[0..1].ptr,
            },
            .{
                .dst_set = dset,
                .dst_binding = 1,
                .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .image_info = image_infos[1..2].ptr,
            },
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, writes.len, &writes, 0, null);
    }

    // The sampler field is dead weight here: an immutable-sampler binding
    // ignores it by spec, only the view and layout land.
    fn write_ycbcr_dset(self: *Renderer, dset: vk.DescriptorSet, view: vk.ImageView) void {
        std.debug.assert(view != vk.NULL_HANDLE);
        std.debug.assert(self.ycbcr_sampler != vk.NULL_HANDLE);
        const image_info = vk.DescriptorImageInfo{
            .sampler = self.ycbcr_sampler,
            .image_view = view,
        };
        const write = vk.WriteDescriptorSet{
            .dst_set = dset,
            .dst_binding = 0,
            .descriptor_type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .image_info = @ptrCast(&image_info),
        };
        self.dfns.vkUpdateDescriptorSets(self.device.?, 1, @ptrCast(&write), 0, null);
    }

    fn encode_quad_batch(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        batch: []const Primitive,
        quad_offset: *u32,
    ) void {
        std.debug.assert(batch.len > 0);
        const mapped = self.quad_mapped orelse return;
        // The cap is a soft budget: a batch that does not fit is skipped whole
        // for this frame, the same trade-off as the macOS/Windows encoders.
        if (quad_offset.* + batch.len > self.quad_cap) return;
        const first = quad_offset.*;
        for (batch, 0..) |prim, index| mapped[first + index] = prim.quad;
        quad_offset.* = first + @as(u32, @intCast(batch.len));

        self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, self.quad_pipeline);
        self.dfns.vkCmdBindDescriptorSets(
            cmd,
            vk.PIPELINE_BIND_POINT_GRAPHICS,
            self.quad_pipeline_layout,
            0,
            1,
            @ptrCast(&self.quad_dset),
            0,
            null,
        );
        const scene_pc = self.scene_push();
        self.dfns.vkCmdPushConstants(
            cmd,
            self.quad_pipeline_layout,
            vk.SHADER_STAGE_VERTEX_BIT,
            0,
            16,
            @ptrCast(&scene_pc),
        );
        self.dfns.vkCmdDraw(cmd, 6, @intCast(batch.len), 0, first);
    }

    fn encode_sprites(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        sprites: []const MonochromeSprite,
        offset: *u32,
    ) void {
        std.debug.assert(sprites.len > 0);
        const mapped = self.sprite_mapped orelse return;
        // Same soft budget as the other encoders: an over-cap batch is skipped
        // whole for the frame.
        if (offset.* + sprites.len > self.sprite_cap) return;
        const first = offset.*;
        @memcpy(mapped[first .. first + sprites.len], sprites);
        offset.* = first + @as(u32, @intCast(sprites.len));

        self.dfns.vkCmdBindPipeline(cmd, vk.PIPELINE_BIND_POINT_GRAPHICS, self.text_pipeline);
        self.dfns.vkCmdBindDescriptorSets(
            cmd,
            vk.PIPELINE_BIND_POINT_GRAPHICS,
            self.text_pipeline_layout,
            0,
            1,
            @ptrCast(&self.text_dset),
            0,
            null,
        );
        const scene_pc = self.scene_push();
        self.dfns.vkCmdPushConstants(
            cmd,
            self.text_pipeline_layout,
            vk.SHADER_STAGE_VERTEX_BIT,
            0,
            16,
            @ptrCast(&scene_pc),
        );
        self.dfns.vkCmdDraw(cmd, 6, @intCast(sprites.len), 0, first);
    }

    fn submit_and_present(self: *Renderer, image_index: u32) void {
        std.debug.assert(image_index < self.image_count);
        const wait_stage = [_]u32{vk.PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT};
        const submit = vk.SubmitInfo{
            .wait_semaphore_count = 1,
            .wait_semaphores = @ptrCast(&self.image_available),
            .wait_dst_stage_mask = &wait_stage,
            .command_buffers = @ptrCast(&self.cmd_buf.?),
            .signal_semaphore_count = 1,
            .signal_semaphores = @ptrCast(&self.render_finished[image_index]),
        };
        const queue = self.queue.?;
        const submit_rc = self.dfns.vkQueueSubmit(queue, 1, @ptrCast(&submit), self.in_flight);
        std.debug.assert(submit_rc == vk.SUCCESS or submit_rc < 0);
        if (submit_rc != vk.SUCCESS) {
            self.reset_frame_sync();
            return;
        }

        var indices = [_]u32{image_index};
        const present = vk.PresentInfoKHR{
            .wait_semaphores = @ptrCast(&self.render_finished[image_index]),
            .swapchains = @ptrCast(&self.swapchain),
            .image_indices = &indices,
        };
        const rc = self.dfns.vkQueuePresentKHR(self.queue.?, &present);
        if (rc == vk.ERROR_OUT_OF_DATE_KHR or rc == vk.SUBOPTIMAL_KHR) {
            self.recreate_swapchain() catch return;
            self.dirty = true;
        }
    }

    pub fn create_shared_nv12_surface(self: *Renderer, width: u32, height: u32) ?FrameSurface {
        std.debug.assert(width > 0);
        std.debug.assert(height > 0);
        std.debug.assert(width <= MAX_FRAME_DIM);
        std.debug.assert(height <= MAX_FRAME_DIM);
        std.debug.assert(width % 2 == 0);
        std.debug.assert(height % 2 == 0);

        var out = FrameSurface{
            .format = .shared_nv12,
            .width = width,
            .height = height,
            .stride = width,
            .pixels = @ptrCast(&shared_frame_pixel),
            .chroma_stride = width,
        };
        out.bind(self);
        if (!self.ensure_frame_planes(&out)) {
            out.deinit();
            return null;
        }
        self.hold_unclaimed(&out);
        return out;
    }

    // A producer's dmabuf NV12 frame, described the way VAAPI PRIME_2 export
    // hands it out: one fd, per-plane offsets and strides, one DRM modifier.
    pub const DmabufNv12Desc = struct {
        fd: i32,
        width: u32,
        height: u32,
        drm_modifier: u64,
        offsets: [2]u64,
        strides: [2]u32,
    };

    pub fn dmabuf_supported(self: *const Renderer) bool {
        return self.dmabuf_capable;
    }

    // Wraps a decoder's dmabuf as a sampled multiplanar image: no copy is
    // made, the image aliases the producer's memory for the surface's whole
    // lifetime. The fd is always consumed - by the allocation on success, by
    // an explicit close on failure - so the caller dups it first if it still
    // needs it and never closes it afterward.
    pub fn create_dmabuf_nv12_surface(self: *Renderer, desc: DmabufNv12Desc) ?FrameSurface {
        if (!self.dmabuf_capable) {
            _ = close_fd(desc.fd);
            return null;
        }
        std.debug.assert(desc.fd >= 0);
        std.debug.assert(desc.width > 0);
        std.debug.assert(desc.height > 0);
        std.debug.assert(desc.width <= MAX_FRAME_DIM);
        std.debug.assert(desc.height <= MAX_FRAME_DIM);
        std.debug.assert(desc.width % 2 == 0);
        std.debug.assert(desc.height % 2 == 0);
        std.debug.assert(desc.strides[0] >= desc.width);
        std.debug.assert(desc.strides[1] >= desc.width);
        const device = self.device.?;

        const plane_layouts = [2]vk.SubresourceLayout{
            .{ .offset = desc.offsets[0], .row_pitch = desc.strides[0] },
            .{ .offset = desc.offsets[1], .row_pitch = desc.strides[1] },
        };
        const modifier_info = vk.ImageDrmFormatModifierExplicitCreateInfoEXT{
            .drm_format_modifier = desc.drm_modifier,
            .drm_format_modifier_plane_count = plane_layouts.len,
            .plane_layouts = &plane_layouts,
        };
        const external_info = vk.ExternalMemoryImageCreateInfo{ .p_next = &modifier_info };
        const image_info = vk.ImageCreateInfo{
            .p_next = &external_info,
            .format = vk.FORMAT_G8_B8R8_2PLANE_420_UNORM,
            .extent = .{ .width = desc.width, .height = desc.height, .depth = 1 },
            .tiling = vk.IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
            .usage = vk.IMAGE_USAGE_SAMPLED_BIT,
        };
        var image: vk.Image = vk.NULL_HANDLE;
        if (self.dfns.vkCreateImage(device, &image_info, null, &image) != vk.SUCCESS) {
            _ = close_fd(desc.fd);
            return null;
        }

        // The spec requires asking which memory types accept this exact fd
        // before importing it.
        var fd_props = vk.MemoryFdPropertiesKHR{};
        const fd_props_fn = self.fn_memory_fd_props.?;
        const props_rc = fd_props_fn(
            device,
            vk.EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            desc.fd,
            &fd_props,
        );
        if (props_rc != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            _ = close_fd(desc.fd);
            return null;
        }
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetImageMemoryRequirements(device, image, &requirements);
        const type_bits = requirements.memory_type_bits & fd_props.memory_type_bits;
        const type_index = self.find_memory_type(type_bits, 0) orelse {
            self.dfns.vkDestroyImage(device, image, null);
            _ = close_fd(desc.fd);
            return null;
        };
        const dedicated = vk.MemoryDedicatedAllocateInfo{ .image = image };
        const import_info = vk.ImportMemoryFdInfoKHR{ .p_next = &dedicated, .fd = desc.fd };
        const alloc_info = vk.MemoryAllocateInfo{
            .p_next = &import_info,
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        var memory: vk.DeviceMemory = vk.NULL_HANDLE;
        if (self.dfns.vkAllocateMemory(device, &alloc_info, null, &memory) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            _ = close_fd(desc.fd);
            return null;
        }
        // From here the fd belongs to the allocation; freeing the memory
        // closes it, so failure paths must not close it again.
        if (self.dfns.vkBindImageMemory(device, image, memory, 0) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }
        const conv_chain = vk.SamplerYcbcrConversionInfo{ .conversion = self.ycbcr_conversion };
        const view_info = vk.ImageViewCreateInfo{
            .p_next = &conv_chain,
            .image = image,
            .format = vk.FORMAT_G8_B8R8_2PLANE_420_UNORM,
        };
        var view: vk.ImageView = vk.NULL_HANDLE;
        if (self.dfns.vkCreateImageView(device, &view_info, null, &view) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }
        // The producer is no Vulkan queue: ownership is acquired from the
        // foreign family while the layout moves to shader-read, before any
        // draw samples the planes.
        if (!self.acquire_dmabuf_image(image)) {
            self.dfns.vkDestroyImageView(device, view, null);
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }

        var out = FrameSurface{
            .format = .dmabuf_nv12,
            .width = desc.width,
            .height = desc.height,
            .stride = desc.strides[0],
            .pixels = @ptrCast(&shared_frame_pixel),
            .chroma_stride = desc.strides[1],
        };
        out.bind(self);
        out.state.luma = .{ .image = image, .memory = memory, .view = view };
        // The producer finished writing before exporting; the frame is
        // sampleable from the first import.
        out.state.uploaded = true;
        self.hold_unclaimed(&out);
        return out;
    }

    // Synchronous like submit_frame_upload: surface creation runs at producer
    // pace, and the wait keeps the one upload command buffer reusable.
    fn acquire_dmabuf_image(self: *Renderer, image: vk.Image) bool {
        std.debug.assert(image != vk.NULL_HANDLE);
        const cmd = self.upload_cmd orelse return false;
        _ = self.dfns.vkResetCommandBuffer(cmd, 0);
        const begin = vk.CommandBufferBeginInfo{};
        _ = self.dfns.vkBeginCommandBuffer(cmd, &begin);
        const barrier = vk.ImageMemoryBarrier{
            .src_access_mask = 0,
            .dst_access_mask = vk.ACCESS_SHADER_READ_BIT,
            .old_layout = vk.IMAGE_LAYOUT_UNDEFINED,
            .new_layout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .src_queue_family_index = vk.QUEUE_FAMILY_FOREIGN_EXT,
            .dst_queue_family_index = self.queue_family,
            .image = image,
        };
        const one: [*]const vk.ImageMemoryBarrier = @ptrCast(&barrier);
        self.dfns.vkCmdPipelineBarrier(
            cmd,
            vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT,
            vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
            0,
            0,
            null,
            0,
            null,
            1,
            one,
        );
        _ = self.dfns.vkEndCommandBuffer(cmd);
        const submit = vk.SubmitInfo{ .command_buffers = @ptrCast(&cmd) };
        if (self.dfns.vkQueueSubmit(self.queue.?, 1, @ptrCast(&submit), vk.NULL_HANDLE) !=
            vk.SUCCESS) return false;
        _ = self.dfns.vkQueueWaitIdle(self.queue.?);
        return true;
    }

    pub fn ahb_supported(self: *const Renderer) bool {
        return self.ahb_capable;
    }

    // Wraps a decoder's AHardwareBuffer as a sampled multiplanar image: no copy is
    // made, the image aliases the buffer's memory for the surface's lifetime. The
    // caller keeps its own AHardwareBuffer reference; this acquires none, so the
    // buffer must outlive the surface. width/height are the luma extent in pixels.
    pub fn create_ahb_nv12_surface(
        self: *Renderer,
        buffer: *anyopaque,
        width: u32,
        height: u32,
    ) ?FrameSurface {
        if (!self.ahb_capable) return null;
        std.debug.assert(width > 0);
        std.debug.assert(height > 0);
        std.debug.assert(width <= MAX_FRAME_DIM);
        std.debug.assert(height <= MAX_FRAME_DIM);
        std.debug.assert(width % 2 == 0);
        std.debug.assert(height % 2 == 0);
        const device = self.device.?;
        const ahb: *vk.AHardwareBuffer = @ptrCast(buffer);

        // The driver dictates the import size, accepting memory types, and pixel
        // format (a concrete VkFormat, or an opaque external one to sample raw).
        var fmt_props = vk.AndroidHardwareBufferFormatPropertiesANDROID{};
        var props = vk.AndroidHardwareBufferPropertiesANDROID{ .p_next = &fmt_props };
        const get_props = self.fn_ahb_props.?;
        if (get_props(device, ahb, &props) != vk.SUCCESS) return null;
        if (!self.ensure_ahb_ycbcr(&fmt_props)) return null;
        // One immutable ycbcr sampler per renderer: a buffer in a different
        // external format would need a different one, which this does not carry.
        std.debug.assert(fmt_props.external_format == self.ahb_external_format);

        const is_external = fmt_props.external_format != 0;
        const ext_format = vk.ExternalFormatANDROID{ .external_format = fmt_props.external_format };
        const external_info = vk.ExternalMemoryImageCreateInfo{
            .p_next = if (is_external) @as(?*const anyopaque, &ext_format) else null,
            .handle_types = vk.EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT,
        };
        const image_info = vk.ImageCreateInfo{
            .p_next = &external_info,
            .format = fmt_props.format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .tiling = vk.IMAGE_TILING_OPTIMAL,
            .usage = vk.IMAGE_USAGE_SAMPLED_BIT,
        };
        var image: vk.Image = vk.NULL_HANDLE;
        if (self.dfns.vkCreateImage(device, &image_info, null, &image) != vk.SUCCESS) return null;

        const type_index = self.find_memory_type(props.memory_type_bits, 0) orelse {
            self.dfns.vkDestroyImage(device, image, null);
            return null;
        };
        // Importing an AHardwareBuffer requires a dedicated allocation bound to
        // this exact image; the import chains onto it.
        const import_info = vk.ImportAndroidHardwareBufferInfoANDROID{ .buffer = ahb };
        const dedicated = vk.MemoryDedicatedAllocateInfo{ .p_next = &import_info, .image = image };
        const alloc_info = vk.MemoryAllocateInfo{
            .p_next = &dedicated,
            .allocation_size = props.allocation_size,
            .memory_type_index = type_index,
        };
        var memory: vk.DeviceMemory = vk.NULL_HANDLE;
        if (self.dfns.vkAllocateMemory(device, &alloc_info, null, &memory) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            return null;
        }
        if (self.dfns.vkBindImageMemory(device, image, memory, 0) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }
        const conv_chain = vk.SamplerYcbcrConversionInfo{ .conversion = self.ycbcr_conversion };
        const view_info = vk.ImageViewCreateInfo{
            .p_next = &conv_chain,
            .image = image,
            .format = fmt_props.format,
        };
        var view: vk.ImageView = vk.NULL_HANDLE;
        if (self.dfns.vkCreateImageView(device, &view_info, null, &view) != vk.SUCCESS) {
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }
        // The producer is no Vulkan queue: ownership moves from the foreign
        // family to ours and the layout to shader-read before any draw samples it.
        if (!self.acquire_dmabuf_image(image)) {
            self.dfns.vkDestroyImageView(device, view, null);
            self.dfns.vkDestroyImage(device, image, null);
            self.dfns.vkFreeMemory(device, memory, null);
            return null;
        }
        var out = FrameSurface{
            .format = .ahb_nv12,
            .width = width,
            .height = height,
            .stride = width,
            .pixels = @ptrCast(&shared_frame_pixel),
            .chroma_stride = width,
        };
        out.bind(self);
        out.state.luma = .{ .image = image, .memory = memory, .view = view };
        out.state.uploaded = true;
        self.hold_unclaimed(&out);
        return out;
    }

    // Builds the renderer's one ycbcr conversion + pipeline from the first
    // buffer's reported format (concrete or external), the dmabuf path's deferred
    // twin: Android cannot bake a fixed format up front because the producer's
    // layout is unknown until a real buffer arrives.
    fn ensure_ahb_ycbcr(
        self: *Renderer,
        fmt_props: *const vk.AndroidHardwareBufferFormatPropertiesANDROID,
    ) bool {
        std.debug.assert(self.ahb_capable);
        if (self.ycbcr_ready) return true;
        var conv_info = vk.SamplerYcbcrConversionCreateInfo{
            .format = fmt_props.format,
            .ycbcr_model = fmt_props.suggested_ycbcr_model,
            .ycbcr_range = fmt_props.suggested_ycbcr_range,
            .components = fmt_props.sampler_ycbcr_conversion_components,
            .x_chroma_offset = fmt_props.suggested_x_chroma_offset,
            .y_chroma_offset = fmt_props.suggested_y_chroma_offset,
        };
        const ext_format = vk.ExternalFormatANDROID{ .external_format = fmt_props.external_format };
        if (fmt_props.external_format != 0) conv_info.p_next = &ext_format;
        const vert_code = clip_mode_shaders(self.clip_mode).frame_vert;
        const vert = self.make_shader_module(vert_code) catch return false;
        defer self.dfns.vkDestroyShaderModule(self.device.?, vert, null);
        self.build_ycbcr_pipeline(vert, &conv_info) catch return false;
        std.debug.assert(self.ycbcr_pipeline != vk.NULL_HANDLE); // built before any import samples it
        self.ahb_external_format = fmt_props.external_format;
        self.ycbcr_ready = true;
        return true;
    }

    // Copies the caller's NV12 planes through the surface's staging buffer into
    // its images. Call only while the surface is available(): with no ref held
    // by the mailbox or the GPU ring, nothing in flight samples the planes.
    pub fn update_shared_nv12_surface(
        self: *Renderer,
        surface: *FrameSurface,
        y: [*]const u8,
        y_stride: u32,
        uv: [*]const u8,
        uv_stride: u32,
    ) bool {
        std.debug.assert(surface.format == .shared_nv12);
        std.debug.assert(surface.width > 0);
        std.debug.assert(surface.height > 0);
        std.debug.assert(y_stride >= surface.width);
        std.debug.assert(uv_stride >= surface.width);
        if (surface.state.generation != self.generation) return false; // made on another device
        const mapped = surface.state.staging_mapped orelse return false;
        const luma_bytes = @as(usize, surface.width) * surface.height;
        copy_frame_rows(mapped, y, y_stride, surface.width, surface.height);
        copy_frame_rows(mapped + luma_bytes, uv, uv_stride, surface.width, surface.height / 2);
        return self.submit_frame_upload(surface);
    }

    pub const Nv12Textures = struct {
        luma: *anyopaque,
        chroma: ?*anyopaque,
        cv_luma: *anyopaque,
        cv_chroma: ?*anyopaque,
        width: u32,
        height: u32,
    };

    // The shared facade keeps the macOS import name; this backend accepts the
    // FrameSurface formats and returns stable pointers to their plane views
    // (the atlas get_texture convention). cv_luma carries the surface for the
    // ring's release accounting.
    pub fn import_nv12(self: *Renderer, pixel_buffer: *anyopaque) ?Nv12Textures {
        const surface: *FrameSurface = @ptrCast(@alignCast(pixel_buffer));
        std.debug.assert(surface.width > 0);
        std.debug.assert(surface.height > 0);
        // Made on a renderer torn down since: its planes are gone and an outside buffer cannot
        // be bound again here. A CPU-fed surface forgets them and makes new ones below.
        if (surface.lost()) return null;
        if (surface.state.generation != 0 and surface.state.generation != self.generation) {
            if (surface.made_live()) return null; // another window's: not this device's to draw
            surface.forget_gpu();
        }
        const textures = switch (surface.format) {
            .bgra => self.import_bgra(surface),
            .nv12 => self.import_nv12_surface(surface),
            .shared_nv12 => import_shared_nv12_surface(surface),
            .dmabuf_nv12 => import_dmabuf_surface(surface),
            .ahb_nv12 => import_ahb_surface(surface),
        } orelse return null;
        // The planes are this device's now: held so the teardown destroys them with it. A
        // surface the full table cannot hold is not drawn, and a CPU-fed one gives its planes
        // back now rather than leave them where no teardown finds them.
        self.claim(surface);
        if (!self.track_surface(surface)) {
            release_surface(@ptrCast(surface));
            switch (surface.format) {
                .bgra, .nv12 => surface.drop_gpu(),
                .shared_nv12, .dmabuf_nv12, .ahb_nv12 => self.hold_unclaimed(surface),
            }
            return null;
        }
        return textures;
    }

    pub fn flush_texture_cache(self: *Renderer) void {
        _ = self;
    }

    pub fn release_cv_texture(ref: *anyopaque) void {
        const surface: *FrameSurface = @ptrCast(@alignCast(ref));
        const old = surface.state.refs.fetchSub(1, .acq_rel);
        std.debug.assert(old > 1);
    }

    pub fn retain_surface(pixel_buffer: *anyopaque) void {
        const surface: *FrameSurface = @ptrCast(@alignCast(pixel_buffer));
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
    }

    pub fn release_surface(pixel_buffer: *anyopaque) void {
        const surface: *FrameSurface = @ptrCast(@alignCast(pixel_buffer));
        const old = surface.state.refs.fetchSub(1, .acq_rel);
        std.debug.assert(old > 1);
    }

    fn import_bgra(self: *Renderer, surface: *FrameSurface) ?Nv12Textures {
        std.debug.assert(surface.stride >= surface.width * 4);
        if (!self.ensure_frame_planes(surface)) return null;
        const mapped = surface.state.staging_mapped orelse return null;
        copy_frame_rows(
            mapped,
            surface.pixels,
            surface.stride,
            surface.width * 4,
            surface.height,
        );
        if (!self.submit_frame_upload(surface)) return null;
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
        return .{
            .luma = @ptrCast(&surface.state.luma.view),
            .chroma = null,
            .cv_luma = @ptrCast(surface),
            .cv_chroma = null,
            .width = surface.width,
            .height = surface.height,
        };
    }

    // Static RGBA image textures (the ImageSource path).
    // Reuses the bgra frame plane + staging upload, but as a one-shot texture with no
    // video ring / refcount: create once, sample forever, destroy on drop.

    // Upload BGRA pixels into a new GPU texture and return an opaque handle. Pixels are
    // only read during this call, so the caller may free them afterward.
    pub fn create_image_texture(self: *Renderer, bgra: []const u8, width: u32, height: u32) ?*anyopaque {
        if (width == 0 or height == 0 or width > MAX_FRAME_DIM or height > MAX_FRAME_DIM) return null;
        if (bgra.len < @as(usize, width) * height * 4) return null;
        if (surface_slot(&self.frame_surfaces) == null) {
            self.warn_surfaces_full();
            return null;
        }
        const surface = std.heap.page_allocator.create(FrameSurface) catch return null;
        surface.* = FrameSurface.init_bgra(width, height, width * 4, bgra.ptr);
        if (!self.ensure_frame_planes(surface)) {
            std.heap.page_allocator.destroy(surface);
            return null;
        }
        const mapped = surface.state.staging_mapped orelse {
            surface.deinit();
            std.heap.page_allocator.destroy(surface);
            return null;
        };
        copy_frame_rows(mapped, surface.pixels, surface.stride, surface.width * 4, surface.height);
        if (!self.submit_frame_upload(surface)) {
            surface.deinit();
            std.heap.page_allocator.destroy(surface);
            return null;
        }
        if (!self.track_surface(surface)) {
            surface.drop_gpu();
            std.heap.page_allocator.destroy(surface);
            return null;
        }
        return @ptrCast(surface);
    }

    // Whether an image texture's device is gone (its renderer was torn down): the handle is
    // left with no GPU side, for its owner to drop and make again.
    pub fn image_texture_lost(handle: *anyopaque) bool {
        const surface: *const FrameSurface = @ptrCast(@alignCast(handle));
        return !surface.made_live();
    }

    // Every frame surface with planes on this device, its GPU side destroyed while the device
    // still is, each left lost for its owner.
    fn lose_frame_surfaces(self: *Renderer) void {
        for (&self.frame_surfaces) |*slot| {
            const surface = slot.* orelse continue;
            std.debug.assert(surface.state.renderer == self);
            surface.drop_gpu();
            std.debug.assert(surface.state.renderer == null);
            slot.* = null;
        }
    }

    // Holds a surface with planes on this device, once. False when every slot is taken: the
    // caller then draws nothing rather than leave planes the teardown would not destroy.
    fn track_surface(self: *Renderer, surface: *FrameSurface) bool {
        std.debug.assert(surface.state.renderer == self);
        if (surface_find(&self.frame_surfaces, surface) != null) return true;
        const slot = surface_slot(&self.frame_surfaces) orelse {
            self.warn_surfaces_full();
            return false;
        };
        self.frame_surfaces[slot] = surface;
        return true;
    }

    fn untrack_surface(self: *Renderer, surface: *const FrameSurface) void {
        self.claim(surface);
        const slot = surface_find(&self.frame_surfaces, surface) orelse return;
        self.frame_surfaces[slot] = null;
    }

    // An outside-buffer surface made here, held by its plane handles until a draw or its
    // owner's deinit hands over its address. Full, it warns: those planes then go only with
    // their owner's deinit.
    fn hold_unclaimed(self: *Renderer, surface: *const FrameSurface) void {
        std.debug.assert(surface.state.generation == self.generation);
        std.debug.assert(surface.state.luma.image != vk.NULL_HANDLE);
        for (&self.unclaimed) |*slot| if (slot.* == null) {
            slot.* = PlaneSet.of(surface);
            return;
        };
        self.warn_unclaimed_full();
    }

    fn warn_unclaimed_full(self: *Renderer) void {
        if (self.unclaimed_full_warned) return;
        self.unclaimed_full_warned = true;
        std.log.warn("zigui: {d} outside-buffer frames were made and not drawn yet, the most a " ++
            "renderer keeps; the next ones are freed only by their owner's deinit", .{
            UNCLAIMED_MAX,
        });
    }

    // The surface's planes are held by address from now on (or destroyed with it): no longer
    // by handle.
    fn claim(self: *Renderer, surface: *const FrameSurface) void {
        const image = surface.state.luma.image;
        if (image == vk.NULL_HANDLE) return;
        for (&self.unclaimed) |*slot| if (slot.*) |set| if (set.luma.image == image) {
            slot.* = null;
            return;
        };
    }

    // The planes of outside-buffer surfaces never drawn, destroyed with the device.
    fn lose_unclaimed(self: *Renderer) void {
        const device = self.device orelse return;
        for (&self.unclaimed) |*slot| {
            var set = slot.* orelse continue;
            destroy_frame_plane(self, &set.luma);
            destroy_frame_plane(self, &set.chroma);
            if (set.staging != vk.NULL_HANDLE) self.dfns.vkDestroyBuffer(device, set.staging, null);
            if (set.staging_memory != vk.NULL_HANDLE)
                self.dfns.vkFreeMemory(device, set.staging_memory, null);
            slot.* = null;
        }
    }

    fn warn_surfaces_full(self: *Renderer) void {
        if (self.surfaces_full_warned) return;
        self.surfaces_full_warned = true;
        std.log.warn("zigui: {d} images and frames are on screen at once, the most a renderer " ++
            "holds; more draw nothing", .{FRAME_SURFACES_MAX});
    }

    // The sampleable texture handle for primitives.Frame.tex.
    pub fn image_texture_view(handle: *anyopaque) *anyopaque {
        const surface: *FrameSurface = @ptrCast(@alignCast(handle));
        return @ptrCast(&surface.state.luma.view);
    }

    // Destroys an image texture, or, when it was lost with its device, frees only the handle:
    // there is no GPU side left, and no other device to touch.
    pub fn destroy_image_texture(handle: *anyopaque) void {
        const surface: *FrameSurface = @ptrCast(@alignCast(handle));
        surface.deinit(); // untracks it; a lost one has no GPU side left to destroy
        std.debug.assert(surface.state.renderer == null);
        std.heap.page_allocator.destroy(surface);
    }

    fn import_nv12_surface(self: *Renderer, surface: *FrameSurface) ?Nv12Textures {
        std.debug.assert(surface.width % 2 == 0);
        std.debug.assert(surface.height % 2 == 0);
        std.debug.assert(surface.stride >= surface.width);
        std.debug.assert(surface.chroma_stride >= surface.width);
        const uv = surface.chroma_pixels orelse return null;
        if (!self.ensure_frame_planes(surface)) return null;
        const mapped = surface.state.staging_mapped orelse return null;
        const luma_bytes = @as(usize, surface.width) * surface.height;
        copy_frame_rows(mapped, surface.pixels, surface.stride, surface.width, surface.height);
        copy_frame_rows(
            mapped + luma_bytes,
            uv,
            surface.chroma_stride,
            surface.width,
            surface.height / 2,
        );
        if (!self.submit_frame_upload(surface)) return null;
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
        return .{
            .luma = @ptrCast(&surface.state.luma.view),
            .chroma = @ptrCast(&surface.state.chroma.view),
            .cv_luma = @ptrCast(surface),
            .cv_chroma = null,
            .width = surface.width,
            .height = surface.height,
        };
    }

    // The dmabuf image needs no chroma pointer: its single ycbcr view covers
    // both planes. The encode recognizes the surface by walking back from
    // the luma view pointer (frame_surface_of) and picks the ycbcr pipeline.
    fn import_dmabuf_surface(surface: *FrameSurface) ?Nv12Textures {
        std.debug.assert(surface.format == .dmabuf_nv12);
        std.debug.assert(surface.state.uploaded);
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
        return .{
            .luma = @ptrCast(&surface.state.luma.view),
            .chroma = null,
            .cv_luma = @ptrCast(surface),
            .cv_chroma = null,
            .width = surface.width,
            .height = surface.height,
        };
    }

    // The AHardwareBuffer image, like the dmabuf one, presents both planes through
    // a single ycbcr view; the encode routes it by the .ahb_nv12 tag.
    fn import_ahb_surface(surface: *FrameSurface) ?Nv12Textures {
        std.debug.assert(surface.format == .ahb_nv12);
        std.debug.assert(surface.state.uploaded);
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
        return .{
            .luma = @ptrCast(&surface.state.luma.view),
            .chroma = null,
            .cv_luma = @ptrCast(surface),
            .cv_chroma = null,
            .width = surface.width,
            .height = surface.height,
        };
    }

    fn import_shared_nv12_surface(surface: *FrameSurface) ?Nv12Textures {
        std.debug.assert(surface.format == .shared_nv12);
        std.debug.assert(surface.width % 2 == 0);
        // Never updated means the planes still sit in UNDEFINED layout; a draw
        // sampling them would be invalid, so the import reports no frame.
        if (!surface.state.uploaded) return null;
        const old = surface.state.refs.fetchAdd(1, .acq_rel);
        std.debug.assert(old >= 1);
        return .{
            .luma = @ptrCast(&surface.state.luma.view),
            .chroma = @ptrCast(&surface.state.chroma.view),
            .cv_luma = @ptrCast(surface),
            .cv_chroma = null,
            .width = surface.width,
            .height = surface.height,
        };
    }

    // Lazily creates the surface's plane images and staging buffer (the d3d11
    // ensure_* convention): bgra gets one full-size plane, nv12 an R8 luma plus
    // a half-size RG8 chroma. Commits nothing on failure so a retry can run.
    fn ensure_frame_planes(self: *Renderer, surface: *FrameSurface) bool {
        if (surface.state.staging_mapped != null) return true;
        surface.bind(self);
        const w = surface.width;
        const h = surface.height;
        const ok = switch (surface.format) {
            .bgra => self.create_frame_plane(
                &surface.state.luma,
                w,
                h,
                vk.FORMAT_B8G8R8A8_UNORM,
            ),
            .nv12, .shared_nv12 => self.create_frame_plane(
                &surface.state.luma,
                w,
                h,
                vk.FORMAT_R8_UNORM,
            ) and self.create_frame_plane(
                &surface.state.chroma,
                w / 2,
                h / 2,
                vk.FORMAT_R8G8_UNORM,
            ),
            // A dmabuf or AHardwareBuffer surface owns its imported image from
            // creation and never stages.
            .dmabuf_nv12, .ahb_nv12 => unreachable,
        };
        const staging_bytes: usize = switch (surface.format) {
            .bgra => @as(usize, w) * h * 4,
            .nv12, .shared_nv12 => @as(usize, w) * h * 3 / 2,
            .dmabuf_nv12, .ahb_nv12 => unreachable,
        };
        if (!ok or !self.create_frame_staging(&surface.state, staging_bytes)) {
            destroy_frame_plane(self, &surface.state.luma);
            destroy_frame_plane(self, &surface.state.chroma);
            return false;
        }
        return true;
    }

    fn create_frame_plane(self: *Renderer, plane: *FramePlane, w: u32, h: u32, format: u32) bool {
        std.debug.assert(plane.image == vk.NULL_HANDLE);
        std.debug.assert(w > 0);
        std.debug.assert(h > 0);
        const device = self.device orelse return false;
        const info = vk.ImageCreateInfo{
            .format = format,
            .extent = .{ .width = w, .height = h, .depth = 1 },
        };
        if (self.dfns.vkCreateImage(device, &info, null, &plane.image) != vk.SUCCESS)
            return false;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetImageMemoryRequirements(device, plane.image, &requirements);
        const type_index = self.find_memory_type(
            requirements.memory_type_bits,
            vk.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
        ) orelse return false;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(device, &alloc, null, &plane.memory) != vk.SUCCESS)
            return false;
        if (self.dfns.vkBindImageMemory(device, plane.image, plane.memory, 0) != vk.SUCCESS)
            return false;
        const view_info = vk.ImageViewCreateInfo{ .image = plane.image, .format = format };
        return self.dfns.vkCreateImageView(device, &view_info, null, &plane.view) == vk.SUCCESS;
    }

    fn create_frame_staging(self: *Renderer, state: *FrameSurfaceState, size: usize) bool {
        std.debug.assert(state.staging == vk.NULL_HANDLE);
        std.debug.assert(size > 0);
        const device = self.device orelse return false;
        const info = vk.BufferCreateInfo{
            .size = size,
            .usage = vk.BUFFER_USAGE_TRANSFER_SRC_BIT,
        };
        if (self.dfns.vkCreateBuffer(device, &info, null, &state.staging) != vk.SUCCESS)
            return false;
        var requirements: vk.MemoryRequirements = undefined;
        self.dfns.vkGetBufferMemoryRequirements(device, state.staging, &requirements);
        const wanted = vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const type_index = self.find_memory_type(requirements.memory_type_bits, wanted) orelse
            return false;
        const alloc = vk.MemoryAllocateInfo{
            .allocation_size = requirements.size,
            .memory_type_index = type_index,
        };
        if (self.dfns.vkAllocateMemory(device, &alloc, null, &state.staging_memory) != vk.SUCCESS)
            return false;
        if (self.dfns.vkBindBufferMemory(device, state.staging, state.staging_memory, 0) !=
            vk.SUCCESS) return false;
        var mapped: *anyopaque = undefined;
        if (self.dfns.vkMapMemory(device, state.staging_memory, 0, size, 0, &mapped) !=
            vk.SUCCESS) return false;
        state.staging_mapped = @ptrCast(@alignCast(mapped));
        return true;
    }

    // Records the staged planes into the surface's images and waits the queue.
    // Synchronous is correct here: callers run at producer pace (one video
    // frame, not one paint), and the wait is what lets the next write reuse
    // the staging buffer without a fence per surface.
    fn submit_frame_upload(self: *Renderer, surface: *FrameSurface) bool {
        const cmd = self.upload_cmd orelse return false;
        std.debug.assert(surface.state.staging != vk.NULL_HANDLE);
        std.debug.assert(surface.state.luma.image != vk.NULL_HANDLE);
        _ = self.dfns.vkResetCommandBuffer(cmd, 0);
        const begin = vk.CommandBufferBeginInfo{};
        _ = self.dfns.vkBeginCommandBuffer(cmd, &begin);

        const uploaded = surface.state.uploaded;
        self.frame_plane_barrier(cmd, &surface.state.luma, uploaded, true);
        const luma_copy = vk.BufferImageCopy{
            .image_offset = .{},
            .image_extent = .{ .width = surface.width, .height = surface.height, .depth = 1 },
        };
        self.dfns.vkCmdCopyBufferToImage(
            cmd,
            surface.state.staging,
            surface.state.luma.image,
            vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            1,
            @ptrCast(&luma_copy),
        );
        self.frame_plane_barrier(cmd, &surface.state.luma, uploaded, false);

        if (surface.format != .bgra) {
            std.debug.assert(surface.state.chroma.image != vk.NULL_HANDLE);
            self.frame_plane_barrier(cmd, &surface.state.chroma, uploaded, true);
            const chroma_copy = vk.BufferImageCopy{
                .buffer_offset = @as(u64, surface.width) * surface.height,
                .image_offset = .{},
                .image_extent = .{
                    .width = surface.width / 2,
                    .height = surface.height / 2,
                    .depth = 1,
                },
            };
            self.dfns.vkCmdCopyBufferToImage(
                cmd,
                surface.state.staging,
                surface.state.chroma.image,
                vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                1,
                @ptrCast(&chroma_copy),
            );
            self.frame_plane_barrier(cmd, &surface.state.chroma, uploaded, false);
        }
        _ = self.dfns.vkEndCommandBuffer(cmd);

        const submit = vk.SubmitInfo{ .command_buffers = @ptrCast(&cmd) };
        if (self.dfns.vkQueueSubmit(self.queue.?, 1, @ptrCast(&submit), vk.NULL_HANDLE) !=
            vk.SUCCESS) return false;
        _ = self.dfns.vkQueueWaitIdle(self.queue.?);
        surface.state.uploaded = true;
        return true;
    }

    fn frame_plane_barrier(
        self: *Renderer,
        cmd: *vk.CommandBuffer,
        plane: *const FramePlane,
        uploaded: bool,
        to_transfer: bool,
    ) void {
        std.debug.assert(plane.image != vk.NULL_HANDLE);
        const old_layout: u32 = if (!to_transfer)
            vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
        else if (uploaded)
            vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        else
            vk.IMAGE_LAYOUT_UNDEFINED;
        const b = vk.ImageMemoryBarrier{
            .src_access_mask = if (to_transfer) 0 else vk.ACCESS_TRANSFER_WRITE_BIT,
            .dst_access_mask = if (to_transfer)
                vk.ACCESS_TRANSFER_WRITE_BIT
            else
                vk.ACCESS_SHADER_READ_BIT,
            .old_layout = old_layout,
            .new_layout = if (to_transfer)
                vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
            else
                vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .image = plane.image,
        };
        const src_stage = if (to_transfer)
            vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT | vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT
        else
            vk.PIPELINE_STAGE_TRANSFER_BIT;
        const dst_stage = if (to_transfer)
            vk.PIPELINE_STAGE_TRANSFER_BIT
        else
            vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
        const one: [*]const vk.ImageMemoryBarrier = @ptrCast(&b);
        self.dfns.vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 0, null, 0, null, 1, one);
    }
};

extern "c" fn close(fd: c_int) c_int;

fn close_fd(fd: i32) c_int {
    std.debug.assert(fd >= 0);
    return close(fd);
}

// Packs `rows` rows of `row_bytes` from a strided source into a tight
// destination (the staging layout vkCmdCopyBufferToImage expects with
// buffer_row_length 0).
fn copy_frame_rows(
    dst: [*]u8,
    src: [*]const u8,
    src_stride: u32,
    row_bytes: u32,
    rows: u32,
) void {
    std.debug.assert(src_stride >= row_bytes);
    std.debug.assert(rows <= MAX_FRAME_DIM);
    var row: u32 = 0;
    while (row < rows) : (row += 1) {
        const dst_at = @as(usize, row) * row_bytes;
        const src_at = @as(usize, row) * src_stride;
        @memcpy(dst[dst_at .. dst_at + row_bytes], src[src_at .. src_at + row_bytes]);
    }
}

test "frame surfaces take free slots up to the cap and are found to be released" {
    var slots: SurfaceSlots = @splat(null);
    var surfaces: [FRAME_SURFACES_MAX]FrameSurface = undefined;
    for (&surfaces, 0..) |*surface, i| {
        const slot = surface_slot(&slots).?;
        try std.testing.expectEqual(i, slot);
        slots[slot] = surface;
    }
    // Full: a new one is refused rather than grow the table.
    try std.testing.expectEqual(@as(?usize, null), surface_slot(&slots));
    try std.testing.expectEqual(@as(?usize, 7), surface_find(&slots, &surfaces[7]));
    slots[7] = null;
    try std.testing.expectEqual(@as(?usize, 7), surface_slot(&slots));
    try std.testing.expectEqual(@as(?usize, null), surface_find(&slots, &surfaces[7]));
}

test "a lost outside-buffer surface stays lost; a CPU-fed one is never lost" {
    var pixels: [16]u8 = @splat(0);
    const cpu = FrameSurface.init_bgra(2, 2, 8, &pixels);
    try std.testing.expect(!cpu.lost());
    var outside = FrameSurface.init_bgra(2, 2, 8, &pixels);
    outside.format = .ahb_nv12; // bound to an AHardwareBuffer, its renderer gone
    try std.testing.expect(outside.lost());
}

test "an image texture whose renderer was torn down reads as lost" {
    var pixels: [16]u8 = @splat(0);
    var surface = FrameSurface.init_bgra(2, 2, 8, &pixels);
    // Torn down (lose_frame_surfaces clears it), or never made on a device: lost.
    try std.testing.expect(surface.state.renderer == null);
    try std.testing.expect(Renderer.image_texture_lost(@ptrCast(&surface)));
}

test "the swapchain composites opaque where it can, else as the window says, else as offered" {
    const R = Renderer;
    const all = vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR | vk.COMPOSITE_ALPHA_INHERIT_BIT_KHR |
        vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR;
    try std.testing.expectEqual(vk.COMPOSITE_ALPHA_OPAQUE_BIT_KHR, R.composite_alpha(all));
    // What the Android emulator's surface offers.
    const inherit = vk.COMPOSITE_ALPHA_INHERIT_BIT_KHR;
    try std.testing.expectEqual(inherit, R.composite_alpha(inherit));
    const pre_post = vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR |
        vk.COMPOSITE_ALPHA_POST_MULTIPLIED_BIT_KHR;
    const pre = vk.COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR;
    try std.testing.expectEqual(pre, R.composite_alpha(pre_post));
}

test "a renderer's generation is alive until it is given back, and a surface reads lost after" {
    const gen = take_generation().?;
    try std.testing.expect(generation_live(gen));
    var pixels: [16]u8 = @splat(0);
    var outside = FrameSurface.init_bgra(2, 2, 8, &pixels);
    outside.format = .ahb_nv12;
    outside.state.generation = gen; // made by that renderer, never drawn
    try std.testing.expect(!outside.lost());
    drop_generation(gen);
    // The renderer is gone (its storage may hold a new one): the surface knows from its number.
    try std.testing.expect(outside.lost());
    try std.testing.expect(!generation_live(gen));
    const next = take_generation().?;
    defer drop_generation(next);
    try std.testing.expect(next != gen);
    try std.testing.expect(outside.lost());
    // Its deinit only forgets the handles; nothing of that device is touched.
    outside.deinit();
    try std.testing.expect(outside.state.renderer == null);
}

test "a renderer past the live table fails to start, and the next after a free slot starts" {
    var taken: [LIVE_RENDERERS_MAX]u64 = undefined;
    var n: usize = 0;
    while (take_generation()) |gen| : (n += 1) taken[n] = gen;
    defer for (taken[0..n]) |gen| drop_generation(gen);
    try std.testing.expect(n <= LIVE_RENDERERS_MAX);
    try std.testing.expectEqual(@as(?u64, null), take_generation());
    drop_generation(taken[n - 1]);
    taken[n - 1] = take_generation().?; // a slot given back is taken again
}

test "android_extent keeps the caps unless the window really took another size or turn" {
    var caps = std.mem.zeroes(vk.SurfaceCapabilitiesKHR);
    caps.current_extent = .{ .width = 1080, .height = 2400 };
    caps.min_image_extent = .{ .width = 1, .height = 1 };
    caps.max_image_extent = .{ .width = 4096, .height = 4096 };
    const E = vk.Extent2D;
    const eq = struct {
        fn f(a: E, b: E) bool {
            return a.width == b.width and a.height == b.height;
        }
    }.f;
    const tall = E{ .width = 1080, .height = 2400 };
    try std.testing.expect(eq(Renderer.android_extent(caps, .{ 1080, 2400 }), tall));
    // A window turned under no transform: the caps have not followed, the window's size wins.
    const wide = E{ .width = 2400, .height = 1080 };
    try std.testing.expect(eq(Renderer.android_extent(caps, .{ 2400, 1080 }), wide));
    // A pre-rotated swapchain transposes the window: the caps are right.
    caps.current_transform = vk.SURFACE_TRANSFORM_ROTATE_90_BIT_KHR;
    try std.testing.expect(eq(Renderer.android_extent(caps, .{ 2400, 1080 }), tall));
    caps.current_transform = vk.SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    // A fold the caps have not caught up with: the window's size.
    const unfolded = E{ .width = 2208, .height = 1840 };
    try std.testing.expect(eq(Renderer.android_extent(caps, .{ 2208, 1840 }), unfolded));
    // Out of the surface's range: the caps.
    try std.testing.expect(eq(Renderer.android_extent(caps, .{ 5000, 1840 }), tall));
}

test "a frame laid out at another size waits a few frames at most for the layout" {
    var skipped: u8 = 0;
    const logical = vk.Extent2D{ .width = 1080, .height = 2400 };
    try std.testing.expect(!Renderer.skip_stale_layout(.{ 1080, 2400 }, logical, &skipped));
    for (0..Renderer.SKIPS_MAX) |_| {
        try std.testing.expect(Renderer.skip_stale_layout(.{ 2400, 1080 }, logical, &skipped));
    }
    // Then it is drawn anyway.
    try std.testing.expect(!Renderer.skip_stale_layout(.{ 2400, 1080 }, logical, &skipped));
    try std.testing.expectEqual(@as(u8, 0), skipped);
    const T = vk.SURFACE_TRANSFORM_ROTATE_90_BIT_KHR;
    try std.testing.expect(!Renderer.swapchain_moved(logical, T, logical, T));
    try std.testing.expect(Renderer.swapchain_moved(logical, 1, logical, T));
    // A window turned before its caps: its size does not fit the unturned swapchain.
    try std.testing.expect(!Renderer.window_fits(.{ 2400, 1080 }, logical, 1));
    try std.testing.expect(Renderer.window_fits(.{ 2400, 1080 }, logical, T));
    try std.testing.expect(Renderer.window_fits(.{ 1080, 2400 }, logical, 1));
}

test "a GPU without shaderClipDistance clips in the fragment stage and enables no feature" {
    const without: vk.PhysicalDeviceFeatures = .{};
    try std.testing.expectEqual(ClipMode.fragment, clip_mode_supported(&without));
    try std.testing.expectEqual(
        @as(vk.Bool32, 0),
        clip_mode_features(.fragment).shader_clip_distance,
    );
    try std.testing.expect(clip_mode_shaders(.fragment) == &fragment_clip_shaders);

    const with: vk.PhysicalDeviceFeatures = .{ .shader_clip_distance = 1 };
    try std.testing.expectEqual(ClipMode.clip_distance, clip_mode_supported(&with));
    try std.testing.expectEqual(
        @as(vk.Bool32, 1),
        clip_mode_features(.clip_distance).shader_clip_distance,
    );
    try std.testing.expect(clip_mode_shaders(.clip_distance) == &clip_distance_shaders);
}

test "every clipped stage has a fragment_clip build distinct from its clip distance one" {
    inline for (@typeInfo(ShaderSet).@"struct".field_names) |name| {
        const clip_distance = @field(clip_distance_shaders, name);
        const fragment = @field(fragment_clip_shaders, name);
        try std.testing.expect(clip_distance.len % 4 == 0);
        try std.testing.expect(fragment.len % 4 == 0);
        try std.testing.expect(!std.mem.eql(u8, clip_distance, fragment));
    }
}
