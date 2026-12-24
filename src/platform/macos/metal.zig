const std = @import("std");
const builtin = @import("builtin");
const display_link = @import("../../display_link.zig");
const debug = @import("../../debug.zig");
const frame_stats = @import("../../frame_stats.zig");
const objc = @import("objc.zig");
const primitives = @import("../../primitives.zig");
const layers = @import("../../render/layers.zig");

const Id = objc.Id;
const NSUInteger = objc.NSUInteger;
const Quad = primitives.Quad;
const MonochromeSprite = primitives.MonochromeSprite;
const PolychromeSprite = primitives.PolychromeSprite;
const Polyline = primitives.Polyline;
const LineSegment = primitives.LineSegment;
const RingChart = primitives.RingChart;
const Frame = primitives.Frame;
const Primitive = primitives.Primitive;

pub const MTLPixelFormat = struct {
    pub const R8Unorm: NSUInteger = 10; // NV12 luma plane
    pub const RG8Unorm: NSUInteger = 30; // NV12 chroma plane (Cb, Cr interleaved)
    pub const BGRA8Unorm: NSUInteger = 80;
};

// A CVPixelBuffer imported zero-copy as NV12. `luma`/`chroma` are the MTLTextures
// to sample; they stay valid only while `cv_luma`/`cv_chroma` (the owning CV refs)
// live, so the caller keeps those refs until the GPU is done, then releases them
// with release_cv_texture.
pub const Nv12Textures = struct {
    luma: *anyopaque,
    chroma: ?*anyopaque,
    cv_luma: *anyopaque,
    cv_chroma: ?*anyopaque,
    width: u32,
    height: u32,
};

pub const MTLLoadAction = struct {
    pub const Clear: NSUInteger = 2;
};

pub const MTLStoreAction = struct {
    pub const Store: NSUInteger = 1;
};

pub const MTLResourceOptions = struct {
    pub const StorageModeShared: NSUInteger = 0 << 4;
};

pub const MTLPrimitiveType = struct {
    pub const Triangle: NSUInteger = 3;
};

pub const MTLSamplerMinMagFilter = struct {
    pub const Linear: NSUInteger = 1;
};

pub const MTLTextureUsage = struct {
    pub const ShaderRead: NSUInteger = 1;
    pub const RenderTarget: NSUInteger = 4;
};

pub const MTLStorageMode = struct {
    pub const Shared: NSUInteger = 0;
    pub const Managed: NSUInteger = 1;
    pub const Private: NSUInteger = 2;
};

// iOS has no Managed storage (it aborts Metal validation); macOS keeps Managed so
// CPU-uploaded textures also work on discrete-GPU Intel machines.
const image_storage_mode: NSUInteger = if (builtin.os.tag == .ios)
    MTLStorageMode.Shared
else
    MTLStorageMode.Managed;

// Every supported Metal GPU allows at least 8192 per texture side.
const MAX_IMAGE_DIM: u32 = 8192;

// The backdrop blur runs at quarter res (sigma and memory shrink with it); the
// composite blit upsamples back. Factor 4 keeps a 12px full-res look via the
// shader's fixed sigma 3.
const BLUR_DOWNSAMPLE: NSUInteger = 4;

// Drawn frames without a blur/frost pass before the offscreen trio is released
// (~33 MB at 1200x800@2x); the next modal recreates it in its first frame.
const OFFSCREEN_IDLE_FRAMES: u32 = 8;

// Matches FrostUniform in ../ios/shaders.metal (48 bytes; the instanced array stride
// must agree, so the shader packs its float3).
const FrostUniform = extern struct {
    rect: [4]f32,
    viewport: [2]f32,
    corner: f32,
    tint: f32,
    strength: f32,
    tint_rgb: [3]f32,
};

comptime {
    std.debug.assert(@sizeOf(FrostUniform) == 48);
}

const MAX_FROST = layers.MAX_FROST;

pub const MTLClearColor = extern struct {
    red: f64,
    green: f64,
    blue: f64,
    alpha: f64,

    pub fn init(r: f64, g: f64, b: f64, a: f64) MTLClearColor {
        return .{ .red = r, .green = g, .blue = b, .alpha = a };
    }
};

const MTLScissorRect = extern struct {
    x: NSUInteger,
    y: NSUInteger,
    width: NSUInteger,
    height: NSUInteger,
};

const MTLRegion = extern struct {
    origin: extern struct { x: NSUInteger, y: NSUInteger, z: NSUInteger },
    size: extern struct { width: NSUInteger, height: NSUInteger, depth: NSUInteger },
};

// Quads and glyphs a frame starts with room for. A frame that needs more grows its buffer to
// the next power of two, up to the ceiling, instead of skipping a batch (which would blank a
// large view); only past the ceiling does a batch still drop for the frame.
const MAX_QUADS: u32 = 1024;
const MAX_SPRITES: u32 = 4096;
// Per frame in flight. A phone gets a quarter: two sets at the desktop ceilings would be
// 192 MiB of instances, past what iOS lets a foreground app keep.
const QUAD_CEIL: u32 = if (builtin.os.tag == .ios) 1 << 16 else 1 << 18; // 8 or 32 MiB
const SPRITE_CEIL: u32 = if (builtin.os.tag == .ios) 1 << 18 else 1 << 20; // 16 or 64 MiB
const MAX_COLOR_SPRITES = 256;
const MAX_POLYLINES = 1024;
const MAX_LINES = 1024;
const MAX_RINGS = 256;
const MAX_FRAMES = 8;

// Drawables the layer keeps in flight. Pinned (not left to the CAMetalLayer
// default) because the external-frame texture ring sizes itself off this to know
// when a slot is safe to overwrite; an unpinned value would silently break that.
// 2, not 3: rendering is dirty-gated (sparse frames), so double buffering saves a
// full-window drawable (~15 MB at 1200x800@2x) and nextDrawable rarely contends.
pub const max_frames_in_flight: NSUInteger = 2;

// A drawable presented with the transaction reaches the compositor only when CoreAnimation
// commits that transaction, from a main run-loop observer at this order. Until then it and
// the one on screen are both held, and with two drawables a nextDrawable on the main thread
// would wait out its 1 s timeout for a commit that can't run. So a frame presented in the
// transaction blocks further draws until an observer ordered right after the commit counts
// it; a skipped frame stays dirty and draws on the next tick.
const CA_COMMIT_ORDER: isize = 2_000_000;
const RUN_LOOP_BEFORE_WAITING: u64 = 1 << 5;
const RUN_LOOP_EXIT: u64 = 1 << 7;
var g_commit_epoch: u64 = 0;
var g_commit_observer: ?*anyopaque = null;

const RunLoopObserverFn = *const fn (?*anyopaque, u64, ?*anyopaque) callconv(.c) void;
extern "c" fn CFRunLoopGetMain() ?*anyopaque;
extern "c" fn CFRunLoopObserverCreate(
    allocator: ?*anyopaque,
    activities: u64,
    repeats: u8,
    order: isize,
    callout: RunLoopObserverFn,
    context: ?*anyopaque,
) ?*anyopaque;
extern "c" fn CFRunLoopAddObserver(rl: *anyopaque, observer: *anyopaque, mode: *anyopaque) void;
extern "c" var kCFRunLoopCommonModes: *anyopaque;

fn commit_observed(_: ?*anyopaque, activity: u64, _: ?*anyopaque) callconv(.c) void {
    std.debug.assert(activity & (RUN_LOOP_BEFORE_WAITING | RUN_LOOP_EXIT) != 0);
    g_commit_epoch +%= 1;
}

// Created once, on the first frame presented with a transaction; it lives as long as the
// main run loop does.
fn ensure_commit_observer() void {
    if (g_commit_observer != null) return;
    const main_loop = CFRunLoopGetMain() orelse return;
    const activities = RUN_LOOP_BEFORE_WAITING | RUN_LOOP_EXIT;
    const observer = CFRunLoopObserverCreate(
        null,
        activities,
        1,
        CA_COMMIT_ORDER + 1,
        &commit_observed,
        null,
    ) orelse return;
    CFRunLoopAddObserver(main_loop, observer, kCFRunLoopCommonModes);
    g_commit_observer = observer;
    std.debug.assert(g_commit_observer != null);
}

// How long a frame waits for the GPU to hand back its instance set before it is dropped and
// retried on the next vsync (still dirty), so a hung GPU never parks the main thread.
const FRAME_WAIT_NS: i64 = 250 * std.time.ns_per_ms;

// One frame's instance buffers. Each frame in flight writes its own set, so the CPU never
// rewrites what a frame still on the GPU reads.
const InstanceSet = struct {
    quads: Id,
    sprites: Id,
    color_sprites: Id,
    polylines: Id,
    lines: Id,
    rings: Id,
    viewport: Id,
    frames: Id,
    quad_cap: u32 = MAX_QUADS, // the quads `quads` holds; grows with fit_buffers
    sprite_cap: u32 = MAX_SPRITES, // the glyphs `sprites` holds; grows with fit_buffers

    const lengths = [8]NSUInteger{
        MAX_QUADS * @sizeOf(Quad),
        MAX_SPRITES * @sizeOf(MonochromeSprite),
        MAX_COLOR_SPRITES * @sizeOf(PolychromeSprite),
        MAX_POLYLINES * @sizeOf(Polyline),
        MAX_LINES * @sizeOf(LineSegment),
        MAX_RINGS * @sizeOf(RingChart),
        @sizeOf([2]f32),
        MAX_FRAMES * @sizeOf(FrameGpu),
    };

    fn init(device: Id) error{FailedToCreateBuffer}!InstanceSet {
        var buffers: [lengths.len]Id = undefined;
        for (lengths, 0..) |length, i| {
            buffers[i] = new_shared_buffer(device, length) orelse {
                for (buffers[0..i]) |buffer| objc.msg_send(void, buffer, "release", .{});
                return error.FailedToCreateBuffer;
            };
        }
        const set = InstanceSet{
            .quads = buffers[0],
            .sprites = buffers[1],
            .color_sprites = buffers[2],
            .polylines = buffers[3],
            .lines = buffers[4],
            .rings = buffers[5],
            .viewport = buffers[6],
            .frames = buffers[7],
        };
        std.debug.assert(set.quad_cap == MAX_QUADS);
        std.debug.assert(set.sprite_cap == MAX_SPRITES);
        return set;
    }

    fn deinit(self: *const InstanceSet) void {
        std.debug.assert(self.quad_cap >= MAX_QUADS);
        std.debug.assert(self.sprite_cap >= MAX_SPRITES);
        const buffers = [lengths.len]Id{
            self.quads, self.sprites, self.color_sprites, self.polylines,
            self.lines, self.rings,   self.viewport,      self.frames,
        };
        for (buffers) |buffer| objc.msg_send(void, buffer, "release", .{});
    }
};

fn new_shared_buffer(device: Id, length: NSUInteger) ?Id {
    std.debug.assert(length > 0);
    return objc.msg_send(?Id, device, "newBufferWithLength:options:", .{
        length,
        MTLResourceOptions.StorageModeShared,
    });
}

// Its address keys the frame semaphore a command buffer carries to its completion handler.
var frame_semaphore_key: u8 = 0;
const frame_completed_desc = objc.BlockDescriptor{ .size = @sizeOf(objc.Block) };
const frame_completed_block = objc.global_block(@ptrCast(&frame_completed), &frame_completed_desc);

// Runs on a Metal thread once the GPU is done with a frame: its instance set is free again.
fn frame_completed(block: *const objc.Block, command_buffer: Id) callconv(.c) void {
    std.debug.assert(block == &frame_completed_block);
    const key: *const anyopaque = &frame_semaphore_key;
    const semaphore = objc.objc_getAssociatedObject(command_buffer, key);
    // Returning quietly would strand a set: every later frame would wait out the timeout.
    if (semaphore == null) @panic("a completed command buffer lost its frame semaphore");
    _ = dispatch_semaphore_signal(semaphore.?);
}

// After a second or so with nothing presented, the compositor can drop the next frames
// (presentedTime 0) for about 50 ms. With nothing drawn after them, what they showed (a typed key)
// would stay off screen until the next input, so a window whose present was dropped draws again, at
// most present_retries_max times in a row without one of its own shown: a hidden window that
// shows none stops soon. Each window counts in a slot of its own, which its drawables carry as a
// tag: a present landing after its window closed bumps a free slot, never freed memory.
const PresentSlot = struct {
    dropped: std.atomic.Value(u32) = .init(0),
    shown: std.atomic.Value(u32) = .init(0),
    // The window will not draw again for a drop (retries used up, or it is hidden): a drop then
    // wakes no display link, as each wake restarts every paused link for a few empty ticks.
    retries_spent: std.atomic.Value(bool) = .init(false),
    taken: bool = false, // main thread only
};
const present_slots_max = 16;
const present_retries_max = 15;
var present_slots: [present_slots_max]PresentSlot = @splat(.{});
var present_slot_key: u8 = 0;
const present_checked_desc = objc.BlockDescriptor{ .size = @sizeOf(objc.Block) };
const present_checked_block = objc.global_block(@ptrCast(&present_checked), &present_checked_desc);

// Runs on a Metal thread.
fn present_checked(block: *const objc.Block, drawable: Id) callconv(.c) void {
    std.debug.assert(block == &present_checked_block);
    const key: *const anyopaque = &present_slot_key;
    const tag = @intFromPtr(objc.objc_getAssociatedObject(drawable, key) orelse return);
    if (tag == 0 or tag > present_slots_max) return;
    const slot = &present_slots[tag - 1];
    const shown = objc.msg_send(f64, drawable, "presentedTime", .{}) > 0;
    _ = (if (shown) &slot.shown else &slot.dropped).fetchAdd(1, .release);
    if (shown) slot.retries_spent.store(false, .release); // seen again: retries are back
    // A link paused while idle would leave the retry to its idle timer, up to 250 ms away.
    if (!shown and !slot.retries_spent.load(.acquire)) display_link.wake_any();
}

fn present_slot_claim() ?u8 {
    for (&present_slots, 0..) |*slot, i| {
        if (slot.taken) continue;
        slot.taken = true;
        slot.retries_spent.store(false, .release);
        std.debug.assert(i < present_slots_max);
        return @intCast(i);
    }
    return null;
}

// Dev tools: a frame drawn after a key reports when it reached the screen (frame_stats.zig).
const frame_presented_desc = objc.BlockDescriptor{ .size = @sizeOf(objc.Block) };
const frame_presented_block = objc.global_block(@ptrCast(&frame_presented), &frame_presented_desc);

fn watch_present(drawable: Id) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(@intFromPtr(drawable) != 0);
    const arrival_ns = frame_stats.open_key() orelse return;
    if (!frame_stats.watch(@intFromPtr(drawable), arrival_ns)) return;
    objc.msg_send(void, drawable, "addPresentedHandler:", .{&frame_presented_block});
}

// Runs on a Metal thread. presentedTime is host time in seconds, 0 for a drawable never shown.
fn frame_presented(block: *const objc.Block, drawable: Id) callconv(.c) void {
    std.debug.assert(block == &frame_presented_block);
    const presented_s = objc.msg_send(f64, drawable, "presentedTime", .{});
    const presented_ns: u64 = if (presented_s > 0) @intFromFloat(presented_s * 1e9) else 0;
    frame_stats.presented(@intFromPtr(drawable), presented_ns);
}

// CPU->GPU uniform for one external-frame draw; mirrors FrameUniform in
// shaders.metal. 96 bytes (multiple of 16) so each element stays float4-aligned at
// its per-draw buffer offset. csc is the YUV->RGB matrix for the NV12 path (three
// rows of m0,m1,m2,offset); unused by the BGRA path.
const FrameGpu = extern struct {
    bounds: [4]f32,
    clip_bounds: [4]f32,
    opacity: f32,
    _pad: [3]f32 = .{ 0, 0, 0 },
    csc: [3][4]f32 = @splat(.{ 0, 0, 0, 0 }),

    comptime {
        // The shader reads this raw; a size/offset drift silently corrupts the draw.
        std.debug.assert(@sizeOf(FrameGpu) == 96);
        std.debug.assert(@offsetOf(FrameGpu, "csc") == 48);
    }
};

pub const Renderer = struct {
    device: Id,
    command_queue: Id,
    layer: Id,
    quad_pipeline_state: ?Id,
    text_pipeline_state: ?Id,
    color_sprite_pipeline_state: ?Id,
    polyline_pipeline_state: ?Id,
    line_pipeline_state: ?Id,
    ring_pipeline_state: ?Id,
    unit_vertex_buffer: Id,
    viewport_size: [2]f32,
    last_drawable_width: objc.CGFloat = 0,
    last_drawable_height: objc.CGFloat = 0,
    sets: [max_frames_in_flight]InstanceSet,
    set_index: u32 = 0, // the set this frame writes; turns over on each commit
    // Counts the free instance sets: taken before a frame writes one, given back when the
    // GPU completes that frame.
    frame_semaphore: Id,
    sampler_state: ?Id,
    quad_offset: usize = 0,
    sprite_offset: usize = 0,
    color_sprite_offset: usize = 0,
    polyline_offset: usize = 0,
    line_offset: usize = 0,
    ring_offset: usize = 0,
    frame_offset: usize = 0,
    dirty: bool = true,
    // This window's present slot (null until its first frame, or when all are taken), its
    // counts as of the last check, and the retries since one of its presents last showed.
    present_slot: ?u8 = null,
    presents_dropped_seen: u32 = 0,
    presents_shown_seen: u32 = 0,
    present_retries: u32 = 0,
    // The iOS Simulator's drawables have no addPresentedHandler: and throw on it.
    presents_reported: ?bool = null,
    // The commit epoch this layer last presented a frame in its transaction; drawing waits
    // until that transaction commits.
    transaction_epoch: ?u64 = null,
    blit_pipeline_state: ?Id = null,
    frost_pipeline_state: ?Id = null,
    // This frame's frost uniforms, copied into each draw's command (setVertexBytes): no
    // buffer offsets or base instances, which some GPUs (the simulator's) do not take.
    frost_uniforms: [MAX_FROST]FrostUniform = undefined,
    // What the frost mixes toward: set from the theme, so the glass reads dark or light.
    frost_tint: [3]f32 = .{ 0.09, 0.09, 0.09 },
    // How much of the tint covers the blur: glass shows the backdrop, 1 paints it solid.
    frost_mix: f32 = 0.6,
    // This frame's z-order cuts (see render/layers.zig), set by the paint loop.
    layer_marks: []const layers.Mark = &.{},
    // Where each frost falls in the draw order, set by the paint loop: a frost draws there,
    // over what came before it. Missing marks fall back to the backdrop split.
    frost_marks: []const layers.Mark = &.{},
    frame_pipeline_state: ?Id = null,
    frame_nv12_pipeline_state: ?Id = null,
    metal_texture_cache: ?*anyopaque = null,
    blur_h_pipeline_state: ?Id = null,
    downsample_pipeline_state: ?Id = null,
    // The backdrop the offscreen and its blur hold, by a key over what drew it: a frame that
    // redraws only what sits on the glass (a button press, a banner, the tab bar's selection)
    // reuses both instead of rendering and blurring the backdrop again.
    backdrop_key: u64 = 0,
    backdrop_cached: bool = false,
    blur_v_pipeline_state: ?Id = null,
    offscreen_tex: ?Id = null,
    // Quarter-res ping-pong pair for the separable blur; blur_a ends up blurred.
    blur_a_tex: ?Id = null,
    blur_b_tex: ?Id = null,
    offscreen_w: NSUInteger = 0,
    offscreen_h: NSUInteger = 0,
    offscreen_idle_frames: u32 = 0,

    pub const Error = error{
        NoMetalDevice,
        FailedToCreateCommandQueue,
        FailedToCreateBuffer,
        FailedToCreateSemaphore,
    };

    pub fn init(metal_layer: Id) Error!Renderer {
        const device = MTLCreateSystemDefaultDevice() orelse return error.NoMetalDevice;
        errdefer objc.msg_send(void, device, "release", .{});

        const command_queue = objc.msg_send(?Id, device, "newCommandQueue", .{}) orelse
            return error.FailedToCreateCommandQueue;
        errdefer objc.msg_send(void, command_queue, "release", .{});

        objc.msg_send(void, metal_layer, "setDevice:", .{device});
        objc.msg_send(void, metal_layer, "setPixelFormat:", .{
            MTLPixelFormat.BGRA8Unorm,
        });
        objc.msg_send(void, metal_layer, "setFramebufferOnly:", .{objc.YES});
        objc.msg_send(void, metal_layer, "setMaximumDrawableCount:", .{max_frames_in_flight});

        const unit_vertex_buffer = objc.msg_send(
            ?Id,
            device,
            "newBufferWithBytes:length:options:",
            .{
                @as(*const anyopaque, @ptrCast(&primitives.quad_vertices)),
                @as(NSUInteger, @sizeOf(@TypeOf(primitives.quad_vertices))),
                MTLResourceOptions.StorageModeShared,
            },
        ) orelse return error.FailedToCreateBuffer;
        errdefer objc.msg_send(void, unit_vertex_buffer, "release", .{});

        var sets: [max_frames_in_flight]InstanceSet = undefined;
        for (&sets, 0..) |*set, i| {
            set.* = InstanceSet.init(device) catch |err| {
                for (sets[0..i]) |*built| built.deinit();
                return err;
            };
        }
        errdefer for (&sets) |*set| set.deinit();
        const frame_semaphore = dispatch_semaphore_create(@intCast(max_frames_in_flight)) orelse
            return error.FailedToCreateSemaphore;

        var renderer = Renderer{
            .device = device,
            .command_queue = command_queue,
            .layer = metal_layer,
            .quad_pipeline_state = null,
            .text_pipeline_state = null,
            .color_sprite_pipeline_state = null,
            .polyline_pipeline_state = null,
            .line_pipeline_state = null,
            .ring_pipeline_state = null,
            .unit_vertex_buffer = unit_vertex_buffer,
            .viewport_size = .{ 800, 600 },
            .sets = sets,
            .frame_semaphore = frame_semaphore,
            .sampler_state = null,
        };

        renderer.quad_pipeline_state = renderer.create_pipeline_state(
            "quad_vertex",
            "quad_fragment",
        );
        renderer.text_pipeline_state = renderer.create_pipeline_state(
            "text_vertex",
            "text_fragment",
        );
        renderer.color_sprite_pipeline_state = renderer.create_pipeline_state(
            "color_sprite_vertex",
            "color_sprite_fragment",
        );
        renderer.polyline_pipeline_state = renderer.create_pipeline_state(
            "polyline_vertex",
            "polyline_fragment",
        );
        renderer.line_pipeline_state = renderer.create_pipeline_state(
            "line_segment_vertex",
            "line_segment_fragment",
        );
        renderer.ring_pipeline_state = renderer.create_pipeline_state(
            "ring_chart_vertex",
            "ring_chart_fragment",
        );
        renderer.sampler_state = renderer.create_sampler_state();
        renderer.blit_pipeline_state = renderer.create_pipeline_state(
            "blit_vertex",
            "blit_fragment",
        );
        renderer.blur_h_pipeline_state = renderer.create_pipeline_state(
            "blit_vertex",
            "blur_h_fragment",
        );
        renderer.downsample_pipeline_state = renderer.create_pipeline_state(
            "blit_vertex",
            "downsample_fragment",
        );
        renderer.blur_v_pipeline_state = renderer.create_pipeline_state(
            "blit_vertex",
            "blur_v_fragment",
        );
        renderer.frost_pipeline_state = renderer.create_frost_pipeline();
        renderer.frame_pipeline_state = renderer.create_pipeline_state(
            "frame_vertex",
            "frame_fragment",
        );
        renderer.frame_nv12_pipeline_state = renderer.create_pipeline_state(
            "frame_vertex",
            "frame_nv12_fragment",
        );
        var cache: ?*anyopaque = null;
        if (CVMetalTextureCacheCreate(null, null, device, null, &cache) == 0) {
            renderer.metal_texture_cache = cache;
        }

        return renderer;
    }

    // The device is objc.Id, erased to *anyopaque only because the cross-platform
    // renderer facade forces one get_device signature (Windows returns an
    // ID3D11Device here). device_from_opaque turns it back into its real type.
    pub fn get_device(self: *Renderer) *anyopaque {
        return @ptrCast(self.device);
    }

    pub fn device_from_opaque(ptr: *anyopaque) Id {
        return @ptrCast(@alignCast(ptr));
    }

    // Upload BGRA pixels into a new MTLTexture and return it (+1 from new*) as the
    // opaque handle. Pixels are only read during this call, so the caller may free
    // them afterward.
    pub fn create_image_texture(
        self: *Renderer,
        bgra: []const u8,
        width: u32,
        height: u32,
    ) ?*anyopaque {
        if (width == 0 or height == 0 or width > MAX_IMAGE_DIM or height > MAX_IMAGE_DIM)
            return null;
        if (bgra.len < @as(usize, width) * height * 4) return null;
        std.debug.assert(width >= 1);
        std.debug.assert(height >= 1);
        std.debug.assert(bgra.len >= @as(usize, width) * height * 4);
        const descriptor_class = objc.get_class("MTLTextureDescriptor") orelse return null;
        const desc = objc.msg_send(
            Id,
            descriptor_class,
            "texture2DDescriptorWithPixelFormat:width:height:mipmapped:",
            .{
                MTLPixelFormat.BGRA8Unorm,
                @as(NSUInteger, width),
                @as(NSUInteger, height),
                objc.NO,
            },
        );
        objc.msg_send(void, desc, "setUsage:", .{MTLTextureUsage.ShaderRead});
        objc.msg_send(void, desc, "setStorageMode:", .{image_storage_mode});
        const tex = objc.msg_send(?Id, self.device, "newTextureWithDescriptor:", .{desc}) orelse
            return null;
        const region = MTLRegion{
            .origin = .{ .x = 0, .y = 0, .z = 0 },
            .size = .{ .width = width, .height = height, .depth = 1 },
        };
        objc.msg_send(void, tex, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", .{
            region,
            @as(NSUInteger, 0),
            @as(*const anyopaque, bgra.ptr),
            @as(NSUInteger, width * 4),
        });
        return @ptrCast(tex);
    }

    // Never lost: the texture belongs to the system's default MTLDevice, the one every Renderer
    // uses, and holds its own reference, so a renderer rebuilt (an iOS surface lost and back)
    // samples it as it is.
    pub fn image_texture_lost(handle: *anyopaque) bool {
        _ = handle;
        return false;
    }

    // The MTLTexture is directly sampleable; the handle is the view.
    pub fn image_texture_view(handle: *anyopaque) *anyopaque {
        return handle;
    }

    // Balances the +1 from create_image_texture. Safe while a frame is in flight:
    // the command buffer retains every resource it references.
    pub fn destroy_image_texture(handle: *anyopaque) void {
        objc.msg_send(void, @as(Id, @ptrCast(handle)), "release", .{});
    }

    // Bind an NV12 CVPixelBuffer to Metal textures with no copy. Returns null if
    // the cache is absent or either plane fails to map. The caller owns the two CV
    // refs and must release them (after the GPU is done) with release_cv_texture.
    pub fn import_nv12(self: *Renderer, pixel_buffer: *anyopaque) ?Nv12Textures {
        const cache = self.metal_texture_cache orelse return null;
        const w = CVPixelBufferGetWidth(pixel_buffer);
        const h = CVPixelBufferGetHeight(pixel_buffer);
        std.debug.assert(w > 0);
        std.debug.assert(h > 0);

        // CreateTextureFromImage returns the ref +1; this is an optional, not an
        // error union, so every failure exit releases by hand (errdefer would not
        // fire on `return null`).
        var cv_luma: ?*anyopaque = null;
        if (CVMetalTextureCacheCreateTextureFromImage(
            null,
            cache,
            pixel_buffer,
            null,
            MTLPixelFormat.R8Unorm,
            w,
            h,
            0,
            &cv_luma,
        ) != 0) return null;

        var cv_chroma: ?*anyopaque = null;
        if (CVMetalTextureCacheCreateTextureFromImage(
            null,
            cache,
            pixel_buffer,
            null,
            MTLPixelFormat.RG8Unorm,
            w / 2,
            h / 2,
            1,
            &cv_chroma,
        ) != 0) {
            CFRelease(cv_luma);
            return null;
        }

        const luma = CVMetalTextureGetTexture(cv_luma) orelse {
            CFRelease(cv_luma);
            CFRelease(cv_chroma);
            return null;
        };
        const chroma = CVMetalTextureGetTexture(cv_chroma) orelse {
            CFRelease(cv_luma);
            CFRelease(cv_chroma);
            return null;
        };
        return .{
            .luma = @ptrCast(luma),
            .chroma = @ptrCast(chroma),
            .cv_luma = cv_luma.?,
            .cv_chroma = cv_chroma.?,
            .width = @intCast(w),
            .height = @intCast(h),
        };
    }

    // Release a CV ref returned in Nv12Textures once the GPU no longer reads it.
    pub fn release_cv_texture(ref: *anyopaque) void {
        CFRelease(ref);
    }

    // Hold/drop a ref on a decoder's CVPixelBuffer so its IOSurface is not recycled
    // while a slot still points at it.
    pub fn retain_surface(pixel_buffer: *anyopaque) void {
        _ = CVBufferRetain(pixel_buffer);
    }

    pub fn release_surface(pixel_buffer: *anyopaque) void {
        CVBufferRelease(pixel_buffer);
    }

    // Recycle internal CV texture-cache bookkeeping; call once a frame.
    pub fn flush_texture_cache(self: *Renderer) void {
        if (self.metal_texture_cache) |cache| CVMetalTextureCacheFlush(cache, 0);
    }

    // layer is owned by the view, not us - never release it. Everything else here
    // came back +1 from a new*/Create call, so release exactly once; device last,
    // after the buffers/textures/pipelines built from it.
    pub fn deinit(self: *Renderer) void {
        if (self.present_slot) |i| present_slots[i].taken = false;
        const owned = [_]Id{ self.command_queue, self.unit_vertex_buffer };
        for (owned) |obj| objc.msg_send(void, obj, "release", .{});
        for (&self.sets) |*set| set.deinit();
        // A frame still on the GPU holds the semaphore through its command buffer, so this
        // release never disposes it below its initial value.
        objc.msg_send(void, self.frame_semaphore, "release", .{});
        const optional = [_]?Id{
            self.quad_pipeline_state,
            self.text_pipeline_state,
            self.color_sprite_pipeline_state,
            self.polyline_pipeline_state,
            self.line_pipeline_state,
            self.ring_pipeline_state,
            self.sampler_state,
            self.blit_pipeline_state,
            self.frame_pipeline_state,
            self.frame_nv12_pipeline_state,
            self.blur_h_pipeline_state,
            self.blur_v_pipeline_state,
            self.offscreen_tex,
            self.blur_a_tex,
            self.blur_b_tex,
        };
        for (optional) |maybe| if (maybe) |obj| objc.msg_send(void, obj, "release", .{});
        if (self.metal_texture_cache) |cache| CFRelease(cache);
        objc.msg_send(void, self.device, "release", .{});
        self.* = undefined;
    }

    pub fn request_redraw(self: *Renderer) void {
        self.dirty = true;
        display_link.wake_any(); // resume a mobile link paused while idle; no-op elsewhere
    }

    // Whether a present of this window was dropped since the last take: cheap, every tick.
    pub fn dropped_present_pending(self: *const Renderer) bool {
        const slot = &present_slots[self.present_slot orelse return false];
        return slot.dropped.load(.acquire) != self.presents_dropped_seen;
    }

    // True once after a present of this window the compositor dropped: the frame to draw again.
    // A hidden window draws nothing anyone sees, so it does not retry.
    pub fn take_dropped_present(self: *Renderer, occluded: bool) bool {
        const slot = &present_slots[self.present_slot orelse return false];
        const shown = slot.shown.load(.acquire);
        if (shown != self.presents_shown_seen) self.present_retries = 0;
        self.presents_shown_seen = shown;
        self.presents_dropped_seen = slot.dropped.load(.acquire);
        const retry = !occluded and self.present_retries < present_retries_max;
        if (retry) self.present_retries += 1;
        slot.retries_spent.store(!retry or self.present_retries >= present_retries_max, .release);
        std.debug.assert(self.present_retries <= present_retries_max);
        return retry;
    }

    fn reports_presents(self: *Renderer, drawable: Id) bool {
        std.debug.assert(@intFromPtr(drawable) != 0);
        if (self.presents_reported) |known| return known;
        const sel = objc.sel("addPresentedHandler:");
        const known = objc.msg_send(bool, drawable, "respondsToSelector:", .{sel});
        self.presents_reported = known;
        std.debug.assert(self.presents_reported != null);
        return known;
    }

    // Tags the drawable with this window's slot and has Metal report whether it was shown.
    fn check_present(self: *Renderer, drawable: Id) void {
        if (self.present_slot == null) {
            self.present_slot = present_slot_claim() orelse return;
            const slot = &present_slots[self.present_slot.?];
            self.presents_dropped_seen = slot.dropped.load(.acquire);
            self.presents_shown_seen = slot.shown.load(.acquire);
        }
        const tag: usize = @as(usize, self.present_slot.?) + 1;
        std.debug.assert(tag >= 1 and tag <= present_slots_max);
        const key: *const anyopaque = &present_slot_key;
        const value: Id = @ptrFromInt(tag);
        objc.objc_setAssociatedObject(drawable, key, value, objc.OBJC_ASSOCIATION_ASSIGN);
        objc.msg_send(void, drawable, "addPresentedHandler:", .{&present_checked_block});
    }

    pub fn draw_frame(
        self: *Renderer,
        clear_color: MTLClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas_texture: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas_texture: ?*anyopaque,
    ) void {
        self.draw_frame_impl(
            clear_color,
            prims,
            sprites,
            mono_atlas_texture,
            color_sprites,
            color_atlas_texture,
            false,
            0,
            0,
            0,
            0,
            &[_][6]f32{},
        );
    }

    // Like draw_frame, but frosts the backdrop under a capsule at `frost` (x, y, w, h
    // in points): the content behind it blurs, the bar's items draw crisp on top.
    // Frosts past MAX_FROST are dropped.
    pub fn draw_frame_frost(
        self: *Renderer,
        clear_color: MTLClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas_texture: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas_texture: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        frosts: []const [6]f32,
    ) void {
        self.draw_frame_impl(
            clear_color,
            prims,
            sprites,
            mono_atlas_texture,
            color_sprites,
            color_atlas_texture,
            false,
            split_prims,
            split_sprites,
            split_color,
            0,
            frosts[0..@min(frosts.len, MAX_FROST)],
        );
    }

    // Modal frame: prims/sprites before the split render blurred (backdrop); the
    // rest draw crisp on top. The top crisp_top points stay unblurred (the title
    // bar sits above the modal, like macOS - it never frosts).
    pub fn draw_frame_modal(
        self: *Renderer,
        clear_color: MTLClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas_texture: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas_texture: ?*anyopaque,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        crisp_top: f32,
    ) void {
        self.draw_frame_impl(
            clear_color,
            prims,
            sprites,
            mono_atlas_texture,
            color_sprites,
            color_atlas_texture,
            true,
            split_prims,
            split_sprites,
            split_color,
            crisp_top,
            &[_][6]f32{},
        );
    }

    fn draw_frame_impl(
        self: *Renderer,
        clear_color: MTLClearColor,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        mono_atlas_texture: ?*anyopaque,
        color_sprites: []const PolychromeSprite,
        color_atlas_texture: ?*anyopaque,
        blur: bool,
        split_prims: usize,
        split_sprites: usize,
        split_color: usize,
        crisp_top: f32,
        frosts: []const [6]f32,
    ) void {
        const mono_atlas_id: ?Id = if (mono_atlas_texture) |p| @ptrCast(p) else null;
        const color_atlas_id: ?Id = if (color_atlas_texture) |p| @ptrCast(p) else null;
        const pool = objc.autorelease_pool_push();
        defer objc.autorelease_pool_pop(pool);

        const scale: objc.CGFloat = objc.msg_send(objc.CGFloat, self.layer, "contentsScale", .{});
        const CGRect = extern struct {
            origin: extern struct { x: objc.CGFloat, y: objc.CGFloat },
            size: extern struct { width: objc.CGFloat, height: objc.CGFloat },
        };
        const CGSize = extern struct { width: objc.CGFloat, height: objc.CGFloat };
        const bounds: CGRect = objc.msg_send(CGRect, self.layer, "bounds", .{});

        const new_width = bounds.size.width * scale;
        const new_height = bounds.size.height * scale;
        if (new_width != self.last_drawable_width or new_height != self.last_drawable_height) {
            const drawable_size = CGSize{ .width = new_width, .height = new_height };
            objc.msg_send(void, self.layer, "setDrawableSize:", .{drawable_size});
            self.last_drawable_width = new_width;
            self.last_drawable_height = new_height;
            self.dirty = true;
        }

        if (!self.dirty) return;
        if (self.transaction_epoch) |epoch| {
            if (epoch == g_commit_epoch) return;
            self.transaction_epoch = null;
        }

        const wait_until = dispatch_time(DISPATCH_TIME_NOW, FRAME_WAIT_NS);
        if (dispatch_semaphore_wait(self.frame_semaphore, wait_until) != 0) return;
        var committed = false;
        defer if (!committed) {
            _ = dispatch_semaphore_signal(self.frame_semaphore);
        };

        // Drawable starvation: drop this frame, retry on next vsync.
        const drawable = objc.msg_send(?Id, self.layer, "nextDrawable", .{}) orelse return;
        if (comptime debug.tools) frame_stats.mark_drawable();
        const texture = objc.msg_send(Id, drawable, "texture", .{});

        self.viewport_size = .{ @floatCast(bounds.size.width), @floatCast(bounds.size.height) };

        const command_buffer = objc.msg_send(Id, self.command_queue, "commandBuffer", .{});

        const set = self.instance_set();
        const viewport_ptr = objc.msg_send(*anyopaque, set.viewport, "contents", .{});
        const viewport_contents: *[2]f32 = @ptrCast(@alignCast(viewport_ptr));
        viewport_contents.* = self.viewport_size;

        // Instance-buffer offsets stay continuous across both passes (same
        // instance set), so reset only once per frame.
        self.quad_offset = 0;
        self.sprite_offset = 0;
        self.color_sprite_offset = 0;
        self.polyline_offset = 0;
        self.line_offset = 0;
        self.ring_offset = 0;
        self.frame_offset = 0;
        self.fit_buffers(prims, sprites);

        const splits_ok = split_prims <= prims.len and split_sprites <= sprites.len and
            split_color <= color_sprites.len;
        const want_blur = blur and self.blit_pipeline_state != null and splits_ok;
        const want_frost = frosts.len > 0 and self.blit_pipeline_state != null and
            self.frost_pipeline_state != null and splits_ok;
        if (want_blur or want_frost) self.ensure_offscreen(new_width, new_height);
        const blur_ok = self.offscreen_tex != null and self.blur_a_tex != null and
            self.blur_b_tex != null and self.blur_h_pipeline_state != null and
            self.blur_v_pipeline_state != null;
        const do_blur = want_blur and blur_ok;
        const do_frost = want_frost and blur_ok;

        const scene = Scene{ prims, sprites, color_sprites };
        const split3 = [3]usize{ split_prims, split_sprites, split_color };
        const atlas2 = [2]?Id{ mono_atlas_id, color_atlas_id };
        const dims = [3]f64{ new_width, new_height, scale };
        const key: ?u64 = if (do_blur or do_frost)
            backdrop_key_of(scene, split3, clear_color, dims, atlas2)
        else
            null;
        var drawn_key: ?u64 = null;

        if (do_blur) {
            const off = self.offscreen_tex.?;
            const blurred =
                self.backdrop(command_buffer, off, scene, split3, atlas2, clear_color, key) orelse
                return;
            drawn_key = key;
            // Top strip re-blits the unblurred backdrop so the title bar stays
            // crisp above the modal (scissor is pixels, top-left origin).
            const enc2 = self.begin_pass(command_buffer, texture, clear_color) orelse return;
            self.encode_blit(enc2, blurred);
            const top_px: f64 = @as(f64, crisp_top) * scale;
            if (top_px >= 1) {
                const dw: NSUInteger = @intFromFloat(new_width);
                const dh: NSUInteger = @intFromFloat(new_height);
                const th: NSUInteger = @intFromFloat(@min(top_px, new_height));
                const strip = MTLScissorRect{ .x = 0, .y = 0, .width = dw, .height = th };
                const full = MTLScissorRect{ .x = 0, .y = 0, .width = dw, .height = dh };
                objc.msg_send(void, enc2, "setScissorRect:", .{strip});
                self.encode_blit(enc2, off);
                objc.msg_send(void, enc2, "setScissorRect:", .{full});
            }
            self.encode_range(
                enc2,
                .{ prims, sprites, color_sprites },
                .{ split_prims, split_sprites, split_color },
                .{ prims.len, sprites.len, color_sprites.len },
                mono_atlas_id,
                color_atlas_id,
            );
            objc.msg_send(void, enc2, "endEncoding", .{});
        } else if (do_frost) {
            // Inverse of the modal blur: the backdrop stays crisp everywhere; only the
            // bar's capsule samples a blurred copy, so the content frosts under it.
            const off = self.offscreen_tex.?;
            const blurred =
                self.backdrop(command_buffer, off, scene, split3, atlas2, clear_color, key) orelse
                return;
            drawn_key = key;
            const enc2 = self.begin_pass(command_buffer, texture, clear_color) orelse return;
            self.encode_blit(enc2, off); // the crisp backdrop, fullscreen
            const sf: f32 = @floatCast(scale);
            const vw: f32 = @floatCast(new_width);
            const vh: f32 = @floatCast(new_height);
            self.fill_frosts(frosts, sf, vw, vh);
            const all = Scene{ prims, sprites, color_sprites };
            const split = [3]usize{ split_prims, split_sprites, split_color };
            const atlases = [2]?Id{ mono_atlas_id, color_atlas_id };
            self.encode_with_frosts(enc2, blurred, frosts.len, all, split, atlases);
            objc.msg_send(void, enc2, "endEncoding", .{});
        } else {
            const enc = self.begin_pass(command_buffer, texture, clear_color) orelse return;
            self.encode_range(
                enc,
                .{ prims, sprites, color_sprites },
                .{ 0, 0, 0 },
                .{ prims.len, sprites.len, color_sprites.len },
                mono_atlas_id,
                color_atlas_id,
            );
            objc.msg_send(void, enc, "endEncoding", .{});
        }

        if (do_blur or do_frost) {
            self.offscreen_idle_frames = 0;
        } else if (self.offscreen_tex != null) {
            self.offscreen_idle_frames += 1;
            std.debug.assert(self.offscreen_idle_frames <= OFFSCREEN_IDLE_FRAMES);
            if (self.offscreen_idle_frames == OFFSCREEN_IDLE_FRAMES) self.release_offscreen();
        }

        const semaphore_key: *const anyopaque = &frame_semaphore_key;
        objc.objc_setAssociatedObject(
            command_buffer,
            semaphore_key,
            self.frame_semaphore,
            objc.OBJC_ASSOCIATION_RETAIN_NONATOMIC,
        );
        objc.msg_send(void, command_buffer, "addCompletedHandler:", .{&frame_completed_block});
        if (self.reports_presents(drawable)) {
            self.check_present(drawable);
            if (comptime debug.tools) watch_present(drawable);
        }
        // A layer presenting with the transaction (a resize step) is presented once the
        // work is scheduled, so the frame lands with the window's new geometry.
        if (objc.msg_send(bool, self.layer, "presentsWithTransaction", .{})) {
            ensure_commit_observer();
            objc.msg_send(void, command_buffer, "commit", .{});
            objc.msg_send(void, command_buffer, "waitUntilScheduled", .{});
            objc.msg_send(void, drawable, "present", .{});
            self.transaction_epoch = g_commit_epoch;
        } else {
            objc.msg_send(void, command_buffer, "presentDrawable:", .{drawable});
            objc.msg_send(void, command_buffer, "commit", .{});
        }
        committed = true;
        self.set_index = (self.set_index + 1) % @as(u32, max_frames_in_flight);
        self.dirty = false;
        // Only a committed frame's backdrop is in the textures: an abandoned one leaves no cache.
        self.backdrop_cached = drawn_key != null;
        self.backdrop_key = drawn_key orelse 0;
    }

    // The instance set this frame writes. The frame semaphore was taken for it, so no frame
    // still on the GPU reads it.
    fn instance_set(self: *Renderer) *InstanceSet {
        std.debug.assert(self.set_index < max_frames_in_flight);
        const set = &self.sets[self.set_index];
        std.debug.assert(set.quad_cap >= MAX_QUADS);
        return set;
    }

    // Grows this frame's quad and glyph buffers to hold it; the other sets grow on their own
    // turn. No frame on the GPU reads this set, and a committed command buffer retains what
    // it binds anyway, so the old buffer is released at once; a failed allocation keeps it.
    // Buffers never shrink: a view that needed the room once is likely to need it again.
    fn fit_buffers(
        self: *Renderer,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
    ) void {
        const set = self.instance_set();
        var quads: usize = 0;
        for (prims) |p| {
            if (p == .quad) quads += 1;
        }
        if (quads > set.quad_cap and set.quad_cap < QUAD_CEIL)
            self.grow_buffer(&set.quads, &set.quad_cap, quads, QUAD_CEIL, @sizeOf(Quad));
        const glyphs = sprites.len;
        if (glyphs > set.sprite_cap and set.sprite_cap < SPRITE_CEIL) {
            const stride = @sizeOf(MonochromeSprite);
            self.grow_buffer(&set.sprites, &set.sprite_cap, glyphs, SPRITE_CEIL, stride);
        }
        std.debug.assert(set.quad_cap >= MAX_QUADS and set.quad_cap <= QUAD_CEIL);
        std.debug.assert(set.sprite_cap >= MAX_SPRITES and set.sprite_cap <= SPRITE_CEIL);
    }

    fn grow_buffer(
        self: *Renderer,
        buffer: *Id,
        cap: *u32,
        need: usize,
        ceil: u32,
        stride: usize,
    ) void {
        std.debug.assert(need > cap.*);
        std.debug.assert(cap.* < ceil);
        const grown_cap = grown_capacity(need, cap.*, ceil);
        const length: NSUInteger = @as(NSUInteger, grown_cap) * stride;
        const grown = new_shared_buffer(self.device, length) orelse return;
        objc.msg_send(void, buffer.*, "release", .{});
        buffer.* = grown;
        cap.* = grown_cap;
        std.debug.assert(cap.* <= ceil);
    }

    fn grown_capacity(need: usize, floor: u32, ceil: u32) u32 {
        std.debug.assert(floor <= ceil);
        const want = std.math.ceilPowerOfTwo(usize, @max(need, floor)) catch ceil;
        const cap: u32 = @intCast(@min(want, ceil));
        std.debug.assert(cap >= floor);
        std.debug.assert(cap <= ceil);
        return cap;
    }

    // The blurred backdrop (blur_a) for this frame, with the crisp one in `off`: last frame's
    // when nothing under the glass changed, else rendered and blurred again.
    fn backdrop(
        self: *Renderer,
        cmd: Id,
        off: Id,
        scene: Scene,
        split: [3]usize,
        atlases: [2]?Id,
        clear: MTLClearColor,
        key: ?u64,
    ) ?Id {
        std.debug.assert(split[0] <= scene[0].len);
        std.debug.assert(split[1] <= scene[1].len);
        if (key) |k| if (self.backdrop_cached and k == self.backdrop_key) return self.blur_a_tex;
        self.backdrop_cached = false; // the textures are being rewritten
        const enc1 = self.begin_pass(cmd, off, clear) orelse return null;
        self.encode_range(enc1, scene, .{ 0, 0, 0 }, split, atlases[0], atlases[1]);
        objc.msg_send(void, enc1, "endEncoding", .{});
        return self.encode_blur_chain(cmd, off, clear);
    }

    // In-flight command buffers retain what they reference, so releasing here at
    // most defers the dealloc to GPU completion.
    fn release_offscreen(self: *Renderer) void {
        std.debug.assert(self.offscreen_tex != null);
        std.debug.assert(self.offscreen_w > 0 and self.offscreen_h > 0);
        if (self.offscreen_tex) |t| objc.msg_send(void, t, "release", .{});
        if (self.blur_a_tex) |t| objc.msg_send(void, t, "release", .{});
        if (self.blur_b_tex) |t| objc.msg_send(void, t, "release", .{});
        self.offscreen_tex = null;
        self.blur_a_tex = null;
        self.blur_b_tex = null;
        self.offscreen_w = 0;
        self.offscreen_h = 0;
        self.offscreen_idle_frames = 0;
        self.backdrop_cached = false;
    }

    // Downsample the scene into the quarter pair, blur H then V, and hand back
    // the blurred texture (blur_a). Three tiny passes; the composite blit that
    // follows upsamples it back to full res.
    fn encode_blur_chain(self: *Renderer, cmd: Id, off: Id, clear: MTLClearColor) ?Id {
        std.debug.assert(self.offscreen_w > 0 and self.offscreen_h > 0);
        const a = self.blur_a_tex orelse return null;
        const b = self.blur_b_tex orelse return null;
        const down = self.begin_pass(cmd, a, clear) orelse return null;
        if (self.downsample_pipeline_state) |ds| {
            self.encode_fullscreen(down, ds, off);
        } else self.encode_blit(down, off);
        objc.msg_send(void, down, "endEncoding", .{});
        const horiz = self.begin_pass(cmd, b, clear) orelse return null;
        self.encode_fullscreen(horiz, self.blur_h_pipeline_state, a);
        objc.msg_send(void, horiz, "endEncoding", .{});
        const vert = self.begin_pass(cmd, a, clear) orelse return null;
        self.encode_fullscreen(vert, self.blur_v_pipeline_state, b);
        objc.msg_send(void, vert, "endEncoding", .{});
        return a;
    }

    fn begin_pass(self: *Renderer, cmd: Id, tex: Id, clear: MTLClearColor) ?Id {
        _ = self;
        const RPD = objc.get_class("MTLRenderPassDescriptor") orelse return null;
        const desc = objc.msg_send(Id, RPD, "renderPassDescriptor", .{});
        const atts = objc.msg_send(Id, desc, "colorAttachments", .{});
        const a0 = objc.msg_send(Id, atts, "objectAtIndexedSubscript:", .{@as(NSUInteger, 0)});
        objc.msg_send(void, a0, "setTexture:", .{tex});
        objc.msg_send(void, a0, "setLoadAction:", .{MTLLoadAction.Clear});
        objc.msg_send(void, a0, "setStoreAction:", .{MTLStoreAction.Store});
        objc.msg_send(void, a0, "setClearColor:", .{clear});
        return objc.msg_send(Id, cmd, "renderCommandEncoderWithDescriptor:", .{desc});
    }

    const Scene = struct { []const Primitive, []const MonochromeSprite, []const PolychromeSprite };

    // A key over everything that draws the backdrop (the scene before the split, the clear
    // color, the drawable's size and scale, the atlases). Between two rebuilds an atlas only
    // gains tiles, so a sprite's bytes pin its pixels; a rebuild drops the kept blur (the frame
    // hook clears backdrop_cached). A video frame's bytes do not, and leave it uncached (null).
    fn backdrop_key_of(
        scene: Scene,
        split: [3]usize,
        clear: MTLClearColor,
        dims: [3]f64,
        atlases: [2]?Id,
    ) ?u64 {
        std.debug.assert(split[0] <= scene[0].len);
        std.debug.assert(split[2] <= scene[2].len);
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&split)); // where each slice ends: no two splits share bytes
        for (scene[0][0..split[0]]) |*p| switch (p.*) {
            .frame => return null,
            inline else => |*v, tag| {
                h.update(&[_]u8{@backingInt(tag)});
                h.update(std.mem.asBytes(v)); // extern payloads: no stray padding bytes
            },
        };
        h.update(std.mem.sliceAsBytes(scene[1][0..split[1]]));
        h.update(std.mem.sliceAsBytes(scene[2][0..split[2]]));
        h.update(std.mem.asBytes(&clear));
        h.update(std.mem.asBytes(&dims));
        const ids = [2]usize{ @intFromPtr(atlases[0]), @intFromPtr(atlases[1]) };
        h.update(std.mem.asBytes(&ids));
        return h.final();
    }

    // The scene's [lo, hi) run, one batch per z-order layer inside it.
    fn encode_range(
        self: *Renderer,
        encoder: Id,
        all: Scene,
        lo: [3]usize,
        hi: [3]usize,
        mono_atlas_id: ?Id,
        color_atlas_id: ?Id,
    ) void {
        std.debug.assert(hi[0] <= all[0].len);
        std.debug.assert(hi[1] <= all[1].len);
        var cuts: [layers.MAX + 1]layers.Range = undefined;
        const n = layers.split(self.layer_marks, lo, hi, &cuts);
        for (cuts[0..n]) |c| self.encode_scene(
            encoder,
            all[0][c.lo[0]..c.hi[0]],
            all[1][c.lo[1]..c.hi[1]],
            all[2][c.lo[2]..c.hi[2]],
            mono_atlas_id,
            color_atlas_id,
        );
    }

    fn encode_scene(
        self: *Renderer,
        encoder: Id,
        prims: []const Primitive,
        sprites: []const MonochromeSprite,
        color_sprites: []const PolychromeSprite,
        mono_atlas_id: ?Id,
        color_atlas_id: ?Id,
    ) void {
        var i: usize = 0;
        while (i < prims.len) {
            const start = i;
            const prim_type = prims[i];
            const tag = std.meta.activeTag(prim_type);
            while (i < prims.len and std.meta.activeTag(prims[i]) == tag) {
                i += 1;
            }
            std.debug.assert(i > start); // the run always includes prims[start]; loop must advance
            const batch = prims[start..i];
            switch (prim_type) {
                .quad => if (self.quad_pipeline_state) |p|
                    self.encode_quad_batch(encoder, p, batch),
                .polyline => if (self.polyline_pipeline_state) |p|
                    self.encode_polyline_batch(encoder, p, batch),
                .line_segment => if (self.line_pipeline_state) |p|
                    self.encode_line_batch(encoder, p, batch),
                .ring_chart => if (self.ring_pipeline_state) |p|
                    self.encode_ring_batch(encoder, p, batch),
                .frame => self.encode_frame_batch(encoder, batch),
            }
        }
        if (self.text_pipeline_state) |p| {
            if (sprites.len > 0 and mono_atlas_id != null)
                self.encode_sprites(encoder, p, sprites, mono_atlas_id.?);
        }
        if (self.color_sprite_pipeline_state) |p| {
            if (color_sprites.len > 0 and color_atlas_id != null)
                self.encode_color_sprites(encoder, p, color_sprites, color_atlas_id.?);
        }
    }

    fn encode_blit(self: *Renderer, encoder: Id, tex: Id) void {
        self.encode_fullscreen(encoder, self.blit_pipeline_state, tex);
    }

    fn encode_fullscreen(self: *Renderer, encoder: Id, pipeline_state: ?Id, tex: Id) void {
        _ = self;
        const pipeline = pipeline_state orelse return;
        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});
        objc.msg_send(void, encoder, "setFragmentTexture:atIndex:", .{ tex, @as(NSUInteger, 0) });
        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle, @as(NSUInteger, 0), @as(NSUInteger, 6), @as(NSUInteger, 1),
        });
    }

    // Works out every frost's uniform for this frame, in draw order.
    fn fill_frosts(self: *Renderer, frosts: []const [6]f32, scale: f32, vw: f32, vh: f32) void {
        std.debug.assert(frosts.len <= MAX_FROST);
        std.debug.assert(scale > 0);
        for (frosts, 0..) |fr, i| {
            self.frost_uniforms[i] = .{
                .rect = .{ fr[0] * scale, fr[1] * scale, fr[2] * scale, fr[3] * scale },
                .viewport = .{ vw, vh },
                .corner = fr[4] * scale,
                .tint = self.frost_mix,
                .strength = fr[5],
                .tint_rgb = self.frost_tint,
            };
        }
    }

    // The scene past the backdrop split, each frost drawn where it fell in the draw order:
    // a menu's glass covers a bar drawn before it, where drawing every frost up front would let
    // the bar's items show through.
    fn encode_with_frosts(
        self: *Renderer,
        enc: Id,
        blurred: Id,
        n: usize,
        all: Scene,
        split: [3]usize,
        atlases: [2]?Id,
    ) void {
        std.debug.assert(n <= MAX_FROST);
        std.debug.assert(split[0] <= all[0].len);
        const end = [3]usize{ all[0].len, all[1].len, all[2].len };
        var cur = split;
        var i: usize = 0;
        while (i < n) {
            const at = self.frost_at(i, cur, end);
            var j = i + 1;
            while (j < n and std.mem.eql(usize, &self.frost_at(j, cur, end), &at)) j += 1;
            self.encode_range(enc, all, cur, at, atlases[0], atlases[1]);
            self.draw_frosts(enc, blurred, i, j - i);
            cur = at;
            i = j;
        }
        self.encode_range(enc, all, cur, end, atlases[0], atlases[1]);
    }

    // Frost i's place in the draw order, kept between what is drawn so far and the end.
    fn frost_at(self: *const Renderer, i: usize, lo: [3]usize, hi: [3]usize) [3]usize {
        std.debug.assert(i < MAX_FROST);
        std.debug.assert(lo[0] <= hi[0]);
        if (i >= self.frost_marks.len) return lo;
        const m = self.frost_marks[i];
        var at: [3]usize = undefined;
        for (0..3) |k| at[k] = std.math.clamp(@as(usize, m[k]), lo[k], hi[k]);
        return at;
    }

    // Draws frosts [first, first + count): one instanced quad per rect (x, y, w, h, corner
    // in points), each sampling the pre-blurred backdrop via ../ios/shaders.metal, masked to
    // its own rounded rect. The shader indexes the uniforms by instance_id from 0, so the
    // group's own uniforms go in as the command's bytes (setVertexBytes copies them, so a
    // later group cannot overwrite an earlier one before the GPU reads it).
    fn draw_frosts(self: *Renderer, enc: Id, blurred: Id, first: usize, count: usize) void {
        const pipeline = self.frost_pipeline_state orelse return;
        std.debug.assert(first + count <= MAX_FROST);
        std.debug.assert(count > 0);
        const z: NSUInteger = 0;
        const bytes: *const anyopaque = @ptrCast(&self.frost_uniforms[first]);
        const len: NSUInteger = @intCast(count * @sizeOf(FrostUniform));
        objc.msg_send(void, enc, "setRenderPipelineState:", .{pipeline});
        objc.msg_send(void, enc, "setVertexBytes:length:atIndex:", .{ bytes, len, z });
        objc.msg_send(void, enc, "setFragmentBytes:length:atIndex:", .{ bytes, len, z });
        objc.msg_send(void, enc, "setFragmentTexture:atIndex:", .{ blurred, z });
        objc.msg_send(void, enc, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle, z, @as(NSUInteger, 6), @as(NSUInteger, count),
        });
    }

    // External frames each carry their own texture(s), so they can't share one
    // instanced draw - bind + draw one per primitive. The pipeline is chosen per
    // frame (BGRA vs NV12), so a mixed batch is fine. Bounded by MAX_FRAMES.
    fn encode_frame_batch(self: *Renderer, encoder: Id, batch: []const Primitive) void {
        const set = self.instance_set();
        const ptr = objc.msg_send(*anyopaque, set.frames, "contents", .{});
        const frames: [*]FrameGpu = @ptrCast(@alignCast(ptr));
        for (batch) |prim| {
            const f = prim.frame;
            const tex = f.tex orelse continue;
            const nv12 = f.tex_cbcr != null;
            const want = if (nv12) self.frame_nv12_pipeline_state else self.frame_pipeline_state;
            const p = want orelse continue;
            if (self.frame_offset >= MAX_FRAMES) return; // a UI never stacks this many

            frames[self.frame_offset] = .{
                .bounds = f.bounds,
                .clip_bounds = f.clip_bounds,
                .opacity = f.opacity,
                .csc = f.csc,
            };
            const off = self.frame_offset * @sizeOf(FrameGpu);
            objc.msg_send(void, encoder, "setRenderPipelineState:", .{p});
            objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
                self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
            });
            objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
                set.frames, @as(NSUInteger, off), @as(NSUInteger, 1),
            });
            objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
                set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
            });
            objc.msg_send(void, encoder, "setFragmentTexture:atIndex:", .{
                @as(Id, @ptrCast(tex)), @as(NSUInteger, 0),
            });
            if (f.tex_cbcr) |chroma| {
                // Only NV12 needs the csc uniform and the second plane in the
                // fragment stage; the BGRA pipeline binds neither.
                objc.msg_send(void, encoder, "setFragmentBuffer:offset:atIndex:", .{
                    set.frames, @as(NSUInteger, off), @as(NSUInteger, 0),
                });
                objc.msg_send(void, encoder, "setFragmentTexture:atIndex:", .{
                    @as(Id, @ptrCast(chroma)), @as(NSUInteger, 1),
                });
            }
            if (self.sampler_state) |sampler| {
                objc.msg_send(void, encoder, "setFragmentSamplerState:atIndex:", .{
                    sampler, @as(NSUInteger, 0),
                });
            }
            objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
                MTLPrimitiveType.Triangle, @as(NSUInteger, 0),
                @as(NSUInteger, 6),        @as(NSUInteger, 1),
            });
            self.frame_offset += 1;
        }
    }

    fn ensure_offscreen(self: *Renderer, w_f: objc.CGFloat, h_f: objc.CGFloat) void {
        const w: NSUInteger = @intFromFloat(w_f);
        const h: NSUInteger = @intFromFloat(h_f);
        if (w == 0 or h == 0) return;
        if (self.offscreen_tex != null and self.offscreen_w == w and self.offscreen_h == h) return;
        const t1 = self.make_target(w, h) orelse return;
        const qw = @max(w / BLUR_DOWNSAMPLE, 1);
        const qh = @max(h / BLUR_DOWNSAMPLE, 1);
        const t2 = self.make_target(qw, qh) orelse {
            objc.msg_send(void, t1, "release", .{});
            return;
        };
        const t3 = self.make_target(qw, qh) orelse {
            objc.msg_send(void, t1, "release", .{});
            objc.msg_send(void, t2, "release", .{});
            return;
        };
        if (self.offscreen_tex) |old| objc.msg_send(void, old, "release", .{});
        if (self.blur_a_tex) |old| objc.msg_send(void, old, "release", .{});
        if (self.blur_b_tex) |old| objc.msg_send(void, old, "release", .{});
        self.backdrop_cached = false; // new textures hold nothing yet
        self.offscreen_tex = t1;
        self.blur_a_tex = t2;
        self.blur_b_tex = t3;
        self.offscreen_w = w;
        self.offscreen_h = h;
    }

    fn make_target(self: *Renderer, w: NSUInteger, h: NSUInteger) ?Id {
        std.debug.assert(w > 0 and h > 0);
        const TD = objc.get_class("MTLTextureDescriptor") orelse return null;
        const desc = objc.msg_send(
            Id,
            TD,
            "texture2DDescriptorWithPixelFormat:width:height:mipmapped:",
            .{ MTLPixelFormat.BGRA8Unorm, w, h, objc.NO },
        );
        const usage = MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderRead;
        objc.msg_send(void, desc, "setUsage:", .{usage});
        objc.msg_send(void, desc, "setStorageMode:", .{MTLStorageMode.Private});
        return objc.msg_send(?Id, self.device, "newTextureWithDescriptor:", .{desc});
    }

    fn create_sampler_state(self: *Renderer) ?Id {
        const MTLSamplerDescriptor = objc.get_class("MTLSamplerDescriptor") orelse return null;
        const desc = objc.msg_send(Id, MTLSamplerDescriptor, "new", .{});

        objc.msg_send(void, desc, "setMinFilter:", .{MTLSamplerMinMagFilter.Linear});
        objc.msg_send(void, desc, "setMagFilter:", .{MTLSamplerMinMagFilter.Linear});

        const state = objc.msg_send(?Id, self.device, "newSamplerStateWithDescriptor:", .{desc});
        objc.msg_send(void, desc, "release", .{});
        return state;
    }

    fn create_pipeline_state(
        self: *Renderer,
        vertex_name: [:0]const u8,
        fragment_name: [:0]const u8,
    ) ?Id {
        return self.create_pipeline_src(@embedFile("shaders.metal"), vertex_name, fragment_name);
    }

    // iOS keeps its frosted-glass shader in its own platform dir; build that pipeline
    // from that source rather than the shared one.
    fn create_frost_pipeline(self: *Renderer) ?Id {
        return self.create_pipeline_src(
            @embedFile("../ios/shaders.metal"),
            "frost_vertex",
            "frost_fragment",
        );
    }

    fn create_pipeline_src(
        self: *Renderer,
        shader_source: [:0]const u8,
        vertex_name: [:0]const u8,
        fragment_name: [:0]const u8,
    ) ?Id {
        const NSString = objc.get_class("NSString") orelse return null;
        const source_str = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{
            shader_source.ptr,
        });

        const MTLCompileOptions = objc.get_class("MTLCompileOptions") orelse return null;
        const options = objc.msg_send(Id, MTLCompileOptions, "new", .{});
        // The pipeline state retains what it needs, so these build-time objects
        // (options/library/functions/descriptor) are released once it is built.
        defer objc.msg_send(void, options, "release", .{});

        var error_ptr: ?Id = null;
        const library = objc.msg_send(?Id, self.device, "newLibraryWithSource:options:error:", .{
            source_str, options, &error_ptr,
        });

        if (library == null) {
            if (error_ptr) |err| {
                const desc = objc.msg_send(Id, err, "localizedDescription", .{});
                const cstr = objc.msg_send([*:0]const u8, desc, "UTF8String", .{});
                std.debug.print("shader compile error: {s}\n", .{cstr});
            }
            return null;
        }
        defer objc.msg_send(void, library.?, "release", .{});

        const v_name = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{vertex_name.ptr});
        const f_name = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{fragment_name.ptr});

        const vertex_func = objc.msg_send(?Id, library.?, "newFunctionWithName:", .{v_name});
        defer if (vertex_func) |o| objc.msg_send(void, o, "release", .{});
        const fragment_func = objc.msg_send(?Id, library.?, "newFunctionWithName:", .{f_name});
        defer if (fragment_func) |o| objc.msg_send(void, o, "release", .{});

        if (vertex_func == null or fragment_func == null) {
            std.debug.print("missing shader func: {s} / {s}\n", .{ vertex_name, fragment_name });
            return null;
        }

        const MTLRenderPipelineDescriptor =
            objc.get_class("MTLRenderPipelineDescriptor") orelse return null;
        const desc = objc.msg_send(Id, MTLRenderPipelineDescriptor, "new", .{});
        defer objc.msg_send(void, desc, "release", .{});

        objc.msg_send(void, desc, "setVertexFunction:", .{vertex_func.?});
        objc.msg_send(void, desc, "setFragmentFunction:", .{fragment_func.?});

        const color_attachments = objc.msg_send(Id, desc, "colorAttachments", .{});
        const color_attachment0 = objc.msg_send(
            Id,
            color_attachments,
            "objectAtIndexedSubscript:",
            .{@as(NSUInteger, 0)},
        );
        objc.msg_send(void, color_attachment0, "setPixelFormat:", .{MTLPixelFormat.BGRA8Unorm});

        // Premultiplied alpha: src + dst*(1-src.a).
        objc.msg_send(void, color_attachment0, "setBlendingEnabled:", .{objc.YES});
        objc.msg_send(void, color_attachment0, "setSourceRGBBlendFactor:", .{@as(NSUInteger, 4)});
        objc.msg_send(void, color_attachment0, "setDestinationRGBBlendFactor:", .{
            @as(NSUInteger, 5),
        });
        objc.msg_send(void, color_attachment0, "setSourceAlphaBlendFactor:", .{@as(NSUInteger, 1)});
        objc.msg_send(void, color_attachment0, "setDestinationAlphaBlendFactor:", .{
            @as(NSUInteger, 5),
        });

        var pipeline_error: ?Id = null;
        const pipeline_state = objc.msg_send(
            ?Id,
            self.device,
            "newRenderPipelineStateWithDescriptor:error:",
            .{ desc, &pipeline_error },
        );

        if (pipeline_state == null) {
            std.debug.print("pipeline state creation failed\n", .{});
            return null;
        }

        return pipeline_state;
    }

    fn encode_quad_batch(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        batch: []const Primitive,
    ) void {
        const set = self.instance_set();
        std.debug.assert(batch.len > 0);
        std.debug.assert(self.quad_offset <= set.quad_cap);
        if (self.quad_offset + batch.len > set.quad_cap) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const quad_ptr = objc.msg_send(*anyopaque, set.quads, "contents", .{});
        const quad_contents: [*]Quad = @ptrCast(@alignCast(quad_ptr));
        for (batch, 0..) |prim, idx| {
            quad_contents[self.quad_offset + idx] = prim.quad;
        }

        const buffer_offset = self.quad_offset * @sizeOf(Quad);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.quads, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, batch.len),
        });

        self.quad_offset += batch.len;
    }

    fn encode_sprites(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        sprites: []const MonochromeSprite,
        atlas: Id,
    ) void {
        const set = self.instance_set();
        std.debug.assert(sprites.len > 0);
        std.debug.assert(self.sprite_offset <= set.sprite_cap);
        if (self.sprite_offset + sprites.len > set.sprite_cap) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const sprite_ptr = objc.msg_send(*anyopaque, set.sprites, "contents", .{});
        const sprite_contents: [*]MonochromeSprite = @ptrCast(@alignCast(sprite_ptr));
        @memcpy(sprite_contents[self.sprite_offset..][0..sprites.len], sprites);

        const buffer_offset = self.sprite_offset * @sizeOf(MonochromeSprite);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.sprites, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "setFragmentTexture:atIndex:", .{ atlas, @as(NSUInteger, 0) });

        if (self.sampler_state) |sampler| {
            objc.msg_send(void, encoder, "setFragmentSamplerState:atIndex:", .{
                sampler,
                @as(NSUInteger, 0),
            });
        }

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, sprites.len),
        });

        self.sprite_offset += sprites.len;
    }

    fn encode_color_sprites(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        sprites: []const PolychromeSprite,
        atlas: Id,
    ) void {
        const set = self.instance_set();
        std.debug.assert(sprites.len > 0);
        std.debug.assert(self.color_sprite_offset <= MAX_COLOR_SPRITES);
        if (self.color_sprite_offset + sprites.len > MAX_COLOR_SPRITES) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const contents_ptr = objc.msg_send(*anyopaque, set.color_sprites, "contents", .{});
        const contents: [*]PolychromeSprite = @ptrCast(@alignCast(contents_ptr));
        @memcpy(contents[self.color_sprite_offset..][0..sprites.len], sprites);

        const buffer_offset = self.color_sprite_offset * @sizeOf(PolychromeSprite);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.color_sprites, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "setFragmentTexture:atIndex:", .{ atlas, @as(NSUInteger, 0) });

        if (self.sampler_state) |sampler| {
            objc.msg_send(void, encoder, "setFragmentSamplerState:atIndex:", .{
                sampler,
                @as(NSUInteger, 0),
            });
        }

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, sprites.len),
        });

        self.color_sprite_offset += sprites.len;
    }

    fn encode_polyline_batch(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        batch: []const Primitive,
    ) void {
        const set = self.instance_set();
        std.debug.assert(batch.len > 0);
        std.debug.assert(self.polyline_offset <= MAX_POLYLINES);
        if (self.polyline_offset + batch.len > MAX_POLYLINES) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const contents_ptr = objc.msg_send(*anyopaque, set.polylines, "contents", .{});
        const contents: [*]Polyline = @ptrCast(@alignCast(contents_ptr));
        for (batch, 0..) |prim, idx| {
            contents[self.polyline_offset + idx] = prim.polyline;
        }

        const buffer_offset = self.polyline_offset * @sizeOf(Polyline);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.polylines, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, batch.len),
        });

        self.polyline_offset += batch.len;
    }

    fn encode_line_batch(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        batch: []const Primitive,
    ) void {
        const set = self.instance_set();
        std.debug.assert(batch.len > 0);
        std.debug.assert(self.line_offset <= MAX_LINES);
        if (self.line_offset + batch.len > MAX_LINES) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const contents_ptr = objc.msg_send(*anyopaque, set.lines, "contents", .{});
        const contents: [*]LineSegment = @ptrCast(@alignCast(contents_ptr));
        for (batch, 0..) |prim, idx| {
            contents[self.line_offset + idx] = prim.line_segment;
        }

        const buffer_offset = self.line_offset * @sizeOf(LineSegment);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.lines, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, batch.len),
        });

        self.line_offset += batch.len;
    }

    fn encode_ring_batch(
        self: *Renderer,
        encoder: Id,
        pipeline: Id,
        batch: []const Primitive,
    ) void {
        const set = self.instance_set();
        std.debug.assert(batch.len > 0);
        std.debug.assert(self.ring_offset <= MAX_RINGS);
        if (self.ring_offset + batch.len > MAX_RINGS) return;

        objc.msg_send(void, encoder, "setRenderPipelineState:", .{pipeline});

        const contents_ptr = objc.msg_send(*anyopaque, set.rings, "contents", .{});
        const contents: [*]RingChart = @ptrCast(@alignCast(contents_ptr));
        for (batch, 0..) |prim, idx| {
            contents[self.ring_offset + idx] = prim.ring_chart;
        }

        const buffer_offset = self.ring_offset * @sizeOf(RingChart);
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            self.unit_vertex_buffer, @as(NSUInteger, 0), @as(NSUInteger, 0),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.rings, @as(NSUInteger, buffer_offset), @as(NSUInteger, 1),
        });
        objc.msg_send(void, encoder, "setVertexBuffer:offset:atIndex:", .{
            set.viewport, @as(NSUInteger, 0), @as(NSUInteger, 2),
        });

        objc.msg_send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
            MTLPrimitiveType.Triangle,
            @as(NSUInteger, 0),
            @as(NSUInteger, 6),
            @as(NSUInteger, batch.len),
        });

        self.ring_offset += batch.len;
    }
};

extern "c" fn MTLCreateSystemDefaultDevice() ?Id;

// CoreVideo zero-copy import. A CVPixelBuffer (IOSurface-backed) is bound to Metal
// textures through the cache without a copy; the plane textures stay valid only
// while their CVMetalTexture refs live, so the caller holds those refs until the
// GPU is done. CV refs are CF objects, released with CFRelease.
const CVReturn = i32;
extern "CoreVideo" fn CVMetalTextureCacheCreate(
    allocator: ?*anyopaque,
    cache_attrs: ?*anyopaque,
    device: Id,
    texture_attrs: ?*anyopaque,
    cache_out: *?*anyopaque,
) CVReturn;
extern "CoreVideo" fn CVMetalTextureCacheCreateTextureFromImage(
    allocator: ?*anyopaque,
    cache: ?*anyopaque,
    image: ?*anyopaque,
    texture_attrs: ?*anyopaque,
    pixel_format: NSUInteger,
    width: usize,
    height: usize,
    plane_index: usize,
    texture_out: *?*anyopaque,
) CVReturn;
extern "CoreVideo" fn CVMetalTextureGetTexture(image: ?*anyopaque) ?Id;
extern "CoreVideo" fn CVMetalTextureCacheFlush(cache: ?*anyopaque, options: u64) void;
extern "CoreVideo" fn CVPixelBufferGetWidth(pixel_buffer: ?*anyopaque) usize;
extern "CoreVideo" fn CVPixelBufferGetHeight(pixel_buffer: ?*anyopaque) usize;
extern "CoreVideo" fn CVBufferRetain(buffer: ?*anyopaque) ?*anyopaque;
extern "CoreVideo" fn CVBufferRelease(buffer: ?*anyopaque) void;
extern "CoreFoundation" fn CFRelease(cf: ?*anyopaque) void;

const DISPATCH_TIME_NOW: u64 = 0;
extern "c" fn dispatch_semaphore_create(value: isize) ?Id;
extern "c" fn dispatch_semaphore_wait(semaphore: Id, timeout: u64) isize;
extern "c" fn dispatch_semaphore_signal(semaphore: Id) isize;
extern "c" fn dispatch_time(when: u64, delta: i64) u64;
