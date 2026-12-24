const std = @import("std");
const renderer = @import("renderer.zig");
const image = @import("image/image.zig");

pub const Rgba = image.Rgba;
pub const DecodeError = image.Error;

// A static image on the GPU, modelled on FrameSource but for one non-changing RGBA texture:
// the pixels are decoded/uploaded once and the CPU copy is dropped, so it stays memory-light.
// Must not move after the first draw (the node holds a pointer into it); keep it App-owned.
//
// The texture can be lost: on Android the GPU device goes with the surface when the app is left,
// and with it every texture made on it. A lost image draws nothing and keeps no pixels, so its
// owner, which still has the encoded bytes, hands them over again with reload() (check lost()
// while building the view, and the image is back on the same frame).
pub const ImageSource = struct {
    gpa: std.mem.Allocator,
    bgra: ?[]u8, // owned; freed after the GPU upload
    width: u32,
    height: u32,
    tex: ?*anyopaque = null, // backend texture handle (created lazily on the render thread)
    gone: bool = false, // the texture was lost and no pixels are left to make it again

    // Decode encoded bytes (PNG or baseline JPEG) into an image source.
    pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) DecodeError!ImageSource {
        const img = try image.decode(gpa, bytes);
        defer img.deinit(gpa);
        return init_rgba(gpa, img.pixels, img.width, img.height);
    }

    // Take already-decoded 8-bit RGBA pixels (width*height*4). Copies into a BGRA buffer the
    // GPU upload wants; `rgba` is not retained.
    pub fn init_rgba(gpa: std.mem.Allocator, rgba: []const u8, width: u32, height: u32) DecodeError!ImageSource {
        const n = @as(usize, width) * height * 4;
        if (rgba.len < n) return error.InvalidPng;
        const bgra = try gpa.alloc(u8, n);
        var i: usize = 0;
        while (i < n) : (i += 4) {
            bgra[i] = rgba[i + 2]; // B
            bgra[i + 1] = rgba[i + 1]; // G
            bgra[i + 2] = rgba[i]; // R
            bgra[i + 3] = rgba[i + 3]; // A
        }
        return .{ .gpa = gpa, .bgra = bgra, .width = width, .height = height };
    }

    // Frees the CPU copy and destroys the GPU texture. Call it when the image is no longer on
    // screen (the App owns the lifetime).
    pub fn deinit(self: *ImageSource) void {
        if (self.tex) |t| renderer.Renderer.destroy_image_texture(t);
        if (self.bgra) |b| self.gpa.free(b);
        self.* = undefined;
    }

    // Whether the texture was lost with its GPU device and the image needs its bytes again.
    pub fn lost(self: *const ImageSource) bool {
        if (self.gone) return true;
        const t = self.tex orelse return false;
        return renderer.Renderer.image_texture_lost(t);
    }

    // The encoded bytes again, after the texture was lost: decoded anew, uploaded on next use.
    // On a decode failure the image stays lost and draws nothing.
    pub fn reload(self: *ImageSource, bytes: []const u8) DecodeError!void {
        const fresh = try decode(self.gpa, bytes);
        self.forget();
        self.bgra = fresh.bgra;
        self.width = fresh.width;
        self.height = fresh.height;
        self.gone = false;
        std.debug.assert(!self.lost());
    }

    // Drops a lost texture's handle (its GPU side already went with the device) and any pixels.
    fn forget(self: *ImageSource) void {
        if (self.tex) |t| renderer.Renderer.destroy_image_texture(t);
        self.tex = null;
        if (self.bgra) |b| self.gpa.free(b);
        self.bgra = null;
    }

    // Render-thread: create the GPU texture on first use, then drop the CPU pixels. Returns the
    // sampleable texture handle, or null while it cannot be created.
    pub fn acquire(self: *ImageSource, r: *renderer.Renderer) ?*anyopaque {
        if (self.tex) |t| if (renderer.Renderer.image_texture_lost(t)) {
            self.forget();
            self.gone = true;
            return null;
        };
        if (self.gone) return null;
        if (self.tex == null) {
            const b = self.bgra orelse return null;
            self.tex = r.create_image_texture(b, self.width, self.height) orelse return null;
            self.gpa.free(b);
            self.bgra = null;
        }
        return renderer.Renderer.image_texture_view(self.tex.?);
    }

    pub fn dims(self: *const ImageSource) [2]f32 {
        return .{ @floatFromInt(self.width), @floatFromInt(self.height) };
    }
};
