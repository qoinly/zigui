// D3D11 glyph/icon atlas, the MetalAtlas analogue. One texture so every glyph
// draws from a single SRV bind (no per-glyph resource churn); a shelf allocator
// packs tiles since glyphs are added once and never freed. Where tiles go, and
// growing or clearing when they no longer fit, is atlas_pack.zig's; this file
// makes the texture match.

const std = @import("std");
const win32 = @import("win32.zig");
const d3d11 = @import("d3d11.zig");
const dxgi = @import("dxgi.zig");
const com = @import("com.zig");
const text_system = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const atlas_pack = @import("../../atlas_pack.zig");

const Allocator = std.mem.Allocator;
const GlyphBitmap = text_system.GlyphBitmap;
const AtlasTile = text_system.AtlasTile;

pub fn WinAtlas(comptime format: u32, comptime bpp: u32) type {
    return struct {
        allocator: Allocator,
        device: *d3d11.ID3D11Device,
        context: *d3d11.ID3D11DeviceContext,

        // COM interfaces held opaque (released generically via com.release, never
        // re-cast): texture is ID3D11Texture2D, srv is ID3D11ShaderResourceView.
        texture: ?*anyopaque = null,
        srv: ?*anyopaque = null,
        pack: atlas_pack.Pack = atlas_pack.Pack.init(LIMITS, bpp != 1),

        pub const INITIAL_SIZE: u32 = 1024;
        // One byte a pixel grows to 4096 (16 MiB), four bytes to 2048 (16 MiB). Direct3D
        // takes a 4096 texture from feature level 9_3 up.
        pub const MAX_SIZE: u32 = if (bpp == 1) 4096 else 2048;
        pub const LIMITS: atlas_pack.Limits = .{ .initial = INITIAL_SIZE, .max = MAX_SIZE };
        pub const BYTES_PER_PIXEL: u32 = bpp;

        const Self = @This();

        pub fn init(allocator: Allocator, device: *anyopaque) Self {
            const dev: *d3d11.ID3D11Device = @ptrCast(@alignCast(device));
            // D3D11: a live device always hands back its immediate context.
            const ctx = dev.get_immediate_context() orelse unreachable;
            return .{ .allocator = allocator, .device = dev, .context = ctx };
        }

        pub fn deinit(self: *Self) void {
            self.pack.deinit(self.allocator);
            com.release(&self.srv);
            com.release(&self.texture);
        }

        pub fn get(self: *Self, key: u64) ?AtlasTile {
            return self.pack.get(key);
        }

        // Once a frame, after it is recorded and before it is drawn. True when the atlas
        // was rebuilt: every tile is gone, so the frame must not be drawn. Grown or only
        // cleared, the texture goes and the next tile makes one, zeroed, at the pack's size.
        pub fn boundary(self: *Self) bool {
            switch (self.pack.boundary()) {
                .none => return false,
                .clear => {},
                .grow => |size| std.debug.assert(size <= MAX_SIZE and size == self.pack.size),
            }
            com.release(&self.srv);
            com.release(&self.texture);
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

        pub fn get_or_insert(
            self: *Self,
            key: u64,
            bitmap: ?GlyphBitmap,
            raster_origin: geometry.Point(i32),
        ) ?AtlasTile {
            if (self.pack.get(key)) |tile| return tile;

            const bmp = bitmap orelse return null;
            if (bmp.width == 0 or bmp.height == 0) return null;
            if (bpp == 1 and bmp.is_colored) return null;
            if (bpp != 1 and !bmp.is_colored) return null;

            self.ensure_texture();
            if (self.texture == null) return null;

            const tile = self.pack.place(
                self.allocator,
                key,
                bmp.width,
                bmp.height,
                raster_origin,
            ) orelse return null;
            self.upload_region(tile.bounds, bmp);
            return tile;
        }

        fn ensure_texture(self: *Self) void {
            if (self.texture != null) return;
            if (self.make_texture()) return;
            // The size a grow asked for cannot be made: back to the one before it, for good.
            if (self.pack.size == INITIAL_SIZE or self.pack.count() != 0) return;
            self.pack.refuse_grow(self.pack.size / 2);
            _ = self.make_texture();
        }

        // A texture of the pack's size, every texel zero: an upload never writes a tile's
        // padding, and the sampler is linear, so what is left there shows at a tile's edge.
        fn make_texture(self: *Self) bool {
            std.debug.assert(self.texture == null and self.srv == null);
            const side: usize = self.pack.size;
            const zeros = self.allocator.alloc(u8, side * side * bpp) catch return false;
            defer self.allocator.free(zeros);
            @memset(zeros, 0);
            const desc = d3d11.D3D11_TEXTURE2D_DESC{
                .Width = self.pack.size,
                .Height = self.pack.size,
                .MipLevels = 1,
                .ArraySize = 1,
                .Format = format,
                .SampleDesc = .{ .Count = 1, .Quality = 0 },
                .Usage = d3d11.D3D11_USAGE_DEFAULT,
                .BindFlags = d3d11.D3D11_BIND_SHADER_RESOURCE,
                .CPUAccessFlags = 0,
                .MiscFlags = 0,
            };
            const init_data = d3d11.D3D11_SUBRESOURCE_DATA{
                .pSysMem = zeros.ptr,
                .SysMemPitch = self.pack.size * bpp,
                .SysMemSlicePitch = 0,
            };
            var tex: ?*anyopaque = null;
            if (com.failed(self.device.create_texture2d(&desc, &init_data, &tex))) return false;

            // Commit both only on full success; an SRV failure must not leave a
            // texture with no view (a permanent half-init that never retries).
            var srv: ?*anyopaque = null;
            if (com.failed(self.device.create_srv(tex.?, null, &srv))) {
                com.release(&tex);
                return false;
            }
            self.texture = tex;
            self.srv = srv;
            return true;
        }

        fn upload_region(self: *Self, bounds: geometry.Bounds(u32), bitmap: GlyphBitmap) void {
            const tex = self.texture orelse return;
            std.debug.assert(bitmap.width == bounds.size.width);
            std.debug.assert(bitmap.height == bounds.size.height);
            std.debug.assert(bitmap.data.len >= @as(usize, bitmap.width) * bitmap.height * bpp);

            const box = d3d11.D3D11_BOX{
                .left = bounds.origin.x,
                .top = bounds.origin.y,
                .front = 0,
                .right = bounds.origin.x + bitmap.width,
                .bottom = bounds.origin.y + bitmap.height,
                .back = 1,
            };
            self.context.update_subresource(tex, 0, &box, bitmap.data.ptr, bitmap.width * bpp, 0);
        }

        pub fn get_texture(self: *Self) ?*anyopaque {
            return self.srv;
        }

        pub fn get_texture_size(self: *Self) u32 {
            return self.pack.size;
        }
    };
}

pub const WinMonoAtlas = WinAtlas(dxgi.DXGI_FORMAT_R8_UNORM, 1);
pub const WinColorAtlas = WinAtlas(dxgi.DXGI_FORMAT_R8G8B8A8_UNORM, 4);
