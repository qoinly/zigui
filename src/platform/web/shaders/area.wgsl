struct Area {
    pos_a: vec2f,
    pos_b: vec2f,
    color: vec4f,
    clip_bounds: vec4f,
    baseline_y: f32,
    gradient: f32,
    fade_top_y: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel_pos: vec2f,
    @location(1) @interpolate(flat) color: vec4f,
    // The fade's top, its baseline and how much of the alpha it takes.
    @location(2) @interpolate(flat) fade: vec3f,
    @location(3) @interpolate(flat) clip_bounds: vec4f,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> areas: array<Area>;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let a = areas[index];
    let unit = UNIT[corner];
    let top = mix(a.pos_a, a.pos_b, unit.x);
    let pixel_pos = vec2f(top.x, mix(top.y, a.baseline_y, unit.y));
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;
    let is_a_far = abs(a.pos_a.y - a.baseline_y) > abs(a.pos_b.y - a.baseline_y);
    let far_y = select(a.pos_b.y, a.pos_a.y, is_a_far);

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.pixel_pos = pixel_pos;
    out.color = a.color;
    // Unset is the largest float there is, FADE_TOP_OWN.
    out.fade = vec3f(select(far_y, a.fade_top_y, a.fade_top_y < 1e30), a.baseline_y, a.gradient);
    out.clip_bounds = a.clip_bounds;
    return out;
}

// By a pixel's height alone: a fade between the corners would bend along the quad's diagonal.
@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let clip_max = in.clip_bounds.xy + in.clip_bounds.zw;
    if (any(in.pixel_pos < in.clip_bounds.xy) || any(in.pixel_pos >= clip_max)) {
        return vec4f(0.0);
    }
    let span = in.fade.y - in.fade.x;
    var at = 0.0;
    if (abs(span) > 0.001) {
        at = clamp((in.pixel_pos.y - in.fade.x) / span, 0.0, 1.0);
    }
    return vec4f(in.color.rgb, in.color.a * mix(1.0, 1.0 - in.fade.z, at));
}
