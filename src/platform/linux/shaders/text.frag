// Monochrome sprite fragment: the atlas red channel is the glyph alpha.
#version 450

layout(set = 0, binding = 1) uniform sampler2D mono_atlas;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;
#ifdef FRAGMENT_CLIP
layout(location = 8) in vec2 v_clip_pixel_pos;
layout(location = 9) flat in vec4 v_clip_bounds;
#endif

layout(location = 0) out vec4 out_color;

void main() {
    float alpha = texture(mono_atlas, v_uv).r;
    out_color = vec4(v_color.rgb, v_color.a * alpha);
#ifdef FRAGMENT_CLIP
    vec2 clip_max = v_clip_bounds.xy + v_clip_bounds.zw;
    if (any(lessThan(v_clip_pixel_pos, v_clip_bounds.xy)) ||
        any(greaterThanEqual(v_clip_pixel_pos, clip_max))) {
        discard;
    }
#endif
}
