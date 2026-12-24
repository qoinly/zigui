// The renderer's window accessors for Android, the third arm beside the Linux
// backend's wayland/x11 (vulkan_renderer.zig imports this one when the target
// is Android). The renderer stays backend-neutral; everything Android-specific
// about the surface lives here. The erased `target` is always an
// *AndroidWindow (the renderer holds it as *anyopaque).

const std = @import("std");
const vk = @import("../linux/vulkan.zig");
const native = @import("native.zig");
const app = @import("app.zig");

const AndroidWindow = native.AndroidWindow;

fn win(target: *anyopaque) *AndroidWindow {
    return @ptrCast(@alignCast(target));
}

pub fn window_in_use(target: *anyopaque) bool {
    return win(target).in_use;
}

// The surface's pixel size. Taken as-is, never rebuilt from points * scale: with a
// fractional scale that product rounds off the real size and would read as a resize.
pub fn window_size_px(target: *anyopaque) [2]u32 {
    const w = win(target);
    const nw = w.native orelse return .{ 1, 1 };
    const px_w = if (w.disp_w != 0) w.disp_w else native.ANativeWindow_getWidth(nw);
    const px_h = if (w.disp_h != 0) w.disp_h else native.ANativeWindow_getHeight(nw);
    return .{ @intCast(@max(px_w, 1)), @intCast(@max(px_h, 1)) };
}

// The ANativeWindow's own size, whatever the renderer published.
pub fn raw_window_px(target: *anyopaque) [2]u32 {
    const nw = win(target).native orelse return .{ 1, 1 };
    const w = native.ANativeWindow_getWidth(nw);
    const h = native.ANativeWindow_getHeight(nw);
    return .{ @intCast(@max(w, 1)), @intCast(@max(h, 1)) };
}

// No extent published since the last resize: the renderer must read the caps again.
pub fn extent_unknown(target: *anyopaque) bool {
    return win(target).disp_w == 0;
}

// Whether the renderer should read the caps again this frame, after a resize (counts down).
pub fn take_settle(target: *anyopaque) bool {
    const w = win(target);
    if (w.settle == 0) return false;
    w.settle -= 1;
    app.request_relayout(); // keep frames coming while the caps may still change
    return true;
}

pub fn resize_seq(target: *anyopaque) u32 {
    return win(target).resize_seq;
}

// The pixel size this frame's layout used.
pub fn laid_out_px(target: *anyopaque) [2]u32 {
    const w = win(target);
    return .{ @intCast(@max(w.laid_w, 1)), @intCast(@max(w.laid_h, 1)) };
}

pub fn request_relayout(target: *anyopaque) void {
    _ = target;
    app.request_relayout();
}

pub fn window_scale(target: *anyopaque) f32 {
    return win(target).scale;
}

// The renderer publishes its caps-derived display extent here so sync_extent drives
// layout from it, not the ANativeWindow whose dims are unreliable under rotation.
pub fn publish_logical_extent(target: *anyopaque, ext: vk.Extent2D) void {
    const w = win(target);
    w.disp_w = @intCast(ext.width);
    w.disp_h = @intCast(ext.height);
}

pub fn renderer_takeover(target: *anyopaque) void {
    const w = win(target);
    std.debug.assert(w.in_use);
    w.renderer_owned = true;
}

// No double-buffered surface scale on Android (the surface is its pixel size),
// so this is the no-op arm the wayland path is not.
pub fn apply_buffer_scale(target: *anyopaque, scale: f32) void {
    std.debug.assert(scale >= 1);
    _ = target;
}

pub fn vk_surface_extension() [*:0]const u8 {
    return "VK_KHR_android_surface";
}

// Build the swapchain surface from the ANativeWindow. The constructor is an
// instance extension fetched by name, the wayland/xcb precedent.
pub fn create_vk_surface(instance: *vk.Instance, target: *anyopaque) ?vk.SurfaceKHR {
    const w = win(target);
    const handle = w.native orelse return null;
    const create: vk.CreateAndroidSurfaceFn = @ptrCast(
        vk.get_instance_proc_addr(instance, "vkCreateAndroidSurfaceKHR") orelse return null,
    );
    const info = vk.AndroidSurfaceCreateInfoKHR{ .window = @ptrCast(handle) };
    var surface: vk.SurfaceKHR = vk.NULL_HANDLE;
    if (create(instance, &info, null, &surface) != vk.SUCCESS) return null;
    return surface;
}
