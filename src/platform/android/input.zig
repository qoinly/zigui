// Touch input. The framework hands an AInputQueue on onInputQueueCreated;
// attaching it to the main thread's ALooper with a callback drains events as the
// looper runs (the same thread the paint loop and Choreographer live on, so the
// dispatch into the PaintContext needs no synchronization).
//
// A single touch maps onto the pointer dispatch the paint loop already registered
// (custom_shell.mouse_dispatch): down -> on_down (which hit-tests and fires the
// click, the desktop press semantics), up -> on_up then on_exit (touch has no
// hover, so clear the inside state the down set), cancel -> on_exit then on_up (the
// order that tells the paint loop the touch was taken away, not released). A move
// routes through the separate touch-move handler instead, which scrolls the region
// under the finger or drags a press-captured control. Event coordinates are surface pixels; divide
// by the surface scale to reach points. Multi-touch, hover, right-click, and the
// wheel have no touch analogue.

const std = @import("std");
const native = @import("native.zig");
const custom_shell = @import("custom_shell.zig");
const display_link = @import("display_link.zig");
const a11y = @import("semantics_bridge.zig");

pub fn on_queue_created(queue: *native.AInputQueue) void {
    std.debug.assert(@intFromPtr(queue) != 0);
    const looper = native.ALooper_forThread() orelse return; // no looper, no input
    // ident is ignored when a callback is supplied; the callback drains the queue,
    // which carries the queue back as its data arg (no global needed).
    native.AInputQueue_attachLooper(queue, looper, 1, drain, @ptrCast(queue));
}

pub fn on_queue_destroyed(queue: *native.AInputQueue) void {
    std.debug.assert(@intFromPtr(queue) != 0);
    native.AInputQueue_detachLooper(queue);
}

// One looper wake drains a finite burst; cap it the way the x11 backend caps its
// own event drain.
const MAX_DRAIN: u32 = 4096;

// The looper calls this when the queue has events; return 1 to stay registered.
fn drain(fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = events;
    const queue: *native.AInputQueue = @ptrCast(@alignCast(data orelse return 1));
    display_link.wake_any(); // an idle-paused loop draws this input's frame
    var event: *native.AInputEvent = undefined;
    var guard: u32 = 0;
    while (native.AInputQueue_getEvent(queue, &event) >= 0) : (guard += 1) {
        std.debug.assert(guard < MAX_DRAIN); // a wake's drain is always finite
        // A multi-line editor's editing keys go straight to it. The IME would only hand them
        // back (a soft keyboard sends Backspace and Enter as key events), seconds later.
        if (editing_key(event)) {
            native.AInputQueue_finishEvent(queue, event, 1);
            continue;
        }
        // A nonzero pre-dispatch means the queue will redeliver it (e.g. a key to
        // the IME); do not finish it here.
        if (native.AInputQueue_preDispatchEvent(queue, event) != 0) continue;
        const handled = dispatch(event);
        native.AInputQueue_finishEvent(queue, event, @intFromBool(handled));
    }
    std.debug.assert(guard <= MAX_DRAIN);
    return 1;
}

// While a multi-line editor holds the keyboard, turn an editing key into the editor's key
// event. Returns whether the key was one (both its down and up are then consumed).
fn editing_key(event: *native.AInputEvent) bool {
    if (native.AInputEvent_getType(event) != native.AINPUT_EVENT_TYPE_KEY) return false;
    if (!custom_shell.text_delta_active()) return false;
    const code: custom_shell.KeyCode = switch (native.AKeyEvent_getKeyCode(event)) {
        native.AKEYCODE_DEL => .backspace,
        native.AKEYCODE_FORWARD_DEL => .delete_fwd,
        native.AKEYCODE_ENTER, native.AKEYCODE_NUMPAD_ENTER => .enter,
        native.AKEYCODE_TAB => .tab,
        native.AKEYCODE_DPAD_LEFT => .left,
        native.AKEYCODE_DPAD_RIGHT => .right,
        native.AKEYCODE_DPAD_UP => .up,
        native.AKEYCODE_DPAD_DOWN => .down,
        native.AKEYCODE_MOVE_HOME => .home,
        native.AKEYCODE_MOVE_END => .end,
        native.AKEYCODE_PAGE_UP => .page_up,
        native.AKEYCODE_PAGE_DOWN => .page_down,
        else => return false,
    };
    if (native.AKeyEvent_getAction(event) != native.AKEY_EVENT_ACTION_DOWN) return true;
    const d = custom_shell.mouse_dispatch() orelse return true;
    const meta = native.AKeyEvent_getMetaState(event);
    d.on_key(d.ctx, .{ .code = code, .mods = .{
        .shift = meta & native.AMETA_SHIFT_ON != 0,
        .alt = meta & native.AMETA_ALT_ON != 0,
        .ctrl = meta & native.AMETA_CTRL_ON != 0,
    } });
    return true;
}

// An event time (nanoseconds) in seconds. Only differences are used, so the clock's origin
// does not matter.
fn seconds(ns: i64) f64 {
    std.debug.assert(ns >= 0);
    return @as(f64, @floatFromInt(ns)) * 1e-9;
}

fn sample(phase: custom_shell.TouchPhase, t: f64, x: f32, y: f32) void {
    const s = custom_shell.touch_sample() orelse return;
    s.cb(s.ctx, phase, t, x, y);
}

// The moves Android batched into this event since the last one, oldest first: the fling's
// velocity reads them, as VelocityTracker does, not just the newest; past HISTORY_MAX, the
// newest of them, which are the ones the velocity is read from.
const HISTORY_MAX: usize = 64;
fn sample_history(event: *native.AInputEvent, scale: f32) void {
    std.debug.assert(scale >= 1);
    const n = native.AMotionEvent_getHistorySize(event);
    const first = n -| HISTORY_MAX;
    std.debug.assert(n - first <= HISTORY_MAX);
    for (first..n) |h| {
        const ht = seconds(native.AMotionEvent_getHistoricalEventTime(event, h));
        const hx = native.AMotionEvent_getHistoricalX(event, 0, h) / scale;
        const hy = native.AMotionEvent_getHistoricalY(event, 0, h) / scale;
        sample(.move, ht, hx, hy);
    }
}

fn dispatch(event: *native.AInputEvent) bool {
    const etype = native.AInputEvent_getType(event);
    std.debug.assert(etype > 0);
    // Keys stay unhandled so Back reaches the activity's back callback exactly once, on its
    // key up. Taking the key down here as well would pop two routes for one press.
    if (etype != native.AINPUT_EVENT_TYPE_MOTION) return false;
    const d = custom_shell.mouse_dispatch() orelse return false;
    const scale = custom_shell.surface_scale();
    std.debug.assert(scale >= 1);
    const x = native.AMotionEvent_getX(event, 0) / scale;
    const y = native.AMotionEvent_getY(event, 0) / scale;
    const t = seconds(native.AMotionEvent_getEventTime(event));
    switch (native.AMotionEvent_getAction(event) & native.AMOTION_EVENT_ACTION_MASK) {
        native.AMOTION_EVENT_ACTION_DOWN => {
            d.on_down(d.ctx, x, y);
            sample(.down, t, x, y);
        },
        // Unlike the desktop on_drag, a touch move arbitrates scroll vs captured drag.
        native.AMOTION_EVENT_ACTION_MOVE => {
            sample_history(event, scale);
            sample(.move, t, x, y);
            if (custom_shell.touch_move()) |tm| tm.cb(tm.ctx, x, y);
        },
        native.AMOTION_EVENT_ACTION_UP => {
            sample(.up, t, x, y); // before the release, which reads the velocity
            d.on_up(d.ctx);
            d.on_exit(d.ctx); // no hover on touch: clear the inside state down set
        },
        native.AMOTION_EVENT_ACTION_CANCEL => {
            sample(.cancel, t, x, y);
            d.on_exit(d.ctx); // first, so the pending tap drops (a cancel is not a release)
            d.on_up(d.ctx);
        },
        // A finger exploring the screen under TalkBack: the element under it is read.
        native.AMOTION_EVENT_ACTION_HOVER_ENTER,
        native.AMOTION_EVENT_ACTION_HOVER_MOVE,
        => return a11y.hover(x, y, false),
        native.AMOTION_EVENT_ACTION_HOVER_EXIT => return a11y.hover(x, y, true),
        native.AMOTION_EVENT_ACTION_POINTER_DOWN, native.AMOTION_EVENT_ACTION_POINTER_UP => {
            sample(.pointer, t, x, y);
            return false; // no single-pointer map otherwise
        },
        else => return false,
    }
    return true;
}
