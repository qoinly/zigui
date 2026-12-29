struct Line {
    pos_a: vec2f,
    pos_b: vec2f,
    color: vec4f,
    clip_bounds: vec4f,
    thickness: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel_pos: vec2f,
    @location(1) @interpolate(flat) color: vec4f,
    @location(2) @interpolate(flat) ends: vec4f,
    @location(3) @interpolate(flat) half_thick: f32,
    @location(4) @interpolate(flat) soft: f32,
    @location(5) @interpolate(flat) clip_bounds: vec4f,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> lines: array<Line>;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));

// How far a soft line's quad reaches past its stroke.
const SOFT_PAD = 1.0;

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let l = lines[index];
    let dir = l.pos_b - l.pos_a;
    let len = length(dir);
    let along = select(vec2f(1.0, 0.0), dir / max(len, 0.0001), len > 0.0);
    let half_thick = l.thickness * 0.5;
    // Lines along an axis stay hard-edged: a thin one on a pixel boundary would blur over two rows.
    let soft = abs(dir.x) > 0.001 && abs(dir.y) > 0.001;
    let reach = select(0.0, half_thick + SOFT_PAD, soft);
    let across = half_thick + select(0.0, SOFT_PAD, soft);
    let unit = UNIT[corner];
    let center = mix(l.pos_a - along * reach, l.pos_b + along * reach, unit.x);
    let pixel_pos = center + vec2f(-along.y, along.x) * (unit.y * 2.0 - 1.0) * across;
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.pixel_pos = pixel_pos;
    out.color = l.color;
    out.ends = vec4f(l.pos_a, l.pos_b);
    out.half_thick = half_thick;
    out.soft = select(0.0, 1.0, soft);
    out.clip_bounds = l.clip_bounds;
    return out;
}

// Round ends, so that the pieces of a curve join round.
@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let from_a = in.pixel_pos - in.ends.xy;
    let dir = in.ends.zw - in.ends.xy;
    let at = clamp(dot(from_a, dir) / max(dot(dir, dir), 0.0001), 0.0, 1.0);
    let off = length(from_a - dir * at);
    let edge = max(fwidth(off), 0.0001) * 0.5;
    let clip_max = in.clip_bounds.xy + in.clip_bounds.zw;
    if (any(in.pixel_pos < in.clip_bounds.xy) || any(in.pixel_pos >= clip_max)) {
        return vec4f(0.0);
    }
    let cover = 1.0 - smoothstep(in.half_thick - edge, in.half_thick + edge, off);
    return vec4f(in.color.rgb, in.color.a * select(cover, 1.0, in.soft < 0.5));
}
