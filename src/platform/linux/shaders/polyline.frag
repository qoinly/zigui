// Polyline fragment: the alpha fades from the line (full) to the baseline (1 - gradient), by
// how far down the pixel sits under the line at its own x. Per pixel, not per vertex: a
// per-vertex fade bends at the segment's diagonal where the line is steep.
#version 450

layout(location = 0) in vec4 v_color;
layout(location = 1) in float v_pixel_y;
layout(location = 2) in float v_top_y;
layout(location = 3) flat in float v_baseline_y;
layout(location = 4) flat in float v_gradient;

layout(location = 0) out vec4 out_color;

void main() {
    float span = v_baseline_y - v_top_y;
    float t = abs(span) > 0.001 ? clamp((v_pixel_y - v_top_y) / span, 0.0, 1.0) : 0.0;
    float fade = mix(1.0, 1.0 - v_gradient, t);
    out_color = vec4(v_color.rgb, v_color.a * fade);
}
