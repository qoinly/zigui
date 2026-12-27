// GLSL port of the line-segment vertex stage: the unit square is stretched
// along pos_a->pos_b and widened perpendicular by thickness. Same y-down NDC
// note as quad.vert. 64-byte LineSegment instance layout.
#version 450

const vec2 UNIT[6] = vec2[](
    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
    vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0));

layout(push_constant) uniform Viewport {
    vec2 viewport_size;
    vec2 rot;
} pc;

struct LineSegment {
    vec2 pos_a;
    vec2 pos_b;
    vec4 color;
    vec4 clip_bounds;
    float thickness;
    float pad0;
    vec2 pad1;
};

layout(set = 0, binding = 0, std430) readonly buffer Lines {
    LineSegment segs[];
};

layout(location = 0) out vec4 v_color;
layout(location = 1) out vec2 v_pixel_pos;
layout(location = 2) flat out vec2 v_pos_a;
layout(location = 3) flat out vec2 v_pos_b;
layout(location = 4) flat out float v_half_thick;
layout(location = 5) flat out float v_soft;

// How far, in drawing units, a soft line's quad reaches past its stroke.
const float LINE_AA_PAD = 1.0;

#ifdef FRAGMENT_CLIP
layout(location = 8) out vec2 v_clip_pixel_pos;
layout(location = 9) flat out vec4 v_clip_bounds;

out gl_PerVertex {
    vec4 gl_Position;
};
#else
out gl_PerVertex {
    vec4 gl_Position;
    float gl_ClipDistance[4];
};
#endif

void main() {
    vec2 unit_pos = UNIT[gl_VertexIndex];
    LineSegment seg = segs[gl_InstanceIndex];

    vec2 dir = seg.pos_b - seg.pos_a;
    float len = length(dir);
    vec2 norm_dir = len > 0.0 ? dir / len : vec2(1.0, 0.0);
    vec2 perp = vec2(-norm_dir.y, norm_dir.x);
    float half_thick = seg.thickness * 0.5;
    // A slanted segment is drawn as a capsule with a soft edge (see line.frag), so the quad
    // grows past the stroke. Axis-aligned ones stay hard-edged so a 1-unit line on a pixel
    // boundary doesn't blur over two rows.
    bool soft = abs(dir.x) > 0.001 && abs(dir.y) > 0.001;
    float reach = soft ? half_thick + LINE_AA_PAD : 0.0;
    float across = half_thick + (soft ? LINE_AA_PAD : 0.0);

    vec2 along = mix(seg.pos_a - norm_dir * reach, seg.pos_b + norm_dir * reach, unit_pos.x);
    float side = unit_pos.y * 2.0 - 1.0;
    vec2 pixel_pos = along + perp * side * across;

    vec2 ndc = (pixel_pos / pc.viewport_size) * 2.0 - 1.0;
    ndc = vec2(ndc.x * pc.rot.x - ndc.y * pc.rot.y,
               ndc.x * pc.rot.y + ndc.y * pc.rot.x);
    gl_Position = vec4(ndc, 0.0, 1.0);

#ifdef FRAGMENT_CLIP
    v_clip_pixel_pos = pixel_pos;
    v_clip_bounds = seg.clip_bounds;
#else
    gl_ClipDistance[0] = pixel_pos.x - seg.clip_bounds.x;
    gl_ClipDistance[1] = seg.clip_bounds.x + seg.clip_bounds.z - pixel_pos.x;
    gl_ClipDistance[2] = pixel_pos.y - seg.clip_bounds.y;
    gl_ClipDistance[3] = seg.clip_bounds.y + seg.clip_bounds.w - pixel_pos.y;
#endif

    v_color = seg.color;
    v_pixel_pos = pixel_pos;
    v_pos_a = seg.pos_a;
    v_pos_b = seg.pos_b;
    v_half_thick = half_thick;
    v_soft = soft ? 1.0 : 0.0;
}
