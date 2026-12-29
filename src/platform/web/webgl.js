// Draws for host.js in a browser that has WebGL 2 but no WebGPU.

// One for each of the app's Batch, in its order: the shaders of the .wgsl files, with the fields
// of an instance as vertex attributes, four floats each, under the names that `fields` gives them.
// `place` tells where a corner is, in points, and `paint` its color.
const SHADERS = [
  {
    fields: "bounds background corner_radii border_color border_widths transform clip_bounds dash",
    place: `
      vec2 place(vec2 unit) {
        vec2 offset = unit - 0.5;
        vec2 scaled = offset * in_transform.yz;
        float cos_r = cos(in_transform.x);
        float sin_r = sin(in_transform.x);
        vec2 rotated = vec2(scaled.x * cos_r - scaled.y * sin_r,
          scaled.x * sin_r + scaled.y * cos_r);
        center_pos = offset * in_bounds.zw;
        return in_bounds.xy + in_bounds.zw * 0.5 + rotated * in_bounds.zw;
      }`,
    paint: `
      float corner_radius(vec2 pos) {
        vec2 side = pos.x < 0.0 ? corner_radii.xz : corner_radii.yw;
        return pos.y < 0.0 ? side.x : side.y;
      }
      float border_width(vec2 pos) {
        if (abs(pos.y) > abs(pos.x)) return pos.y < 0.0 ? border_widths.x : border_widths.z;
        return pos.x > 0.0 ? border_widths.y : border_widths.w;
      }
      float perimeter_at(vec2 pos, float w, float h) {
        if (abs(pos.y) * w >= abs(pos.x) * h) {
          if (pos.y >= 0.0) return w + 2.0 * h + (w - pos.x);
          return pos.x >= 0.0 ? pos.x : 4.0 * (w + h) + pos.x;
        }
        if (pos.x > 0.0) return w + (pos.y + h);
        return 3.0 * w + 2.0 * h + (h - pos.y);
      }
      float dash_cover(float at, float at_width) {
        float period = dash.x + dash.y;
        float duty = dash.x / period;
        float edge = max(at_width / period, 0.001);
        return 1.0 - smoothstep(duty - edge, duty + edge, fract(at / period));
      }
      vec4 paint() {
        vec2 half_size = bounds.zw * 0.5;
        float edge_at = perimeter_at(center_pos, half_size.x, half_size.y);
        float edge_at_width = fwidth(edge_at);
        float radius = corner_radius(center_pos);
        float soft = dash.z;
        if (soft > 0.0) {
          vec2 shape = max(half_size - soft, vec2(0.0));
          float shadow = box_sdf(center_pos, shape, radius);
          float box = box_sdf(center_pos + vec2(0.0, dash.w), shape, radius);
          float cover = (1.0 - smoothstep(-soft, soft, shadow)) * smoothstep(-0.5, 0.5, box);
          return vec4(background.rgb, background.a * cover);
        }
        float cover = 1.0 - smoothstep(-0.5, 0.5, box_sdf(center_pos, half_size, radius));
        if (dot(border_widths, vec4(1.0)) <= 0.0) {
          return vec4(background.rgb, background.a * cover);
        }
        float width = border_width(center_pos);
        vec2 inner_size = max(half_size - width, vec2(0.0));
        float inner = box_sdf(center_pos, inner_size, max(radius - width, 0.0));
        float border = smoothstep(-0.5, 0.5, inner);
        if (dash.x > 0.0) border *= dash_cover(edge_at, edge_at_width);
        vec4 color = mix(background, border_color, border);
        return vec4(color.rgb, color.a * cover);
      }`,
  },
  {
    fields: "bounds uv_bounds color clip_bounds",
    place: `
      vec2 place(vec2 unit) {
        uv = in_uv_bounds.xy + unit * in_uv_bounds.zw;
        return in_bounds.xy + unit * in_bounds.zw;
      }`,
    paint: `
      vec4 paint() {
        return vec4(color.rgb, color.a * textureLod(pixels, uv, 0.0).r);
      }`,
  },
  {
    fields: "bounds uv_bounds clip_bounds",
    place: `
      vec2 place(vec2 unit) {
        uv = in_uv_bounds.xy + unit * in_uv_bounds.zw;
        return in_bounds.xy + unit * in_bounds.zw;
      }`,
    paint: `
      vec4 paint() {
        return textureLod(pixels, uv, 0.0);
      }`,
  },
  {
    fields: "ends color clip_bounds thickness",
    place: `
      vec2 place(vec2 unit) {
        vec2 dir = in_ends.zw - in_ends.xy;
        float len = length(dir);
        vec2 along = len > 0.0 ? dir / max(len, 0.0001) : vec2(1.0, 0.0);
        float half_thick = in_thickness.x * 0.5;
        bool soft = abs(dir.x) > 0.001 && abs(dir.y) > 0.001;
        float reach = soft ? half_thick + 1.0 : 0.0;
        float across = half_thick + (soft ? 1.0 : 0.0);
        vec2 center = mix(in_ends.xy - along * reach, in_ends.zw + along * reach, unit.x);
        return center + vec2(-along.y, along.x) * (unit.y * 2.0 - 1.0) * across;
      }`,
    paint: `
      vec4 paint() {
        vec2 from_a = pixel_pos - ends.xy;
        vec2 dir = ends.zw - ends.xy;
        float at = clamp(dot(from_a, dir) / max(dot(dir, dir), 0.0001), 0.0, 1.0);
        float off = length(from_a - dir * at);
        float edge = max(fwidth(off), 0.0001) * 0.5;
        float half_thick = thickness.x * 0.5;
        bool soft = abs(dir.x) > 0.001 && abs(dir.y) > 0.001;
        float cover = 1.0 - smoothstep(half_thick - edge, half_thick + edge, off);
        return vec4(color.rgb, color.a * (soft ? cover : 1.0));
      }`,
  },
  {
    fields: "ends color clip_bounds fade",
    place: `
      vec2 place(vec2 unit) {
        vec2 top = mix(in_ends.xy, in_ends.zw, unit.x);
        return vec2(top.x, mix(top.y, in_fade.x, unit.y));
      }`,
    paint: `
      vec4 paint() {
        float baseline = fade.x;
        bool is_a_far = abs(ends.y - baseline) > abs(ends.w - baseline);
        float top = fade.z < 1e30 ? fade.z : is_a_far ? ends.y : ends.w;
        float span = baseline - top;
        float at = abs(span) > 0.001 ? clamp((pixel_pos.y - top) / span, 0.0, 1.0) : 0.0;
        return vec4(color.rgb, color.a * mix(1.0, 1.0 - fade.y, at));
      }`,
  },
  {
    fields: "fill_color track_color clip_bounds bounds arc",
    place: `
      vec2 place(vec2 unit) {
        center_pos = (unit - 0.5) * in_bounds.zw;
        return in_bounds.xy + unit * in_bounds.zw;
      }`,
    paint: `
      vec4 paint() {
        float outer = min(bounds.z, bounds.w) * 0.5;
        float inner = outer * clamp(arc.y, 0.0, 1.0);
        float off = length(center_pos);
        float cover = (1.0 - smoothstep(outer - 0.5, outer + 0.5, off))
          * smoothstep(inner - 0.5, inner + 0.5, off);
        float angle = atan(center_pos.y, center_pos.x) - radians(arc.z);
        vec4 color = fract(angle / 6.283185307) < arc.x ? fill_color : track_color;
        return vec4(color.rgb, color.a * cover);
      }`,
  },
  {
    fields: "bounds clip_bounds opacity",
    place: `
      vec2 place(vec2 unit) {
        uv = unit;
        return in_bounds.xy + unit * in_bounds.zw;
      }`,
    // WebGL takes no pixels that start with blue, so red and blue are swapped here.
    paint: `
      vec4 paint() {
        vec4 color = textureLod(pixels, uv, 0.0).bgra;
        return vec4(color.rgb, color.a * opacity.x);
      }`,
  },
  {
    fields: "bounds look",
    place: `
      vec2 place(vec2 unit) {
        center_pos = (unit - 0.5) * in_bounds.zw;
        vec2 pos = in_bounds.xy + unit * in_bounds.zw;
        uv = pos / viewport_size;
        return pos;
      }`,
    paint: `
      vec4 paint() {
        vec2 half_size = bounds.zw * 0.5;
        float corner = min(look.x, min(half_size.x, half_size.y));
        float edge = box_sdf(center_pos, half_size, corner);
        float cover = clamp(0.5 - edge / max(fwidth(edge), 0.0001), 0.0, 1.0);
        return vec4(textureLod(pixels, uv, 0.0).rgb, cover * look.y);
      }`,
  },
  {
    fields: "blur",
    place: `
      vec2 place(vec2 unit) {
        uv = unit;
        return unit * viewport_size;
      }`,
    paint: `
      vec4 paint() {
        vec2 down = vec2(0.0, blur.z);
        vec2 right = vec2(blur.x * 0.25, 0.0);
        vec3 sum = vec3(0.0);
        float weights = 0.0;
        for (int i = -24; i <= 24; i += 1) {
          float at = float(i);
          float weight = exp(-at * at / (2.0 * blur.y * blur.y));
          vec2 mid = uv + vec2(blur.x * at, 0.0);
          vec3 block = textureLod(pixels, mid - right - down, 0.0).rgb
            + textureLod(pixels, mid + right - down, 0.0).rgb
            + textureLod(pixels, mid - right + down, 0.0).rgb
            + textureLod(pixels, mid + right + down, 0.0).rgb;
          sum += block * 0.25 * weight;
          weights += weight;
        }
        return vec4(sum / weights, 1.0);
      }`,
  },
  {
    fields: "blur",
    place: `
      vec2 place(vec2 unit) {
        uv = unit;
        return unit * viewport_size;
      }`,
    paint: `
      vec4 paint() {
        vec3 sum = vec3(0.0);
        float weights = 0.0;
        for (int i = -24; i <= 24; i += 1) {
          float at = float(i);
          float weight = exp(-at * at / (2.0 * blur.y * blur.y));
          sum += textureLod(pixels, uv + vec2(0.0, blur.x * at), 0.0).rgb * weight;
          weights += weight;
        }
        return vec4(sum / weights, 1.0);
      }`,
  },
];

// What a WebGPU device has, and the least that the app's glyphs take.
const SIDE_MAX = 8192;
const SIDE_MIN = 4096;

const HEAD = `#version 300 es
  precision highp float;
  precision highp int;
`;

// The bits are the corners of two triangles. A texture is drawn to upside down, so that its first
// row is the top one, as in a texture that is written. `rows` is that and a nudge: a pixel whose
// centre is on an edge belongs to the shape below it, but on the canvas some browsers give it to
// the one above.
function vertexCode({ place }, fields) {
  return `${HEAD}
    uniform vec2 viewport_size;
    uniform vec2 rows;
    ${fields.map((name, at) => `layout(location = ${at}) in vec4 in_${name};`).join("\n")}
    ${fields.map((name) => `flat out vec4 ${name};`).join("\n")}
    out vec2 pixel_pos;
    out vec2 center_pos;
    out vec2 uv;
    ${place}
    void main() {
      vec2 unit = vec2((0x32 >> gl_VertexID) & 1, (0x2c >> gl_VertexID) & 1);
      center_pos = vec2(0.0);
      uv = vec2(0.0);
      pixel_pos = place(unit);
      vec2 ndc = pixel_pos / viewport_size * 2.0 - 1.0;
      gl_Position = vec4(ndc.x, rows.y - ndc.y * rows.x, 0.0, 1.0);
      ${fields.map((name) => `${name} = in_${name};`).join("\n")}
    }`;
}

function fragmentCode({ paint }, fields) {
  const clip = `if (any(lessThan(pixel_pos, clip_bounds.xy))
    || any(greaterThanEqual(pixel_pos, clip_bounds.xy + clip_bounds.zw))) painted = vec4(0.0);`;
  return `${HEAD}
    uniform sampler2D pixels;
    ${fields.map((name) => `flat in vec4 ${name};`).join("\n")}
    in vec2 pixel_pos;
    in vec2 center_pos;
    in vec2 uv;
    out vec4 painted;
    float box_sdf(vec2 pos, vec2 half_size, float radius) {
      vec2 d = abs(pos) - half_size + radius;
      return length(max(d, vec2(0.0))) + min(max(d.x, d.y), 0.0) - radius;
    }
    ${paint}
    void main() {
      painted = paint();
      ${fields.includes("clip_bounds") ? clip : ""}
    }`;
}

function buildProgram(gl, shader) {
  const fields = shader.fields.split(" ");
  const program = gl.createProgram();
  const parts = [
    [gl.VERTEX_SHADER, vertexCode(shader, fields)],
    [gl.FRAGMENT_SHADER, fragmentCode(shader, fields)],
  ].map(([type, code]) => {
    const part = gl.createShader(type);
    gl.shaderSource(part, code);
    gl.compileShader(part);
    gl.attachShader(program, part);
    return part;
  });
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS) && !gl.isContextLost()) {
    const logs = parts.map((part) => gl.getShaderInfoLog(part));
    throw new Error(`zigui: ${gl.getProgramInfoLog(program)} ${logs.join(" ")}`);
  }
  for (const part of parts) gl.deleteShader(part);
  return program;
}

// What host.js asks of a GPU, as its `openWebgpu` gives it.
export function openWebgl(canvas) {
  const gl = canvas.getContext("webgl2", { alpha: false, antialias: false, depth: false });
  if (!gl || gl.isContextLost()) throw new Error("this browser has neither WebGPU nor WebGL 2");
  const sideMax = Math.min(
    SIDE_MAX,
    gl.getParameter(gl.MAX_TEXTURE_SIZE),
    ...gl.getParameter(gl.MAX_VIEWPORT_DIMS),
  );
  if (sideMax < SIDE_MIN) throw new Error("the textures of this browser's WebGL 2 are too small");
  return {
    sideMax,
    lost: new Promise((resolve) => {
      canvas.addEventListener("webglcontextlost", ({ statusMessage }) => {
        resolve(statusMessage || "the browser took back the WebGL context");
      });
    }),
    imports: (bytes) => glImports(gl, sideMax, bytes),
    close: () => gl.getExtension("WEBGL_lose_context")?.loseContext(),
  };
}

function glImports(gl, sideMax, bytes) {
  // In the order of the app's Format.
  const formats = [
    [gl.R8, gl.RED, 1], [gl.RGBA8, gl.RGBA, 4], [gl.RGBA8, gl.RGBA, 4], [gl.RGBA8, gl.RGBA, 4],
  ];
  const batches = [];
  const textures = new Map();
  const viewport = [1, 1];
  const rows = [1, 0];
  let inUse;

  gl.enable(gl.BLEND);
  gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
  // Direct3D and Metal take a flat value from the first corner, and it costs them to take another.
  const provoking = gl.getExtension("WEBGL_provoking_vertex");
  provoking?.provokingVertexWEBGL(provoking.FIRST_VERTEX_CONVENTION_WEBGL);

  function destroyTexture(id) {
    const texture = textures.get(id);
    if (!texture) return;
    gl.deleteTexture(texture.handle);
    gl.deleteFramebuffer(texture.frame);
    textures.delete(id);
  }

  function destroyBatch(batch) {
    if (!batch) return;
    gl.deleteProgram(batch.program);
    gl.deleteVertexArray(batch.fields);
    gl.deleteBuffer(batch.buffer);
  }

  function frameOf(texture) {
    if (texture.frame) return texture.frame;
    texture.frame = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, texture.frame);
    const { FRAMEBUFFER, COLOR_ATTACHMENT0, TEXTURE_2D } = gl;
    gl.framebufferTexture2D(FRAMEBUFFER, COLOR_ATTACHMENT0, TEXTURE_2D, texture.handle, 0);
    return texture.frame;
  }

  function use(batch) {
    if (inUse === batch) return;
    inUse = batch;
    gl.useProgram(batch.program);
    gl.bindVertexArray(batch.fields);
    gl.bindBuffer(gl.ARRAY_BUFFER, batch.buffer);
    gl.uniform2f(batch.viewport, ...viewport);
    gl.uniform2f(batch.rows, ...rows);
  }

  return {
    create_pipeline(index, _wgsl, _length, stride, isTextured) {
      const program = buildProgram(gl, SHADERS[index]);
      const fields = gl.createVertexArray();
      gl.bindVertexArray(fields);
      const sizes = [];
      for (let left = stride / 4; left > 0; left -= 4) sizes.push(Math.min(left, 4));
      sizes.forEach((_, at) => {
        gl.enableVertexAttribArray(at);
        gl.vertexAttribDivisor(at, 1);
      });
      destroyBatch(batches[index]);
      batches[index] = {
        program,
        fields,
        sizes,
        stride,
        isTextured,
        buffer: gl.createBuffer(),
        viewport: gl.getUniformLocation(program, "viewport_size"),
        rows: gl.getUniformLocation(program, "rows"),
        used: 0,
      };
      inUse = undefined;
    },

    create_texture(id, format, width, height) {
      destroyTexture(id);
      if (Math.max(width, height) > sideMax) {
        console.warn(`zigui: no texture of ${width}x${height}, ${sideMax} is the longest side`);
        return;
      }
      const [inner, outer, size] = formats[format];
      const texture = { handle: gl.createTexture(), outer, size, width, height };
      textures.set(id, texture);
      gl.bindTexture(gl.TEXTURE_2D, texture.handle);
      gl.texStorage2D(gl.TEXTURE_2D, 1, inner, width, height);
      if (gl.getError() === gl.OUT_OF_MEMORY) {
        console.warn(`zigui: no room on the GPU for ${width}x${height} pixels`);
        destroyTexture(id);
        return;
      }
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    },

    write_texture(id, x, y, width, height, pixels) {
      const texture = textures.get(id);
      if (!texture) return;
      const { handle, outer, size } = texture;
      const from = bytes(pixels, width * height * size);
      gl.bindTexture(gl.TEXTURE_2D, handle);
      gl.texSubImage2D(gl.TEXTURE_2D, 0, x, y, width, height, outer, gl.UNSIGNED_BYTE, from);
    },

    destroy_texture: destroyTexture,

    begin_frame(width, height, scale, counts) {
      if (gl.canvas.width !== width) gl.canvas.width = width;
      if (gl.canvas.height !== height) gl.canvas.height = height;
      viewport[0] = width / scale;
      viewport[1] = height / scale;
      const { buffer, byteOffset } = bytes(counts, batches.length * 4);
      const instances = new Uint32Array(buffer, byteOffset, batches.length);
      batches.forEach((batch, index) => {
        batch.used = 0;
        if (instances[index] === 0) return;
        // New storage each time, as the GPU may still read what the last frame wrote.
        gl.bindBuffer(gl.ARRAY_BUFFER, batch.buffer);
        gl.bufferData(gl.ARRAY_BUFFER, instances[index] * batch.stride, gl.STREAM_DRAW);
      });
    },

    begin_pass(target, r, g, b) {
      const texture = textures.get(target);
      gl.bindFramebuffer(gl.FRAMEBUFFER, texture ? frameOf(texture) : null);
      // The browser may give the canvas fewer pixels than it asked for.
      if (texture) gl.viewport(0, 0, texture.width, texture.height);
      else gl.viewport(0, 0, gl.drawingBufferWidth, gl.drawingBufferHeight);
      rows[0] = texture ? -1 : 1;
      // The step that nearly every GPU places a corner by, 1/256 of a pixel.
      rows[1] = texture ? 0 : 2 / 256 / gl.drawingBufferHeight;
      inUse = undefined;
      gl.clearColor(r, g, b, 1);
      gl.clear(gl.COLOR_BUFFER_BIT);
    },

    draw(index, from, count, id) {
      const batch = batches[index];
      const { stride, sizes, isTextured } = batch;
      const texture = isTextured && textures.get(id);
      if (isTextured && !texture) return;
      use(batch);
      if (texture) gl.bindTexture(gl.TEXTURE_2D, texture.handle);
      const start = batch.used * stride;
      gl.bufferSubData(gl.ARRAY_BUFFER, start, bytes(from, count * stride));
      sizes.forEach((size, at) => {
        gl.vertexAttribPointer(at, size, gl.FLOAT, false, stride, start + at * 16);
      });
      gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
      batch.used += count;
    },

    end_pass() {},

    end_frame() {},
  };
}
