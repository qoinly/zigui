// Windows notifications via Shell_NotifyIconW and taskbar badge via ITaskbarList3.
const std = @import("std");
const win32 = @import("../win32.zig");
const com = @import("../com.zig");
const cs = @import("../custom_shell.zig");
const badge_icon = @import("../badge_icon.zig");
const from_utf8_z = @import("../wide_char.zig").from_utf8_z;

const COINIT_APARTMENTTHREADED: u32 = 2;
const CLSCTX_INPROC_SERVER: u32 = 1;
const RPC_E_CHANGED_MODE: win32.HRESULT = @bitCast(@as(u32, 0x80010106));

const CLSID_TaskbarList = com.guid(
    0x56fdf344,
    0xfd6d,
    0x11d0,
    0x95,
    0x8a,
    0x00,
    0x60,
    0x97,
    0xc9,
    0xa0,
    0x90,
);
const IID_ITaskbarList3 = com.guid(
    0xea1afb91,
    0x9e28,
    0x4b86,
    0x90,
    0xe9,
    0x9e,
    0x9f,
    0x8a,
    0x5e,
    0xef,
    0xaf,
);

const ITaskbarList3 = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*ITaskbarList3) callconv(.winapi) u32,
        HrInit: *const fn (*ITaskbarList3) callconv(.winapi) win32.HRESULT,
        AddTab: *const anyopaque,
        DeleteTab: *const anyopaque,
        ActivateTab: *const anyopaque,
        SetActiveAlt: *const anyopaque,
        MarkFullscreenWindow: *const anyopaque,
        SetProgressValue: *const anyopaque,
        SetProgressState: *const anyopaque,
        RegisterTab: *const anyopaque,
        UnregisterTab: *const anyopaque,
        SetTabOrder: *const anyopaque,
        SetTabActive: *const anyopaque,
        ThumbBarAddButtons: *const anyopaque,
        ThumbBarUpdateButtons: *const anyopaque,
        ThumbBarSetImageList: *const anyopaque,
        SetOverlayIcon: *const fn (
            *ITaskbarList3,
            win32.HWND,
            ?win32.HICON,
            win32.LPCWSTR,
        ) callconv(.winapi) win32.HRESULT,
    };

    comptime {
        std.debug.assert(@offsetOf(VTable, "SetOverlayIcon") == 18 * @sizeOf(*const anyopaque));
    }

    fn hr_init(self: *ITaskbarList3) win32.HRESULT {
        std.debug.assert(@intFromPtr(self.vtable) != 0);
        return self.vtable.HrInit(self);
    }

    fn set_overlay_icon(
        self: *ITaskbarList3,
        hwnd: win32.HWND,
        icon: ?win32.HICON,
        desc: win32.LPCWSTR,
    ) win32.HRESULT {
        std.debug.assert(@intFromPtr(self.vtable) != 0);
        std.debug.assert(@intFromPtr(hwnd) != 0);
        return self.vtable.SetOverlayIcon(self, hwnd, icon, desc);
    }

    fn release(self: *ITaskbarList3) void {
        std.debug.assert(@intFromPtr(self.vtable) != 0);
        _ = self.vtable.Release(self);
    }
};

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, init: u32) callconv(.winapi) win32.HRESULT;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(
    clsid: *const win32.GUID,
    outer: ?*anyopaque,
    ctx: u32,
    iid: *const win32.GUID,
    out: *?*anyopaque,
) callconv(.winapi) win32.HRESULT;

const NIM_ADD: win32.DWORD = 0;
const NIM_MODIFY: win32.DWORD = 1;
const NIM_DELETE: win32.DWORD = 2;
const NIF_ICON: win32.UINT = 0x02;
const NIF_TIP: win32.UINT = 0x04;
const NIF_INFO: win32.UINT = 0x10;
const NOTIFY_ID: win32.UINT = 1;
const BI_RGB: win32.DWORD = 0;

const BITMAPINFOHEADER = extern struct {
    biSize: win32.DWORD = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: win32.WORD = 1,
    biBitCount: win32.WORD = 32,
    biCompression: win32.DWORD = BI_RGB,
    biSizeImage: win32.DWORD = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: win32.DWORD = 0,
    biClrImportant: win32.DWORD = 0,
};

const ICONINFO = extern struct {
    fIcon: win32.BOOL,
    xHotspot: win32.DWORD,
    yHotspot: win32.DWORD,
    hbmMask: ?win32.HBITMAP,
    hbmColor: ?win32.HBITMAP,
};

const NOTIFYICONDATAW = extern struct {
    cbSize: win32.DWORD = @sizeOf(NOTIFYICONDATAW),
    hWnd: win32.HWND,
    uID: win32.UINT,
    uFlags: win32.UINT,
    uCallbackMessage: win32.UINT = 0,
    hIcon: ?win32.HICON = null,
    szTip: [128]u16 = @splat(0),
    dwState: win32.DWORD = 0,
    dwStateMask: win32.DWORD = 0,
    szInfo: [256]u16 = @splat(0),
    uVersion: win32.UINT = 0,
    szInfoTitle: [64]u16 = @splat(0),
    dwInfoFlags: win32.DWORD = 0,
    guidItem: win32.GUID = std.mem.zeroes(win32.GUID),
    hBalloonIcon: ?win32.HICON = null,
};

extern "shell32" fn Shell_NotifyIconW(
    msg: win32.DWORD,
    data: *NOTIFYICONDATAW,
) callconv(.winapi) win32.BOOL;
extern "user32" fn RegisterWindowMessageW(name: win32.LPCWSTR) callconv(.winapi) win32.UINT;
extern "user32" fn CreateIconIndirect(info: *const ICONINFO) callconv(.winapi) ?win32.HICON;
extern "user32" fn DestroyIcon(icon: win32.HICON) callconv(.winapi) win32.BOOL;
extern "gdi32" fn CreateDIBSection(
    hdc: ?win32.HDC,
    bmi: *const BITMAPINFOHEADER,
    usage: win32.UINT,
    bits: *?*anyopaque,
    section: ?win32.HANDLE,
    offset: win32.DWORD,
) callconv(.winapi) ?win32.HBITMAP;
extern "gdi32" fn CreateBitmap(
    w: i32,
    h: i32,
    planes: win32.UINT,
    bpp: win32.UINT,
    bits: ?*const anyopaque,
) callconv(.winapi) ?win32.HBITMAP;

var g_tray_hwnd: ?win32.HWND = null;

// The app's own icon and name stand beside the alert, on the root window: a tray icon belongs to
// one window, and the others come and go.
pub fn post(title: []const u8, body: []const u8) void {
    const hwnd = cs.root_hwnd() orelse return;
    var nid: NOTIFYICONDATAW = .{
        .hWnd = hwnd,
        .uID = NOTIFY_ID,
        .uFlags = NIF_ICON | NIF_TIP | NIF_INFO,
        .hIcon = cs.app_icon(),
    };
    _ = win32.GetWindowTextW(hwnd, @ptrCast(&nid.szTip), nid.szTip.len);
    from_utf8_z(&nid.szInfo, body);
    if (nid.szInfo[0] != 0) {
        from_utf8_z(&nid.szInfoTitle, title);
    } else {
        from_utf8_z(&nid.szInfo, title); // an empty text takes the alert down
    }
    g_tray_hwnd = hwnd;
    // Whether the icon is there is not ours to know: Explorer forgets every icon when it
    // restarts, and a busy one may add it after reporting a failure.
    if (Shell_NotifyIconW(NIM_MODIFY, &nid) == 0) _ = Shell_NotifyIconW(NIM_ADD, &nid);
}

pub fn cleanup(hwnd: win32.HWND) void {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    if (g_tray_hwnd != hwnd) return;
    var nid: NOTIFYICONDATAW = .{
        .hWnd = hwnd,
        .uID = NOTIFY_ID,
        .uFlags = 0,
    };
    _ = Shell_NotifyIconW(NIM_DELETE, &nid);
    g_tray_hwnd = null;
}

fn make_badge_hicon(count: u32) ?win32.HICON {
    std.debug.assert(count > 0);
    var pixels: [badge_icon.buf_len]u8 = undefined;
    badge_icon.render_bgra(count, &pixels);
    const bmi: BITMAPINFOHEADER = .{
        .biWidth = @intCast(badge_icon.size),
        .biHeight = -@as(i32, @intCast(badge_icon.size)),
    };
    std.debug.assert(bmi.biSize == @sizeOf(BITMAPINFOHEADER));
    var bits: ?*anyopaque = null;
    const color_bmp = CreateDIBSection(null, &bmi, 0, &bits, null, 0) orelse return null;
    defer _ = win32.DeleteObject(@ptrCast(color_bmp));
    const dst: [*]u8 = @ptrCast(bits orelse return null);
    @memcpy(dst[0..badge_icon.buf_len], &pixels);
    const mask_zeros: [badge_icon.size * badge_icon.size / 8]u8 = @splat(0);
    const mask_bmp = CreateBitmap(
        @intCast(badge_icon.size),
        @intCast(badge_icon.size),
        1,
        1,
        &mask_zeros,
    ) orelse return null;
    defer _ = win32.DeleteObject(@ptrCast(mask_bmp));
    const info: ICONINFO = .{
        .fIcon = win32.TRUE,
        .xHotspot = 0,
        .yHotspot = 0,
        .hbmMask = mask_bmp,
        .hbmColor = color_bmp,
    };
    std.debug.assert(info.fIcon == win32.TRUE);
    return CreateIconIndirect(&info);
}

var g_badge: u32 = 0;
var g_button_created: win32.UINT = 0; // the message id, once a badge was asked for

pub fn set_badge(count: u32) void {
    if (g_button_created == 0) {
        g_button_created = RegisterWindowMessageW(
            std.unicode.utf8ToUtf16LeStringLiteral("TaskbarButtonCreated"),
        );
    }
    g_badge = count;
    show_badge(count);
}

// The taskbar made the window's button, soon after the window opens and again when Explorer
// restarts. A badge set before then went nowhere.
pub fn on_message(hwnd: win32.HWND, msg: win32.UINT) void {
    if (g_badge == 0 or msg != g_button_created or msg == 0) return;
    if (cs.root_hwnd() == hwnd) show_badge(g_badge);
}

fn show_badge(count: u32) void {
    const hwnd = cs.root_hwnd() orelse return;
    std.debug.assert(@intFromPtr(hwnd) != 0);
    const co_hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    if (com.failed(co_hr) and co_hr != RPC_E_CHANGED_MODE) return;
    defer if (com.succeeded(co_hr)) CoUninitialize();
    var raw: ?*anyopaque = null;
    if (com.failed(CoCreateInstance(
        &CLSID_TaskbarList,
        null,
        CLSCTX_INPROC_SERVER,
        &IID_ITaskbarList3,
        &raw,
    )) or raw == null) return;
    const tb: *ITaskbarList3 = @ptrCast(@alignCast(raw.?));
    defer tb.release();
    if (com.failed(tb.hr_init())) return;
    if (count == 0) {
        _ = tb.set_overlay_icon(hwnd, null, std.unicode.utf8ToUtf16LeStringLiteral("").ptr);
        return;
    }
    const hicon = make_badge_hicon(count) orelse return;
    defer _ = DestroyIcon(hicon);
    var lbl: [3]u8 = undefined;
    var wlbl: [8]u16 = @splat(0);
    from_utf8_z(&wlbl, badge_icon.label_for(count, &lbl));
    _ = tb.set_overlay_icon(hwnd, hicon, @ptrCast(&wlbl));
}
