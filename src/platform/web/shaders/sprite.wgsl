struct Sprite {
    position: vec2f,
    size: vec2f,
    uv_origin: vec2f,
    uv_size: vec2f,
    color: vec4f,
    clip_bounds: vec4f,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel_pos: vec2f,
    @location(1) uv: vec2f,
    @location(2) @interpolate(flat) color: vec4f,
    @location(3) @interpolate(flat) clip_bounds: vec4f,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> sprites: array<Sprite>;
@group(0) @binding(2) var atlas: texture_2d<f32>;
@group(0) @binding(3) var atlas_sampler: sampler;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let s = sprites[index];
    let pixel_pos = s.position + UNIT[corner] * s.size;
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.pixel_pos = pixel_pos;
    out.uv = s.uv_origin + UNIT[corner] * s.uv_size;
    out.color = s.color;
    out.clip_bounds = s.clip_bounds;
    return out;
}

@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let clip_max = in.clip_bounds.xy + in.clip_bounds.zw;
    if (any(in.pixel_pos < in.clip_bounds.xy) || any(in.pixel_pos >= clip_max)) {
        return vec4f(0.0);
    }
    let cover = textureSampleLevel(atlas, atlas_sampler, in.uv, 0.0).r;
    return vec4f(in.color.rgb, in.color.a * cover);
}
