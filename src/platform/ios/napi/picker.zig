// The system document picker. open_file launches it (import mode: the OS copies the
// chosen file into the app's tmp, then it moves to a folder of its own there, so the URL is
// a plain local path the caller can read and a later pick of the same name leaves it alone).
// save_file exports a file through it; save_bytes has it pick a folder for bytes in memory.
// The pick is async; the delegate stashes the name + path and the app reads them once
// via take_file. UIKit delivers the delegate callback on the main thread - the same
// thread the render loop polls on - so the stash needs no lock.
const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const cs = @import("../custom_shell.zig");
const PickedFile = @import("../../../napi/picker_types.zig").PickedFile;
const SaveOutcome = @import("../../../napi/picker_types.zig").SaveOutcome;
const Id = objc.Id;

var g_name: [256]u8 = undefined;
var g_name_len: usize = 0;
var g_path: [1024]u8 = undefined;
var g_path_len: usize = 0;
var g_valid: bool = false;
var g_pending: bool = false;

var g_delegate: ?Id = null;

// A save in flight (export mode) and its outcome, read once: the same delegate serves both
// modes, so it tells them apart by this.
var g_saving: bool = false;
var g_save_result: ?SaveOutcome = null;

// Save `src_path`'s contents where the user picks, through the document picker in export
// mode. The outcome arrives through the delegate; read it with save_outcome. A save that
// cannot start reports .failed, so a caller polling for it never waits forever.
pub fn save_file(name: []const u8, src_path: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(src_path.len > 0);
    const dest = stage(name, src_path) orelse return give_up();
    if (!present_export(dest)) {
        unstage();
        return give_up();
    }
    g_save_result = null;
    g_saving = true;
}

// The copy the picker exports, in tmp under `name` (it names the saved file after its URL);
// kept by path so it goes once the save is over.
var g_staged: [1024]u8 = undefined;
var g_staged_len: usize = 0;

fn stage(name: []const u8, src_path: []const u8) ?Id {
    std.debug.assert(name.len > 0);
    std.debug.assert(src_path.len > 0);
    const FM = objc.get_class("NSFileManager") orelse return null;
    const NSURL = objc.get_class("NSURL") orelse return null;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    var sbuf: [1024]u8 = undefined;
    const src_str = util.nsstring(&sbuf, src_path) orelse return null;
    const src = objc.msg_send(Id, NSURL, "fileURLWithPath:", .{src_str});
    var nbuf: [256]u8 = undefined;
    const name_str = util.nsstring(&nbuf, name) orelse return null;
    const tmp = objc.msg_send(Id, fm, "temporaryDirectory", .{});
    const dest = objc.msg_send(Id, tmp, "URLByAppendingPathComponent:", .{name_str});
    const no_error: ?*anyopaque = null;
    _ = objc.msg_send(bool, fm, "removeItemAtURL:error:", .{ dest, no_error }); // a past one
    if (!objc.msg_send(bool, fm, "copyItemAtURL:toURL:error:", .{ src, dest, no_error })) {
        return null;
    }
    const path = objc.msg_send(Id, dest, "path", .{});
    g_staged_len = util.read_nsstring(path, &g_staged).len;
    return dest;
}

// The staged copy holds the user's data: it goes once the save is over.
fn unstage() void {
    std.debug.assert(g_staged_len <= g_staged.len);
    if (g_staged_len == 0) return;
    const FM = objc.get_class("NSFileManager") orelse return;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    var buf: [1025]u8 = undefined;
    const path = util.nsstring(&buf, g_staged[0..g_staged_len]) orelse return;
    const no_error: ?*anyopaque = null;
    _ = objc.msg_send(bool, fm, "removeItemAtPath:error:", .{ path, no_error });
    g_staged_len = 0;
    std.debug.assert(g_staged_len == 0);
}

fn present_export(dest: Id) bool {
    std.debug.assert(@intFromPtr(dest) != 0);
    std.debug.assert(!g_saving);
    const cls = objc.get_class("UIDocumentPickerViewController") orelse return false;
    const NSArray = objc.get_class("NSArray") orelse return false;
    const urls = objc.msg_send(Id, NSArray, "arrayWithObject:", .{dest});
    const init_sel = "initForExportingURLs:asCopy:";
    return present(objc.msg_send(Id, objc.alloc(cls), init_sel, .{ urls, objc.YES }));
}

// Presents a fresh (+1) picker over whatever is on top (UIKit refuses to present from a
// controller that already presents another); false when it can not.
fn present(picker: Id) bool {
    std.debug.assert(@intFromPtr(picker) != 0);
    std.debug.assert(!g_saving);
    _ = objc.msg_send(Id, picker, "autorelease", .{});
    const delegate = ensure_delegate() orelse return false;
    const top = util.top_vc() orelse return false;
    objc.msg_send(void, picker, "setDelegate:", .{delegate});
    const no_completion: ?*anyopaque = null;
    const present_sel = "presentViewController:animated:completion:";
    objc.msg_send(void, top, present_sel, .{ picker, objc.YES, no_completion });
    return true;
}

// Saving from memory. The export picker only takes file URLs, so it would need the
// bytes staged on our own disk. Instead the user picks a folder (the document picker in
// open mode for public.folder) and the bytes are written straight from memory into it, under the
// security scope the pick grants, through a file coordinator (the folder may belong to a
// file provider such as iCloud Drive). The bytes are held in an NSMutableData copy that
// is zeroed and released once the save is over.
var g_save_data: ?Id = null;
var g_save_name: [256]u8 = undefined;
var g_save_name_len: usize = 0;
var g_write_ok: bool = false;
var g_write_desc: objc.BlockDescriptor = .{ .size = @sizeOf(objc.Block) };
var g_write_block: objc.Block = undefined;

// Another name tried when one is taken ("Report 2.pdf" ... "Report 99.pdf"), as Files does.
const save_name_tries_max: u32 = 99;

// Save `bytes` where the user picks, under `name`, without writing them to the app's own
// storage. The outcome arrives through the delegate; read it with save_outcome. The bytes
// are copied before this returns, so the caller may wipe its buffer then. One save at a time:
// a call while one is in flight is ignored, and the one in flight still reports.
pub fn save_bytes(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    _ = mime; // the saved file's type follows its name's extension
    if (g_saving) return;
    if (name.len > g_save_name.len - 16 or std.mem.indexOfScalar(u8, name, '/') != null) {
        return give_up();
    }
    @memcpy(g_save_name[0..name.len], name);
    g_save_name_len = name.len;
    if (!hold(bytes)) return give_up();
    if (!present_folder_picker()) {
        drop_data();
        return give_up();
    }
    g_save_result = null;
    g_saving = true;
}

fn hold(bytes: []const u8) bool {
    std.debug.assert(g_save_data == null);
    std.debug.assert(bytes.len > 0);
    const NSMutableData = objc.get_class("NSMutableData") orelse return false;
    const len: objc.NSUInteger = bytes.len;
    const sel_copy = "dataWithBytes:length:";
    const data = objc.msg_send(?Id, NSMutableData, sel_copy, .{ bytes.ptr, len }) orelse
        return false;
    g_save_data = objc.msg_send(Id, data, "retain", .{});
    return true;
}

// The held copy is zeroed in place before it is released, so it leaves no trace in the heap.
fn drop_data() void {
    const data = g_save_data orelse return;
    const len = objc.msg_send(objc.NSUInteger, data, "length", .{});
    const bytes = objc.msg_send([*]u8, data, "mutableBytes", .{});
    std.crypto.secureZero(u8, bytes[0..len]);
    objc.msg_send(void, data, "release", .{});
    g_save_data = null;
    std.debug.assert(g_save_data == null);
}

fn present_folder_picker() bool {
    std.debug.assert(g_save_data != null);
    const cls = objc.get_class("UIDocumentPickerViewController") orelse return false;
    const NSArray = objc.get_class("NSArray") orelse return false;
    const UTType = objc.get_class("UTType") orelse return false;
    var tbuf: [32]u8 = undefined;
    const identifier = util.nsstring(&tbuf, "public.folder") orelse return false;
    const folder = objc.msg_send(?Id, UTType, "typeWithIdentifier:", .{identifier}) orelse
        return false;
    const types = objc.msg_send(Id, NSArray, "arrayWithObject:", .{folder});
    const init_sel = "initForOpeningContentTypes:";
    const picker = objc.msg_send(?Id, objc.alloc(cls), init_sel, .{types}) orelse return false;
    return present(picker);
}

// The picked folder: write the held bytes into it under a name not yet taken.
fn write_into_folder(urls: Id) bool {
    std.debug.assert(g_save_data != null);
    std.debug.assert(g_save_name_len > 0);
    const count = objc.msg_send(objc.NSUInteger, urls, "count", .{});
    if (count == 0) return false;
    const folder = objc.msg_send(Id, urls, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const scoped = objc.msg_send(bool, folder, "startAccessingSecurityScopedResource", .{});
    defer if (scoped) objc.msg_send(void, folder, "stopAccessingSecurityScopedResource", .{});
    const dest = free_name(folder) orelse return false;
    return coordinated_write(dest);
}

// `folder`/name, or "<stem> <n>.<ext>" for the first n not taken; null when all are.
fn free_name(folder: Id) ?Id {
    const FM = objc.get_class("NSFileManager") orelse return null;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    const name = g_save_name[0..g_save_name_len];
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var nbuf: [g_save_name.len + 1]u8 = undefined;
    var attempt: u32 = 1;
    while (attempt <= save_name_tries_max) : (attempt += 1) {
        const candidate = if (attempt == 1) name else std.fmt.bufPrint(
            nbuf[0 .. nbuf.len - 1],
            "{s} {d}{s}",
            .{ name[0..dot], attempt, name[dot..] },
        ) catch return null;
        var cbuf: [nbuf.len + 1]u8 = undefined;
        const leaf = util.nsstring(&cbuf, candidate) orelse return null;
        const url = objc.msg_send(Id, folder, "URLByAppendingPathComponent:", .{leaf});
        const path = objc.msg_send(Id, url, "path", .{});
        if (!objc.msg_send(bool, fm, "fileExistsAtPath:", .{path})) return url;
    }
    std.debug.assert(attempt == save_name_tries_max + 1);
    return null;
}

fn coordinated_write(dest: Id) bool {
    std.debug.assert(@intFromPtr(dest) != 0);
    std.debug.assert(g_save_data != null);
    const NSFileCoordinator = objc.get_class("NSFileCoordinator") orelse return false;
    const no_presenter: ?Id = null;
    const fresh = objc.alloc(NSFileCoordinator);
    const coordinator = objc.msg_send(Id, fresh, "initWithFilePresenter:", .{no_presenter});
    defer objc.msg_send(void, coordinator, "release", .{});
    g_write_ok = false;
    g_write_block = objc.global_block(@ptrCast(&write_accessor), &g_write_desc);
    const no_options: objc.NSUInteger = 0;
    const no_error: ?*anyopaque = null;
    const sel = "coordinateWritingItemAtURL:options:error:byAccessor:";
    // The accessor runs before this returns, on this thread.
    objc.msg_send(void, coordinator, sel, .{ dest, no_options, no_error, &g_write_block });
    return g_write_ok;
}

fn write_accessor(_: *objc.Block, url: Id) callconv(.c) void {
    const data = g_save_data orelse return;
    // Straight to the file: atomic would stage a copy beside it, and a file that appeared
    // since the name was chosen is not overwritten.
    const without_overwriting: objc.NSUInteger = 1 << 1; // NSDataWritingWithoutOverwriting
    const no_error: ?*anyopaque = null;
    const sel = "writeToURL:options:error:";
    g_write_ok = objc.msg_send(bool, data, sel, .{ url, without_overwriting, no_error });
}

fn give_up() void {
    std.debug.assert(!g_saving);
    std.debug.assert(g_staged_len == 0); // nothing staged is left behind
    std.debug.assert(g_save_data == null); // nor any held bytes
    g_save_result = .failed;
    cs.request_redraw(); // wake the idle loop so the app's next poll lands the outcome
}

// The save's outcome, once: true saved, false cancelled or failed; null while in flight.
pub fn save_result() ?bool {
    std.debug.assert(g_staged_len <= g_staged.len);
    const out = save_outcome() orelse return null;
    std.debug.assert(!g_saving);
    return out == .saved;
}

// The save's outcome, once, telling a cancel from a failure; null while in flight.
pub fn save_outcome() ?SaveOutcome {
    if (g_saving) std.debug.assert(g_save_result == null); // in flight: nothing to read yet
    if (g_save_result != null) std.debug.assert(g_delegate != null); // only a save sets it
    defer g_save_result = null;
    return g_save_result;
}

// Launch the system document picker in import mode (it hands back a local copy). The
// chosen file's name + path arrive later through the delegate; the app polls take_file.
pub fn open_file() void {
    const delegate = ensure_delegate() orelse return;
    const cls = objc.get_class("UIDocumentPickerViewController") orelse return;
    var tbuf: [32]u8 = undefined;
    const uti = util.nsstring(&tbuf, "public.data") orelse return;
    const NSArray = objc.get_class("NSArray") orelse return;
    const types = objc.msg_send(Id, NSArray, "arrayWithObject:", .{uti});
    const mode: objc.NSInteger = 0; // UIDocumentPickerModeImport
    const init_sel = "initWithDocumentTypes:inMode:";
    const picker = objc.msg_send(Id, objc.alloc(cls), init_sel, .{ types, mode });
    objc.msg_send(void, picker, "setDelegate:", .{delegate});
    const root = util.root_vc() orelse return;
    const no_completion: ?*anyopaque = null;
    const present_sel = "presentViewController:animated:completion:";
    objc.msg_send(void, root, present_sel, .{ picker, objc.YES, no_completion });
    g_valid = false; // drop any undrained prior result before starting a new pick
    g_pending = true; // the picker is up; the delegate clears it on pick or cancel
    _ = objc.msg_send(Id, picker, "autorelease", .{});
}

// Whether a pick is in flight (between open_file and the delegate's pick/cancel). A
// caller drives a spinner off this; the spinner keeps the loop polling take_file.
pub fn pending() bool {
    return g_pending;
}

// The picked file's name + local path, returned once after a pick (null until then, and
// again after the single read). The slices live until the next pick.
pub fn take_file() ?PickedFile {
    if (!g_valid) return null;
    g_valid = false;
    return .{ .name = g_name[0..g_name_len], .path = g_path[0..g_path_len] };
}

// A retained NSObject subclass carrying the picker delegate methods, built once. The
// picker's delegate property is weak, so g_delegate keeps it alive.
fn ensure_delegate() ?Id {
    if (g_delegate) |d| return d;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const name = "ZiguiDocPickerDelegate";
    const cls = objc.objc_allocateClassPair(NSObject, name, 0) orelse return null;
    _ = objc.class_addMethod(
        cls,
        objc.sel("documentPicker:didPickDocumentsAtURLs:"),
        @ptrCast(&did_pick),
        "v@:@@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("documentPickerWasCancelled:"),
        @ptrCast(&did_cancel),
        "v@:@",
    );
    objc.objc_registerClassPair(cls);
    const d = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    g_delegate = d;
    return d;
}

// documentPicker:didPickDocumentsAtURLs: - stash the first file's name + local path
// (import mode already copied it into the app's tmp, so the path is freely readable).
fn did_pick(_: Id, _: objc.Sel, _: Id, urls: Id) callconv(.c) void {
    if (g_saving and g_save_data != null) {
        return save_done(if (write_into_folder(urls)) .saved else .failed);
    }
    if (g_saving) return save_done(.saved);
    const count = objc.msg_send(objc.NSUInteger, urls, "count", .{});
    if (count == 0) return;
    const picked = objc.msg_send(Id, urls, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const url = own_folder(picked) orelse picked;
    const name = objc.msg_send(Id, url, "lastPathComponent", .{});
    g_name_len = util.read_nsstring(name, &g_name).len;
    const path = objc.msg_send(Id, url, "path", .{});
    g_path_len = util.read_nsstring(path, &g_path).len;
    g_valid = true;
    g_pending = false;
    cs.request_redraw(); // wake the idle loop so the app's next poll lands the result
}

// The import lands in one tmp folder under its own name, so a second file of the same name
// would replace the first while an app still keeps its path (an upload in a saved request).
// Each pick moves to tmp/picked/<uuid>/ instead, as on Android; folders a caller emptied go.
fn own_folder(url: Id) ?Id {
    const FM = objc.get_class("NSFileManager") orelse return null;
    const NSUUID = objc.get_class("NSUUID") orelse return null;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    var pbuf: [16]u8 = undefined;
    const picked_name = util.nsstring(&pbuf, "picked") orelse return null;
    const tmp = objc.msg_send(Id, fm, "temporaryDirectory", .{});
    const root = objc.msg_send(Id, tmp, "URLByAppendingPathComponent:", .{picked_name});
    sweep_empty(fm, root);
    const uuid = objc.msg_send(Id, objc.msg_send(Id, NSUUID, "UUID", .{}), "UUIDString", .{});
    const dir = objc.msg_send(Id, root, "URLByAppendingPathComponent:", .{uuid});
    const no_attrs: ?Id = null;
    const no_error: ?*anyopaque = null;
    const mk = "createDirectoryAtURL:withIntermediateDirectories:attributes:error:";
    if (!objc.msg_send(bool, fm, mk, .{ dir, objc.YES, no_attrs, no_error })) return null;
    const leaf = objc.msg_send(Id, url, "lastPathComponent", .{});
    const dest = objc.msg_send(Id, dir, "URLByAppendingPathComponent:", .{leaf});
    if (!objc.msg_send(bool, fm, "moveItemAtURL:toURL:error:", .{ url, dest, no_error })) {
        _ = objc.msg_send(bool, fm, "removeItemAtURL:error:", .{ dir, no_error });
        return null;
    }
    return dest;
}

const SWEEP_MAX: objc.NSUInteger = 4096;

// Removes the per-pick folders under `root` that are empty; one still holding a file stays.
fn sweep_empty(fm: Id, root: Id) void {
    const no_keys: ?Id = null;
    const no_error: ?*anyopaque = null;
    const list = "contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:";
    const opts: objc.NSUInteger = 0;
    const dirs = objc.msg_send(?Id, fm, list, .{ root, no_keys, opts, no_error }) orelse return;
    // Folders still holding a file stay for good, so the count grows with what the app keeps;
    // past SWEEP_MAX the rest wait for a later pick.
    const n = @min(objc.msg_send(objc.NSUInteger, dirs, "count", .{}), SWEEP_MAX);
    var i: objc.NSUInteger = 0;
    while (i < n) : (i += 1) {
        const d = objc.msg_send(Id, dirs, "objectAtIndex:", .{i});
        const inside = objc.msg_send(?Id, fm, list, .{ d, no_keys, opts, no_error }) orelse
            continue;
        if (objc.msg_send(objc.NSUInteger, inside, "count", .{}) != 0) continue;
        _ = objc.msg_send(bool, fm, "removeItemAtURL:error:", .{ d, no_error });
    }
}

fn did_cancel(_: Id, _: objc.Sel, _: Id) callconv(.c) void {
    if (g_saving) return save_done(.cancelled);
    g_pending = false;
    cs.request_redraw();
}

fn save_done(out: SaveOutcome) void {
    std.debug.assert(g_saving);
    std.debug.assert(g_save_result == null);
    g_saving = false;
    g_save_result = out;
    unstage();
    drop_data();
    cs.request_redraw(); // wake the idle loop so the app's next poll lands the outcome
}
