const std = @import("std");
const objc = @import("objc.zig");
const metal = @import("metal.zig");
const text_system = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const atlas_pack = @import("../../atlas_pack.zig");

const Allocator = std.mem.Allocator;
const GlyphBitmap = text_system.GlyphBitmap;
const AtlasTile = text_system.AtlasTile;

const Id = objc.Id;
const NSUInteger = objc.NSUInteger;

pub const MTLPixelFormat = struct {
    pub const R8Unorm: NSUInteger = 10;
    pub const RGBA8Unorm: NSUInteger = 70;
};

pub const MTLTextureUsage = struct {
    pub const ShaderRead: NSUInteger = 0x0001;
};

pub const MTLStorageMode = struct {
    pub const Shared: NSUInteger = 0;
    pub const Managed: NSUInteger = 1;
};

// iOS has no Managed storage (it aborts Metal validation), so the CPU-written
// atlas uses Shared there; macOS keeps Managed for discrete-GPU upload.
const atlas_storage_mode: NSUInteger = if (@import("builtin").os.tag == .ios)
    MTLStorageMode.Shared
else
    MTLStorageMode.Managed;

const MTLRegion = extern struct {
    origin: extern struct { x: NSUInteger, y: NSUInteger, z: NSUInteger },
    size: extern struct { width: NSUInteger, height: NSUInteger, depth: NSUInteger },
};

pub fn MetalAtlas(comptime fmt: NSUInteger, comptime bpp: u32) type {
    return struct {
        allocator: Allocator,
        device: Id,

        texture: ?Id = null,
        // No texture could be made since the last frame boundary: not tried again before the
        // next one, or every glyph of the frame would ask the device in turn.
        make_failed: bool = false,
        // Frames in a row that ended that way, and whether the caller is asked for another:
        // a failure that passes then heals without waiting for input, and one that stays
        // stops costing frames after MAKE_RETRIES of them.
        failed_frames: u8 = 0,
        retry: bool = false,
        pack: atlas_pack.Pack = atlas_pack.Pack.init(LIMITS, bpp != 1),

        pub const INITIAL_SIZE: u32 = 2048;
        // One byte a pixel grows to 4096 (16 MiB); four bytes stay at 2048 (16 MiB). Every
        // Metal device takes a 4096 texture.
        pub const MAX_SIZE: u32 = if (bpp == 1) 4096 else 2048;
        pub const LIMITS: atlas_pack.Limits = .{ .initial = INITIAL_SIZE, .max = MAX_SIZE };
        pub const PIXEL_FORMAT: NSUInteger = fmt;
        pub const BYTES_PER_PIXEL: u32 = bpp;
        pub const MAKE_RETRIES: u8 = 8;
        // Emptying a texture writes this many bytes of zeros a call: a whole row of the widest
        // atlas at least, and at most ZERO_CALLS_MAX calls for the largest.
        const ZERO_BAND: u32 = 16 * 1024;
        const ZERO_CALLS_MAX: u32 = MAX_SIZE * MAX_SIZE * bpp / ZERO_BAND;
        comptime {
            std.debug.assert(MAX_SIZE * bpp <= ZERO_BAND);
        }

        const Self = @This();

        pub fn init(allocator: Allocator, device: *anyopaque) Self {
            return .{
                .allocator = allocator,
                .device = metal.Renderer.device_from_opaque(device),
            };
        }

        pub fn deinit(self: *Self) void {
            self.pack.deinit(self.allocator);
            if (self.texture) |tex| objc.msg_send(void, tex, "release", .{});
            self.texture = null;
        }

        pub fn get(self: *Self, key: u64) ?AtlasTile {
            return self.pack.get(key);
        }

        // Once a frame, after it is recorded and before it is drawn. True when the atlas
        // was rebuilt: every tile is gone, so the frame must not be drawn.
        pub fn boundary(self: *Self) bool {
            self.note_make();
            switch (self.pack.boundary()) {
                .none => return false,
                .clear => self.replace_texture(self.pack.size),
                .grow => |size| {
                    std.debug.assert(size <= MAX_SIZE);
                    std.debug.assert(size == self.pack.size);
                    self.grow_texture(size);
                },
            }
            return true;
        }

        pub fn generation(self: *const Self) u32 {
            return self.pack.generation;
        }

        // The frame at the last boundary went out with tiles missing: it needs more than
        // the largest atlas holds.
        pub fn short(self: *const Self) bool {
            return self.pack.short;
        }

        // It did, and a clear will make room once the pack's hold ends: the caller keeps
        // drawing frames until this turns false.
        pub fn waiting(self: *const Self) bool {
            return self.pack.waiting;
        }

        pub fn tile_count(self: *const Self) u32 {
            return self.pack.count();
        }

        // A tile was refused for want of room since the last boundary (not for its size).
        pub fn starved(self: *const Self) bool {
            return self.pack.starved;
        }

        // `key` was refused for want of room and would be again: ask before paying for its
        // pixels.
        pub fn refused(self: *Self, key: u64) bool {
            return self.pack.refused(key);
        }

        // The frame at the last boundary went out without a texture to hold its glyphs: the
        // caller draws another, which tries to make one again.
        pub fn retrying(self: *const Self) bool {
            return self.retry;
        }

        // At a boundary: what the frame's attempt to make a texture came to.
        fn note_make(self: *Self) void {
            if (self.make_failed) {
                if (self.failed_frames == 0) std.log.scoped(.zigui_atlas).warn(
                    "no {d} px atlas texture could be made: glyphs are not drawn",
                    .{self.pack.size},
                );
                self.failed_frames +|= 1;
            } else if (self.texture != null) self.failed_frames = 0;
            self.retry = self.make_failed and self.failed_frames <= MAKE_RETRIES;
            self.make_failed = false;
            std.debug.assert(!self.retry or self.texture == null);
            std.debug.assert(!self.retry or self.failed_frames > 0);
        }

        // The texture at the pack's new size. When the device cannot make it, the pack is told
        // the size before is its last and the atlas is emptied at that size.
        fn grow_texture(self: *Self, size: u32) void {
            std.debug.assert(size >= INITIAL_SIZE * 2);
            std.debug.assert(size <= MAX_SIZE);
            if (self.texture == null) return; // the next tile makes it, at this size
            const made = self.make_texture(size) orelse {
                self.pack.refuse_grow(size / 2);
                return self.replace_texture(size / 2);
            };
            self.swap_texture(made);
        }

        // An empty texture of `size` in place of the one there is. A new one, not the old one
        // wiped: a frame still in flight samples the old one, and holds it until it is done.
        // When none can be made the old one is wiped after all.
        fn replace_texture(self: *Self, size: u32) void {
            std.debug.assert(size == self.pack.size);
            const old = self.texture orelse return; // nothing uploaded yet: nothing to empty
            if (self.make_texture(size)) |made| return self.swap_texture(made);
            zero(old, size);
        }

        fn swap_texture(self: *Self, made: Id) void {
            const old = self.texture;
            std.debug.assert(old == null or old.? != made);
            self.texture = made;
            if (old) |tex| objc.msg_send(void, tex, "release", .{});
            std.debug.assert(self.texture != null);
        }

        pub fn get_or_insert(
            self: *Self,
            key: u64,
            bitmap: ?GlyphBitmap,
            raster_origin: geometry.Point(i32),
        ) ?AtlasTile {
            if (self.pack.get(key)) |tile| return tile;

            const bmp = bitmap orelse return null;
            if (bmp.width == 0 or bmp.height == 0) return null;
            // bpp fixes this atlas's stride; a mismatched payload corrupts the upload math.
            if (bpp == 1 and bmp.is_colored) return null;
            if (bpp != 1 and !bmp.is_colored) return null;

            self.ensure_texture();
            if (self.texture == null) return null;

            const tile = self.pack.place(self.allocator, key, bmp.width, bmp.height, raster_origin);
            const placed = tile orelse return null;
            self.upload_region(placed.bounds, bmp);
            return placed;
        }

        fn ensure_texture(self: *Self) void {
            if (self.texture != null or self.make_failed) return;
            self.texture = self.make_texture(self.pack.size);
            self.make_failed = self.texture == null;
            std.debug.assert(self.make_failed != (self.texture != null));
        }

        // A texture of `size`, every pixel zero, or null. Metal does not promise what a new
        // texture holds, and tiles leave their padding unwritten: a linear sample at a tile's
        // edge reads that padding.
        fn make_texture(self: *Self, size: u32) ?Id {
            std.debug.assert(size >= INITIAL_SIZE);
            std.debug.assert(size <= MAX_SIZE);
            const MTLTextureDescriptor = objc.get_class("MTLTextureDescriptor") orelse return null;

            const desc_selector = "texture2DDescriptorWithPixelFormat:width:height:mipmapped:";
            const desc = objc.msg_send(Id, MTLTextureDescriptor, desc_selector, .{
                fmt,
                @as(NSUInteger, size),
                @as(NSUInteger, size),
                objc.NO,
            });

            objc.msg_send(void, desc, "setUsage:", .{MTLTextureUsage.ShaderRead});
            objc.msg_send(void, desc, "setStorageMode:", .{atlas_storage_mode});

            const tex = objc.msg_send(?Id, self.device, "newTextureWithDescriptor:", .{desc});
            if (tex) |t| zero(t, size);
            return tex;
        }

        // Writes zeros over the whole texture from a band on the stack, so emptying one never
        // waits on memory. Once per texture made or emptied, never per frame.
        fn zero(tex: Id, size: u32) void {
            std.debug.assert(size >= INITIAL_SIZE);
            std.debug.assert(size <= MAX_SIZE);
            const row_bytes = size * bpp;
            var band: [ZERO_BAND]u8 = @splat(0);
            const rows: u32 = ZERO_BAND / row_bytes;
            std.debug.assert(rows >= 1);
            std.debug.assert(size % rows == 0); // both are powers of two
            std.debug.assert(size / rows <= ZERO_CALLS_MAX);
            var y: u32 = 0;
            while (y < size) : (y += rows) {
                const region = MTLRegion{
                    .origin = .{ .x = 0, .y = y, .z = 0 },
                    .size = .{ .width = size, .height = rows, .depth = 1 },
                };
                objc.msg_send(void, tex, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", .{
                    region,
                    @as(NSUInteger, 0),
                    @as(*const anyopaque, &band),
                    @as(NSUInteger, row_bytes),
                });
            }
            std.debug.assert(y == size);
        }

        fn upload_region(self: *Self, bounds: geometry.Bounds(u32), bitmap: GlyphBitmap) void {
            const tex = self.texture orelse return;

            const region = MTLRegion{
                .origin = .{ .x = bounds.origin.x, .y = bounds.origin.y, .z = 0 },
                .size = .{ .width = bitmap.width, .height = bitmap.height, .depth = 1 },
            };

            objc.msg_send(void, tex, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", .{
                region,
                @as(NSUInteger, 0),
                @as(*const anyopaque, bitmap.data.ptr),
                @as(NSUInteger, bitmap.width * bpp),
            });
        }

        pub fn get_texture(self: *Self) ?*anyopaque {
            if (self.texture) |tex| return @ptrCast(tex);
            return null;
        }

        pub fn get_texture_size(self: *Self) u32 {
            std.debug.assert(self.pack.size >= INITIAL_SIZE);
            return self.pack.size;
        }
    };
}

pub const MetalMonoAtlas = MetalAtlas(MTLPixelFormat.R8Unorm, 1);
pub const MetalColorAtlas = MetalAtlas(MTLPixelFormat.RGBA8Unorm, 4);
