// The two messages this app sends on the session bus: a notification and the count on its dock
// icon. The connection stays open once made, because both belong to it: the desktop drops them
// when their sender leaves the bus.
const std = @import("std");
const clean = @import("../../napi/clean_text.zig").clean;
const builtin = @import("builtin");

const native_endian = builtin.cpu.arch.endian();
const endian_byte: u8 = if (native_endian == .little) 'l' else 'B';

const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const SOCK_NONBLOCK: c_int = 0x800;
const SOCK_CLOEXEC: c_int = 0x80000;
const MSG_NOSIGNAL: c_int = 0x4000;
const POLLIN: i16 = 1;
const POLLOUT: i16 = 4;
// For everything one call waits for: it runs on the UI thread.
const TIMEOUT_MS: i64 = 500;
const RETRY_MS: i64 = 5000; // after a bus used all of it up, so the next messages don't wait too
const CLOCK_MONOTONIC: c_int = 1;
const HELLO_MSGS_MAX: u32 = 8;
const ADDR_MAX: usize = 107;
const NOTIFY_BUF_MAX: usize = 2048;
const BADGE_BUF_MAX: usize = 512;
const TITLE_BYTES_MAX: usize = 256;
const BODY_BYTES_MAX: usize = 1024;
const APP_BYTES_MAX: usize = 128;

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
const Timespec = extern struct { sec: c_long, nsec: c_long };
const SockAddrUn = extern struct { family: u16, path: [108]u8 };

extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) c_int;
extern "c" fn send(fd: i32, buf: [*]const u8, len: usize, flags: c_int) isize;
extern "c" fn recv(fd: i32, buf: [*]u8, len: usize, flags: c_int) isize;
extern "c" fn close(fd: i32) c_int;
extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout_ms: c_int) c_int;
extern "c" fn clock_gettime(clockid: c_int, tp: *Timespec) c_int;
extern "c" fn getuid() u32;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn open(path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
extern "c" fn bind(fd: i32, addr: *const anyopaque, addrlen: u32) c_int;
extern "c" fn listen(fd: i32, backlog: c_int) c_int;
extern "c" fn accept(fd: i32, addr: ?*anyopaque, addrlen: ?*u32) i32;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn getpid() c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, fds: *[2]i32) c_int;

var g_fd: i32 = -1;
var g_serial: u32 = 1; // Hello takes 1
var g_retry_at: i64 = 0;
var g_app_id: [APP_BYTES_MAX]u8 = undefined;
var g_app_id_len: usize = 0;

// App.Options.app_id: the name of the app's .desktop file, which docks and the notification
// list find the app by.
pub fn set_app_id(id: []const u8) void {
    g_app_id_len = if (std.mem.eql(u8, id, "zigui")) 0 else clean(&g_app_id, id).len;
    std.debug.assert(g_app_id_len <= g_app_id.len);
}

pub const Address = struct {
    abstract: bool,
    path: [ADDR_MAX]u8,
    len: usize,

    pub fn slice(self: *const Address) []const u8 {
        std.debug.assert(self.len <= ADDR_MAX);
        return self.path[0..self.len];
    }
};

pub fn parse_address(raw: []const u8) ?Address {
    var entries = std.mem.splitScalar(u8, raw, ';');
    var seen: u32 = 0;
    while (entries.next()) |entry| {
        if (seen >= 16) break;
        seen += 1;
        std.debug.assert(seen <= 16);
        if (!std.mem.startsWith(u8, entry, "unix:")) continue;
        var pairs = std.mem.splitScalar(u8, entry["unix:".len..], ',');
        while (pairs.next()) |pair| {
            if (std.mem.startsWith(u8, pair, "path=")) {
                const out = decode_addr_value(pair["path=".len..], false);
                if (out) |a| std.debug.assert(!a.abstract);
                return out;
            }
            if (std.mem.startsWith(u8, pair, "abstract=")) {
                const out = decode_addr_value(pair["abstract=".len..], true);
                if (out) |a| std.debug.assert(a.abstract);
                return out;
            }
        }
    }
    return null;
}

fn hex_digit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') {
        const v = c - '0';
        std.debug.assert(v < 10);
        return v;
    }
    if (c >= 'a' and c <= 'f') {
        const v = c - 'a' + 10;
        std.debug.assert(v >= 10 and v < 16);
        return v;
    }
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn decode_addr_value(encoded: []const u8, abstract: bool) ?Address {
    if (encoded.len == 0) return null;
    var out: Address = .{ .abstract = abstract, .path = undefined, .len = 0 };
    var i: usize = 0;
    while (i < encoded.len) {
        if (out.len >= ADDR_MAX) return null;
        if (encoded[i] == '%') {
            if (i + 2 >= encoded.len) return null;
            const hi = hex_digit(encoded[i + 1]) orelse return null;
            const lo = hex_digit(encoded[i + 2]) orelse return null;
            out.path[out.len] = (hi << 4) | lo;
            i += 3;
        } else {
            out.path[out.len] = encoded[i];
            i += 1;
        }
        out.len += 1;
        std.debug.assert(i <= encoded.len);
    }
    std.debug.assert(out.len > 0);
    std.debug.assert(out.len <= ADDR_MAX);
    return out;
}

fn session_address() ?Address {
    if (getenv("DBUS_SESSION_BUS_ADDRESS")) |raw| {
        if (parse_address(std.mem.span(raw))) |addr| return addr;
    }
    const xdg = getenv("XDG_RUNTIME_DIR") orelse return null;
    var buf: [ADDR_MAX]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/bus", .{std.mem.span(xdg)}) catch return null;
    if (path.len == 0 or path.len > ADDR_MAX) return null;
    var out: Address = .{ .abstract = false, .path = undefined, .len = path.len };
    @memcpy(out.path[0..path.len], path);
    std.debug.assert(out.len > 0 and out.len <= ADDR_MAX);
    std.debug.assert(!out.abstract);
    return out;
}

fn connect_bus() ?i32 {
    const addr = session_address() orelse return null;
    const fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return null;
    var sun: SockAddrUn = .{ .family = @intCast(AF_UNIX), .path = @splat(0) };
    const sl = addr.slice();
    std.debug.assert(sl.len <= ADDR_MAX);
    const addr_len: u32 = if (addr.abstract) blk: {
        @memcpy(sun.path[1 .. 1 + sl.len], sl);
        break :blk @intCast(2 + 1 + sl.len);
    } else blk: {
        @memcpy(sun.path[0..sl.len], sl);
        break :blk @intCast(2 + sl.len + 1);
    };
    std.debug.assert(addr_len <= @sizeOf(SockAddrUn));
    if (connect(fd, &sun, addr_len) != 0) {
        _ = close(fd);
        return null;
    }
    std.debug.assert(fd >= 0);
    return fd;
}

// `text` as the body wants it: the spec lets it carry markup, so what a person typed is escaped.
fn clean_body(out: []u8, text: []const u8) []const u8 {
    var whole: [BODY_BYTES_MAX]u8 = undefined;
    const plain = clean(&whole, text);
    var len: usize = 0;
    var i: usize = 0;
    while (i < plain.len) {
        const n = std.unicode.utf8ByteSequenceLength(plain[i]) catch unreachable; // cleaned
        const piece = switch (plain[i]) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => plain[i..][0..n],
        };
        if (len + piece.len > out.len) break;
        @memcpy(out[len..][0..piece.len], piece);
        len += piece.len;
        i += n;
    }
    std.debug.assert(len <= out.len);
    return out[0..len];
}

pub fn format_uid_hex(uid: u32, out: *[32]u8) []const u8 {
    var dec: [16]u8 = undefined;
    const digits = std.fmt.bufPrint(&dec, "{d}", .{uid}) catch unreachable;
    const hex = "0123456789abcdef";
    for (digits, 0..) |ch, i| {
        out[i * 2] = hex[ch >> 4];
        out[i * 2 + 1] = hex[ch & 0xF];
    }
    const len = digits.len * 2;
    std.debug.assert(len >= 2);
    std.debug.assert(len <= out.len);
    return out[0..len];
}

const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    fn align_to(self: *Writer, n: usize) bool {
        std.debug.assert(n == 4 or n == 8);
        std.debug.assert(self.pos <= self.buf.len);
        const rem = self.pos % n;
        if (rem == 0) return true;
        const pad = n - rem;
        if (self.buf.len - self.pos < pad) return false;
        @memset(self.buf[self.pos .. self.pos + pad], 0);
        self.pos += pad;
        return true;
    }

    fn byte(self: *Writer, v: u8) bool {
        std.debug.assert(self.pos <= self.buf.len);
        if (self.pos >= self.buf.len) return false;
        self.buf[self.pos] = v;
        self.pos += 1;
        return true;
    }

    fn u32_val(self: *Writer, v: u32) bool {
        if (!self.align_to(4)) return false;
        std.debug.assert(self.pos % 4 == 0);
        if (self.buf.len - self.pos < 4) return false;
        std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, native_endian);
        self.pos += 4;
        return true;
    }

    // The place of a length that is known only later; the padding before it is not part of it.
    fn length_slot(self: *Writer) ?usize {
        if (!self.u32_val(0)) return null;
        return self.pos - 4;
    }

    fn i64_val(self: *Writer, v: i64) bool {
        if (!self.align_to(8)) return false;
        std.debug.assert(self.pos % 8 == 0);
        if (self.buf.len - self.pos < 8) return false;
        std.mem.writeInt(i64, self.buf[self.pos..][0..8], v, native_endian);
        self.pos += 8;
        return true;
    }

    fn string(self: *Writer, s: []const u8) bool {
        std.debug.assert(s.len <= NOTIFY_BUF_MAX);
        if (!self.u32_val(@intCast(s.len))) return false;
        if (self.buf.len - self.pos < s.len + 1) return false;
        @memcpy(self.buf[self.pos .. self.pos + s.len], s);
        self.pos += s.len;
        self.buf[self.pos] = 0;
        self.pos += 1;
        std.debug.assert(self.pos <= self.buf.len);
        return true;
    }

    fn header_field(self: *Writer, code: u8, sig_char: u8, val: []const u8) bool {
        std.debug.assert(sig_char == 'o' or sig_char == 's' or sig_char == 'g');
        std.debug.assert(code >= 1 and code <= 8);
        if (!self.align_to(8)) return false;
        if (!self.byte(code) or !self.byte(1) or !self.byte(sig_char) or !self.byte(0)) {
            return false;
        }
        if (sig_char == 'g') {
            if (val.len > 255 or !self.byte(@intCast(val.len))) return false;
            if (self.buf.len - self.pos < val.len + 1) return false;
            @memcpy(self.buf[self.pos .. self.pos + val.len], val);
            self.pos += val.len;
            return self.byte(0);
        }
        return self.string(val);
    }
};

const MsgHeader = struct {
    msg_type: u8,
    flags: u8 = 0,
    serial: u32,
    path: []const u8,
    iface: []const u8,
    member: []const u8,
    dest: ?[]const u8 = null,
    sig: ?[]const u8 = null,
};

const MsgMarks = struct { body_len_at: usize, body_start: usize };

fn begin_message(w: *Writer, h: MsgHeader) ?MsgMarks {
    std.debug.assert(h.serial != 0);
    std.debug.assert(h.msg_type >= 1 and h.msg_type <= 4);
    if (!w.byte(endian_byte) or !w.byte(h.msg_type) or !w.byte(h.flags) or !w.byte(1)) {
        return null;
    }
    const body_len_at = w.pos;
    if (!w.u32_val(0) or !w.u32_val(h.serial)) return null;
    const fields_len_at = w.pos;
    if (!w.u32_val(0)) return null;
    const fields_start = w.pos;
    if (!w.header_field(1, 'o', h.path)) return null;
    if (!w.header_field(2, 's', h.iface)) return null;
    if (!w.header_field(3, 's', h.member)) return null;
    if (h.dest) |d| if (!w.header_field(6, 's', d)) return null;
    if (h.sig) |s| if (!w.header_field(8, 'g', s)) return null;
    const fields_len: u32 = @intCast(w.pos - fields_start);
    std.mem.writeInt(u32, w.buf[fields_len_at..][0..4], fields_len, native_endian);
    if (!w.align_to(8)) return null;
    std.debug.assert(w.pos % 8 == 0);
    return .{ .body_len_at = body_len_at, .body_start = w.pos };
}

fn finish_message(w: *Writer, marks: MsgMarks) []const u8 {
    std.debug.assert(w.pos >= marks.body_start);
    std.debug.assert(w.pos <= w.buf.len);
    const body_len: u32 = @intCast(w.pos - marks.body_start);
    std.mem.writeInt(u32, w.buf[marks.body_len_at..][0..4], body_len, native_endian);
    return w.buf[0..w.pos];
}

pub fn build_hello(buf: *[BADGE_BUF_MAX]u8, serial: u32) ?[]const u8 {
    std.debug.assert(serial != 0);
    var w: Writer = .{ .buf = buf };
    const marks = begin_message(&w, .{
        .msg_type = 1,
        .serial = serial,
        .path = "/org/freedesktop/DBus",
        .iface = "org.freedesktop.DBus",
        .member = "Hello",
        .dest = "org.freedesktop.DBus",
    }) orelse return null;
    const out = finish_message(&w, marks);
    std.debug.assert(out.len >= 16);
    return out;
}

pub fn build_notify(
    buf: *[NOTIFY_BUF_MAX]u8,
    serial: u32,
    app: []const u8,
    title: []const u8,
    body: []const u8,
) ?[]const u8 {
    std.debug.assert(serial != 0);
    var app_clean: [APP_BYTES_MAX]u8 = undefined;
    var title_clean: [TITLE_BYTES_MAX]u8 = undefined;
    var body_clean: [BODY_BYTES_MAX]u8 = undefined;
    const app_s = clean(&app_clean, app);
    const title_s = clean(&title_clean, title);
    const body_s = clean_body(&body_clean, body);

    var w: Writer = .{ .buf = buf };
    const marks = begin_message(&w, .{
        .msg_type = 1,
        .flags = 1, // NO_REPLY_EXPECTED
        .serial = serial,
        .path = "/org/freedesktop/Notifications",
        .iface = "org.freedesktop.Notifications",
        .member = "Notify",
        .dest = "org.freedesktop.Notifications",
        .sig = "susssasa{sv}i",
    }) orelse return null;
    if (!w.string(app_s) or !w.u32_val(0) or !w.string("")) return null;
    if (!w.string(title_s) or !w.string(body_s)) return null;
    if (!w.u32_val(0)) return null; // empty actions array
    const hints_len_at = w.length_slot() orelse return null;
    if (!w.align_to(8)) return null;
    const hints_start = w.pos;
    if (!w.string("desktop-entry") or !w.byte(1) or !w.byte('s') or !w.byte(0)) return null;
    if (!w.string(app_s)) return null;
    const hints_len: u32 = @intCast(w.pos - hints_start);
    std.mem.writeInt(u32, w.buf[hints_len_at..][0..4], hints_len, native_endian);
    if (!w.u32_val(@bitCast(@as(i32, -1)))) return null; // server default timeout
    const out = finish_message(&w, marks);
    std.debug.assert(out.len <= NOTIFY_BUF_MAX);
    std.debug.assert(out[1] == 1);
    return out;
}

pub fn build_launcher_badge(
    buf: *[BADGE_BUF_MAX]u8,
    serial: u32,
    desktop_id: []const u8,
    count: u32,
) ?[]const u8 {
    std.debug.assert(serial != 0);
    var uri_buf: [APP_BYTES_MAX + 32]u8 = undefined;
    var id_clean: [APP_BYTES_MAX]u8 = undefined;
    const id_s = clean(&id_clean, desktop_id);
    const uri = std.fmt.bufPrint(&uri_buf, "application://{s}.desktop", .{id_s}) catch return null;

    var w: Writer = .{ .buf = buf };
    const marks = begin_message(&w, .{
        .msg_type = 4, // SIGNAL
        .serial = serial,
        .path = "/io/qoinly/zigui",
        .iface = "com.canonical.Unity.LauncherEntry",
        .member = "Update",
        .sig = "sa{sv}",
    }) orelse return null;
    if (!w.string(uri)) return null;
    const arr_len_at = w.length_slot() orelse return null;
    if (!w.align_to(8)) return null;
    const arr_start = w.pos;

    if (!w.string("count") or !w.byte(1) or !w.byte('x') or !w.byte(0)) return null;
    if (!w.i64_val(@intCast(count))) return null;

    if (!w.align_to(8)) return null;
    if (!w.string("count-visible") or !w.byte(1) or !w.byte('b') or !w.byte(0)) return null;
    if (!w.u32_val(@intFromBool(count > 0))) return null;

    const arr_len: u32 = @intCast(w.pos - arr_start);
    std.mem.writeInt(u32, w.buf[arr_len_at..][0..4], arr_len, native_endian);
    const out = finish_message(&w, marks);
    std.debug.assert(out.len <= BADGE_BUF_MAX);
    std.debug.assert(out[1] == 4);
    return out;
}

fn now_ms() i64 {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    _ = clock_gettime(CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn again() bool {
    return switch (@as(std.posix.E, @fromBackingInt(@as(u16, @intCast(std.c._errno().*))))) {
        .INTR, .AGAIN => true,
        else => false,
    };
}

// Waits until `fd` can be read or written; false once the clock passes `until`.
fn ready(fd: i32, events: i16, until: i64) bool {
    std.debug.assert(fd >= 0);
    while (true) {
        const left = until - now_ms();
        if (left <= 0) return false;
        var pfd = [_]PollFd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = poll(&pfd, 1, @intCast(@min(left, 60_000)));
        if (rc > 0) return true; // a closed one too: the read or the write tells
        if (rc < 0 and !again()) return false;
    }
}

fn send_all(fd: i32, data: []const u8, until: i64) bool {
    var at: usize = 0;
    while (at < data.len) {
        if (!ready(fd, POLLOUT, until)) return false;
        const n = send(fd, data.ptr + at, data.len - at, MSG_NOSIGNAL);
        if (n == 0 or (n < 0 and !again())) return false;
        if (n > 0) at += @intCast(n);
        std.debug.assert(at <= data.len);
    }
    return true;
}

fn recv_exact(fd: i32, dst: []u8, until: i64) bool {
    var at: usize = 0;
    while (at < dst.len) {
        if (!ready(fd, POLLIN, until)) return false;
        const n = recv(fd, dst.ptr + at, dst.len - at, 0);
        if (n == 0 or (n < 0 and !again())) return false;
        if (n > 0) at += @intCast(n);
        std.debug.assert(at <= dst.len);
    }
    return true;
}

fn recv_line(fd: i32, dst: []u8, until: i64) ?[]const u8 {
    std.debug.assert(dst.len > 0);
    for (0..dst.len) |at| {
        if (!recv_exact(fd, dst[at..][0..1], until)) return null;
        if (dst[at] == '\n') return dst[0 .. at + 1];
    }
    return null;
}

fn handshake(fd: i32, uid: u32, until: i64) bool {
    std.debug.assert(fd >= 0);
    var uid_hex: [32]u8 = undefined;
    var auth_buf: [64]u8 = undefined;
    const auth = std.fmt.bufPrint(&auth_buf, "\x00AUTH EXTERNAL {s}\r\n", .{
        format_uid_hex(uid, &uid_hex),
    }) catch return false;
    std.debug.assert(auth.len > 16 and auth.len <= auth_buf.len);
    if (!send_all(fd, auth, until)) return false;
    var line_buf: [256]u8 = undefined;
    const line = recv_line(fd, &line_buf, until) orelse return false;
    if (!std.mem.startsWith(u8, line, "OK ")) return false;
    if (!send_all(fd, "BEGIN\r\n", until)) return false;
    var hello_buf: [BADGE_BUF_MAX]u8 = undefined;
    const hello = build_hello(&hello_buf, 1) orelse return false;
    if (!send_all(fd, hello, until)) return false;
    return wait_hello_reply(fd, until);
}

fn wait_hello_reply(fd: i32, until: i64) bool {
    std.debug.assert(fd >= 0);
    var msgs: u32 = 0;
    while (msgs < HELLO_MSGS_MAX) : (msgs += 1) {
        var hdr: [16]u8 = undefined;
        if (!recv_exact(fd, &hdr, until)) return false;
        const end: std.builtin.Endian = if (hdr[0] == 'l') .little else .big;
        const body_len: u64 = std.mem.readInt(u32, hdr[4..8], end);
        const fields_len: u64 = std.mem.readInt(u32, hdr[12..16], end);
        const fields_pad: u64 = (8 - (fields_len % 8)) % 8;
        const skip_total = fields_len + fields_pad + body_len;
        if (skip_total > 16384 or !drain_bytes(fd, @intCast(skip_total), until)) return false;
        if (hdr[1] == 2) return true;
        if (hdr[1] == 3) return false;
    }
    std.debug.assert(msgs == HELLO_MSGS_MAX);
    return false;
}

fn drain_bytes(fd: i32, total: usize, until: i64) bool {
    std.debug.assert(fd >= 0);
    std.debug.assert(total <= 16384);
    var left = total;
    var tmp: [256]u8 = undefined;
    while (left > 0) {
        const take = @min(left, tmp.len);
        if (!recv_exact(fd, tmp[0..take], until)) return false;
        left -= take;
    }
    return true;
}

// The app's id, or the process name when it has none.
fn app_name(buf: *[APP_BYTES_MAX]u8) []const u8 {
    if (g_app_id_len > 0) return g_app_id[0..g_app_id_len];
    const fd = open("/proc/self/comm", 0);
    if (fd < 0) return "zigui";
    defer _ = close(fd);
    const n = read(fd, buf, buf.len);
    if (n <= 0) return "zigui";
    const trimmed = std.mem.trimEnd(u8, buf[0..@intCast(n)], "\r\n \t");
    return if (trimmed.len > 0) trimmed else "zigui";
}

fn open_bus(until: i64) ?i32 {
    const fd = connect_bus() orelse return null;
    if (handshake(fd, getuid(), until)) return fd;
    _ = close(fd);
    return null;
}

// Throws away what the bus sent since the last call (news of our own notifications), or its
// queue for this app would fill up. False when the bus has closed the connection.
fn discard_unread(fd: i32) bool {
    std.debug.assert(fd >= 0);
    var buf: [4096]u8 = undefined;
    for (0..64) |_| {
        const n = recv(fd, &buf, buf.len, 0);
        if (n == 0) return false;
        if (n < 0) return again();
    }
    return true;
}

fn next_serial() u32 {
    g_serial = if (g_serial == std.math.maxInt(u32)) 2 else g_serial + 1;
    std.debug.assert(g_serial > 1);
    return g_serial;
}

// On the open connection, or a new one when there is none or the bus was restarted.
fn deliver(msg: []const u8) void {
    std.debug.assert(msg.len >= 16);
    const until = now_ms() + TIMEOUT_MS;
    if (g_fd >= 0) {
        if (discard_unread(g_fd) and send_all(g_fd, msg, until)) return;
        _ = close(g_fd);
        g_fd = -1;
    }
    if (now_ms() < g_retry_at) return;
    if (open_bus(until)) |fd| {
        if (send_all(fd, msg, until)) g_fd = fd else _ = close(fd);
    }
    if (g_fd < 0 and now_ms() >= until) g_retry_at = now_ms() + RETRY_MS;
}

pub fn notify(title: []const u8, body: []const u8) void {
    var app_buf: [APP_BYTES_MAX]u8 = undefined;
    var buf: [NOTIFY_BUF_MAX]u8 = undefined;
    deliver(build_notify(&buf, next_serial(), app_name(&app_buf), title, body) orelse return);
}

pub fn set_badge(count: u32) void {
    var app_buf: [APP_BYTES_MAX]u8 = undefined;
    var buf: [BADGE_BUF_MAX]u8 = undefined;
    deliver(build_launcher_badge(&buf, next_serial(), app_name(&app_buf), count) orelse return);
}

test "dbus: address parsing handles path, abstract and percent encoding" {
    const p = parse_address("unix:path=/run/user/1000/bus").?;
    try std.testing.expect(!p.abstract);
    try std.testing.expectEqualStrings("/run/user/1000/bus", p.slice());

    const a = parse_address("tcp:host=127.0.0.1;unix:abstract=dbus%2Dtest").?;
    try std.testing.expect(a.abstract);
    try std.testing.expectEqualStrings("dbus-test", a.slice());

    try std.testing.expectEqual(@as(?Address, null), parse_address("tcp:host=127.0.0.1"));
}

// Reads a message back value by value, with the alignment the format asks for.
const TestReader = struct {
    msg: []const u8,
    pos: usize,

    fn body(msg: []const u8) TestReader {
        const fields = std.mem.readInt(u32, msg[12..16], native_endian);
        const start = std.mem.alignForward(usize, 16 + fields, 8);
        const len = std.mem.readInt(u32, msg[4..8], native_endian);
        std.debug.assert(start + len == msg.len);
        return .{ .msg = msg[start..], .pos = 0 };
    }

    fn int(self: *TestReader, T: type) T {
        self.pos = std.mem.alignForward(usize, self.pos, @sizeOf(T));
        defer self.pos += @sizeOf(T);
        return std.mem.readInt(T, self.msg[self.pos..][0..@sizeOf(T)], native_endian);
    }

    fn string(self: *TestReader) []const u8 {
        const len = self.int(u32);
        defer self.pos += len + 1;
        std.debug.assert(self.msg[self.pos + len] == 0);
        return self.msg[self.pos..][0..len];
    }

    fn variant(self: *TestReader) u8 {
        defer self.pos += 3;
        return self.msg[self.pos + 1];
    }

    fn dict_end(self: *TestReader) usize {
        const len = self.int(u32);
        self.pos = std.mem.alignForward(usize, self.pos, 8);
        return self.pos + len;
    }
};

test "dbus: a notification reads back as it was meant" {
    const eq = std.testing.expectEqualStrings;
    var buf: [NOTIFY_BUF_MAX]u8 = undefined;
    const msg = build_notify(&buf, 2, "app.example.notes", "A & B", "1 < 2 & <b>x</b>").?;
    try std.testing.expectEqualSlices(u8, &.{ endian_byte, 1, 1, 1 }, msg[0..4]);
    var r: TestReader = .body(msg);
    try eq("app.example.notes", r.string());
    try std.testing.expectEqual(@as(u32, 0), r.int(u32)); // replaces none
    try eq("", r.string());
    try eq("A & B", r.string());
    try eq("1 &lt; 2 &amp; &lt;b&gt;x&lt;/b&gt;", r.string());
    try std.testing.expectEqual(@as(u32, 0), r.int(u32)); // no actions
    const end = r.dict_end();
    try eq("desktop-entry", r.string());
    try std.testing.expectEqual(@as(u8, 's'), r.variant());
    try eq("app.example.notes", r.string());
    try std.testing.expectEqual(end, r.pos);
    try std.testing.expectEqual(@as(i32, -1), r.int(i32));
    try std.testing.expectEqual(msg.len, r.msg.ptr + r.pos - msg.ptr);
}

test "dbus: long text is cut between characters and entities, and still fits" {
    var buf: [NOTIFY_BUF_MAX]u8 = undefined;
    for ([_][]const u8{ "&", "\u{1f600}", "a\u{e9}<" }) |piece| {
        var long: [5000]u8 = undefined;
        for (&long, 0..) |*b, i| b.* = piece[i % piece.len];
        const msg = build_notify(&buf, 2, &long, &long, &long).?;
        var r: TestReader = .body(msg);
        _ = r.string();
        _ = r.int(u32);
        _ = r.string();
        _ = r.string();
        const text = r.string();
        try std.testing.expect(text.len > BODY_BYTES_MAX - 8);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
        const amp = std.mem.lastIndexOfScalar(u8, text, '&') orelse continue;
        try std.testing.expect(std.mem.indexOfScalarPos(u8, text, amp, ';') != null);
    }
}

test "dbus: a badge reads back as it was meant" {
    const eq = std.testing.expectEqualStrings;
    var buf: [BADGE_BUF_MAX]u8 = undefined;
    // Four lengths of the id, so the array length needs every amount of padding.
    for ([_]u32{ 7, 0, 7, 0 }, 14..) |count, id_len| {
        const id = "app.example.notes"[0..id_len];
        const msg = build_launcher_badge(&buf, 3, id, count).?;
        try std.testing.expectEqual(@as(u8, 4), msg[1]);
        var r: TestReader = .body(msg);
        var uri: [64]u8 = undefined;
        try eq(try std.fmt.bufPrint(&uri, "application://{s}.desktop", .{id}), r.string());
        const end = r.dict_end();
        try eq("count", r.string());
        try std.testing.expectEqual(@as(u8, 'x'), r.variant());
        try std.testing.expectEqual(@as(i64, count), r.int(i64));
        r.pos = std.mem.alignForward(usize, r.pos, 8);
        try eq("count-visible", r.string());
        try std.testing.expectEqual(@as(u8, 'b'), r.variant());
        try std.testing.expectEqual(@as(u32, @intFromBool(count > 0)), r.int(u32));
        try std.testing.expectEqual(end, r.pos);
    }
}

// A bus that answers the login with `line`, then Hello with `reply`, in pieces of `step` bytes.
const TestBus = struct {
    line: []const u8,
    reply: []const u8 = "",
    step: usize = 1000,

    fn run(self: TestBus, fd: i32) void {
        defer _ = close(fd);
        const until = now_ms() + 2000;
        var buf: [256]u8 = undefined;
        _ = recv_line(fd, &buf, until) orelse return;
        self.write(fd, self.line, until);
        _ = recv_line(fd, &buf, until) orelse return;
        var hdr: [16]u8 = undefined;
        if (!recv_exact(fd, &hdr, until)) return;
        const fields = std.mem.readInt(u32, hdr[12..16], native_endian);
        _ = drain_bytes(fd, std.mem.alignForward(usize, fields, 8), until);
        self.write(fd, self.reply, until);
        _ = recv_exact(fd, buf[0..1], until); // until the other side is done
    }

    fn write(self: TestBus, fd: i32, bytes: []const u8, until: i64) void {
        var at: usize = 0;
        while (at < bytes.len) : (at += self.step) {
            _ = send_all(fd, bytes[at..@min(at + self.step, bytes.len)], until);
        }
    }
};

// Answers one login on `fd`, then takes `count` messages.
fn test_serve(fd: i32, count: usize, until: i64) bool {
    var buf: [256]u8 = undefined;
    _ = recv_line(fd, &buf, until) orelse return false;
    if (!send_all(fd, "OK 0123456789abcdef\r\n", until)) return false;
    _ = recv_line(fd, &buf, until) orelse return false;
    for (0..count + 1) |i| { // Hello first
        var hdr: [16]u8 = undefined;
        if (!recv_exact(fd, &hdr, until)) return false;
        const fields = std.mem.readInt(u32, hdr[12..16], native_endian);
        const body = std.mem.readInt(u32, hdr[4..8], native_endian);
        if (!drain_bytes(fd, std.mem.alignForward(usize, fields, 8) + body, until)) return false;
        if (i == 0 and !send_all(fd, &test_reply(2, 0), until)) return false;
    }
    return true;
}

// A bus that is restarted: two messages on the first connection, one on the next.
const RestartedBus = struct {
    listener: i32,
    first: std.atomic.Value(bool) = .init(false),
    second: bool = false,

    fn run(self: *RestartedBus) void {
        const until = now_ms() + 2000;
        if (!ready(self.listener, POLLIN, until)) return;
        const a = accept(self.listener, null, null);
        const got = test_serve(a, 2, until);
        _ = close(a);
        self.first.store(got, .release);
        if (!ready(self.listener, POLLIN, until)) return;
        const b = accept(self.listener, null, null);
        self.second = test_serve(b, 1, until);
        _ = close(b);
    }
};

test "dbus: messages share a connection, and a restarted bus gets a new one" {
    var path: [64:0]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&path, "/tmp/zigui-bus-{d}", .{getpid()}, 0);
    var env: [96]u8 = undefined;
    const address = try std.fmt.bufPrintSentinel(&env, "unix:path={s}", .{name}, 0);
    var sun: SockAddrUn = .{ .family = @intCast(AF_UNIX), .path = @splat(0) };
    @memcpy(sun.path[0..name.len], name);
    var bus: RestartedBus = .{ .listener = socket(AF_UNIX, SOCK_STREAM, 0) };
    defer _ = close(bus.listener);
    try std.testing.expectEqual(@as(c_int, 0), bind(bus.listener, &sun, @sizeOf(SockAddrUn)));
    defer _ = unlink(name);
    try std.testing.expectEqual(@as(c_int, 0), listen(bus.listener, 4));
    try std.testing.expectEqual(@as(c_int, 0), setenv("DBUS_SESSION_BUS_ADDRESS", address, 1));
    defer {
        if (g_fd >= 0) _ = close(g_fd);
        g_fd = -1;
    }
    const th = try std.Thread.spawn(.{}, RestartedBus.run, .{&bus});
    notify("one", "");
    set_badge(2);
    const until = now_ms() + 2000;
    while (!bus.first.load(.acquire) and now_ms() < until) std.atomic.spinLoopHint();
    notify("three", "");
    th.join();
    try std.testing.expect(bus.first.load(.acquire));
    try std.testing.expect(bus.second);
}

fn test_reply(kind: u8, body_len: u32) [16]u8 {
    var out: [16]u8 = @splat(0);
    out[0] = endian_byte;
    out[1] = kind;
    out[3] = 1;
    std.mem.writeInt(u32, out[4..8], body_len, native_endian);
    return out;
}

test "dbus: the login takes a good answer and gives up on any other" {
    const ok = "OK 0123456789abcdef\r\n";
    const signal = test_reply(4, 0);
    const good = test_reply(2, 0);
    const refused = test_reply(3, 0);
    const huge = test_reply(2, 1 << 30);
    const cases = [_]struct { TestBus, bool }{
        .{ .{ .line = ok, .reply = &good }, true },
        .{ .{ .line = ok, .reply = &(signal ++ good), .step = 3 }, true },
        .{ .{ .line = "REJECTED EXTERNAL\r\n" }, false },
        .{ .{ .line = ok, .reply = &refused }, false },
        .{ .{ .line = ok, .reply = &huge }, false },
        .{ .{ .line = ok, .reply = good[0..9] }, false }, // the rest never comes
    };
    for (cases) |case| {
        var fds: [2]i32 = .{ -1, -1 };
        try std.testing.expectEqual(@as(c_int, 0), socketpair(AF_UNIX, SOCK_STREAM, 0, &fds));
        const th = try std.Thread.spawn(.{}, TestBus.run, .{ case[0], fds[1] });
        const start = now_ms();
        const got = handshake(fds[0], 1000, start + 200);
        const took = now_ms() - start;
        _ = close(fds[0]);
        th.join();
        try std.testing.expectEqual(case[1], got);
        try std.testing.expect(took < 1000);
    }
}

test "dbus: an open connection is read empty, a closed one is noticed" {
    var fds: [2]i32 = .{ -1, -1 };
    const kind = SOCK_STREAM | SOCK_NONBLOCK;
    try std.testing.expectEqual(@as(c_int, 0), socketpair(AF_UNIX, kind, 0, &fds));
    defer _ = close(fds[0]);
    try std.testing.expect(discard_unread(fds[0]));
    const bytes: [6000]u8 = @splat(1);
    try std.testing.expect(send_all(fds[1], &bytes, now_ms() + 200));
    try std.testing.expect(discard_unread(fds[0]));
    var one: [1]u8 = undefined;
    try std.testing.expect(recv(fds[0], &one, 1, 0) < 0); // nothing left
    _ = close(fds[1]);
    try std.testing.expect(!discard_unread(fds[0]));
}
