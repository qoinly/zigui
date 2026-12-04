const std = @import("std");
const zigui = @import("zigui");
const Node = zigui.Node;
const Frame = zigui.Frame;
const App = @import("../app.zig").App;

// A QR code drawn from a fixed payload, and the camera scanner: scan one (this screen's
// code on another device, say) and the text shows below.
const payload = "zigui:qr-demo:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygp";

pub fn open(app: *App) void {
    std.debug.assert(app.nav.depth >= 1);
    if (app.qr.size == 0) zigui.qr.encode(payload, .{ .ecl = .m }, &app.qr) catch unreachable;
    std.debug.assert(app.qr.size >= 21);
    app.nav.push("qr", "QR code");
}

fn scan(app: *App) void {
    std.debug.assert(app.qr.size >= 21);
    std.debug.assert(std.mem.eql(u8, app.nav.current(), "qr"));
    app.qr_read_len = 0;
    app.qr_status = "Scanning...";
    zigui.napi.qr.scan("Point the camera at a QR code");
}

pub fn view(f: *Frame, app: *App) *Node {
    _ = f;
    std.debug.assert(app.qr.size >= 21);
    std.debug.assert(app.qr_read_len <= app.qr_read.len);
    return zigui.col(.{ .grow = 1, .pad = .lg, .gap = .md, .cross = .center }, &.{
        zigui.qr_code(&app.qr, .{ .size = 240 }),
        zigui.button("Scan a QR code", .{ .on_click = zigui.on(App, scan) }),
        zigui.text(app.qr_status, .{ .size = 14, .muted = true }),
        zigui.text(app.qr_read[0..app.qr_read_len], .{ .size = 14 }),
    });
}
