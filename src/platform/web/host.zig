pub extern "zigui" fn now_ms() f64;

// Calls zigui_frame once, with the screen's next frame after `delay_ms`. A later call
// replaces a delay still running, but not a frame already asked for.
pub extern "zigui" fn schedule_frame(delay_ms: u32) void;

// Pointer and wheel events come only between these two, and stopping resets the cursor.
pub extern "zigui" fn start_input() void;
pub extern "zigui" fn stop_input() void;
// `kind` is a CursorKind.
pub extern "zigui" fn set_cursor(kind: u32) void;

pub const Batch = enum(u32) { quads, sprites };

pub extern "zigui" fn create_pipeline(batch: Batch, wgsl: [*]const u8, wgsl_len: usize) void;

// draw is only for between begin_frame and end_frame, and draws at most the counts given to
// begin_frame. Sizes are in points.
pub extern "zigui" fn begin_frame(
    red: f32,
    green: f32,
    blue: f32,
    width: f32,
    height: f32,
    scale: f32,
    quads_max: u32,
    sprites_max: u32,
) void;
pub extern "zigui" fn draw(batch: Batch, instances: [*]const u8, count: u32) void;
pub extern "zigui" fn end_frame() void;

// The new atlas is empty; the one before it is gone.
pub extern "zigui" fn create_atlas(size: u32) void;
pub extern "zigui" fn write_atlas(
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    pixels: [*]const u8,
) void;

pub const Metrics = extern struct { ascent: f32, descent: f32, cap_height: f32, x_height: f32 };
pub const Extent = extern struct { advance: f32, ink_ascent: f32, ink_descent: f32 };
pub const Raster = extern struct { left: i32, top: i32, width: u32, height: u32, colored: u32 };

// Fonts count up from 0 in the order they are added.
pub extern "zigui" fn add_font(family: [*]const u8, family_len: usize, weight: u32) void;
pub extern "zigui" fn font_metrics(font: u32, size: f32, out: *Metrics) void;
pub extern "zigui" fn measure_glyph(font: u32, size: f32, code_point: u32, out: *Extent) void;
// A glyph with a side over `side_max` is measured but not drawn.
pub extern "zigui" fn raster_glyph(
    font: u32,
    size: f32,
    code_point: u32,
    side_max: u32,
    out: *Raster,
) void;
// The pixels of the last raster_glyph that was drawn.
pub extern "zigui" fn read_glyph(pixels: [*]u8) void;
