// Polyline fragment: the alpha fades from the fade top (full) to the baseline (1 - gradient),
// so every pixel at the same y gets the same alpha. A per-vertex fade bends at the quad's
// diagonal, and one keyed to the line's height at each x streaks at sharp turns.
#version 450

layout(location = 0) in vec4 v_color;
layout(location = 1) in float v_pixel_y;
layout(location = 2) flat in float v_top_y;
layout(location = 3) flat in float v_baseline_y;
layout(location = 4) flat in float v_gradient;
#ifdef FRAGMENT_CLIP
layout(location = 8) in vec2 v_clip_pixel_pos;
layout(location = 9) flat in vec4 v_clip_bounds;
#endif

layout(location = 0) out vec4 out_color;

void main() {
    float span = v_baseline_y - v_top_y;
    float t = abs(span) > 0.001 ? clamp((v_pixel_y - v_top_y) / span, 0.0, 1.0) : 0.0;
    float fade = mix(1.0, 1.0 - v_gradient, t);
    out_color = vec4(v_color.rgb, v_color.a * fade);
#ifdef FRAGMENT_CLIP
    vec2 clip_max = v_clip_bounds.xy + v_clip_bounds.zw;
    if (any(lessThan(v_clip_pixel_pos, v_clip_bounds.xy)) ||
        any(greaterThanEqual(v_clip_pixel_pos, clip_max))) {
        discard;
    }
#endif
}
