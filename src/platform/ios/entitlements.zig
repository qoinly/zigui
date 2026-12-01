// The simulator reads an app's entitlements from this section of its binary (Xcode writes it
// with -sectcreate; a code signature carrying them stops the app from launching there), and
// the keychain refuses an app without an application identifier (errSecMissingEntitlement),
// so napi.secure needs it. A device build takes its entitlements from its signing instead.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("ios_app");

const enabled = builtin.abi == .simulator and app.bundle_id.len > 0;

const plist = std.fmt.comptimePrint(
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    \\ "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>application-identifier</key>
    \\    <string>{s}</string>
    \\    <key>keychain-access-groups</key>
    \\    <array><string>{s}</string></array>
    \\</dict>
    \\</plist>
    \\
, .{ app.bundle_id, app.bundle_id });

const section = plist[0..plist.len].*;

comptime {
    if (enabled) @export(&section, .{
        .name = "zigui_simulator_entitlements",
        .section = "__TEXT,__entitlements",
    });
}

// Apple's bundle id characters, none of which needs escaping in XML.
fn bundle_id_ok(id: []const u8) bool {
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    return true;
}

// The linker drops a section nothing reads; the app's start reads it so it stays.
pub fn keep() void {
    comptime std.debug.assert(app.bundle_id.len < 256);
    comptime std.debug.assert(bundle_id_ok(app.bundle_id)); // it goes into the plist as is
    if (enabled) std.mem.doNotOptimizeAway(&section);
}
