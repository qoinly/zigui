// The app's own Java, on Android: a class the app ships (androidApk's extra_java_dirs, with
// include_java_bridge) is called by name, and answers with messages the app takes on later
// frames. Everything crosses as text, so no JNI is written on either side.
//
//   Java:  public static void start(Activity a, String arg) { ... ZiguiBridge.post("ch", body); }
//   Zig:   _ = zigui.napi.java.call("com.example.Store", "start", "{}");
//          while (zigui.napi.java.take("ch", &buf)) |body| { ... }
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("java");

// The largest body a message carries; a bigger one is dropped when posted.
pub const BODY_MAX = @import("inbox.zig").BODY_MAX;
pub const CHANNEL_MAX = @import("inbox.zig").CHANNEL_MAX;

// Runs `public static void method(Activity, String)` of the app class `class` (dotted name)
// on the UI thread with `arg`. False when the class or method is missing, or it threw.
pub fn call(class: []const u8, method: []const u8, arg: []const u8) bool {
    std.debug.assert(class.len > 0 and class.len <= 255);
    std.debug.assert(method.len > 0 and method.len <= 255);
    if (@hasDecl(impl, "call")) return impl.call(class, method, arg);
    p.unsupported("java.call");
}

// The oldest message the app's Java posted on `channel`, copied into `out` (BODY_MAX bytes
// always fit); null when none waits. Each arrival draws a frame; drain each channel with a
// loop every frame. One channel holds at most 16 waiting messages, the queue 32. The inbox
// zeroes its own copy, so `out` is the last: zero it, and any copy, after a secret.
pub fn take(channel: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
    std.debug.assert(out.len > 0);
    if (@hasDecl(impl, "take")) return impl.take(channel, out);
    p.unsupported("java.take");
}

// How many messages were dropped since the app started (too big, or their channel or the
// queue was full); each is also logged.
pub fn dropped() u64 {
    if (@hasDecl(impl, "dropped")) return impl.dropped();
    p.unsupported("java.dropped");
}
