struct Ring {
    fill_color: vec4f,
    track_color: vec4f,
    clip_bounds: vec4f,
    bounds: vec4f,
    progress: f32,
    inner_ratio: f32,
    start_angle_deg: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel_pos: vec2f,
    @location(1) center_pos: vec2f,
    @location(2) @interpolate(flat) index: u32,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> rings: array<Ring>;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));
const TURN = 6.283185307;

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let bounds = rings[index].bounds;
    let pixel_pos = bounds.xy + UNIT[corner] * bounds.zw;
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.pixel_pos = pixel_pos;
    out.center_pos = (UNIT[corner] - 0.5) * bounds.zw;
    out.index = index;
    return out;
}

@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let r = rings[in.index];
    let clip_max = r.clip_bounds.xy + r.clip_bounds.zw;
    if (any(in.pixel_pos < r.clip_bounds.xy) || any(in.pixel_pos >= clip_max)) {
        return vec4f(0.0);
    }
    let outer = min(r.bounds.z, r.bounds.w) * 0.5;
    let inner = outer * clamp(r.inner_ratio, 0.0, 1.0);
    let off = length(in.center_pos);
    let cover = (1.0 - smoothstep(outer - 0.5, outer + 0.5, off))
        * smoothstep(inner - 0.5, inner + 0.5, off);
    let angle = atan2(in.center_pos.y, in.center_pos.x) - radians(r.start_angle_deg);
    let color = select(r.track_color, r.fill_color, fract(angle / TURN) < r.progress);
    return vec4f(color.rgb, color.a * cover);
}
