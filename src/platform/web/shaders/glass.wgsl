struct Glass {
    bounds: vec4f,
    corner: f32,
    strength: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
    @location(1) center_pos: vec2f,
    @location(2) @interpolate(flat) half_size: vec2f,
    @location(3) @interpolate(flat) corner: f32,
    @location(4) @interpolate(flat) strength: f32,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> glasses: array<Glass>;
@group(0) @binding(2) var behind: texture_2d<f32>;
@group(0) @binding(3) var behind_sampler: sampler;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let g = glasses[index];
    let pixel_pos = g.bounds.xy + UNIT[corner] * g.bounds.zw;
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.uv = pixel_pos / viewport_size;
    out.center_pos = (UNIT[corner] - 0.5) * g.bounds.zw;
    out.half_size = g.bounds.zw * 0.5;
    out.corner = min(g.corner, min(out.half_size.x, out.half_size.y));
    out.strength = g.strength;
    return out;
}

// What was drawn before, seen through a rounded box.
@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let d = abs(in.center_pos) - in.half_size + in.corner;
    let edge = length(max(d, vec2f(0.0))) + min(max(d.x, d.y), 0.0) - in.corner;
    let cover = clamp(0.5 - edge / max(fwidth(edge), 0.0001), 0.0, 1.0);
    let color = textureSampleLevel(behind, behind_sampler, in.uv, 0.0).rgb;
    return vec4f(color, cover * in.strength);
}
