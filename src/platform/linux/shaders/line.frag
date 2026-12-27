// Line-segment fragment: a slanted segment's coverage comes from the pixel's distance to it,
// softened over about one device pixel; each segment ends in a round cap, so neighbours join
// round. Axis-aligned segments are drawn flat.
#version 450

layout(location = 0) in vec4 v_color;
layout(location = 1) in vec2 v_pixel_pos;
layout(location = 2) flat in vec2 v_pos_a;
layout(location = 3) flat in vec2 v_pos_b;
layout(location = 4) flat in float v_half_thick;
layout(location = 5) flat in float v_soft;
#ifdef FRAGMENT_CLIP
layout(location = 8) in vec2 v_clip_pixel_pos;
layout(location = 9) flat in vec4 v_clip_bounds;
#endif

layout(location = 0) out vec4 out_color;

void main() {
    vec2 pa = v_pixel_pos - v_pos_a;
    vec2 ba = v_pos_b - v_pos_a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 0.0001), 0.0, 1.0);
    float d = length(pa - ba * h);
    float w = max(fwidth(d), 0.0001);
    float cover = 1.0 - smoothstep(v_half_thick - 0.5 * w, v_half_thick + 0.5 * w, d);
    // Worked out before choosing, so fwidth stays out of flow control.
    out_color = vec4(v_color.rgb, v_color.a * (v_soft < 0.5 ? 1.0 : cover));
#ifdef FRAGMENT_CLIP
    vec2 clip_max = v_clip_bounds.xy + v_clip_bounds.zw;
    if (any(lessThan(v_clip_pixel_pos, v_clip_bounds.xy)) ||
        any(greaterThanEqual(v_clip_pixel_pos, clip_max))) {
        discard;
    }
#endif
}
