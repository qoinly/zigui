const std = @import("std");
const builtin = @import("builtin");
const geometry = @import("geometry.zig");
const styles = @import("style.zig");
const tokens = @import("theme.zig");

const Bounds = geometry.Bounds;
const Size = geometry.Size;
const SizeProposal = geometry.SizeProposal;
const Point = geometry.Point;
const Style = styles.Style;
const Length = styles.Length;
const Display = styles.Display;
const FlexDirection = styles.FlexDirection;
const JustifyContent = styles.JustifyContent;
const AlignItems = styles.AlignItems;

// Layout traversal recurses on the tree; cap depth so a malformed tree
// can't blow the stack. Real UI hierarchies sit well under this.
pub const MAX_LAYOUT_DEPTH: u32 = 64;

pub const LayoutId = struct {
    index: u32,

    pub const nil = LayoutId{ .index = std.math.maxInt(u32) };

    pub fn is_nil(self: LayoutId) bool {
        return self.index == std.math.maxInt(u32);
    }
};

// Reports a leaf's size given the space the engine offers (null axis =
// unconstrained). measure_ctx is dereferenced during compute(), so it must
// outlive that call - back it with caller-stable or per-frame-arena memory,
// never a temporary.
pub const MeasureFunc = *const fn (ctx: *anyopaque, proposal: SizeProposal) Size(f32);

// MeasureFunc is external component code (text metrics); a NaN/inf or negative
// from it would poison every sibling's origin downstream and reach Metal. Clamp
// every measure_fn result so one bad measure can't corrupt the frame.
fn finite_size(s: Size(f32)) Size(f32) {
    return .{
        .width = if (std.math.isFinite(s.width)) @max(s.width, 0) else 0,
        .height = if (std.math.isFinite(s.height)) @max(s.height, 0) else 0,
    };
}

const LayoutNode = struct {
    style: Style,
    // The node's children: kids[kids_start..][0..kids_len] of its engine, one run a node.
    kids_start: u32,
    kids_len: u32,
    computed_bounds: Bounds(f32),
    measure_fn: ?MeasureFunc,
    measure_ctx: ?*anyopaque,

    fn init(style: Style) LayoutNode {
        return .{
            .style = style,
            .kids_start = 0,
            .kids_len = 0,
            .computed_bounds = .{},
            .measure_fn = null,
            .measure_ctx = null,
        };
    }
};

pub const LayoutEngine = struct {
    allocator: std.mem.Allocator,
    // nodes is a high-water pool: its length only grows. `live` is the count
    // used this frame; slots [0, live) are the current tree. clear() keeps the
    // slots (and the kids capacity) so a steady-state UI does zero per-frame
    // layout allocation after warm-up. LayoutId.index < live.
    nodes: std.ArrayListUnmanaged(LayoutNode) = .empty,
    // Every node's children, one contiguous run a node, in one array. A list of its own
    // per node costs an allocation each (33,000 of them at 3,000 table rows, each a page
    // under the page allocator) and keeps its high-water capacity in every pool slot.
    kids: std.ArrayListUnmanaged(LayoutId) = .empty,
    live: usize = 0,
    root: LayoutId = LayoutId.nil,
    // Measurements taken during one compute(), by node index, kept beside `nodes`. A flex
    // level measures each child for its intrinsic size and again to lay it out, so without
    // them a node's measure runs once per proposal per ancestor level: 129 text measures a
    // node a frame in a 3000-row table, 4 with them. Entries of an older compute are stale by
    // their generation, so nothing is cleared between frames.
    memo: std.ArrayListUnmanaged(MeasureMemo) = .empty, // one entry a node, leaf or box
    memo_gen: u32 = 0,
    // A width-bounded node's max-content size, kept across frames by node index while the
    // bytes its measure reads stay the same: a resize offers every text a new width, and
    // one at or past its max-content measures to that same size, so it skips the measure.
    natural: std.ArrayListUnmanaged(Natural) = .empty,
    frame: u32 = 0, // counts clear(); a Natural is good only one frame after it was noted
    memo_enabled: bool = true, // off only in the test that checks the memo changes no rect
    min_content_runs: u32 = 0, // min-content walks of a node, counted in tests only
    // A compute whose inputs all equal those of the same compute last frame keeps last
    // frame's rects (a hover or a caret blink changes colours, not one box). The inputs are
    // compared in full, never by hash: each slot's style and measure fn against what the slot
    // held (inputs_changed), every node's run and the kids, and the bytes a measure reads
    // (add_measured_node), each against last frame's copy.
    prev_kids: std.ArrayListUnmanaged(LayoutId) = .empty,
    prev_runs: std.ArrayListUnmanaged([2]u32) = .empty, // by node: (kids_start, kids_len)
    inputs: std.ArrayListUnmanaged(u8) = .empty,
    prev_inputs: std.ArrayListUnmanaged(u8) = .empty,
    regions: [MAX_REGIONS]Region = undefined, // this frame's computes, in order
    regions_len: usize = 0,
    prev_regions: [MAX_REGIONS]Region = undefined,
    prev_regions_len: usize = 0,
    prev_live: usize = 0,
    inputs_changed: bool = false, // since the last compute
    next_region: Region = .{}, // where the next compute's nodes, kids and inputs start
    computes_skipped: u64 = 0,
    // Giving memory back: frames in a row whose tree used under a quarter of the node pool,
    // and the most any of them used. A window computes several trees a frame, so the test is
    // on the frame's total, never one compute's.
    trim_runs: u32 = 0,
    trim_peak: Usage = .{},
    // Seconds on the caller's clock, set before clear() (null: count frames only). A window
    // that went idle draws rarely, so after TRIM_SECONDS under a quarter it trims on the next
    // frame however few came in between; trim_due_in tells the caller when that is.
    clock_s: ?f64 = null,
    trim_since: f64 = 0,
    // The node pool's new/old size when the last clear() trimmed it, else null: the frame
    // arena, which holds the views' nodes, follows it (see app_runtime).
    trimmed: ?f32 = null,
    // Tests recompute every skipped compute and check the rects match.
    verify_skips: bool = builtin.is_test,

    const MAX_REGIONS = 8; // titlebar, body, overlay, hud, and room

    pub fn init(allocator: std.mem.Allocator) LayoutEngine {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LayoutEngine) void {
        self.nodes.deinit(self.allocator);
        self.kids.deinit(self.allocator);
        self.memo.deinit(self.allocator);
        self.natural.deinit(self.allocator);
        self.prev_kids.deinit(self.allocator);
        self.prev_runs.deinit(self.allocator);
        self.inputs.deinit(self.allocator);
        self.prev_inputs.deinit(self.allocator);
    }

    // A new frame: this frame's tree becomes the one the next computes compare against.
    pub fn clear(self: *LayoutEngine) void {
        const used: Usage = .{
            .nodes = self.live,
            .kids = self.kids.items.len,
            .inputs = self.inputs.items.len,
        };
        std.mem.swap(std.ArrayListUnmanaged(LayoutId), &self.kids, &self.prev_kids);
        std.mem.swap(std.ArrayListUnmanaged(u8), &self.inputs, &self.prev_inputs);
        self.kids.clearRetainingCapacity();
        self.inputs.clearRetainingCapacity();
        self.prev_regions = self.regions;
        self.prev_regions_len = self.regions_len;
        self.regions_len = 0;
        self.prev_live = self.live;
        self.live = 0;
        self.root = LayoutId.nil;
        self.inputs_changed = false;
        self.next_region = .{};
        self.frame +%= 1;
        self.trimmed = self.note_frame_use(used);
        std.debug.assert(self.kids.items.len == 0 and self.inputs.items.len == 0);
        std.debug.assert(self.prev_live <= self.nodes.items.len);
    }

    // After TRIM_RUNS frames in a row that used under a quarter of the node pool, the pool
    // and the arrays sized by it shrink to the most those frames used. Returns the pool's
    // new/old size when it shrank.
    fn note_frame_use(self: *LayoutEngine, used: Usage) ?f32 {
        const cap = self.nodes.items.len;
        if (cap <= TRIM_MIN_NODES or used.nodes >= cap / 4) {
            self.trim_runs = 0;
            self.trim_peak = .{};
            return null;
        }
        if (self.trim_runs == 0) self.trim_since = self.clock_s orelse 0;
        self.trim_runs += 1;
        self.trim_peak = self.trim_peak.max(used);
        const waited = if (self.clock_s) |now| now - self.trim_since >= TRIM_SECONDS else false;
        if (self.trim_runs < TRIM_RUNS and !(waited and self.trim_runs >= 2)) return null;
        const keep = self.trim_peak;
        self.trim_runs = 0;
        self.trim_peak = .{};
        self.trim_to(keep);
        std.debug.assert(self.nodes.items.len == keep.nodes);
        return @as(f32, @floatFromInt(keep.nodes)) / @as(f32, @floatFromInt(cap));
    }

    // Seconds until a quiet window's frame would trim (see clock_s), null when none is due:
    // the caller schedules one frame then, so an idle window gives memory back without a
    // periodic wakeup.
    pub fn trim_due_in(self: *const LayoutEngine) ?f64 {
        const now = self.clock_s orelse return null;
        if (self.trim_runs == 0) return null;
        std.debug.assert(now >= self.trim_since);
        const left = @max(self.trim_since + TRIM_SECONDS - now, 0);
        std.debug.assert(left <= TRIM_SECONDS);
        return left;
    }

    // Shrinks to `keep`, freeing whole blocks (the allocator gives back only big ones). This
    // frame's copies (prev_*) stay, since the next frame compares against them.
    fn trim_to(self: *LayoutEngine, keep: Usage) void {
        std.debug.assert(keep.nodes >= self.prev_live);
        std.debug.assert(keep.kids >= self.prev_kids.items.len);
        self.nodes.shrinkAndFree(self.allocator, keep.nodes);
        self.memo.shrinkAndFree(self.allocator, @min(self.memo.items.len, keep.nodes));
        self.natural.shrinkAndFree(self.allocator, @min(self.natural.items.len, keep.nodes));
        self.prev_runs.shrinkAndFree(self.allocator, @min(self.prev_runs.items.len, keep.nodes));
        self.prev_kids.shrinkAndFree(self.allocator, self.prev_kids.items.len);
        self.prev_inputs.shrinkAndFree(self.allocator, self.prev_inputs.items.len);
        self.kids.clearAndFree(self.allocator);
        self.inputs.clearAndFree(self.allocator);
        // Room for the frames that set the peak, so the next ones do not grow again at once.
        self.kids.ensureTotalCapacityPrecise(self.allocator, keep.kids) catch {};
        self.inputs.ensureTotalCapacityPrecise(self.allocator, keep.inputs) catch {};
    }

    fn reuse_or_append(
        self: *LayoutEngine,
        style: Style,
        measure_fn: ?MeasureFunc,
    ) std.mem.Allocator.Error!void {
        if (self.live < self.nodes.items.len) {
            const n = &self.nodes.items[self.live];
            // The slot holds the node of this index last frame (below prev_live) or an older one.
            const same = self.live < self.prev_live and n.measure_fn == measure_fn and
                std.meta.eql(n.style, style);
            if (!same) self.inputs_changed = true;
            n.style = style;
            n.kids_start = 0;
            n.kids_len = 0;
            n.measure_fn = measure_fn;
            n.measure_ctx = null;
        } else {
            try self.nodes.append(self.allocator, LayoutNode.init(style));
            self.nodes.items[self.live].measure_fn = measure_fn;
            self.inputs_changed = true;
        }
        self.live += 1;
        std.debug.assert(self.live <= self.nodes.items.len);
    }

    pub fn add_node(self: *LayoutEngine, style: Style) std.mem.Allocator.Error!LayoutId {
        const index: u32 = @intCast(self.live);
        try self.reuse_or_append(style, null);
        return .{ .index = index };
    }

    // A measured leaf whose measure reads things the engine cannot see: every compute it is
    // in runs in full. add_measured_node lets such a compute be skipped.
    pub fn add_node_with_measure(
        self: *LayoutEngine,
        style: Style,
        measure_fn: MeasureFunc,
        measure_ctx: *anyopaque,
    ) std.mem.Allocator.Error!LayoutId {
        const index: u32 = @intCast(self.live);
        try self.reuse_or_append(style, measure_fn);
        const n = &self.nodes.items[index];
        n.measure_ctx = measure_ctx;
        self.inputs_changed = true;
        std.debug.assert(n.measure_fn != null);
        return .{ .index = index };
    }

    // A measured leaf with everything its measure reads besides the proposal (the text, its
    // font, ...) given as `inputs`, so the engine can tell it measures as last frame did.
    pub fn add_measured_node(
        self: *LayoutEngine,
        style: Style,
        measure_fn: MeasureFunc,
        measure_ctx: *anyopaque,
        inputs: []const []const u8,
    ) std.mem.Allocator.Error!LayoutId {
        const index: u32 = @intCast(self.live);
        try self.reuse_or_append(style, measure_fn);
        self.nodes.items[index].measure_ctx = measure_ctx;
        const start = self.inputs.items.len;
        self.add_input(inputs) catch |err| {
            self.inputs_changed = true; // no copy to compare next frame: run this one in full
            if (index < self.natural.items.len) self.natural.items[index] = .{};
            return err;
        };
        self.note_inputs(index, start, measure_fn);
        std.debug.assert(self.nodes.items[index].measure_fn != null);
        std.debug.assert(index < self.live);
        return .{ .index = index };
    }

    // add_measured_node for a measure that, at its max-content width or wider, returns its
    // max-content size whatever the width (a single line of text, wrapped or clamped). The
    // engine keeps that size across frames while `inputs` hold the same bytes, and answers
    // a proposal at least that wide from it without calling the measure. The size is taken
    // with an empty proposal, so the measure must ignore the height when the width is null
    // or past max-content, as text does.
    pub fn add_width_bounded_node(
        self: *LayoutEngine,
        style: Style,
        measure_fn: MeasureFunc,
        measure_ctx: *anyopaque,
        inputs: []const []const u8,
    ) std.mem.Allocator.Error!LayoutId {
        const id = try self.add_measured_node(style, measure_fn, measure_ctx, inputs);
        if (id.index < self.natural.items.len) self.natural.items[id.index].bounded = true;
        std.debug.assert(self.nodes.items[id.index].measure_fn != null);
        std.debug.assert(id.index < self.live);
        return id;
    }

    // Moves a node's Natural to this frame's input bytes: kept when they equal what it was
    // noted from last frame, dropped otherwise. Bytes are all a measure reads, so equal bytes
    // measure equal, whatever node held them.
    fn note_inputs(self: *LayoutEngine, index: u32, start: usize, measure_fn: MeasureFunc) void {
        const end = self.inputs.items.len;
        std.debug.assert(start <= end);
        if (index >= self.natural.items.len) {
            // Every new slot starts empty: one left undefined could match by chance.
            const more = index + 1 - self.natural.items.len;
            self.natural.appendNTimes(self.allocator, .{}, more) catch return;
        }
        const n = &self.natural.items[index];
        const last = n.frame +% 1 == self.frame and n.end <= self.prev_inputs.items.len;
        // Equal bytes measure equal only through the same measure.
        const same = last and n.measure == measure_fn and std.mem.eql(
            u8,
            self.prev_inputs.items[n.start..n.end],
            self.inputs.items[start..end],
        );
        n.* = .{
            .start = @intCast(start),
            .end = @intCast(end),
            .frame = self.frame,
            .have = same and n.have,
            .size = n.size,
            .measure = measure_fn,
        };
        std.debug.assert(!n.have or same);
    }

    // A width-bounded node's max-content size, measured once while its inputs hold.
    fn natural_size(self: *LayoutEngine, index: u32, node: *const LayoutNode) ?Size(f32) {
        if (index >= self.natural.items.len) return null;
        const n = &self.natural.items[index];
        if (!n.bounded or n.frame != self.frame) return null;
        std.debug.assert(node.measure_fn != null);
        std.debug.assert(n.measure == node.measure_fn.?);
        if (!n.have) {
            const m = finite_size(node.measure_fn.?(node.measure_ctx.?, .{}));
            n.size = .{ m.width, m.height };
            n.have = true;
        }
        std.debug.assert(n.have);
        return .{ .width = n.size[0], .height = n.size[1] };
    }

    // A measured node's inputs as bytes: how many parts, then each part with its length, so
    // neither parts nor nodes run together ("ab" + "c" never reads as "a" + "bc").
    fn add_input(self: *LayoutEngine, parts: []const []const u8) std.mem.Allocator.Error!void {
        const before = self.inputs.items.len;
        var total: usize = @sizeOf(u32);
        for (parts) |part| total += @sizeOf(u32) + part.len;
        try self.inputs.ensureUnusedCapacity(self.allocator, total);
        const count: u32 = @intCast(parts.len);
        self.inputs.appendSliceAssumeCapacity(std.mem.asBytes(&count));
        for (parts) |part| {
            const len: u32 = @intCast(part.len);
            self.inputs.appendSliceAssumeCapacity(std.mem.asBytes(&len));
            self.inputs.appendSliceAssumeCapacity(part);
        }
        std.debug.assert(self.inputs.items.len == before + total);
        std.debug.assert(total >= @sizeOf(u32) * (parts.len + 1));
    }

    pub fn add_child(
        self: *LayoutEngine,
        parent: LayoutId,
        child: LayoutId,
    ) std.mem.Allocator.Error!void {
        if (parent.is_nil() or child.is_nil()) return;
        std.debug.assert(parent.index < self.live);
        std.debug.assert(child.index < self.live);
        const p = &self.nodes.items[parent.index];
        // Children stay one run: a run that is not at the end of kids (another node got
        // children since) moves there first, and its old copy stays dead until clear(). Add
        // a node's children together, as register_tree does, and nothing moves.
        if (p.kids_len > 0 and p.kids_start + p.kids_len != self.kids.items.len) {
            try self.kids.ensureUnusedCapacity(self.allocator, p.kids_len + 1);
            const start: u32 = @intCast(self.kids.items.len);
            const old = self.kids.items[p.kids_start..][0..p.kids_len];
            self.kids.appendSliceAssumeCapacity(old);
            p.kids_start = start;
        }
        if (p.kids_len == 0) p.kids_start = @intCast(self.kids.items.len);
        try self.kids.append(self.allocator, child);
        p.kids_len += 1;
    }

    fn kids_of(self: *const LayoutEngine, n: *const LayoutNode) []const LayoutId {
        std.debug.assert(n.kids_start + n.kids_len <= self.kids.items.len);
        std.debug.assert(n.kids_len <= self.live);
        return self.kids.items[n.kids_start..][0..n.kids_len];
    }

    pub fn set_root(self: *LayoutEngine, id: LayoutId) void {
        self.root = id;
    }

    pub fn compute(self: *LayoutEngine, viewport: Size(f32)) void {
        if (self.root.is_nil()) return;
        const r = self.close_region(viewport);
        const k = self.regions_len;
        const changed = self.inputs_changed;
        self.inputs_changed = false;
        if (k < MAX_REGIONS) {
            self.regions[k] = r;
            self.regions_len += 1;
        }
        const skip = !changed and k < MAX_REGIONS and self.same_as_last_frame(k, r);
        self.save_runs(r);
        if (skip) {
            self.computes_skipped += 1;
            if (self.verify_skips) self.verify_skip(r, viewport);
            return;
        }
        self.run_compute(r, viewport);
    }

    // How high the root is at this width when nothing limits it: a share of the height it would be
    // given is none, and what grows is as high as what it holds.
    pub fn natural_height(self: *LayoutEngine, width: f32) f32 {
        std.debug.assert(!self.root.is_nil());
        std.debug.assert(width >= 0);
        self.begin_memo();
        const height = self.measure_intrinsic_size(self.root, width, 0, 0).height;
        return if (std.math.isFinite(height)) @max(height, 0) else 0;
    }

    fn run_compute(self: *LayoutEngine, r: Region, viewport: Size(f32)) void {
        std.debug.assert(r.node_end <= self.live);
        // A node the root does not reach keeps no rect from an older frame.
        for (self.nodes.items[r.node_start..r.node_end]) |*n| n.computed_bounds = .{};
        self.begin_memo();
        const root_bounds = Bounds(f32){ .origin = .{}, .size = viewport };
        self.layout_node(self.root, root_bounds, 0, null);
        std.debug.assert(r.root == self.root.index);
    }

    // The nodes, kids and inputs added since the last compute, and where the next one starts.
    fn close_region(self: *LayoutEngine, viewport: Size(f32)) Region {
        var r = self.next_region;
        r.node_end = @intCast(self.live);
        r.kid_end = @intCast(self.kids.items.len);
        r.input_end = @intCast(self.inputs.items.len);
        r.root = self.root.index;
        r.viewport = .{ @bitCast(viewport.width), @bitCast(viewport.height) };
        std.debug.assert(r.node_start <= r.node_end and r.kid_start <= r.kid_end);
        std.debug.assert(r.input_start <= r.input_end);
        self.next_region = .{
            .node_start = r.node_end,
            .kid_start = r.kid_end,
            .input_start = r.input_end,
        };
        return r;
    }

    // Compute k of this frame against compute k of the last one, input by input.
    fn same_as_last_frame(self: *const LayoutEngine, k: usize, r: Region) bool {
        std.debug.assert(k < MAX_REGIONS);
        if (k >= self.prev_regions_len) return false;
        if (!std.meta.eql(self.prev_regions[k], r)) return false;
        if (r.node_end > self.prev_runs.items.len) return false;
        if (r.kid_end > self.prev_kids.items.len or r.input_end > self.prev_inputs.items.len)
            return false;
        const kids = std.mem.sliceAsBytes(self.kids.items[r.kid_start..r.kid_end]);
        const prev_kids = std.mem.sliceAsBytes(self.prev_kids.items[r.kid_start..r.kid_end]);
        if (!std.mem.eql(u8, kids, prev_kids)) return false;
        const ins = self.inputs.items[r.input_start..r.input_end];
        if (!std.mem.eql(u8, ins, self.prev_inputs.items[r.input_start..r.input_end]))
            return false;
        const runs = self.prev_runs.items[r.node_start..r.node_end];
        for (self.nodes.items[r.node_start..r.node_end], runs) |*n, run| {
            if (n.kids_start != run[0] or n.kids_len != run[1]) return false;
        }
        std.debug.assert(r.root < self.live);
        return true;
    }

    // Each node's run, for the next frame's same_as_last_frame. Without room for them the
    // region is spoiled (root nil), so the next frame computes it.
    fn save_runs(self: *LayoutEngine, r: Region) void {
        std.debug.assert(r.node_end <= self.live);
        if (self.prev_runs.items.len < r.node_end) {
            const n = r.node_end - self.prev_runs.items.len;
            self.prev_runs.appendNTimes(self.allocator, .{ 0, 0 }, n) catch {
                const last = self.regions_len -| 1;
                if (self.regions_len > 0) self.regions[last].root = LayoutId.nil.index;
                return;
            };
        }
        const runs = self.prev_runs.items[r.node_start..r.node_end];
        for (self.nodes.items[r.node_start..r.node_end], runs) |*n, *run| {
            run.* = .{ n.kids_start, n.kids_len };
        }
        std.debug.assert(self.prev_runs.items.len >= r.node_end);
    }

    // Tests: a skipped compute must leave exactly the rects a full one gives.
    fn verify_skip(self: *LayoutEngine, r: Region, viewport: Size(f32)) void {
        std.debug.assert(self.verify_skips);
        var kept: std.ArrayListUnmanaged(Bounds(f32)) = .empty;
        defer kept.deinit(self.allocator);
        for (self.nodes.items[r.node_start..r.node_end]) |*n| {
            kept.append(self.allocator, n.computed_bounds) catch return;
        }
        self.run_compute(r, viewport);
        for (self.nodes.items[r.node_start..r.node_end], kept.items) |*n, b| {
            std.debug.assert(std.meta.eql(n.computed_bounds, b));
        }
    }

    pub fn get_bounds(self: *LayoutEngine, id: LayoutId) Bounds(f32) {
        if (id.is_nil()) return .{};
        std.debug.assert(id.index < self.nodes.items.len);
        return self.nodes.items[id.index].computed_bounds;
    }

    pub fn compute_subtree(self: *LayoutEngine, id: LayoutId, bounds: Bounds(f32)) void {
        self.layout_node(id, bounds, 0, null);
    }

    // `definite` is the size a flex parent already resolved for this child - use
    // it verbatim so a percent isn't re-resolved (squared per level) and a
    // stretched/explicit cross isn't overwritten by content. null = root or
    // subtree entry: resolve own style against `available` and collapse auto
    // axes to laid-out content.
    fn layout_node(
        self: *LayoutEngine,
        id: LayoutId,
        available: Bounds(f32),
        depth: u32,
        definite: ?Size(f32),
    ) void {
        if (id.is_nil()) return;
        if (depth > MAX_LAYOUT_DEPTH) return; // release-safe stack-overflow guard
        std.debug.assert(id.index < self.nodes.items.len);

        var node = &self.nodes.items[id.index];
        const style = &node.style;

        if (style.display == .none) {
            node.computed_bounds = .{};
            return;
        }

        var final_width: f32 = undefined;
        var final_height: f32 = undefined;
        var w_auto = false;
        var h_auto = false;
        if (definite) |d| {
            final_width = d.width;
            final_height = d.height;
        } else {
            const rw = self.resolve_length(style.width, available.size.width);
            const rh = self.resolve_length(style.height, available.size.height);
            final_width = rw orelse available.size.width;
            final_height = rh orelse available.size.height;
            w_auto = rw == null;
            h_auto = rh == null;
        }

        const padding_h = self.resolve_px(style.padding.left) +
            self.resolve_px(style.padding.right);
        const padding_v = self.resolve_px(style.padding.top) +
            self.resolve_px(style.padding.bottom);
        const content_width = @max(final_width - padding_h, 0);
        const content_height = @max(final_height - padding_v, 0);

        var children_size = Size(f32){ .width = 0, .height = 0 };
        if (style.layers and node.kids_len > 0) {
            // Z-stack: every child gets the full content box, overlapping.
            const box = Bounds(f32){ .origin = available.origin, .size = .{ .width = content_width, .height = content_height } };
            for (self.kids_of(node)) |child_id| {
                self.layout_node(child_id, box, depth + 1, box.size);
            }
            children_size = box.size;
        } else if (style.display == .flex and node.kids_len > 0) {
            children_size = self.layout_flex_children(
                node,
                available.origin,
                content_width,
                content_height,
                depth,
            );
        }

        // Auto axes (root/subtree path) collapse to the laid-out content extent
        // (shrink-wrap). Except a grow>0 node's main axis: grow means "fill the
        // available space", so it keeps `available` even at the root (a full-window
        // overlay scrim fills the window; a grow=0 menu still shrink-wraps to content).
        const fill_main = style.flex_grow > 0;
        const main_is_row = style.flex_direction.is_row();
        const keep_w = fill_main and main_is_row; // row: main axis is width
        const keep_h = fill_main and !main_is_row; // column: main axis is height
        if (w_auto and children_size.width > 0 and !keep_w) final_width = children_size.width;
        if (h_auto and children_size.height > 0 and !keep_h) final_height = children_size.height;

        final_width = self.clamp_axis(
            final_width,
            style.min_width,
            style.max_width,
            available.size.width,
        );
        final_height = self.clamp_axis(
            final_height,
            style.min_height,
            style.max_height,
            available.size.height,
        );

        node.computed_bounds = .{
            .origin = available.origin,
            .size = .{ .width = final_width, .height = final_height },
        };
    }

    fn layout_flex_children(
        self: *LayoutEngine,
        node: *LayoutNode,
        parent_origin: Point(f32),
        content_width: f32,
        content_height: f32,
        depth: u32,
    ) Size(f32) {
        if (depth > MAX_LAYOUT_DEPTH) return .{};

        const style = &node.style;
        if (style.flex_wrap != .no_wrap and node.kids_len > 1) {
            return self.layout_flex_wrap(node, parent_origin, content_width, content_height, depth);
        }
        const is_row = style.flex_direction.is_row();
        const is_reverse = style.flex_direction.is_reverse();

        const main_size = @max(if (is_row) content_width else content_height, 0);
        const cross_size = @max(if (is_row) content_height else content_width, 0);

        const gap = if (is_row)
            self.resolve_px(style.column_gap)
        else
            self.resolve_px(style.row_gap);
        const child_count = node.kids_len;
        const gap_count = if (child_count > 1) child_count - 1 else 0;
        const total_gap = gap * @as(f32, @floatFromInt(gap_count));

        // Per-child base/grow/shrink/min on the main axis. Release-safe hard cap: the scratch
        // is a fixed stack buffer, so children past MAX_FLEX_CHILDREN are dropped, not
        // written OOB.
        std.debug.assert(child_count <= MAX_FLEX_CHILDREN);
        const n = @min(child_count, MAX_FLEX_CHILDREN);
        var base: [MAX_FLEX_CHILDREN]ChildBase = undefined;
        var total_fixed: f32 = 0;
        var total_flex_grow: f32 = 0;
        for (self.kids_of(node)[0..n], 0..) |child_id, bi| {
            std.debug.assert(child_id.index < self.nodes.items.len);
            base[bi] = self.child_base(child_id, is_row, main_size, cross_size, depth);
            // Grow from the effective floor (max of basis and min) so a min-clamped
            // child can't make a growing sibling overrun the row (see place_flex_line).
            const eff = @max(base[bi].main, base[bi].min_main);
            total_fixed += eff;
            total_flex_grow += base[bi].grow;
        }

        const free = main_size - total_fixed - total_gap;
        const remaining = @max(free, 0);
        // Final main size per child, resolved iteratively so a min- or max-clamped
        // child's unusable share is redistributed to the still-flexible ones.
        var resolved: [MAX_FLEX_CHILDREN]f32 = undefined;
        resolve_flex_mains(base[0..n], main_size - total_gap, resolved[0..n]);

        var main_offset: f32 = self.resolve_px(
            if (is_row) style.padding.left else style.padding.top,
        );
        var justify_gap: f32 = 0;

        if (total_flex_grow == 0 and remaining > 0) {
            switch (style.justify_content) {
                .flex_start => {},
                .flex_end => main_offset += remaining,
                .center => main_offset += remaining / 2,
                .space_between => {
                    if (child_count > 1) {
                        justify_gap = remaining / @as(f32, @floatFromInt(child_count - 1));
                    }
                },
                .space_around => {
                    const space = remaining / @as(f32, @floatFromInt(child_count));
                    main_offset += space / 2;
                    justify_gap = space;
                },
                .space_evenly => {
                    const space = remaining / @as(f32, @floatFromInt(child_count + 1));
                    main_offset += space;
                    justify_gap = space;
                },
            }
        }

        const cross_offset = self.resolve_px(if (is_row) style.padding.top else style.padding.left);
        const indices = self.kids_of(node);

        var i: usize = 0;
        while (i < n) : (i += 1) {
            const idx = if (is_reverse) n - 1 - i else i;
            const child_id = indices[idx];
            var child = &self.nodes.items[child_id.index];

            var actual_main: f32 = undefined;
            var actual_cross: f32 = undefined;

            const style_cross = if (is_row)
                self.resolve_length(child.style.height, cross_size)
            else
                self.resolve_length(child.style.width, cross_size);

            // The resolver already folded in grow/shrink distribution and the
            // min/max clamps (with redistribution when a clamp binds).
            actual_main = resolved[idx];
            actual_cross = style_cross orelse base[idx].cross;
            // child_base measures content at the FULL available main (before siblings
            // consume it / shrink runs), so a child whose main axis ended up smaller than
            // that must have its cross re-measured at the resolved width. Wrapping content
            // (text, or a container holding it) gets TALLER as it narrows, and skipping this
            // leaves the line too short so its wrapped tail overlaps the next one.
            if (style_cross == null and actual_main + 0.5 < base[idx].main) {
                const aw = if (is_row) actual_main else cross_size;
                const ah = if (is_row) cross_size else actual_main;
                if (child.measure_fn != null) {
                    const at_size: SizeProposal = .{ .width = aw, .height = ah };
                    const m = finite_size(self.leaf_measure(child_id, at_size));
                    actual_cross = if (is_row) m.height else m.width;
                } else if (child.kids_len > 0) {
                    const intr = self.measure_intrinsic_size(child_id, aw, ah, depth + 1);
                    actual_cross = if (is_row) intr.height else intr.width;
                }
            }
            if (!base[idx].has_content and style_cross == null) actual_cross = cross_size;
            var child_cross_offset = cross_offset;

            const aligns = if (child.style.align_self != .auto)
                @as(AlignItems, @fromBackingInt(@intCast(@backingInt(child.style.align_self) - 1)))
            else
                style.align_items;

            switch (aligns) {
                .flex_start => {},
                .flex_end => child_cross_offset = cross_offset + cross_size - actual_cross,
                .center => child_cross_offset = cross_offset + (cross_size - actual_cross) / 2,
                .stretch => {
                    // Fill the cross axis exactly when the child pins no explicit
                    // cross size: enlarge a small child and shrink an oversized one.
                    // The shrink is what lets a nested flex-wrap row reflow - its
                    // single-line intrinsic width is capped to the parent so it
                    // breaks into lines.
                    const child_cross_style = if (is_row)
                        self.resolve_length(child.style.height, cross_size)
                    else
                        self.resolve_length(child.style.width, cross_size);
                    if (child_cross_style == null) actual_cross = cross_size;
                },
                .baseline => {},
            }

            if (is_row) {
                child.computed_bounds = .{
                    .origin = .{
                        .x = parent_origin.x + main_offset,
                        .y = parent_origin.y + child_cross_offset,
                    },
                    .size = .{ .width = actual_main, .height = actual_cross },
                };
            } else {
                child.computed_bounds = .{
                    .origin = .{
                        .x = parent_origin.x + child_cross_offset,
                        .y = parent_origin.y + main_offset,
                    },
                    .size = .{ .width = actual_cross, .height = actual_main },
                };
            }

            self.layout_node(
                child_id,
                child.computed_bounds,
                depth + 1,
                child.computed_bounds.size,
            );

            const final_main = if (is_row)
                child.computed_bounds.size.width
            else
                child.computed_bounds.size.height;
            main_offset += final_main + gap + justify_gap;
        }

        const padding_end = self.resolve_px(
            if (is_row) style.padding.right else style.padding.bottom,
        );
        const total_main = main_offset - gap - justify_gap + padding_end;

        var max_cross: f32 = 0;
        for (self.kids_of(node)) |child_id| {
            const child = &self.nodes.items[child_id.index];
            const child_cross_size = if (is_row)
                child.computed_bounds.size.height
            else
                child.computed_bounds.size.width;
            max_cross = @max(max_cross, child_cross_size);
        }

        const cross_padding =
            self.resolve_px(if (is_row) style.padding.top else style.padding.left) +
            self.resolve_px(if (is_row) style.padding.bottom else style.padding.right);
        const total_cross = max_cross + cross_padding;

        return if (is_row)
            Size(f32){ .width = total_main, .height = total_cross }
        else
            Size(f32){ .width = total_cross, .height = total_main };
    }

    const ChildBase = struct {
        main: f32,
        cross: f32,
        grow: f32,
        shrink: f32,
        min_main: f32,
        max_main: f32,
        has_content: bool,
    };
    const MAX_FLEX_CHILDREN = 128;

    // Resolve every child's final main size (the CSS flexible-lengths loop):
    // distribute free space by grow, or overflow by shrink weighted by base size.
    // A child whose min (shrinking) or max (growing) clamps its target is frozen at
    // the clamp and the pass reruns so the unusable share is redistributed among the
    // still-flexible children. A single pass would let every clamped child overflow
    // the container by its clamped amount (e.g. fixed chrome rows above a
    // shrinkable pane pushing the pane's content past a fixed-height ancestor).
    fn resolve_flex_mains(base: []const ChildBase, available: f32, resolved: []f32) void {
        std.debug.assert(base.len == resolved.len);
        std.debug.assert(base.len <= MAX_FLEX_CHILDREN);
        var frozen: [MAX_FLEX_CHILDREN]bool = undefined;
        var sum_eff: f32 = 0;
        for (base, 0..) |cb, i| {
            frozen[i] = false;
            sum_eff += @max(cb.main, cb.min_main);
        }
        const growing = sum_eff <= available;
        // An inflexible child (no grow when growing / no shrink when shrinking)
        // stays at its clamped base.
        for (base, 0..) |cb, i| {
            const flex = if (growing) cb.grow else cb.shrink;
            if (flex == 0) {
                const eff = @max(cb.main, cb.min_main);
                resolved[i] = @max(@min(eff, cb.max_main), cb.min_main);
                frozen[i] = true;
            }
        }
        var pass: usize = 0;
        while (pass <= base.len) : (pass += 1) {
            var free = available;
            var total_weight: f32 = 0;
            for (base, 0..) |cb, i| {
                if (frozen[i]) {
                    free -= resolved[i];
                } else {
                    const eff = @max(cb.main, cb.min_main);
                    free -= eff;
                    total_weight += if (growing) cb.grow else cb.shrink * eff;
                }
            }
            if (total_weight <= 0) break;
            const unit = if (growing) @max(free, 0) / total_weight else @max(-free, 0) / total_weight;
            var violated = false;
            for (base, 0..) |cb, i| {
                if (frozen[i]) continue;
                const eff = @max(cb.main, cb.min_main);
                const target = if (growing) eff + unit * cb.grow else eff - unit * cb.shrink * eff;
                if (growing and target > cb.max_main) {
                    resolved[i] = @max(cb.max_main, cb.min_main);
                    frozen[i] = true;
                    violated = true;
                } else if (!growing and target < cb.min_main) {
                    resolved[i] = cb.min_main;
                    frozen[i] = true;
                    violated = true;
                }
            }
            if (!violated) {
                for (base, 0..) |cb, i| {
                    if (frozen[i]) continue;
                    const eff = @max(cb.main, cb.min_main);
                    const target = if (growing) eff + unit * cb.grow else eff - unit * cb.shrink * eff;
                    resolved[i] = @max(@min(target, cb.max_main), cb.min_main);
                }
                return;
            }
        }
        // Everything frozen (or nothing flexible): any child not yet resolved keeps
        // its clamped base.
        for (base, 0..) |cb, i| {
            if (frozen[i]) continue;
            const eff = @max(cb.main, cb.min_main);
            resolved[i] = @max(@min(eff, cb.max_main), cb.min_main);
        }
    }

    // flex_basis seeds the main-axis base before grow/shrink; .auto falls through
    // to width/height/content. Resolved against the container main extent.
    fn basis_main(self: *LayoutEngine, child: *LayoutNode, main_size: f32) ?f32 {
        return self.resolve_length(child.style.flex_basis, main_size);
    }

    // Base main/cross extent of one flex child before distribution: measured leaf,
    // intrinsic container, explicit style size, or a bare-grow item (main 0). grow
    // and shrink ride along for every kind (flex: grow/shrink act on top of the
    // basis), as does the min-main shrink floor. flex_basis (when set) overrides
    // the main base.
    fn child_base(
        self: *LayoutEngine,
        child_id: LayoutId,
        is_row: bool,
        main_size: f32,
        cross_size: f32,
        depth: u32,
    ) ChildBase {
        std.debug.assert(child_id.index < self.nodes.items.len);
        const child = &self.nodes.items[child_id.index];
        const grow = child.style.flex_grow;
        const shrink = child.style.flex_shrink;
        const min_m = self.min_main(child, is_row, main_size);
        const max_m = self.max_main(child, is_row, main_size);
        const basis = self.basis_main(child, main_size);
        // CSS flex min-width/height:auto - the automatic minimum is the child's
        // min-content along the main axis, so shrink never crushes it below its
        // content and bleeds it over a sibling. Only when no explicit min is set;
        // each return caps it at that branch's base extent, so it never enlarges
        // the child nor perturbs the free-space/shrink math (eff stays the base).
        const main_min = if (is_row) child.style.min_width else child.style.min_height;
        // Skip the (recursive) min-content probe when the child can't shrink - the
        // auto floor only ever binds a shrinking child.
        const min_auto: f32 = if (shrink > 0) switch (main_min) {
            .auto => self.min_content_main(child_id, is_row, depth + 1),
            else => 0,
        } else 0;
        if (child.measure_fn != null) {
            const aw = if (is_row) main_size else cross_size;
            const ah = if (is_row) cross_size else main_size;
            const m = finite_size(self.leaf_measure(child_id, .{ .width = aw, .height = ah }));
            const main = basis orelse (if (is_row) m.width else m.height);
            const cross = if (is_row) m.height else m.width;
            return .{
                .main = main,
                .cross = cross,
                .grow = grow,
                .shrink = shrink,
                .min_main = @max(min_m, @min(min_auto, main)),
                .max_main = max_m,
                .has_content = true,
            };
        }
        const sm = if (is_row)
            self.resolve_length(child.style.width, main_size)
        else
            self.resolve_length(child.style.height, main_size);
        const sc = if (is_row)
            self.resolve_length(child.style.height, cross_size)
        else
            self.resolve_length(child.style.width, cross_size);
        if (child.kids_len > 0) {
            const av_w = if (is_row) main_size else cross_size;
            const av_h = if (is_row) cross_size else main_size;
            const intr = self.measure_intrinsic_size(child_id, av_w, av_h, depth + 1);
            const main = basis orelse sm orelse (if (is_row) intr.width else intr.height);
            const cross = sc orelse (if (is_row) intr.height else intr.width);
            return .{
                .main = main,
                .cross = cross,
                .grow = grow,
                .shrink = shrink,
                .min_main = @max(min_m, @min(min_auto, main)),
                .max_main = max_m,
                .has_content = true,
            };
        }
        if (basis) |b| return .{
            .main = b,
            .cross = sc orelse 0,
            .grow = grow,
            .shrink = shrink,
            .min_main = @max(min_m, @min(min_auto, b)),
            .max_main = max_m,
            .has_content = true,
        };
        if (sm) |v| return .{
            .main = v,
            .cross = sc orelse 0,
            .grow = grow,
            .shrink = shrink,
            .min_main = @max(min_m, @min(min_auto, v)),
            .max_main = max_m,
            .has_content = true,
        };
        return .{
            .main = 0,
            .cross = sc orelse 0,
            .grow = grow,
            .shrink = shrink,
            .min_main = min_m,
            .max_main = max_m,
            .has_content = false,
        };
    }

    // Greedily packs children into lines, stacking lines on the cross axis with
    // cross gap = the other axis' gap. Each line distributes its own leftover and
    // aligns within its own cross height. no_wrap never reaches here.
    fn layout_flex_wrap(
        self: *LayoutEngine,
        node: *LayoutNode,
        parent_origin: Point(f32),
        content_width: f32,
        content_height: f32,
        depth: u32,
    ) Size(f32) {
        if (depth > MAX_LAYOUT_DEPTH) return .{};
        const style = &node.style;
        const is_row = style.flex_direction.is_row();
        const main_size = @max(if (is_row) content_width else content_height, 0);
        const cross_avail = @max(if (is_row) content_height else content_width, 0);
        const main_gap = if (is_row)
            self.resolve_px(style.column_gap)
        else
            self.resolve_px(style.row_gap);
        const cross_gap = if (is_row)
            self.resolve_px(style.row_gap)
        else
            self.resolve_px(style.column_gap);

        const children = self.kids_of(node);
        // Release-safe hard cap: the per-line scratch is a fixed stack buffer, so
        // children past MAX_FLEX_CHILDREN are dropped rather than smashing the
        // stack. Asserts in debug; a UI row should never approach this.
        std.debug.assert(children.len <= MAX_FLEX_CHILDREN);
        const n = @min(children.len, MAX_FLEX_CHILDREN);

        // grid_cols (when set) turns the wrap row into N equal-width tracks: resolve
        // N from the container width, size every child to one track, and pack exactly
        // N per line (count break, not width). A count break can't drift early on FP
        // the way a width compare would, and a min-floored card can't widen a track.
        const cols_opt: ?usize = if (style.grid_cols) |gc| gc.resolve(main_size) else null;
        const grid_track: ?f32 = if (cols_opt) |c| blk: {
            const cf: f32 = @floatFromInt(c);
            break :blk @max((main_size - main_gap * (cf - 1)) / cf, 0);
        } else null;

        var base: [MAX_FLEX_CHILDREN]ChildBase = undefined;
        for (children[0..n], 0..) |child_id, i| {
            base[i] = self.child_base(
                child_id,
                is_row,
                grid_track orelse main_size,
                cross_avail,
                depth,
            );
            if (grid_track) |tw| {
                base[i].main = tw;
                base[i].min_main = 0;
                base[i].max_main = tw;
                base[i].grow = 0;
                base[i].shrink = 0;
            }
        }

        const main_pad_start = self.resolve_px(
            if (is_row) style.padding.left else style.padding.top,
        );
        const cross_pad_start = self.resolve_px(
            if (is_row) style.padding.top else style.padding.left,
        );

        if (cols_opt) |cols| {
            // Liveness: the placement loop advances by `cols` each step, so a 0
            // would spin forever on the render thread. resolve() floors at 1 in
            // theme.zig; assert it here where the loop actually depends on it.
            std.debug.assert(cols >= 1);
            const main_pad_end = self.resolve_px(
                if (is_row) style.padding.right else style.padding.bottom,
            );
            const cross_pad_end = self.resolve_px(
                if (is_row) style.padding.bottom else style.padding.right,
            );
            var cursor: f32 = cross_pad_start;
            var lo: usize = 0;
            while (lo < n) {
                const hi = @min(lo + cols, n);
                const lc = self.place_flex_line(node, parent_origin, .{
                    .base = &base,
                    .lo = lo,
                    .hi = hi,
                    .is_row = is_row,
                    .main_size = main_size,
                    .main_gap = main_gap,
                    .main_pad_start = main_pad_start,
                    .cross_offset = cursor,
                    .depth = depth,
                });
                cursor += lc;
                lo = hi;
                if (lo < n) cursor += cross_gap;
            }
            const total_main = main_pad_start + main_size + main_pad_end;
            const final_cross = cursor + cross_pad_end;
            return if (is_row)
                Size(f32){ .width = total_main, .height = final_cross }
            else
                Size(f32){ .width = final_cross, .height = total_main };
        }

        var cross_cursor: f32 = cross_pad_start;
        var line_start: usize = 0;
        var line_main: f32 = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const is_first = i == line_start;
            // Pack by the item's EFFECTIVE main extent: a child floored to its
            // min_main (place_flex_line never shrinks below it) occupies min_main,
            // not its smaller content base. Using base.main alone would mis-decide
            // the break (a min-floored card overflows the line instead of wrapping).
            const eff = @max(base[i].main, base[i].min_main);
            const add = eff + (if (is_first) 0 else main_gap);
            if (!is_first and line_main + add > main_size) {
                const lc = self.place_flex_line(node, parent_origin, .{
                    .base = &base,
                    .lo = line_start,
                    .hi = i,
                    .is_row = is_row,
                    .main_size = main_size,
                    .main_gap = main_gap,
                    .main_pad_start = main_pad_start,
                    .cross_offset = cross_cursor,
                    .depth = depth,
                });
                cross_cursor += lc + cross_gap;
                line_start = i;
                line_main = eff;
            } else {
                line_main += add;
            }
        }
        var total_cross: f32 = cross_pad_start;
        if (line_start < n) {
            const lc = self.place_flex_line(node, parent_origin, .{
                .base = &base,
                .lo = line_start,
                .hi = n,
                .is_row = is_row,
                .main_size = main_size,
                .main_gap = main_gap,
                .main_pad_start = main_pad_start,
                .cross_offset = cross_cursor,
                .depth = depth,
            });
            total_cross = cross_cursor + lc;
        }

        const main_pad_end = self.resolve_px(
            if (is_row) style.padding.right else style.padding.bottom,
        );
        const cross_pad_end = self.resolve_px(
            if (is_row) style.padding.bottom else style.padding.right,
        );
        const total_main = main_pad_start + main_size + main_pad_end;
        const final_cross = total_cross + cross_pad_end;
        return if (is_row)
            Size(f32){ .width = total_main, .height = final_cross }
        else
            Size(f32){ .width = final_cross, .height = total_main };
    }

    // Args for one wrapped-line placement; struct keeps place_flex_line's call
    // sites readable (a flat positional list would run well past the col cap).
    const FlexLineParams = struct {
        base: *const [MAX_FLEX_CHILDREN]ChildBase,
        lo: usize,
        hi: usize,
        is_row: bool,
        main_size: f32,
        main_gap: f32,
        main_pad_start: f32,
        cross_offset: f32,
        depth: u32,
    };

    fn place_flex_line(
        self: *LayoutEngine,
        node: *LayoutNode,
        parent_origin: Point(f32),
        p: FlexLineParams,
    ) f32 {
        const style = &node.style;
        const children = self.kids_of(node);
        const base = p.base;
        const lo = p.lo;
        const hi = p.hi;
        const is_row = p.is_row;
        const main_size = p.main_size;
        const main_gap = p.main_gap;
        const cross_offset = p.cross_offset;
        const depth = p.depth;
        std.debug.assert(lo <= hi);
        std.debug.assert(hi <= children.len);
        const count = hi - lo;

        var total_fixed: f32 = 0;
        var total_grow: f32 = 0;
        var total_shrink_weight: f32 = 0;
        var line_cross: f32 = 0;
        var k: usize = lo;
        while (k < hi) : (k += 1) {
            // Grow from the item's effective floor (max of basis and min): a child
            // clamped UP to its min must occupy min in the free-space math, else a
            // growing sibling overruns the line (a min-width card pushes the row
            // past the container).
            const eff = @max(base[k].main, base[k].min_main);
            total_fixed += eff;
            total_grow += base[k].grow;
            // CSS shrink weight is shrink * base; a 0-base item never shrinks.
            total_shrink_weight += base[k].shrink * eff;
            line_cross = @max(line_cross, base[k].cross);
        }
        const total_gap = main_gap * @as(f32, @floatFromInt(if (count > 1) count - 1 else 0));
        const free = main_size - total_fixed - total_gap;
        const remaining = @max(free, 0);
        const flex_unit = if (total_grow > 0) remaining / total_grow else 0;
        // Overflow (free < 0) distributes the negative space by shrink*base weight.
        const overflow = @max(-free, 0);
        const shrink_unit = if (overflow > 0 and total_shrink_weight > 0)
            overflow / total_shrink_weight
        else
            0;

        var main_offset: f32 = p.main_pad_start;
        var justify_gap: f32 = 0;
        if (total_grow == 0 and remaining > 0) {
            switch (style.justify_content) {
                .flex_start => {},
                .flex_end => main_offset += remaining,
                .center => main_offset += remaining / 2,
                .space_between => {
                    if (count > 1) justify_gap = remaining / @as(f32, @floatFromInt(count - 1));
                },
                .space_around => {
                    const s = remaining / @as(f32, @floatFromInt(count));
                    main_offset += s / 2;
                    justify_gap = s;
                },
                .space_evenly => {
                    const s = remaining / @as(f32, @floatFromInt(count + 1));
                    main_offset += s;
                    justify_gap = s;
                },
            }
        }

        k = lo;
        while (k < hi) : (k += 1) {
            const child_id = children[k];
            std.debug.assert(child_id.index < self.nodes.items.len);
            const child = &self.nodes.items[child_id.index];
            // Grow adds, shrink subtracts (shrink*base weighted), floored at the
            // child's min-main and never below 0.
            const eff = @max(base[k].main, base[k].min_main);
            const shrink_take = shrink_unit * base[k].shrink * eff;
            const grown = eff + flex_unit * base[k].grow - shrink_take;
            const actual_main = @max(@min(grown, base[k].max_main), base[k].min_main);
            var actual_cross = base[k].cross;
            var cross_in_line: f32 = 0;

            const aligns = if (child.style.align_self != .auto)
                @as(AlignItems, @fromBackingInt(@intCast(@backingInt(child.style.align_self) - 1)))
            else
                style.align_items;
            switch (aligns) {
                .flex_start => {},
                .flex_end => cross_in_line = line_cross - actual_cross,
                .center => cross_in_line = (line_cross - actual_cross) / 2,
                .stretch => {
                    const explicit = if (is_row)
                        self.resolve_length(child.style.height, line_cross)
                    else
                        self.resolve_length(child.style.width, line_cross);
                    if (explicit == null and line_cross > actual_cross) actual_cross = line_cross;
                },
                .baseline => {},
            }

            if (is_row) {
                child.computed_bounds = .{
                    .origin = .{
                        .x = parent_origin.x + main_offset,
                        .y = parent_origin.y + cross_offset + cross_in_line,
                    },
                    .size = .{ .width = actual_main, .height = actual_cross },
                };
            } else {
                child.computed_bounds = .{
                    .origin = .{
                        .x = parent_origin.x + cross_offset + cross_in_line,
                        .y = parent_origin.y + main_offset,
                    },
                    .size = .{ .width = actual_cross, .height = actual_main },
                };
            }
            self.layout_node(
                child_id,
                child.computed_bounds,
                depth + 1,
                child.computed_bounds.size,
            );
            const final_main = if (is_row)
                child.computed_bounds.size.width
            else
                child.computed_bounds.size.height;
            main_offset += final_main + main_gap + justify_gap;
        }
        return line_cross;
    }

    // A new compute: measurements from older ones are stale. The memo holds one entry a node, sized
    // exactly (no doubling slack) and given back with the node pool (note_frame_use): a skipped
    // compute never gets here, so counting computes here would never see a quiet window.
    // Without the room the memo is off for this compute and layout measures without it.
    fn begin_memo(self: *LayoutEngine) void {
        self.memo_gen +%= 1;
        if (self.memo_gen == 0) self.memo_gen = 1; // 0 marks an entry never written
        const n = self.live; // the nodes of this frame so far
        if (self.memo.items.len < n) {
            self.memo.ensureTotalCapacityPrecise(self.allocator, n) catch return;
            self.memo.appendNTimesAssumeCapacity(.{}, n - self.memo.items.len);
        }
        std.debug.assert(self.memo.items.len >= n);
        std.debug.assert(self.memo_gen != 0);
    }

    fn measure_intrinsic_size(
        self: *LayoutEngine,
        id: LayoutId,
        available_width: f32,
        available_height: f32,
        depth: u32,
    ) Size(f32) {
        const off = !self.memo_enabled or id.is_nil() or id.index >= self.memo.items.len;
        if (off or depth > MAX_LAYOUT_DEPTH)
            return self.measure_intrinsic_unmemoed(id, available_width, available_height, depth);
        const key = pack_key(available_width, available_height);
        const memo = &self.memo.items[id.index];
        if (memo.get(self.memo_gen, key)) |size| return size;
        // Only begin_memo resizes the array, so `memo` still points at this node's entry.
        const size = self.measure_intrinsic_unmemoed(id, available_width, available_height, depth);
        memo.put(self.memo_gen, key, size);
        return size;
    }

    // A leaf's measure_fn for `proposal`, through the memo.
    fn leaf_measure(self: *LayoutEngine, id: LayoutId, proposal: SizeProposal) Size(f32) {
        const node = &self.nodes.items[id.index];
        const measure_fn = node.measure_fn.?;
        std.debug.assert(node.measure_ctx != null);
        std.debug.assert(id.index < self.live);
        if (!self.memo_enabled or id.index >= self.memo.items.len)
            return measure_fn(node.measure_ctx.?, proposal);
        if (!proposal.min_content) if (self.natural_size(id.index, node)) |nat| {
            if (proposal.width == null or proposal.width.? >= nat.width) {
                // Tests hold a custom measure to the contract: the kept size is what it says.
                if (self.verify_skips) {
                    const real = finite_size(measure_fn(node.measure_ctx.?, proposal));
                    std.debug.assert(real.width == nat.width and real.height == nat.height);
                }
                return nat;
            }
        };
        const key = proposal_key(proposal);
        const memo = &self.memo.items[id.index];
        if (memo.get(self.memo_gen, key)) |size| return size;
        const size = measure_fn(node.measure_ctx.?, proposal);
        memo.put(self.memo_gen, key, size);
        return size;
    }

    fn measure_intrinsic_unmemoed(
        self: *LayoutEngine,
        id: LayoutId,
        available_width: f32,
        available_height: f32,
        depth: u32,
    ) Size(f32) {
        if (depth > MAX_LAYOUT_DEPTH) return .{};
        if (id.is_nil()) return .{ .width = 0, .height = 0 };
        std.debug.assert(id.index < self.nodes.items.len);

        const node = &self.nodes.items[id.index];
        const style = &node.style;
        const box = self.intrinsic_box(style, available_width, available_height);
        if (box.explicit_w != null and box.explicit_h != null) {
            return .{ .width = box.explicit_w.?, .height = box.explicit_h.? };
        }
        if (style.layers) return self.intrinsic_layers(node, box, depth);
        // Height-for-width: a wrap row fills the width and stacks lines, so its
        // intrinsic HEIGHT depends on how many lines the children break into at
        // this width. The single-line sum would under-report it and a parent
        // stacking a sibling underneath us would overlap.
        const wraps = style.flex_wrap != .no_wrap and node.kids_len > 1;
        if (style.flex_direction.is_row() and wraps) {
            // Same release-safe cap as layout_flex_wrap; both passes must agree on
            // the line count, so assert the bound here too (dropping past it would
            // under-report the stacked height the parent reserves for us).
            std.debug.assert(node.kids_len <= MAX_FLEX_CHILDREN);
            const kids = self.kids_of(node)[0..@min(node.kids_len, MAX_FLEX_CHILDREN)];
            if (style.grid_cols) |gc| return self.intrinsic_grid(style, kids, gc, box, depth);
            return self.intrinsic_wrap(style, kids, box, depth);
        }
        return self.intrinsic_flex(node, box, depth);
    }

    // A node's own extent for intrinsic sizing: what its style fixes, its padding, and the
    // room its children get.
    fn intrinsic_box(
        self: *LayoutEngine,
        style: *const Style,
        avail_w: f32,
        avail_h: f32,
    ) IntrinsicBox {
        const pad_h = self.resolve_px(style.padding.left) + self.resolve_px(style.padding.right);
        const pad_v = self.resolve_px(style.padding.top) + self.resolve_px(style.padding.bottom);
        const explicit_w = self.resolve_length(style.width, avail_w);
        const explicit_h = self.resolve_length(style.height, avail_h);
        const box: IntrinsicBox = .{
            .explicit_w = explicit_w,
            .explicit_h = explicit_h,
            .pad_h = pad_h,
            .pad_v = pad_v,
            .content_w = @max(explicit_w orelse (avail_w - pad_h), 0),
            .content_h = @max(explicit_h orelse (avail_h - pad_v), 0),
        };
        std.debug.assert(box.content_w >= 0 and box.content_h >= 0);
        // By construction (@max drops a NaN), whatever the style holds.
        std.debug.assert(!std.math.isNan(box.content_w) and !std.math.isNan(box.content_h));
        return box;
    }

    // A layers box overlaps its children, so it is as big as the biggest one on each
    // axis. Measuring it like a row would add their widths together.
    fn intrinsic_layers(
        self: *LayoutEngine,
        node: *const LayoutNode,
        box: IntrinsicBox,
        depth: u32,
    ) Size(f32) {
        std.debug.assert(node.style.layers);
        var w: f32 = 0;
        var h: f32 = 0;
        for (self.kids_of(node)) |child_id| {
            const cw = box.content_w;
            const cs = self.measure_child(child_id, cw, cw, box.content_h, depth);
            w = @max(w, cs.width);
            h = @max(h, cs.height);
        }
        std.debug.assert(w >= 0 and h >= 0);
        return box.around(w, h);
    }

    // grid_cols: ceil(n/cols) lines of equal tracks. Mirror the layout pass exactly (track
    // width, count break) so the reported height matches what gets laid out - else a sibling
    // below overlaps the last grid row.
    fn intrinsic_grid(
        self: *LayoutEngine,
        style: *const Style,
        kids: []const LayoutId,
        gc: tokens.GridCols,
        box: IntrinsicBox,
        depth: u32,
    ) Size(f32) {
        const main_gap = self.resolve_px(style.column_gap);
        const cols: usize = gc.resolve(box.content_w);
        std.debug.assert(cols >= 1); // == 0 would never reset on_line
        const cf: f32 = @floatFromInt(cols);
        const track = @max((box.content_w - main_gap * (cf - 1)) / cf, 0);
        var lines = Lines{};
        var on_line: usize = 0;
        for (kids) |child_id| {
            if (on_line == cols) {
                lines.close();
                on_line = 0;
            }
            const cb = self.child_base(child_id, true, track, box.content_h, depth);
            lines.cross = @max(lines.cross, cb.cross);
            on_line += 1;
        }
        if (on_line > 0) lines.close();
        std.debug.assert(lines.count <= kids.len);
        return box.around(box.content_w, lines.height(self.resolve_px(style.row_gap)));
    }

    // A wrap row packs its children greedily into lines at the content width.
    fn intrinsic_wrap(
        self: *LayoutEngine,
        style: *const Style,
        kids: []const LayoutId,
        box: IntrinsicBox,
        depth: u32,
    ) Size(f32) {
        const main_gap = self.resolve_px(style.column_gap);
        std.debug.assert(style.flex_wrap != .no_wrap);
        var lines = Lines{};
        var line_main: f32 = 0;
        var on_line: usize = 0;
        for (kids) |child_id| {
            // `depth` as the flex pass passes it, so the memo holds one answer.
            const cb = self.child_base(child_id, true, box.content_w, box.content_h, depth);
            // Pack by effective extent (max of base + min_main), matching
            // layout_flex_wrap exactly so the measured line count == the laid-out
            // one; else the parent reserves too little and the next sibling overlaps.
            const eff = @max(cb.main, cb.min_main);
            const add = eff + (if (on_line > 0) main_gap else 0);
            if (on_line > 0 and line_main + add > box.content_w) {
                lines.close();
                line_main = eff;
                lines.cross = cb.cross;
                on_line = 1;
            } else {
                line_main += add;
                lines.cross = @max(lines.cross, cb.cross);
                on_line += 1;
            }
        }
        if (on_line > 0) lines.close();
        std.debug.assert(lines.count <= kids.len);
        return box.around(box.content_w, lines.height(self.resolve_px(style.row_gap)));
    }

    // A row or column on one line: children add up on the main axis, the biggest sets the
    // cross axis.
    fn intrinsic_flex(
        self: *LayoutEngine,
        node: *const LayoutNode,
        box: IntrinsicBox,
        depth: u32,
    ) Size(f32) {
        const style = &node.style;
        std.debug.assert(!style.layers);
        const is_row = style.flex_direction.is_row();
        const gap = self.resolve_px(if (is_row) style.column_gap else style.row_gap);
        const cw = box.content_w;
        const ch = box.content_h;
        var total_main: f32 = 0;
        var max_cross: f32 = 0;
        // Row children share the main-axis width; measure each at what's LEFT after the ones
        // before it, so a wrapping child (text next to a fixed key/indent) reports its real,
        // taller height instead of a single line at the full width - otherwise a parent
        // stacking a sibling underneath reserves too little and they overlap. Columns give
        // every child the full width (they stack), so this narrowing is row-only and never
        // enlarges the estimate.
        var used_main: f32 = 0;
        // A growing child also shares the row with the fixed siblings after it (a label before
        // a trailing button), so reserve their widths too when measuring it.
        var fixed_after: f32 = 0;
        if (is_row) {
            for (self.kids_of(node)) |child_id| {
                if (self.nodes.items[child_id.index].style.flex_grow > 0) continue;
                fixed_after += self.measure_child(child_id, cw, cw, ch, depth).width + gap;
            }
        }
        for (self.kids_of(node)) |child_id| {
            const grows = self.nodes.items[child_id.index].style.flex_grow > 0;
            if (is_row and !grows) {
                fixed_after -= self.measure_child(child_id, cw, cw, ch, depth).width + gap;
            }
            const avail_w = if (!is_row)
                cw
            else if (grows)
                @max(cw - used_main - @max(fixed_after, 0), 0)
            else
                @max(cw - used_main, 0);
            const child_size = self.measure_child(child_id, avail_w, cw, ch, depth);
            const child_main = if (is_row) child_size.width else child_size.height;
            total_main += child_main;
            max_cross = @max(max_cross, if (is_row) child_size.height else child_size.width);
            if (is_row) used_main += child_main + gap;
        }
        if (node.kids_len > 1) total_main += gap * @as(f32, @floatFromInt(node.kids_len - 1));
        std.debug.assert(node.kids_start + node.kids_len <= self.kids.items.len);
        return if (is_row) box.around(total_main, max_cross) else box.around(max_cross, total_main);
    }

    // One child's intrinsic size, offered `avail_w` across (percent widths resolve against
    // `content_width`), as its parent's intrinsic measure counts it: clamped to the child's
    // px min and max as the layout pass will clamp it, or a min_width wider than the content
    // (a one-digit badge kept round) is drawn wider than the parent made room for. A percent
    // bound is left out: against a parent still being sized it is cyclic, so it counts as
    // indefinite, as CSS and the min-content probe treat it.
    fn measure_child(
        self: *LayoutEngine,
        child_id: LayoutId,
        avail_w: f32,
        content_width: f32,
        content_height: f32,
        depth: u32,
    ) Size(f32) {
        std.debug.assert(!child_id.is_nil()); // a parent's kids are registered nodes
        std.debug.assert(child_id.index < self.nodes.items.len);
        const child = &self.nodes.items[child_id.index];
        const offer: SizeProposal = .{ .width = avail_w, .height = content_height };
        const raw: Size(f32) = if (child.measure_fn != null)
            finite_size(self.leaf_measure(child_id, offer))
        else if (child.kids_len > 0)
            self.measure_intrinsic_size(child_id, avail_w, content_height, depth + 1)
        else
            .{
                .width = self.resolve_length(child.style.width, content_width) orelse 0,
                .height = self.resolve_length(child.style.height, content_height) orelse 0,
            };
        const st = &child.style;
        return .{
            .width = clamp_px(raw.width, st.min_width, st.max_width),
            .height = clamp_px(raw.height, st.min_height, st.max_height),
        };
    }

    fn resolve_length(self: *LayoutEngine, len: Length, parent: f32) ?f32 {
        _ = self;
        return switch (len) {
            .auto => null,
            .px => |v| v,
            .percent => |v| parent * v / 100.0,
        };
    }

    // clamp_axis for px bounds only (max first, then min, floored at 0); percent and auto
    // bounds leave the size as it is.
    fn clamp_px(value: f32, min_len: Length, max_len: Length) f32 {
        var out = value;
        if (max_len == .px) out = @min(out, @max(max_len.px, 0));
        if (min_len == .px) out = @max(out, @max(min_len.px, 0));
        // Hold for any value and bound, NaN and infinities too (@max/@min drop a NaN).
        std.debug.assert(min_len != .px or out >= @max(min_len.px, 0));
        std.debug.assert(min_len == .px or max_len != .px or out <= @max(max_len.px, 0));
        return out;
    }

    // Clamp one axis size to [min, max] resolved against `parent`. .auto bounds
    // are unconstrained. Per CSS, min wins when min > max (apply max first, then
    // min). Negative resolved bounds are floored at 0.
    fn clamp_axis(
        self: *LayoutEngine,
        value: f32,
        min_len: Length,
        max_len: Length,
        parent: f32,
    ) f32 {
        var out = value;
        if (self.resolve_length(max_len, parent)) |mx| out = @min(out, @max(mx, 0));
        if (self.resolve_length(min_len, parent)) |mn| out = @max(out, @max(mn, 0));
        return out;
    }

    // A flex child's hard floor on the main axis: its min-main (0 if .auto), used
    // as the shrink floor so a child never shrinks below its min size or below 0.
    fn min_main(self: *LayoutEngine, child: *LayoutNode, is_row: bool, parent: f32) f32 {
        const len = if (is_row) child.style.min_width else child.style.min_height;
        const mn = self.resolve_length(len, parent) orelse 0;
        return @max(mn, 0);
    }

    // Min-content extent of a subtree along the main axis (width when is_row): the
    // smallest it can be without breaking unbreakable content. A leaf measures at
    // main=0 (for text, its widest word); a container sums children on its own main
    // axis (no_wrap), else takes the max (cross axis or wrap). Feeds the CSS flex
    // auto-min shrink floor in child_base, which caps it at the child's base extent.
    // A node's min-content main size, once per axis per compute: every flex level above a
    // node asks for it, and each answer walks the node's whole subtree, so without the memo a
    // node deep in a table would be walked once per ancestor level.
    fn min_content_main(self: *LayoutEngine, child_id: LayoutId, is_row: bool, depth: u32) f32 {
        std.debug.assert(child_id.index < self.nodes.items.len);
        const off = !self.memo_enabled or child_id.index >= self.memo.items.len;
        if (off or depth > MAX_LAYOUT_DEPTH)
            return self.min_content_unmemoed(child_id, is_row, depth);
        const memo = &self.memo.items[child_id.index];
        if (memo.get_min_content(self.memo_gen, is_row)) |v| return v;
        // Only begin_memo resizes the array, so `memo` still points at this node's entry.
        const v = self.min_content_unmemoed(child_id, is_row, depth);
        memo.put_min_content(self.memo_gen, is_row, v);
        return v;
    }

    fn min_content_unmemoed(self: *LayoutEngine, child_id: LayoutId, is_row: bool, depth: u32) f32 {
        if (depth > MAX_LAYOUT_DEPTH) return 0;
        std.debug.assert(child_id.index < self.nodes.items.len);
        if (builtin.is_test) self.min_content_runs += 1;
        const child = &self.nodes.items[child_id.index];

        // An explicit min on the main axis overrides the automatic min-content probe
        // (CSS: an explicit min-size replaces the content minimum). This is what lets
        // a scroll viewport (min-height:0) report a 0 min so a fixed-height ancestor
        // can bound it, instead of inheriting its tall, clipped child's height.
        const explicit_min = if (is_row) child.style.min_width else child.style.min_height;
        if (explicit_min != .auto) return self.resolve_length(explicit_min, 0) orelse 0;

        if (child.measure_fn != null) {
            if (is_row) {
                const m = finite_size(self.leaf_measure(child_id, .{ .min_content = true }));
                return m.width;
            }
            // Column main axis: min-content height is the natural single-line height.
            const m = finite_size(self.leaf_measure(child_id, .{}));
            return m.height;
        }

        const kids = self.kids_of(child);
        if (kids.len == 0) return 0;

        const style = &child.style;
        const same_axis = style.flex_direction.is_row() == is_row;
        const sums = same_axis and style.flex_wrap == .no_wrap and !style.layers;
        const pad_main = if (is_row)
            self.resolve_px(style.padding.left) + self.resolve_px(style.padding.right)
        else
            self.resolve_px(style.padding.top) + self.resolve_px(style.padding.bottom);
        const gap = if (is_row)
            self.resolve_px(style.column_gap)
        else
            self.resolve_px(style.row_gap);

        std.debug.assert(kids.len <= MAX_FLEX_CHILDREN);
        const cap = @min(kids.len, MAX_FLEX_CHILDREN);
        var acc: f32 = 0;
        var count: usize = 0;
        for (kids[0..cap]) |kid_id| {
            const mc = self.min_content_main(kid_id, is_row, depth + 1);
            if (sums) {
                acc += mc;
                count += 1;
            } else {
                acc = @max(acc, mc);
            }
        }
        if (sums and count > 1) acc += gap * @as(f32, @floatFromInt(count - 1));
        return acc + pad_main;
    }

    // A flex child's hard ceiling on the main axis: its max-main, used to cap the
    // grown size so flex-grow never overshoots max_width. Unbounded (.auto) maps
    // to floatMax so the @min is a no-op.
    fn max_main(self: *LayoutEngine, child: *LayoutNode, is_row: bool, parent: f32) f32 {
        const len = if (is_row) child.style.max_width else child.style.max_height;
        const mx = self.resolve_length(len, parent) orelse return std.math.floatMax(f32);
        return @max(mx, 0);
    }

    fn resolve_px(self: *LayoutEngine, len: Length) f32 {
        _ = self;
        return switch (len) {
            .px => |v| v,
            else => 0,
        };
    }
};

test "layers sizes to its largest child, not the sum of them" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A centered column holding a layers box (styled as zigui.layers builds it) of two
    // children 34 wide: the stack must be 34 wide, not 68 as a row would add them up.
    // It still grows along the column, so it is as tall as the column.
    const col = try eng.add_node(.{
        .display = .flex,
        .flex_direction = .column,
        .align_items = .center,
        .width = .{ .px = 44 },
        .height = .{ .px = 44 },
    });
    const stack = try eng.add_node(.{ .layers = true, .flex_grow = 1 });
    const a = try eng.add_node(.{ .width = .{ .px = 34 }, .height = .{ .px = 34 } });
    const b = try eng.add_node(.{ .width = .{ .px = 34 }, .height = .{ .px = 20 } });
    try eng.add_child(stack, a);
    try eng.add_child(stack, b);
    try eng.add_child(col, stack);
    eng.set_root(col);
    eng.compute(.{ .width = 200, .height = 200 });

    const bs = eng.get_bounds(stack);
    try std.testing.expectEqual(@as(f32, 34), bs.size.width);
    try std.testing.expectEqual(@as(f32, 44), bs.size.height);
    try std.testing.expectEqual(@as(f32, 5), bs.origin.x);
}

test "LayoutEngine basic single root" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    const root = try eng.add_node(.{ .width = .{ .px = 100 }, .height = .{ .px = 50 } });
    eng.set_root(root);
    eng.compute(.{ .width = 200, .height = 200 });

    const b = eng.get_bounds(root);
    try std.testing.expect(b.size.width == 100 and b.size.height == 50);
}

test "LayoutEngine flex row distributes" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    const parent = try eng.add_node(.{
        .display = .flex,
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 50 },
    });
    const a = try eng.add_node(.{ .width = .{ .px = 60 }, .height = .{ .px = 50 } });
    const b = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 50 } });
    try eng.add_child(parent, a);
    try eng.add_child(parent, b);
    eng.set_root(parent);
    eng.compute(.{ .width = 200, .height = 200 });

    const ba = eng.get_bounds(a);
    const bb = eng.get_bounds(b);
    try std.testing.expect(ba.origin.x == 0 and ba.size.width == 60);
    try std.testing.expect(bb.origin.x == 60 and bb.size.width == 40);
}

test "LayoutEngine display none collapses" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    const root = try eng.add_node(.{ .display = .none, .width = .{ .px = 100 } });
    eng.set_root(root);
    eng.compute(.{ .width = 200, .height = 200 });

    const b = eng.get_bounds(root);
    try std.testing.expect(b.size.width == 0 and b.size.height == 0);
}

test "LayoutEngine flex wrap breaks lines" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Three 40px boxes in a 100px row, 10px gaps: 40+10+40=90 fits, the third
    // (would be 140) wraps to a second line stacked by the 10px row_gap.
    const parent = try eng.add_node(.{
        .display = .flex,
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .width = .{ .px = 100 },
        .column_gap = .{ .px = 10 },
        .row_gap = .{ .px = 10 },
    });
    const a = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } });
    const b2 = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } });
    const c = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } });
    try eng.add_child(parent, a);
    try eng.add_child(parent, b2);
    try eng.add_child(parent, c);
    eng.set_root(parent);
    eng.compute(.{ .width = 100, .height = 200 });

    const ba = eng.get_bounds(a);
    const bb = eng.get_bounds(b2);
    const bc = eng.get_bounds(c);
    try std.testing.expect(ba.origin.x == 0 and ba.origin.y == 0);
    try std.testing.expect(bb.origin.x == 50 and bb.origin.y == 0);
    try std.testing.expect(bc.origin.x == 0 and bc.origin.y == 30);
}

test "percent width resolves once, not per nesting level" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A 50%-wide child in a 200px row is 100, not 50 (resolving the percent twice
    // would give 50% of the already-resolved 100).
    const root = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 100 },
    });
    const child = try eng.add_node(.{ .width = .{ .percent = 50 }, .height = .{ .px = 100 } });
    try eng.add_child(root, child);
    eng.set_root(root);
    eng.compute(.{ .width = 200, .height = 100 });

    try std.testing.expect(eng.get_bounds(child).size.width == 100);
}

test "nested container stretches to parent cross axis" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A row with intrinsic content inside a 300px column should still fill the
    // column width (align stretch), not collapse to its 40px content.
    const col = try eng.add_node(.{
        .flex_direction = .column,
        .width = .{ .px = 300 },
        .height = .{ .px = 200 },
    });
    const row = try eng.add_node(.{ .flex_direction = .row });
    const leaf = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 30 } });
    try eng.add_child(col, row);
    try eng.add_child(row, leaf);
    eng.set_root(col);
    eng.compute(.{ .width = 300, .height = 200 });

    try std.testing.expect(eng.get_bounds(row).size.width == 300);
}

test "flex grow stacks on top of a base size" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Two 50px children that each grow=1 in a 200px row: remaining 100 splits
    // 50/50, so each ends at 100.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 50 },
    });
    const a = try eng.add_node(.{
        .width = .{ .px = 50 },
        .height = .{ .px = 50 },
        .flex_grow = 1,
    });
    const b = try eng.add_node(.{
        .width = .{ .px = 50 },
        .height = .{ .px = 50 },
        .flex_grow = 1,
    });
    try eng.add_child(row, a);
    try eng.add_child(row, b);
    eng.set_root(row);
    eng.compute(.{ .width = 200, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 100);
    const b_bounds = eng.get_bounds(b);
    try std.testing.expect(b_bounds.origin.x == 100 and b_bounds.size.width == 100);
}

test "flex grow accounts for a min-clamped sibling, no overflow" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A grows from its min floor (200), not its small basis (50): that floor must
    // count in the free space so B's grow can't overrun the 300px row. Clamping A
    // up to 200 after distributing grow would overflow the row by 50.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .width = .{ .px = 300 },
        .height = .{ .px = 50 },
    });
    const a = try eng.add_node(.{
        .width = .{ .px = 50 },
        .min_width = .{ .px = 200 },
        .height = .{ .px = 50 },
        .flex_grow = 1,
    });
    const b = try eng.add_node(.{
        .width = .{ .px = 50 },
        .height = .{ .px = 50 },
        .flex_grow = 1,
    });
    try eng.add_child(row, a);
    try eng.add_child(row, b);
    eng.set_root(row);
    eng.compute(.{ .width = 300, .height = 50 });

    try std.testing.expect(eng.get_bounds(a).size.width == 225);
    const bb = eng.get_bounds(b);
    try std.testing.expect(bb.origin.x == 225 and bb.size.width == 75);
}

test "flex grow is capped by max_width" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A bare grow child in a 200px row would fill to 200, but max_width=80 caps
    // it: the box and its child-layout track stay 80 (a lone wrapped card whose
    // header row must not spill its icon past the clamped width).
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 50 },
    });
    const a = try eng.add_node(.{
        .flex_grow = 1,
        .max_width = .{ .px = 80 },
        .height = .{ .px = 50 },
    });
    try eng.add_child(row, a);
    eng.set_root(row);
    eng.compute(.{ .width = 200, .height = 50 });

    try std.testing.expect(eng.get_bounds(a).size.width == 80);
}

test "flex wrap handles a full MAX_FLEX_CHILDREN line without overflow" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Exactly the fixed-buffer max: must lay out without smashing the stack
    // scratch (the release cap @min protects beyond this; debug asserts it).
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .width = .{ .px = 1000 },
    });
    var i: usize = 0;
    while (i < LayoutEngine.MAX_FLEX_CHILDREN) : (i += 1) {
        const c = try eng.add_node(.{ .width = .{ .px = 10 }, .height = .{ .px = 10 } });
        try eng.add_child(row, c);
    }
    eng.set_root(row);
    eng.compute(.{ .width = 1000, .height = 1000 });

    try std.testing.expect(eng.get_bounds(row).size.width == 1000);
}

test "clear reuses node slots across frames (no per-frame alloc growth)" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Build, clear, rebuild: the second frame must reuse slots (nodes pool does
    // not grow) and still compute correct bounds.
    for (0..3) |_| {
        eng.clear();
        const root = try eng.add_node(.{
            .flex_direction = .row,
            .width = .{ .px = 100 },
            .height = .{ .px = 20 },
        });
        const a = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } });
        try eng.add_child(root, a);
        eng.set_root(root);
        eng.compute(.{ .width = 100, .height = 100 });
        try std.testing.expect(eng.get_bounds(a).size.width == 40);
    }
    try std.testing.expect(eng.nodes.items.len == 2); // high-water, never grew
}

test "wrap row reports stacked height so a sibling below doesn't overlap" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A 250px column holding a wrapping grid then a footer. The grid has three
    // 120px boxes, 10px gaps: two fit on line 1 (120+10+120=250), the third
    // wraps, so grid height = 30 + 10 + 30 = 70. The footer must sit at y=70, not
    // overlap at the single-line height of 30.
    const col = try eng.add_node(.{
        .flex_direction = .column,
        .width = .{ .px = 250 },
        .height = .{ .px = 400 },
        .row_gap = .{ .px = 0 },
    });
    const grid = try eng.add_node(.{
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .column_gap = .{ .px = 10 },
        .row_gap = .{ .px = 10 },
    });
    try eng.add_child(col, grid);
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const box = try eng.add_node(.{ .width = .{ .px = 120 }, .height = .{ .px = 30 } });
        try eng.add_child(grid, box);
    }
    const footer = try eng.add_node(.{ .width = .{ .px = 250 }, .height = .{ .px = 20 } });
    try eng.add_child(col, footer);
    eng.set_root(col);
    eng.compute(.{ .width = 250, .height = 400 });

    try std.testing.expect(eng.get_bounds(footer).origin.y == 70);
}

test "a growing row child is measured beside the fixed siblings after it" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A 300px column: a row of [growing text][100px button], then a footer. The text is
    // 250px on one line and wraps at any narrower width into 20px lines. Beside the button
    // it gets 300 - 100 - 10 = 190px, so it wraps to two lines and the row is 40 tall; the
    // footer must sit at y=40, not at the one-line 20 the text would claim at full width.
    const Text = struct {
        fn measure(ctx: *anyopaque, p: SizeProposal) Size(f32) {
            _ = ctx;
            const w = p.width orelse 250;
            const lines: f32 = if (w >= 250) 1 else 2;
            return .{ .width = @min(w, 250), .height = 20 * lines };
        }
    };
    var dummy: u8 = 0;
    const col = try eng.add_node(.{ .flex_direction = .column, .width = .{ .px = 300 }, .height = .{ .px = 400 } });
    const row = try eng.add_node(.{ .flex_direction = .row, .column_gap = .{ .px = 10 } });
    try eng.add_child(col, row);
    const text = try eng.add_node_with_measure(.{ .flex_grow = 1 }, Text.measure, &dummy);
    try eng.add_child(row, text);
    const button = try eng.add_node(.{ .width = .{ .px = 100 }, .height = .{ .px = 32 } });
    try eng.add_child(row, button);
    const footer = try eng.add_node(.{ .width = .{ .px = 300 }, .height = .{ .px = 20 } });
    try eng.add_child(col, footer);
    eng.set_root(col);
    eng.compute(.{ .width = 300, .height = 400 });

    try std.testing.expectEqual(@as(f32, 40), eng.get_bounds(footer).origin.y);
}

test "grid_cols packs exactly N equal tracks per row" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // grid_cols base=2 in a 410px row, 10px gaps: track = (410-10)/2 = 200. Four
    // children make two rows of two; the third wraps below at row_gap 10 (y=60).
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .grid_cols = .{ .base = 2 },
        .width = .{ .px = 410 },
        .height = .{ .px = 400 },
        .column_gap = .{ .px = 10 },
        .row_gap = .{ .px = 10 },
    });
    var ids: [4]LayoutId = undefined;
    for (&ids) |*id| {
        id.* = try eng.add_node(.{ .height = .{ .px = 50 } });
        try eng.add_child(row, id.*);
    }
    eng.set_root(row);
    eng.compute(.{ .width = 410, .height = 400 });

    try std.testing.expect(eng.get_bounds(ids[0]).origin.x == 0);
    try std.testing.expect(eng.get_bounds(ids[0]).size.width == 200);
    try std.testing.expect(eng.get_bounds(ids[1]).origin.x == 210);
    try std.testing.expect(eng.get_bounds(ids[1]).size.width == 200);
    const c2 = eng.get_bounds(ids[2]);
    try std.testing.expect(c2.origin.x == 0 and c2.origin.y == 60);
}

test "grid_cols resolves a responsive column count from the container width" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Same tree, 1000px row, base=1 sm=2 xl=4: at 1000 (>= sm, < xl) it picks 2
    // cols. track = (1000-10)/2 = 495. Second child at x=505, third wraps.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .flex_wrap = .wrap,
        .grid_cols = .{ .base = 1, .sm = 2, .xl = 4 },
        .width = .{ .px = 1000 },
        .height = .{ .px = 400 },
        .column_gap = .{ .px = 10 },
        .row_gap = .{ .px = 10 },
    });
    var ids: [4]LayoutId = undefined;
    for (&ids) |*id| {
        id.* = try eng.add_node(.{ .height = .{ .px = 50 } });
        try eng.add_child(row, id.*);
    }
    eng.set_root(row);
    eng.compute(.{ .width = 1000, .height = 400 });

    try std.testing.expect(eng.get_bounds(ids[1]).origin.x == 505);
    try std.testing.expect(eng.get_bounds(ids[2]).origin.y == 60);
}

test "max_width clamps a node's resolved size" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // width 300 but max_width 120: clamps to 120.
    const root = try eng.add_node(.{
        .width = .{ .px = 300 },
        .height = .{ .px = 40 },
        .max_width = .{ .px = 120 },
    });
    eng.set_root(root);
    eng.compute(.{ .width = 500, .height = 500 });

    try std.testing.expect(eng.get_bounds(root).size.width == 120);
}

test "min_width wins over max_width when they cross" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // width 10, min 80, max 50: max pulls to 50, then min pulls up to 80 (min wins).
    const root = try eng.add_node(.{
        .width = .{ .px = 10 },
        .height = .{ .px = 40 },
        .min_width = .{ .px = 80 },
        .max_width = .{ .px = 50 },
    });
    eng.set_root(root);
    eng.compute(.{ .width = 500, .height = 500 });

    try std.testing.expect(eng.get_bounds(root).size.width == 80);
}

test "flex_shrink distributes negative free space" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Two 100px children (shrink 1 each) in a 120px row: 80px overflow shrinks by
    // shrink*base weight (equal here): 40px off each, 60px each.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 120 },
        .height = .{ .px = 30 },
    });
    const a = try eng.add_node(.{ .width = .{ .px = 100 }, .height = .{ .px = 30 } });
    const b = try eng.add_node(.{ .width = .{ .px = 100 }, .height = .{ .px = 30 } });
    try eng.add_child(row, a);
    try eng.add_child(row, b);
    eng.set_root(row);
    eng.compute(.{ .width = 120, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 60);
    try std.testing.expect(eng.get_bounds(b).size.width == 60);
}

test "a parent's intrinsic width counts a child's min_width, as the badge is drawn" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    // A tab: [label 50][badge: 14 of text, min 16] in an auto row, beside a sibling tab.
    const strip = try eng.add_node(.{ .flex_direction = .row, .width = .{ .px = 300 } });
    const tab = try eng.add_node(.{ .flex_direction = .row, .flex_shrink = 0 });
    const label = try eng.add_node(.{ .width = .{ .px = 50 }, .height = .{ .px = 16 } });
    const badge = try eng.add_node(.{ .flex_direction = .row, .min_width = .{ .px = 16 } });
    const digit = try eng.add_node(.{ .width = .{ .px = 14 }, .height = .{ .px = 16 } });
    const next = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 16 } });
    try eng.add_child(badge, digit);
    try eng.add_child(tab, label);
    try eng.add_child(tab, badge);
    try eng.add_child(strip, tab);
    try eng.add_child(strip, next);
    eng.set_root(strip);
    eng.compute(.{ .width = 300, .height = 100 });
    try std.testing.expectEqual(@as(f32, 16), eng.get_bounds(badge).size.width);
    // The tab makes room for the drawn 16, not the measured 14: the next tab starts after it.
    try std.testing.expectEqual(@as(f32, 66), eng.get_bounds(tab).size.width);
    try std.testing.expectEqual(@as(f32, 66), eng.get_bounds(next).origin.x);
}

test "flex_shrink floors a child at its min_width" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // 100px child, min 70, alone shrinking in an 50px row: would shrink to 50 but
    // the min floor holds it at 70 (overflows, as CSS does).
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 50 },
        .height = .{ .px = 30 },
    });
    const a = try eng.add_node(.{
        .width = .{ .px = 100 },
        .height = .{ .px = 30 },
        .min_width = .{ .px = 70 },
    });
    try eng.add_child(row, a);
    eng.set_root(row);
    eng.compute(.{ .width = 50, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 70);
}

test "flex_shrink does not run when shrink is 0" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // shrink 0 opts out: the child keeps its 100px base and overflows the 60px row.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 60 },
        .height = .{ .px = 30 },
    });
    const a = try eng.add_node(.{
        .width = .{ .px = 100 },
        .height = .{ .px = 30 },
        .flex_shrink = 0,
    });
    try eng.add_child(row, a);
    eng.set_root(row);
    eng.compute(.{ .width = 60, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 100);
}

// A fake text leaf: natural width 200, min-content (widest word) 40.
const ProbeWide = struct {
    fn measure(_: *anyopaque, p: SizeProposal) Size(f32) {
        if (p.min_content) return .{ .width = 40, .height = 10 };
        return .{ .width = 200, .height = 10 };
    }
};

test "flex auto-min floors a measured child at its min-content" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // Default .auto min: a would shrink to 20 in the 80px row, but the CSS auto
    // floor holds it at its 40px min-content (sibling b cannot give - shrink 0).
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 80 },
        .height = .{ .px = 20 },
    });
    var ctx: u8 = 0;
    const a = try eng.add_node_with_measure(.{}, ProbeWide.measure, &ctx);
    const b = try eng.add_node(.{
        .width = .{ .px = 60 },
        .height = .{ .px = 20 },
        .flex_shrink = 0,
    });
    try eng.add_child(row, a);
    try eng.add_child(row, b);
    eng.set_root(row);
    eng.compute(.{ .width = 80, .height = 20 });

    try std.testing.expect(eng.get_bounds(a).size.width == 40);
}

test "flex auto-min takes the max of children (column) for the floor" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A grow column whose only child is the 200/40 leaf: its min-content along the
    // row's main axis is max(child) = 40, so the column floors at 40, not 0.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 100 },
        .height = .{ .px = 30 },
    });
    const col = try eng.add_node(.{ .flex_direction = .column, .flex_grow = 1 });
    var ctx: u8 = 0;
    const leaf = try eng.add_node_with_measure(.{}, ProbeWide.measure, &ctx);
    const btn = try eng.add_node(.{
        .width = .{ .px = 90 },
        .height = .{ .px = 30 },
        .flex_shrink = 0,
    });
    try eng.add_child(col, leaf);
    try eng.add_child(row, col);
    try eng.add_child(row, btn);
    eng.set_root(row);
    eng.compute(.{ .width = 100, .height = 30 });

    try std.testing.expect(eng.get_bounds(col).size.width == 40);
}

test "flex auto-min sums children (row) for the floor" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // A grow row of two 200/40 leaves: its min-content sums to 80, so it floors at
    // 80 (no_wrap, same axis) rather than collapsing under the non-shrink sibling.
    const outer = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 120 },
        .height = .{ .px = 30 },
    });
    const inner = try eng.add_node(.{ .flex_direction = .row, .flex_grow = 1 });
    var ctx: u8 = 0;
    const a = try eng.add_node_with_measure(.{}, ProbeWide.measure, &ctx);
    const b = try eng.add_node_with_measure(.{}, ProbeWide.measure, &ctx);
    const btn = try eng.add_node(.{
        .width = .{ .px = 90 },
        .height = .{ .px = 30 },
        .flex_shrink = 0,
    });
    try eng.add_child(inner, a);
    try eng.add_child(inner, b);
    try eng.add_child(outer, inner);
    try eng.add_child(outer, btn);
    eng.set_root(outer);
    eng.compute(.{ .width = 120, .height = 30 });

    try std.testing.expect(eng.get_bounds(inner).size.width == 80);
}

test "flex_basis seeds the main size before grow" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // No width, flex_basis 60 in a row: the child starts at 60 on the main axis,
    // not 0.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 30 },
    });
    const a = try eng.add_node(.{ .height = .{ .px = 30 }, .flex_basis = .{ .px = 60 } });
    try eng.add_child(row, a);
    eng.set_root(row);
    eng.compute(.{ .width = 200, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 60);
}

test "flex_basis overrides width as the main base" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();

    // width 40 but flex_basis 90: basis wins on the main axis.
    const row = try eng.add_node(.{
        .flex_direction = .row,
        .width = .{ .px = 200 },
        .height = .{ .px = 30 },
    });
    const a = try eng.add_node(.{
        .width = .{ .px = 40 },
        .height = .{ .px = 30 },
        .flex_basis = .{ .px = 90 },
    });
    try eng.add_child(row, a);
    eng.set_root(row);
    eng.compute(.{ .width = 200, .height = 100 });

    try std.testing.expect(eng.get_bounds(a).size.width == 90);
}

// A node's own extent while sizing it from its children (see intrinsic_box).
const IntrinsicBox = struct {
    explicit_w: ?f32,
    explicit_h: ?f32,
    pad_h: f32,
    pad_v: f32,
    content_w: f32,
    content_h: f32,

    // The box around content of this size: its fixed size where the style sets one.
    fn around(b: IntrinsicBox, w: f32, h: f32) Size(f32) {
        return .{
            .width = b.explicit_w orelse (w + b.pad_h),
            .height = b.explicit_h orelse (h + b.pad_v),
        };
    }
};

// Lines stacked on the cross axis by a wrap or grid measure.
const Lines = struct {
    stacked: f32 = 0,
    cross: f32 = 0, // the open line's
    count: usize = 0,

    fn close(l: *Lines) void {
        l.stacked += l.cross;
        l.count += 1;
        l.cross = 0;
    }

    fn height(l: Lines, gap: f32) f32 {
        const gaps: f32 = @floatFromInt(if (l.count > 1) l.count - 1 else 0);
        return l.stacked + gap * gaps;
    }
};

// What one frame put in the engine, for trimming it.
const Usage = struct {
    nodes: usize = 0,
    kids: usize = 0,
    inputs: usize = 0,

    fn max(a: Usage, b: Usage) Usage {
        return .{
            .nodes = @max(a.nodes, b.nodes),
            .kids = @max(a.kids, b.kids),
            .inputs = @max(a.inputs, b.inputs),
        };
    }
};

// Frames in a row under a quarter of the pool before it shrinks: two seconds at 60 Hz, so
// switching between a big page and a small one does not free and regrow it each time.
const TRIM_RUNS: u32 = 120;
const TRIM_MIN_NODES: usize = 1024; // below this the pool is small enough to keep
const TRIM_SECONDS: f64 = 2; // or this long under a quarter, for a window that went idle

// One compute's share of the engine: the nodes, kids and input bytes added since the compute
// before it in the frame, its root and its viewport (as bits, so equal means equal).
const Region = struct {
    node_start: u32 = 0,
    node_end: u32 = 0,
    kid_start: u32 = 0,
    kid_end: u32 = 0,
    input_start: u32 = 0,
    input_end: u32 = 0,
    root: u32 = 0,
    viewport: [2]u32 = .{ 0, 0 },
};

// A node's max-content size and the input bytes (this frame's offsets) it was measured from.
const Natural = struct {
    start: u32 = 0,
    end: u32 = 0,
    frame: u32 = 0,
    size: [2]f32 = .{ 0, 0 },
    have: bool = false,
    bounded: bool = false,
    measure: ?MeasureFunc = null, // the measure the size came from
};

// One node's measurements this compute, by packed proposal (pack_key). Four slots: on a 3000-row
// dashboard a box's slots 0-3 caught 114k, 29, 210k and 90k repeats and slots 4-7 together
// 155; a leaf needs three (108k, 30k, 18k; then 40). Past the last slot the newest replaces it.
// With the min-content pair, 80 bytes a node.
const MeasureMemo = struct {
    gen: u32 = 0,
    len: u8 = 0,
    // The min-content main size on each axis (bit 0: row, bit 1: column), kept apart from the
    // measure slots so asking for it never pushes a measurement out. Fills the padding byte.
    min_content_have: u8 = 0,
    keys: [SLOTS]u64 = undefined,
    sizes: [SLOTS][2]f32 = undefined,
    min_content: [2]f32 = undefined,

    const SLOTS = 4;

    fn get_min_content(self: *const MeasureMemo, gen: u32, is_row: bool) ?f32 {
        std.debug.assert(gen != 0);
        if (self.gen != gen) return null;
        std.debug.assert(self.min_content_have <= 3);
        const bit: u8 = if (is_row) 1 else 2;
        if (self.min_content_have & bit == 0) return null;
        return self.min_content[@intFromBool(!is_row)];
    }

    fn put_min_content(self: *MeasureMemo, gen: u32, is_row: bool, v: f32) void {
        std.debug.assert(gen != 0);
        self.renew(gen);
        self.min_content_have |= if (is_row) 1 else 2;
        self.min_content[@intFromBool(!is_row)] = v;
        std.debug.assert(self.min_content_have <= 3);
    }

    // An entry from an older compute holds nothing for this one.
    fn renew(self: *MeasureMemo, gen: u32) void {
        if (self.gen == gen) return;
        self.gen = gen;
        self.len = 0;
        self.min_content_have = 0;
    }

    fn get(self: *const MeasureMemo, gen: u32, key: u64) ?Size(f32) {
        std.debug.assert(gen != 0);
        if (self.gen != gen) return null;
        std.debug.assert(self.len <= SLOTS);
        for (self.keys[0..self.len], self.sizes[0..self.len]) |k, size| {
            if (k == key) return .{ .width = size[0], .height = size[1] };
        }
        return null;
    }

    fn put(self: *MeasureMemo, gen: u32, key: u64, size: Size(f32)) void {
        std.debug.assert(gen != 0);
        self.renew(gen);
        const at: usize = if (self.len < SLOTS) self.len else SLOTS - 1;
        self.keys[at] = key;
        self.sizes[at] = .{ size.width, size.height };
        if (self.len < SLOTS) self.len += 1;
        std.debug.assert(self.len <= SLOTS);
    }
};

// Two quiet NaNs no arithmetic produces stand for an absent axis and for the min-content
// probe; any NaN measured in is folded to a third, and -0 to +0, so equal proposals pack to
// equal keys.
const KEY_NULL: u32 = 0x7fc0_0a11;
const KEY_MIN_CONTENT: u32 = 0x7fc0_0b22;
const KEY_NAN: u32 = 0x7fc0_0000;

fn axis_bits(v: ?f32) u32 {
    const x = v orelse return KEY_NULL;
    if (std.math.isNan(x)) return KEY_NAN;
    const bits: u32 = @bitCast(if (x == 0) @as(f32, 0) else x);
    std.debug.assert(bits != KEY_NULL and bits != KEY_MIN_CONTENT);
    return bits;
}

fn pack_key(w: ?f32, h: ?f32) u64 {
    return @as(u64, axis_bits(w)) << 32 | axis_bits(h);
}

fn proposal_key(p: SizeProposal) u64 {
    if (p.min_content) return @as(u64, KEY_MIN_CONTENT) << 32 | KEY_MIN_CONTENT;
    return pack_key(p.width, p.height);
}

test "a packed proposal key tells null, min-content, zero and NaN apart" {
    try std.testing.expect(pack_key(null, 10) != pack_key(0, 10));
    try std.testing.expect(pack_key(1, 2) != pack_key(1, 3));
    try std.testing.expect(pack_key(1, 2) != pack_key(2, 2));
    try std.testing.expect(pack_key(-0.0, 1) == pack_key(0, 1));
    try std.testing.expect(pack_key(std.math.nan(f32), 1) == pack_key(-std.math.nan(f32), 1));
    try std.testing.expect(proposal_key(.{ .min_content = true }) != proposal_key(.{}));
    try std.testing.expect(proposal_key(.{ .width = 5 }) != proposal_key(.{ .height = 5 }));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(MeasureMemo));
}

test "a second compute measures again what the first measured with the same proposal" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    // A leaf whose content changes between computes while its proposal (the fixed 80px of
    // its cell) does not: only the generation tells the memo the first size is stale.
    const Note = struct {
        lines: f32 = 1,
        fn measure(ctx: *anyopaque, p: SizeProposal) Size(f32) {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .width = p.width orelse 80, .height = 20 * self.lines };
        }
    };
    var note: Note = .{};
    for ([_]f32{ 1, 3 }) |lines| {
        note.lines = lines;
        eng.clear();
        const col = try eng.add_node(.{ .flex_direction = .column });
        const cell = try eng.add_node(.{ .flex_direction = .column, .width = .{ .px = 80 } });
        try eng.add_child(col, cell);
        const leaf = try eng.add_node_with_measure(.{}, Note.measure, &note);
        try eng.add_child(cell, leaf);
        eng.set_root(col);
        eng.compute(.{ .width = 300, .height = 400 });
        try std.testing.expectEqual(20 * lines, eng.get_bounds(cell).size.height);
    }
}

fn memo_tree(eng: *LayoutEngine, groups: usize, rows: usize) !void {
    std.debug.assert(rows <= LayoutEngine.MAX_FLEX_CHILDREN);
    eng.clear();
    const root = try eng.add_node(.{ .flex_direction = .column });
    for (0..groups) |_| {
        const group = try eng.add_node(.{ .flex_direction = .column });
        try eng.add_child(root, group);
        for (0..rows) |_| {
            const row = try eng.add_node(.{ .height = .{ .px = 1 } });
            try eng.add_child(group, row);
        }
    }
    eng.set_root(root);
    eng.compute(.{ .width = 100, .height = 1000 });
}

test "children added in turns to two parents stay each parent's own run, in order" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    const a = try eng.add_node(.{});
    const b = try eng.add_node(.{});
    var kid: [5]LayoutId = undefined;
    for (&kid) |*k| k.* = try eng.add_node(.{ .width = .{ .px = 1 } });
    try eng.add_child(a, kid[0]);
    try eng.add_child(b, kid[1]);
    try eng.add_child(a, kid[2]); // a's run is no longer last: it moves
    try eng.add_child(b, kid[3]);
    try eng.add_child(a, kid[4]);
    const got_a = eng.kids_of(&eng.nodes.items[a.index]);
    const got_b = eng.kids_of(&eng.nodes.items[b.index]);
    try std.testing.expectEqual(@as(usize, 3), got_a.len);
    try std.testing.expectEqual(@as(usize, 2), got_b.len);
    for (got_a, [_]LayoutId{ kid[0], kid[2], kid[4] }) |g, w| try std.testing.expectEqual(w, g);
    for (got_b, [_]LayoutId{ kid[1], kid[3] }) |g, w| try std.testing.expectEqual(w, g);
}

// The tree memo_tree builds, with each node's children added together after their own
// subtrees, as register_tree does.
fn tree_by_runs(eng: *LayoutEngine, groups: usize, rows: usize) !void {
    std.debug.assert(groups <= LayoutEngine.MAX_FLEX_CHILDREN);
    std.debug.assert(rows <= LayoutEngine.MAX_FLEX_CHILDREN);
    eng.clear();
    const root = try eng.add_node(.{ .flex_direction = .column });
    var group_ids: [LayoutEngine.MAX_FLEX_CHILDREN]LayoutId = undefined;
    for (group_ids[0..groups]) |*g| {
        g.* = try eng.add_node(.{ .flex_direction = .column });
        var row_ids: [LayoutEngine.MAX_FLEX_CHILDREN]LayoutId = undefined;
        for (row_ids[0..rows]) |*r| r.* = try eng.add_node(.{ .height = .{ .px = 1 } });
        for (row_ids[0..rows]) |r| try eng.add_child(g.*, r);
    }
    for (group_ids[0..groups]) |g| try eng.add_child(root, g);
    eng.set_root(root);
    eng.compute(.{ .width = 100, .height = 1000 });
}

test "children added a node at a time take one run each, and lay out as added in turns" {
    var by_runs = LayoutEngine.init(std.testing.allocator);
    defer by_runs.deinit();
    var in_turns = LayoutEngine.init(std.testing.allocator);
    defer in_turns.deinit();
    try tree_by_runs(&by_runs, 3, 4);
    try memo_tree(&in_turns, 3, 4);
    // 15 edges, 15 slots: no run moved.
    try std.testing.expectEqual(@as(usize, 15), by_runs.kids.items.len);
    try std.testing.expect(in_turns.kids.items.len > 15); // the groups' runs moved
    try std.testing.expectEqual(by_runs.live, in_turns.live);
    // Node indices differ between the two orders, so compare the rects in tree order.
    const ra = &by_runs.nodes.items[by_runs.root.index];
    const rb = &in_turns.nodes.items[in_turns.root.index];
    for (by_runs.kids_of(ra), in_turns.kids_of(rb)) |ga, gb| {
        try std.testing.expectEqual(by_runs.get_bounds(ga), in_turns.get_bounds(gb));
        const ka = by_runs.kids_of(&by_runs.nodes.items[ga.index]);
        const kb = in_turns.kids_of(&in_turns.nodes.items[gb.index]);
        try std.testing.expectEqual(@as(usize, 4), ka.len);
        for (ka, kb) |x, y| {
            try std.testing.expectEqual(by_runs.get_bounds(x), in_turns.get_bounds(y));
        }
    }
    by_runs.clear();
    try std.testing.expectEqual(@as(usize, 0), by_runs.kids.items.len);
}

// A column of `depth` nested rows, the innermost holding a shrinkable fixed box: every row
// asks its child for an automatic min, which is the min-content of the whole chain below it.
fn nested_rows(eng: *LayoutEngine, depth: usize) !LayoutId {
    std.debug.assert(depth > 0 and depth < MAX_LAYOUT_DEPTH);
    eng.clear();
    const root = try eng.add_node(.{ .flex_direction = .row, .width = .{ .px = 50 } });
    var parent = root;
    for (0..depth) |_| {
        const row = try eng.add_node(.{ .flex_direction = .row });
        try eng.add_child(parent, row);
        parent = row;
    }
    const leaf = try eng.add_node(.{ .width = .{ .px = 80 }, .height = .{ .px = 10 } });
    try eng.add_child(parent, leaf);
    eng.set_root(root);
    eng.compute(.{ .width = 200, .height = 200 });
    return leaf;
}

test "each node's min-content is walked once a compute, not once per level above it" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    const depth = 10;
    _ = try nested_rows(&eng, depth);
    // One walk a node on the row axis at most, where the levels above would make it ~depth^2/2.
    try std.testing.expect(eng.min_content_runs <= depth + 1);
    try std.testing.expect(eng.min_content_runs > 0);
    const with_memo = eng.get_bounds(eng.root);
    eng.memo_enabled = false;
    eng.min_content_runs = 0;
    _ = try nested_rows(&eng, depth);
    try std.testing.expect(eng.min_content_runs > 4 * (depth + 1));
    try std.testing.expectEqual(with_memo, eng.get_bounds(eng.root));
}

fn width_measure(ctx: *anyopaque, proposal: SizeProposal) Size(f32) {
    _ = proposal;
    const w: *const f32 = @ptrCast(@alignCast(ctx));
    return .{ .width = w.*, .height = 10 };
}

const SkipFrame = struct {
    label_w: f32 = 40, // what the measured leaf reports
    label_input: f32 = 40, // what it says it reads; differs from label_w only to fool the engine
    row_w: f32 = 300,
    viewport: f32 = 500,
    keyed: bool = true,
    nested: bool = false, // the second box inside the first instead of beside it
};

// root(row) > [box a, box b, leaf]; one frame of it in a cleared engine.
fn skip_frame(eng: *LayoutEngine, f: *SkipFrame) !void {
    std.debug.assert(f.viewport > 0);
    eng.clear();
    const root = try eng.add_node(.{ .flex_direction = .row, .width = .{ .px = f.row_w } });
    const a = try eng.add_node(.{ .width = .{ .px = 30 }, .height = .{ .px = 10 } });
    const b = try eng.add_node(.{ .width = .{ .px = 20 }, .height = .{ .px = 10 } });
    const style: Style = .{ .flex_shrink = 0 };
    const in = [_][]const u8{std.mem.asBytes(&f.label_input)};
    const leaf = if (f.keyed)
        try eng.add_measured_node(style, width_measure, &f.label_w, &in)
    else
        try eng.add_node_with_measure(style, width_measure, &f.label_w);
    try eng.add_child(root, a);
    if (f.nested) try eng.add_child(a, b) else try eng.add_child(root, b);
    try eng.add_child(root, leaf);
    eng.set_root(root);
    eng.compute(.{ .width = f.viewport, .height = f.viewport });
}

fn skips_after(change: *const fn (*SkipFrame) void) !bool {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    var f = SkipFrame{};
    try skip_frame(&eng, &f);
    try skip_frame(&eng, &f);
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped); // the unchanged frame
    change(&f);
    try skip_frame(&eng, &f);
    return eng.computes_skipped == 2;
}

fn no_change(_: *SkipFrame) void {}
fn new_style(f: *SkipFrame) void {
    f.row_w = 280;
}
fn new_input(f: *SkipFrame) void {
    f.label_w = 60;
    f.label_input = 60;
}
fn new_viewport(f: *SkipFrame) void {
    f.viewport = 400;
}
fn new_tree(f: *SkipFrame) void {
    f.nested = true;
}

test "a compute whose styles, tree, measure inputs and viewport all match last frame's is skipped" {
    try std.testing.expect(try skips_after(no_change));
    try std.testing.expect(!try skips_after(new_style));
    try std.testing.expect(!try skips_after(new_input));
    try std.testing.expect(!try skips_after(new_viewport));
    // b moves under a: the kids hold the same ids in the same order, only the runs differ.
    try std.testing.expect(!try skips_after(new_tree));
}

test "a skipped compute keeps last frame's rects, and a measure that hides its inputs never skips" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    eng.verify_skips = false; // see what a skip keeps, not a recompute
    var f = SkipFrame{};
    try skip_frame(&eng, &f);
    const leaf = LayoutId{ .index = 3 };
    try std.testing.expectEqual(@as(f32, 40), eng.get_bounds(leaf).size.width);
    f.label_w = 70; // the measure would say 70 now, but its stated inputs did not change
    try skip_frame(&eng, &f);
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
    try std.testing.expectEqual(@as(f32, 40), eng.get_bounds(leaf).size.width);
    f = .{ .keyed = false };
    try skip_frame(&eng, &f);
    try skip_frame(&eng, &f);
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
}

test "each of a frame's computes is matched with the same one last frame" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    for (0..3) |frame| {
        eng.clear();
        // A titlebar, unchanged every frame, then a body that grows on the third.
        const bar = try eng.add_node(.{ .width = .{ .px = 100 }, .height = .{ .px = 20 } });
        eng.set_root(bar);
        eng.compute(.{ .width = 100, .height = 20 });
        const body = try eng.add_node(.{ .flex_direction = .column });
        const rows: usize = if (frame == 2) 3 else 2;
        for (0..rows) |_| {
            const row = try eng.add_node(.{ .height = .{ .px = 10 } });
            try eng.add_child(body, row);
        }
        eng.set_root(body);
        eng.compute(.{ .width = 100, .height = 100 });
    }
    // frame 1: both skip; frame 2: the bar skips, the body does not.
    try std.testing.expectEqual(@as(u64, 3), eng.computes_skipped);
    try std.testing.expectEqual(@as(usize, 2), eng.regions_len);
}

// Three boxes: chained (0 > 1 > 2) or as siblings (0 > 1, 2). Both leave kids = [1, 2].
fn chain_or_siblings(eng: *LayoutEngine, chained: bool) !void {
    eng.clear();
    const ids = [_]LayoutId{
        try eng.add_node(.{ .flex_direction = .row, .width = .{ .px = 100 } }),
        try eng.add_node(.{ .width = .{ .px = 5 }, .flex_shrink = 0 }),
        try eng.add_node(.{ .width = .{ .px = 20 }, .height = .{ .px = 10 } }),
    };
    try eng.add_child(ids[0], ids[1]);
    try eng.add_child(if (chained) ids[1] else ids[0], ids[2]);
    std.debug.assert(eng.kids.items.len == 2);
    eng.set_root(ids[0]);
    eng.compute(.{ .width = 200, .height = 200 });
}

test "the same kids split into other runs is another tree, and is laid out again" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    try chain_or_siblings(&eng, true);
    try chain_or_siblings(&eng, true);
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
    try chain_or_siblings(&eng, false);
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
    // As a sibling, 2 sits after 1 (5 wide), not inside it.
    try std.testing.expectEqual(@as(f32, 5), eng.get_bounds(.{ .index = 2 }).origin.x);
}

fn parts_frame(eng: *LayoutEngine, first: []const []const u8, second: []const []const u8) !void {
    std.debug.assert(first.len + second.len == 3);
    eng.clear();
    var w: f32 = 10;
    const root = try eng.add_node(.{ .flex_direction = .row });
    const a = try eng.add_measured_node(.{}, width_measure, &w, first);
    const b = try eng.add_measured_node(.{}, width_measure, &w, second);
    try eng.add_child(root, a);
    try eng.add_child(root, b);
    eng.set_root(root);
    eng.compute(.{ .width = 100, .height = 100 });
}

test "the same input bytes split differently between two nodes are other inputs" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    try parts_frame(&eng, &.{ "a", "b" }, &.{"c"});
    try parts_frame(&eng, &.{ "a", "b" }, &.{"c"});
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
    try parts_frame(&eng, &.{"a"}, &.{ "b", "c" });
    try std.testing.expectEqual(@as(u64, 1), eng.computes_skipped);
}

test "a node's style and its engine slot hold the flex fields only" {
    // Every slot copies and compares its style each frame (see reuse_or_append): 3,000 rows
    // are 69,000 slots.
    try std.testing.expect(@sizeOf(Style) <= 136);
    try std.testing.expect(@sizeOf(LayoutNode) <= 184);
}

// One frame: a titlebar compute of 3 nodes, then a body compute of `rows` rows.
fn bar_and_body(eng: *LayoutEngine, rows: usize) !void {
    std.debug.assert(rows <= LayoutEngine.MAX_FLEX_CHILDREN * LayoutEngine.MAX_FLEX_CHILDREN);
    eng.clear();
    const bar = try eng.add_node(.{ .flex_direction = .row });
    for (0..2) |_| try eng.add_child(bar, try eng.add_node(.{ .width = .{ .px = 10 } }));
    eng.set_root(bar);
    eng.compute(.{ .width = 100, .height = 20 });
    const body = try eng.add_node(.{ .flex_direction = .column });
    var left = rows;
    var groups: [LayoutEngine.MAX_FLEX_CHILDREN]LayoutId = undefined;
    var n: usize = 0;
    while (left > 0) : (n += 1) {
        const k = @min(left, LayoutEngine.MAX_FLEX_CHILDREN);
        groups[n] = try eng.add_node(.{ .flex_direction = .column });
        for (0..k) |_| try eng.add_child(groups[n], try eng.add_node(.{ .height = .{ .px = 1 } }));
        left -= k;
    }
    for (groups[0..n]) |g| try eng.add_child(body, g);
    eng.set_root(body);
    eng.compute(.{ .width = 100, .height = 1000 });
}

test "the pool keeps its room while each frame's trees are big, and gives it back later" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    // A small titlebar before a big body every frame: the frame's total is big, so no trim.
    // Literal counts, not TRIM_RUNS: two seconds of frames at 60 Hz is the promise.
    for (0..240) |_| try bar_and_body(&eng, 4000);
    const big = eng.nodes.items.len;
    try std.testing.expect(big > 4000);
    try std.testing.expect(eng.memo.items.len > 4000);
    try std.testing.expect(eng.trimmed == null);
    // Small frames, one big frame in their midst starting the count again.
    for (0..119) |_| try bar_and_body(&eng, 100);
    try bar_and_body(&eng, 4000);
    for (0..119) |_| try bar_and_body(&eng, 100);
    try std.testing.expectEqual(big, eng.nodes.items.len);
    try bar_and_body(&eng, 100); // the 120th small frame in a row (cleared on the next)
    eng.clear();
    try std.testing.expect(eng.trimmed != null);
    try std.testing.expectEqual(@as(usize, 3 + 1 + 1 + 100), eng.nodes.items.len);
    try std.testing.expect(eng.trimmed.? < 0.05);
    try std.testing.expect(eng.memo.capacity <= 105); // the memo goes with the pool
    try bar_and_body(&eng, 100); // and lays out (and skips) as before
    try std.testing.expect(eng.trimmed == null);
    try std.testing.expectEqual(@as(f32, 100), eng.get_bounds(eng.root).size.height);
}

test "intrinsic sizing of a bad style gives a number, not a crash" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    const nan = std.math.nan(f32);
    var bad: Style = .{};
    bad.padding.right = .{ .px = nan };
    bad.padding.top = .{ .px = nan };
    const root = try eng.add_node(bad);
    const neg = try eng.add_node(.{ .width = .{ .px = -50 }, .height = .{ .px = -5 } });
    try eng.add_child(root, neg);
    eng.set_root(root);
    eng.compute(.{ .width = 100, .height = 100 });
    _ = eng.measure_intrinsic_unmemoed(root, 100, 100, 0);
    try std.testing.expect(eng.live == 2);
}

test "a window that went quiet trims after two seconds, however few frames it drew" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    // clear() weighs the frame that just ended, so each call below judges the one before.
    eng.clock_s = 0;
    try bar_and_body(&eng, 4000);
    const big = eng.nodes.items.len;
    eng.clock_s = 0.5;
    try bar_and_body(&eng, 100); // weighs the big frame: no quiet spell yet
    try std.testing.expect(eng.trim_due_in() == null);
    eng.clock_s = 1.0;
    try bar_and_body(&eng, 100); // the first small frame: the spell starts now
    try std.testing.expectEqual(@as(?f64, 2), eng.trim_due_in());
    eng.clock_s = 2.5;
    try bar_and_body(&eng, 100);
    try std.testing.expectEqual(big, eng.nodes.items.len);
    try std.testing.expectEqual(@as(?f64, 0.5), eng.trim_due_in());
    eng.clock_s = 3.05; // the one deferred frame
    eng.clear();
    try std.testing.expect(eng.trimmed != null);
    try std.testing.expect(eng.nodes.items.len < big / 4);
    try std.testing.expect(eng.trim_due_in() == null);
}

test "without a clock only the frame count trims" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    try bar_and_body(&eng, 4000);
    const big = eng.nodes.items.len;
    for (0..10) |_| try bar_and_body(&eng, 100);
    try std.testing.expectEqual(big, eng.nodes.items.len);
    try std.testing.expect(eng.trim_due_in() == null);
}

// A line of text 60 wide: as wide or wider it stays one line, narrower it wraps to two.
const Line = struct {
    natural: f32 = 60,
    calls: u32 = 0,
    input: u8 = 1,

    fn measure(ctx: *anyopaque, p: SizeProposal) Size(f32) {
        const l: *Line = @ptrCast(@alignCast(ctx));
        l.calls += 1;
        if (p.min_content) return .{ .width = 30, .height = 20 };
        const w = p.width orelse l.natural;
        if (w >= l.natural) return .{ .width = l.natural, .height = 10 };
        return .{ .width = w, .height = 20 };
    }
};

fn line_frame(eng: *LayoutEngine, l: *Line, width: f32, bounded: bool) !LayoutId {
    return line_frame_with(eng, l, width, bounded, Line.measure);
}

fn line_frame_with(
    eng: *LayoutEngine,
    l: *Line,
    width: f32,
    bounded: bool,
    m: MeasureFunc,
) !LayoutId {
    eng.clear();
    const root = try eng.add_node(.{ .flex_direction = .column, .width = .{ .px = width } });
    const in = [_][]const u8{std.mem.asBytes(&l.input)};
    const t = if (bounded)
        try eng.add_width_bounded_node(.{}, m, l, &in)
    else
        try eng.add_measured_node(.{}, m, l, &in);
    try eng.add_child(root, t);
    eng.set_root(root);
    eng.compute(.{ .width = 500, .height = 500 });
    return t;
}

test "a width-bounded measure at or past its max-content width runs once across frames" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    eng.verify_skips = false; // count the measures the engine itself runs, no test re-checks
    var l: Line = .{};
    _ = try line_frame(&eng, &l, 300, true);
    const first = l.calls;
    try std.testing.expect(first > 0);
    // A resize: a new width, still past 60, so no measure runs at all.
    var t = try line_frame(&eng, &l, 280, true);
    try std.testing.expectEqual(first, l.calls);
    try std.testing.expectEqual(@as(f32, 10), eng.get_bounds(t).size.height);
    // Narrower than the line: measured, and it wraps.
    t = try line_frame(&eng, &l, 40, true);
    try std.testing.expect(l.calls > first);
    try std.testing.expectEqual(@as(f32, 20), eng.get_bounds(t).size.height);
    // Other input bytes: the kept size is dropped and the measure runs again.
    const before = l.calls;
    l.input = 2;
    _ = try line_frame(&eng, &l, 300, true);
    try std.testing.expect(l.calls > before);
}

test "a plain measured node is measured again at every new width" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    var l: Line = .{};
    _ = try line_frame(&eng, &l, 300, false);
    const first = l.calls;
    _ = try line_frame(&eng, &l, 280, false);
    try std.testing.expect(l.calls > first);
}

// The same bytes through another measure: a line half as tall.
fn short_line(ctx: *anyopaque, p: SizeProposal) Size(f32) {
    const full = Line.measure(ctx, p);
    return .{ .width = full.width, .height = full.height / 2 };
}

test "a kept size is the measure's own: the same bytes through another measure are measured" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    var l: Line = .{};
    var t = try line_frame_with(&eng, &l, 300, true, Line.measure);
    try std.testing.expectEqual(@as(f32, 10), eng.get_bounds(t).size.height);
    // Same slot, same bytes, another measure: its own size, not the kept one.
    t = try line_frame_with(&eng, &l, 280, true, short_line);
    try std.testing.expectEqual(@as(f32, 5), eng.get_bounds(t).size.height);
}

test "a percent min_width does not grow an auto parent's intrinsic width" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    // A 20 wide kid with min 50%, in an auto tab, in a 300 strip: the tab stays 20 (the
    // percent is cyclic while the tab is being sized), and the next tab sits right after it.
    const strip = try eng.add_node(.{ .flex_direction = .row, .width = .{ .px = 300 } });
    const tab = try eng.add_node(.{ .flex_direction = .row, .flex_shrink = 0 });
    const kid = try eng.add_node(.{
        .width = .{ .px = 20 },
        .height = .{ .px = 10 },
        .min_width = .{ .percent = 50 },
    });
    const next = try eng.add_node(.{ .width = .{ .px = 40 }, .height = .{ .px = 10 } });
    try eng.add_child(tab, kid);
    try eng.add_child(strip, tab);
    try eng.add_child(strip, next);
    eng.set_root(strip);
    eng.compute(.{ .width = 300, .height = 100 });
    try std.testing.expectEqual(@as(f32, 20), eng.get_bounds(tab).size.width);
    try std.testing.expectEqual(@as(f32, 20), eng.get_bounds(next).origin.x);
}

test "natural_height: what the root holds at a width, whatever its height would be" {
    var eng = LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    const tall = try eng.add_node(.{ .height = .{ .px = 300 } });
    const grown = try eng.add_node(.{ .flex_direction = .column, .flex_grow = 1 });
    try eng.add_child(grown, tall);
    const root = try eng.add_node(.{ .flex_direction = .column, .flex_grow = 1 });
    try eng.add_child(root, grown);
    eng.set_root(root);
    try std.testing.expectEqual(@as(f32, 300), eng.natural_height(200));
    eng.compute(.{ .width = 200, .height = 100 });
    try std.testing.expectEqual(@as(f32, 300), eng.natural_height(200));
}
