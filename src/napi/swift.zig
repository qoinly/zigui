// The app's own Swift, on iOS: an @objc class the app ships (iosApp's swift_sources, with
// include_swift_bridge) is called by name, and answers with messages the app takes on later
// frames. Everything crosses as text, the same shape as napi.java on Android.
//
//   Swift: @objc(Store) final class Store: NSObject {
//              @objc static func start(_ arg: String) { ... ZiguiBridge.post("ch", body) }
//          }
//   Zig:   _ = zigui.napi.swift.call("Store", "start", "{}");
//          while (zigui.napi.swift.take("ch", &buf)) |body| { ... }
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("swift");

pub const BODY_MAX = @import("inbox.zig").BODY_MAX;
pub const CHANNEL_MAX = @import("inbox.zig").CHANNEL_MAX;

// Runs `@objc static func method(_ arg: String)` of the class registered as `class` with
// `arg`, on the calling thread (the UI thread, from a view or a handler). False when the
// class or method is missing.
pub fn call(class: []const u8, method: []const u8, arg: []const u8) bool {
    std.debug.assert(class.len > 0 and class.len <= 255);
    std.debug.assert(method.len > 0 and method.len <= 255);
    if (@hasDecl(impl, "call")) return impl.call(class, method, arg);
    p.unsupported("swift.call");
}

// The oldest message the app's Swift posted on `channel`, copied into `out` (BODY_MAX bytes
// always fit); null when none waits. Each arrival draws a frame; drain each channel with a
// loop every frame. One channel holds at most 16 waiting messages, the queue 32. The inbox
// zeroes its own copy, so `out` is the last: zero it, and any copy, after a secret.
pub fn take(channel: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
    std.debug.assert(out.len > 0);
    if (@hasDecl(impl, "take")) return impl.take(channel, out);
    p.unsupported("swift.take");
}

// How many messages were dropped since the app started (too big, or their channel or the
// queue was full); each is also logged.
pub fn dropped() u64 {
    if (@hasDecl(impl, "dropped")) return impl.dropped();
    p.unsupported("swift.dropped");
}
