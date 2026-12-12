// Vulkan glyph/icon atlas (the WinAtlas analogue): one device-local image,
// shelf-packed, filled through a persistently mapped staging buffer with a
// synchronous one-shot copy per NEW glyph - a cold path; hits come from the
// tiles map. The `device` handed to init is the renderer's DeviceContext
// (what get_device() returns on this backend), not a bare VkDevice.
// Where tiles go, and growing or clearing when they no longer fit, is
// atlas_pack.zig's; this file makes the image match.

const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const vk = @import("vulkan.zig");
const renderer = @import("vulkan_renderer.zig");
const atlas_pack = @import("../../atlas_pack.zig");

const Allocator = std.mem.Allocator;
const GlyphBitmap = ts.GlyphBitmap;
const AtlasTile = ts.AtlasTile;

pub fn LinuxAtlas(comptime format: u32, comptime bpp: u32) type {
    return struct {
        allocator: Allocator,
        ctx: *renderer.DeviceContext,

        image: vk.Image = vk.NULL_HANDLE,
        memory: vk.DeviceMemory = vk.NULL_HANDLE,
        view: vk.ImageView = vk.NULL_HANDLE,
        staging: vk.Buffer = vk.NULL_HANDLE,
        staging_memory: vk.DeviceMemory = vk.NULL_HANDLE,
        staging_mapped: ?[*]u8 = null,
        // No image could be made since the last frame boundary: not tried again before the
        // next, so a device that keeps refusing costs one attempt a frame, not one a glyph.
        make_failed: bool = false,
        // Frames in a row that ended that way, and whether the caller is asked for another:
        // a failure that passes then heals without waiting for input, and one that stays
        // stops costing frames after MAKE_RETRIES of them.
        failed_frames: u8 = 0,
        retry: bool = false,

        pack: atlas_pack.Pack,

        pub const INITIAL_SIZE: u32 = 1024;
        // One byte a pixel grows to 4096 (16 MiB), four bytes to 2048 (16 MiB), or to the
        // device's largest image when that is smaller (the specification allows no less
        // than 4096).
        pub const MAX_SIZE: u32 = if (bpp == 1) 4096 else 2048;
        pub const BYTES_PER_PIXEL: u32 = bpp;
        pub const MAKE_RETRIES: u8 = 8;
        // Staging covers the first atlas size (1 MiB mono / 4 MiB color of VIRTUAL
        // host-visible memory, mapped once); the pack takes no tile larger than that.
        const STAGING_BYTES: usize = @as(usize, INITIAL_SIZE) * INITIAL_SIZE * bpp;

        const Self = @This();
        const Texture = struct { image: vk.Image, memory: vk.DeviceMemory, view: vk.ImageView };

        pub fn init(allocator: Allocator, device: *anyopaque) Self {
            comptime std.debug.assert(bpp == 1 or bpp == 4);
            std.debug.assert(@intFromPtr(device) != 0);
            const ctx: *renderer.DeviceContext = @ptrCast(@alignCast(device));
            const limits = size_limits(ctx.max_image_dim);
            return .{
                .allocator = allocator,
                .ctx = ctx,
                .pack = atlas_pack.Pack.init(limits, bpp != 1),
            };
        }

        // The sizes this atlas takes on a device whose largest 2D image is `device_max`.
        pub fn size_limits(device_max: u32) atlas_pack.Limits {
            const floor = if (device_max == 0) 0 else std.math.floorPowerOfTwo(u32, device_max);
            const max = std.math.clamp(floor, INITIAL_SIZE, MAX_SIZE);
            std.debug.assert(std.math.isPowerOfTwo(max));
            std.debug.assert(@as(u64, max) * max * bpp <= 16 << 20);
            return .{ .initial = INITIAL_SIZE, .max = max };
        }

        pub fn deinit(self: *Self) void {
            self.pack.deinit(self.allocator);
            const ctx = self.ctx;
            _ = ctx.dfns.vkDeviceWaitIdle(ctx.device);
            self.destroy_texture(self.texture());
            if (self.staging != vk.NULL_HANDLE)
                ctx.dfns.vkDestroyBuffer(ctx.device, self.staging, null);
            if (self.staging_memory != vk.NULL_HANDLE)
                ctx.dfns.vkFreeMemory(ctx.device, self.staging_memory, null);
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
                .clear => self.empty(),
                .grow => |size| {
                    std.debug.assert(size <= MAX_SIZE);
                    std.debug.assert(size == self.pack.size);
                    self.grow_texture(size);
                },
            }
            std.debug.assert(self.pack.count() == 0);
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
        // pixels. Starves the atlas as the refusal would.
        pub fn refused(self: *Self, key: u64) bool {
            return self.pack.refused(key);
        }

        // The frame at the last boundary went out without an image to hold its glyphs: the
        // caller draws another, which tries to make one again.
        pub fn retrying(self: *const Self) bool {
            return self.retry;
        }

        // At a boundary: what the frame's attempt to make an image came to.
        fn note_make(self: *Self) void {
            if (self.make_failed) {
                if (self.failed_frames == 0) std.log.scoped(.zigui_atlas).warn(
                    "no {d} px atlas image could be made: glyphs are not drawn",
                    .{self.pack.size},
                );
                self.failed_frames +|= 1;
            } else if (self.image != vk.NULL_HANDLE) self.failed_frames = 0;
            self.retry = self.make_failed and self.failed_frames <= MAKE_RETRIES;
            self.make_failed = false;
            std.debug.assert(!self.retry or self.image == vk.NULL_HANDLE);
            std.debug.assert(!self.retry or self.failed_frames > 0);
        }

        // The image at the pack's new size, emptied. When the device cannot make it, the
        // image there is stays, emptied, and the pack is told that size is its last.
        fn grow_texture(self: *Self, size: u32) void {
            std.debug.assert(size > INITIAL_SIZE);
            std.debug.assert(self.pack.count() == 0);
            if (self.image == vk.NULL_HANDLE) return; // the next tile makes it, at this size
            const made = self.zeroed_texture(size) orelse {
                self.pack.refuse_grow(size / 2);
                return self.empty();
            };
            self.drop_texture();
            self.image = made.image;
            self.memory = made.memory;
            self.view = made.view;
        }

        // The image there is with every texel zero, or no image: one that could not be
        // zeroed still holds the last generation's pixels and is not sampled as if empty.
        // The next tile then makes a new one.
        fn empty(self: *Self) void {
            std.debug.assert(self.pack.count() == 0);
            if (self.image == vk.NULL_HANDLE) return;
            std.debug.assert(self.view != vk.NULL_HANDLE);
            if (!self.zero(self.image)) self.drop_texture();
        }

        fn drop_texture(self: *Self) void {
            std.debug.assert(self.image != vk.NULL_HANDLE);
            std.debug.assert(self.view != vk.NULL_HANDLE);
            const ctx = self.ctx;
            // Nothing in flight may still sample it.
            _ = ctx.dfns.vkDeviceWaitIdle(ctx.device);
            self.destroy_texture(self.texture());
            self.image = vk.NULL_HANDLE;
            self.memory = vk.NULL_HANDLE;
            self.view = vk.NULL_HANDLE;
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
            if (self.image == vk.NULL_HANDLE) return null;

            const tile = self.pack.place(
                self.allocator,
                key,
                bmp.width,
                bmp.height,
                raster_origin,
            ) orelse return null;
            if (!self.upload_region(tile.bounds, bmp)) {
                // Its pixels are not there: asked for again rather than drawn blank for good.
                self.pack.forget(key);
                return null;
            }
            return tile;
        }

        fn ensure_texture(self: *Self) void {
            if (self.image != vk.NULL_HANDLE or self.make_failed) return;
            std.debug.assert(self.view == vk.NULL_HANDLE);
            std.debug.assert(self.pack.count() == 0);
            self.make_failed = true;
            if (self.staging == vk.NULL_HANDLE and !self.create_staging()) return;
            const made = self.zeroed_texture(self.pack.size) orelse return;
            self.image = made.image;
            self.memory = made.memory;
            self.view = made.view;
            self.make_failed = false;
        }

        // A new image of `size` with every texel zero, or nothing.
        fn zeroed_texture(self: *Self, size: u32) ?Texture {
            const made = self.make_texture(size) orelse return null;
            std.debug.assert(made.image != vk.NULL_HANDLE);
            std.debug.assert(made.view != vk.NULL_HANDLE);
            if (!self.zero(made.image)) return self.unmade(made);
            return made;
        }

        // An image of `size` with its memory and view, or nothing at all: a half made one
        // would never be tried again.
        fn make_texture(self: *Self, size: u32) ?Texture {
            std.debug.assert(size >= INITIAL_SIZE);
            std.debug.assert(size <= MAX_SIZE);
            const ctx = self.ctx;
            var made: Texture = .{
                .image = vk.NULL_HANDLE,
                .memory = vk.NULL_HANDLE,
                .view = vk.NULL_HANDLE,
            };
            const info = vk.ImageCreateInfo{
                .format = format,
                .extent = .{ .width = size, .height = size, .depth = 1 },
            };
            if (ctx.dfns.vkCreateImage(ctx.device, &info, null, &made.image) != vk.SUCCESS)
                return null;
            var requirements: vk.MemoryRequirements = undefined;
            ctx.dfns.vkGetImageMemoryRequirements(ctx.device, made.image, &requirements);
            const type_index = ctx.find_memory_type(
                requirements.memory_type_bits,
                vk.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
            ) orelse return self.unmade(made);
            const alloc = vk.MemoryAllocateInfo{
                .allocation_size = requirements.size,
                .memory_type_index = type_index,
            };
            if (ctx.dfns.vkAllocateMemory(ctx.device, &alloc, null, &made.memory) != vk.SUCCESS)
                return self.unmade(made);
            if (ctx.dfns.vkBindImageMemory(ctx.device, made.image, made.memory, 0) != vk.SUCCESS)
                return self.unmade(made);
            const view_info = vk.ImageViewCreateInfo{ .image = made.image, .format = format };
            if (ctx.dfns.vkCreateImageView(ctx.device, &view_info, null, &made.view) != vk.SUCCESS)
                return self.unmade(made);
            return made;
        }

        fn texture(self: *const Self) Texture {
            return .{ .image = self.image, .memory = self.memory, .view = self.view };
        }

        fn unmade(self: *Self, t: Texture) ?Texture {
            self.destroy_texture(t);
            return null;
        }

        fn destroy_texture(self: *Self, t: Texture) void {
            // A view or memory is only ever made for an image.
            std.debug.assert(t.image != vk.NULL_HANDLE or t.view == vk.NULL_HANDLE);
            std.debug.assert(t.image != vk.NULL_HANDLE or t.memory == vk.NULL_HANDLE);
            const ctx = self.ctx;
            if (t.view != vk.NULL_HANDLE) ctx.dfns.vkDestroyImageView(ctx.device, t.view, null);
            if (t.image != vk.NULL_HANDLE) ctx.dfns.vkDestroyImage(ctx.device, t.image, null);
            if (t.memory != vk.NULL_HANDLE) ctx.dfns.vkFreeMemory(ctx.device, t.memory, null);
        }

        // Every texel of `image` to zero, with a clear command: a new image's are undefined
        // and a cleared pack's are the last generation's glyphs. An upload never writes a
        // tile's padding nor the room under a short tile on its shelf, and the sampler is
        // linear, so whatever is left there shows at a tile's edge. Once per rebuild, never
        // per frame. True when the commands ran: the image is then ready to be sampled.
        // False leaves it as it was, to be dropped.
        fn zero(self: *Self, image: vk.Image) bool {
            std.debug.assert(image != vk.NULL_HANDLE);
            // No tile points into what is about to be wiped.
            std.debug.assert(self.pack.count() == 0);
            const ctx = self.ctx;
            const cmd = ctx.upload_cmd;
            if (ctx.dfns.vkResetCommandBuffer(cmd, 0) != vk.SUCCESS) return false;
            const begin = vk.CommandBufferBeginInfo{};
            if (ctx.dfns.vkBeginCommandBuffer(cmd, &begin) != vk.SUCCESS) return false;
            self.barrier(cmd, image, vk.IMAGE_LAYOUT_UNDEFINED, true);
            const none: vk.ClearColorValue = .{ .float32 = .{ 0, 0, 0, 0 } };
            const whole = vk.ImageSubresourceRange{};
            ctx.dfns.vkCmdClearColorImage(
                cmd,
                image,
                vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                &none,
                1,
                @ptrCast(&whole),
            );
            self.barrier(cmd, image, vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, false);
            if (ctx.dfns.vkEndCommandBuffer(cmd) != vk.SUCCESS) return false;
            return self.submit_and_wait();
        }

        // True once the upload commands have run on the device.
        fn submit_and_wait(self: *Self) bool {
            const ctx = self.ctx;
            std.debug.assert(@intFromPtr(ctx.upload_cmd) != 0);
            std.debug.assert(@intFromPtr(ctx.queue) != 0);
            const submit = vk.SubmitInfo{ .command_buffers = @ptrCast(&ctx.upload_cmd) };
            const rc = ctx.dfns.vkQueueSubmit(ctx.queue, 1, @ptrCast(&submit), vk.NULL_HANDLE);
            if (rc != vk.SUCCESS) return false;
            return ctx.dfns.vkQueueWaitIdle(ctx.queue) == vk.SUCCESS;
        }

        // The mapped buffer uploads go through, whole or not at all: a buffer left without
        // its mapping would make every upload fail for good.
        fn create_staging(self: *Self) bool {
            std.debug.assert(self.staging == vk.NULL_HANDLE);
            std.debug.assert(self.staging_mapped == null);
            if (self.make_staging()) return true;
            const ctx = self.ctx;
            if (self.staging != vk.NULL_HANDLE)
                ctx.dfns.vkDestroyBuffer(ctx.device, self.staging, null);
            if (self.staging_memory != vk.NULL_HANDLE)
                ctx.dfns.vkFreeMemory(ctx.device, self.staging_memory, null);
            self.staging = vk.NULL_HANDLE;
            self.staging_memory = vk.NULL_HANDLE;
            return false;
        }

        fn make_staging(self: *Self) bool {
            const ctx = self.ctx;
            const info = vk.BufferCreateInfo{
                .size = STAGING_BYTES,
                .usage = vk.BUFFER_USAGE_TRANSFER_SRC_BIT,
            };
            if (ctx.dfns.vkCreateBuffer(ctx.device, &info, null, &self.staging) != vk.SUCCESS)
                return false;
            var requirements: vk.MemoryRequirements = undefined;
            ctx.dfns.vkGetBufferMemoryRequirements(ctx.device, self.staging, &requirements);
            const wanted =
                vk.MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.MEMORY_PROPERTY_HOST_COHERENT_BIT;
            const type_index = ctx.find_memory_type(requirements.memory_type_bits, wanted) orelse
                return false;
            const alloc = vk.MemoryAllocateInfo{
                .allocation_size = requirements.size,
                .memory_type_index = type_index,
            };
            const dev = ctx.device;
            if (ctx.dfns.vkAllocateMemory(dev, &alloc, null, &self.staging_memory) != vk.SUCCESS)
                return false;
            const bind_rc = ctx.dfns.vkBindBufferMemory(dev, self.staging, self.staging_memory, 0);
            if (bind_rc != vk.SUCCESS) return false;
            var mapped: *anyopaque = undefined;
            if (ctx.dfns.vkMapMemory(dev, self.staging_memory, 0, STAGING_BYTES, 0, &mapped) !=
                vk.SUCCESS) return false;
            self.staging_mapped = @ptrCast(@alignCast(mapped));
            return true;
        }

        // True once the bitmap's pixels are in the image at `bounds`. False leaves the image
        // as it was: nothing was submitted, or the device did not run it.
        fn upload_region(self: *Self, bounds: geometry.Bounds(u32), bitmap: GlyphBitmap) bool {
            const ctx = self.ctx;
            const dst = self.staging_mapped orelse return false;
            std.debug.assert(bitmap.width == bounds.size.width);
            std.debug.assert(bitmap.height == bounds.size.height);
            const byte_count = @as(usize, bitmap.width) * bitmap.height * bpp;
            std.debug.assert(bitmap.data.len >= byte_count);
            std.debug.assert(byte_count <= STAGING_BYTES);
            @memcpy(dst[0..byte_count], bitmap.data[0..byte_count]);

            const cmd = ctx.upload_cmd;
            if (ctx.dfns.vkResetCommandBuffer(cmd, 0) != vk.SUCCESS) return false;
            const begin = vk.CommandBufferBeginInfo{};
            if (ctx.dfns.vkBeginCommandBuffer(cmd, &begin) != vk.SUCCESS) return false;
            self.barrier(cmd, self.image, vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, true);
            const copy = vk.BufferImageCopy{
                .image_offset = .{
                    .x = @intCast(bounds.origin.x),
                    .y = @intCast(bounds.origin.y),
                },
                .image_extent = .{ .width = bitmap.width, .height = bitmap.height, .depth = 1 },
            };
            ctx.dfns.vkCmdCopyBufferToImage(
                cmd,
                self.staging,
                self.image,
                vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                1,
                @ptrCast(&copy),
            );
            self.barrier(cmd, self.image, vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, false);
            if (ctx.dfns.vkEndCommandBuffer(cmd) != vk.SUCCESS) return false;
            // Synchronous wait: acceptable because this runs once per new glyph,
            // never per frame; hits come straight from the tiles map.
            return self.submit_and_wait();
        }

        // `image` into the transfer layout from `old_layout` (undefined drops what it held),
        // or back out of it to be sampled.
        fn barrier(
            self: *Self,
            cmd: *vk.CommandBuffer,
            image: vk.Image,
            old_layout: u32,
            to_transfer: bool,
        ) void {
            std.debug.assert(image != vk.NULL_HANDLE);
            std.debug.assert(to_transfer != (old_layout == vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL));
            const transfer_stage = vk.PIPELINE_STAGE_TRANSFER_BIT;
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
                .image = image,
            };
            const src_stage = if (to_transfer)
                vk.PIPELINE_STAGE_TOP_OF_PIPE_BIT | vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT
            else
                transfer_stage;
            const dst_stage = if (to_transfer)
                transfer_stage
            else
                vk.PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
            const dfns = self.ctx.dfns;
            const one: [*]const vk.ImageMemoryBarrier = @ptrCast(&b);
            dfns.vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 0, null, 0, null, 1, one);
        }

        // The renderer reads the VkImageView through this stable pointer; null
        // until the first glyph creates the texture.
        pub fn get_texture(self: *Self) ?*anyopaque {
            if (self.view == vk.NULL_HANDLE) return null;
            return @ptrCast(&self.view);
        }

        pub fn get_texture_size(self: *Self) u32 {
            std.debug.assert(self.pack.size >= INITIAL_SIZE);
            return self.pack.size;
        }
    };
}

pub const LinuxMonoAtlas = LinuxAtlas(vk.FORMAT_R8_UNORM, 1);
pub const LinuxColorAtlas = LinuxAtlas(vk.FORMAT_R8G8B8A8_UNORM, 4);

test "an atlas grows to 16 MiB at most, and no further than the device's largest image" {
    const mono = LinuxMonoAtlas.size_limits;
    const color = LinuxColorAtlas.size_limits;
    try std.testing.expectEqual(@as(u32, 1024), mono(16384).initial);
    try std.testing.expectEqual(@as(u32, 4096), mono(16384).max);
    try std.testing.expectEqual(@as(u32, 4096), mono(4096).max);
    try std.testing.expectEqual(@as(u32, 2048), mono(4095).max);
    try std.testing.expectEqual(@as(u32, 2048), color(16384).max);
    try std.testing.expectEqual(@as(u32, 1024), color(2047).max);
    // A device that reports less than the first size still gets the first size asked of it.
    try std.testing.expectEqual(@as(u32, 1024), mono(0).max);
    try std.testing.expectEqual(@as(u32, 1024), color(512).max);
}
