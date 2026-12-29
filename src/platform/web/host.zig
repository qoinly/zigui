pub extern "zigui" fn now_ms() f64;

pub extern "zigui" fn create_quad_pipeline(wgsl: [*]const u8, wgsl_len: usize) void;

// draw_quads is only for between begin_frame and end_frame, and draws at most `quads_max` in
// all. Sizes are in points.
pub extern "zigui" fn begin_frame(
    red: f32,
    green: f32,
    blue: f32,
    width: f32,
    height: f32,
    scale: f32,
    quads_max: u32,
) void;
pub extern "zigui" fn draw_quads(quads: [*]const u8, count: u32) void;
pub extern "zigui" fn end_frame() void;
