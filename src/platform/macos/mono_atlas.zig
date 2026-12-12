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
        pack: atlas_pack.Pack = atlas_pack.Pack.init(LIMITS, bpp != 1),

        pub const INITIAL_SIZE: u32 = 2048;
        // One byte a pixel grows to 4096 (16 MiB); four bytes stay at 2048 (16 MiB). Every
        // Metal device takes a 4096 texture.
        pub const MAX_SIZE: u32 = if (bpp == 1) 4096 else 2048;
        pub const LIMITS: atlas_pack.Limits = .{ .initial = INITIAL_SIZE, .max = MAX_SIZE };
        pub const PIXEL_FORMAT: NSUInteger = fmt;
        pub const BYTES_PER_PIXEL: u32 = bpp;

        const Self = @This();

        pub fn init(allocator: Allocator, device: *anyopaque) Self {
            return .{
                .allocator = allocator,
                .device = metal.Renderer.device_from_opaque(device),
            };
        }

        pub fn deinit(self: *Self) void {
            self.pack.deinit(self.allocator);
        }

        pub fn get(self: *Self, key: u64) ?AtlasTile {
            return self.pack.get(key);
        }

        // Once a frame, after it is recorded and before it is drawn. True when the atlas
        // was rebuilt: every tile is gone, so the frame must not be drawn.
        pub fn boundary(self: *Self) bool {
            switch (self.pack.boundary()) {
                .none => return false,
                .grow => |size| std.debug.assert(size <= MAX_SIZE and size == self.pack.size),
                .clear => std.debug.assert(self.pack.size == MAX_SIZE),
            }
            // A clear gets a new texture too: tiles leave their padding unwritten, and the
            // old pixels there would bleed into a neighbour's edge.
            self.drop_texture();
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

        // A command buffer still in flight retains the texture it samples, so the release
        // here frees it only once that frame is done.
        fn drop_texture(self: *Self) void {
            const old = self.texture orelse return;
            self.texture = null;
            objc.msg_send(void, old, "release", .{});
            std.debug.assert(self.texture == null);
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

            const tile = self.pack.place(self.allocator, key, bmp.width, bmp.height, raster_origin) orelse return null;
            self.upload_region(tile.bounds, bmp);
            return tile;
        }

        fn ensure_texture(self: *Self) void {
            if (self.texture != null) return;

            const MTLTextureDescriptor = objc.get_class("MTLTextureDescriptor") orelse return;

            const desc_selector = "texture2DDescriptorWithPixelFormat:width:height:mipmapped:";
            const desc = objc.msg_send(Id, MTLTextureDescriptor, desc_selector, .{
                fmt,
                @as(NSUInteger, self.pack.size),
                @as(NSUInteger, self.pack.size),
                objc.NO,
            });

            objc.msg_send(void, desc, "setUsage:", .{MTLTextureUsage.ShaderRead});
            objc.msg_send(void, desc, "setStorageMode:", .{atlas_storage_mode});

            self.texture = objc.msg_send(?Id, self.device, "newTextureWithDescriptor:", .{desc});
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
