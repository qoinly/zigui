const QUAD_BYTES = 128;

const BLEND = {
  color: { srcFactor: "src-alpha", dstFactor: "one-minus-src-alpha" },
  alpha: { srcFactor: "one", dstFactor: "one-minus-src-alpha" },
};

async function openDevice() {
  const adapter = await navigator.gpu?.requestAdapter();
  if (!adapter) throw new Error("this browser has no WebGPU");
  return adapter.requestDevice();
}

// Resolves to the app's exports; `lost` is called when the GPU goes away, after which nothing
// more is drawn until the page loads again.
export async function load(canvas, url, lost) {
  const device = await openDevice();
  const format = navigator.gpu.getPreferredCanvasFormat();
  const context = canvas.getContext("webgpu");
  context.configure({ device, format, alphaMode: "opaque" });

  const viewport = device.createBuffer({
    size: 16,
    usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
  });
  let memory;
  let pipeline;
  let quads;
  let quadsBound;
  let quadsUsed = 0;
  let encoder;
  let pass;

  function fitQuads(count) {
    const size = Math.max(count, 1024) * QUAD_BYTES;
    if (quads && quads.size >= size) return;
    quads?.destroy();
    quads = device.createBuffer({
      size: 2 ** Math.ceil(Math.log2(size)),
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    quadsBound = device.createBindGroup({
      layout: pipeline.getBindGroupLayout(0),
      entries: [
        { binding: 0, resource: { buffer: viewport } },
        { binding: 1, resource: { buffer: quads } },
      ],
    });
  }

  // Setting a canvas size clears it, so it waits for the frame that fills it again.
  function fitCanvas(width, height, scale) {
    const pixels = (points) => Math.max(Math.round(points * scale), 1);
    if (canvas.width !== pixels(width)) canvas.width = pixels(width);
    if (canvas.height !== pixels(height)) canvas.height = pixels(height);
    const points = new Float32Array([canvas.width / scale, canvas.height / scale]);
    device.queue.writeBuffer(viewport, 0, points);
  }

  const zigui = {
    now_ms: () => performance.now(),

    create_quad_pipeline(wgsl, length) {
      const code = new TextDecoder().decode(new Uint8Array(memory.buffer, wgsl, length));
      const module = device.createShaderModule({ code });
      pipeline = device.createRenderPipeline({
        layout: "auto",
        vertex: { module },
        fragment: { module, targets: [{ format, blend: BLEND }] },
      });
      quads?.destroy();
      quads = undefined;
    },

    begin_frame(r, g, b, width, height, scale, quadsMax) {
      fitCanvas(width, height, scale);
      fitQuads(quadsMax);
      quadsUsed = 0;
      encoder = device.createCommandEncoder();
      pass = encoder.beginRenderPass({
        colorAttachments: [{
          view: context.getCurrentTexture().createView(),
          clearValue: { r, g, b, a: 1 },
          loadOp: "clear",
          storeOp: "store",
        }],
      });
    },

    draw_quads(from, count) {
      const at = quadsUsed * QUAD_BYTES;
      device.queue.writeBuffer(quads, at, memory.buffer, from, count * QUAD_BYTES);
      pass.setPipeline(pipeline);
      pass.setBindGroup(0, quadsBound);
      pass.draw(6, count, 0, quadsUsed);
      quadsUsed += count;
    },

    end_frame() {
      pass.end();
      device.queue.submit([encoder.finish()]);
    },
  };

  const { instance } = await WebAssembly.instantiateStreaming(fetch(url), { zigui });
  const app = instance.exports;
  memory = app.memory;
  run(device, canvas, app, lost);
  return app;
}

// Without a CSS size a canvas is laid out by its pixels, so each frame would grow it.
function keepLayoutSize(canvas) {
  const { width, height, style } = canvas;
  // Loaded before, with the size it had then.
  if (style.contain) return;
  style.contain = "size";
  style.containIntrinsicSize = `${width}px ${height}px`;
  const own = getComputedStyle(canvas).aspectRatio;
  if (own.startsWith("auto")) style.aspectRatio = `${width} / ${height}`;
}

function run(device, canvas, app, lost) {
  const max = device.limits.maxTextureDimension2D;
  let ratio;
  let next;

  function resize(width, height) {
    ratio = devicePixelRatio;
    app.zigui_resize(width, height, Math.min(ratio, max / width, max / height));
  }

  // Drawn here as well: this runs after the frame callback, so the browser would otherwise
  // show the last frame stretched to the new size.
  const observer = new ResizeObserver(([{ contentRect, devicePixelContentBoxSize: box }]) => {
    const width = box ? box[0].inlineSize / devicePixelRatio : contentRect.width;
    const height = box ? box[0].blockSize / devicePixelRatio : contentRect.height;
    resize(width, height);
    app.zigui_frame();
  });

  // Zoom changes the ratio but not the box in device pixels, and a canvas already observed is
  // only reported when its box changes.
  function observe() {
    ratio = devicePixelRatio;
    observer.unobserve(canvas);
    try {
      observer.observe(canvas, { box: "device-pixel-content-box" });
    } catch {
      observer.observe(canvas);
    }
  }

  function frame() {
    next = requestAnimationFrame(frame);
    if (ratio !== devicePixelRatio) observe();
    app.zigui_frame();
  }

  device.lost.then(({ message }) => {
    observer.disconnect();
    cancelAnimationFrame(next);
    lost?.(message);
  });
  keepLayoutSize(canvas);
  resize(canvas.clientWidth, canvas.clientHeight);
  observe();
  frame();
}
