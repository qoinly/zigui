struct Quad {
    bounds: vec4f,
    background: vec4f,
    corner_radii: vec4f,
    border_color: vec4f,
    border_widths: vec4f,
    transform: vec4f,
    clip_bounds: vec4f,
    border_dash: vec4f,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel_pos: vec2f,
    @location(1) center_pos: vec2f,
    @location(2) @interpolate(flat) background: vec4f,
    @location(3) @interpolate(flat) border_color: vec4f,
    @location(4) @interpolate(flat) corner_radii: vec4f,
    @location(5) @interpolate(flat) border_widths: vec4f,
    @location(6) @interpolate(flat) half_size: vec2f,
    @location(7) @interpolate(flat) border_dash: vec4f,
    @location(8) @interpolate(flat) clip_bounds: vec4f,
}

@group(0) @binding(0) var<uniform> viewport_size: vec2f;
@group(0) @binding(1) var<storage, read> quads: array<Quad>;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let q = quads[index];
    let offset = UNIT[corner] - 0.5;
    let scaled = offset * q.transform.yz;
    let cos_r = cos(q.transform.x);
    let sin_r = sin(q.transform.x);
    let rotated = vec2f(
        scaled.x * cos_r - scaled.y * sin_r,
        scaled.x * sin_r + scaled.y * cos_r,
    );
    let pixel_pos = q.bounds.xy + q.bounds.zw * 0.5 + rotated * q.bounds.zw;
    let ndc = pixel_pos / viewport_size * 2.0 - 1.0;

    var out: Varyings;
    out.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.pixel_pos = pixel_pos;
    out.center_pos = offset * q.bounds.zw;
    out.background = q.background;
    out.border_color = q.border_color;
    out.corner_radii = q.corner_radii;
    out.border_widths = q.border_widths;
    out.half_size = q.bounds.zw * 0.5;
    out.border_dash = q.border_dash;
    out.clip_bounds = q.clip_bounds;
    return out;
}

fn rounded_rect_sdf(pos: vec2f, half_size: vec2f, radius: f32) -> f32 {
    let d = abs(pos) - half_size + radius;
    return length(max(d, vec2f(0.0))) + min(max(d.x, d.y), 0.0) - radius;
}

fn pick_corner_radius(pos: vec2f, radii: vec4f) -> f32 {
    let side = select(radii.yw, radii.xz, pos.x < 0.0);
    return select(side.y, side.x, pos.y < 0.0);
}

fn pick_border_width(pos: vec2f, widths: vec4f) -> f32 {
    if (abs(pos.y) > abs(pos.x)) {
        return select(widths.z, widths.x, pos.y < 0.0);
    }
    return select(widths.w, widths.y, pos.x > 0.0);
}

// Clockwise from the top centre around the whole edge, so dashes flow through the corners
// instead of each side starting its own.
fn perimeter_at(pos: vec2f, half_size: vec2f) -> f32 {
    let w = half_size.x;
    let h = half_size.y;
    if (abs(pos.y) * w >= abs(pos.x) * h) {
        if (pos.y >= 0.0) {
            return w + 2.0 * h + (w - pos.x);
        }
        return select(4.0 * (w + h) + pos.x, pos.x, pos.x >= 0.0);
    }
    if (pos.x > 0.0) {
        return w + (pos.y + h);
    }
    return 3.0 * w + 2.0 * h + (h - pos.y);
}

fn dash_cover(at: f32, at_width: f32, dash: vec4f) -> f32 {
    let period = dash.x + dash.y;
    let duty = dash.x / period;
    let edge = max(at_width / period, 0.001);
    return 1.0 - smoothstep(duty - edge, duty + edge, fract(at / period));
}

// `lift` is where the box that casts the shadow sits above it: that box is cut out, so a
// see-through one never shows its own shadow.
fn shadow_cover(in: Varyings, radius: f32, soft: f32, lift: f32) -> f32 {
    let shape = max(in.half_size - soft, vec2f(0.0));
    let shadow = rounded_rect_sdf(in.center_pos, shape, radius);
    let box = rounded_rect_sdf(in.center_pos + vec2f(0.0, lift), shape, radius);
    return (1.0 - smoothstep(-soft, soft, shadow)) * smoothstep(-0.5, 0.5, box);
}

@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    // WGSL only allows a derivative before the first branch that differs per pixel.
    let edge_at = perimeter_at(in.center_pos, in.half_size);
    let edge_at_width = fwidth(edge_at);

    let clip_max = in.clip_bounds.xy + in.clip_bounds.zw;
    if (any(in.pixel_pos < in.clip_bounds.xy) || any(in.pixel_pos >= clip_max)) {
        return vec4f(0.0);
    }

    let radius = pick_corner_radius(in.center_pos, in.corner_radii);
    let soft = in.border_dash.z;
    if (soft > 0.0) {
        let cover = shadow_cover(in, radius, soft, in.border_dash.w);
        return vec4f(in.background.rgb, in.background.a * cover);
    }

    let outer = rounded_rect_sdf(in.center_pos, in.half_size, radius);
    let cover = 1.0 - smoothstep(-0.5, 0.5, outer);
    if (dot(in.border_widths, vec4f(1.0)) <= 0.0) {
        return vec4f(in.background.rgb, in.background.a * cover);
    }

    let width = pick_border_width(in.center_pos, in.border_widths);
    let inner_half_size = max(in.half_size - width, vec2f(0.0));
    let inner = rounded_rect_sdf(in.center_pos, inner_half_size, max(radius - width, 0.0));
    var border = smoothstep(-0.5, 0.5, inner);
    if (in.border_dash.x > 0.0) {
        border *= dash_cover(edge_at, edge_at_width, in.border_dash);
    }
    let color = mix(in.background, in.border_color, border);
    return vec4f(color.rgb, color.a * cover);
}
