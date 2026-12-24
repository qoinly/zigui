// Page-route navigation. The route stack is plain app state (immediate mode: UI
// is a function of state, so a stack is just data); the app owns the route->view
// dispatch while this file owns the stack ops and the back request every bar's
// back button raises. The bars themselves are
// per design language (material.app_bar, cupertino.nav_bar). The platform Back /
// desktop Esc -> pop wiring lives in the paint loop (PaintContext.take_back) + the
// facade handle_back.
//
// Navigation carries data both ways, the startActivity/onActivityResult shape: a
// push hands the new page a byte payload (its args, an intent's extras), and a page
// stages a result that pop delivers once to the parent (setResult). Both are inline
// fixed storage, so the whole stack stays allocation-free.

const std = @import("std");
const custom_paint = @import("../window/paint.zig");

// Per-entry byte cap for a route id and its title; a stack is a handful of short
// routes, so fixed inline storage keeps NavStack allocation-free.
pub const ROUTE_MAX: usize = 64;
pub const DEPTH_MAX: usize = 12;

// Per-entry byte cap for a forward payload (push args) and a returned result; a
// hard cap rather than truncation, so a caller never silently loses data.
pub const ARG_MAX: usize = 256;

pub const NavStack = struct {
    routes: [DEPTH_MAX][ROUTE_MAX]u8 = undefined,
    route_lens: [DEPTH_MAX]usize = undefined,
    titles: [DEPTH_MAX][ROUTE_MAX]u8 = undefined,
    title_lens: [DEPTH_MAX]usize = undefined,
    // The forward payload each entry was pushed with (its args / intent extras).
    args: [DEPTH_MAX][ARG_MAX]u8 = undefined,
    arg_lens: [DEPTH_MAX]usize = undefined,
    // The result an entry staged for its parent (setResult); 0 len = none staged.
    results: [DEPTH_MAX][ARG_MAX]u8 = undefined,
    result_lens: [DEPTH_MAX]usize = undefined,
    depth: usize = 0, // 0 until the first go/push seeds the root
    // The result a pop handed back, awaiting the parent's one take_result.
    result_out: [ARG_MAX]u8 = undefined,
    result_out_len: usize = 0,
    result_out_valid: bool = false,

    // Slide transition: a brief animated push/pop. `top` is always the destination;
    // these hold the other page (push: the parent left behind; pop: the popped page)
    // so the navigator can build both during the slide. All inline - no allocation.
    trans_active: bool = false,
    trans_pop: bool = false, // direction: false = push (new slides in from the right)
    trans_start: f64 = -1, // paint.now_s when the slide began; < 0 = not yet stamped
    trans_route: [ROUTE_MAX]u8 = undefined,
    trans_route_len: usize = 0,
    trans_title: [ROUTE_MAX]u8 = undefined,
    trans_title_len: usize = 0,
    trans_args: [ARG_MAX]u8 = undefined,
    trans_arg_len: usize = 0,
    // While true, current()/current_title()/current_args() return the transition's
    // from-page; the navigator flips it around building the leaving page.
    build_from: bool = false,
    // A pop handed over from a back swipe starts this far along (0..1), where the finger
    // let go, instead of from the top page fully shown.
    trans_from: f32 = 0,
    // A pop handed over from Android's predictive back gesture: the leaving page's transform as
    // the gesture left it (its eased progress, edge and vertical pull), carried on to the exit.
    trans_peek: ?Peek = null,
    // This stack drew the gesture's peek last frame, so a pop that commits it leaves from there.
    peeked: bool = false,

    // The interactive back swipe (iOS): the finger drags the top page right over its
    // parent; a release past half the width, or a flick, pops, else it springs back.
    swipe: Swipe = .{},
    // Set by handle_back for the frame: no overlay holds Back, so the page may offer the
    // swipe. nav_page clears it.
    back_ok: bool = false,
    // While true, current()/current_title()/current_args() return the parent of the top
    // page; the navigator flips it around building the page under the swipe.
    build_parent: bool = false,
    // Set while the navigator builds a page under another (see above()).
    above_on: bool = false,
    above_route: []const u8 = "",
    above_shown: f32 = 0,

    // Flat replace (reset to a single root entry). A reseeded root has no parent to
    // receive a result, so any pending one is dropped.
    pub fn go(self: *NavStack, route: []const u8, title: []const u8) void {
        std.debug.assert(route.len > 0); // a route id is never empty
        std.debug.assert(title.len > 0);
        self.depth = 0;
        self.result_out_valid = false;
        self.trans_active = false; // a flat replace cancels any mid-flight slide
        self.build_from = false;
        self.build_parent = false;
        self.swipe = .{ .ignore = self.swipe.on or self.swipe.ignore };
        self.push(route, title);
        std.debug.assert(self.depth == 1); // go always leaves exactly the root
    }

    // Push a route with no payload (the plain detail-page move).
    pub fn push(self: *NavStack, route: []const u8, title: []const u8) void {
        std.debug.assert(route.len > 0);
        std.debug.assert(title.len > 0);
        self.push_with(route, title, "");
    }

    // Push a route carrying a forward payload (startActivity with extras); the new
    // page reads it via current_args. A full stack is a no-op, not an overflow.
    pub fn push_with(
        self: *NavStack,
        route: []const u8,
        title: []const u8,
        data: []const u8,
    ) void {
        std.debug.assert(route.len > 0);
        std.debug.assert(title.len > 0);
        std.debug.assert(data.len <= ARG_MAX); // a payload must fit the entry
        if (self.depth >= DEPTH_MAX) return;
        if (self.depth >= 1) self.begin_transition(false); // slide the new page in
        set_str(&self.routes[self.depth], &self.route_lens[self.depth], route);
        set_str(&self.titles[self.depth], &self.title_lens[self.depth], title);
        store_bytes(&self.args[self.depth], &self.arg_lens[self.depth], data);
        self.result_lens[self.depth] = 0; // a fresh entry has staged no result
        self.depth += 1;
        std.debug.assert(self.arg_lens[self.depth - 1] == data.len); // full payload stored
    }

    // Pop back one level; the root never pops (Back at the root backgrounds the app).
    // A staged result on the popped entry is delivered to the parent's take_result.
    pub fn pop(self: *NavStack) void {
        std.debug.assert(self.depth <= DEPTH_MAX); // the stack never overflows its storage
        const before = self.depth;
        if (self.depth > 1) {
            self.begin_transition(true); // slide the popped page out
            const top = self.depth - 1;
            if (self.result_lens[top] > 0) {
                const staged = self.results[top][0..self.result_lens[top]];
                store_bytes(&self.result_out, &self.result_out_len, staged);
                self.result_out_valid = true;
            }
            self.depth -= 1;
        }
        std.debug.assert(self.depth == before or self.depth + 1 == before); // at most one level
    }

    // Stage a result for the current page's parent (setResult); pop delivers it.
    pub fn set_result(self: *NavStack, data: []const u8) void {
        std.debug.assert(self.depth > 0); // a result needs a live page to stage on
        std.debug.assert(data.len <= ARG_MAX);
        const i = self.depth - 1;
        store_bytes(&self.results[i], &self.result_lens[i], data);
        std.debug.assert(self.result_lens[i] == data.len); // the full result was staged
    }

    // The parent reads a just-returned result exactly once (onActivityResult); the
    // slice points into the stack, so copy it before the next pop. Null = none.
    pub fn take_result(self: *NavStack) ?[]const u8 {
        if (!self.result_out_valid) return null;
        std.debug.assert(self.result_out_len <= ARG_MAX);
        self.result_out_valid = false;
        return self.result_out[0..self.result_out_len];
    }

    pub fn current(self: *const NavStack) []const u8 {
        std.debug.assert(self.depth <= DEPTH_MAX);
        if (self.build_from and self.trans_active) return self.trans_route[0..self.trans_route_len];
        if (self.depth == 0) return "";
        const i = self.shown_index();
        std.debug.assert(self.route_lens[i] <= ROUTE_MAX); // the slice stays inside the entry
        return self.routes[i][0..self.route_lens[i]];
    }

    pub fn current_title(self: *const NavStack) []const u8 {
        std.debug.assert(self.depth <= DEPTH_MAX);
        if (self.build_from and self.trans_active) return self.trans_title[0..self.trans_title_len];
        if (self.depth == 0) return "";
        const i = self.shown_index();
        std.debug.assert(self.title_lens[i] <= ROUTE_MAX);
        return self.titles[i][0..self.title_lens[i]];
    }

    // The forward payload the current page was pushed with (its intent extras).
    pub fn current_args(self: *const NavStack) []const u8 {
        std.debug.assert(self.depth <= DEPTH_MAX);
        if (self.build_from and self.trans_active) return self.trans_args[0..self.trans_arg_len];
        if (self.depth == 0) return "";
        const i = self.shown_index();
        std.debug.assert(self.arg_lens[i] <= ARG_MAX);
        return self.args[i][0..self.arg_lens[i]];
    }

    // The depth of the page being built (1 = the root): the top's, the parent's under a back
    // swipe, or the leaving page's during a push or pop. A page that looks different at the
    // root (a large title, the tab bar) reads this rather than `depth`.
    pub fn current_depth(self: *const NavStack) usize {
        std.debug.assert(self.depth <= DEPTH_MAX);
        std.debug.assert(!(self.build_from and self.build_parent));
        if (self.build_from and self.trans_active) {
            return if (self.trans_pop) self.depth + 1 else self.depth -| 1;
        }
        if (self.build_parent and self.depth > 1) return self.depth - 1;
        return self.depth;
    }

    // While the dispatch builds the page under another (a back swipe, a push or a pop):
    // the page above it and how much of it shows (0..1). The row that opened that page
    // stays selected, fading with it, as an iOS list's does. Null for the top page.
    pub fn above(self: *const NavStack) ?Above {
        std.debug.assert(self.above_shown >= 0);
        std.debug.assert(self.above_shown <= 1);
        if (!self.above_on) return null;
        return .{ .route = self.above_route, .shown = self.above_shown };
    }

    // The entry the current_* accessors read: the top, or its parent while the page under
    // a back swipe is being built.
    fn shown_index(self: *const NavStack) usize {
        std.debug.assert(self.depth > 0);
        std.debug.assert(self.depth <= DEPTH_MAX);
        if (self.build_parent and self.depth > 1) return self.depth - 2;
        return self.depth - 1;
    }

    // Capture the live top as the transition's from-page (push: the parent being left;
    // pop: the page being popped), so the navigator can build both during the slide.
    fn begin_transition(self: *NavStack, is_pop: bool) void {
        std.debug.assert(self.depth > 0); // a transition captures a live page
        const i = self.depth - 1;
        self.trans_active = true;
        self.trans_pop = is_pop;
        self.trans_start = -1; // stamped on the first render frame
        self.trans_from = 0; // a swipe's hand-over sets its own start after the pop
        self.trans_peek = null; // and a predictive back's
        // Any push or pop ends a swipe. A finger still down stays ignored until it lifts, so
        // it cannot start dragging the next page without a fresh claim.
        self.swipe = .{ .ignore = self.swipe.on or self.swipe.ignore };
        self.build_parent = false;
        set_str(&self.trans_route, &self.trans_route_len, self.routes[i][0..self.route_lens[i]]);
        set_str(&self.trans_title, &self.trans_title_len, self.titles[i][0..self.title_lens[i]]);
        store_bytes(&self.trans_args, &self.trans_arg_len, self.args[i][0..self.arg_lens[i]]);
    }
};

pub const Above = struct {
    route: []const u8,
    shown: f32,
};

pub const Swipe = struct {
    on: bool = false, // following the finger
    x0: f32 = 0, // where the finger went down
    dx: f32 = 0, // how far right it has dragged
    released: bool = false, // let go; the next frame decides pop or spring back
    vel: f32 = 0,
    last_dx: f32 = 0,
    last_t: f64 = -1, // the frame time of the last tracked move; < 0 = none yet
    settling: bool = false, // springing back after a short release
    settle_from: f32 = 0, // the top page's shown fraction when the spring began
    settle_t0: f64 = 0,
    shown: f32 = 1, // the top page's shown fraction as last drawn
    width: f32 = 0, // the page width as last drawn
    ignore: bool = false, // a push or pop cut the swipe short: drop moves until the lift
    cancelled: bool = false, // the system took the touch away: spring back, never pop
};

// The back swipe's press and drags, from the paint loop's claim: the top page follows the
// finger rightward only.
pub fn swipe_point(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = y;
    const st: *NavStack = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.depth <= DEPTH_MAX);
    std.debug.assert(!std.math.isNan(x));
    if (st.trans_active or st.depth < 2 or st.swipe.ignore) return;
    if (!st.swipe.on) {
        // Caught while springing back: carry on from where the page is, not from shown.
        const dx = (1 - st.swipe.shown) * st.swipe.width;
        st.swipe = .{ .on = true, .x0 = x - dx, .dx = dx };
        return;
    }
    // A re-grab starts part way, so the finger could carry the page past the screen.
    const most = if (st.swipe.width > 0) st.swipe.width else std.math.inf(f32);
    st.swipe.dx = std.math.clamp(x - st.swipe.x0, 0, most);
}

// The system took the touch away mid-swipe (an alert, a system gesture): UIKit springs the
// page back rather than finishing the pop, whatever the distance or speed.
pub fn swipe_cancel(ctx: ?*anyopaque) void {
    const st: *NavStack = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.depth <= DEPTH_MAX);
    std.debug.assert(st.swipe.dx >= 0);
    st.swipe.ignore = false;
    if (!st.swipe.on) return;
    st.swipe.on = false;
    st.swipe.released = true;
    st.swipe.cancelled = true;
}

pub fn swipe_end(ctx: ?*anyopaque) void {
    const st: *NavStack = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.depth <= DEPTH_MAX);
    std.debug.assert(st.swipe.dx >= 0);
    st.swipe.ignore = false; // the finger is up: the next claim may start a swipe
    if (!st.swipe.on) return;
    st.swipe.on = false;
    st.swipe.released = true;
}

fn set_str(buf: *[ROUTE_MAX]u8, len: *usize, s: []const u8) void {
    std.debug.assert(s.len > 0); // a route/title segment is never empty
    const n = @min(s.len, ROUTE_MAX);
    @memcpy(buf[0..n], s[0..n]);
    len.* = n;
}

fn store_bytes(buf: []u8, len: *usize, s: []const u8) void {
    std.debug.assert(buf.len > 0); // the entry has storage to copy into
    const n = @min(s.len, buf.len);
    @memcpy(buf[0..n], s[0..n]);
    len.* = n;
}

// The back-chevron tap funnels through the same back request as Esc / the Android
// Back button (handle_back pops on it), so a navigator needs no per-bar callback.
pub fn request_back(ctx: ?*anyopaque) void {
    std.debug.assert(ctx != null); // the hitbox always carries the PaintContext
    const p: *custom_paint.PaintContext = @ptrCast(@alignCast(ctx.?));
    p.back_pressed = true;
    p.request_redraw();
}

test "navigator: a back swipe tracks the finger and the depth each page is built at" {
    var nav: NavStack = .{};
    nav.go("root", "Root");
    nav.push("detail", "Detail");
    nav.trans_active = false; // as if the push slide had settled
    try std.testing.expect(nav.current_depth() == 2);
    swipe_point(&nav, 40, 300);
    swipe_point(&nav, 150, 305);
    swipe_point(&nav, 20, 305); // leftward past the start stays at 0
    try std.testing.expect(nav.swipe.dx == 0);
    swipe_point(&nav, 240, 305);
    try std.testing.expect(nav.swipe.dx == 200);
    nav.swipe.width = 390;
    swipe_point(&nav, 2000, 305); // never past the page
    try std.testing.expect(nav.swipe.dx == 390);
    swipe_point(&nav, 240, 305);
    try std.testing.expect(nav.above() == null);
    nav.above_on = true;
    nav.above_route = "detail";
    nav.above_shown = 0.5;
    try std.testing.expect(std.mem.eql(u8, nav.above().?.route, "detail"));
    nav.above_on = false;
    nav.build_parent = true;
    try std.testing.expect(std.mem.eql(u8, nav.current(), "root"));
    try std.testing.expect(nav.current_depth() == 1);
    nav.build_parent = false;
    swipe_cancel(&nav);
    try std.testing.expect(nav.swipe.cancelled); // springs back: swipe_page never pops it
    nav.swipe = .{};
    swipe_point(&nav, 40, 300);
    swipe_point(&nav, 300, 300);
    swipe_end(&nav);
    try std.testing.expect(nav.swipe.released);
    try std.testing.expect(!nav.swipe.cancelled);
    nav.pop();
    try std.testing.expect(!nav.swipe.released); // the pop took the swipe over
    nav.build_from = true;
    try std.testing.expect(nav.current_depth() == 2); // the leaving page
    try std.testing.expect(std.mem.eql(u8, nav.current(), "detail"));
}

// Android's predictive back on a full page, as Material draws it (MaterialMainContainerBackHelper):
// the page shrinks to 90%, shifts toward the side the gesture came from as far as the room the
// shrink leaves (less an 8dp gap) and follows the touch up or down by at most 24dp.
pub const Peek = struct {
    progress: f32, // eased, 0 to 1
    edge: u8, // 0 left, 1 right
    dy: f32, // the touch's vertical travel since the gesture began, in points
};

pub const PeekTransform = struct { scale: f32, dx: f32, dy: f32 };

// Material's predictive back progress curve (MaterialBackAnimationHelper's PathInterpolator).
pub fn peek_ease(raw: f32) f32 {
    return @import("bottom_sheet.zig").cubic_bezier(.{ 0.1, 0.1, 0, 1 }, std.math.clamp(raw, 0, 1));
}

// The page leaving after the gesture commits: Material's emphasized accelerate.
pub fn exit_ease(t: f32) f32 {
    return @import("bottom_sheet.zig").cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, std.math.clamp(t, 0, 1));
}

// A bottom sheet under the gesture (MaterialBottomContainerBackHelper): it narrows by up to
// 48dp and loses up to 24dp of height, held at its bottom edge.
pub fn sheet_scale(progress: f32, w: f32, h: f32) [2]f32 {
    std.debug.assert(progress >= 0);
    std.debug.assert(progress <= 1);
    const sx = if (w > 48) 1 - progress * 48 / w else 1;
    const sy = if (h > 24) 1 - progress * 24 / h else 1;
    return .{ sx, sy };
}

pub const PEEK_MIN_SCALE: f32 = 0.9;
const PEEK_EDGE_GAP: f32 = 8;
const PEEK_MAX_DY: f32 = 24;

pub fn peek_transform(p: Peek, w: f32, h: f32) PeekTransform {
    std.debug.assert(p.progress >= 0);
    std.debug.assert(p.progress <= 1);
    std.debug.assert(w >= 0);
    std.debug.assert(h >= 0);
    const scale = 1 + (PEEK_MIN_SCALE - 1) * p.progress;
    const room_x = @max(0, (w - PEEK_MIN_SCALE * w) / 2 - PEEK_EDGE_GAP);
    const side: f32 = if (p.edge == 0) 1 else -1; // from the left edge it moves right
    const room_y = @min(@max(0, (h - scale * h) / 2 - PEEK_EDGE_GAP), PEEK_MAX_DY);
    const pull = if (h > 0) @min(@abs(p.dy) / h, 1) else 0;
    const sign: f32 = if (p.dy < 0) -1 else 1;
    return .{ .scale = scale, .dx = room_x * p.progress * side, .dy = room_y * pull * sign };
}

test "the predictive back page shrinks to 90%, shifts toward its edge and follows the touch" {
    const w: f32 = 400;
    const h: f32 = 800;
    const rest = peek_transform(.{ .progress = 0, .edge = 0, .dy = 0 }, w, h);
    try std.testing.expectEqual(@as(f32, 1), rest.scale);
    try std.testing.expectEqual(@as(f32, 0), rest.dx);
    const full = peek_transform(.{ .progress = 1, .edge = 0, .dy = 200 }, w, h);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), full.scale, 1e-6);
    // (400 - 360) / 2 - 8 = 12 to the right; the vertical pull is capped at 24.
    try std.testing.expectApproxEqAbs(@as(f32, 12), full.dx, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 6), full.dy, 1e-4); // 24 * 200 / 800
    const right = peek_transform(.{ .progress = 1, .edge = 1, .dy = -800 }, w, h);
    try std.testing.expectApproxEqAbs(@as(f32, -12), right.dx, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -24), right.dy, 1e-4);
    const sheet = sheet_scale(1, 480, 300);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), sheet[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.92), sheet[1], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), peek_ease(0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), peek_ease(1), 1e-4);
}
