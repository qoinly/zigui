struct Blur {
    // The distance between taps, in uv.
    step: f32,
    // In taps.
    sigma: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
    @location(1) @interpolate(flat) step: f32,
    @location(2) @interpolate(flat) sigma: f32,
}

@group(0) @binding(1) var<storage, read> blurs: array<Blur>;
@group(0) @binding(2) var sharp: texture_2d<f32>;
@group(0) @binding(3) var sharp_sampler: sampler;

const UNIT = array(vec2f(0, 0), vec2f(1, 0), vec2f(0, 1), vec2f(0, 1), vec2f(1, 0), vec2f(1, 1));
const TAPS = 24;

@vertex
fn vertex(@builtin(vertex_index) corner: u32, @builtin(instance_index) index: u32) -> Varyings {
    let uv = UNIT[corner];
    var out: Varyings;
    out.position = vec4f(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    out.uv = uv;
    out.step = blurs[index].step;
    out.sigma = blurs[index].sigma;
    return out;
}

fn sample(uv: vec2f) -> vec3f {
    return textureSampleLevel(sharp, sharp_sampler, uv, 0.0).rgb;
}

@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    var sum = vec3f(0.0);
    var weights = 0.0;
    for (var i = -TAPS; i <= TAPS; i += 1) {
        let at = f32(i);
        let weight = exp(-at * at / (2.0 * in.sigma * in.sigma));
        sum += sample(in.uv + vec2f(0.0, in.step * at)) * weight;
        weights += weight;
    }
    return vec4f(sum / weights, 1.0);
}
