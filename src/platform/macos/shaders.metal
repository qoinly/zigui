#include <metal_stdlib>
using namespace metal;

// The per-instance arrays live in the device address space: each batch binds its slice of
// a shared buffer at n * sizeof(T), and constant-space offsets must be 256-byte aligned
// on Intel/AMD Macs and the iOS simulator, where device-space ones need only T's alignment.

float4 to_device_position(float2 pixel_pos, float2 viewport_size) {
    float2 ndc = (pixel_pos / viewport_size) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    return float4(ndc, 0.0, 1.0);
}

float rounded_rect_sdf(float2 pos, float2 half_size, float radius) {
    float2 d = abs(pos) - half_size + radius;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - radius;
}

float pick_corner_radius(float2 pos, float4 corner_radii) {
    if (pos.x < 0.5) {
        return pos.y < 0.5 ? corner_radii.x : corner_radii.z;
    } else {
        return pos.y < 0.5 ? corner_radii.y : corner_radii.w;
    }
}

float4 compute_clip_distance(float2 pixel_pos, float4 clip_bounds) {
    return float4(
        pixel_pos.x - clip_bounds.x,
        clip_bounds.x + clip_bounds.z - pixel_pos.x,
        pixel_pos.y - clip_bounds.y,
        clip_bounds.y + clip_bounds.w - pixel_pos.y
    );
}

struct Quad {
    float4 bounds;
    float4 background;
    float4 corner_radii;
    float4 border_color;
    float4 border_widths;
    float4 transform;
    float4 clip_bounds;
    float4 border_dash; // .x dash px, .y gap px (both 0 = solid), .z softness, .w lift px
};

struct QuadFragmentIn {
    float4 position [[position]];
    float4 background;
    float4 border_color;
    float2 quad_pos;
    float4 corner_radii;
    float4 border_widths;
    float2 quad_size;
    float4 border_dash;
};

struct QuadVertexOut {
    QuadFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex QuadVertexOut quad_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const Quad *quads [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_vertex = unit_vertices[vertex_id];
    Quad quad = quads[instance_id];

    float rotation = quad.transform.x;
    float scale_x = quad.transform.y;
    float scale_y = quad.transform.z;

    float2 center = quad.bounds.xy + quad.bounds.zw * 0.5;

    float2 centered = unit_vertex - 0.5;
    centered *= float2(scale_x, scale_y);

    float cos_r = cos(rotation);
    float sin_r = sin(rotation);
    float2 rotated = float2(
        centered.x * cos_r - centered.y * sin_r,
        centered.x * sin_r + centered.y * cos_r
    );

    float2 pixel_pos = center + rotated * quad.bounds.zw;

    QuadVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.background = quad.background;
    out.frag.border_color = quad.border_color;
    out.frag.quad_pos = unit_vertex;
    out.frag.corner_radii = quad.corner_radii;
    out.frag.border_widths = quad.border_widths;
    out.frag.quad_size = quad.bounds.zw;
    out.frag.border_dash = quad.border_dash;

    float4 clip = compute_clip_distance(pixel_pos, quad.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;

    return out;
}

float pick_border_width(float2 center_pos, float4 widths) {
    if (abs(center_pos.y) > abs(center_pos.x)) {
        return center_pos.y < 0.0 ? widths.x : widths.z;
    } else {
        return center_pos.x > 0.0 ? widths.y : widths.w;
    }
}

fragment float4 quad_fragment(QuadFragmentIn in [[stage_in]]) {
    float2 half_size = in.quad_size * 0.5;
    float2 center_pos = (in.quad_pos - 0.5) * in.quad_size;

    float radius = pick_corner_radius(in.quad_pos, in.corner_radii);
    // A soft quad (a shadow): its shape sits `soft` inside the bounds and fades out across
    // 2 * soft, so the whole falloff stays inside the drawn rect. The box that casts it,
    // `lift` above the shape, cuts it out: a see-through box never shows its own shadow.
    float soft = in.border_dash.z;
    if (soft > 0.0) {
        float2 shape = max(half_size - soft, float2(0.0));
        float d = rounded_rect_sdf(center_pos, shape, radius);
        float cut = rounded_rect_sdf(center_pos + float2(0.0, in.border_dash.w), shape, radius);
        float fade = (1.0 - smoothstep(-soft, soft, d)) * smoothstep(-0.5, 0.5, cut);
        return float4(in.background.rgb, in.background.a * fade);
    }
    float border_width = pick_border_width(center_pos, in.border_widths);

    float outer_dist = rounded_rect_sdf(center_pos, half_size, radius);

    float inner_radius = max(0.0, radius - border_width);
    float2 inner_half_size = max(float2(0.0), half_size - border_width);
    float inner_dist = rounded_rect_sdf(center_pos, inner_half_size, inner_radius);

    float outer_alpha = 1.0 - smoothstep(-0.5, 0.5, outer_dist);

    bool has_border = (in.border_widths.x + in.border_widths.y +
                       in.border_widths.z + in.border_widths.w) > 0.0;

    if (!has_border) {
        return float4(in.background.rgb, in.background.a * outer_alpha);
    }

    float border_blend = smoothstep(-0.5, 0.5, inner_dist);

    // Dashed border: drop the border in the dash gaps. The dash coordinate is a
    // continuous clockwise arc length around the whole perimeter (top-centre = 0),
    // so dashes flow through the corners instead of each edge phasing on its own.
    if (in.border_dash.x > 0.0) {
        float hw = half_size.x;
        float hh = half_size.y;
        float perim = 4.0 * (hw + hh);
        float t;
        if (abs(center_pos.y) * hw >= abs(center_pos.x) * hh) {
            if (center_pos.y < 0.0)
                t = center_pos.x >= 0.0 ? center_pos.x : perim + center_pos.x;
            else
                t = hw + 2.0 * hh + (hw - center_pos.x);
        } else if (center_pos.x > 0.0) {
            t = hw + (center_pos.y + hh);
        } else {
            t = 3.0 * hw + 2.0 * hh + (hh - center_pos.y);
        }
        float period = in.border_dash.x + in.border_dash.y;
        float duty = in.border_dash.x / period;
        float dc = fract(t / period);
        float aa = max(fwidth(t) / period, 0.001);
        border_blend *= 1.0 - smoothstep(duty - aa, duty + aa, dc);
    }

    float4 bg = in.background * (1.0 - border_blend);
    float4 border = in.border_color * border_blend;

    float4 color = bg + border;
    return float4(color.rgb, color.a * outer_alpha);
}

struct GlyphInstance {
    float2 position;
    float2 size;
    float2 uv_origin;
    float2 uv_size;
    float4 color;
    float4 clip_bounds;
};

struct TextFragmentIn {
    float4 position [[position]];
    float2 uv;
    float4 color;
};

struct TextVertexOut {
    TextFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex TextVertexOut text_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const GlyphInstance *glyphs [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_pos = unit_vertices[vertex_id];
    GlyphInstance glyph = glyphs[instance_id];

    float2 pixel_pos = glyph.position + unit_pos * glyph.size;

    TextVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.uv = glyph.uv_origin + unit_pos * glyph.uv_size;
    out.frag.color = glyph.color;

    float4 clip = compute_clip_distance(pixel_pos, glyph.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;

    return out;
}

fragment float4 text_fragment(
    TextFragmentIn in [[stage_in]],
    texture2d<float> atlas [[texture(0)]],
    sampler atlas_sampler [[sampler(0)]]
) {
    float alpha = atlas.sample(atlas_sampler, in.uv).r;
    return float4(in.color.rgb, in.color.a * alpha);
}

struct Polyline {
    float2 pos_a;
    float2 pos_b;
    float4 fill_color;
    float4 clip_bounds;
    float  baseline_y;
    float  gradient;
    float  fade_top_y;
    float  _pad;
};

// A fade_top_y past 1e30 (FADE_TOP_OWN) means this segment's point farthest from the
// baseline.
static inline float polyline_fade_top(Polyline seg) {
    if (seg.fade_top_y < 1e30) return seg.fade_top_y;
    float da = abs(seg.pos_a.y - seg.baseline_y);
    float db = abs(seg.pos_b.y - seg.baseline_y);
    return da > db ? seg.pos_a.y : seg.pos_b.y;
}

struct PolylineFragmentIn {
    float4 position [[position]];
    float4 fill_color;
    // The fade is worked out per pixel from its y alone: a per-vertex fade bends at the quad's
    // diagonal, and one keyed to the line's height at each x streaks at sharp turns.
    float pixel_y;
    float top_y [[flat]];
    float baseline_y [[flat]];
    float gradient [[flat]];
};

struct PolylineVertexOut {
    PolylineFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex PolylineVertexOut polyline_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const Polyline *segs [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_pos = unit_vertices[vertex_id];
    Polyline seg = segs[instance_id];

    float2 top = mix(seg.pos_a, seg.pos_b, unit_pos.x);
    float2 bottom = float2(top.x, seg.baseline_y);
    float2 pixel_pos = mix(top, bottom, unit_pos.y);

    PolylineVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.fill_color = seg.fill_color;
    out.frag.pixel_y = pixel_pos.y;
    out.frag.top_y = polyline_fade_top(seg);
    out.frag.baseline_y = seg.baseline_y;
    out.frag.gradient = seg.gradient;

    float4 clip = compute_clip_distance(pixel_pos, seg.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;

    return out;
}

// The alpha fades from the fade top (full) to the baseline (1 - gradient), so a filled area
// can dissolve toward the axis; every pixel at the same y gets the same alpha.
fragment float4 polyline_fragment(PolylineFragmentIn in [[stage_in]]) {
    float span = in.baseline_y - in.top_y;
    float t = abs(span) > 0.001 ? clamp((in.pixel_y - in.top_y) / span, 0.0, 1.0) : 0.0;
    float fade = mix(1.0, 1.0 - in.gradient, t);
    return float4(in.fill_color.rgb, in.fill_color.a * fade);
}

// How far, in drawing units, a soft line's quad reaches past its stroke.
constant float LINE_AA_PAD = 1.0;

struct LineSegment {
    float2 pos_a;
    float2 pos_b;
    float4 color;
    float4 clip_bounds;
    float thickness;
    float _pad0;
    float _pad1;
    float _pad2;
};

struct LineFragmentIn {
    float4 position [[position]];
    float4 color;
    float2 pixel_pos;
    float2 pos_a [[flat]];
    float2 pos_b [[flat]];
    float half_thick [[flat]];
    float soft [[flat]];
};

struct LineVertexOut {
    LineFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex LineVertexOut line_segment_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const LineSegment *segs [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_pos = unit_vertices[vertex_id];
    LineSegment seg = segs[instance_id];

    float2 dir = seg.pos_b - seg.pos_a;
    float len = length(dir);
    float2 norm_dir = len > 0.0 ? dir / len : float2(1.0, 0.0);
    float2 perp = float2(-norm_dir.y, norm_dir.x);
    float half_thick = seg.thickness * 0.5;
    // A slanted segment is drawn as a capsule with a soft edge, so the quad grows by
    // LINE_AA_PAD past the stroke on every side. Axis-aligned ones (dividers, grid, axes)
    // stay hard-edged so a 1-unit line on a pixel boundary doesn't blur over two rows.
    bool soft = abs(dir.x) > 0.001 && abs(dir.y) > 0.001;
    float reach = soft ? half_thick + LINE_AA_PAD : 0.0;
    float across = half_thick + (soft ? LINE_AA_PAD : 0.0);

    float2 along = mix(seg.pos_a - norm_dir * reach, seg.pos_b + norm_dir * reach, unit_pos.x);
    float side = unit_pos.y * 2.0 - 1.0; // -1 or +1 across the line
    float2 pixel_pos = along + perp * side * across;

    LineVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.color = seg.color;
    out.frag.pixel_pos = pixel_pos;
    out.frag.pos_a = seg.pos_a;
    out.frag.pos_b = seg.pos_b;
    out.frag.half_thick = half_thick;
    out.frag.soft = soft ? 1.0 : 0.0;

    float4 clip = compute_clip_distance(pixel_pos, seg.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;

    return out;
}

// Coverage from the pixel's distance to the segment, softened over about one device pixel.
// Each segment ends in a round cap, so neighbouring segments join round.
fragment float4 line_segment_fragment(LineFragmentIn in [[stage_in]]) {
    float2 pa = in.pixel_pos - in.pos_a;
    float2 ba = in.pos_b - in.pos_a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 0.0001), 0.0, 1.0);
    float d = length(pa - ba * h);
    float w = max(fwidth(d), 0.0001);
    float cover = 1.0 - smoothstep(in.half_thick - 0.5 * w, in.half_thick + 0.5 * w, d);
    // Worked out before choosing, so fwidth stays out of flow control.
    return float4(in.color.rgb, in.color.a * (in.soft < 0.5 ? 1.0 : cover));
}

struct RingChart {
    float4 fill_color;
    float4 track_color;
    float4 clip_bounds;
    float4 bounds;
    float progress;
    float inner_ratio;
    float start_angle_deg;
    float _pad;
};

struct RingFragmentIn {
    float4 position [[position]];
    float2 pixel_pos;
    float4 fill_color;
    float4 track_color;
    float2 center;
    float outer_radius;
    float inner_radius;
    float progress;
    float start_angle_rad;
};

struct RingVertexOut {
    RingFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex RingVertexOut ring_chart_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const RingChart *charts [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit = unit_vertices[vertex_id];
    RingChart c = charts[instance_id];

    float2 pixel_pos = c.bounds.xy + unit * c.bounds.zw;
    float outer = min(c.bounds.z, c.bounds.w) * 0.5;

    RingVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.pixel_pos = pixel_pos;
    out.frag.fill_color = c.fill_color;
    out.frag.track_color = c.track_color;
    out.frag.center = c.bounds.xy + c.bounds.zw * 0.5;
    out.frag.outer_radius = outer;
    out.frag.inner_radius = outer * clamp(c.inner_ratio, 0.0, 1.0);
    out.frag.progress = clamp(c.progress, 0.0, 1.0);
    out.frag.start_angle_rad = c.start_angle_deg * (M_PI_F / 180.0);

    float4 clip = compute_clip_distance(pixel_pos, c.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;

    return out;
}

fragment float4 ring_chart_fragment(RingFragmentIn in [[stage_in]]) {
    float2 d = in.pixel_pos - in.center;
    float dist = length(d);

    float outer = in.outer_radius;
    float inner = in.inner_radius;
    if (dist > outer + 0.5 || dist < inner - 0.5) {
        discard_fragment();
    }

    // Anti-aliased annulus coverage (1px feather both edges).
    float outer_edge = smoothstep(outer + 0.5, outer - 0.5, dist);
    float inner_edge = smoothstep(inner - 0.5, inner + 0.5, dist);
    float band = outer_edge * inner_edge;

    // Angle progress sweep. atan2(dy, dx) in screen-y-down rotates
    // CW from +x. start_angle_rad places progress=0 at the desired
    // start (default -90deg = 12 o'clock).
    float two_pi = 2.0 * M_PI_F;
    float angle = atan2(d.y, d.x) - in.start_angle_rad;
    angle = angle - two_pi * floor(angle / two_pi);
    float t = angle / two_pi;

    float4 col = (t < in.progress) ? in.fill_color : in.track_color;
    col.a *= band;
    return col;
}

// Polychrome sprite (RGBA atlas), for app icons baked from NSImage. Alpha is
// premultiplied by the bake step, matching the renderer's blend equation.

struct ColorSpriteInstance {
    float2 position;
    float2 size;
    float2 uv_origin;
    float2 uv_size;
    float4 clip_bounds;
};

struct ColorSpriteFragmentIn {
    float4 position [[position]];
    float2 uv;
};

struct ColorSpriteVertexOut {
    ColorSpriteFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex ColorSpriteVertexOut color_sprite_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const ColorSpriteInstance *sprites [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_pos = unit_vertices[vertex_id];
    ColorSpriteInstance s = sprites[instance_id];
    float2 pixel_pos = s.position + unit_pos * s.size;

    ColorSpriteVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.uv = s.uv_origin + unit_pos * s.uv_size;

    float4 clip = compute_clip_distance(pixel_pos, s.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;
    return out;
}

fragment float4 color_sprite_fragment(
    ColorSpriteFragmentIn in [[stage_in]],
    texture2d<float> atlas [[texture(0)]],
    sampler atlas_sampler [[sampler(0)]]
) {
    return atlas.sample(atlas_sampler, in.uv);
}

// Fullscreen blit: sample a texture over the whole drawable. Used to
// composite the gaussian-blurred backdrop behind a modal.
struct BlitOut {
    float4 position [[position]];
    float2 uv;
};

vertex BlitOut blit_vertex(uint vid [[vertex_id]]) {
    float2 corners[6] = {
        float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0),
        float2(-1.0, 1.0), float2(1.0, -1.0), float2(1.0, 1.0),
    };
    float2 v = corners[vid];
    BlitOut out;
    out.position = float4(v, 0.0, 1.0);
    out.uv = float2((v.x + 1.0) * 0.5, 1.0 - (v.y + 1.0) * 0.5);
    return out;
}

fragment float4 blit_fragment(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear);
    return tex.sample(s, in.uv);
}

// Separable gaussian for the modal/frost backdrop, run at quarter res: the downsample
// averages each 4x4 block of the scene, H then V blur the small pair, and the final
// composite blit upsamples. sigma is the full-res 12px divided by the downsample factor.
constant int blur_radius = 8;
// exp(-i*i / (2 * 3^2)) for i = 0..8, normalized over the 17 taps: fixed, so no pixel pays
// for an exp() per tap.
constant float blur_w[9] = {
    0.133571, 0.126353, 0.106955, 0.081015, 0.054913, 0.033306, 0.018077, 0.008779, 0.003816,
};

static float4 blur_1d(BlitOut in, texture2d<float> tex, float2 dir) {
    constexpr sampler s(mag_filter::linear, min_filter::linear);
    float2 step = dir / float2(tex.get_width(), tex.get_height());
    float4 acc = blur_w[0] * tex.sample(s, in.uv);
    for (int i = 1; i <= blur_radius; i++) {
        float2 o = float(i) * step;
        acc += blur_w[i] * (tex.sample(s, in.uv + o) + tex.sample(s, in.uv - o));
    }
    return acc;
}

// Quarter-res downsample that averages the whole 4x4 block under each output pixel: four
// bilinear taps at (+-1, +-1) source texels each average a 2x2 quad. A single bilinear tap
// would read only the middle 2x2 and skip the rest, so a 1px line would flicker in and
// out of the frost as it scrolled.
fragment float4 downsample_fragment(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear);
    float2 px = 1.0 / float2(tex.get_width(), tex.get_height());
    return 0.25 * (tex.sample(s, in.uv + float2(-px.x, -px.y)) +
                   tex.sample(s, in.uv + float2(px.x, -px.y)) +
                   tex.sample(s, in.uv + float2(-px.x, px.y)) +
                   tex.sample(s, in.uv + float2(px.x, px.y)));
}

fragment float4 blur_h_fragment(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    return blur_1d(in, tex, float2(1.0, 0.0));
}

fragment float4 blur_v_fragment(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    return blur_1d(in, tex, float2(0.0, 1.0));
}

// External-frame primitive: one textured quad per draw sampling a caller-owned
// texture (remote screen / video), positioned in pixel space like the UI quads
// and clipped to the layout rect. One uniform per draw at buffer(1) offset.
struct FrameUniform {
    float4 bounds;      // x, y, w, h in points
    float4 clip_bounds; // x, y, w, h in points
    float opacity;
    float _pad0;
    float _pad1;
    float _pad2;
    // YUV->RGB rows for the NV12 path: rgb[c] = dot(csc[c].xyz, yuv) + csc[c].w.
    float4 csc0;
    float4 csc1;
    float4 csc2;
};

struct FrameFragmentIn {
    float4 position [[position]];
    float2 uv;
    float opacity;
};

// clip_distance is a vertex-only output; it cannot live in the fragment stage_in
// struct, so wrap FrameFragmentIn the way the quad/text shaders do.
struct FrameVertexOut {
    FrameFragmentIn frag;
    float clip_distance [[clip_distance]][4];
};

vertex FrameVertexOut frame_vertex(
    uint vertex_id [[vertex_id]],
    constant float2 *unit_vertices [[buffer(0)]],
    device const FrameUniform *frames [[buffer(1)]],
    constant float2 *viewport_size [[buffer(2)]]
) {
    float2 unit_vertex = unit_vertices[vertex_id];
    FrameUniform frame = frames[0];
    float2 pixel_pos = frame.bounds.xy + unit_vertex * frame.bounds.zw;

    FrameVertexOut out;
    out.frag.position = to_device_position(pixel_pos, *viewport_size);
    out.frag.uv = unit_vertex;
    out.frag.opacity = frame.opacity;

    float4 clip = compute_clip_distance(pixel_pos, frame.clip_bounds);
    out.clip_distance[0] = clip.x;
    out.clip_distance[1] = clip.y;
    out.clip_distance[2] = clip.z;
    out.clip_distance[3] = clip.w;
    return out;
}

fragment float4 frame_fragment(
    FrameFragmentIn in [[stage_in]],
    texture2d<float> frame_tex [[texture(0)]],
    sampler frame_sampler [[sampler(0)]]
) {
    float4 c = frame_tex.sample(frame_sampler, in.uv);
    return float4(c.rgb, c.a * in.opacity);
}

// NV12: luma in plane 0 (R8), chroma in plane 1 (RG8, half res). The bilinear
// sampler upsamples chroma for free. csc carries the colorspace + range.
fragment float4 frame_nv12_fragment(
    FrameFragmentIn in [[stage_in]],
    device const FrameUniform *frames [[buffer(0)]],
    texture2d<float> luma [[texture(0)]],
    texture2d<float> chroma [[texture(1)]],
    sampler frame_sampler [[sampler(0)]]
) {
    FrameUniform f = frames[0];
    float3 yuv = float3(
        luma.sample(frame_sampler, in.uv).r,
        chroma.sample(frame_sampler, in.uv).r,
        chroma.sample(frame_sampler, in.uv).g
    );
    float3 rgb = float3(
        dot(f.csc0.xyz, yuv) + f.csc0.w,
        dot(f.csc1.xyz, yuv) + f.csc1.w,
        dot(f.csc2.xyz, yuv) + f.csc2.w
    );
    return float4(saturate(rgb), in.opacity);
}
