// Device status: battery charge/charging and the active network. Read-only queries
// an app polls each frame; a miss reads as the safe default (0% / not charging /
// offline / none).
const std = @import("std");
const builtin = @import("builtin");
const p = @import("platform.zig");
const impl = p.domain("device");

pub const Network = enum { none, wifi, cellular, other };

// Battery charge in [0,100]; 0 when the level is unknown.
pub fn battery_level() u8 {
    if (@hasDecl(impl, "battery_level")) return impl.battery_level();
    p.unsupported("device.battery_level");
}
// Whether the battery is charging right now.
pub fn charging() bool {
    if (@hasDecl(impl, "charging")) return impl.charging();
    p.unsupported("device.charging");
}
// Whether the active network can reach the internet.
pub fn online() bool {
    if (@hasDecl(impl, "online")) return impl.online();
    p.unsupported("device.online");
}
// The active network's transport, or .none when offline.
pub fn network() Network {
    if (@hasDecl(impl, "network_code")) return @fromBackingInt(@intCast(impl.network_code()));
    p.unsupported("device.network");
}
// The running app's own version string (iOS CFBundleShortVersionString, Android
// versionName) copied into buf; empty when unavailable.
pub fn app_version(buf: []u8) []const u8 {
    if (@hasDecl(impl, "app_version")) return impl.app_version(buf);
    p.unsupported("device.app_version");
}
// The app's private files directory (Android Context.getFilesDir) copied into buf;
// empty when unavailable. Where an app keeps its own persistent files.
pub fn files_dir(buf: []u8) []const u8 {
    if (@hasDecl(impl, "files_dir")) return impl.files_dir(buf);
    p.unsupported("device.files_dir");
}

// Keep a file or folder out of the device's backups (NSURLIsExcludedFromBackupKey: iCloud and
// computer backups on iOS, Time Machine on macOS). True when marked; false where the platform
// has no such mark, or it failed. Android takes this from the app's backup rules, Windows and
// Linux from where the file lives (a cache folder).
pub fn exclude_from_backup(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    if (@hasDecl(impl, "exclude_from_backup")) return impl.exclude_from_backup(path);
    return false;
}

// Keep what the app's window shows from being captured while `on`: for a screen that shows a
// secret. Android sets FLAG_SECURE on the activity's window, so screenshots, screen recordings,
// casts and the recent apps picture show it black; turning it off clears the flag. It is the
// app's wanted state, not a counter: call it whenever that state changes, with the same value
// as often as you like. A window Android makes again for the same process (a configuration
// change) starts with the state last asked for; a new process starts with it off. iOS cannot
// refuse a screenshot: while on, an opaque cover lies over the window when the app is not
// active (the app switcher's picture) and while the screen is recorded or mirrored. On desktop
// nothing is done: there a window cannot refuse to be captured. Call it on the UI thread.
pub fn secure_screen(on: bool) void {
    if (@hasDecl(impl, "secure_screen")) impl.secure_screen(on);
}

// The name its owner gave the device ("Budi's iPhone", the Android device name), copied into
// buf, for telling one device from another in a list. Where the platform has none to give, the
// host name; empty when neither is known. Call it from the UI thread (iOS reads UIDevice).
pub fn name(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    if (@hasDecl(impl, "name")) return impl.name(buf);
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding) return buf[0..0];
    var host: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const h = std.posix.gethostname(&host) catch return buf[0..0];
    const n = @min(h.len, buf.len);
    @memcpy(buf[0..n], h[0..n]);
    std.debug.assert(n <= buf.len);
    return buf[0..n];
}
