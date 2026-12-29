const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const atlas_pack = @import("../../atlas_pack.zig");
const host = @import("host.zig");

pub const MonoAtlas = Atlas(1);
pub const ColorAtlas = Atlas(4);

const INITIAL_SIZE: u32 = 1024;
pub const TILE_SIDE_MAX: u32 = INITIAL_SIZE - 1;

fn Atlas(comptime bytes_per_pixel: u32) type {
    comptime std.debug.assert(bytes_per_pixel == 1 or bytes_per_pixel == 4);
    return struct {
        allocator: std.mem.Allocator,
        pack: atlas_pack.Pack,
        created: bool = false,

        const Self = @This();
        const texture: host.Texture = if (bytes_per_pixel == 1) .glyphs else .color_glyphs;
        const format: host.Format = if (bytes_per_pixel == 1) .r8 else .rgba8;
        const limits: atlas_pack.Limits = .{
            .initial = INITIAL_SIZE,
            .max = if (bytes_per_pixel == 1) 4096 else 2048,
        };

        pub fn init(allocator: std.mem.Allocator, _: *anyopaque) Self {
            const pack = atlas_pack.Pack.init(limits, bytes_per_pixel == 4);
            std.debug.assert(pack.tile_max == TILE_SIDE_MAX);
            return .{
                .allocator = allocator,
                .pack = pack,
            };
        }

        pub fn deinit(self: *Self) void {
            self.pack.deinit(self.allocator);
        }

        pub fn get(self: *Self, key: u64) ?ts.AtlasTile {
            return self.pack.get(key);
        }

        pub fn boundary(self: *Self) bool {
            if (self.pack.boundary() == .none) return false;
            self.created = false;
            return true;
        }

        pub fn generation(self: *const Self) u32 {
            return self.pack.generation;
        }

        pub fn short(self: *const Self) bool {
            return self.pack.short;
        }

        pub fn waiting(self: *const Self) bool {
            return self.pack.waiting;
        }

        pub fn tile_count(self: *const Self) u32 {
            return self.pack.count();
        }

        pub fn starved(self: *const Self) bool {
            return self.pack.starved;
        }

        pub fn refused(self: *Self, key: u64) bool {
            return self.pack.refused(key);
        }

        pub fn get_or_insert(
            self: *Self,
            key: u64,
            bitmap: ?ts.GlyphBitmap,
            raster_origin: geometry.Point(i32),
        ) ?ts.AtlasTile {
            if (self.pack.get(key)) |tile| return tile;
            const pixels = bitmap orelse return null;
            if (pixels.width == 0 or pixels.height == 0) return null;
            if (pixels.bytes_per_pixel() != bytes_per_pixel) return null;
            std.debug.assert(pixels.data.len >= pixels.bytes_per_row() * pixels.height);
            const tile = self.pack.place(
                self.allocator,
                key,
                pixels.width,
                pixels.height,
                raster_origin,
            ) orelse return null;
            std.debug.assert(tile.bounds.origin.x + pixels.width <= self.pack.size);
            std.debug.assert(tile.bounds.origin.y + pixels.height <= self.pack.size);
            self.write(tile.bounds, pixels);
            return tile;
        }

        fn write(self: *Self, at: geometry.Bounds(u32), pixels: ts.GlyphBitmap) void {
            std.debug.assert(at.size.width == pixels.width);
            std.debug.assert(at.size.height == pixels.height);
            const size = self.pack.size;
            if (!self.created) host.create_texture(texture, format, size, size);
            self.created = true;
            host.write_texture(
                texture,
                at.origin.x,
                at.origin.y,
                pixels.width,
                pixels.height,
                pixels.data.ptr,
            );
        }

        pub fn get_texture(_: *Self) ?*anyopaque {
            return null;
        }

        pub fn get_texture_size(self: *Self) u32 {
            std.debug.assert(self.pack.size >= limits.initial);
            return self.pack.size;
        }
    };
}
