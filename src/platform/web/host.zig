const semantics = @import("../../semantics.zig");

pub extern "zigui" fn now_ms() f64;

// Calls zigui_frame once, with the screen's next frame after `delay_ms`. A later call
// replaces a delay still running, but not a frame already asked for.
pub extern "zigui" fn schedule_frame(delay_ms: u32) void;

// Pointer and wheel events come only between these two, and stopping resets the cursor.
pub extern "zigui" fn start_input() void;
pub extern "zigui" fn stop_input() void;
pub extern "zigui" fn scrolls_as_ios() bool;
// Whether the app may ask for a height. `set_height` calls `zigui_resize` with what it was given.
pub extern "zigui" fn fits_content() bool;
pub extern "zigui" fn set_height(points: f32) void;
// Has a worker call `zigui_run_job` on this stack. The page calls `zigui_end_job` once the worker
// is gone, unless this returned false: a page may not share its memory, or not have the worker.
pub extern "zigui" fn start_job(index: u32, stack_top: [*]u8) bool;
// `kind` is a CursorKind.
pub extern "zigui" fn set_cursor(kind: u32) void;

// In the order of the browser's keyboards in host.js; `none` puts a soft keyboard away.
pub const EditorMode = enum(u32) { none, text, url, decimal };

// The text the user composes is shown in a line of `height` points at this place.
pub extern "zigui" fn place_editor(
    x: f32,
    y: f32,
    height: f32,
    mode: EditorMode,
    secure: bool,
) void;
// Takes the keyboard unless something else on the page has it.
pub extern "zigui" fn offer_focus() void;

pub const Item = extern struct {
    id: u32,
    // The element that holds it, or 0.
    container: u32,
    identity: u32,
    // Differs when what is read of the element does.
    hash: u32,
    // A semantics.Role.
    role: u32,
    state: ItemState,
    label: [*]const u8,
    label_len: usize,
    value: [*]const u8,
    value_len: usize,
    hint: [*]const u8,
    hint_len: usize,
    rect: [4]f32,
    // The least, the most and the present value.
    range: [3]f32,
    scroll: f32,
    scroll_max: f32,
};
pub const ItemState = packed struct(u32) {
    selected: bool,
    disabled: bool,
    busy: bool,
    focused: bool,
    has_range: bool,
    scrolls: bool,
    across: bool,
    acts: bool,
    checked: semantics.Tristate,
    expanded: semantics.Tristate,
    _pad: u20 = 0,
};
pub const Screen = enum(u32) { same, changed };

// Everything a screen reader can reach, each after what holds it, and then the end. `focus` is
// where a changed screen is read from, or 0.
pub extern "zigui" fn show_element(item: *const Item) void;
pub extern "zigui" fn end_elements(screen: Screen, focus: u32) void;
pub extern "zigui" fn say(text: [*]const u8, text_len: usize, is_urgent: bool) void;

// The clipboard as the app last wrote it or the user last pasted it: a page may not read it at
// other times. Reads whole characters only and returns their length in bytes.
pub extern "zigui" fn read_clipboard(out: [*]u8, len_max: usize) usize;
pub extern "zigui" fn write_clipboard(text: [*]const u8, text_len: usize) void;

// Kinds of instances, each drawn with a pipeline and a buffer of its own.
pub const Batch = enum(u32) {
    quads,
    sprites,
    color_sprites,
    lines,
    areas,
    rings,
    images,
    glasses,
    blurs_across,
    blurs_down,
};
pub const BATCHES = @typeInfo(Batch).@"enum".field_names.len;

// An image is any number from `first_image` on.
pub const Texture = enum(u32) { screen, glyphs, color_glyphs, sharp, half_blurred, blurred, _ };
pub const first_image = @typeInfo(Texture).@"enum".field_names.len;
pub const no_texture: Texture = .screen;
pub const Format = enum(u32) { r8, rgba8, bgra8, target };

// `textured` batches read a texture, which each draw names.
pub extern "zigui" fn create_pipeline(
    batch: Batch,
    wgsl: [*]const u8,
    wgsl_len: usize,
    stride: u32,
    textured: bool,
) void;

// Starts empty, in place of the texture that had the id before.
pub extern "zigui" fn create_texture(id: Texture, format: Format, width: u32, height: u32) void;
pub extern "zigui" fn write_texture(
    id: Texture,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    pixels: [*]const u8,
) void;
pub extern "zigui" fn destroy_texture(id: Texture) void;

// A frame draws at most `counts` instances of each batch, in passes one after the other. The size
// is in device pixels, and positions are in points.
pub extern "zigui" fn begin_frame(
    width: u32,
    height: u32,
    scale: f32,
    counts: *const [BATCHES]u32,
) void;
pub extern "zigui" fn begin_pass(target: Texture, red: f32, green: f32, blue: f32) void;
pub extern "zigui" fn draw(batch: Batch, instances: [*]const u8, count: u32, texture: Texture) void;
pub extern "zigui" fn end_pass() void;
pub extern "zigui" fn end_frame() void;

pub const Metrics = extern struct { ascent: f32, descent: f32, cap_height: f32, x_height: f32 };
pub const Extent = extern struct { advance: f32, ink_ascent: f32, ink_descent: f32 };
pub const Raster = extern struct { left: i32, top: i32, width: u32, height: u32, colored: u32 };

// Fonts count up from 0 in the order they are added.
pub extern "zigui" fn add_font(family: [*]const u8, family_len: usize, weight: u32) void;
pub extern "zigui" fn font_metrics(font: u32, size: f32, out: *Metrics) void;
// A glyph is a code point, or a number past them all for characters that are drawn as one. Returns
// 0 when no more such numbers are left.
pub extern "zigui" fn join_glyph(text: [*]const u8, text_len: usize) u32;
pub extern "zigui" fn measure_glyph(font: u32, size: f32, glyph: u32, out: *Extent) void;
// A glyph with a side over `side_max` is measured but not drawn.
pub extern "zigui" fn raster_glyph(
    font: u32,
    size: f32,
    glyph: u32,
    side_max: u32,
    out: *Raster,
) void;
// The pixels of the last raster_glyph that was drawn.
pub extern "zigui" fn read_glyph(pixels: [*]u8) void;
