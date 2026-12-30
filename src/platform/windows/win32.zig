// The one place raw Win32 lives (the objc.zig analogue). Self-contained with no
// std.os.windows dependency, so the backend is insulated from std churn.

const std = @import("std");

pub const HRESULT = i32;
pub const LRESULT = isize;
pub const LPARAM = isize;
pub const WPARAM = usize;
pub const BOOL = i32;
pub const DWORD = u32;
pub const UINT = u32;
pub const WORD = u16;
pub const BYTE = u8;
pub const ATOM = u16;
pub const LONG = i32;
pub const WCHAR = u16;
pub const LPCWSTR = [*:0]const u16;
pub const LPWSTR = [*:0]u16;

pub const HWND = *opaque {};
pub const HINSTANCE = *opaque {};
pub const HMODULE = *opaque {};
pub const HICON = *opaque {};
pub const HBITMAP = *opaque {};
pub const HCURSOR = *opaque {};
pub const HBRUSH = *opaque {};
pub const HMENU = *opaque {};
pub const HDC = *opaque {};
pub const HMONITOR = *opaque {};
pub const HFONT = *opaque {};
pub const HGDIOBJ = *opaque {};
pub const HGLOBAL = *anyopaque;
pub const HRAWINPUT = *opaque {};
pub const HANDLE = *opaque {};
pub const COLORREF = u32;

pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;

pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

pub const POINT = extern struct { x: LONG, y: LONG };
pub const RECT = extern struct { left: LONG, top: LONG, right: LONG, bottom: LONG };

pub const SIZE = extern struct { cx: LONG, cy: LONG };

pub const MSG = extern struct {
    hwnd: ?HWND,
    message: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    time: DWORD,
    pt: POINT,
};

pub const WNDPROC = *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub const MONITORENUMPROC =
    *const fn (HMONITOR, ?HDC, *RECT, LPARAM) callconv(.winapi) BOOL;

pub const WNDCLASSEXW = extern struct {
    cbSize: UINT,
    style: UINT,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32,
    cbWndExtra: i32,
    hInstance: HINSTANCE,
    hIcon: ?HICON,
    hCursor: ?HCURSOR,
    hbrBackground: ?HBRUSH,
    lpszMenuName: ?LPCWSTR,
    lpszClassName: LPCWSTR,
    hIconSm: ?HICON,
};

// WM_NCCALCSIZE rect set, plus the matching NCCALCSIZE_PARAMS.
pub const NCCALCSIZE_PARAMS = extern struct {
    rgrc: [3]RECT,
    lppos: ?*WINDOWPOS,
};

pub const WINDOWPOS = extern struct {
    hwnd: ?HWND,
    hwndInsertAfter: ?HWND,
    x: i32,
    y: i32,
    cx: i32,
    cy: i32,
    flags: UINT,
};

pub const MINMAXINFO = extern struct {
    ptReserved: POINT,
    ptMaxSize: POINT,
    ptMaxPosition: POINT,
    ptMinTrackSize: POINT,
    ptMaxTrackSize: POINT,
};

pub const TRACKMOUSEEVENT = extern struct {
    cbSize: DWORD,
    dwFlags: DWORD,
    hwndTrack: ?HWND,
    dwHoverTime: DWORD,
};

pub const RAWINPUTDEVICE = extern struct {
    usUsagePage: WORD,
    usUsage: WORD,
    dwFlags: DWORD,
    hwndTarget: ?HWND,
};

pub const RAWINPUTHEADER = extern struct {
    dwType: DWORD,
    dwSize: DWORD,
    hDevice: ?*anyopaque,
    wParam: WPARAM,
};

pub const RAWMOUSE = extern struct {
    usFlags: WORD,
    buttons: extern union {
        ulButtons: DWORD,
        data: extern struct {
            usButtonFlags: WORD,
            usButtonData: WORD,
        },
    },
    ulRawButtons: DWORD,
    lLastX: LONG,
    lLastY: LONG,
    ulExtraInformation: DWORD,
};

pub const RAWKEYBOARD = extern struct {
    MakeCode: WORD,
    Flags: WORD,
    Reserved: WORD,
    VKey: WORD,
    Message: UINT,
    ExtraInformation: DWORD,
};

pub const RAWHID = extern struct {
    dwSizeHid: DWORD,
    dwCount: DWORD,
    bRawData: [1]BYTE,
};

pub const RAWINPUT = extern struct {
    header: RAWINPUTHEADER,
    data: extern union {
        mouse: RAWMOUSE,
        keyboard: RAWKEYBOARD,
        hid: RAWHID,
    },
};

// Window class style.
pub const CS_HREDRAW: UINT = 0x0002;
pub const CS_VREDRAW: UINT = 0x0001;
pub const CS_OWNDC: UINT = 0x0020;

// Window styles.
pub const WS_OVERLAPPED: DWORD = 0x00000000;
pub const WS_CAPTION: DWORD = 0x00C00000;
pub const WS_SYSMENU: DWORD = 0x00080000;
pub const WS_THICKFRAME: DWORD = 0x00040000;
pub const WS_MINIMIZEBOX: DWORD = 0x00020000;
pub const WS_MAXIMIZEBOX: DWORD = 0x00010000;
pub const WS_POPUP: DWORD = 0x80000000;
pub const WS_VISIBLE: DWORD = 0x10000000;
pub const WS_CLIPCHILDREN: DWORD = 0x02000000;
pub const WS_OVERLAPPEDWINDOW: DWORD =
    WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
pub const WS_EX_APPWINDOW: DWORD = 0x00040000;
pub const WS_EX_NOREDIRECTIONBITMAP: DWORD = 0x00200000;

// Child EDIT control (the text-field overlay) styles.
pub const WS_CHILD: DWORD = 0x40000000;
pub const ES_LEFT: DWORD = 0x0000;
pub const ES_AUTOHSCROLL: DWORD = 0x0080;
pub const ES_PASSWORD: DWORD = 0x0020;
pub const ES_NUMBER: DWORD = 0x2000;

// EDIT/control messages + clipboard formats.
pub const WM_SETFONT: UINT = 0x0030;
pub const WM_CTLCOLOREDIT: UINT = 0x0133;
pub const EM_SETSEL: UINT = 0x00B1;
pub const EM_REPLACESEL: UINT = 0x00C2;
pub const EM_UNDO: UINT = 0x00C7;
pub const EM_SETWORDBREAKPROC: UINT = 0x00D0;
pub const EM_GETSEL: UINT = 0x00B0;
pub const EM_LIMITTEXT: UINT = 0x00C5;
pub const WM_SETTEXT: UINT = 0x000C;
pub const WM_LBUTTONDBLCLK: UINT = 0x0203;
pub const MK_LBUTTON: WPARAM = 0x0001;
pub const WM_CAPTURECHANGED: UINT = 0x0215;
pub const EM_SETPASSWORDCHAR: UINT = 0x00CC;
pub const CF_DIB: UINT = 8;
pub const CF_UNICODETEXT: UINT = 13;
pub const CF_DIBV5: UINT = 17;
pub const GMEM_MOVEABLE: UINT = 0x0002;

// ShowWindow commands.
pub const SW_HIDE: i32 = 0;
pub const SW_SHOWNORMAL: i32 = 1;
pub const SW_MAXIMIZE: i32 = 3;
pub const SW_SHOW: i32 = 5;
pub const SW_MINIMIZE: i32 = 6;
pub const SW_RESTORE: i32 = 9;

// SetWindowPos flags.
pub const SWP_NOSIZE: UINT = 0x0001;
pub const SWP_NOMOVE: UINT = 0x0002;
pub const SWP_NOZORDER: UINT = 0x0004;
pub const SWP_FRAMECHANGED: UINT = 0x0020;
pub const SWP_SHOWWINDOW: UINT = 0x0040;

pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));

// SetWindowLongPtr indices.
pub const GWLP_USERDATA: i32 = -21;
pub const GWLP_WNDPROC: i32 = -4;
pub const GWL_STYLE: i32 = -16;

// MonitorFromWindow: pick the monitor the window is mostly on.
pub const MONITOR_DEFAULTTONEAREST: DWORD = 0x00000002;
pub const MONITORINFO = extern struct {
    cbSize: DWORD,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: DWORD,
};
pub const MONITORINFOF_PRIMARY: DWORD = 0x00000001;

pub const MONITOR_DPI_TYPE = enum(UINT) {
    effective = 0,
    angular = 1,
    raw = 2,
};

// Window messages.
pub const WM_DESTROY: UINT = 0x0002;
pub const WM_SIZE: UINT = 0x0005;
pub const WM_ENTERSIZEMOVE: UINT = 0x0231;
pub const WM_EXITSIZEMOVE: UINT = 0x0232;
pub const WM_CLOSE: UINT = 0x0010;
pub const WM_QUIT: UINT = 0x0012;
pub const WM_ERASEBKGND: UINT = 0x0014;
pub const WM_ACTIVATE: UINT = 0x0006;
pub const WM_SETCURSOR: UINT = 0x0020;
pub const WM_SETTINGCHANGE: UINT = 0x001A;
pub const WM_TIMECHANGE: UINT = 0x001E;
pub const WM_GETMINMAXINFO: UINT = 0x0024;
pub const WM_SETFOCUS: UINT = 0x0007;
pub const WM_GETTEXT: UINT = 0x000D;
pub const WM_KILLFOCUS: UINT = 0x0008;
pub const WM_CONTEXTMENU: UINT = 0x007B;
pub const WM_DISPLAYCHANGE: UINT = 0x007E;
pub const WM_NCCALCSIZE: UINT = 0x0083;
pub const WM_NCHITTEST: UINT = 0x0084;
pub const WM_INPUT: UINT = 0x00FF;
pub const WM_MOUSEMOVE: UINT = 0x0200;
pub const WM_LBUTTONDOWN: UINT = 0x0201;
pub const WM_LBUTTONUP: UINT = 0x0202;
pub const WM_RBUTTONDOWN: UINT = 0x0204;
pub const WM_RBUTTONUP: UINT = 0x0205;
pub const WM_MBUTTONDOWN: UINT = 0x0207;
pub const WM_MBUTTONUP: UINT = 0x0208;
pub const WM_MOUSEWHEEL: UINT = 0x020A;
pub const WM_MOUSEHWHEEL: UINT = 0x020E;
pub const WM_MOUSELEAVE: UINT = 0x02A3;
pub const WM_NCMOUSEMOVE: UINT = 0x00A0;
pub const WM_NCLBUTTONDOWN: UINT = 0x00A1;
pub const WM_NCLBUTTONUP: UINT = 0x00A2;
pub const WM_NCMOUSELEAVE: UINT = 0x02A2;
pub const WM_KEYDOWN: UINT = 0x0100;
pub const WM_KEYUP: UINT = 0x0101;
pub const WM_CHAR: UINT = 0x0102;
pub const WM_DEADCHAR: UINT = 0x0103;
pub const WM_CUT: UINT = 0x0300;
pub const WM_COPY: UINT = 0x0301;
pub const WM_PASTE: UINT = 0x0302;
pub const WM_CLEAR: UINT = 0x0303;
pub const WM_UNDO: UINT = 0x0304;
pub const WM_IME_ENDCOMPOSITION: UINT = 0x010E;
pub const WM_IME_COMPOSITION: UINT = 0x010F;
pub const WM_SYSKEYDOWN: UINT = 0x0104;
pub const WM_SYSKEYUP: UINT = 0x0105;
pub const WM_DPICHANGED: UINT = 0x02E0;
pub const WM_TIMER: UINT = 0x0113;
// First message id free for application use; the vsync tick rides on it.
pub const WM_APP: UINT = 0x8000;

// Input-message ranges + PeekMessage flag, for draining queued input ahead of
// the vsync paint (a posted WM_VSYNC outranks input in GetMessage).
pub const WM_KEYFIRST: UINT = 0x0100;
pub const WM_KEYLAST: UINT = 0x0108;
pub const WM_NCMOUSEFIRST: UINT = 0x00A0;
pub const WM_NCMOUSELAST: UINT = 0x00A9;
pub const WM_MOUSEFIRST: UINT = 0x0200;
pub const WM_MOUSELAST: UINT = 0x020E;
pub const PM_NOREMOVE: UINT = 0x0000;
pub const PM_REMOVE: UINT = 0x0001;

// WM_ACTIVATE wParam.
pub const WA_INACTIVE: WPARAM = 0;

// WM_NCHITTEST results.
pub const HTNOWHERE: LRESULT = 0;
pub const HTTRANSPARENT: LRESULT = -1;
pub const HTCLIENT: LRESULT = 1;
pub const HTCAPTION: LRESULT = 2;
pub const HTMINBUTTON: LRESULT = 8;
pub const HTMAXBUTTON: LRESULT = 9;
pub const HTCLOSE: LRESULT = 20;
pub const HTLEFT: LRESULT = 10;
pub const HTRIGHT: LRESULT = 11;
pub const HTTOP: LRESULT = 12;
pub const HTTOPLEFT: LRESULT = 13;
pub const HTTOPRIGHT: LRESULT = 14;
pub const HTBOTTOM: LRESULT = 15;
pub const HTBOTTOMLEFT: LRESULT = 16;
pub const HTBOTTOMRIGHT: LRESULT = 17;

// TrackMouseEvent flags.
pub const TME_LEAVE: DWORD = 0x00000002;
pub const TME_NONCLIENT: DWORD = 0x00000010;

// Raw input constants.
pub const HID_USAGE_PAGE_GENERIC: WORD = 0x01;
pub const HID_USAGE_GENERIC_MOUSE: WORD = 0x02;
pub const HID_USAGE_GENERIC_KEYBOARD: WORD = 0x06;
pub const RID_INPUT: UINT = 0x10000003;
pub const RIM_TYPEMOUSE: DWORD = 0;
pub const RIM_TYPEKEYBOARD: DWORD = 1;
pub const RIM_TYPEHID: DWORD = 2;
pub const RAW_INPUT_ERROR: UINT = std.math.maxInt(UINT);
pub const MOUSE_MOVE_ABSOLUTE: WORD = 0x0001;
pub const RI_MOUSE_LEFT_BUTTON_DOWN: WORD = 0x0001;
pub const RI_MOUSE_LEFT_BUTTON_UP: WORD = 0x0002;
pub const RI_MOUSE_RIGHT_BUTTON_DOWN: WORD = 0x0004;
pub const RI_MOUSE_RIGHT_BUTTON_UP: WORD = 0x0008;
pub const RI_MOUSE_MIDDLE_BUTTON_DOWN: WORD = 0x0010;
pub const RI_MOUSE_MIDDLE_BUTTON_UP: WORD = 0x0020;
pub const RI_MOUSE_BUTTON_4_DOWN: WORD = 0x0040;
pub const RI_MOUSE_BUTTON_4_UP: WORD = 0x0080;
pub const RI_MOUSE_BUTTON_5_DOWN: WORD = 0x0100;
pub const RI_MOUSE_BUTTON_5_UP: WORD = 0x0200;
pub const RI_MOUSE_WHEEL: WORD = 0x0400;
pub const RI_MOUSE_HWHEEL: WORD = 0x0800;
pub const RI_KEY_BREAK: WORD = 0x0001;
pub const RI_KEY_E0: WORD = 0x0002;
pub const RI_KEY_E1: WORD = 0x0004;

// GetSystemMetrics indices for the maximize-inset frame padding.
pub const SM_CXFRAME: i32 = 32;
pub const SM_CYFRAME: i32 = 33;
pub const SM_CXPADDEDBORDER: i32 = 92;

// System cursors (LoadCursorW lpCursorName via MAKEINTRESOURCE).
pub const IDC_ARROW: u16 = 32512;
pub const IDC_IBEAM: u16 = 32513;
pub const IDC_SIZEWE: u16 = 32644;
pub const IDC_SIZENS: u16 = 32645;

// Virtual key codes used by the key decoder.
pub const VK_BACK: WPARAM = 0x08;
pub const VK_TAB: WPARAM = 0x09;
pub const VK_RETURN: WPARAM = 0x0D;
pub const VK_SHIFT: WPARAM = 0x10;
pub const VK_CONTROL: WPARAM = 0x11;
pub const VK_MENU: WPARAM = 0x12;
pub const VK_CAPITAL: WPARAM = 0x14;
pub const VK_ESCAPE: WPARAM = 0x1B;
pub const VK_PRIOR: WPARAM = 0x21;
pub const VK_NEXT: WPARAM = 0x22;
pub const VK_END: WPARAM = 0x23;
pub const VK_HOME: WPARAM = 0x24;
pub const VK_LEFT: WPARAM = 0x25;
pub const VK_UP: WPARAM = 0x26;
pub const VK_RIGHT: WPARAM = 0x27;
pub const VK_DOWN: WPARAM = 0x28;
pub const VK_DELETE: WPARAM = 0x2E;
pub const VK_LWIN: WPARAM = 0x5B;
pub const VK_RWIN: WPARAM = 0x5C;
pub const VK_LSHIFT: WPARAM = 0xA0;
pub const VK_RSHIFT: WPARAM = 0xA1;
pub const VK_LCONTROL: WPARAM = 0xA2;
pub const VK_RCONTROL: WPARAM = 0xA3;
pub const VK_LMENU: WPARAM = 0xA4;
pub const VK_RMENU: WPARAM = 0xA5;

// GetKeyState high bit = key down.
pub const KEY_DOWN_MASK: u16 = 0x8000;

pub const WHEEL_DELTA: f32 = 120.0;

// Per-Monitor-Aware v2: (DPI_AWARENESS_CONTEXT)-4.
pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: ?*anyopaque =
    @ptrFromInt(@as(usize, @bitCast(@as(isize, -4))));

pub const USER_DEFAULT_SCREEN_DPI: f32 = 96.0;

pub extern "kernel32" fn GetModuleHandleW(lpModuleName: ?LPCWSTR) callconv(.winapi) ?HINSTANCE;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
pub extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
pub extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateEventW(
    attrs: ?*anyopaque,
    manual_reset: BOOL,
    initial_state: BOOL,
    name: ?LPCWSTR,
) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn SetEvent(event: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForSingleObject(handle: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
pub const WAIT_OBJECT_0: DWORD = 0;
pub extern "kernel32" fn WaitForMultipleObjects(
    count: DWORD,
    handles: [*]const HANDLE,
    wait_all: BOOL,
    ms: DWORD,
) callconv(.winapi) DWORD;

// Native file dialogs (comdlg32). lpstrFilter is label/pattern pairs, each
// NUL-terminated, the whole list double-NUL-terminated.
pub const OPENFILENAMEW = extern struct {
    lStructSize: DWORD,
    hwndOwner: ?HWND,
    hInstance: ?HINSTANCE,
    lpstrFilter: ?[*:0]const u16,
    lpstrCustomFilter: ?[*]u16,
    nMaxCustFilter: DWORD,
    nFilterIndex: DWORD,
    lpstrFile: [*]u16,
    nMaxFile: DWORD,
    lpstrFileTitle: ?[*]u16,
    nMaxFileTitle: DWORD,
    lpstrInitialDir: ?[*:0]const u16,
    lpstrTitle: ?[*:0]const u16,
    Flags: DWORD,
    nFileOffset: u16,
    nFileExtension: u16,
    lpstrDefExt: ?[*:0]const u16,
    lCustData: LPARAM,
    lpfnHook: ?*anyopaque,
    lpTemplateName: ?[*:0]const u16,
    pvReserved: ?*anyopaque,
    dwReserved: DWORD,
    FlagsEx: DWORD,
};
pub const OFN_OVERWRITEPROMPT: DWORD = 0x0002;
pub const OFN_NOCHANGEDIR: DWORD = 0x0008;
pub const OFN_PATHMUSTEXIST: DWORD = 0x0800;
pub const OFN_FILEMUSTEXIST: DWORD = 0x1000;
pub extern "comdlg32" fn GetOpenFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) BOOL;
pub extern "comdlg32" fn GetSaveFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) BOOL;
pub extern "comdlg32" fn CommDlgExtendedError() callconv(.winapi) DWORD;

// Explorer file drop (WM_DROPFILES). DragQueryFileW with index 0xFFFFFFFF
// returns the file count; with a null buffer, the required length for a file.
pub const WM_DROPFILES: UINT = 0x0233;
pub const HDROP = *opaque {};
pub extern "shell32" fn DragAcceptFiles(hwnd: HWND, accept: BOOL) callconv(.winapi) void;
pub extern "shell32" fn DragQueryFileW(
    hdrop: HDROP,
    index: UINT,
    file: ?[*]u16,
    cch: UINT,
) callconv(.winapi) UINT;
pub extern "shell32" fn DragQueryPoint(hdrop: HDROP, pt: *POINT) callconv(.winapi) BOOL;
pub extern "shell32" fn DragFinish(hdrop: HDROP) callconv(.winapi) void;
// Idle-sleep inhibitor: ES_CONTINUOUS holds the state until the next call, the
// DISPLAY/SYSTEM bits keep the screen + machine awake.
pub const ES_CONTINUOUS: u32 = 0x80000000;
pub const ES_SYSTEM_REQUIRED: u32 = 0x00000001;
pub const ES_DISPLAY_REQUIRED: u32 = 0x00000002;
pub extern "kernel32" fn SetThreadExecutionState(flags: u32) callconv(.winapi) u32;
pub extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?HMODULE;
pub extern "kernel32" fn GetProcAddress(
    module: HMODULE,
    name: [*:0]const u8,
) callconv(.winapi) ?*anyopaque;

pub extern "user32" fn RegisterClassExW(cls: *const WNDCLASSEXW) callconv(.winapi) ATOM;
pub extern "user32" fn CreateWindowExW(
    ex_style: DWORD,
    class_name: LPCWSTR,
    window_name: LPCWSTR,
    style: DWORD,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    parent: ?HWND,
    menu: ?HMENU,
    instance: ?HINSTANCE,
    param: ?*anyopaque,
) callconv(.winapi) ?HWND;
pub extern "user32" fn DefWindowProcW(
    hwnd: HWND,
    msg: UINT,
    w: WPARAM,
    l: LPARAM,
) callconv(.winapi) LRESULT;
pub extern "user32" fn DestroyWindow(hwnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn SystemParametersInfoW(
    action: u32,
    param: u32,
    value: ?*anyopaque,
    win_ini: u32,
) callconv(.winapi) BOOL;
pub extern "user32" fn ShowWindow(hwnd: HWND, cmd: i32) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowPos(
    hwnd: HWND,
    after: ?HWND,
    x: i32,
    y: i32,
    cx: i32,
    cy: i32,
    flags: UINT,
) callconv(.winapi) BOOL;
pub extern "user32" fn UpdateWindow(hwnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetMessageW(
    msg: *MSG,
    hwnd: ?HWND,
    min: UINT,
    max: UINT,
) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(msg: *const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(msg: *const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn PostQuitMessage(code: i32) callconv(.winapi) void;
pub extern "user32" fn PostThreadMessageW(
    thread: DWORD,
    msg: UINT,
    w: WPARAM,
    l: LPARAM,
) callconv(.winapi) BOOL;
// WM_TIMER is delivered inside the Win32 modal size/move loop whenever the input
// burst pauses, which makes it the standard vehicle for repainting during a live
// resize. The callback stays null; the timer id is dispatched through wnd_proc.
pub extern "user32" fn SetTimer(
    hwnd: ?HWND,
    id: usize,
    elapse_ms: UINT,
    callback: ?*const anyopaque,
) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(hwnd: ?HWND, id: usize) callconv(.winapi) BOOL;
pub extern "user32" fn GetClientRect(hwnd: HWND, rect: *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowRect(hwnd: HWND, rect: *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn MonitorFromWindow(hwnd: HWND, flags: DWORD) callconv(.winapi) ?HMONITOR;
pub extern "user32" fn EnumDisplayMonitors(
    hdc: ?HDC,
    clip: ?*const RECT,
    proc: MONITORENUMPROC,
    data: LPARAM,
) callconv(.winapi) BOOL;
pub extern "user32" fn GetMonitorInfoW(
    monitor: HMONITOR,
    info: *MONITORINFO,
) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowLongPtrW(
    hwnd: HWND,
    index: i32,
    value: isize,
) callconv(.winapi) isize;
pub extern "user32" fn GetWindowLongPtrW(hwnd: HWND, index: i32) callconv(.winapi) isize;
pub extern "user32" fn CallWindowProcW(
    prev: WNDPROC,
    hwnd: HWND,
    msg: UINT,
    w: WPARAM,
    l: LPARAM,
) callconv(.winapi) LRESULT;
pub extern "user32" fn LoadCursorW(
    instance: ?HINSTANCE,
    name: ResourceName,
) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn LoadIconW(instance: ?HINSTANCE, name: ResourceName) callconv(.winapi) ?HICON;
pub extern "user32" fn SetCursor(cursor: ?HCURSOR) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn ShowCursor(show: BOOL) callconv(.winapi) i32;
pub extern "user32" fn SetForegroundWindow(hwnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
pub extern "user32" fn SetFocus(hwnd: ?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetParent(hwnd: HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
pub extern "user32" fn SetCapture(hwnd: HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
pub extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
pub extern "user32" fn SetParent(child: HWND, parent: ?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetDpiForWindow(hwnd: HWND) callconv(.winapi) UINT;
pub extern "user32" fn SetProcessDpiAwarenessContext(value: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "user32" fn ScreenToClient(hwnd: HWND, pt: *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn ClientToScreen(hwnd: HWND, pt: *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetCaretPos(pt: *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetCursorPos(pt: *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn ClipCursor(rect: ?*const RECT) callconv(.winapi) BOOL;
pub extern "user32" fn TrackMouseEvent(ev: *TRACKMOUSEEVENT) callconv(.winapi) BOOL;
pub extern "user32" fn RegisterRawInputDevices(
    devices: [*]const RAWINPUTDEVICE,
    count: UINT,
    size: UINT,
) callconv(.winapi) BOOL;
pub extern "user32" fn GetRawInputData(
    input: HRAWINPUT,
    command: UINT,
    data: ?*anyopaque,
    size: *UINT,
    header_size: UINT,
) callconv(.winapi) UINT;
pub extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;
pub extern "user32" fn GetSystemMetrics(index: i32) callconv(.winapi) i32;
pub extern "user32" fn IsZoomed(hwnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn IsIconic(hwnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn PeekMessageW(
    msg: *MSG,
    hwnd: ?HWND,
    min: UINT,
    max: UINT,
    remove: UINT,
) callconv(.winapi) BOOL;

pub extern "user32" fn SetWindowTextW(hwnd: HWND, text: LPCWSTR) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowTextW(hwnd: HWND, buf: LPWSTR, max: i32) callconv(.winapi) i32;
pub extern "user32" fn PostMessageW(
    hwnd: ?HWND,
    msg: UINT,
    w: WPARAM,
    l: LPARAM,
) callconv(.winapi) BOOL;
pub extern "user32" fn SendMessageW(
    hwnd: HWND,
    msg: UINT,
    w: WPARAM,
    l: LPARAM,
) callconv(.winapi) LRESULT;
pub extern "user32" fn OpenClipboard(owner: ?HWND) callconv(.winapi) BOOL;
pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn GetClipboardData(format: UINT) callconv(.winapi) ?HGLOBAL;
pub extern "user32" fn SetClipboardData(format: UINT, mem: HGLOBAL) callconv(.winapi) ?HGLOBAL;
pub extern "user32" fn IsClipboardFormatAvailable(format: UINT) callconv(.winapi) BOOL;
pub extern "user32" fn EnumClipboardFormats(format: UINT) callconv(.winapi) UINT;
pub extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) UINT;
pub extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) DWORD;

pub extern "kernel32" fn GlobalAlloc(flags: UINT, bytes: usize) callconv(.winapi) ?HGLOBAL;
pub extern "kernel32" fn GlobalLock(mem: HGLOBAL) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(mem: HGLOBAL) callconv(.winapi) BOOL;
pub extern "kernel32" fn GlobalFree(mem: HGLOBAL) callconv(.winapi) ?HGLOBAL;
pub extern "kernel32" fn GlobalSize(mem: HGLOBAL) callconv(.winapi) usize;

pub extern "gdi32" fn CreateSolidBrush(color: COLORREF) callconv(.winapi) ?HBRUSH;
pub extern "gdi32" fn SetTextColor(hdc: HDC, color: COLORREF) callconv(.winapi) COLORREF;
pub extern "gdi32" fn SetBkColor(hdc: HDC, color: COLORREF) callconv(.winapi) COLORREF;
pub extern "gdi32" fn DeleteObject(obj: HGDIOBJ) callconv(.winapi) BOOL;
pub const FR_PRIVATE: DWORD = 0x10;
pub const DEFAULT_CHARSET: DWORD = 1;
pub extern "gdi32" fn AddFontResourceExW(
    name: LPCWSTR,
    flags: DWORD,
    reserved: ?*anyopaque,
) callconv(.winapi) i32;
pub extern "gdi32" fn CreateRectRgn(l: i32, t: i32, r: i32, b: i32) callconv(.winapi) ?HGDIOBJ;
pub extern "user32" fn SetWindowRgn(hwnd: HWND, region: ?HGDIOBJ, redraw: BOOL) callconv(.winapi) i32;
pub extern "gdi32" fn CreateFontW(
    height: i32,
    width: i32,
    escapement: i32,
    orientation: i32,
    weight: i32,
    italic: DWORD,
    underline: DWORD,
    strikeout: DWORD,
    charset: DWORD,
    out_precision: DWORD,
    clip_precision: DWORD,
    quality: DWORD,
    pitch_and_family: DWORD,
    face: LPCWSTR,
) callconv(.winapi) ?HFONT;

pub extern "dwmapi" fn DwmFlush() callconv(.winapi) HRESULT;
pub extern "shcore" fn GetDpiForMonitor(
    monitor: HMONITOR,
    dpi_type: MONITOR_DPI_TYPE,
    dpi_x: *UINT,
    dpi_y: *UINT,
) callconv(.winapi) HRESULT;
pub extern "dwmapi" fn DwmSetWindowAttribute(
    hwnd: HWND,
    attr: DWORD,
    value: *const anyopaque,
    size: DWORD,
) callconv(.winapi) HRESULT;
// Win11 DWM attributes: round the corners + tint the 1px window border.
pub const DWMWA_WINDOW_CORNER_PREFERENCE: DWORD = 33;
pub const DWMWA_BORDER_COLOR: DWORD = 34;
pub const DWMWCP_ROUND: u32 = 2;

// COLORREF byte order is BGR (0x00BBGGRR), not RGB.
pub fn rgb_to_colorref(r: f32, g: f32, b: f32) COLORREF {
    const ri: u32 = @intFromFloat(@max(0.0, @min(1.0, r)) * 255.0);
    const gi: u32 = @intFromFloat(@max(0.0, @min(1.0, g)) * 255.0);
    const bi: u32 = @intFromFloat(@max(0.0, @min(1.0, b)) * 255.0);
    return ri | (gi << 8) | (bi << 16);
}

// A resource's name: a string, or a number in the pointer's place (MAKEINTRESOURCE). A number
// may be odd, so the pointer claims no alignment: as an aligned one, id 1 or IDC_SIZENS (32645)
// is a safety panic.
pub const ResourceName = [*:0]align(1) const u16;

pub fn make_int_resource(id: u16) ResourceName {
    std.debug.assert(id != 0);
    return @ptrFromInt(@as(usize, id));
}

// Comptime UTF-8 to UTF-16LE literal for class/window names passed to the W APIs.
pub fn L(comptime s: []const u8) LPCWSTR {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

pub inline fn get_x_lparam(l: LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(l)) & 0xFFFF))));
}

pub inline fn get_y_lparam(l: LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate((@as(usize, @bitCast(l)) >> 16) & 0xFFFF))));
}

// WM_MOUSEWHEEL packs the signed wheel delta in the high word of wParam.
pub inline fn get_wheel_delta_wparam(w: WPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate((w >> 16) & 0xFFFF))));
}
