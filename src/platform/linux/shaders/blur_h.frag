// Separable Gaussian, horizontal pass (see shaders.hlsl blur_axis): static
// radius so the loop unrolls; texel is 1/size in pixels, sigma in pixels.
// It also shrinks the image: each output pixel covers a block of source pixels,
// so every tap averages four samples, prefilter apart vertically and a quarter
// tap apart horizontally, or the pixels between them would drop out and thin
// lines would blur unevenly.
#version 450

layout(push_constant) uniform BlurParams {
    vec2 texel;
    float sigma;
    float prefilter;
} pc;

layout(set = 0, binding = 0) uniform sampler2D blit_tex;

layout(location = 0) in vec2 v_uv;

layout(location = 0) out vec4 out_color;

const int BLUR_RADIUS = 24;

void main() {
    float two_sigma_sq = 2.0 * pc.sigma * pc.sigma;
    vec4 sum = vec4(0.0);
    float weight_sum = 0.0;
    for (int i = -BLUR_RADIUS; i <= BLUR_RADIUS; i++) {
        float w = exp(-float(i * i) / two_sigma_sq);
        vec2 uv = v_uv + vec2(1.0, 0.0) * pc.texel * float(i);
        vec2 dy = vec2(0.0, pc.prefilter);
        vec2 dx = vec2(pc.texel.x * 0.25, 0.0);
        vec4 block = texture(blit_tex, uv - dx - dy) + texture(blit_tex, uv + dx - dy)
            + texture(blit_tex, uv - dx + dy) + texture(blit_tex, uv + dx + dy);
        sum += block * (0.25 * w);
        weight_sum += w;
    }
    out_color = sum / weight_sum;
}
