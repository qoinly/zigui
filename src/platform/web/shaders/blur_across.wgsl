struct Blur {
    // The distance between taps, in uv.
    step: f32,
    // In taps.
    sigma: f32,
    spread: f32,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
    @location(1) @interpolate(flat) step: f32,
    @location(2) @interpolate(flat) sigma: f32,
    @location(3) @interpolate(flat) spread: f32,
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
    out.spread = blurs[index].spread;
    return out;
}

fn sample(uv: vec2f) -> vec3f {
    return textureSampleLevel(sharp, sharp_sampler, uv, 0.0).rgb;
}

// Each pixel made covers a block of the larger picture, so every tap takes four samples spread over
// it: thin lines between the taps would drop out otherwise.
@fragment
fn fragment(in: Varyings) -> @location(0) vec4f {
    let down = vec2f(0.0, in.spread);
    let right = vec2f(in.step * 0.25, 0.0);
    var sum = vec3f(0.0);
    var weights = 0.0;
    for (var i = -TAPS; i <= TAPS; i += 1) {
        let at = f32(i);
        let weight = exp(-at * at / (2.0 * in.sigma * in.sigma));
        let uv = in.uv + vec2f(in.step * at, 0.0);
        let block = sample(uv - right - down) + sample(uv + right - down)
            + sample(uv - right + down) + sample(uv + right + down);
        sum += block * 0.25 * weight;
        weights += weight;
    }
    return vec4f(sum / weights, 1.0);
}
