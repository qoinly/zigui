const std = @import("std");
const builtin = @import("builtin");
const web = @import("../web.zig");
const is_web = web.is_web;
const types = @import("../window/types.zig");
const color = @import("../color.zig");
const text_system = @import("../text_system.zig");
const builder = @import("../render/builder.zig");
const RenderError = builder.RenderError;
const label = @import("../render/label.zig");
const icon = @import("../render/icon.zig");
const primitives = @import("../primitives.zig");
const custom_paint = @import("../window/paint.zig");
const custom_shell = @import("../custom_shell.zig");
const semantics = @import("../semantics.zig");
const tr = @import("theme_resolve.zig");
const columns = @import("columns.zig");
const fling = @import("../fling.zig");

pub const RenderBuilder = builder.RenderBuilder;
pub const Theme = types.Theme;
pub const Rgba = color.Rgba;

// The platform key model surfaces `mods.cmd` as the primary shortcut modifier (Cmd on macOS, Ctrl on
// Linux/Windows) and `mods.alt` as Option/Alt. So caret jumps split by OS: macOS uses Cmd+arrow for
// line/doc and Option+arrow for word; elsewhere Ctrl(=cmd)+arrow jumps by word and Ctrl+Home/End by doc.
const is_mac = builtin.os.tag == .macos;
// Typing arrives from the soft keyboard, raised while focused.
const touch_input = builtin.abi.isAndroid() or builtin.os.tag == .ios;
// A finger scrolls the text and a held one selects; a browser has a mouse as well.
const has_touch = touch_input or is_web;
// iOS reports no release velocity (custom_shell's touch samples), so its text stops dead.
// A test drives the coast on any host.
const coasts = is_web or builtin.abi.isAndroid() or builtin.is_test;
pub const Quad = primitives.Quad;
pub const SizeF = @import("../geometry.zig").SizeF;
const BoundsF = @import("../geometry.zig").BoundsF;
pub const FontWeight = text_system.FontWeight;

// The line, row and fold tables grow to fit the text and give memory back when it shrinks:
// below this many entries a table is never shrunk, and past SHRINK_FACTOR times what the text
// needs it is.
const INDEX_MIN_CAP: usize = 64;
const SHRINK_FACTOR: usize = 4;
const MAX_FOLD_DEPTH: usize = 64; // bracket nesting the fold scanner tracks
const TAB = columns.TAB;
const CARET_W: f32 = 1.5;
const BLINK_PERIOD_S: f64 = 1.0; // caret blink: 0.5s on / 0.5s off
const PASTE_CAP: usize = 4096; // bounded paste scratch; a longer clipboard is UTF-8-trimmed to fit
// Selection has no Theme token; blend background<-ring and force an alpha so the
// band reads behind glyphs. Brighter when focused, dimmer when not.
const SEL_MIX: f32 = 0.5;
const SEL_ALPHA: f32 = 0.30;
const SEL_ALPHA_INACTIVE: f32 = 0.18;
const NL_STUB: f32 = 0.5; // half a glyph past line end marks a selected newline
const UNDO_MAX_OPS: usize = 128; // edit-history depth; oldest group drops past this
const UNDO_ARENA: usize = 4096; // bytes stored for undo (removed + inserted); evicts oldest

// One reversible splice: buffer[pos..pos+ins_len) replaced what was at
// [pos..pos+rem_len). The removed and inserted bytes live in the state's undo
// arena, so undo re-inserts `removed` and redo re-inserts `inserted`.
const UndoOp = struct {
    pos: u32,
    rem_at: u32,
    rem_len: u32,
    ins_at: u32,
    ins_len: u32,
    // > 0: a batch of that many line edits, stored as records in [rem_at, rem_at + rem_len)
    // (see record_lines), so a toggle over many lines costs a few bytes a line, not the span.
    lines: u32 = 0,
};

// One byte range drawn in a colour/weight. Caller passes spans sorted by `start`
// and non-overlapping; an empty slice draws the whole text in the foreground.
// A syntax highlighter keyed on TextBuffer.edit_seq keeps unchanged text's shape
// cache.
pub const TextSpan = struct {
    start: u32,
    end: u32,
    color: Rgba,
    weight: FontWeight = .normal,
};

// How many recent edits a TextBuffer remembers the lowest changed offset of (changed_since).
pub const EDIT_RING: usize = 64;

// Caller-owned backing store; the kit mutates bytes[0..len] in place, never
// allocs or frees it. edit_seq bumps on each successful insert/delete so the
// line index and a caller's tokeniser can cheaply detect a change.
pub const TextBuffer = struct {
    bytes: []u8, // caller backing store; capacity = bytes.len
    len: usize = 0,
    edit_seq: u64 = 0,
    // The edit_seq this text started at (TextAreaState.reset moves it past every earlier seq);
    // edits after it have their lowest changed offset in `low`, by seq.
    base_seq: u64 = 0,
    low: [EDIT_RING]u32 = undefined,

    // The lowest offset any edit since `seq` changed: text before it is as it was then. maxInt
    // when nothing changed; null when that is no longer known (more than EDIT_RING edits ago,
    // or a seq from before the text was replaced), so the reader starts over. Each reader keeps
    // its own seq, so none hides a change from another.
    pub fn changed_since(self: *const TextBuffer, seq: u64) ?usize {
        if (seq == self.edit_seq) return std.math.maxInt(usize);
        if (seq < self.base_seq or seq > self.edit_seq) return null;
        if (self.edit_seq - seq > EDIT_RING) return null;
        var lo: usize = std.math.maxInt(usize);
        var s = seq + 1;
        while (s <= self.edit_seq) : (s += 1) lo = @min(lo, self.low[@intCast(s % EDIT_RING)]);
        std.debug.assert(lo != std.math.maxInt(usize)); // at least one edit was read
        std.debug.assert(self.edit_seq - seq <= EDIT_RING);
        return lo;
    }

    fn note_edit(self: *TextBuffer, at: usize) void {
        std.debug.assert(at <= self.bytes.len);
        self.edit_seq += 1;
        self.low[@intCast(self.edit_seq % EDIT_RING)] = @intCast(at);
        std.debug.assert(self.edit_seq > self.base_seq);
    }

    pub fn slice(self: *const TextBuffer) []const u8 {
        return self.bytes[0..self.len];
    }

    // Rejects the whole insert on overflow - a partial copy could split a
    // codepoint. Returns false if it didn't fit.
    pub fn insert_bytes(self: *TextBuffer, at: usize, text: []const u8) bool {
        std.debug.assert(at <= self.len);
        std.debug.assert(self.len <= self.bytes.len);
        if (text.len == 0) return true;
        if (self.len + text.len > self.bytes.len) return false;
        std.mem.copyBackwards(
            u8,
            self.bytes[at + text.len .. self.len + text.len],
            self.bytes[at..self.len],
        );
        @memcpy(self.bytes[at .. at + text.len], text);
        self.len += text.len;
        self.note_edit(at);
        return true;
    }

    pub fn delete_range(self: *TextBuffer, start: usize, end: usize) void {
        std.debug.assert(start <= end);
        std.debug.assert(end <= self.len);
        if (start == end) return;
        std.mem.copyForwards(
            u8,
            self.bytes[start .. self.len - (end - start)],
            self.bytes[end..self.len],
        );
        self.len -= (end - start);
        self.note_edit(start);
    }
};

// A multi-line bracket region: logical [open, close] with close > open. Kept sorted by open, one
// per open line (the widest), so a header looks its region up by binary search.
const Fold = struct { open: u32, close: u32, cchar: u8 };

// Cross-frame editor state the caller owns and passes by pointer. Its line, row and fold
// tables come from `alloc`, sized to the text; call deinit() when the state goes away (and
// before overwriting it with a new one). Glyphs go in the renderer-owned sprite list reused
// across frames.
pub const TextAreaState = struct {
    buf: TextBuffer,
    caret: usize = 0, // byte offset; always on a UTF-8 lead boundary
    goal_col: usize = 0, // sticky column for up/down across short lines
    focused: bool = false,
    full: bool = false, // last insert hit capacity (caller may show a cap hint)
    scroll_y: f32 = 0, // local scroll; not the page's shared paint.scroll_y
    scroll_to_caret: bool = false, // set by goto() so an external caret move scrolls into view
    kbd_seen: f32 = 1e9, // the keyboard line the caret was last kept above (1e9: none)

    // Selection: the fixed end (UTF-8 lead boundary). caret is the moving end, so
    // the range is [min(sel_anchor,caret), max). null or ==caret means none.
    sel_anchor: ?usize = null,
    dragging: bool = false, // press sets anchor; drag re-feeds extend caret only
    touch_hold: bool = false, // touch: the press about to land was held, so it takes a word
    // Android: the coast a finger drag leaves on release, the touch that dragged the text, and
    // the touch whose release set the coast off (a press after it may catch it).
    coast: fling.Fling = .{},
    drag_touch: ?u32 = null,
    coast_touch: u32 = 0,
    blink_phase_t0: f64 = 0, // now_s at last caret reset; visibility is a pure fn of the delta
    now_cached: f64 = 0, // paint.now_s copied at render top so the mouse thunks can read it
    drag_autoscroll_dy: f32 = 0, // points/frame a held edge-drag wants to scroll
    last_view_h: f32 = 0, // view height stashed for the drag thunk's exit test

    // Undo/redo: ops [0..undo_count) are the undo stack; [undo_count..undo_total)
    // are undone ops available to redo. A new edit discards the redo tail. The
    // arena holds each op's removed+inserted bytes (in op order, oldest lowest).
    undo_ops: [UNDO_MAX_OPS]UndoOp = undefined,
    undo_count: usize = 0,
    undo_total: usize = 0,
    undo_arena: [UNDO_ARENA]u8 = undefined,
    undo_arena_len: usize = 0,
    undo_coalesce: bool = false, // may the next typed char merge into the top op?

    // Where the tables below come from: the allocator the runtime gives every window, unless
    // the caller sets its own. If it fails, a table keeps what it had and the index covers the
    // text up to there (the rest is not shown), as a fixed cap would.
    alloc: std.mem.Allocator = @import("../heap.zig").gpa,

    // edit_seq-gated line index: rebuilt only when the buffer changed, so
    // scroll/blink/hover frames do zero scan work. `line_starts` is the table (its length is
    // the capacity); [0..line_count) hold the lines. Line 0 starts at 0 even with no table.
    line_starts: []u32 = &.{},
    line_count: usize = 1,
    index_seq: u64 = std.math.maxInt(u64), // != any real seq -> first frame builds
    index_short: bool = false, // the table could not grow to every line of the text

    // Visual-row index for soft wrap: each logical line, wrapped to the view
    // width, becomes one or more visual rows. Layout / caret / scroll all run on
    // these; line_starts stays the logical (newline) truth that editing + undo
    // mutate. Rebuilt when the buffer (vis_seq) or the wrap width (vis_cols)
    // changes. vis_cols == 0 disables wrap (the visual index then mirrors the
    // logical one).
    vis_starts: []u32 = &.{}, // as line_starts: the capacity; [0..vis_count) are rows
    vis_count: usize = 1,
    vis_short: bool = false, // the row table could not grow to every row of the indexed lines
    vis_seq: u64 = std.math.maxInt(u64),
    vis_cols: usize = 0,
    wrap_indent: bool = false, // hanging-indent wrapped rows (set from options each frame)
    vis_wrap_indent: bool = false, // the wrap_indent the current vis index was built with

    // Fold regions (multi-line bracket pairs), recomputed when the buffer changes; [0..fold_n)
    // of `folds` (the capacity). `collapsed` is keyed by open line (kept across rebuilds; may
    // drift on edits above a fold, which is fine: re-toggle). Its length grows to the line count
    // when a fold is collapsed.
    folds: []Fold = &.{},
    fold_n: usize = 0,
    fold_seq: u64 = std.math.maxInt(u64),
    collapsed: std.DynamicBitSetUnmanaged = .{},
    collapse_seq: u64 = 0, // bumped on every fold toggle so the visual index rebuilds
    vis_collapse_seq: u64 = std.math.maxInt(u64), // collapse_seq the current vis index reflects
    folding_on: bool = false, // stashed from opts each render so edit-path re-indexing folds too

    char_w: f32 = 0, // mono advance
    ascent: f32 = 0, // from the top of a row to its baseline, measured with it

    // Geometry stashed at the end of render, read by the click handler next
    // frame: render writes, the event thunk reads.
    last_text_x: f32 = 0,
    last_text_y: f32 = 0,
    last_line_h: f32 = 0,
    last_fold_x: f32 = 0, // fold-chevron column, so the click thunk can hit-test it
    last_fold_w: f32 = 0,
    // Focus callback stashed from options each frame so the click handler can
    // tell the caller to unfocus its other text areas (only one drains keys).
    on_focus: ?*const fn (ctx: ?*anyopaque) void = null,
    focus_ctx: ?*anyopaque = null,
    on_pick: ?*const fn (ctx: ?*anyopaque, offset: usize) void = null,
    pick_ctx: ?*anyopaque = null,
    // The window's paint context, stashed each frame so the click handler can count a double
    // or triple press, and whether a double press takes a whole quoted string (code_edits).
    // Valid while the window it was last rendered in lives: don't press a state after that.
    paint: ?*custom_paint.PaintContext = null,
    strings_on: bool = false,
    inserted: bool = false, // text came in between frames: the next one tells on_change
    // What a double or triple press took, so a drag that follows grows by it and keeps it.
    press_span: ?[2]usize = null,

    // Points the state at new text and starts it over (caret, selection, undo, scroll, folds),
    // keeping its allocator and table memory for the new text's index. Reseed an editor with
    // this rather than by assigning a fresh state, which would leak the old tables.
    pub fn reset(self: *TextAreaState, buf: TextBuffer) void {
        const alloc = self.alloc;
        const lines = self.line_starts;
        const rows = self.vis_starts;
        const folds = self.folds;
        var collapsed = self.collapsed;
        collapsed.unsetAll();
        // The new text gets a seq past every one the old text had, so a reader keyed on edit_seq
        // never takes it for the old one, and changed_since from before it says start over.
        var fresh = buf;
        fresh.edit_seq = @max(self.buf.edit_seq, buf.edit_seq) + 1;
        fresh.base_seq = fresh.edit_seq;
        self.* = .{
            .buf = fresh,
            .alloc = alloc,
            .line_starts = lines,
            .vis_starts = rows,
            .folds = folds,
            .collapsed = collapsed,
        };
        std.debug.assert(self.index_seq == std.math.maxInt(u64)); // the next render rebuilds
        std.debug.assert(self.collapsed.count() == 0);
    }

    // Frees the line, row and fold tables. The state reads as an empty index after, so it may
    // be rendered again (the tables grow back) or dropped.
    pub fn deinit(self: *TextAreaState) void {
        const a = self.alloc;
        a.free(self.line_starts);
        a.free(self.vis_starts);
        a.free(self.folds);
        self.collapsed.deinit(a);
        self.line_starts = &.{};
        self.vis_starts = &.{};
        self.folds = &.{};
        self.collapsed = .{};
        self.line_count = 1;
        self.vis_count = 1;
        self.fold_n = 0;
        self.index_seq = std.math.maxInt(u64);
        self.vis_seq = std.math.maxInt(u64);
        self.fold_seq = std.math.maxInt(u64);
        self.index_short = false;
        std.debug.assert(self.line_starts.len == 0 and self.vis_starts.len == 0);
        std.debug.assert(self.collapsed.bit_length == 0);
    }

    // Insert text at the caret (snippet / programmatic), replacing any selection.
    // Funnels through the same recorded chokepoint, so a caller can cmd-Z it.
    // Move the caret to a byte offset (clearing any selection) and request a scroll so the
    // target row comes into view next render. Used by find navigation to jump to a match. A fold
    // hiding the offset opens first (reveal), so the caret never lands in a hidden body.
    pub fn goto(self: *TextAreaState, off: usize) void {
        self.sel_anchor = null;
        self.caret = @min(off, self.buf.len);
        self.reveal(self.caret);
        self.scroll_to_caret = true;
    }

    // Open every collapsed fold whose hidden body holds byte offset `off`, the outer ones of a
    // nest too, so its row shows. A header line itself is never hidden, and is left as it is.
    pub fn reveal(self: *TextAreaState, off: usize) void {
        if (self.collapsed.count() == 0) return;
        if (self.index_seq != self.buf.edit_seq) rebuild_line_index(self);
        if (self.fold_seq != self.buf.edit_seq) rebuild_folds(self);
        const line = row_of_offset(self, @min(off, self.buf.len));
        std.debug.assert(line < self.line_count);
        var opened = false;
        for (self.folds[0..self.fold_n]) |f| {
            if (line <= f.open or line > f.close) continue;
            if (f.open >= self.collapsed.bit_length or !self.collapsed.isSet(f.open)) continue;
            self.collapsed.unset(f.open);
            opened = true;
        }
        if (opened) self.collapse_seq += 1;
        std.debug.assert(!opened or self.collapse_seq > 0);
    }

    // Replace bytes [a, b) with `text` (line index + undo maintained). Used by find & replace.
    pub fn replace_range(self: *TextAreaState, a: usize, b: usize, text: []const u8) void {
        if (a > b or b > self.buf.len) return;
        _ = edit_replace(self, a, b, text, false);
    }

    pub fn insert_at_caret(self: *TextAreaState, text: []const u8) void {
        const sel = sel_range(self);
        _ = edit_replace(
            self,
            if (sel) |r| r.a else self.caret,
            if (sel) |r| r.b else self.caret,
            text,
            false,
        );
    }
};

// Drives an inline completion popup the caller renders (e.g. an editor autocomplete). Zero-cost
// when the option is null. While `open`, the editor routes the navigation keys (Up/Down move the
// selection with wrap, Enter/Tab commit, Esc dismisses) into this struct instead of the caret, so
// those keys never edit text; every other key (typing, backspace) still edits, which lets the
// caller refilter as the user types. The caller owns the struct: set `open`/`count` each frame
// (clamp `selected` to the current count), read `selected` to highlight a row, and consume
// `commit`/`dismiss` (clearing them) to accept or close.
pub const Completion = struct {
    open: bool = false,
    count: u32 = 0,
    selected: u32 = 0,
    commit: bool = false,
    dismiss: bool = false,
};

// Drives snippet tabstops the caller manages (e.g. after accepting a function completion, its
// argument placeholders). While `active`, Tab / Shift+Tab / Esc route into this struct instead of
// indenting the editor, so the caller can move the selection to the next/previous placeholder or
// exit. Typing still edits (the user replaces a placeholder). The caller owns the struct: set
// `active`, place the selection, and consume `next`/`prev`/`cancel` (clearing them).
pub const Snippet = struct {
    active: bool = false,
    next: bool = false,
    prev: bool = false,
    cancel: bool = false,
};

// Colours for the text the editor is about to draw: bytes [from, to) of `text`, the rows in
// view. Returns spans sorted by start, non-overlapping, inside [from, to), from storage the
// caller owns and keeps until its next call. Called only on frames the editor draws.
pub const SpanFn = *const fn (
    ctx: ?*anyopaque,
    text: []const u8,
    from: usize,
    to: usize,
) []const TextSpan;

pub const CommentSyntax = struct {
    line: []const u8 = "",
    block_open: []const u8 = "",
    block_close: []const u8 = "",
};

pub const TextAreaOptions = struct {
    state: *TextAreaState,
    spans: []const TextSpan = &.{}, // sorted by start, non-overlapping; empty = plain
    // In place of `spans` for a long text: spans for the rows in view only, asked for each
    // drawn frame (`ctx` is passed). A highlighter then never colours what isn't on screen.
    span_fn: ?SpanFn = null,
    theme: *const Theme,
    paint: *custom_paint.PaintContext,
    font_size: f32 = 13,
    line_spacing: f32 = 1.35,
    pad: f32 = 10,
    read_only: bool = false,
    wrap: bool = true, // soft-wrap long lines to the view width (no h-scroll exists)
    wrap_indent: bool = false, // hanging indent: wrapped continuation rows align to the line's indent
    line_numbers: bool = false, // a left gutter numbering logical (newline) lines
    // Find highlighting: byte ranges to band behind the text (search matches); the one at
    // `active_match` reads brighter. Caller navigates by setting caret/sel_anchor to a match.
    match_ranges: []const [2]u32 = &.{},
    active_match: i32 = -1,
    error_ranges: []const [2]u32 = &.{}, // byte spans drawn with a red wavy underline (syntax errors)
    // Parallel to error_ranges: the message shown in a small panel when the pointer hovers a range.
    // Empty (or shorter than error_ranges) = that range underlines but shows no hover detail.
    error_messages: []const []const u8 = &.{},
    bordered: bool = true, // false = fill only, no border/ring (a code pane in a panel)
    // Code-editor smarts: bracket-pair match highlight, auto-close/skip brackets +
    // quotes, pair backspace, Enter auto-indent, Tab/Shift+Tab indent-dedent. Off =
    // a plain text field (Tab inserts a tab, Enter a bare newline).
    code_edits: bool = false,
    // The language's comment markers, for the comment toggles (see comment_key and the docs).
    // Empty = no toggle.
    comments: CommentSyntax = .{},
    // Code folding: a fold chevron in the gutter for every multi-line {...} / [...] region; a click
    // collapses it to its header line. Requires line_numbers. Off = no fold column, no skipping.
    folding: bool = false,
    font_family: []const u8 = "SF Mono",
    on_change: ?*const fn (ctx: ?*anyopaque) void = null,
    on_focus: ?*const fn (ctx: ?*anyopaque) void = null,
    // Fired on a fresh (non-drag) click with the clicked byte offset into the buffer. Lets a
    // read-only viewer act on the token under the cursor (e.g. a JSON value -> add an assertion).
    on_pick: ?*const fn (ctx: ?*anyopaque, offset: usize) void = null,
    // Given the byte offset under the pointer, return the [start, end) byte range to highlight (the
    // clickable token there) or null. Drawn as a subtle hover band, so on_pick targets read as live.
    hover_span_fn: ?*const fn (ctx: ?*anyopaque, offset: usize) ?[2]u32 = null,
    ctx: ?*anyopaque = null,
    // Window-absolute caret rect [x, y, w, h], written every focused frame (zeroed when unfocused)
    // for anchoring an overlay (a completion popup) at the caret. Like a node's rect_out: the value
    // lands during render, so the overlay reads it the next frame.
    caret_out: ?*[4]f32 = null,
    // An inline completion popup's navigation state (see Completion). Null = no popup.
    completion: ?*Completion = null,
    // Snippet tabstop navigation (see Snippet). Null = not in a snippet.
    snippet: ?*Snippet = null,
};

fn is_cont(b: u8) bool {
    return (b & 0xC0) == 0x80; // 0b10xxxxxx UTF-8 continuation byte
}

// The caret and the delete keys go over what is drawn as one, an accent or a joined emoji with it.
fn char_after(bytes: []const u8, at: usize) usize {
    return if (at >= bytes.len) bytes.len else columns.step(bytes, .{ .at = at }).at;
}

fn char_before(st: *const TextAreaState, at: usize) usize {
    std.debug.assert(at <= st.buf.len);
    if (at == 0) return 0;
    if (st.buf.bytes[at - 1] < 0x80) return at - 1;
    // What a character joins depends on those before it, so this walks from the line's start.
    var from: usize = line_start(st, row_of_offset(st, at));
    const text = st.buf.bytes[0..at];
    while (true) {
        std.debug.assert(from < at);
        const plain = columns.plain_len(text[from..]);
        const next = if (plain > 0) from + plain else char_after(text, from);
        if (next == at) return from;
        from = next;
    }
}

// The active selection as a half-open byte range, or null. A zero-width anchor
// (anchor == caret) normalises to no-selection so it never paints or copies.
fn sel_range(st: *const TextAreaState) ?struct { a: usize, b: usize } {
    const an = st.sel_anchor orelse return null;
    if (an == st.caret) return null;
    return .{ .a = @min(an, st.caret), .b = @max(an, st.caret) };
}

fn has_sel(st: *const TextAreaState) bool {
    return sel_range(st) != null;
}

// Room for `need` entries in `slot` from st.alloc. Growing takes half again past `need`, so
// growth by appends stays amortized O(1); a table over SHRINK_FACTOR times `need` gives the
// rest back. False when it couldn't grow; `slot` then keeps what it had.
fn fit(comptime T: type, st: *TextAreaState, slot: *[]T, need: usize) bool {
    const a = st.alloc;
    if (slot.len >= need) {
        if (slot.len > INDEX_MIN_CAP and slot.len / SHRINK_FACTOR > need) {
            // A smaller block that can't be had keeps the larger one: nothing is lost.
            if (a.realloc(slot.*, @max(need, INDEX_MIN_CAP))) |smaller| slot.* = smaller else |_| {}
        }
        std.debug.assert(slot.len >= need);
        return true;
    }
    const roomy = @max(need +| need / 2, INDEX_MIN_CAP);
    const grown = a.realloc(slot.*, roomy) catch a.realloc(slot.*, need) catch return false;
    slot.* = grown;
    std.debug.assert(slot.len >= need);
    return true;
}

// Line 0 starts at offset 0 even when there is no table to hold it (an allocation failed).
fn line_start(st: *const TextAreaState, r: usize) u32 {
    std.debug.assert(r < st.line_count);
    if (r == 0) return 0;
    std.debug.assert(r < st.line_starts.len);
    return st.line_starts[r];
}

// Row 0 starts at offset 0 too: the first line is never folded away or wrapped past.
fn vis_start(st: *const TextAreaState, r: usize) u32 {
    std.debug.assert(r < st.vis_count);
    if (r == 0) return 0;
    std.debug.assert(r < st.vis_starts.len);
    return st.vis_starts[r];
}

fn rebuild_line_index(st: *TextAreaState) void {
    const bytes = st.buf.slice();
    const lines = 1 + std.mem.count(u8, bytes, "\n");
    _ = fit(u32, st, &st.line_starts, lines);
    const cap = @min(lines, st.line_starts.len); // short of `lines` only if the table couldn't grow
    if (cap > 0) st.line_starts[0] = 0;
    var n: usize = 1;
    var from: usize = 0;
    while (n < cap) : (n += 1) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, from, '\n').?; // counted above
        st.line_starts[n] = @intCast(nl + 1);
        from = nl + 1;
    }
    st.line_count = n;
    st.index_short = n < lines;
    st.index_seq = st.buf.edit_seq;
    fit_collapsed(st);
    std.debug.assert(st.line_count >= 1 and st.line_count <= lines);
    std.debug.assert(st.index_short or st.line_count == lines);
}

// The collapsed bits past the last line go when the text gets much shorter; a fold collapsed
// there is gone with its text anyway.
fn fit_collapsed(st: *TextAreaState) void {
    const len = st.collapsed.bit_length;
    if (len <= INDEX_MIN_CAP or len / SHRINK_FACTOR <= st.line_count) return;
    st.collapsed.resize(st.alloc, @max(st.line_count, INDEX_MIN_CAP), false) catch return;
    std.debug.assert(st.collapsed.bit_length >= st.line_count);
    std.debug.assert(st.collapsed.bit_length < len);
}

// Incremental index update after a splice at `pos` that removed `rem_len` bytes
// and inserted `ins` (already applied to the buffer; line_starts still reflects
// the old buffer). Entries before pos stay; entries whose newline fell inside the
// removed range drop; new newlines from `ins` splice in; the tail shifts by the
// net byte delta. O(lines after pos + ins.len) vs a full O(buffer) rescan - the
// hot-path win, since typing would otherwise rescan the whole body every
// keystroke. The table grows by half again when it fills, so that stays amortized.
// Falls back to a full rebuild when the index is short of the text (a table that
// couldn't grow) or can't grow for this edit (rare).
fn update_line_index(st: *TextAreaState, pos: usize, rem_len: usize, ins: []const u8) void {
    const r0 = row_of_offset(st, pos); // line containing pos; line_starts[0..r0] are unchanged
    std.debug.assert(r0 < st.line_count);
    std.debug.assert(st.line_count <= @max(1, st.line_starts.len));
    var tail_start = r0 + 1; // first old entry whose newline lay past the removed range
    while (tail_start < st.line_count and st.line_starts[tail_start] <= pos + rem_len) {
        tail_start += 1;
    }
    const tail_len = st.line_count - tail_start;

    var mid: usize = 0;
    for (ins) |c| {
        if (c == '\n') mid += 1;
    }
    const new_count = r0 + 1 + mid + tail_len;
    // A short index has a truncated tail, so the incremental delta can't be trusted;
    // likewise if the table can't take this edit's lines. Either way a full rebuild
    // is the only correct path: it covers as much as the table holds.
    // Grow only: a shrink here would cut the old tail before it is moved down (a full rebuild
    // gives the room back).
    const room = new_count <= st.line_starts.len or fit(u32, st, &st.line_starts, new_count);
    if (st.index_short or !room) {
        rebuild_line_index(st);
        return;
    }

    const delta: i64 = @as(i64, @intCast(ins.len)) - @as(i64, @intCast(rem_len));
    const dst0 = r0 + 1 + mid; // where the shifted tail lands, just past the new middle entries
    if (dst0 >= tail_start) { // tail moves right (or stays): copy high-to-low so it can't clobber
        var i = tail_len;
        while (i > 0) {
            i -= 1;
            st.line_starts[dst0 + i] = @intCast(@as(i64, st.line_starts[tail_start + i]) + delta);
        }
    } else { // tail moves left: copy low-to-high
        var i: usize = 0;
        while (i < tail_len) : (i += 1) {
            st.line_starts[dst0 + i] = @intCast(@as(i64, st.line_starts[tail_start + i]) + delta);
        }
    }

    var w = r0 + 1; // write the inserted region's newlines between the kept head and the tail
    var j: usize = 0;
    while (j < ins.len) : (j += 1) {
        if (ins[j] == '\n') {
            st.line_starts[w] = @intCast(pos + j + 1);
            w += 1;
        }
    }

    st.line_count = new_count;
    st.index_seq = st.buf.edit_seq;
}

// Largest row r with line_starts[r] <= off.
fn row_of_offset(st: *const TextAreaState, off: usize) usize {
    var lo: usize = 0;
    var hi: usize = st.line_count;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (st.line_starts[mid] <= off) lo = mid else hi = mid; // mid >= 1: in the table
    }
    return lo;
}

// Byte offset one past the last visible char of row r (excludes the '\n'). The last line of a
// short index runs to the end of the text it covers, its next line's start less the newline.
fn line_end(st: *const TextAreaState, r: usize) usize {
    std.debug.assert(r < st.line_count);
    std.debug.assert(st.line_count <= @max(1, st.line_starts.len));
    if (r + 1 < st.line_count) return line_start(st, r + 1) - 1;
    const from = line_start(st, r);
    if (st.index_short) return std.mem.indexOfScalarPos(u8, st.buf.slice(), from, '\n').?;
    return st.buf.len;
}

// Where to cut [start, le) so it fits cols_max display columns: the byte after
// the last space inside the fit (word wrap), else the overflow point itself (a
// word longer than the line hard-breaks). Always consumes >= 1 char before it
// can break, so the segment strictly advances; bounded by the line length.
fn wrap_point(st: *const TextAreaState, start: usize, le: usize, cols_max: usize) usize {
    std.debug.assert(cols_max > 0);
    const text = st.buf.bytes[0..le];
    var p: columns.Place = .{ .at = start };
    var last_break = start;
    while (p.at < le) {
        const room = cols_max -| p.col;
        // Plain text is taken whole; four bytes past the room, for a mark on the last character.
        const plain = @min(room, columns.plain_len(text[p.at..@min(le, p.at + room + 4)]));
        if (plain > 0) {
            const end = p.at + plain;
            if (end == le) break;
            const space = std.mem.lastIndexOfScalar(u8, text[p.at..end], ' ');
            if (space) |i| last_break = p.at + i + 1;
            p = .{ .at = end, .col = p.col + plain };
            continue;
        }
        const next = columns.step(text, p);
        if (next.col > cols_max and p.at > start) {
            return if (last_break > start) last_break else p.at;
        }
        if (text[p.at] == ' ') last_break = next.at;
        p = next;
    }
    return le;
}

// Leading-whitespace display columns of logical line `r` (spaces + tabs).
fn leading_indent_cols(st: *const TextAreaState, r: usize) usize {
    const bytes = st.buf.slice();
    var i = line_start(st, r);
    const le = line_end(st, r);
    var col: usize = 0;
    while (i < le) : (i += 1) {
        if (bytes[i] == ' ') col += 1 else if (bytes[i] == '\t') col = (col / TAB + 1) * TAB else break;
    }
    return col;
}

// Hanging-indent columns a wrapped continuation of logical line `r` is shifted by: its leading
// indent, capped at half the width so the continuation always keeps room. 0 when wrap_indent is off.
fn cont_indent_cols(st: *const TextAreaState, r: usize, cols_max: usize) usize {
    if (!st.wrap_indent or cols_max == 0) return 0;
    return @min(leading_indent_cols(st, r), cols_max / 2);
}

// The indent columns for visual row `r`: the continuation indent for a wrapped row, 0 for the first
// row of its logical line (or when off). Draw + hit-test add this * char_w to the row's base x.
fn row_indent_cols(st: *const TextAreaState, r: usize) usize {
    if (!st.wrap_indent or st.vis_cols == 0) return 0;
    const ls = vis_start(st, r);
    const logical = row_of_offset(st, ls);
    if (ls == line_start(st, logical)) return 0;
    return cont_indent_cols(st, logical, st.vis_cols);
}

// Fold regions: one stack pass over the buffer pairs brackets; a pair spanning >1 logical line
// becomes a foldable [open_line, close_line]. Gated on edit_seq, so it runs only when text changes.
// Brackets inside strings/comments aren't excluded (an approximation).
fn rebuild_folds(st: *TextAreaState) void {
    if (st.fold_seq == st.buf.edit_seq) return;
    st.fold_seq = st.buf.edit_seq;
    st.fold_n = 0;
    var full = false; // the table couldn't grow: later regions are not foldable
    const buf = st.buf.slice();
    var stack: [MAX_FOLD_DEPTH]u32 = undefined; // opener offsets
    var closer: [MAX_FOLD_DEPTH]u8 = undefined; // the closer each opener expects
    var sp: usize = 0;
    for (buf, 0..) |c, i| {
        switch (c) {
            '{', '[', '(' => if (sp < stack.len) {
                stack[sp] = @intCast(i);
                closer[sp] = if (c == '{') '}' else if (c == '[') ']' else ')';
                sp += 1;
            },
            '}', ']', ')' => if (sp > 0 and closer[sp - 1] == c) {
                sp -= 1;
                const ol: u32 = @intCast(row_of_offset(st, stack[sp]));
                const cl: u32 = @intCast(row_of_offset(st, i));
                if (cl > ol and !full) {
                    // Grow only while appending: a fit here would shrink the table to the first
                    // few regions and regrow it on every rebuild. The fit after the sort trims.
                    const room = st.fold_n < st.folds.len or fit(Fold, st, &st.folds, st.fold_n + 1);
                    if (room) {
                        st.folds[st.fold_n] = .{ .open = ol, .close = cl, .cchar = c };
                        st.fold_n += 1;
                    } else full = true;
                }
            },
            else => {},
        }
    }
    sort_folds(st);
    _ = fit(Fold, st, &st.folds, st.fold_n); // gives back a table far bigger than the regions
    std.debug.assert(st.fold_n <= st.folds.len);
    std.debug.assert(st.fold_seq == st.buf.edit_seq);
}

// Sorts the regions by open line and keeps the widest per open line, so nested pairs on one
// header collapse as a whole and fold_at can binary search.
fn sort_folds(st: *TextAreaState) void {
    const list = st.folds[0..st.fold_n];
    std.mem.sort(Fold, list, {}, struct {
        fn lt(_: void, x: Fold, y: Fold) bool {
            return x.open < y.open or (x.open == y.open and x.close > y.close);
        }
    }.lt);
    var w: usize = 0;
    for (list) |f| {
        if (w > 0 and st.folds[w - 1].open == f.open) continue; // a narrower one on the same line
        st.folds[w] = f;
        w += 1;
    }
    st.fold_n = w;
    std.debug.assert(w <= list.len);
    std.debug.assert(w < 2 or st.folds[w - 2].open < st.folds[w - 1].open);
}

// The widest region opening on `line`, or null.
fn fold_at(st: *const TextAreaState, line: usize) ?Fold {
    std.debug.assert(st.fold_n <= st.folds.len);
    const list = st.folds[0..st.fold_n];
    var lo: usize = 0;
    var hi: usize = list.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (list[mid].open < line) lo = mid + 1 else hi = mid;
    }
    std.debug.assert(lo == list.len or list[lo].open >= line);
    return if (lo < list.len and list[lo].open == line) list[lo] else null;
}

// If a fold opens on `line`, the close line of its widest region (so nested pairs on one header
// line collapse as a whole); else null. O(log fold_n).
fn fold_end_at(st: *const TextAreaState, line: usize) ?u32 {
    const f = fold_at(st, line) orelse return null;
    std.debug.assert(f.open == line);
    std.debug.assert(f.close > f.open);
    return f.close;
}

fn line_is_collapsed(st: *const TextAreaState, line: usize) bool {
    std.debug.assert(st.collapsed.bit_length == 0 or st.collapsed.bit_length >= INDEX_MIN_CAP);
    std.debug.assert(st.fold_n <= st.folds.len);
    if (line >= st.collapsed.bit_length or !st.collapsed.isSet(line)) return false;
    return fold_end_at(st, line) != null;
}

// The closing bracket of the widest region opening on `line` (matches fold_end_at's choice), for the
// collapsed marker (an ellipsis, then the closer).
fn fold_cchar_at(st: *const TextAreaState, line: usize) u8 {
    const f = fold_at(st, line) orelse return '}';
    std.debug.assert(f.open == line);
    std.debug.assert(f.cchar == '}' or f.cchar == ']' or f.cchar == ')');
    return f.cchar;
}

// Rebuild the visual index from the (current) logical index. cols_max == 0 ->
// no wrap, so it mirrors line_starts; otherwise each logical line splits into
// wrap_point segments. Gated on vis_seq / vis_cols by the callers, so
// steady-state frames skip it.
//
// O(buffer): re-wraps every line, unlike the incremental logical index. A text
// area is a bounded GUI control and edits are human-paced; an incremental
// re-wrap would only pay off for huge bodies.
fn rebuild_vis_index(st: *TextAreaState, cols_max: usize, folding: bool) void {
    if (folding) rebuild_folds(st); // cheap no-op unless the buffer changed
    st.vis_short = false;
    if (cols_max == 0) {
        _ = fit(u32, st, &st.vis_starts, st.line_count); // a row per line at most, unwrapped
        if (!folding) {
            const n = @min(st.line_count, st.vis_starts.len);
            for (st.vis_starts[0..n], 0..) |*vs, i| vs.* = line_start(st, i);
            st.vis_count = @max(1, n);
            st.vis_short = n < st.line_count;
        } else {
            var v: usize = 0;
            var r: usize = 0;
            while (r < st.line_count) {
                if (v >= st.vis_starts.len) {
                    st.vis_short = true;
                    break;
                }
                st.vis_starts[v] = line_start(st, r);
                v += 1;
                if (line_is_collapsed(st, r)) {
                    const close = fold_end_at(st, r).?;
                    r = close + 1;
                } else r += 1;
            }
            st.vis_count = @max(1, v);
            _ = fit(u32, st, &st.vis_starts, st.vis_count); // folded away: give the rest back
        }
        st.vis_seq = st.buf.edit_seq;
        st.vis_cols = 0;
        st.vis_wrap_indent = st.wrap_indent;
        st.vis_collapse_seq = st.collapse_seq;
        return;
    }
    var v: usize = 0;
    var r: usize = 0;
    outer: while (r < st.line_count) : (r += 1) {
        const le = line_end(st, r);
        const indent = cont_indent_cols(st, r, cols_max);
        var seg: usize = line_start(st, r);
        var first = true;
        while (true) {
            // Wrapping makes rows a line count can't foresee: grow as they come.
            if (v >= st.vis_starts.len and !fit(u32, st, &st.vis_starts, v + 1)) {
                st.vis_short = true;
                break :outer;
            }
            st.vis_starts[v] = @intCast(seg);
            v += 1;
            // Continuation rows are shifted right by `indent`, so they wrap in the narrower width left.
            const cw = if (first) cols_max else @max(1, cols_max -| indent);
            const nxt = wrap_point(st, seg, le, cw);
            std.debug.assert(nxt > seg or seg >= le); // a non-empty segment must advance
            if (nxt >= le) break;
            seg = nxt;
            first = false;
        }
        // A collapsed header shows its own (wrapped) rows; jump past the hidden body to the closer.
        if (folding and line_is_collapsed(st, r)) {
            const close = fold_end_at(st, r).?;
            r = close;
        }
    }
    v = @max(1, v); // row 0 starts at 0 with or without a table
    st.vis_count = v;
    _ = fit(u32, st, &st.vis_starts, v); // the text wrapped to far fewer rows: give the rest back
    std.debug.assert(st.vis_count == 1 or st.vis_count <= st.vis_starts.len);
    std.debug.assert(st.vis_count < 2 or vis_start(st, 1) > 0);
    st.vis_seq = st.buf.edit_seq;
    st.vis_cols = cols_max;
    st.vis_wrap_indent = st.wrap_indent;
    st.vis_collapse_seq = st.collapse_seq;
}

// Largest visual row r with vis_starts[r] <= off.
fn vis_row_of_offset(st: *const TextAreaState, off: usize) usize {
    var lo: usize = 0;
    var hi: usize = st.vis_count;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (st.vis_starts[mid] <= off) lo = mid else hi = mid;
    }
    return lo;
}

// Visible end of visual row r: one past its last drawn char. A soft-wrap
// boundary keeps every byte (the break sits between glyphs); a hard newline at
// the next row's start is excluded.
fn vis_line_end(st: *const TextAreaState, r: usize) usize {
    std.debug.assert(r < st.vis_count);
    std.debug.assert(st.vis_count == 1 or st.vis_count <= st.vis_starts.len);
    const normal = if (r + 1 < st.vis_count) blk: {
        const ns = vis_start(st, r + 1);
        break :blk if (ns > 0 and st.buf.bytes[ns - 1] == '\n') ns - 1 else ns;
    } else st.buf.len;
    // The last row of a short index or row table stops at its own line: the text past it has
    // no rows.
    if (r + 1 == st.vis_count and (st.index_short or st.vis_short)) {
        return @min(normal, line_end(st, row_of_offset(st, vis_start(st, r))));
    }
    // A collapsed header row must not swallow the hidden body: cap it at its own logical line end
    // (the next visual row starts at the region's closer, far past this line).
    if (st.folding_on) {
        const logical = row_of_offset(st, vis_start(st, r));
        if (line_is_collapsed(st, logical)) return @min(normal, line_end(st, logical));
    }
    return normal;
}

// What a screen reader holds of a read-only text at once, however long the text is: the
// view's rows and up to a view's worth before and after, which it can move onto and so scroll
// in. A snapshot's strings share one budget with every other element on the screen, so the
// rows are held to a part of it as well as to a count.
const EXPOSED_ROWS_MAX: usize = 256;
const EXPOSED_BYTES_MAX: usize = 8 * 1024;
const CHUNK_MAX: usize = semantics.label_bytes_max;

comptime {
    std.debug.assert(EXPOSED_BYTES_MAX * 2 <= semantics.string_bytes);
    std.debug.assert(CHUNK_MAX <= EXPOSED_BYTES_MAX);
}

const Rows = struct { first: usize, end: usize };

// The visual rows to expose, from the geometry the last render left: the view's first, then
// outward a row at a time on each side while the count and the bytes allow. None before a
// render, or while the row index is behind the text (the next render brings it up).
fn exposed_rows(st: *const TextAreaState) Rows {
    std.debug.assert(st.vis_count >= 1);
    const none: Rows = .{ .first = 0, .end = 0 };
    if (st.last_line_h <= 0 or st.last_view_h <= 0) return none;
    if (st.vis_seq != st.buf.edit_seq) return none;
    const per_view: usize = @intFromFloat(@ceil(st.last_view_h / st.last_line_h));
    const top: usize = @intFromFloat(@max(0, st.scroll_y) / st.last_line_h);
    if (top >= st.vis_count) return none;
    const low = top -| per_view;
    const high = @min(st.vis_count, top +| 2 * per_view);
    var rows: Rows = .{ .first = top, .end = top + 1 }; // the top row, whatever its length
    var bytes: usize = @min(row_text(st, top).len, EXPOSED_BYTES_MAX);
    while (rows.end < @min(high, top + per_view) and takes(st, rows, rows.end, &bytes)) {
        rows.end += 1;
    }
    for (0..EXPOSED_ROWS_MAX) |_| {
        const before = rows;
        if (rows.end < high and takes(st, rows, rows.end, &bytes)) rows.end += 1;
        if (rows.first > low and takes(st, rows, rows.first - 1, &bytes)) rows.first -= 1;
        if (rows.first == before.first and rows.end == before.end) break;
    }
    std.debug.assert(rows.first <= top and top < rows.end);
    std.debug.assert(rows.end - rows.first <= EXPOSED_ROWS_MAX);
    std.debug.assert(bytes <= EXPOSED_BYTES_MAX);
    return rows;
}

// Whether row `r` still fits beside `rows`; counts its bytes when it does.
fn takes(st: *const TextAreaState, rows: Rows, r: usize, bytes: *usize) bool {
    std.debug.assert(r < st.vis_count);
    std.debug.assert(bytes.* <= EXPOSED_BYTES_MAX);
    if (rows.end - rows.first >= EXPOSED_ROWS_MAX) return false;
    const len = row_text(st, r).len;
    if (bytes.* + len > EXPOSED_BYTES_MAX) return false;
    bytes.* += len;
    return true;
}

// What visual row `r` shows, without the newline that ends it.
fn row_text(st: *const TextAreaState, r: usize) []const u8 {
    std.debug.assert(r < st.vis_count);
    const start = vis_start(st, r);
    const end = vis_line_end(st, r);
    std.debug.assert(start <= end and end <= st.buf.len);
    return st.buf.bytes[start..end];
}

// Where visual row `r` was drawn by the last render: its top, in window points.
fn row_y(st: *const TextAreaState, r: usize) f32 {
    std.debug.assert(r < st.vis_count);
    std.debug.assert(st.last_line_h > 0);
    return st.last_text_y + @as(f32, @floatFromInt(r)) * st.last_line_h - st.scroll_y;
}

// How far the text scrolls in the view the last render gave it: the maximum a read-only
// text's node hands to Semantics.scroll.
pub fn scroll_max(st: *const TextAreaState) f32 {
    std.debug.assert(st.vis_count >= 1);
    std.debug.assert(st.last_line_h >= 0);
    const content = @as(f32, @floatFromInt(st.vis_count)) * st.last_line_h;
    return @max(0, content - st.last_view_h);
}

// The semantics emit of a read-only text in the frame `r`: each exposed row a text element,
// keyed by where it starts in the text so it keeps its id while the text scrolls. A row longer
// than a label holds (a line that does not wrap) is several elements, cut between characters.
pub fn emit_rows(st: *const TextAreaState, r: BoundsF, sink: *semantics.Sink) void {
    std.debug.assert(r.size.width >= 0);
    const rows = exposed_rows(st);
    std.debug.assert(rows.end - rows.first <= EXPOSED_ROWS_MAX);
    const view = BoundsF.init(r.origin.x, st.last_text_y, r.size.width, st.last_view_h);
    const width = @max(0, r.origin.x + r.size.width - st.last_text_x);
    var bytes: usize = 0;
    var row = rows.first;
    while (row < rows.end) : (row += 1) {
        const text = row_text(st, row);
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        const place = BoundsF.init(st.last_text_x, row_y(st, row), width, st.last_line_h);
        var at: usize = 0;
        while (at < text.len and bytes < EXPOSED_BYTES_MAX) {
            const room = @min(CHUNK_MAX, EXPOSED_BYTES_MAX - bytes);
            const chunk = chunk_of(text[at..], room);
            if (chunk.len == 0) break;
            const key = @as(u64, vis_start(st, row)) + at + 1;
            sink.add_row(&.{ .role = .text, .label = chunk, .key = key }, place, view);
            at += chunk.len;
            bytes += chunk.len;
        }
    }
    std.debug.assert(bytes <= EXPOSED_BYTES_MAX);
}

// The longest start of `text` within `max` bytes that ends between characters.
fn chunk_of(text: []const u8, max: usize) []const u8 {
    std.debug.assert(max <= CHUNK_MAX);
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    std.debug.assert(end <= max);
    return text[0..end];
}

fn vis_col_of(st: *const TextAreaState, row: usize, off: usize) usize {
    return columns.width(st.buf.bytes[vis_start(st, row)..off]);
}

// The byte offset `cols` columns into visual row `row`: the start of the character there, or, past
// `share` of its width, the next one. Columns reset to 0 at each visual row's start.
fn byte_offset_at_cols(st: *const TextAreaState, row: usize, cols: f32, share: f32) usize {
    std.debug.assert(share > 0 and share <= 1);
    const text = st.buf.bytes[0..vis_line_end(st, row)];
    var p: columns.Place = .{ .at = vis_start(st, row) };
    while (p.at < text.len) {
        const next = columns.step(text, p);
        const from: f32 = @floatFromInt(p.col);
        const to: f32 = @floatFromInt(next.col);
        if (cols < from + (to - from) * share) break;
        p = next;
    }
    return p.at;
}

// The caret place nearest to a pointer `rel_x` points into visual row `row`.
fn caret_place_at(st: *const TextAreaState, row: usize, rel_x: f32) usize {
    const cols = if (rel_x <= 0 or st.char_w <= 0) 0 else rel_x / st.char_w;
    return byte_offset_at_cols(st, row, cols, 0.5);
}

// Sticky column for up/down, in visual-row coordinates.
fn refresh_goal(st: *TextAreaState) void {
    st.goal_col = vis_col_of(st, vis_row_of_offset(st, st.caret), st.caret);
}

// One on_point hitbox drives both a click and a drag-select: the press sets the
// anchor, then PaintContext re-feeds this thunk on every mouseDragged (so
// st.dragging tells press from drag). drag_end_thunk clears the capture.
// Collapse/expand a fold whose header is `line`. Collapsing pulls the caret out of the body it is
// about to hide, so caret/selection stay on a visible row.
fn toggle_fold(st: *TextAreaState, line: usize) void {
    std.debug.assert(line < st.line_count);
    const close = fold_end_at(st, line) orelse return;
    std.debug.assert(close > line);
    // The bits grow to the line count the first time a fold collapses; without room it stays open.
    if (line >= st.collapsed.bit_length) {
        st.collapsed.resize(st.alloc, @max(st.line_count, INDEX_MIN_CAP), false) catch return;
    }
    if (st.collapsed.isSet(line)) {
        st.collapsed.unset(line);
    } else {
        st.collapsed.set(line);
        const cl = row_of_offset(st, st.caret);
        if (cl > line and cl <= close) {
            st.caret = line_end(st, line);
            st.sel_anchor = null;
        }
    }
    st.collapse_seq += 1;
}

fn click_thunk(ctx: ?*anyopaque, px: f32, py: f32) void {
    const st: *TextAreaState = @ptrCast(@alignCast(ctx orelse return));
    // Read first: a held press on a fold chevron returns early and must not leave it set.
    const held = has_touch and st.touch_hold;
    st.touch_hold = false;
    // A click in the fold-chevron column toggles that row's region instead of moving the caret.
    if (st.folding_on and st.last_fold_w > 0 and px >= st.last_fold_x and px < st.last_fold_x + st.last_fold_w) {
        const fy = py - st.last_text_y + st.scroll_y;
        var vr: usize = if (fy <= 0 or st.last_line_h <= 0) 0 else @intFromFloat(fy / st.last_line_h);
        if (vr >= st.vis_count) vr = st.vis_count - 1;
        const logical = row_of_offset(st, vis_start(st, vr));
        if (fold_end_at(st, logical) != null) {
            toggle_fold(st, logical);
            return;
        }
    }
    const rel_y = py - st.last_text_y + st.scroll_y;
    var row: usize =
        if (rel_y <= 0 or st.last_line_h <= 0) 0 else @intFromFloat(rel_y / st.last_line_h);
    if (row >= st.vis_count) row = st.vis_count - 1;
    // Undo the row's hanging indent so the column maps to the row's first char at 0.
    const rel_x = px - st.last_text_x - @as(f32, @floatFromInt(row_indent_cols(st, row))) * st.char_w;
    const col: usize =
        if (rel_x <= 0 or st.char_w <= 0) 0 else @intFromFloat(rel_x / st.char_w + 0.5);
    const off = caret_place_at(st, row, rel_x);

    if (!st.dragging) {
        st.dragging = true;
        st.press_span = null;
        if (held and !st.focused) {
            st.focused = true;
            if (st.on_focus) |cb| cb(st.focus_ctx);
        }
        const mouse_run: u8 = if (st.paint) |p| p.press_run else 1;
        const run: u8 = if (held) 2 else if (custom_shell.touching()) 1 else mouse_run;
        if (run >= 2 and st.focused) {
            // The char under the pointer, not the nearest caret gap, decides what a
            // double press takes: the right half of a closing quote is still the string.
            const hit = char_under(st, row, rel_x);
            const line = row_of_offset(st, hit);
            const lo = line_start(st, line);
            const hi = line_end(st, line);
            const span = press_span(st.buf.slice(), lo, hi, hit, run, st.strings_on);
            st.sel_anchor = span[0];
            st.caret = span[1];
            st.press_span = span;
            refresh_goal(st);
            st.blink_phase_t0 = st.now_cached;
            st.drag_autoscroll_dy = 0;
            st.undo_coalesce = false;
            return;
        }
        if (custom_shell.current_shift_down() and st.focused) {
            if (st.sel_anchor == null) st.sel_anchor = st.caret; // extend from the live caret
            st.caret = off;
        } else {
            st.sel_anchor = off; // fresh press: anchor == caret -> no band yet
            st.caret = off;
        }
        st.goal_col = col;
        // A tap on the editor that already has focus: the user may have put the keyboard away.
        if (touch_input and st.focused) custom_shell.retake_text_delta();
        st.focused = true;
        st.blink_phase_t0 = st.now_cached; // solid caret on click
        st.drag_autoscroll_dy = 0;
        st.undo_coalesce = false; // a click ends the typing run
        if (st.on_focus) |cb| cb(st.focus_ctx); // caller unfocuses its other areas
        // A viewer gets the char under the pointer, not the nearest caret gap: a tap on the right
        // half of a one-digit value is still that value, not the comma after it.
        if (st.on_pick) |cb| cb(st.pick_ctx, char_under(st, row, rel_x));
    } else {
        if (st.press_span) |span| {
            // A drag after a double or triple press keeps what it took and grows from its far end.
            if (off < span[0]) {
                st.sel_anchor = span[1];
                st.caret = off;
            } else if (off > span[1]) {
                st.sel_anchor = span[0];
                st.caret = off;
            } else {
                st.sel_anchor = span[0];
                st.caret = span[1];
            }
        } else {
            st.caret = off;
        }
        st.goal_col = col;
        const top = st.last_text_y;
        const bot = st.last_text_y + st.last_view_h;
        st.drag_autoscroll_dy =
            if (py < top) -st.last_line_h else if (py > bot) st.last_line_h else 0;
    }
}

// The byte of the char under a pointer `rel_x` into visual row `row`. Past the end of a row it
// is the row's last char, not the next row's first.
fn char_under(st: *const TextAreaState, row: usize, rel_x: f32) usize {
    const cols = if (rel_x <= 0 or st.char_w <= 0) 0 else rel_x / st.char_w;
    const hit = byte_offset_at_cols(st, row, cols, 1);
    if (hit == vis_line_end(st, row) and hit > vis_start(st, row)) return char_before(st, hit);
    return hit;
}

fn hold_thunk(ctx: ?*anyopaque) void {
    const st: *TextAreaState = @ptrCast(@alignCast(ctx orelse return));
    st.touch_hold = true;
}

fn drag_end_thunk(ctx: ?*anyopaque) void {
    const st: *TextAreaState = @ptrCast(@alignCast(ctx orelse return));
    st.dragging = false;
    st.drag_autoscroll_dy = 0;
}

// Drop focus: the paint context calls this when a press lands outside the editor
// (registered via text_focus_blur while focused).
fn blur_thunk(ctx: *anyopaque) void {
    const st: *TextAreaState = @ptrCast(@alignCast(ctx));
    st.focused = false;
}

// Seed/clear the anchor before a caret move: Shift extends (anchor stays put),
// no Shift collapses the selection.
fn extend_begin(st: *TextAreaState, ev: custom_shell.KeyEvent) void {
    if (ev.mods.shift) {
        if (st.sel_anchor == null) st.sel_anchor = st.caret;
    } else {
        st.sel_anchor = null;
    }
}

// Copy the selection to the clipboard. No selection -> leave the clipboard be.
fn copy_selection(st: *TextAreaState) bool {
    const r = sel_range(st) orelse return false;
    // ends are lead boundaries -> valid UTF-8
    custom_shell.pasteboard_write_string(st.buf.bytes[r.a..r.b]);
    return true;
}

// Paste at the caret, replacing any selection. Reads into a bounded scratch and
// trims a capacity-truncated tail back to the last whole codepoint. edit_replace
// fit-checks before mutating, so a too-big paste over a selection keeps it.
fn paste_at_caret(st: *TextAreaState) bool {
    var scratch: [PASTE_CAP]u8 = undefined;
    const raw = custom_shell.pasteboard_read_into(&scratch);
    var n = raw.len;
    if (n == PASTE_CAP and n > 0) { // only a capacity-filling read can split a codepoint
        var lead_i = n - 1;
        while (lead_i > 0 and is_cont(scratch[lead_i])) lead_i -= 1; // bounded: <= 3 steps
        const lead = scratch[lead_i];
        const need: usize =
            if (lead < 0x80) 1 else if (lead < 0xE0) 2 else if (lead < 0xF0) 3 else 4;
        if (n - lead_i < need) n = lead_i; // last codepoint incomplete -> drop it
    }
    const sel = sel_range(st);
    return edit_replace(
        st,
        if (sel) |r| r.a else st.caret,
        if (sel) |r| r.b else st.caret,
        scratch[0..n],
        false,
    );
}

// cmd-letter shortcuts (macOS): select-all / copy / cut / paste / undo / redo.
// Lowercased for Caps Lock. With Shift only redo is the area's: the rest are the app's, which may
// bind Cmd+Shift+C. Returns whether the buffer changed.
fn apply_cmd_char(st: *TextAreaState, ch: u21, mods: custom_shell.KeyMods, read_only: bool) bool {
    const lower: u21 = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
    if (mods.shift and lower != 'z') return false;
    switch (lower) {
        'a' => {
            st.sel_anchor = 0;
            st.caret = st.buf.len;
            refresh_goal(st);
            return false;
        },
        'c' => {
            _ = copy_selection(st);
            return false;
        },
        'x' => {
            if (read_only) return false;
            const r = sel_range(st) orelse return false;
            custom_shell.pasteboard_write_string(st.buf.bytes[r.a..r.b]); // copy before deleting
            return edit_replace(st, r.a, r.b, "", false);
        },
        'v' => {
            if (read_only) return false;
            return paste_at_caret(st);
        },
        'z' => {
            if (read_only) return false;
            return if (mods.shift) redo(st) else undo(st); // cmd-shift-z = redo
        },
        'y' => {
            if (read_only) return false;
            return redo(st); // common alternate redo
        },
        else => return false,
    }
}

// Caret on/off from the blink epoch. Pure fn of wall-clock so 60/120Hz blink at
// the same rate; phase resets to 0 (solid) at every blink_phase_t0 update.
fn caret_visible(st: *const TextAreaState, now_s: f64) bool {
    const dt = now_s - st.blink_phase_t0;
    const phase = dt - @floor(dt / BLINK_PERIOD_S) * BLINK_PERIOD_S;
    return phase < BLINK_PERIOD_S * 0.5;
}

// Seconds until the caret's next on<->off flip: a pure fn of the blink epoch, so
// a focused editor can schedule one wakeup per flip instead of animating every frame.
fn next_blink_edge_s(st: *const TextAreaState, now_s: f64) f64 {
    const dt = now_s - st.blink_phase_t0;
    const phase = dt - @floor(dt / BLINK_PERIOD_S) * BLINK_PERIOD_S;
    const half = BLINK_PERIOD_S * 0.5;
    return if (phase < half) half - phase else BLINK_PERIOD_S - phase;
}

// Top of the arena bytes used by the undo region; redo bytes (if any) sit above.
fn undo_high_water(st: *const TextAreaState) usize {
    if (st.undo_count == 0) return 0;
    const op = st.undo_ops[st.undo_count - 1];
    return op.ins_at + op.ins_len; // inserted is pushed last per op
}

fn undo_clear(st: *TextAreaState) void {
    st.undo_count = 0;
    st.undo_total = 0;
    st.undo_arena_len = 0;
    st.undo_coalesce = false;
}

// Drop the oldest op (its bytes are at the arena bottom) and slide the rest down.
fn undo_evict_oldest(st: *TextAreaState) void {
    std.debug.assert(st.undo_count > 0);
    // only called mid-record, redo tail already dropped
    std.debug.assert(st.undo_total == st.undo_count);
    const freed = st.undo_ops[0].ins_at + st.undo_ops[0].ins_len; // op[0] occupies arena[0..freed]
    var i: usize = 1;
    while (i < st.undo_total) : (i += 1) {
        var op = st.undo_ops[i];
        op.rem_at -= @intCast(freed);
        op.ins_at -= @intCast(freed);
        st.undo_ops[i - 1] = op;
    }
    st.undo_total -= 1;
    if (st.undo_count > 0) st.undo_count -= 1;
    std.mem.copyForwards(
        u8,
        st.undo_arena[0 .. st.undo_arena_len - freed],
        st.undo_arena[freed..st.undo_arena_len],
    );
    st.undo_arena_len -= freed;
}

// Room for a new op of `need` bytes: drops the redo tail, then the oldest ops. False (with the
// history cleared) when it can't fit at all.
fn undo_reserve(st: *TextAreaState, need: usize) bool {
    st.undo_total = st.undo_count; // drop redo tail
    st.undo_arena_len = undo_high_water(st); // reclaim redo bytes
    if (need > UNDO_ARENA) {
        undo_clear(st);
        return false;
    }
    while (st.undo_count == UNDO_MAX_OPS or st.undo_arena_len + need > UNDO_ARENA) {
        if (st.undo_count == 0) {
            // nothing left to evict; need <= UNDO_ARENA (checked above) so the empty state fits
            undo_clear(st);
            break;
        }
        undo_evict_oldest(st);
    }
    std.debug.assert(st.undo_arena_len + need <= UNDO_ARENA);
    return true;
}

// One record per line edit, in order: pos (u32, little-endian), removed len (u8),
// inserted len (u8), then the removed and the inserted bytes. Read before the edits are applied.
const LINE_RECORD_HEAD = 6;

fn record_lines(st: *TextAreaState, edits: []const LineEdit) void {
    std.debug.assert(edits.len > 0);
    var need: usize = 0;
    var grows = false;
    var shrinks = false;
    for (edits) |e| {
        need += LINE_RECORD_HEAD + e.removed + e.added.len;
        grows = grows or e.added.len > e.removed;
        shrinks = shrinks or e.added.len < e.removed;
    }
    // replay_lines never checks an insert: a batch that only grows or only shrinks fits
    // partway through whenever it fits whole, in both directions.
    std.debug.assert(!(grows and shrinks));
    if (!undo_reserve(st, need)) return;
    const at = st.undo_arena_len;
    var w = at;
    for (edits) |e| {
        std.debug.assert(e.removed <= 255 and e.added.len <= 255);
        std.mem.writeInt(u32, st.undo_arena[w..][0..4], @intCast(e.at), .little);
        st.undo_arena[w + 4] = @intCast(e.removed);
        st.undo_arena[w + 5] = @intCast(e.added.len);
        w += LINE_RECORD_HEAD;
        @memcpy(st.undo_arena[w..][0..e.removed], st.buf.slice()[e.at..][0..e.removed]);
        w += e.removed;
        @memcpy(st.undo_arena[w..][0..e.added.len], e.added);
        w += e.added.len;
    }
    std.debug.assert(w - at == need);
    st.undo_arena_len = w;
    st.undo_ops[st.undo_count] = .{
        .pos = @intCast(edits[0].at),
        .rem_at = @intCast(at),
        .rem_len = @intCast(need),
        .ins_at = @intCast(w),
        .ins_len = 0,
        .lines = @intCast(edits.len),
    };
    st.undo_count += 1;
    st.undo_total = st.undo_count;
}

// Replays a batch op's records front to back, in ascending order. Going forward, each edit
// shifts what follows it, so `delta` (what the earlier records grew the text by) moves each
// position to where it is now. Going back, the records before one are already undone, so its
// stored position is right as it is. Undo swaps the two halves of every record.
fn replay_lines(st: *TextAreaState, op: UndoOp, forward: bool) void {
    std.debug.assert(op.lines > 0);
    var r: usize = op.rem_at;
    var delta: isize = 0;
    var first: usize = 0;
    for (0..op.lines) |k| {
        const pos0 = std.mem.readInt(u32, st.undo_arena[r..][0..4], .little);
        const rl: usize = st.undo_arena[r + 4];
        const il: usize = st.undo_arena[r + 5];
        const removed = st.undo_arena[r + LINE_RECORD_HEAD ..][0..rl];
        const inserted = st.undo_arena[r + LINE_RECORD_HEAD + rl ..][0..il];
        const pos: usize = @intCast(@as(isize, @intCast(pos0)) + delta);
        const take = if (forward) rl else il;
        const put = if (forward) inserted else removed;
        if (take > 0) st.buf.delete_range(pos, pos + take);
        if (put.len > 0) _ = st.buf.insert_bytes(pos, put);
        if (forward) delta += @as(isize, @intCast(put.len)) - @as(isize, @intCast(take));
        if (k == 0) first = pos;
        r += LINE_RECORD_HEAD + rl + il;
    }
    std.debug.assert(r == op.rem_at + op.rem_len);
    st.caret = first;
}

// Record one splice. coalesce lets a single typed char extend the top op so a
// run of typing is one undo step. A new op discards the redo tail; eviction
// drops oldest groups when the rings fill; an edit too big to store clears the
// history (the buffer edit still stands - it just becomes un-undoable).
fn record_splice(
    st: *TextAreaState,
    pos: usize,
    removed: []const u8,
    inserted: []const u8,
    coalesce: bool,
) void {
    if (coalesce and st.undo_coalesce and st.undo_count > 0 and removed.len == 0) {
        const top = &st.undo_ops[st.undo_count - 1];
        const contiguous = top.rem_len == 0 and
            top.pos + top.ins_len == pos and
            top.ins_at + top.ins_len == st.undo_arena_len;
        if (contiguous and st.undo_arena_len + inserted.len <= UNDO_ARENA) {
            @memcpy(st.undo_arena[st.undo_arena_len..][0..inserted.len], inserted);
            st.undo_arena_len += inserted.len;
            top.ins_len += @intCast(inserted.len);
            return;
        }
    }
    if (!undo_reserve(st, removed.len + inserted.len)) return;
    const rem_at: u32 = @intCast(st.undo_arena_len);
    @memcpy(st.undo_arena[st.undo_arena_len..][0..removed.len], removed);
    st.undo_arena_len += removed.len;
    const ins_at: u32 = @intCast(st.undo_arena_len);
    @memcpy(st.undo_arena[st.undo_arena_len..][0..inserted.len], inserted);
    st.undo_arena_len += inserted.len;
    st.undo_ops[st.undo_count] = .{
        .pos = @intCast(pos),
        .rem_at = rem_at,
        .rem_len = @intCast(removed.len),
        .ins_at = ins_at,
        .ins_len = @intCast(inserted.len),
    };
    st.undo_count += 1;
    st.undo_total = st.undo_count;
}

// The single mutation chokepoint: replace buffer[a..b) with `text`, recording
// one undo op. Every edit (typing, delete, paste, cut) funnels here so undo
// captures a selection-replace as one step. Fit-checks before mutating so an
// overflow is a clean no-op (nothing recorded). Returns whether it changed.
fn edit_replace(st: *TextAreaState, a: usize, b: usize, text: []const u8, coalesce: bool) bool {
    std.debug.assert(a <= b);
    std.debug.assert(b <= st.buf.len);
    // update_line_index needs the index current for the pre-edit buffer. render
    // guarantees that, but a caller editing a seeded buffer before the first
    // render would not - rebuild once if stale (a no-op in steady-state typing).
    if (st.buf.edit_seq != st.index_seq) rebuild_line_index(st);
    const rem_len = b - a;
    if (rem_len == 0 and text.len == 0) return false;
    if (st.buf.len - rem_len + text.len > st.buf.bytes.len) {
        st.full = true;
        return false;
    }
    st.full = false;
    record_splice(st, a, st.buf.bytes[a..b], text, coalesce); // capture removed before delete_range
    if (rem_len > 0) st.buf.delete_range(a, b);
    if (text.len > 0) _ = st.buf.insert_bytes(a, text);
    st.caret = a + text.len;
    st.sel_anchor = null;
    update_line_index(st, a, rem_len, text); // incremental: O(lines after pos), not O(buffer)
    rebuild_vis_index(st, st.vis_cols, st.folding_on); // the wrap layout shifted with the edit
    refresh_goal(st);
    st.undo_coalesce = coalesce;
    return true;
}

// The tail of an undo (taken = true) or a redo of a batch op.
fn undo_done(st: *TextAreaState, taken: bool) bool {
    std.debug.assert(if (taken) st.undo_count > 0 else st.undo_count < st.undo_total);
    if (taken) st.undo_count -= 1 else st.undo_count += 1;
    std.debug.assert(st.caret <= st.buf.len);
    st.sel_anchor = null;
    st.undo_coalesce = false;
    rebuild_line_index(st);
    rebuild_vis_index(st, st.vis_cols, st.folding_on);
    refresh_goal(st);
    return true;
}

// Reverse the top op: delete its inserted run, restore its removed bytes. The op
// moves to the redo region.
fn undo(st: *TextAreaState) bool {
    if (st.undo_count == 0) return false;
    const op = st.undo_ops[st.undo_count - 1];
    if (op.lines > 0) {
        replay_lines(st, op, false);
        return undo_done(st, true);
    }
    if (op.ins_len > 0) st.buf.delete_range(op.pos, op.pos + op.ins_len);
    if (op.rem_len > 0) _ = st.buf.insert_bytes(op.pos, st.undo_arena[op.rem_at..][0..op.rem_len]);
    st.undo_count -= 1;
    st.caret = op.pos + op.rem_len;
    st.sel_anchor = null;
    st.undo_coalesce = false;
    rebuild_line_index(st);
    rebuild_vis_index(st, st.vis_cols, st.folding_on); // the wrap layout shifted with the edit
    refresh_goal(st);
    return true;
}

fn redo(st: *TextAreaState) bool {
    if (st.undo_count >= st.undo_total) return false;
    const op = st.undo_ops[st.undo_count];
    if (op.lines > 0) {
        replay_lines(st, op, true);
        return undo_done(st, false);
    }
    if (op.rem_len > 0) st.buf.delete_range(op.pos, op.pos + op.rem_len);
    if (op.ins_len > 0) _ = st.buf.insert_bytes(op.pos, st.undo_arena[op.ins_at..][0..op.ins_len]);
    st.undo_count += 1;
    st.caret = op.pos + op.ins_len;
    st.sel_anchor = null;
    st.undo_coalesce = false;
    rebuild_line_index(st);
    rebuild_vis_index(st, st.vis_cols, st.folding_on); // the wrap layout shifted with the edit
    refresh_goal(st);
    return true;
}

// Replace the current selection (or the caret point if none) with text. coalesce
// only takes effect for plain typing with no selection (the consecutive-char undo
// run), so callers pass true for typed chars and false for enter/tab.
fn edit_at_selection(st: *TextAreaState, text: []const u8, coalesce: bool) bool {
    const sel = sel_range(st);
    const a = if (sel) |r| r.a else st.caret;
    const b = if (sel) |r| r.b else st.caret;
    return edit_replace(st, a, b, text, coalesce and sel == null);
}

// Horizontal caret move. Plain (no shift) over a selection collapses to its edge;
// otherwise extend/move by one grapheme boundary.
fn move_horiz(st: *TextAreaState, ev: custom_shell.KeyEvent, forward: bool) void {
    const bytes = st.buf.slice();
    if (!ev.mods.shift) if (sel_range(st)) |r| {
        st.sel_anchor = null;
        st.caret = if (forward) r.b else r.a;
        refresh_goal(st);
        return;
    };
    extend_begin(st, ev);
    st.caret = if (forward) char_after(bytes, st.caret) else char_before(st, st.caret);
    refresh_goal(st);
}

// Vertical caret move to the goal column on the adjacent visual row.
fn move_vert(st: *TextAreaState, ev: custom_shell.KeyEvent, down: bool) void {
    extend_begin(st, ev);
    const row = vis_row_of_offset(st, st.caret);
    if (if (down) row + 1 >= st.vis_count else row == 0) return;
    const goal: f32 = @floatFromInt(st.goal_col);
    st.caret = byte_offset_at_cols(st, if (down) row + 1 else row - 1, goal, 0.5);
}

// Caret to the start (to_end=false) or end of the current visual line.
fn move_line(st: *TextAreaState, ev: custom_shell.KeyEvent, to_end: bool) void {
    extend_begin(st, ev);
    const row = vis_row_of_offset(st, st.caret);
    if (to_end) {
        st.caret = vis_line_end(st, row);
        st.goal_col = vis_col_of(st, row, st.caret);
    } else {
        st.caret = vis_start(st, row);
        st.goal_col = 0;
    }
}

// Caret to the document start (to_end=false) or end. Cmd+Up/Down on macOS, Ctrl+Home/End elsewhere.
fn move_doc(st: *TextAreaState, ev: custom_shell.KeyEvent, to_end: bool) void {
    extend_begin(st, ev);
    st.caret = if (to_end) st.buf.len else 0;
    refresh_goal(st);
}

// Caret by one word: forward stops after the next word, backward at the start of the previous one.
// Option+arrow on macOS, Ctrl+arrow elsewhere.
fn move_word(st: *TextAreaState, ev: custom_shell.KeyEvent, forward: bool) void {
    const bytes = st.buf.slice();
    extend_begin(st, ev);
    st.caret = if (forward) next_word(bytes, st.caret) else prev_word(bytes, st.caret);
    refresh_goal(st);
}

fn next_word(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len and !is_word(bytes[i])) i += 1; // skip separators
    while (i < bytes.len and is_word(bytes[i])) i += 1; // then the word
    return if (i == bytes.len) i else char_after(bytes, i - 1); // with a mark on its last letter
}
fn prev_word(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i > 0 and !is_word(bytes[i - 1])) i -= 1;
    while (i > 0 and is_word(bytes[i - 1])) i -= 1;
    return i;
}

const INDENT = "  "; // code-editor indent unit (two spaces)

fn is_word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// What a press of `run` presses at byte `hit` takes on the line [lo, hi). Three take the line
// and its newline. Two take the inside of the "..." string the press falls in (a press on
// either quote counts) when `strings` is on, so a JSON value comes out whole to paste over;
// else the word, else the one char under the pointer.
fn press_span(
    bytes: []const u8,
    lo: usize,
    hi: usize,
    hit_in: usize,
    run: u8,
    strings: bool,
) [2]usize {
    std.debug.assert(lo <= hi);
    std.debug.assert(hi <= bytes.len);
    std.debug.assert(run >= 2);
    if (run >= 3) return .{ lo, if (hi < bytes.len) hi + 1 else hi };
    const hit = std.math.clamp(hit_in, lo, hi);
    if (strings) if (string_around(bytes[lo..hi], hit - lo)) |s| return .{ lo + s[0], lo + s[1] };
    if (hit == hi) return .{ hi, hi };
    if (!is_word_byte(bytes[hit])) return .{ hit, char_after(bytes, hit) };
    var a = hit;
    var b = hit;
    while (a > lo and is_word_byte(bytes[a - 1])) a -= 1;
    while (b < hi and is_word_byte(bytes[b])) b += 1;
    std.debug.assert(lo <= a);
    std.debug.assert(a <= hit);
    std.debug.assert(hit < b);
    std.debug.assert(b <= hi);
    return .{ a, b };
}

// A word char for a double press: ASCII letters, digits, '_', and any byte of a non-ASCII
// char, so a press never splits a UTF-8 sequence.
fn is_word_byte(c: u8) bool {
    return is_word(c) or c >= 0x80;
}

// The inside of the double-quoted string on `line` whose text or quotes hold the char at `at`,
// or null when it falls outside every string. Backslash escapes count;
// a string left open runs to the end of the line.
fn string_around(line: []const u8, at: usize) ?[2]usize {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != '"') {
            i += 1;
            continue;
        }
        const open = i;
        i += 1;
        while (i < line.len and line[i] != '"') i += if (line[i] == '\\') 2 else 1;
        const close = @min(i, line.len);
        if (at >= open and at <= close and at < line.len) return .{ open + 1, close };
        if (at < open) return null;
        i = close + 1;
    }
    return null;
}

fn is_quote(c: u8) bool {
    return c == '"' or c == '\'' or c == '`';
}
fn closer_for(c: u8) ?u8 {
    return switch (c) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => null,
    };
}
// The two bytes are an empty auto-closed pair the caret sits inside (backspace drops both).
fn is_empty_pair(l: u8, r: u8) bool {
    if (is_quote(l) and l == r) return true;
    if (closer_for(l)) |cc| return cc == r;
    return false;
}

// Wrap the current selection [a,b) in `open`..`close`, leaving the inner text
// selected. Two splices (a Ctrl+Z each) - offsets from the tail so they stay valid.
fn surround(st: *TextAreaState, a: usize, b: usize, open: u8, close: u8) bool {
    _ = edit_replace(st, b, b, &[_]u8{close}, false);
    _ = edit_replace(st, a, a, &[_]u8{open}, false);
    st.sel_anchor = a + 1;
    st.caret = b + 1;
    refresh_goal(st);
    return true;
}

// Insert `open``close` at the caret and sit between them.
fn insert_pair(st: *TextAreaState, open: u8, close: u8) bool {
    if (!edit_replace(st, st.caret, st.caret, &[_]u8{ open, close }, false)) return false;
    st.caret -= 1;
    refresh_goal(st);
    return true;
}

// Auto-close / skip / surround for a typed ASCII char. Returns null to fall through
// to the plain insert; a bool means it handled the key (value = buffer changed).
fn code_type_char(st: *TextAreaState, ch: u8) ?bool {
    const buf = st.buf.slice();
    const next: ?u8 = if (st.caret < buf.len) buf[st.caret] else null;
    const prev: ?u8 = if (st.caret > 0) buf[st.caret - 1] else null;

    if (sel_range(st)) |r| {
        // Typing a bracket/quote over a selection wraps it (never destroys it).
        if (closer_for(ch)) |cc| return surround(st, r.a, r.b, ch, cc);
        if (is_quote(ch)) return surround(st, r.a, r.b, ch, ch);
        return null;
    }

    // Skip over the just-typed closing char when it already sits under the caret.
    if ((ch == ')' or ch == ']' or ch == '}' or is_quote(ch)) and next == ch) {
        st.caret += 1;
        refresh_goal(st);
        return false;
    }
    if (closer_for(ch)) |cc| return insert_pair(st, ch, cc);
    if (is_quote(ch)) {
        // Don't pair inside a word (apostrophes) or right before one.
        const in_word = (prev != null and is_word(prev.?)) or (next != null and is_word(next.?));
        if (!in_word) return insert_pair(st, ch, ch);
    }
    return null;
}

// Enter with indent: carry the current line's leading whitespace; an opener just
// before the caret adds a level, and an opener/closer straddling the caret opens a
// blank indented line between them.
fn code_newline(st: *TextAreaState) bool {
    if (sel_range(st) != null) return edit_at_selection(st, "\n", false);
    const buf = st.buf.slice();
    const a = st.caret;
    const ls = line_start_of(buf, a);
    var ind_len: usize = 0;
    while (ls + ind_len < a and (buf[ls + ind_len] == ' ' or buf[ls + ind_len] == '\t')) ind_len += 1;
    const prev: ?u8 = if (a > 0) buf[a - 1] else null;
    const next: ?u8 = if (a < buf.len) buf[a] else null;
    const open_before = prev != null and closer_for(prev.?) != null;
    const closer_after = open_before and next != null and closer_for(prev.?).? == next.?;

    var scratch: [512]u8 = undefined;
    var w: usize = 0;
    const put = struct {
        fn s(dst: []u8, at: *usize, bytes2: []const u8) bool {
            if (at.* + bytes2.len > dst.len) return false;
            @memcpy(dst[at.*..][0..bytes2.len], bytes2);
            at.* += bytes2.len;
            return true;
        }
    }.s;
    const indent = buf[ls..][0..ind_len];
    if (!put(&scratch, &w, "\n")) return edit_at_selection(st, "\n", false);
    if (!put(&scratch, &w, indent)) return edit_at_selection(st, "\n", false);
    if (open_before and !put(&scratch, &w, INDENT)) return edit_at_selection(st, "\n", false);
    const caret_to = a + w; // caret lands at the end of the (indented) new line
    if (closer_after) {
        if (!put(&scratch, &w, "\n") or !put(&scratch, &w, indent)) return edit_at_selection(st, "\n", false);
    }
    if (!edit_replace(st, a, a, scratch[0..w], false)) return false;
    st.caret = caret_to;
    refresh_goal(st);
    return true;
}

fn line_start_of(buf: []const u8, off: usize) usize {
    var i = off;
    while (i > 0 and buf[i - 1] != '\n') i -= 1;
    return i;
}

// Tab / Shift+Tab in code mode: Shift dedents the touched lines; a plain Tab over a
// multi-line selection indents them; otherwise it just inserts one indent.
fn code_tab(st: *TextAreaState, shift: bool) bool {
    const sel = sel_range(st);
    if (shift) {
        const a = if (sel) |r| r.a else st.caret;
        const b = if (sel) |r| r.b else st.caret;
        return block_indent(st, a, b, true, sel != null);
    }
    if (sel) |r| {
        if (std.mem.indexOfScalar(u8, st.buf.slice()[r.a..r.b], '\n') != null)
            return block_indent(st, r.a, r.b, false, true);
    }
    return edit_at_selection(st, INDENT, false);
}

// One change to a run of lines: `removed` bytes at `at` give way to `added`.
const LineEdit = struct { at: usize, removed: usize, added: []const u8 };

// The line edits, in order, as one change: one undo step that stores only what each line lost
// and gained, and a buffer too full for all of it is left as it was.
fn edit_lines(st: *TextAreaState, edits: []const LineEdit) bool {
    std.debug.assert(edits.len > 0);
    var removed: usize = 0;
    var added: usize = 0;
    var prev_end: usize = 0;
    for (edits) |e| {
        std.debug.assert(e.at >= prev_end and e.at + e.removed <= st.buf.len);
        prev_end = e.at + e.removed;
        removed += e.removed;
        added += e.added.len;
    }
    if (st.buf.len - removed + added > st.buf.bytes.len) {
        st.full = true;
        return false;
    }
    st.full = false;
    const before = st.buf.len;
    record_lines(st, edits);
    var delta: isize = 0;
    for (edits) |e| {
        const pos: usize = @intCast(@as(isize, @intCast(e.at)) + delta);
        if (e.removed > 0) st.buf.delete_range(pos, pos + e.removed);
        if (e.added.len > 0) _ = st.buf.insert_bytes(pos, e.added);
        delta += @as(isize, @intCast(e.added.len)) - @as(isize, @intCast(e.removed));
    }
    std.debug.assert(@as(isize, @intCast(st.buf.len)) == @as(isize, @intCast(before)) + delta);
    st.undo_coalesce = false;
    rebuild_line_index(st);
    rebuild_vis_index(st, st.vis_cols, st.folding_on);
    return true;
}

// Where `off` lands once `edits` are applied. An offset inside a removed run snaps to its
// start; one sitting exactly where text goes in moves past it only when `push` is set, so a
// lone caret follows its line's text while a selection's edge keeps the new marker inside.
fn map_offset(off: usize, edits: []const LineEdit, push: bool) usize {
    var delta: isize = 0;
    for (edits) |e| {
        std.debug.assert(e.removed == 0 or e.added.len == 0);
        if (off < e.at or (off == e.at and !push and e.removed == 0)) break;
        if (e.removed > 0 and off < e.at + e.removed) {
            return @intCast(@as(isize, @intCast(e.at)) + delta);
        }
        delta += @as(isize, @intCast(e.added.len)) - @as(isize, @intCast(e.removed));
    }
    const at: isize = @as(isize, @intCast(off)) + delta;
    std.debug.assert(at >= 0);
    return @intCast(at);
}

// The lines a selection [a, b) touches: from a's line start to the end of b's line, leaving out
// a line the selection only reaches the start of.
fn touched_lines(buf: []const u8, a: usize, b: usize) [2]usize {
    std.debug.assert(a <= b and b <= buf.len);
    const lo = line_start_of(buf, a);
    const last = if (b > a and buf[b - 1] == '\n') b - 1 else b;
    const hi = std.mem.indexOfScalarPos(u8, buf, last, '\n') orelse buf.len;
    std.debug.assert(lo <= hi);
    return .{ lo, hi };
}

// The end of a line's text, before its \n and any \r, so CRLF text reads like LF text.
fn line_text_end(buf: []const u8, from: usize, hi: usize) usize {
    std.debug.assert(from <= hi and hi <= buf.len);
    var end = std.mem.indexOfScalarPos(u8, buf[0..hi], from, '\n') orelse hi;
    if (end > from and buf[end - 1] == '\r') end -= 1;
    std.debug.assert(end >= from and end <= hi);
    return end;
}

// Indent (or dedent) every line touched by [a,b]. Restores a block selection when the caller
// had one, so a repeated Tab keeps working.
fn block_indent(st: *TextAreaState, a: usize, b: usize, dedent: bool, had_sel: bool) bool {
    const buf = st.buf.slice();
    const span = touched_lines(buf, a, b);
    var edits: std.ArrayList(LineEdit) = .empty;
    defer edits.deinit(st.alloc);
    var i = span[0];
    while (i <= span[1]) {
        std.debug.assert(i <= buf.len);
        if (dedent) {
            var rm: usize = 0;
            if (i < span[1] and buf[i] == '\t') {
                rm = 1;
            } else {
                while (rm < INDENT.len and i + rm < span[1] and buf[i + rm] == ' ') rm += 1;
            }
            if (rm > 0) {
                const e: LineEdit = .{ .at = i, .removed = rm, .added = "" };
                edits.append(st.alloc, e) catch return false;
            }
        } else {
            edits.append(st.alloc, .{ .at = i, .removed = 0, .added = INDENT }) catch return false;
        }
        const nl = std.mem.indexOfScalarPos(u8, buf[0..span[1]], i, '\n') orelse break;
        i = nl + 1;
    }
    if (edits.items.len == 0) return false;
    std.debug.assert(edits.items.len <= span[1] - span[0] + 1);
    const hi_after = map_offset(span[1], edits.items, true);
    const lone_caret = if (had_sel) 0 else map_offset(st.caret, edits.items, true);
    if (!edit_lines(st, edits.items)) return false;
    if (had_sel) {
        st.sel_anchor = span[0];
        st.caret = hi_after;
    } else {
        st.caret = lone_caret;
        st.sel_anchor = null;
    }
    refresh_goal(st);
    return true;
}

// Comments out every non-blank line touched by the selection (or the caret's line) at the
// shallowest indent among them, so the block keeps its shape; when every one already starts
// with the marker, takes it (and the space after it) back off.
fn toggle_line_comment(st: *TextAreaState, marker: []const u8) bool {
    if (marker.len == 0 or marker.len > 16) return false;
    const buf = st.buf.slice();
    const sel = sel_range(st);
    const span = touched_lines(buf, if (sel) |r| r.a else st.caret, if (sel) |r| r.b else st.caret);
    var firsts: std.ArrayList(usize) = .empty;
    defer firsts.deinit(st.alloc);
    var all_marked = true;
    var depth: usize = std.math.maxInt(usize);
    var i = span[0];
    while (i <= span[1]) {
        const end = line_text_end(buf, i, span[1]);
        var t = i;
        while (t < end and (buf[t] == ' ' or buf[t] == '\t')) t += 1;
        if (t < end) {
            firsts.append(st.alloc, t) catch return false;
            depth = @min(depth, t - i);
            if (!std.mem.startsWith(u8, buf[t..end], marker)) all_marked = false;
        }
        const nl = std.mem.indexOfScalarPos(u8, buf[0..span[1]], i, '\n') orelse break;
        i = nl + 1;
    }
    if (firsts.items.len == 0) return false;
    std.debug.assert(depth <= span[1] - span[0]);
    var insert_buf: [17]u8 = undefined;
    @memcpy(insert_buf[0..marker.len], marker);
    insert_buf[marker.len] = ' ';
    const insert = insert_buf[0 .. marker.len + 1];
    var edits: std.ArrayList(LineEdit) = .empty;
    defer edits.deinit(st.alloc);
    for (firsts.items) |t| {
        const e: LineEdit = if (all_marked) blk: {
            var len = marker.len;
            if (t + len < span[1] and buf[t + len] == ' ') len += 1;
            break :blk .{ .at = t, .removed = len, .added = "" };
        } else .{ .at = line_start_of(buf, t) + depth, .removed = 0, .added = insert };
        edits.append(st.alloc, e) catch return false;
    }
    std.debug.assert(edits.items.len == firsts.items.len);
    const lone = sel == null;
    const caret = map_offset(st.caret, edits.items, lone);
    const anchor: ?usize = if (st.sel_anchor) |an| map_offset(an, edits.items, lone) else null;
    if (!edit_lines(st, edits.items)) return false;
    st.caret = caret;
    st.sel_anchor = anchor;
    refresh_goal(st);
    return true;
}

// Wraps the selection in the block markers, or unwraps it when it is one block from end to end;
// with no selection, opens an empty block with the caret inside.
fn toggle_block_comment(st: *TextAreaState, c: CommentSyntax) bool {
    const open = c.block_open;
    const close = c.block_close;
    if (open.len == 0 or close.len == 0 or open.len > 16 or close.len > 16) return false;
    const sel = sel_range(st);
    const a = if (sel) |r| r.a else st.caret;
    const b = if (sel) |r| r.b else st.caret;
    std.debug.assert(a <= b and b <= st.buf.len);
    const text = st.buf.slice()[a..b];
    const one_block = text.len >= open.len + close.len and std.mem.startsWith(u8, text, open) and
        std.mem.indexOfPos(u8, text, open.len, close) == text.len - close.len;
    const backwards = if (st.sel_anchor) |an| an > st.caret else false;
    var new_end: usize = 0;
    if (one_block) {
        var lo = open.len;
        var hi = text.len - close.len;
        if (lo < hi and text[lo] == ' ') lo += 1;
        if (hi > lo and text[hi - 1] == ' ') hi -= 1;
        const inner = text[lo..hi];
        const edits = [_]LineEdit{
            .{ .at = a, .removed = lo, .added = "" },
            .{ .at = a + hi, .removed = text.len - hi, .added = "" },
        };
        if (!edit_lines(st, &edits)) return false;
        new_end = a + inner.len;
    } else {
        var open_sp: [17]u8 = undefined;
        var sp_close: [17]u8 = undefined;
        @memcpy(open_sp[0..open.len], open);
        open_sp[open.len] = ' ';
        sp_close[0] = ' ';
        @memcpy(sp_close[1..][0..close.len], close);
        const edits = [_]LineEdit{
            .{ .at = a, .removed = 0, .added = open_sp[0 .. open.len + 1] },
            .{ .at = b, .removed = 0, .added = sp_close[0 .. close.len + 1] },
        };
        if (!edit_lines(st, &edits)) return false;
        new_end = b + open.len + close.len + 2;
        if (sel == null) {
            st.sel_anchor = null;
            st.caret = a + open.len + 1;
            refresh_goal(st);
            return true;
        }
    }
    std.debug.assert(new_end <= st.buf.len);
    st.sel_anchor = if (backwards) new_end else a;
    st.caret = if (backwards) a else new_end;
    if (st.sel_anchor.? == st.caret) st.sel_anchor = null;
    refresh_goal(st);
    return true;
}

// Windows reports AltGr as Ctrl+Alt: a layout that types / with AltGr must not toggle, so
// there Alt never does and Shift picks the block toggle instead.
fn comment_key(ev: custom_shell.KeyEvent) ?enum { line, block } {
    std.debug.assert(ev.code == .char);
    if (ev.ch != '/' or !ev.mods.cmd or ev.mods.ctrl) return null;
    if (builtin.os.tag == .windows) {
        if (ev.mods.alt) return null;
        return if (ev.mods.shift) .block else .line;
    }
    return if (ev.mods.alt) .block else .line;
}

// The browser has its own use for some of them: Safari's cmd+/ shows its status bar.
fn keep_comment_chords(opts: TextAreaOptions) void {
    if (!opts.code_edits or opts.read_only) return;
    // Some layouts have the slash on Shift.
    for ([_]bool{ false, true }) |shift| {
        const line: custom_shell.KeyEvent = .{
            .ch = '/',
            .mods = .{ .cmd = true, .shift = shift },
        };
        var block = line;
        block.mods.alt = true;
        std.debug.assert(comment_key(line) == .line);
        std.debug.assert(comment_key(block) == .block);
        if (opts.comments.line.len > 0) web.keyboard.keep_chord(line);
        if (opts.comments.block_open.len > 0) web.keyboard.keep_chord(block);
    }
}

fn apply_key(
    st: *TextAreaState,
    ev: custom_shell.KeyEvent,
    read_only: bool,
    code: bool,
    comments: CommentSyntax,
) bool {
    const bytes = st.buf.slice();
    if (ev.code != .char) st.undo_coalesce = false; // any non-typing key ends the typing run
    switch (ev.code) {
        .char => {
            if (code and !read_only) if (comment_key(ev)) |k| return switch (k) {
                .line => toggle_line_comment(st, comments.line),
                .block => toggle_block_comment(st, comments),
            };
            if (ev.mods.cmd and !ev.mods.ctrl and !ev.mods.alt) {
                return apply_cmd_char(st, ev.ch, ev.mods, read_only);
            }
            if (ev.mods.cmd or ev.mods.ctrl) return false; // other shortcuts: not text
            if (read_only or ev.ch < ' ') return false;
            if (is_mac and ev.ch >= 0xF700 and ev.ch < 0xF800) return false; // AppKit's F1, Help...
            if (code and ev.ch < 128) if (code_type_char(st, @intCast(ev.ch))) |changed| return changed;
            var scratch: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ev.ch, &scratch) catch return false;
            return edit_at_selection(st, scratch[0..n], true);
        },
        .enter => {
            if (read_only) return false;
            if (ev.mods.cmd or ev.mods.ctrl) return false; // Cmd/Ctrl+Enter is a shortcut (send), not a newline
            if (code) return code_newline(st);
            return edit_at_selection(st, "\n", false);
        },
        .tab => {
            if (read_only) return false;
            if (code) return code_tab(st, ev.mods.shift);
            return edit_at_selection(st, "\t", false);
        },
        .backspace => {
            if (read_only) return false;
            // delete the range, not one char
            if (sel_range(st)) |r| return edit_replace(st, r.a, r.b, "", false);
            if (st.caret == 0) return false;
            // Option (macOS) / Ctrl (Linux/Win) + Backspace deletes the previous word.
            const word = if (is_mac) ev.mods.alt else ev.mods.cmd;
            if (word) return edit_replace(st, prev_word(bytes, st.caret), st.caret, "", false);
            if (code and st.caret < st.buf.len and is_empty_pair(bytes[st.caret - 1], bytes[st.caret]))
                return edit_replace(st, st.caret - 1, st.caret + 1, "", false); // drop both of an empty pair
            return edit_replace(st, char_before(st, st.caret), st.caret, "", false);
        },
        .delete_fwd => {
            if (read_only) return false;
            if (sel_range(st)) |r| return edit_replace(st, r.a, r.b, "", false);
            if (st.caret >= st.buf.len) return false;
            const word = if (is_mac) ev.mods.alt else ev.mods.cmd;
            if (word) return edit_replace(st, st.caret, next_word(bytes, st.caret), "", false); // delete the next word
            return edit_replace(st, st.caret, char_after(bytes, st.caret), "", false);
        },
        .left => {
            const word = if (is_mac) ev.mods.alt else ev.mods.cmd;
            if (is_mac and ev.mods.cmd) {
                move_line(st, ev, false); // macOS Cmd+Left: line start
            } else if (word) {
                move_word(st, ev, false); // Option (macOS) / Ctrl (Linux/Win): previous word
            } else {
                move_horiz(st, ev, false);
            }
            return false;
        },
        .right => {
            const word = if (is_mac) ev.mods.alt else ev.mods.cmd;
            if (is_mac and ev.mods.cmd) {
                move_line(st, ev, true);
            } else if (word) {
                move_word(st, ev, true);
            } else {
                move_horiz(st, ev, true);
            }
            return false;
        },
        .home => {
            if (ev.mods.cmd) move_doc(st, ev, false) else move_line(st, ev, false); // Ctrl/Cmd+Home: doc start
            return false;
        },
        .end => {
            if (ev.mods.cmd) move_doc(st, ev, true) else move_line(st, ev, true);
            return false;
        },
        .up => {
            // macOS Cmd+Up: document start.
            if (is_mac and ev.mods.cmd) move_doc(st, ev, false) else move_vert(st, ev, false);
            return false;
        },
        .down => {
            if (is_mac and ev.mods.cmd) move_doc(st, ev, true) else move_vert(st, ev, true);
            return false;
        },
        .escape => {
            if (has_sel(st)) st.sel_anchor = null // first Esc: clear selection, keep caret + focus
            else st.focused = false; // then Esc: drop focus
            return false;
        },
        .page_up, .page_down => return false,
    }
}

fn mono_style(family: []const u8, size: f32, col: Rgba, weight: FontWeight) label.Style {
    return .{ .font_family = family, .font_size = size, .weight = weight, .color = col };
}

// Per-frame geometry shared by the draw helpers (all in points).
const Geom = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text_x: f32,
    text_y: f32,
    line_h: f32,
    view_h: f32,
    gutter_w: f32 = 0, // left line-number column (0 = none); text_x already past it
    num_right_x: f32 = 0, // x that line numbers right-align to
    fold_x: f32 = 0, // left edge of the fold-chevron column (0-width when folding is off)
    fold_w: f32 = 0,
};

fn digit_count(n: usize) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

// A caller-prefilled buffer could leave the caret or anchor past the end or
// mid-codepoint; snap both so no path splits a UTF-8 sequence.
fn snap_caret(st: *TextAreaState) void {
    if (st.caret > st.buf.len) st.caret = st.buf.len;
    st.caret = columns.char_start(st.buf.slice(), st.caret);
    if (st.sel_anchor) |an| {
        st.sel_anchor = columns.char_start(st.buf.slice(), @min(an, st.buf.len));
    }
}

// Caret nav runs on the column-sized visual index, so char_w must exist first.
fn measure_char_w(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions) void {
    const w_style = mono_style(opts.font_family, opts.font_size, opts.theme.foreground, .normal);
    const zero = label.measure(b, "0", w_style);
    st.char_w = zero.width;
    st.ascent = zero.ascent;
}

// Drain the shared key queue (only the focused area consumes). Returns whether
// the buffer changed; keeps the line index valid mid-drain.
fn drain_keys(st: *TextAreaState, opts: TextAreaOptions) bool {
    const p = opts.paint;
    var changed = false;
    for (p.keys()) |ev| {
        if (opts.completion) |c| if (c.open and completion_key(c, ev)) continue; // popup ate the nav key
        if (opts.snippet) |s| if (s.active and snippet_key(s, ev)) continue; // Tab/Esc drive the tabstops
        if (apply_key(st, ev, opts.read_only, opts.code_edits, opts.comments)) changed = true;
        if (st.buf.edit_seq != st.index_seq) rebuild_line_index(st);
    }
    if (p.keys().len > 0) st.blink_phase_t0 = st.now_cached; // any key -> solid caret
    return changed;
}

// Text from the input method (ime.insert), between frames: one edit and one undo step.
fn insert_thunk(id: usize, text: []const u8) bool {
    const st: *TextAreaState = @ptrFromInt(id);
    const p = st.paint orelse return false;
    std.debug.assert(p.key_len <= p.key_events.len);
    // Keys typed just before it still wait for a frame: it queues behind them if it fits.
    if (p.key_len > 0 and text.len <= p.key_events.len - p.key_len) return false;
    snap_caret(st); // the app may have shortened the text since the last frame
    if (edit_at_selection(st, text, true)) st.inserted = true;
    return true;
}

// Not under a modal, which owns the keyboard: the input method would type into the text below it.
fn takes_text(st: *const TextAreaState, opts: TextAreaOptions) bool {
    return st.focused and !opts.read_only and !opts.paint.block_keys;
}

// The keys and text since the last frame. Whether the buffer changed.
fn take_typed(st: *TextAreaState, opts: TextAreaOptions) bool {
    const p = opts.paint;
    if (p.warm_pass) return false;
    if (is_mac and !takes_text(st, opts) and !opts.read_only) keep_composed(st, p);
    const drained = st.focused and !p.block_keys and drain_keys(st, opts);
    defer st.inserted = false;
    return drained or st.inserted;
}

// Text still being composed when the app took the keyboard away stays where it was typed. The
// composition ends here, or a field focused later in this frame would commit it again.
fn keep_composed(st: *TextAreaState, p: *custom_paint.PaintContext) void {
    const text = custom_shell.ime_preedit(@intFromPtr(st));
    if (text.len == 0) return;
    if (edit_at_selection(st, text, true)) st.inserted = true;
    custom_shell.end_composition(p.handle);
}

test "text from the input method is one edit and one undo step, in order with waiting keys" {
    const ime = @import("../ime.zig");
    var backing: [256]u8 = undefined;
    var paint: custom_paint.PaintContext = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = 0 },
        .alloc = std.testing.allocator,
        .paint = &paint,
    };
    defer st.deinit();
    paint.key_len = 0;
    ime.publish(.{ .id = @intFromPtr(&st), .rect = .{ 0, 0, 1, 16 }, .insert = insert_thunk });
    _ = ime.end_frame(1, true);
    defer ime.release(1);
    const before = st.buf.edit_seq;
    const kana: [40][3]u8 = @splat("\u{306b}".*);
    const long: []const u8 = @ptrCast(&kana); // more characters than the key queue holds
    try std.testing.expect(ime.insert(long));
    try std.testing.expectEqual(before + 1, st.buf.edit_seq);
    try std.testing.expectEqualStrings(long, st.buf.slice());
    try std.testing.expect(st.inserted);
    try std.testing.expect(undo(&st));
    try std.testing.expectEqualStrings("", st.buf.slice());
    try std.testing.expect(!ime.insert("a\x08"));
    paint.key_len = 1;
    try std.testing.expect(!ime.insert("ab"));
    try std.testing.expect(ime.insert(long)); // never cut short
    paint.key_len = 0;
    st.buf.delete_range(0, st.buf.len); // the app clears it after a send
    try std.testing.expect(ime.insert("bc"));
    try std.testing.expectEqualStrings("bc", st.buf.slice());
}

test "only a focused area that can be edited, with no modal over it, takes text" {
    var paint: custom_paint.PaintContext = undefined;
    paint.block_keys = false;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &.{}, .len = 0 },
        .alloc = std.testing.allocator,
    };
    var opts: TextAreaOptions = undefined;
    opts.paint = &paint;
    opts.read_only = false;
    try std.testing.expect(!takes_text(&st, opts));
    st.focused = true;
    try std.testing.expect(takes_text(&st, opts));
    paint.block_keys = true;
    try std.testing.expect(!takes_text(&st, opts));
    paint.block_keys = false;
    opts.read_only = true;
    try std.testing.expect(!takes_text(&st, opts));
}

test "function and control keys type nothing into the text" {
    var backing: [16]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    const f5: u21 = 0xF708;
    if (is_mac) try std.testing.expect(!apply_key(&st, .{ .ch = f5 }, false, false, .{}));
    try std.testing.expect(!apply_key(&st, .{ .ch = 0x10 }, false, false, .{}));
    try std.testing.expect(apply_key(&st, .{ .ch = 0xF8FF }, false, false, .{})); // Option+Shift+K
}

test "text still composed when the app moves the focus goes into its own area, once" {
    if (!is_mac) return error.SkipZigTest;
    const ime = @import("../ime.zig");
    const objc = @import("../platform/macos/objc.zig");
    var backing: [16]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    const NSView = objc.get_class("NSView") orelse return error.SkipZigTest;
    var paint: custom_paint.PaintContext = undefined;
    paint.handle.content_view = objc.msg_send(objc.Id, objc.alloc(NSView), "init", .{});
    paint.block_keys = false;
    paint.warm_pass = false;
    var opts: TextAreaOptions = undefined;
    opts.paint = &paint;
    ime.publish(.{ .id = @intFromPtr(&st), .rect = .{ 0, 0, 1, 16 } });
    _ = ime.end_frame(1, true);
    defer ime.release(1);
    ime.set_preedit("\u{c694}");
    opts.read_only = true;
    try std.testing.expect(!take_typed(&st, opts));
    opts.read_only = false;
    paint.warm_pass = true;
    try std.testing.expect(!take_typed(&st, opts));
    paint.warm_pass = false;
    try std.testing.expect(take_typed(&st, opts));
    try std.testing.expectEqual(@as(usize, 0), ime.preedit().len);
    try std.testing.expect(!take_typed(&st, opts));
    try std.testing.expectEqualStrings("\u{c694}", st.buf.slice());
}

// While a completion popup is open, the navigation keys drive it, not the caret. Returns true when
// the key was consumed (so it must not also edit text); typing + backspace fall through to refilter.
fn completion_key(c: *Completion, ev: custom_shell.KeyEvent) bool {
    switch (ev.code) {
        .up => {
            if (c.count > 0) c.selected = (c.selected + c.count - 1) % c.count;
            return true;
        },
        .down => {
            if (c.count > 0) c.selected = (c.selected + 1) % c.count;
            return true;
        },
        .enter, .tab => {
            // Enter with the primary modifier is the app's shortcut (send), as it is with no
            // popup open: not a pick. The app decides what becomes of the popup.
            if (ev.code == .enter and (ev.mods.cmd or ev.mods.ctrl)) return false;
            c.commit = true;
            return true;
        },
        .escape => {
            c.dismiss = true;
            return true;
        },
        else => return false,
    }
}

test "enter picks from an open completion; with the primary modifier it is left to the app" {
    var c: Completion = .{ .open = true, .count = 3 };
    try std.testing.expect(completion_key(&c, .{ .code = .enter }));
    try std.testing.expect(c.commit);
    c.commit = false;
    try std.testing.expect(!completion_key(&c, .{ .code = .enter, .mods = .{ .cmd = true } }));
    try std.testing.expect(!completion_key(&c, .{ .code = .enter, .mods = .{ .ctrl = true } }));
    try std.testing.expect(!c.commit);
    // Tab still picks, whatever is held.
    try std.testing.expect(completion_key(&c, .{ .code = .tab }));
    try std.testing.expect(c.commit);
}

// While a snippet is active, Tab / Shift+Tab / Esc move between tabstops instead of indenting. The
// caller moves the selection and clears the flag; typing falls through to edit the placeholder.
fn snippet_key(s: *Snippet, ev: custom_shell.KeyEvent) bool {
    switch (ev.code) {
        .tab => {
            if (ev.mods.shift) s.prev = true else s.next = true;
            return true;
        },
        .escape => {
            s.cancel = true;
            return true;
        },
        else => return false,
    }
}

// Wheel capture + edge-drag autoscroll + caret-follow (only when the caret
// moved), then clamp. A pure wheel / idle frame keeps the user's scroll.
fn apply_scroll(st: *TextAreaState, opts: TextAreaOptions, g: Geom, caret_moved: bool) void {
    const p = opts.paint;
    const content_h = @as(f32, @floatFromInt(st.vis_count)) * g.line_h;
    // Focused under a soft keyboard, only the rows above it count as shown, and the text can
    // scroll up past its end until its last line clears the keyboard. The caret is brought
    // back into view whenever the keyboard opens, moves or resizes.
    const line = p.kbd_line();
    const shown = if (st.focused) shown_h(g.text_y, g.view_h, g.line_h, line) else g.view_h;
    if (st.focused and line != st.kbd_seen) {
        st.kbd_seen = line;
        if (line < 1e8) st.scroll_to_caret = true;
    }
    const max_scroll = @max(0, content_h - shown);
    // pointer_over, as a scroll node: a finger drag suppresses hover but still scrolls the text.
    const is_over = max_scroll > 0 and p.pointer_over(g.x, g.y, g.w, g.h);
    // A finger at rest may be about to move this one, so the scrolls around it do not give.
    if (is_over and p.wheel_dy == 0) p.over.inner[1] = @intFromPtr(st);
    if (is_over and p.wheel_dy != 0 and !p.last_over.is_past) {
        const before = st.scroll_y;
        st.scroll_y = std.math.clamp(st.scroll_y - p.wheel_dy, 0, max_scroll);
        p.wheel_dy = 0;
        if (coasts) {
            st.coast.active = false; // the finger caught it
            // A wheel has no release to set a coast off.
            const is_finger = custom_shell.touching();
            st.drag_touch = if (is_finger) p.touch_seq else null;
            // The innermost scroll the drag moved takes the release's velocity.
            if (is_finger and st.scroll_y != before) {
                p.touch_owner = @intFromPtr(st);
                p.over.inner[1] = @intFromPtr(st);
            }
        }
    }
    if (coasts) coast_step(st, p, max_scroll);
    if (st.dragging and st.drag_autoscroll_dy != 0) st.scroll_y += st.drag_autoscroll_dy;
    if (caret_moved or st.scroll_to_caret) {
        const top = @as(f32, @floatFromInt(vis_row_of_offset(st, st.caret))) * g.line_h;
        if (top < st.scroll_y) st.scroll_y = top;
        if (top + g.line_h > st.scroll_y + shown) st.scroll_y = top + g.line_h - shown;
        st.scroll_to_caret = false;
        st.coast.active = false; // else its next step takes the caret out of view again
    }
    st.scroll_y = std.math.clamp(st.scroll_y, 0, max_scroll);
    p.note_wheel(.{ g.x, g.y, g.w, g.h }, 1, st.scroll_y, max_scroll);
}

// Android and the web: on the release of a drag that moved the text, it coasts on the finger's
// velocity as a scroll node does (fling.zig), and stops at either end or on a later press that
// caught it.
fn coast_step(st: *TextAreaState, p: *custom_paint.PaintContext, max_scroll: f32) void {
    std.debug.assert(coasts);
    std.debug.assert(max_scroll >= 0);
    if (st.drag_touch) |seq| if (p.release_seq == seq) {
        st.drag_touch = null;
        if (p.touch_owner == @intFromPtr(st)) {
            p.touch_owner = 0;
            st.coast = p.coast(st.scroll_y, -p.release_v[1]);
            st.coast_touch = seq;
        }
    };
    if (!st.coast.active) return;
    // `caught` stays set until the next press: only a press after the release that set this
    // coast off stops it, not the one that caught the last coast and then flicked again.
    if (coast_caught(p.caught, p.touch_seq, @intFromPtr(st), st.coast_touch)) {
        st.coast.active = false;
        return;
    }
    const step = fling.at(st.coast, p.now_s);
    st.scroll_y = std.math.clamp(step.pos, 0, max_scroll);
    const at_start = step.pos <= 0 and step.velocity <= 0;
    const at_end = step.pos >= max_scroll and step.velocity >= 0;
    if (step.done or at_start or at_end) st.coast.active = false else p.move();
}

fn coast_caught(caught: usize, touch_seq: u32, self: usize, coast_touch: u32) bool {
    std.debug.assert(self != 0);
    return caught == self and touch_seq != coast_touch;
}

// How much of a text band `view_h` tall from `top` shows above a keyboard whose top is at
// `kbd_line` (1e9 or more: no keyboard), keeping one line of room above it.
fn shown_h(top: f32, view_h: f32, line_h: f32, kbd_line: f32) f32 {
    std.debug.assert(view_h >= 0);
    std.debug.assert(line_h > 0);
    if (kbd_line >= 1e8) return view_h;
    return std.math.clamp(kbd_line - line_h - top, @min(line_h, view_h), view_h);
}

test "an editor under the keyboard shows only the rows above it, less one line" {
    try std.testing.expectEqual(@as(f32, 600), shown_h(100, 600, 20, 1e9)); // no keyboard
    try std.testing.expectEqual(@as(f32, 280), shown_h(100, 600, 20, 400));
    try std.testing.expectEqual(@as(f32, 600), shown_h(100, 600, 20, 900)); // below the editor
    try std.testing.expectEqual(@as(f32, 20), shown_h(100, 600, 20, 90)); // a line at least
}

// Draws row[from.at..to) with every piece at its own column on the row's baseline, whatever width
// and height the font gives the one before it, and returns the place after it: past `to` when that
// is inside a character. The first `plain` bytes of the row are known to be plain text. The row is
// done at column `last`, see last_col.
fn draw_text(
    b: *RenderBuilder,
    char_w: f32,
    row: []const u8,
    plain: usize,
    from: columns.Place,
    to: usize,
    row_x: f32,
    last: usize,
    baseline: f32,
    style: label.Style,
) RenderError!columns.Place {
    std.debug.assert(to <= row.len);
    var p = from;
    var tried = from.at; // narrow letters up to here are not on the font's grid
    while (p.at < to) {
        if (p.col >= last) return .{ .at = row.len, .col = p.col };
        const x = row_x + @as(f32, @floatFromInt(p.col)) * char_w;
        var next: columns.Place = if (to <= plain)
            .{ .at = to, .col = p.col + to - p.at }
        else
            columns.piece(row, p, to, last);
        const wide = next.col - p.col == 2 and columns.step(row, p).at == next.at;
        if (!wide and next.at < to and p.at >= tried) {
            // Accented letters are in most mono fonts: they go out with the text around them.
            const run = columns.narrow_run(row, p, to, last);
            tried = run.at;
            if (run.at > next.at) {
                const grid_w = @as(f32, @floatFromInt(run.col - p.col)) * char_w;
                const font_w = label.measure(b, row[p.at..run.at], style).width;
                if (@abs(font_w - grid_w) < 0.05) next = run;
            }
        }
        if (row[p.at] != '\t') {
            const from_sprites = .{ b.sprites.items.len, b.color_sprites.items.len };
            const text = row[p.at..next.at];
            const advance = try label.render_on_baseline(b, x, baseline, text, style);
            if (wide) center_wide(b, from_sprites, x, char_w * 2, advance);
        }
        p = next;
    }
    return p;
}

// Where a row `room` points wide stops being drawn: an unwrapped line can be a megabyte long, and
// shaping it whole every frame is slow. Eight columns past the edge, for a glyph that leans back
// over it or a ligature that starts before it. A font that failed to load has no `char_w`.
fn last_col(room: f32, char_w: f32) usize {
    const cols = room / char_w;
    if (!(cols > 0)) return 8; // no room, or not a number
    return @as(usize, @intFromFloat(@min(cols, 1e6))) + 8;
}

// Moves a wide character just drawn at `x` to the middle of the `room` its columns have. By its
// advance, which keeps a bracket or a full stop at its side of it; an emoji by its picture, which
// can be much narrower than its advance. Whole pixels, so it stays as sharp as it was.
fn center_wide(b: *RenderBuilder, from: [2]usize, x: f32, room: f32, advance: f32) void {
    std.debug.assert(from[0] <= b.sprites.items.len);
    std.debug.assert(b.scale_factor > 0);
    const letters = b.sprites.items[from[0]..];
    const pictures = b.color_sprites.items[from[1]..];
    var left = x;
    var right = x + advance;
    if (pictures.len > 0) {
        const last = pictures[pictures.len - 1];
        left = pictures[0].position[0];
        right = last.position[0] + last.size[0];
    }
    const off_center = (x + room - right) - (left - x);
    const shift = @round(off_center / 2 * b.scale_factor) / b.scale_factor;
    if (shift <= 0) return;
    for (letters) |*s| s.position[0] += shift;
    for (pictures) |*s| s.position[0] += shift;
}

// One visual row's glyphs: fast path (no spans) or coloured segments via the
// shared forward span cursor; clips the row's sprites to the text band.
fn draw_row_glyphs(
    b: *RenderBuilder,
    st: *TextAreaState,
    opts: TextAreaOptions,
    row_x: f32,
    ls: usize,
    le: usize,
    yy: f32,
    base_style: label.Style,
    span_i: *usize,
    band: [4]f32,
) RenderError!void {
    const spans = opts.spans;
    const t0 = b.sprites.items.len;
    const color0 = b.color_sprites.items.len;
    const row = st.buf.bytes[ls..le];
    const last = last_col(band[0] + band[2] - row_x, st.char_w);
    const plain = columns.plain_len(row[0..@min(row.len, last + 4)]);
    const baseline = yy + st.ascent;
    const cell_w = st.char_w;
    if (spans.len == 0) {
        const start: columns.Place = .{};
        const len = row.len;
        _ = try draw_text(b, cell_w, row, plain, start, len, row_x, last, baseline, base_style);
    } else {
        var p: columns.Place = .{};
        while (p.at < row.len) {
            const cursor = ls + p.at;
            while (span_i.* < spans.len and spans[span_i.*].end <= cursor) span_i.* += 1;
            const in_span = span_i.* < spans.len and spans[span_i.*].start <= cursor;
            const seg_end = if (in_span)
                @min(le, @as(usize, spans[span_i.*].end))
            else if (span_i.* < spans.len)
                @min(le, @as(usize, spans[span_i.*].start))
            else
                le;
            const sty = if (in_span) mono_style(
                opts.font_family,
                opts.font_size,
                spans[span_i.*].color,
                spans[span_i.*].weight,
            ) else base_style;
            const to = seg_end - ls;
            p = try draw_text(b, cell_w, row, plain, p, to, row_x, last, baseline, sty);
        }
    }
    inline for (.{ b.sprites.items[t0..], b.color_sprites.items[color0..] }) |run| {
        for (run) |*sp| sp.clip_bounds = tr.clip_intersect(sp.clip_bounds, band);
    }
}

// The options with `spans` filled from span_fn for the rows about to be drawn, when it is set.
fn with_window_spans(
    st: *const TextAreaState,
    opts: TextAreaOptions,
    first_row: usize,
    last_row: usize,
) TextAreaOptions {
    const f = opts.span_fn orelse return opts;
    if (last_row <= first_row) return opts;
    const from: usize = vis_start(st, first_row);
    const to = @max(from, vis_line_end(st, last_row - 1));
    var o = opts;
    o.spans = f(opts.ctx, st.buf.slice(), from, to);
    std.debug.assert(o.spans.len == 0 or o.spans[0].start >= from);
    std.debug.assert(o.spans.len == 0 or o.spans[o.spans.len - 1].end <= to);
    return o;
}

fn draw_rows(
    b: *RenderBuilder,
    st: *TextAreaState,
    opts: TextAreaOptions,
    g: Geom,
    first_row: usize,
    last_row: usize,
    band: [4]f32,
) RenderError!void {
    const theme = opts.theme;
    const spans = opts.spans;
    // Forward span cursor: spans are sorted, so each is touched once across all
    // visible rows -> O(rows + spans), never O(rows * spans).
    var span_i: usize = 0;
    if (spans.len > 0 and st.vis_count > 0) {
        const start_off = vis_start(st, first_row);
        while (span_i < spans.len and spans[span_i].end <= start_off) span_i += 1;
    }
    const base_style = mono_style(opts.font_family, opts.font_size, theme.foreground, .normal);
    // Selection band colour: no Theme token, so blend background<-ring with a
    // forced alpha (dimmer when unfocused).
    const sel = sel_range(st);
    const srow = if (sel) |s| vis_row_of_offset(st, s.a) else 0;
    const erow = if (sel) |s| vis_row_of_offset(st, s.b) else 0;
    var sel_color = tr.mix(theme.background, theme.ring, SEL_MIX);
    sel_color.a = if (st.focused) SEL_ALPHA else SEL_ALPHA_INACTIVE;

    var r = first_row;
    while (r < last_row) : (r += 1) {
        const ls: usize = vis_start(st, r);
        const le = vis_line_end(st, r);
        const yy = g.text_y + @as(f32, @floatFromInt(r)) * g.line_h - st.scroll_y;
        const row_x = g.text_x + @as(f32, @floatFromInt(row_indent_cols(st, r))) * st.char_w;

        // Selection band before glyphs (quads honour submission order, then all
        // glyphs flush on top) so the band sits behind the row's text.
        if (sel) |s| if (r >= srow and r <= erow) {
            const seg_a: usize = if (r == srow) s.a else ls;
            const seg_b: usize = if (r == erow) s.b else le;
            const col_a = vis_col_of(st, r, seg_a);
            const col_b = vis_col_of(st, r, seg_b);
            const bx = row_x + @as(f32, @floatFromInt(col_a)) * st.char_w;
            var bw = @as(f32, @floatFromInt(col_b - col_a)) * st.char_w;
            // Only a hard newline at the row's end draws the swallow-stub; a soft
            // wrap keeps no '\n', so its fully-selected row stops at the text.
            if (r < erow and le < st.buf.len and st.buf.bytes[le] == '\n') {
                bw += st.char_w * NL_STUB;
            }
            // Sliver for a selected empty interior row only; a zero-width band on
            // the last row (selection ended on a soft-wrap boundary) draws nothing.
            if (bw <= 0 and r < erow) bw = st.char_w * NL_STUB;
            var band_q = Quad.init(bx, yy, bw, g.line_h);
            _ = band_q.set_background(sel_color)
                .set_clip_bounds(tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band));
            try b.append_quad(band_q);
        };

        try draw_row_glyphs(b, st, opts, row_x, ls, le, yy, base_style, &span_i, band);

        // A collapsed region shows a muted ellipsis and closer right after its header (the
        // ellipsis stands in for the hidden body, the closer makes the bracket read whole).
        if (st.folding_on) {
            const logical = row_of_offset(st, ls);
            if (line_is_collapsed(st, logical) and le == line_end(st, logical)) {
                const mcol = vis_col_of(st, r, le);
                const mx = row_x + @as(f32, @floatFromInt(mcol)) * st.char_w;
                const msty = mono_style(opts.font_family, opts.font_size, theme.muted_foreground, .normal);
                var mbuf: [5]u8 = undefined;
                const marker = std.fmt.bufPrint(&mbuf, "\u{2026}{c}", .{fold_cchar_at(st, logical)}) catch "\u{2026}";
                const m0 = b.sprites.items.len;
                _ = try label.render(b, mx, yy, marker, msty);
                for (b.sprites.items[m0..]) |*sp| sp.clip_bounds = tr.clip_intersect(sp.clip_bounds, band);
            }
        }
    }
}

fn caret_point(st: *const TextAreaState, g: Geom) [2]f32 {
    const row = vis_row_of_offset(st, st.caret);
    const col = vis_col_of(st, row, st.caret) + row_indent_cols(st, row);
    return .{
        g.text_x + @as(f32, @floatFromInt(col)) * st.char_w,
        g.text_y + @as(f32, @floatFromInt(row)) * g.line_h - st.scroll_y,
    };
}

// The text an input method is composing, underlined at the caret, with the rest of the row
// moved over. `rows` is where the rows' glyphs start in the two sprite lists. Returns how far
// right of the caret's own place the composed text ends.
fn draw_preedit(
    b: *RenderBuilder,
    st: *const TextAreaState,
    opts: TextAreaOptions,
    g: Geom,
    band: [4]f32,
    rows: [2]usize,
) RenderError!f32 {
    if (!takes_text(st, opts)) return 0;
    const text = custom_shell.ime_preedit(@intFromPtr(st));
    if (text.len == 0) return 0;
    const style = mono_style(opts.font_family, opts.font_size, opts.theme.foreground, .normal);
    const cx, const cy = caret_point(st, g);
    const w = @as(f32, @floatFromInt(columns.width(text))) * st.char_w;
    const x = preedit_x(cx, w, band);
    part_row(b.sprites.items[rows[0]..], .{ cy, cy + g.line_h }, cx, x, w);
    part_row(b.color_sprites.items[rows[1]..], .{ cy, cy + g.line_h }, cx, x, w);
    const from = .{ b.sprites.items.len, b.color_sprites.items.len };
    const last = last_col(band[0] + band[2] - x, st.char_w);
    const baseline = cy + st.ascent;
    _ = try draw_text(b, st.char_w, text, 0, .{}, text.len, x, last, baseline, style);
    const drawn = .{ b.sprites.items[from[0]..], b.color_sprites.items[from[1]..] };
    inline for (drawn) |run| for (run) |*s| {
        s.clip_bounds = tr.clip_intersect(s.clip_bounds, band);
    };
    var line = Quad.init(x, cy + g.line_h - 1, w, 1);
    _ = line.set_background(opts.theme.foreground).set_clip_bounds(band);
    try b.append_quad(line);
    return x + w - cx;
}

// Composed text starts at the caret, or further left when it would run out of the band.
fn preedit_x(caret_x: f32, w: f32, band: [4]f32) f32 {
    std.debug.assert(w >= 0);
    return @max(band[0], @min(caret_x, band[0] + band[2] - w - CARET_W));
}

// Makes room for composed text `w` wide at `x` in one row (`row`: its top and bottom): glyphs
// after the caret move past it, and glyphs it covers are hidden, as a quad can't cover glyphs.
fn part_row(run: anytype, row: [2]f32, caret_x: f32, x: f32, w: f32) void {
    std.debug.assert(row[0] < row[1]);
    std.debug.assert(w >= 0);
    for (run) |*s| {
        const mid_x = s.position[0] + s.size[0] / 2;
        const mid_y = s.position[1] + s.size[1] / 2;
        if (mid_y < row[0] or mid_y >= row[1]) continue;
        if (mid_x >= caret_x) {
            s.position[0] += x + w - caret_x;
        } else if (mid_x >= x) {
            s.clip_bounds = .{ 0, 0, 0, 0 };
        }
    }
}

test "composed text moves the rest of its row over and leaves the other rows" {
    const Sprite = @import("../primitives.zig").MonochromeSprite;
    const glyph = struct {
        fn at(x: f32, y: f32) Sprite {
            return Sprite.init(x, y, 8, 12, 0, 0, 0, 0, Rgba.from_u8(0, 0, 0, 255));
        }
    }.at;
    var run = [_]Sprite{ glyph(10, 22), glyph(20, 22), glyph(30, 22), glyph(20, 42) };
    const shown = run[0].clip_bounds;
    part_row(&run, .{ 20, 40 }, 20, 20, 35); // the caret is before the second glyph
    try std.testing.expectEqual(@as(f32, 10), run[0].position[0]);
    try std.testing.expectEqual(@as(f32, 55), run[1].position[0]);
    try std.testing.expectEqual(@as(f32, 65), run[2].position[0]);
    try std.testing.expectEqual(@as(f32, 20), run[3].position[0]);
    for (run) |s| try std.testing.expectEqual(shown, s.clip_bounds);
}

test "composed text at the end of a full row covers what is before it" {
    const Sprite = @import("../primitives.zig").MonochromeSprite;
    const band: [4]f32 = .{ 10, 0, 100, 40 };
    try std.testing.expectEqual(@as(f32, 50), preedit_x(50, 30, band));
    const x = preedit_x(100, 30, band);
    try std.testing.expectEqual(110 - 30 - CARET_W, x);
    try std.testing.expectEqual(@as(f32, 10), preedit_x(100, 300, band));
    const black = Rgba.from_u8(0, 0, 0, 255);
    var run = [_]Sprite{
        Sprite.init(50, 2, 8, 12, 0, 0, 0, 0, black),
        Sprite.init(90, 2, 8, 12, 0, 0, 0, 0, black),
    };
    const shown = run[0].clip_bounds;
    part_row(&run, .{ 0, 20 }, 100, x, 30);
    try std.testing.expectEqual(shown, run[0].clip_bounds);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, run[1].clip_bounds);
}

// A thin bar at the active end (st.caret), shown while focused (incl. during a
// selection, where it marks the moving end), blinking ~2x/s.
fn draw_caret(
    b: *RenderBuilder,
    st: *TextAreaState,
    opts: TextAreaOptions,
    g: Geom,
    band: [4]f32,
    composed_w: f32,
) RenderError!void {
    if (!(st.focused and caret_visible(st, st.now_cached))) return;
    if (!custom_shell.shows_caret(opts.paint.handle)) return;
    const cx, const cy = caret_point(st, g);
    if (cy + g.line_h > g.text_y and cy < g.text_y + g.view_h) {
        var caret = Quad.init(cx + composed_w, cy, CARET_W, g.line_h);
        _ = caret.set_background(opts.theme.foreground)
            .set_clip_bounds(tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band));
        try b.append_quad(caret);
    }
}

// Left gutter: a muted column with each logical line's number, right-aligned at its first
// visual row (wrapped continuation rows stay blank); the caret's line reads brighter.
fn draw_gutter(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, first_row: usize, last_row: usize) RenderError!void {
    const theme = opts.theme;
    // The gutter band stops a pad short of the text, leaving a gap so code doesn't hug the edge.
    const edge = g.text_x - opts.pad;
    var col = Quad.init(g.x, g.y, edge - g.x, g.h);
    _ = col.set_background(tr.mix(theme.background, theme.muted, 0.35))
        .set_clip_bounds(.{ g.x, g.y + 1, edge - g.x, g.h - 2 });
    try b.append_quad(col);

    const caret_line = row_of_offset(st, st.caret);
    const num_style = mono_style(opts.font_family, opts.font_size, theme.muted_foreground, .normal);
    const cur_style = mono_style(opts.font_family, opts.font_size, theme.foreground, .normal);
    const band: [4]f32 = .{ g.x, g.y + 1, edge - g.x, g.h - 2 };

    var r = first_row;
    while (r < last_row) : (r += 1) {
        const off = vis_start(st, r);
        const logical = row_of_offset(st, off);
        if (line_start(st, logical) != off) continue; // a soft-wrap continuation row has no number
        const yy = g.text_y + @as(f32, @floatFromInt(r)) * g.line_h - st.scroll_y;
        var nbuf: [12]u8 = undefined;
        const s = std.fmt.bufPrint(&nbuf, "{d}", .{logical + 1}) catch continue;
        const sty = if (logical == caret_line and st.focused) cur_style else num_style;
        const nw = @as(f32, @floatFromInt(s.len)) * st.char_w;
        const t0 = b.sprites.items.len;
        _ = try label.render(b, g.num_right_x - nw, yy, s, sty);
        for (b.sprites.items[t0..]) |*sp| sp.clip_bounds = tr.clip_intersect(sp.clip_bounds, band);
        // Fold chevron: right for a collapsed region, down for an expanded one.
        if (g.fold_w > 0 and fold_end_at(st, logical) != null) {
            const chev: icon.Icon = if (line_is_collapsed(st, logical)) .chevron_right else .chevron_down;
            const c0 = b.sprites.items.len;
            _ = try icon.render_icon_centered_xy(b, g.fold_x, yy, g.fold_w, g.line_h, chev, .{
                .point_size = opts.font_size - 2,
                .color = theme.muted_foreground,
            });
            for (b.sprites.items[c0..]) |*sp| sp.clip_bounds = tr.clip_intersect(sp.clip_bounds, band);
        }
    }
}

// Search-match highlight: a coloured band behind each match range (across its visual rows);
// the active match reads warmer. Behind the text, like the selection band.
fn draw_match_bands(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, first_row: usize, last_row: usize, band: [4]f32) RenderError!void {
    if (opts.match_ranges.len == 0) return;
    const c_match = Rgba.from_u8(250, 204, 21, 90);
    const c_active = Rgba.from_u8(251, 146, 60, 150);
    const clip = tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band);
    for (opts.match_ranges, 0..) |m, i| {
        const start: usize = m[0];
        const end: usize = m[1];
        if (end <= start or start > st.buf.len) continue;
        const fill = if (@as(i32, @intCast(i)) == opts.active_match) c_active else c_match;
        var r = vis_row_of_offset(st, start);
        const end_row = vis_row_of_offset(st, end - 1);
        while (r <= end_row) : (r += 1) {
            if (r < first_row or r >= last_row) continue;
            const rs = vis_start(st, r);
            const re = vis_line_end(st, r);
            const sa = @max(start, rs);
            const sb = @min(end, re);
            if (sb <= sa) continue;
            const col_a = vis_col_of(st, r, sa);
            const col_b = vis_col_of(st, r, sb);
            const bx = g.text_x + @as(f32, @floatFromInt(col_a + row_indent_cols(st, r))) * st.char_w;
            const bw = @as(f32, @floatFromInt(col_b - col_a)) * st.char_w;
            const yy = g.text_y + @as(f32, @floatFromInt(r)) * g.line_h - st.scroll_y;
            var q = Quad.init(bx, yy, bw, g.line_h);
            _ = q.set_background(fill).set_clip_bounds(clip);
            try b.append_quad(q);
        }
    }
}

// The buffer byte offset under a pointer at (px, py), or null when it isn't over a text row.
fn offset_at_point(st: *const TextAreaState, g: Geom, px: f32, py: f32) ?usize {
    if (st.char_w <= 0 or g.line_h <= 0) return null;
    const rel_y = py - g.text_y + st.scroll_y;
    if (rel_y < 0) return null;
    const row: usize = @intFromFloat(rel_y / g.line_h);
    if (row >= st.vis_count) return null;
    const rel_x = px - g.text_x - @as(f32, @floatFromInt(row_indent_cols(st, row))) * st.char_w;
    return caret_place_at(st, row, rel_x);
}

// A subtle band over the token the pointer is on (hover_span_fn), so a read-only viewer's click
// targets read as interactive. Drawn behind the glyphs.
fn draw_hover_band(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, band: [4]f32) RenderError!void {
    const span_fn = opts.hover_span_fn orelse return;
    if (st.dragging) return;
    const p = opts.paint;
    const text_w = g.w - (g.text_x - g.x) - opts.pad;
    if (!p.is_hovered(g.text_x, g.text_y, text_w, g.view_h)) return;
    const off = offset_at_point(st, g, p.mouse_x, p.mouse_y) orelse return;
    const span = span_fn(opts.ctx, off) orelse return;
    const start: usize = span[0];
    const end: usize = span[1];
    if (end <= start or start > st.buf.len) return;
    const fill = tr.mix(opts.theme.background, opts.theme.primary, 0.16);
    const clip = tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band);
    var r = vis_row_of_offset(st, start);
    const end_row = vis_row_of_offset(st, end - 1);
    while (r <= end_row and r < st.vis_count) : (r += 1) {
        const rs = vis_start(st, r);
        const re = vis_line_end(st, r);
        const sa = @max(start, rs);
        const sb = @min(end, re);
        if (sb <= sa) continue;
        const col_a = vis_col_of(st, r, sa);
        const col_b = vis_col_of(st, r, sb);
        const bx = g.text_x + @as(f32, @floatFromInt(col_a + row_indent_cols(st, r))) * st.char_w;
        const bw = @as(f32, @floatFromInt(col_b - col_a)) * st.char_w;
        const yy = g.text_y + @as(f32, @floatFromInt(r)) * g.line_h - st.scroll_y;
        var q = Quad.init(bx, yy, bw, g.line_h);
        _ = q.set_background(fill).set_corner_radius(3).set_clip_bounds(clip);
        try b.append_quad(q);
    }
}

// A red wavy underline under each error byte-range (syntax errors), across its visual rows.
fn draw_error_squiggles(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, first_row: usize, last_row: usize, band: [4]f32) RenderError!void {
    if (opts.error_ranges.len == 0) return;
    const red = Rgba.from_u8(244, 71, 71, 255);
    const clip = tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band);
    for (opts.error_ranges) |m| {
        const start: usize = m[0];
        const end: usize = m[1];
        if (end <= start or start > st.buf.len) continue;
        var r = vis_row_of_offset(st, start);
        const end_row = vis_row_of_offset(st, end - 1);
        while (r <= end_row) : (r += 1) {
            if (r < first_row or r >= last_row) continue;
            const rs = vis_start(st, r);
            const re = vis_line_end(st, r);
            const sa = @max(start, rs);
            const sb = @min(end, re);
            if (sb <= sa) continue;
            const ind = @as(f32, @floatFromInt(row_indent_cols(st, r))) * st.char_w;
            const x0 = g.text_x + ind + @as(f32, @floatFromInt(vis_col_of(st, r, sa))) * st.char_w;
            const x1 = g.text_x + ind + @as(f32, @floatFromInt(vis_col_of(st, r, sb))) * st.char_w;
            const yb = g.text_y + @as(f32, @floatFromInt(r)) * g.line_h - st.scroll_y + g.line_h - 2;
            try draw_wave(b, x0, x1, yb, red, clip);
        }
    }
}

// A triangle-wave squiggle from x0..x1 at baseline yb, as a row of small overlapping dots.
fn draw_wave(b: *RenderBuilder, x0: f32, x1: f32, yb: f32, col: Rgba, clip: [4]f32) RenderError!void {
    const amp: f32 = 1.7;
    const period: f32 = 4.0;
    const dot: f32 = 1.5;
    var x = x0;
    while (x < x1) : (x += 1.0) {
        const t = @mod(x - x0, period) / period;
        const v = 1.0 - @abs(2.0 * t - 1.0); // 0 at the period ends, 1 at its middle
        var q = Quad.init(x, yb - amp * v, dot, dot);
        _ = q.set_background(col).set_clip_bounds(clip);
        try b.append_quad(q);
    }
}

// When the pointer rests on an error range, a small panel near it spells out the message (VS Code
// style). Drawn last so it overlays the glyphs; flips above the row when there's no room below.
fn draw_error_tooltip(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, band: [4]f32) RenderError!void {
    if (opts.error_ranges.len == 0 or opts.error_messages.len == 0) return;
    if (st.dragging) return;
    const p = opts.paint;
    const text_w = g.w - (g.text_x - g.x) - opts.pad;
    if (!p.is_hovered(g.text_x, g.text_y, text_w, g.view_h)) return;
    const off = offset_at_point(st, g, p.mouse_x, p.mouse_y) orelse return;
    // Which error range is the pointer inside? Its parallel message is the detail.
    var msg: []const u8 = "";
    var hit_row: usize = 0;
    for (opts.error_ranges, 0..) |m, i| {
        if (off >= m[0] and off < m[1] and i < opts.error_messages.len and opts.error_messages[i].len > 0) {
            msg = opts.error_messages[i];
            hit_row = vis_row_of_offset(st, m[0]);
            break;
        }
    }
    if (msg.len == 0) return;

    const theme = opts.theme;
    const sty = label.Style{ .font_size = theme.font_size - 2, .weight = .medium, .color = theme.popover_foreground };
    const m = label.measure(b, msg, sty);
    const pad_x: f32 = 9;
    const accent_w: f32 = 3; // a thin red rail so the panel reads as an error, not a plain popover
    const w = m.width + pad_x * 2 + accent_w;
    const hh: f32 = 24;

    const row_top = g.text_y + @as(f32, @floatFromInt(hit_row)) * g.line_h - st.scroll_y;
    const gap: f32 = 4;
    var by = row_top + g.line_h + gap; // below the offending line by default
    if (by + hh > band[1] + band[3]) by = row_top - hh - gap; // no room below -> flip above
    // Follow the pointer horizontally, clamped inside the text band.
    const bx = std.math.clamp(p.mouse_x, band[0], @max(band[0], band[0] + band[2] - w));

    const clip: [4]f32 = .{ -1e9, -1e9, 2e9, 2e9 };
    var panel = Quad.init(bx, by, w, hh);
    _ = panel.set_background(theme.popover).set_corner_radius(5)
        .set_border_color(theme.border).set_border_width(1).set_clip_bounds(clip);
    try b.append_quad(panel);
    var rail = Quad.init(bx, by, accent_w, hh);
    _ = rail.set_background(Rgba.from_u8(244, 71, 71, 255)).set_clip_bounds(clip);
    try b.append_quad(rail);
    _ = try label.render(b, bx + accent_w + pad_x, label.centered_top(by, hh, m), msg, sty);
}

// A faint band across the caret's visual row (behind the glyphs), only while focused.
fn draw_current_line(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, band: [4]f32) RenderError!void {
    if (!st.focused) return;
    const row = vis_row_of_offset(st, st.caret);
    const yy = g.text_y + @as(f32, @floatFromInt(row)) * g.line_h - st.scroll_y;
    if (yy + g.line_h <= g.text_y or yy >= g.text_y + g.view_h) return;
    const bw = g.w - (g.text_x - g.x) - opts.pad;
    var q = Quad.init(g.text_x, yy, @max(@as(f32, 0), bw), g.line_h);
    _ = q.set_background(tr.mix(opts.theme.background, opts.theme.muted, 0.4))
        .set_clip_bounds(tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band));
    try b.append_quad(q);
}

const BRACKETS = [_][2]u8{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' } };

// Forward from an opener at `from` to its matching closer (nesting-aware); null if unbalanced.
fn scan_close(buf: []const u8, from: usize, open_c: u8, close_c: u8) ?usize {
    var depth: i32 = 1;
    var i = from + 1;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == open_c) depth += 1 else if (buf[i] == close_c) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

// Backward from a closer at `from` to its matching opener (nesting-aware); null if unbalanced.
fn scan_open(buf: []const u8, from: usize, open_c: u8, close_c: u8) ?usize {
    var depth: i32 = 1;
    var i = from;
    while (i > 0) {
        i -= 1;
        if (buf[i] == close_c) depth += 1 else if (buf[i] == open_c) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

// The bracket pair to highlight: the bracket just left of the caret (or under it)
// and its partner. String-content brackets are not excluded (naive nesting) - a fine
// trade for a read aid. Returns the two byte offsets, lower first.
fn match_bracket(st: *TextAreaState) ?[2]usize {
    const buf = st.buf.slice();
    var pos: [2]usize = undefined;
    var np: usize = 0;
    if (st.caret > 0) {
        pos[np] = st.caret - 1;
        np += 1;
    }
    if (st.caret < buf.len) {
        pos[np] = st.caret;
        np += 1;
    }
    for (pos[0..np]) |p| {
        const c = buf[p];
        for (BRACKETS) |pr| {
            if (c == pr[0]) {
                if (scan_close(buf, p, pr[0], pr[1])) |m| return .{ p, m };
            } else if (c == pr[1]) {
                if (scan_open(buf, p, pr[0], pr[1])) |m| return .{ m, p };
            }
        }
    }
    return null;
}

// A thin outline box around each bracket of the caret's matched pair (focused only).
fn draw_bracket_match(b: *RenderBuilder, st: *TextAreaState, opts: TextAreaOptions, g: Geom, band: [4]f32) RenderError!void {
    if (!st.focused) return;
    const pair = match_bracket(st) orelse return;
    const clip = tr.clip_intersect(.{ -1e9, -1e9, 2e9, 2e9 }, band);
    for (pair) |off| {
        const row = vis_row_of_offset(st, off);
        const col = vis_col_of(st, row, off);
        const bx = g.text_x + @as(f32, @floatFromInt(col)) * st.char_w;
        const yy = g.text_y + @as(f32, @floatFromInt(row)) * g.line_h - st.scroll_y;
        if (yy + g.line_h <= g.text_y or yy >= g.text_y + g.view_h) continue;
        var q = Quad.init(bx, yy, st.char_w, g.line_h);
        _ = q.set_background(tr.mix(opts.theme.background, opts.theme.muted, 0.7))
            .set_border_color(opts.theme.ring)
            .set_border_width(1)
            .set_clip_bounds(clip);
        try b.append_quad(q);
    }
}

// Geometry prologue: bring the line + visual indexes current, ensure char_w
// (caret nav is column-sized, so it must exist first), and return the Geom.
fn prepare(
    b: *RenderBuilder,
    st: *TextAreaState,
    opts: TextAreaOptions,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
) Geom {
    if (st.buf.edit_seq != st.index_seq) rebuild_line_index(st);
    measure_char_w(b, st, opts);
    const line_h = opts.font_size * opts.line_spacing;
    std.debug.assert(line_h > 0); // row math divides by it (cull, click->row)
    const pad = opts.pad;
    // Line-number gutter: pad + widest number + a pad-sized gap to the gutter edge + another pad
    // of breathing room before the text (so the code never hugs the gutter band).
    const digits: usize = if (opts.line_numbers) @max(2, digit_count(st.line_count)) else 0;
    const num_w = @as(f32, @floatFromInt(digits)) * st.char_w;
    // A fold-chevron column sits between the numbers and the text when folding is on.
    const fold_w: f32 = if (opts.folding and opts.line_numbers) 12 else 0;
    const gutter_w: f32 = if (opts.line_numbers) num_w + pad * 2 + (if (fold_w > 0) fold_w + pad else 0) else 0;
    const text_w = @max(@as(f32, 0), w - pad * 2 - gutter_w);
    // Visual index = logical lines wrapped to the columns that fit; 0 disables wrap.
    const cols_max: usize = if (opts.wrap and st.char_w > 0)
        @max(1, @as(usize, @intFromFloat(text_w / st.char_w)))
    else
        0;
    st.wrap_indent = opts.wrap_indent; // read by the wrap rebuild + the per-row draw/hit offset
    if (st.buf.edit_seq != st.vis_seq or cols_max != st.vis_cols or st.wrap_indent != st.vis_wrap_indent or
        (opts.folding and st.collapse_seq != st.vis_collapse_seq)) rebuild_vis_index(st, cols_max, opts.folding);
    return .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .text_x = x + pad + gutter_w,
        .text_y = y + pad,
        .line_h = line_h,
        .view_h = @max(@as(f32, 0), h - pad * 2), // tiny h must not cast negative
        .gutter_w = gutter_w,
        .num_right_x = x + pad + num_w,
        .fold_x = x + pad + num_w + pad, // chevron column starts a pad past the numbers
        .fold_w = fold_w,
    };
}

// Body hitbox: on_point maps a click to the caret + captures the drag for
// selection; on_drag_end releases it. ctx is the state; the thunks read geometry.
fn add_body_hitbox(st: *TextAreaState, opts: TextAreaOptions, g: Geom) RenderError!void {
    try opts.paint.add_hitbox(.{
        .x = g.x,
        .y = g.y,
        .w = g.w,
        .h = g.h,
        .on_point = click_thunk,
        .on_drag_end = drag_end_thunk,
        // A finger drag scrolls the text; a tap places the caret (or picks) on its release, and
        // a held press takes a word and drags the selection from it.
        .hold_to_drag = has_touch,
        .on_long_press = if (has_touch) hold_thunk else null,
        .ctx = st,
    });
}

// An owned-model multi-line text area: zigui shapes every glyph (no native
// NSTextView). Caller owns the state + buffer; pass spans to colour runs (a
// syntax highlighter) or none for a plain area. Drains the per-frame key queue
// only when focused.
pub fn render(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    opts: TextAreaOptions,
) RenderError!SizeF {
    std.debug.assert(w > 0);
    // Too short to lay out even the padding (a caller clipped/collapsed the box below the text area):
    // draw nothing and report the box size, rather than underflowing the interior height below.
    if (h < opts.pad * 2) return SizeF.init(w, h);
    std.debug.assert(opts.state.buf.bytes.len <= std.math.maxInt(u32)); // line/undo offsets are u32
    const st = opts.state;
    const theme = opts.theme;
    const p = opts.paint;
    st.now_cached = p.now_s; // mouse thunks run between frames; they read this
    st.on_focus = opts.on_focus; // stash so the click handler (ctx = state) reaches the caller
    st.focus_ctx = opts.ctx;
    st.on_pick = opts.on_pick;
    st.pick_ctx = opts.ctx;
    st.folding_on = opts.folding;
    st.paint = p;
    st.strings_on = opts.code_edits;

    snap_caret(st);
    const g = prepare(b, st, opts, x, y, w, h);

    // Register as the focus owner so a press outside the editor drops focus (and Esc
    // can blur it). Re-armed every focused frame; the paint context resets it per frame.
    if (st.focused) {
        p.text_focus_ctx = st;
        p.text_focus_blur = blur_thunk;
        if (opts.code_edits) p.code_focus = true;
        if (comptime is_web) keep_comment_chords(opts);
    }

    const caret_before = st.caret;
    // Stay focused (caret/selection persist) but stop draining keys while a modal
    // owns the keyboard, else its arrows would also walk this editor's caret.
    const changed = take_typed(st, opts);
    if (changed) if (opts.on_change) |cb| cb(opts.ctx);
    apply_scroll(st, opts, g, changed or st.caret != caret_before);

    // Box: bg, plus a border (ring when focused) unless the caller wants a bare
    // fill: a code pane embedded in a panel draws no box of its own.
    var box = Quad.init(x, y, w, h);
    _ = box.set_background(theme.background);
    if (opts.bordered) {
        const border = if (st.focused) theme.ring else theme.border;
        _ = box.set_corner_radius(theme.radius - 2)
            .set_border_color(border)
            .set_border_width(if (st.focused) 2 else 1);
    }
    try b.append_quad(box);

    const band: [4]f32 = .{ g.text_x, y + 1, w - opts.pad * 2 - g.gutter_w, h - 2 };
    // Viewport cull: only shape the rows on screen.
    const first_row: usize = @intFromFloat(st.scroll_y / g.line_h);
    const rows_in_view: usize = @as(usize, @intFromFloat(@ceil(g.view_h / g.line_h))) + 1;
    const last_row = @min(st.vis_count, first_row + rows_in_view);

    try draw_current_line(b, st, opts, g, band); // behind the text (quads honour order)
    try draw_hover_band(b, st, opts, g, band);
    if (opts.code_edits) try draw_bracket_match(b, st, opts, g, band);
    try draw_match_bands(b, st, opts, g, first_row, last_row, band);
    if (opts.line_numbers) try draw_gutter(b, st, opts, g, first_row, last_row);
    const drawn = with_window_spans(st, opts, first_row, last_row);
    const row_glyphs = .{ b.sprites.items.len, b.color_sprites.items.len };
    try draw_rows(b, st, drawn, g, first_row, last_row, band);
    const composed_w = try draw_preedit(b, st, opts, g, band, row_glyphs);
    try draw_error_squiggles(b, st, opts, g, first_row, last_row, band);
    try draw_caret(b, st, opts, g, band, composed_w);
    try draw_error_tooltip(b, st, opts, g, band); // last: overlays the glyphs
    const hit0 = p.hitboxes.items.len;
    try add_body_hitbox(st, opts, g);
    // A press on the coasting text stops it and does nothing else (no caret, no pick).
    if (coasts and st.coast.active) {
        p.note_coast(.{ g.x, g.y, g.w, g.h }, @intFromPtr(st), hit0);
    }

    // A held edge-drag autoscrolls, so it needs every vsync. A focused caret only
    // changes at its blink edges: schedule a single wakeup at the next one instead of
    // animating every frame (so a focused-but-idle editor renders ~2 times/s, not 125).
    if (st.dragging) {
        p.animating = true;
    } else if (st.focused and !p.occluded() and custom_shell.shows_caret(p.handle)) {
        p.request_redraw_after(next_blink_edge_s(st, p.now_s));
    }

    // Caret rect (same geometry as draw_caret, but every focused frame, not gated on the blink):
    // an overlay anchor via caret_out (zeroed when unfocused so a stale popup can hide), and on a
    // touch screen the spot the soft keyboard must not cover.
    const caret_rect: [4]f32 = if (st.focused) blk: {
        const cx, const cy = caret_point(st, g);
        break :blk .{ cx, cy, CARET_W, g.line_h };
    } else .{ 0, 0, 0, 0 };
    if (opts.caret_out) |co| co.* = caret_rect;
    if (takes_text(st, opts)) {
        const id = @intFromPtr(st);
        custom_shell.set_ime_spot(.{ .id = id, .rect = caret_rect, .insert = insert_thunk });
    }
    if (st.focused and !opts.read_only) custom_shell.place_text_caret(caret_rect);
    if (has_touch and st.focused and !opts.read_only) {
        p.show_text_delta(caret_rect[0], caret_rect[1], caret_rect[2], caret_rect[3]);
    }

    st.last_text_x = g.text_x;
    st.last_text_y = g.text_y;
    st.last_line_h = g.line_h;
    st.last_view_h = g.view_h;
    st.last_fold_x = g.fold_x;
    st.last_fold_w = g.fold_w;
    return SizeF.init(w, h);
}

fn rand_text(rng: std.Random, buf: []u8) []const u8 {
    const m = rng.uintLessThan(usize, buf.len) + 1;
    for (buf[0..m]) |*b| {
        b.* = if (rng.uintLessThan(u8, 4) == 0) '\n' else 'a' + rng.uintLessThan(u8, 26);
    }
    return buf[0..m];
}

test "a double press in a code editor takes a whole string value" {
    const text = "{\n  \"coreRefId\": \"ab-12.x/y z\",\n  \"n\": 42\n}";
    const lo = 2;
    const hi = std.mem.indexOfScalarPos(u8, text, lo, '\n').?;
    const value = std.mem.indexOf(u8, text, "ab-12").?;
    const want = text[value .. value + "ab-12.x/y z".len];
    // Anywhere in the value, on either of its quotes, and past its punctuation.
    for ([_]usize{ value, value + 3, value + 9, value - 1, value + want.len }) |at| {
        const s = press_span(text, lo, hi, at, 2, true);
        try std.testing.expectEqualStrings(want, text[s[0]..s[1]]);
    }
    const key = std.mem.indexOf(u8, text, "coreRefId").?;
    const k = press_span(text, lo, hi, key + 4, 2, true);
    try std.testing.expectEqualStrings("coreRefId", text[k[0]..k[1]]);
    // Off the strings: the word, then one char.
    const n = std.mem.indexOf(u8, text, "42").?;
    const nl = std.mem.lastIndexOfScalar(u8, text, '\n').?;
    const w = press_span(text, std.mem.indexOf(u8, text, "  \"n\"").?, nl, n + 1, 2, true);
    try std.testing.expectEqualStrings("42", text[w[0]..w[1]]);
    const colon = std.mem.indexOfScalarPos(u8, text, key, ':').?;
    const c = press_span(text, lo, hi, colon, 2, true);
    try std.testing.expectEqualStrings(":", text[c[0]..c[1]]);
}

test "a double press keeps to words without strings, and three take the line" {
    const text = "say \"hello world\" now\nnext";
    const hi = std.mem.indexOfScalar(u8, text, '\n').?;
    const at = std.mem.indexOf(u8, text, "world").?;
    const plain = press_span(text, 0, hi, at + 2, 2, false);
    try std.testing.expectEqualStrings("world", text[plain[0]..plain[1]]);
    const code = press_span(text, 0, hi, at + 2, 2, true);
    try std.testing.expectEqualStrings("hello world", text[code[0]..code[1]]);
    const line = press_span(text, 0, hi, at, 3, true);
    try std.testing.expectEqualStrings("say \"hello world\" now\n", text[line[0]..line[1]]);
    const last = press_span(text, hi + 1, text.len, text.len, 3, false);
    try std.testing.expectEqualStrings("next", text[last[0]..last[1]]);
}

test "a string's escaped quotes, empty strings and an open string" {
    const esc = "\"a \\\"b\\\" c\", \"\"";
    const s = press_span(esc, 0, esc.len, 4, 2, true);
    try std.testing.expectEqualStrings("a \\\"b\\\" c", esc[s[0]..s[1]]);
    const empty_at = std.mem.lastIndexOfScalar(u8, esc, '"').?;
    const e = press_span(esc, 0, esc.len, empty_at, 2, true);
    try std.testing.expectEqual(e[0], e[1]);
    const open = "x: \"half done";
    const o = press_span(open, 0, open.len, 6, 2, true);
    try std.testing.expectEqualStrings("half done", open[o[0]..o[1]]);
    const utf = "caf\xc3\xa9 ok";
    const u = press_span(utf, 0, utf.len, 1, 2, false);
    try std.testing.expectEqualStrings("caf\xc3\xa9", utf[u[0]..u[1]]);
}

// The incrementally maintained line index must equal a from-scratch rebuild after
// every edit. Drives thousands of random splices (insert / delete / replace,
// newlines included) through edit_replace and asserts line_starts matches
// rebuild_line_index byte-for-byte - the equivalence proof for the incremental
// update_line_index hot path.
test "incremental line index equals full rebuild over random edits" {
    var backing: [4096]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    var prng = std.Random.DefaultPrng.init(0x9E3779B97F4A7C15);
    const rng = prng.random();
    var snap: [backing.len + 1]u32 = undefined; // a line per byte at most
    var tbuf: [6]u8 = undefined;

    var iter: usize = 0;
    while (iter < 30000) : (iter += 1) {
        const len = st.buf.len;
        const a = rng.uintLessThan(usize, len + 1);
        switch (rng.uintLessThan(u8, 3)) {
            0 => _ = edit_replace(&st, a, a, rand_text(rng, &tbuf), false), // insert
            1 => if (len > 0) {
                // delete
                _ = edit_replace(&st, a, a + rng.uintLessThan(usize, len - a + 1), "", false);
            },
            else => if (len > 0) {
                // replace
                _ = edit_replace(
                    &st,
                    a,
                    a + rng.uintLessThan(usize, len - a + 1),
                    rand_text(rng, &tbuf),
                    false,
                );
            },
        }
        const inc_count = st.line_count;
        @memcpy(snap[0..inc_count], st.line_starts[0..inc_count]);
        rebuild_line_index(&st);
        try std.testing.expectEqual(inc_count, st.line_count);
        try std.testing.expectEqualSlices(
            u32,
            snap[0..inc_count],
            st.line_starts[0..st.line_count],
        );
    }
}

// A table that can't grow (the allocator fails) leaves the index short of the text: it covers
// the lines the table holds, edits near the top stay correct against a full rebuild, and the
// last covered row stops at its own line rather than running over the rest.
test "a line table that can't grow covers a prefix and stays correct under edits" {
    var backing: [8192]u8 = undefined;
    for (&backing, 0..) |*c, i| c.* = if (i % 2 == 0) '\n' else 'a';
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = 400 },
        .alloc = failing.allocator(),
    };
    defer st.deinit();
    rebuild_line_index(&st); // the first table fits 201 lines; later growth fails
    try std.testing.expectEqual(@as(usize, 201), st.line_count);
    st.buf.len = backing.len; // the text grows past the table without an edit (a reseed)
    st.buf.edit_seq += 1;
    rebuild_line_index(&st);
    try std.testing.expect(st.index_short);
    try std.testing.expectEqual(st.line_starts.len, st.line_count);
    const last = st.line_count - 1;
    // The last covered line is "a", not the rest of the text.
    try std.testing.expectEqual(line_start(&st, last) + 1, line_end(&st, last));

    var prng = std.Random.DefaultPrng.init(0xC0FFEEC0FFEE);
    const rng = prng.random();
    var snap: [8192]u32 = undefined;
    var iter: usize = 0;
    while (iter < 3000) : (iter += 1) {
        const len = st.buf.len;
        const a = rng.uintLessThan(usize, @min(len, 200) + 1);
        if (rng.uintLessThan(u8, 2) == 0 and len + 3 <= backing.len) {
            _ = edit_replace(&st, a, a, "\nq\n", false);
        } else {
            const b = a + rng.uintLessThan(usize, @min(len - a, 8) + 1);
            _ = edit_replace(&st, a, b, "", false);
        }
        const inc_count = st.line_count;
        @memcpy(snap[0..inc_count], st.line_starts[0..inc_count]);
        rebuild_line_index(&st);
        try std.testing.expectEqual(inc_count, st.line_count);
        const full = st.line_starts[0..st.line_count];
        try std.testing.expectEqualSlices(u32, snap[0..inc_count], full);
    }
}

// Each reader keeps its own seq: an edit's lowest changed offset is there for all of them, an
// unchanged buffer says so, and a seq the ring no longer covers (or from before a reset) is null.
test "changed_since gives the lowest offset changed since a seq, or null when unknown" {
    var bytes: [256]u8 = undefined;
    var st: TextAreaState = .{ .buf = .{ .bytes = &bytes, .len = 0 } };
    _ = st.buf.insert_bytes(0, "hello world");
    const s0 = st.buf.edit_seq;
    try std.testing.expectEqual(@as(?usize, std.math.maxInt(usize)), st.buf.changed_since(s0));
    _ = st.buf.insert_bytes(10, "!");
    try std.testing.expectEqual(@as(?usize, 10), st.buf.changed_since(s0));
    const s1 = st.buf.edit_seq;
    st.buf.delete_range(3, 5);
    try std.testing.expectEqual(@as(?usize, 3), st.buf.changed_since(s0)); // both readers see it
    try std.testing.expectEqual(@as(?usize, 3), st.buf.changed_since(s1));
    const s2 = st.buf.edit_seq;
    _ = st.buf.insert_bytes(st.buf.len, "?"); // a later edit further on doesn't hide the lower one
    try std.testing.expectEqual(@as(?usize, 3), st.buf.changed_since(s0));
    try std.testing.expectEqual(@as(?usize, st.buf.len - 1), st.buf.changed_since(s2));
    for (0..EDIT_RING) |_| _ = st.buf.insert_bytes(st.buf.len, "x");
    try std.testing.expectEqual(@as(?usize, null), st.buf.changed_since(s0)); // past the ring
    const before = st.buf.edit_seq;
    st.reset(.{ .bytes = &bytes, .len = 4 });
    try std.testing.expect(st.buf.edit_seq > before); // never a seq the old text had
    try std.testing.expectEqual(@as(?usize, null), st.buf.changed_since(before));
    try std.testing.expectEqual(@as(?usize, null), st.buf.changed_since(before + 99)); // ahead
    st.deinit();
}

// span_fn is asked for exactly the bytes of the rows about to be drawn, and its spans replace
// `spans` for that frame; without it the options pass through untouched.
var window_seen: [2]usize = .{ 0, 0 };
fn record_window(ctx: ?*anyopaque, text: []const u8, from: usize, to: usize) []const TextSpan {
    _ = ctx;
    std.debug.assert(to <= text.len);
    window_seen = .{ from, to };
    const one = struct {
        const red: Rgba = .{ .r = 1, .g = 0, .b = 0, .a = 1 };
        var spans = [_]TextSpan{.{ .start = 0, .end = 0, .color = red }};
    };
    one.spans[0].start = @intCast(from);
    one.spans[0].end = @intCast(from + 1);
    return &one.spans;
}

test "span_fn gets the byte window of the rows in view" {
    var text = "line0\nline1\nline2\nline3\nline4".*;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, false);
    var pc: custom_paint.PaintContext = undefined; // with_window_spans never touches it
    const theme = Theme.default_dark();
    const base: TextAreaOptions = .{ .state = &st, .theme = &theme, .paint = &pc };
    try std.testing.expectEqual(@as(usize, 0), with_window_spans(&st, base, 1, 3).spans.len);
    var o = base;
    o.span_fn = record_window;
    const got = with_window_spans(&st, o, 1, 3); // rows 1 and 2: "line1\nline2"
    try std.testing.expectEqual([2]usize{ 6, 17 }, window_seen);
    try std.testing.expectEqual(@as(u32, 6), got.spans[0].start);
}

test "the exposed rows are the view's and a view's worth each side, never more than the cap" {
    var text: [5999]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 2 == 1) '\n' else 'a';
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    try std.testing.expectEqual(Rows{ .first = 0, .end = 0 }, exposed_rows(&st)); // not drawn
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, false);
    try std.testing.expectEqual(@as(usize, 3000), st.vis_count);
    st.last_line_h = 20;
    st.last_view_h = 200; // ten rows
    st.last_text_y = 50;
    try std.testing.expectEqual(Rows{ .first = 0, .end = 20 }, exposed_rows(&st));
    st.scroll_y = 1000; // row 50 on top
    try std.testing.expectEqual(Rows{ .first = 40, .end = 70 }, exposed_rows(&st));
    try std.testing.expectEqualStrings("a", row_text(&st, 40));
    try std.testing.expectEqual(@as(f32, 50), row_y(&st, 50));
    try std.testing.expectEqual(@as(f32, 3000 * 20 - 200), scroll_max(&st));
    st.scroll_y = scroll_max(&st);
    try std.testing.expectEqual(Rows{ .first = 2980, .end = 3000 }, exposed_rows(&st));
    st.last_view_h = 20 * 2000; // a view taller than the cap allows rows for
    st.scroll_y = 0;
    const capped = exposed_rows(&st);
    try std.testing.expectEqual(EXPOSED_ROWS_MAX, capped.end - capped.first);
    st.buf.edit_seq += 1; // the text changed and no render has indexed it yet
    try std.testing.expectEqual(Rows{ .first = 0, .end = 0 }, exposed_rows(&st));
}

// A leaf standing where a read-only text would be, for what its rows give a screen reader.
const RowsLeaf = struct {
    st: *TextAreaState,
    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        _ = ctx;
        return SizeF.init(300, 100);
    }
    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        _ = b;
        _ = ctx;
        _ = r;
    }
    fn emit(ctx: *anyopaque, r: BoundsF, sink: *semantics.Sink) void {
        const self: *RowsLeaf = @ptrCast(@alignCast(ctx));
        emit_rows(self.st, r, sink);
    }
    fn nop(ctx: ?*anyopaque) void {
        _ = ctx;
    }
    // The text, then a button built after it.
    fn page(self: *RowsLeaf, arena: std.mem.Allocator) *node_mod.Node {
        const leaf = node_mod.leaf(arena, measure, draw, self);
        const body = node_mod.with_semantics(arena, leaf, &.{ .role = .scroll_area, .emit = emit });
        const send = node_mod.row(arena, .{ .on_click = nop, .click_ctx = self }, &.{
            node_mod.text(arena, "Send", .{}),
        });
        return node_mod.col(arena, .{}, &.{ body, send });
    }
};
const node_mod = @import("../node.zig");

fn indexed(st: *TextAreaState, view_h: f32) void {
    rebuild_line_index(st);
    rebuild_vis_index(st, 0, false);
    st.last_line_h = 20;
    st.last_view_h = view_h;
}

test "long rows stop at their share of the string budget, and what follows keeps its name" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var text: [200 * 391 - 1]u8 = @splat('b');
    for (1..200) |i| text[i * 391 - 1] = '\n';
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    indexed(&st, 600); // thirty rows in view, sixty wanted with the row after each side
    const rows = exposed_rows(&st);
    try std.testing.expectEqual(@as(usize, EXPOSED_BYTES_MAX / 390), rows.end - rows.first);
    var t = @import("../testing.zig").Layout.init(std.testing.allocator, 300, 400);
    defer t.deinit();
    t.begin(null);
    var leaf: RowsLeaf = .{ .st = &st };
    try t.layout(leaf.page(t.fc.arena));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 1 + EXPOSED_BYTES_MAX / 390 + 1), s.count);
    const last = s.elements[s.count - 1];
    try std.testing.expect(last.role == .button);
    try std.testing.expectEqualStrings("Send", s.string(last.label));
    try std.testing.expectEqual(@as(usize, 390), s.string(s.elements[1].label).len);
}

test "a row longer than a label is read in pieces cut between characters, a blank row is none" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var text: [1000 + 1 + 1 + 2 + 1 + 1]u8 = undefined;
    for (0..500) |i| text[2 * i ..][0..2].* = "\xc3\xa9".*; // U+00E9, two bytes
    text[1000..].* = "\n\n  \nb".*;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    indexed(&st, 200);
    try std.testing.expectEqual(@as(usize, 4), st.vis_count);
    var t = @import("../testing.zig").Layout.init(std.testing.allocator, 300, 400);
    defer t.deinit();
    t.begin(null);
    var leaf: RowsLeaf = .{ .st = &st };
    try t.layout(leaf.page(t.fc.arena));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 1 + 3 + 1 + 1), s.count); // area, pieces, "b", Send
    var joined: usize = 0;
    for (s.elements[1..4]) |e| {
        const piece = s.string(e.label);
        try std.testing.expect(piece.len <= CHUNK_MAX and piece.len % 2 == 0);
        try std.testing.expectEqualStrings(text[joined..][0..piece.len], piece);
        joined += piece.len;
    }
    try std.testing.expectEqual(@as(usize, 1000), joined);
    try std.testing.expectEqualStrings("b", s.string(s.elements[4].label));
    try std.testing.expect(s.elements[1].id != s.elements[2].id);
}

// reset() reuses the tables for the next text and starts everything else over: no leak (the
// testing allocator checks), no stale fold left collapsed, and the index rebuilds for the new text.
test "reset keeps the tables for the new text and clears the rest" {
    var big: [600]u8 = undefined;
    for (&big, 0..) |*c, i| c.* = if (i % 3 == 2) '\n' else '{';
    var st: TextAreaState = .{
        .buf = .{ .bytes = &big, .len = big.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    const table = st.line_starts;
    st.collapsed.resize(st.alloc, INDEX_MIN_CAP * 4, false) catch unreachable;
    st.collapsed.set(3);
    st.caret = 7;
    var small = "a\nb".*;
    st.reset(.{ .bytes = &small, .len = small.len });
    try std.testing.expectEqual(table.ptr, st.line_starts.ptr); // the same memory, not a new table
    try std.testing.expectEqual(@as(usize, 0), st.caret);
    try std.testing.expectEqual(@as(usize, 0), st.collapsed.count());
    rebuild_line_index(&st);
    try std.testing.expectEqual(@as(usize, 2), st.line_count);
}

// Rebuilding the folds of unchanged text touches no memory: the table only grows while regions
// are appended and is trimmed once after, so typing doesn't shrink and regrow it each keystroke.
test "rebuilding the same folds again allocates nothing" {
    var text: [3000]u8 = undefined;
    for (0..1000) |i| @memcpy(text[i * 3 ..][0..3], "{\n}");
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = counting.allocator(),
    };
    defer st.deinit();
    rebuild_line_index(&st);
    rebuild_folds(&st);
    try std.testing.expectEqual(@as(usize, 1000), st.fold_n);
    const before = counting.alloc_index + counting.resize_index;
    st.buf.edit_seq += 1; // as after an edit that left the brackets where they were
    rebuild_folds(&st);
    try std.testing.expectEqual(before, counting.alloc_index + counting.resize_index);
}

// A row table that can't grow (wrapping makes more rows than it holds) leaves its last row
// at its own line's end, not running over the rest of the text.
test "a row table that can't grow stops its last row at that row's line" {
    var text: [400]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 40 == 39) '\n' else 'x';
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{
        .fail_index = 2,
        .resize_fail_index = 0,
    });
    var st: TextAreaState = .{
        .buf = .{ .bytes = &text, .len = text.len },
        .alloc = failing.allocator(),
    };
    defer st.deinit();
    rebuild_line_index(&st); // allocation 0
    rebuild_vis_index(&st, 0, false); // allocation 1: a row per line, 64 rows
    rebuild_vis_index(&st, 2, false); // 20 rows a line: past 64 the table can't grow
    try std.testing.expect(st.vis_short);
    const last = st.vis_count - 1;
    const line = row_of_offset(&st, vis_start(&st, last));
    try std.testing.expect(vis_line_end(&st, last) <= line_end(&st, line));
}

// A delete that leaves far fewer lines than the table holds moves the tail down before anything
// gives memory back, so the lines after the edit keep their offsets.
test "deleting most lines keeps the tail of the index" {
    var backing: [2000]u8 = undefined;
    for (&backing, 0..) |*c, i| c.* = if (i % 2 == 0) '\n' else 'a';
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = backing.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    _ = edit_replace(&st, 0, backing.len - 20, "", false); // 1001 lines down to 11
    var snap: [16]u32 = undefined;
    const n = st.line_count;
    @memcpy(snap[0..n], st.line_starts[0..n]);
    rebuild_line_index(&st);
    try std.testing.expectEqualSlices(u32, snap[0..n], st.line_starts[0..st.line_count]);
}

test "with no table at all the index is one line from offset 0 and the rows still build" {
    var backing = "{\n  \"a\": [\n    1\n  ]\n}".*;
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var st: TextAreaState = .{
        .buf = .{ .bytes = &backing, .len = backing.len },
        .alloc = failing.allocator(),
    };
    defer st.deinit();
    rebuild_line_index(&st);
    try std.testing.expectEqual(@as(usize, 1), st.line_count);
    try std.testing.expect(st.index_short);
    try std.testing.expectEqual(@as(usize, 1), line_end(&st, 0)); // the first line, "{"
    rebuild_vis_index(&st, 0, true);
    rebuild_vis_index(&st, 3, true);
    try std.testing.expectEqual(@as(usize, 1), st.vis_count);
    try std.testing.expectEqual(@as(u32, 0), vis_start(&st, 0));
    try std.testing.expectEqual(@as(usize, 0), st.fold_n);
    toggle_fold(&st, 0); // nothing to fold, nothing to grow: no crash
}

// The tables fit the text: a body far past 4096 lines, 8192 rows and 512 folds
// is indexed whole, a fold past line 4096 collapses, and a much shorter text gives memory back.
test "tables grow to a large body, fold anywhere in it and shrink when it gets small" {
    const items = 3000;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "[\n");
    const ta = std.testing.allocator;
    for (0..items) |i| try body.print(ta, "  {{\n    \"id\": {d}\n  }},\n", .{i});
    try body.appendSlice(std.testing.allocator, "  0\n]");
    var st: TextAreaState = .{
        .buf = .{ .bytes = body.items, .len = body.items.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    try std.testing.expectEqual(@as(usize, items * 3 + 3), st.line_count);
    try std.testing.expect(!st.index_short);
    try std.testing.expect(st.line_starts.len < st.line_count * 2); // sized to fit, not a maximum
    rebuild_vis_index(&st, 4, true); // wrapping to 4 columns makes well over 8192 rows
    try std.testing.expect(st.vis_count > 8192);
    try std.testing.expectEqual(@as(usize, items + 1), st.fold_n); // each item and the array
    const deep: usize = 1 + 3 * 2000; // item 2000's "{" line, past line 4096
    try std.testing.expectEqual(@as(?u32, @intCast(deep + 2)), fold_end_at(&st, deep));
    try std.testing.expectEqual(@as(u8, '}'), fold_cchar_at(&st, deep));
    toggle_fold(&st, deep);
    try std.testing.expect(line_is_collapsed(&st, deep));
    rebuild_vis_index(&st, 0, true);
    try std.testing.expectEqual(st.line_count - 2, st.vis_count); // two body lines hidden

    st.buf.len = 4; // "[\n  " : a far shorter text
    st.buf.edit_seq += 1;
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, true);
    try std.testing.expectEqual(@as(usize, 2), st.line_count);
    try std.testing.expect(st.line_starts.len <= INDEX_MIN_CAP);
    try std.testing.expect(st.vis_starts.len <= INDEX_MIN_CAP);
    try std.testing.expect(st.folds.len <= INDEX_MIN_CAP);
    try std.testing.expect(st.collapsed.bit_length <= INDEX_MIN_CAP);
}

test "going to a match inside folded blocks opens every one of them and shows its row" {
    const text = "{\n  \"a\": {\n    \"needle\": 1\n  },\n  \"b\": 2\n}";
    var st: TextAreaState = .{
        .buf = .{ .bytes = @constCast(text), .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, true);
    try std.testing.expectEqual(@as(usize, 2), st.fold_n); // the object and "a"'s block
    toggle_fold(&st, 1); // "a": { ... } shut
    toggle_fold(&st, 0); // the whole object shut around it
    rebuild_vis_index(&st, 0, true);
    try std.testing.expectEqual(@as(usize, 1), st.vis_count);
    const at = std.mem.indexOf(u8, text, "needle").?;
    st.goto(at);
    try std.testing.expect(!line_is_collapsed(&st, 0));
    try std.testing.expect(!line_is_collapsed(&st, 1));
    rebuild_vis_index(&st, 0, true);
    try std.testing.expectEqual(st.line_count, st.vis_count); // nothing hidden now
    // The caret's row is its own line, on screen.
    const row = vis_row_of_offset(&st, st.caret);
    try std.testing.expectEqual(@as(usize, 2), row_of_offset(&st, vis_start(&st, row)));
    try std.testing.expect(st.scroll_to_caret);
}

test "a fold whose header holds the offset, or that holds it not, stays as it is" {
    const text = "{\n  1\n}\n{\n  2\n}";
    var st: TextAreaState = .{
        .buf = .{ .bytes = @constCast(text), .len = text.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, true);
    toggle_fold(&st, 0);
    toggle_fold(&st, 3);
    st.goto(0); // the first header
    try std.testing.expect(line_is_collapsed(&st, 0));
    st.goto(std.mem.indexOf(u8, text, "2").?); // inside the second block only
    try std.testing.expect(line_is_collapsed(&st, 0));
    try std.testing.expect(!line_is_collapsed(&st, 3));
}

test "a pick takes the char under the pointer, even on the right half of a one-digit value" {
    const text = "{\n  \"n\": 1,\n  \"s\": \"ab\"\n}";
    var st: TextAreaState = .{
        .buf = .{ .bytes = @constCast(text), .len = text.len },
        .alloc = std.testing.allocator,
        .char_w = 10,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, true);
    const one = std.mem.indexOfScalar(u8, text, '1').?;
    const col: f32 = @floatFromInt(one - line_start(&st, 1));
    try std.testing.expectEqual(one, char_under(&st, 1, col * 10 + 2));
    try std.testing.expectEqual(one, char_under(&st, 1, col * 10 + 8)); // the right half
    try std.testing.expectEqual(one + 1, char_under(&st, 1, col * 10 + 12)); // the comma
    // Past the end of a row: its last char, not the next row's first.
    try std.testing.expectEqual(one + 1, char_under(&st, 1, 500));
}

// 100 rows of 10 points, 10 of them in view, coasting down from the start.
const CoastCase = struct {
    bytes: [256]u8 = @splat('\n'),
    paint: custom_paint.PaintContext = undefined,
    st: TextAreaState = undefined,

    fn start(self: *CoastCase) void {
        self.st = .{
            .buf = .{ .bytes = &self.bytes, .len = 99 },
            .alloc = std.testing.allocator,
            .coast = fling.start(0, 3000, 1),
        };
        rebuild_line_index(&self.st);
        rebuild_vis_index(&self.st, 0, true);
        self.paint.wheel_dy = 0;
        self.paint.scrolls_as_ios = false;
        self.paint.kbd_top_y = 1e9;
        self.paint.kbd_riders_last = 0;
        self.paint.mouse_inside = false;
        self.paint.touch_seq = 1;
        self.paint.caught = 0;
        self.paint.now_s = 1;
    }

    fn caret_shows_after_frame(self: *CoastCase, caret_moved: bool) bool {
        const st = &self.st;
        self.paint.now_s += 1.0 / 60.0;
        const g: Geom = .{
            .x = 0,
            .y = 0,
            .w = 100,
            .h = 100,
            .text_x = 0,
            .text_y = 0,
            .line_h = 10,
            .view_h = 100,
        };
        const opts: TextAreaOptions = .{
            .state = st,
            .paint = &self.paint,
            .theme = undefined,
        };
        if (st.buf.edit_seq != st.index_seq) rebuild_line_index(st);
        rebuild_vis_index(st, 0, true);
        apply_scroll(st, opts, g, caret_moved);
        const top = @as(f32, @floatFromInt(vis_row_of_offset(st, st.caret))) * g.line_h;
        return top >= st.scroll_y and top + g.line_h <= st.scroll_y + g.view_h;
    }
};

test "a key that moves the caret ends the coast, and the caret's row stays in view" {
    var c: CoastCase = .{};
    c.start();
    defer c.st.deinit();
    for (0..12) |_| _ = c.caret_shows_after_frame(false);
    try std.testing.expect(c.st.scroll_y > 100);
    try std.testing.expect(apply_key(&c.st, .{ .code = .char, .ch = 'a' }, false, false, .{}));
    try std.testing.expect(c.caret_shows_after_frame(true));
    try std.testing.expect(!c.st.coast.active);
    const held = c.st.scroll_y;
    for (0..5) |_| try std.testing.expect(c.caret_shows_after_frame(false));
    try std.testing.expectEqual(held, c.st.scroll_y);
}

test "a finger drags the text with it, and the text coasts on the same way" {
    const was_finger = custom_shell.finger_in_test;
    custom_shell.finger_in_test = true;
    defer custom_shell.finger_in_test = was_finger;
    var c: CoastCase = .{};
    c.start();
    defer c.st.deinit();
    c.paint.block_hover = false;
    c.paint.mouse_inside = true;
    c.paint.mouse_x = 50;
    c.paint.mouse_y = 50;
    c.paint.over = .{};
    c.paint.last_over = .{};
    c.paint.touch_owner = 0;
    c.paint.release_seq = 0;
    for (0..3) |_| {
        c.paint.wheel_dy = -20;
        _ = c.caret_shows_after_frame(false);
    }
    try std.testing.expectEqual(@as(f32, 60), c.st.scroll_y);
    try std.testing.expect(!c.st.coast.active);
    try std.testing.expectEqual(@intFromPtr(&c.st), c.paint.touch_owner);

    c.paint.release_seq = 1;
    c.paint.release_v = .{ 0, -1200 };
    c.paint.last_drawn_s = c.paint.now_s;
    for (0..5) |_| {
        const before = c.st.scroll_y;
        _ = c.caret_shows_after_frame(false);
        try std.testing.expect(c.st.scroll_y > before);
    }

    // The next press on it stops it where it is.
    c.paint.caught = @intFromPtr(&c.st);
    c.paint.touch_seq +%= 1;
    const stopped = c.st.scroll_y;
    for (0..3) |_| _ = c.caret_shows_after_frame(false);
    try std.testing.expectEqual(stopped, c.st.scroll_y);
    try std.testing.expect(!c.st.coast.active);
}

test "going to an offset ends the coast" {
    var c: CoastCase = .{};
    c.start();
    defer c.st.deinit();
    for (0..5) |_| _ = c.caret_shows_after_frame(false);
    c.st.goto(90);
    for (0..5) |_| try std.testing.expect(c.caret_shows_after_frame(false));
    try std.testing.expect(!c.st.coast.active);
}

test "a key in the frame of the release leaves no coast behind" {
    var c: CoastCase = .{};
    c.start();
    defer c.st.deinit();
    c.st.coast = .{};
    c.st.scroll_y = 200;
    c.st.drag_touch = 1;
    c.paint.touch_owner = @intFromPtr(&c.st);
    c.paint.release_seq = 1;
    c.paint.last_drawn_s = 1;
    c.paint.release_v = .{ 0, -3000 };
    try std.testing.expect(c.caret_shows_after_frame(true));
    try std.testing.expect(!c.st.coast.active);
    try std.testing.expectEqual(1, c.st.coast_touch);
    try std.testing.expectEqual(1, c.st.coast.t0); // from the last frame of the drag
}

test "text that grows under a coast leaves it running" {
    var c: CoastCase = .{};
    c.start();
    defer c.st.deinit();
    for (0..12) |_| {
        const before = c.st.scroll_y;
        _ = c.st.buf.insert_bytes(c.st.buf.len, "\n");
        _ = c.caret_shows_after_frame(false);
        try std.testing.expect(c.st.scroll_y > before);
        try std.testing.expect(c.st.coast.active);
    }
}

test "a coast stops for a press after its release, not for the press that set it off" {
    const self: usize = 0x1000;
    // The flick that set this coast off caught the last one: `caught` still names this text.
    try std.testing.expect(!coast_caught(self, 7, self, 7));
    try std.testing.expect(coast_caught(self, 8, self, 7)); // a new press on it
    try std.testing.expect(!coast_caught(0x2000, 8, self, 7)); // a press on something else
    try std.testing.expect(!coast_caught(0, 8, self, 7));
}

const CMD_SLASH: custom_shell.KeyEvent = .{ .code = .char, .ch = '/', .mods = .{ .cmd = true } };
const BLOCK_SLASH: custom_shell.KeyEvent = .{
    .code = .char,
    .ch = '/',
    .mods = if (builtin.os.tag == .windows)
        .{ .cmd = true, .shift = true }
    else
        .{ .cmd = true, .alt = true },
};
const C_STYLE: CommentSyntax = .{ .line = "//", .block_open = "/*", .block_close = "*/" };

// `sel` is {anchor, caret}; equal ends mean a lone caret.
fn comment_case(
    text: []const u8,
    sel: [2]usize,
    ev: custom_shell.KeyEvent,
    want: []const u8,
    want_sel: [2]usize,
) !void {
    var bytes: [256]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, text);
    st.sel_anchor = if (sel[0] == sel[1]) null else sel[0];
    st.caret = sel[1];
    _ = apply_key(&st, ev, false, true, C_STYLE);
    try std.testing.expectEqualStrings(want, st.buf.slice());
    try std.testing.expectEqual(want_sel[1], st.caret);
    const anchor: ?usize = if (want_sel[0] == want_sel[1]) null else want_sel[0];
    try std.testing.expectEqual(anchor, st.sel_anchor);
}

test "cmd+/ comments the touched lines at their shallowest indent, and takes it back off" {
    try comment_case("{\n  \"a\": 1\n}", .{ 6, 6 }, CMD_SLASH, "{\n  // \"a\": 1\n}", .{ 9, 9 });
    try comment_case("{\n  // \"a\": 1\n}", .{ 9, 9 }, CMD_SLASH, "{\n  \"a\": 1\n}", .{ 6, 6 });
    // A blank line in the block is left alone, and the block keeps its shape.
    try comment_case("  a\n\n    b\n", .{ 0, 10 }, CMD_SLASH, "  // a\n\n  //   b\n", .{ 0, 16 });
    try comment_case("  // a\n\n  //   b\n", .{ 0, 16 }, CMD_SLASH, "  a\n\n    b\n", .{ 0, 10 });
    // Mixed: one line not commented yet, so all of them get it.
    try comment_case("// a\nb", .{ 0, 6 }, CMD_SLASH, "// // a\n// b", .{ 0, 12 });
    // A selection ending at the start of a line leaves that line alone.
    try comment_case("a\nb\n", .{ 0, 2 }, CMD_SLASH, "// a\nb\n", .{ 0, 5 });
    // A lone caret where the marker goes stays with its text.
    try comment_case("  abc", .{ 2, 2 }, CMD_SLASH, "  // abc", .{ 5, 5 });
    // CRLF: a blank line is blank, so it neither gets a marker nor blocks the way back.
    try comment_case("  a\r\n\r\n  b", .{ 0, 10 }, CMD_SLASH, "  // a\r\n\r\n  // b", .{ 0, 16 });
    try comment_case("  // a\r\n\r\n  // b", .{ 0, 16 }, CMD_SLASH, "  a\r\n\r\n  b", .{ 0, 10 });
}

test "cmd+/ without markers, or into a full buffer, changes nothing" {
    var bytes: [12]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, "aa\nbb\ncc");
    try std.testing.expect(!apply_key(&st, CMD_SLASH, false, true, .{}));
    st.sel_anchor = 0;
    st.caret = st.buf.len;
    try std.testing.expect(!apply_key(&st, CMD_SLASH, false, true, C_STYLE));
    try std.testing.expectEqualStrings("aa\nbb\ncc", st.buf.slice());
    st.sel_anchor = 3;
    st.caret = 5;
    try std.testing.expect(!apply_key(&st, BLOCK_SLASH, false, true, C_STYLE));
    try std.testing.expectEqualStrings("aa\nbb\ncc", st.buf.slice());
}

test "the block toggle wraps and unwraps a selection, keeping its direction" {
    try comment_case("x \"a\": 1 y", .{ 2, 8 }, BLOCK_SLASH, "x /* \"a\": 1 */ y", .{ 2, 14 });
    try comment_case("x /* \"a\": 1 */ y", .{ 2, 14 }, BLOCK_SLASH, "x \"a\": 1 y", .{ 2, 8 });
    try comment_case("x abc y", .{ 5, 2 }, BLOCK_SLASH, "x /* abc */ y", .{ 11, 2 });
    try comment_case("ab", .{ 1, 1 }, BLOCK_SLASH, "a/*  */b", .{ 4, 4 });
    // Two blocks are not one: wrapping them is the safe reading.
    const two = "/* a */ b /* c */";
    try comment_case(two, .{ 0, 17 }, BLOCK_SLASH, "/* " ++ two ++ " */", .{ 0, 23 });
}

test "an edit chord with Shift is the app's, but for redo; Caps Lock changes nothing" {
    var bytes: [16]u8 = "one two\x00\x00\x00\x00\x00\x00\x00\x00\x00".*;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 7 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    rebuild_line_index(&st);
    st.sel_anchor = 0;
    st.caret = 3;
    for ("aAcCxXvVyY") |ch| {
        try std.testing.expect(!apply_cmd_char(&st, ch, .{ .cmd = true, .shift = true }, false));
    }
    try std.testing.expectEqualStrings("one two", st.buf.bytes[0..st.buf.len]);
    try std.testing.expectEqual(@as(usize, 3), st.caret);
    _ = apply_cmd_char(&st, 'A', .{ .cmd = true }, false);
    try std.testing.expectEqual(@as(usize, 7), st.caret);
}

test "a comment or indent over many lines is one undo step, and one redo" {
    const undo_key: custom_shell.KeyEvent = .{ .code = .char, .ch = 'z', .mods = .{ .cmd = true } };
    const redo_key: custom_shell.KeyEvent = .{
        .code = .char,
        .ch = 'z',
        .mods = .{ .cmd = true, .shift = true },
    };
    var bytes: [256]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, "a\nb\nc");
    _ = edit_replace(&st, 5, 5, "d", true); // typed before: its own step, which the undo keeps
    st.sel_anchor = 0;
    st.caret = 6;
    _ = apply_key(&st, CMD_SLASH, false, true, C_STYLE);
    try std.testing.expectEqualStrings("// a\n// b\n// cd", st.buf.slice());
    _ = apply_key(&st, undo_key, false, true, C_STYLE);
    try std.testing.expectEqualStrings("a\nb\ncd", st.buf.slice());
    _ = apply_key(&st, redo_key, false, true, C_STYLE);
    try std.testing.expectEqualStrings("// a\n// b\n// cd", st.buf.slice());
    _ = apply_key(&st, undo_key, false, true, C_STYLE);
    _ = apply_key(&st, undo_key, false, true, C_STYLE);
    try std.testing.expectEqualStrings("a\nb\nc", st.buf.slice());
    st.sel_anchor = 0;
    st.caret = 5;
    try std.testing.expect(code_tab(&st, false));
    const indented = INDENT ++ "a\n" ++ INDENT ++ "b\n" ++ INDENT ++ "c";
    try std.testing.expectEqualStrings(indented, st.buf.slice());
    _ = apply_key(&st, undo_key, false, true, C_STYLE);
    try std.testing.expectEqualStrings("a\nb\nc", st.buf.slice());
}

test "shift+tab takes a tab, or spaces, never both" {
    var bytes: [64]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, "\t  x\n\ty");
    st.sel_anchor = 0;
    st.caret = st.buf.len;
    try std.testing.expect(code_tab(&st, true));
    try std.testing.expectEqualStrings("  x\ny", st.buf.slice());
}

test "map_offset over removals, inserts and both" {
    const edits = [_]LineEdit{
        .{ .at = 2, .removed = 3, .added = "" },
        .{ .at = 8, .removed = 0, .added = "// " },
    };
    try std.testing.expectEqual(@as(usize, 1), map_offset(1, &edits, true));
    try std.testing.expectEqual(@as(usize, 2), map_offset(3, &edits, true)); // inside the removal
    try std.testing.expectEqual(@as(usize, 3), map_offset(6, &edits, true));
    try std.testing.expectEqual(@as(usize, 5), map_offset(8, &edits, false)); // a selection edge
    try std.testing.expectEqual(@as(usize, 8), map_offset(8, &edits, true)); // a lone caret
    try std.testing.expectEqual(@as(usize, 9), map_offset(9, &edits, true));
}

test "a toggle over hundreds of lines is still one undo step" {
    const line = "    \"key_name\": \"some value here\",\n";
    const n = 300;
    var bytes: [line.len * n + 3 * n + 64]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    for (0..n) |_| _ = st.buf.insert_bytes(st.buf.len, line);
    const before = try std.testing.allocator.dupe(u8, st.buf.slice());
    defer std.testing.allocator.free(before);
    _ = edit_replace(&st, st.buf.len, st.buf.len, "x", true); // earlier history, kept
    st.sel_anchor = 0;
    st.caret = st.buf.len - 1;
    try std.testing.expect(apply_key(&st, CMD_SLASH, false, true, C_STYLE));
    try std.testing.expect(std.mem.startsWith(u8, st.buf.slice(), "    // \"key_name\""));
    try std.testing.expect(undo(&st));
    try std.testing.expectEqualStrings(before, st.buf.slice()[0 .. st.buf.len - 1]);
    try std.testing.expect(redo(&st));
    try std.testing.expect(undo(&st));
    try std.testing.expect(undo(&st)); // and the typed x before it
    try std.testing.expectEqualStrings(before, st.buf.slice());
}

test "the comment toggles on an empty buffer and at its end" {
    try comment_case("", .{ 0, 0 }, CMD_SLASH, "", .{ 0, 0 });
    try comment_case("ab", .{ 2, 2 }, CMD_SLASH, "// ab", .{ 5, 5 });
    try comment_case("ab\n", .{ 3, 3 }, CMD_SLASH, "ab\n", .{ 3, 3 });
    try comment_case("", .{ 0, 0 }, BLOCK_SLASH, "/*  */", .{ 3, 3 });
}

test "shift+tab on a lone caret keeps it on its text" {
    var bytes: [64]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, "a\n    xy");
    st.caret = 8;
    try std.testing.expect(code_tab(&st, true));
    try std.testing.expectEqualStrings("a\n  xy", st.buf.slice());
    try std.testing.expectEqual(@as(usize, 6), st.caret);
    try std.testing.expect(st.sel_anchor == null);
    st.reset(.{ .bytes = &bytes, .len = 0 });
    _ = st.buf.insert_bytes(0, "\t  x");
    st.caret = 1;
    try std.testing.expect(code_tab(&st, true));
    try std.testing.expectEqualStrings("  x", st.buf.slice());
    try std.testing.expectEqual(@as(usize, 0), st.caret);
}

// Hangul, an emoji, a decomposed accent and a tab in one row. Columns: a 0, Hangul 1, b 3, tab 4,
// emoji 8, the accented e 10, c 11, end 12.
const MIXED = "a\u{d55c}b\t\u{1F600}e\u{301}c";
const MIXED_AT = [_]columns.Place{
    .{ .at = 0, .col = 0 },   .{ .at = 1, .col = 1 },   .{ .at = 4, .col = 3 },
    .{ .at = 5, .col = 4 },   .{ .at = 6, .col = 8 },   .{ .at = 10, .col = 10 },
    .{ .at = 13, .col = 11 }, .{ .at = 14, .col = 12 },
};

fn mixed_area(bytes: []u8) TextAreaState {
    var st: TextAreaState = .{
        .buf = .{ .bytes = bytes, .len = 0 },
        .alloc = std.testing.allocator,
        .char_w = 10,
    };
    _ = st.buf.insert_bytes(0, MIXED);
    rebuild_line_index(&st);
    rebuild_vis_index(&st, 0, false);
    return st;
}

test "the caret, a press and the arrow keys agree on where each character is" {
    var bytes: [64]u8 = undefined;
    var st = mixed_area(&bytes);
    defer st.deinit();
    const g: Geom = .{
        .x = 0,
        .y = 0,
        .w = 400,
        .h = 20,
        .text_x = 0,
        .text_y = 0,
        .line_h = 20,
        .view_h = 20,
    };
    for (MIXED_AT, 0..) |place, i| {
        const x = @as(f32, @floatFromInt(place.col)) * 10;
        try std.testing.expectEqual(place.at, st.caret);
        try std.testing.expectEqual(x, caret_point(&st, g)[0]);
        try std.testing.expectEqual(place.at, offset_at_point(&st, g, x + 1, 5).?);
        if (i + 1 == MIXED_AT.len) break;
        const next = MIXED_AT[i + 1];
        const mid = (x + @as(f32, @floatFromInt(next.col)) * 10) / 2;
        try std.testing.expectEqual(place.at, offset_at_point(&st, g, mid - 1, 5).?);
        try std.testing.expectEqual(next.at, offset_at_point(&st, g, mid + 1, 5).?);
        try std.testing.expectEqual(place.at, char_under(&st, 0, mid + 1));
        _ = apply_key(&st, .{ .code = .right }, false, false, .{});
    }
    for (0..MIXED_AT.len - 1) |i| {
        _ = apply_key(&st, .{ .code = .left }, false, false, .{});
        try std.testing.expectEqual(MIXED_AT[MIXED_AT.len - 2 - i].at, st.caret);
    }
}

test "backspace and delete take an accent and a joined emoji with their character" {
    var bytes: [64]u8 = undefined;
    var st = mixed_area(&bytes);
    defer st.deinit();
    st.caret = 13;
    try std.testing.expect(apply_key(&st, .{ .code = .backspace }, false, false, .{}));
    try std.testing.expectEqualStrings("a\u{d55c}b\t\u{1F600}c", st.buf.slice());
    rebuild_line_index(&st);
    st.caret = 1;
    try std.testing.expect(apply_key(&st, .{ .code = .delete_fwd }, false, false, .{}));
    try std.testing.expectEqualStrings("ab\t\u{1F600}c", st.buf.slice());
    if (!builtin.os.tag.isDarwin()) return;
    st.reset(.{ .bytes = &bytes, .len = 0 });
    _ = st.buf.insert_bytes(0, "x\u{1F468}\u{200D}\u{1F469}\u{1F1EE}\u{1F1E9}");
    rebuild_line_index(&st);
    st.caret = st.buf.len;
    try std.testing.expect(apply_key(&st, .{ .code = .backspace }, false, false, .{}));
    try std.testing.expectEqual(@as(usize, 12), st.buf.len);
    rebuild_line_index(&st);
    try std.testing.expect(apply_key(&st, .{ .code = .backspace }, false, false, .{}));
    try std.testing.expectEqualStrings("x", st.buf.slice());
}

test "a word jump and the caret keep off the inside of a character" {
    try std.testing.expectEqual(@as(usize, 6), next_word("cafe\u{301} x", 0));
    try std.testing.expectEqual(@as(usize, 8), next_word("cafe\u{301} x", 6));
    try std.testing.expectEqual(@as(usize, 2), next_word("  ", 0));
    var bytes: [16]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    _ = st.buf.insert_bytes(0, "y\x93\u{d55c}");
    rebuild_line_index(&st);
    const stops = [_]usize{ 1, 2, 5 };
    for (stops) |stop| {
        _ = apply_key(&st, .{ .code = .right }, false, false, .{});
        snap_caret(&st);
        try std.testing.expectEqual(stop, st.caret);
    }
    st.caret = 4;
    snap_caret(&st);
    try std.testing.expectEqual(@as(usize, 2), st.caret);
}

test "a row wraps where its columns are full, not its characters" {
    var bytes: [64]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    const cases = .{
        .{ "\u{65e5}\u{672c}\u{8a9e}", 5, &[_]u32{ 0, 6 } }, // the third would end in column 6
        .{ "ab \u{65e5}\u{672c}", 6, &[_]u32{ 0, 3 } },
        .{ "abcd", 4, &[_]u32{0} },
        .{ "abcde", 4, &[_]u32{ 0, 4 } },
        .{ "abcde\u{301}f", 5, &[_]u32{ 0, 7 } }, // the accent stays with its letter
        .{ "ab cd ef", 5, &[_]u32{ 0, 3 } },
        .{ "ab cdefg", 5, &[_]u32{ 0, 3 } },
        .{ "a\tb", 4, &[_]u32{ 0, 2 } },
        .{ "\u{1F600}", 1, &[_]u32{0} }, // wider than the row, it still takes one
    };
    inline for (cases) |case| {
        st.reset(.{ .bytes = &bytes, .len = 0 });
        _ = st.buf.insert_bytes(0, case[0]);
        rebuild_line_index(&st);
        rebuild_vis_index(&st, case[1], false);
        try std.testing.expectEqualSlices(u32, case[2], st.vis_starts[0..st.vis_count]);
    }
}

test "rows start at whole characters and keep to their columns, broken bytes too" {
    const parts = [_][]const u8{
        "a", "bc ", "\t", "\xff", "\x93", "\xe4\xb8", "\u{301}", "\u{d55c}", "\u{1F600}", "\u{e9}",
    };
    var bytes: [128]u8 = undefined;
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = 0 },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    var random_state = std.Random.DefaultPrng.init(3);
    const random = random_state.random();
    for (0..2000) |_| {
        st.reset(.{ .bytes = &bytes, .len = 0 });
        for (0..30) |_| {
            _ = st.buf.insert_bytes(st.buf.len, parts[random.uintLessThan(usize, parts.len)]);
        }
        rebuild_line_index(&st);
        const cols = random.intRangeAtMost(usize, 1, 12);
        rebuild_vis_index(&st, cols, false);
        var p: columns.Place = .{};
        for (0..st.vis_count) |row| {
            try std.testing.expectEqual(vis_start(&st, row), p.at);
            const end = vis_line_end(&st, row);
            p.col = 0;
            const first = columns.step(st.buf.slice(), p);
            while (p.at < end) p = columns.step(st.buf.slice(), p);
            try std.testing.expect(p.col <= cols or p.at == first.at);
        }
    }
}

// Draws with the system's own fonts, into lists a test reads.
const TestDraw = struct {
    prims: std.ArrayListUnmanaged(primitives.Primitive) = .empty,
    sprites: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty,
    color_sprites: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty,
    text: text_system.TextSystem,
    color_atlas: text_system.ColorAtlas,
    b: RenderBuilder,

    extern "c" fn MTLCreateSystemDefaultDevice() ?*anyopaque;

    fn init(self: *TestDraw) !void {
        if (!is_mac) return error.SkipZigTest;
        const gpa = std.testing.allocator;
        const device = MTLCreateSystemDefaultDevice() orelse return error.SkipZigTest;
        self.* = .{ .text = .init(gpa, device), .color_atlas = .init(gpa, device), .b = undefined };
        self.b = .{
            .prims = &self.prims,
            .sprites = &self.sprites,
            .color_sprites = &self.color_sprites,
            .color_atlas = &self.color_atlas,
            .text_system = &self.text,
            .allocator = gpa,
            .scale_factor = 2,
        };
    }

    fn deinit(self: *TestDraw) void {
        self.prims.deinit(self.b.allocator);
        self.sprites.deinit(self.b.allocator);
        self.color_sprites.deinit(self.b.allocator);
        self.color_atlas.deinit();
        self.text.deinit();
    }

    // Where the last glyph of `text` is (left, top, width, height) when an ASCII letter comes
    // before it in the same label, the letter's column ending at `x`.
    fn after_letter(self: *TestDraw, x: f32, y: f32, text: []const u8, style: label.Style) ![4]f32 {
        const from = .{ self.sprites.items.len, self.color_sprites.items.len };
        var buf: [32]u8 = undefined;
        const joined = try std.fmt.bufPrint(&buf, "a{s}", .{text});
        const letter_w = label.measure(&self.b, "a", style).width;
        _ = try label.render(&self.b, x - letter_w, y, joined, style);
        defer self.sprites.shrinkRetainingCapacity(from[0]);
        defer self.color_sprites.shrinkRetainingCapacity(from[1]);
        const pictures = self.color_sprites.items;
        if (pictures.len > from[1]) return place_of(pictures[pictures.len - 1]);
        return place_of(self.sprites.items[self.sprites.items.len - 1]);
    }

    fn place_of(s: anytype) [4]f32 {
        return .{ s.position[0], s.position[1], s.size[0], s.size[1] };
    }
};

test "a wide character on its own is on the row's baseline, in the middle of its columns" {
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    for ([_]f32{ 1, 2 }) |scale| for ([_]f32{ 12, 13, 16 }) |size| {
        draw.b.scale_factor = scale;
        const style = mono_style("SF Mono", size, Rgba.from_u8(0, 0, 0, 255), .normal);
        const zero = label.measure(&draw.b, "0", style);
        for ([_][]const u8{ "\u{d55c}", "\u{ae00}", "\u{8a9e}", "\u{1F600}" }) |text| {
            draw.b.clear_frame();
            const y = 20;
            const end = try draw_text(
                &draw.b,
                zero.width,
                text,
                0,
                .{},
                text.len,
                40,
                99,
                y + zero.ascent,
                style,
            );
            try std.testing.expectEqual(@as(usize, 2), end.col);
            const got = if (draw.color_sprites.items.len > 0)
                TestDraw.place_of(draw.color_sprites.items[0])
            else
                TestDraw.place_of(draw.sprites.items[0]);
            const want = try draw.after_letter(40, y, text, style);
            try std.testing.expectApproxEqAbs(want[1] + want[3], got[1] + got[3], 0.01);
            const left = got[0] - 40;
            const right = 40 + zero.width * 2 - got[0] - got[2];
            if (right < 0) continue; // the emoji picture for this size is wider than two columns
            try std.testing.expectApproxEqAbs(left, right, 1);
            const moved = (got[0] - want[0]) * scale;
            if (scale == 2) try std.testing.expectApproxEqAbs(@round(moved), moved, 0.01);
        }
    };
}

test "words read right to left are drawn as one label draws them, and not moved" {
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    const style = mono_style("SF Mono", 13, Rgba.from_u8(0, 0, 0, 255), .normal);
    const zero = label.measure(&draw.b, "0", style);
    const rows = [_][]const u8{
        "\u{5e9}\u{5dc}\u{5d5}\u{5dd}, \u{5e2}\u{5d5}\u{5dc}\u{5dd}",
        "\u{5e9}\u{5dc} 12 \u{5e2}\u{5dd}",
        "\u{645}\u{631}. \u{633}\u{644}",
        "\u{644}\u{627}", // two narrow letters drawn as one, not a wide character
    };
    for (rows) |row| {
        draw.b.clear_frame();
        _ = try draw_text(&draw.b, zero.width, row, 0, .{}, row.len, 40, 99, 30, style);
        const drawn = draw.sprites.items.len;
        _ = try label.render_on_baseline(&draw.b, 40, 30, row, style);
        const sprites = draw.sprites.items;
        try std.testing.expectEqual(drawn * 2, sprites.len);
        for (sprites[0..drawn], sprites[drawn..]) |got, want| {
            try std.testing.expectEqual(want.position, got.position);
        }
    }
}

test "narrow letters go out in one piece only where the font keeps them on the grid" {
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    const style = mono_style("SF Mono", 13, Rgba.from_u8(0, 0, 0, 255), .normal);
    const zero = label.measure(&draw.b, "0", style);
    const cases = .{
        .{ "caf\u{e9} \u{e0} la x", @as(u32, 1) }, // all of it in the mono font
        .{ "x\u{263a}\u{e9}\u{263a}\u{263a}x", @as(u32, 7) }, // its smiley is under a column wide
    };
    inline for (cases) |case| {
        const row = case[0];
        draw.b.clear_frame();
        const lines = draw.text.shape_cache.count();
        _ = try draw_text(&draw.b, zero.width, row, 0, .{}, row.len, 40, 99, 30, style);
        try std.testing.expect(draw.text.shape_cache.count() - lines <= case[1]);
        const last = draw.sprites.items[draw.sprites.items.len - 1].position[0];
        draw.b.clear_frame();
        const x = 40 + @as(f32, @floatFromInt(columns.width(row) - 1)) * zero.width;
        _ = try label.render_on_baseline(&draw.b, x, 30, "x", style);
        try std.testing.expectApproxEqAbs(draw.sprites.items[0].position[0], last, 0.05);
    }
}

test "a long row is shaped only as far as it shows, and what shows stays where it was" {
    try std.testing.expectEqual(@as(usize, 18), last_col(100, 10));
    try std.testing.expectEqual(@as(usize, 8), last_col(-5, 10));
    try std.testing.expectEqual(@as(usize, 8), last_col(0, 0));
    try std.testing.expect(last_col(100, 0) > 1000);
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    const style = mono_style("SF Mono", 13, Rgba.from_u8(0, 0, 0, 255), .normal);
    const zero = label.measure(&draw.b, "0", style);
    const parts = [_][]const u8{
        "plain => text != ",   "caf\u{e9} \u{e0} la ",
        "x\u{263a}y\u{263a} ", "ae\u{301}\u{d55c}o\u{302} ",
    };
    var bytes: [40 * 1024]u8 = undefined;
    for (parts) |part| for (0..part.len) |shift| {
        var len: usize = shift; // moves the edge over every place in the part
        @memset(bytes[0..len], 'z');
        while (len + part.len <= bytes.len) : (len += part.len) {
            @memcpy(bytes[len..][0..part.len], part);
        }
        const row = bytes[0..len];
        const short = row[0..columns.char_start(row, 400)];
        const cell = zero.width;
        const edge = 40 + 60 * cell;
        const last = last_col(edge - 40, cell);
        draw.b.clear_frame();
        const plain = columns.plain_len(row[0 .. last + 4]);
        const cached = draw.text.shape_bytes;
        _ = try draw_text(&draw.b, cell, row, plain, .{}, row.len, 40, last, 30, style);
        try std.testing.expect(draw.text.shape_bytes - cached < 64 * 1024);
        const drawn = draw.sprites.items.len;
        _ = try draw_text(&draw.b, cell, short, 0, .{}, short.len, 40, 9999, 30, style);
        const sprites = draw.sprites.items;
        for (sprites[drawn..], 0..) |want, i| {
            if (want.position[0] >= edge) break;
            try std.testing.expect(i < drawn);
            try std.testing.expectApproxEqAbs(want.position[0], sprites[i].position[0], 0.05);
            try std.testing.expectEqual(want.uv_origin, sprites[i].uv_origin);
        }
    };
}

test "a long unwrapped row is shaped as far as it shows, with and without spans" {
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    var bytes: [40 * 1024]u8 = @splat('x');
    var st: TextAreaState = .{
        .buf = .{ .bytes = &bytes, .len = bytes.len },
        .alloc = std.testing.allocator,
    };
    defer st.deinit();
    const theme = Theme.default_dark();
    var paint: custom_paint.PaintContext = undefined;
    const spans = [_]TextSpan{.{ .start = 5, .end = 30 * 1024, .color = theme.ring }};
    var opts: TextAreaOptions = .{ .state = &st, .theme = &theme, .paint = &paint, .wrap = false };
    const g = prepare(&draw.b, &st, opts, 0, 0, 400, 60);
    for ([_][]const TextSpan{ &.{}, &spans }) |with| {
        opts.spans = with;
        draw.b.clear_frame();
        try draw_rows(&draw.b, &st, opts, g, 0, 1, .{ 0, 0, 400, 60 });
        try std.testing.expect(draw.text.shape_bytes < 64 * 1024);
        const last = draw.sprites.items[draw.sprites.items.len - 1];
        try std.testing.expect(last.position[0] >= 400 and last.position[0] < 500);
    }
    opts.font_family = "Monaco"; // the same size, another width
    _ = prepare(&draw.b, &st, opts, 0, 0, 400, 60);
    const style = mono_style("Monaco", opts.font_size, theme.foreground, .normal);
    try std.testing.expectEqual(label.measure(&draw.b, "0", style).width, st.char_w);
}

test "every character is drawn, selected and composed at its own column" {
    const ime = @import("../ime.zig");
    var draw: TestDraw = undefined;
    try draw.init();
    defer draw.deinit();
    var bytes: [64]u8 = undefined;
    var st = mixed_area(&bytes);
    defer st.deinit();
    const theme = Theme.default_dark();
    var paint: custom_paint.PaintContext = undefined;
    paint.block_keys = false;
    const spans = [_]TextSpan{.{ .start = 4, .end = 11, .color = theme.ring }}; // ends inside the e
    var opts: TextAreaOptions = .{ .state = &st, .theme = &theme, .paint = &paint };
    const g = prepare(&draw.b, &st, opts, 0, 0, 400, 60);
    const band: [4]f32 = .{ 0, 0, 400, 60 };
    st.sel_anchor = 1; // from the Hangul to after the emoji
    st.caret = 10;

    for ([_][]const TextSpan{ &.{}, &spans }) |with| {
        opts.spans = with;
        draw.b.clear_frame();
        try draw_rows(&draw.b, &st, opts, g, 0, 1, band);
        const box = draw.prims.items[0].quad.bounds;
        try std.testing.expectApproxEqAbs(g.text_x + st.char_w, box[0], 0.01);
        try std.testing.expectApproxEqAbs(st.char_w * 9, box[2], 0.01);
        // The same characters one by one, each at its column on the baseline of an ASCII letter.
        const style = mono_style(opts.font_family, opts.font_size, theme.foreground, .normal);
        var letters: usize = 0;
        for (MIXED_AT[0 .. MIXED_AT.len - 1], MIXED_AT[1..]) |from, to| {
            const text = MIXED[from.at..to.at];
            if (text[0] == '\t') continue;
            const x = g.text_x + @as(f32, @floatFromInt(from.col)) * st.char_w;
            const want = try draw.after_letter(x, g.text_y, text, style);
            const emoji = text.len == 4;
            const got = if (emoji)
                TestDraw.place_of(draw.color_sprites.items[0])
            else
                TestDraw.place_of(draw.sprites.items[letters]);
            if (!emoji) letters += 1;
            try std.testing.expectApproxEqAbs(want[1], got[1], 0.01);
            const slack: f32 = if (to.col - from.col == 2) st.char_w else 0.01;
            try std.testing.expect(got[0] >= want[0] - 0.01 and got[0] <= want[0] + slack);
        }
        try std.testing.expectEqual(letters, draw.sprites.items.len);
        try std.testing.expectEqual(@as(usize, 1), draw.color_sprites.items.len);
    }

    st.focused = true;
    ime.publish(.{ .id = @intFromPtr(&st), .rect = .{ 0, 0, 1, 16 } });
    _ = ime.end_frame(1, true);
    defer ime.release(1);
    ime.set_preedit("\u{ac00}\u{b098}");
    draw.b.clear_frame();
    const composed = try draw_preedit(&draw.b, &st, opts, g, band, .{ 0, 0 });
    try std.testing.expectApproxEqAbs(st.char_w * 4, composed, 0.01);
    const s = draw.sprites.items;
    const apart = s[s.len - 1].position[0] - s[0].position[0];
    try std.testing.expectApproxEqAbs(st.char_w * 2, apart, 1);
    const x = g.text_x + 10 * st.char_w;
    const style = mono_style(opts.font_family, opts.font_size, theme.foreground, .normal);
    const want = try draw.after_letter(x, g.text_y, "\u{b098}", style);
    try std.testing.expectApproxEqAbs(want[1], s[s.len - 1].position[1], 0.01);
}
