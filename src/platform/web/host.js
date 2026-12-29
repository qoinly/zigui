const BLEND = {
  color: { srcFactor: "src-alpha", dstFactor: "one-minus-src-alpha" },
  alpha: { srcFactor: "one", dstFactor: "one-minus-src-alpha" },
};

// Chromium measures larger text only to 1/64 of its size.
const INK_SIZE = 256;
// No emoji is made of this color alone, as some are of white.
const INK_COLOR = "#f0f";
const INKS_MAX = 1024;

// In the order of the app's CursorKind.
const CURSORS = ["default", "col-resize", "row-resize", "text"];
// What a browser scrolls for a wheel that counts in lines.
const LINE_POINTS = 16;

async function openDevice() {
  const adapter = await navigator.gpu?.requestAdapter();
  if (!adapter) throw new Error("this browser has no WebGPU");
  return adapter.requestDevice();
}

function gpuImports(device, canvas, bytes) {
  const format = navigator.gpu.getPreferredCanvasFormat();
  const context = canvas.getContext("webgpu");
  context.configure({ device, format, alphaMode: "opaque" });

  const viewport = device.createBuffer({
    size: 16,
    usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
  });
  const sampler = device.createSampler({ magFilter: "linear", minFilter: "linear" });
  const quads = { stride: 128, floor: 1024, used: 0 };
  const sprites = { stride: 64, floor: 4096, used: 0 };
  const batches = [quads, sprites];
  let atlas;
  let encoder;
  let pass;

  function fitBatch(batch, count) {
    batch.used = 0;
    const size = Math.max(count, batch.floor) * batch.stride;
    if (batch.buffer && batch.buffer.size >= size) return;
    batch.buffer?.destroy();
    batch.buffer = device.createBuffer({
      size: 2 ** Math.ceil(Math.log2(size)),
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    batch.group = undefined;
  }

  function groupOf(batch) {
    if (batch.group) return batch.group;
    const resources = [{ buffer: viewport }, { buffer: batch.buffer }];
    if (batch === sprites) resources.push(atlas.createView(), sampler);
    batch.group = device.createBindGroup({
      layout: batch.pipeline.getBindGroupLayout(0),
      entries: resources.map((resource, binding) => ({ binding, resource })),
    });
    return batch.group;
  }

  // Setting a canvas size clears it, so it waits for the frame that fills it again.
  function fitCanvas(width, height, scale) {
    const pixels = (points) => Math.max(Math.round(points * scale), 1);
    if (canvas.width !== pixels(width)) canvas.width = pixels(width);
    if (canvas.height !== pixels(height)) canvas.height = pixels(height);
    const points = new Float32Array([canvas.width / scale, canvas.height / scale]);
    device.queue.writeBuffer(viewport, 0, points);
  }

  return {
    create_pipeline(index, wgsl, length) {
      const code = new TextDecoder().decode(bytes(wgsl, length));
      const module = device.createShaderModule({ code });
      batches[index].pipeline = device.createRenderPipeline({
        layout: "auto",
        vertex: { module },
        fragment: { module, targets: [{ format, blend: BLEND }] },
      });
      batches[index].group = undefined;
    },

    begin_frame(r, g, b, width, height, scale, quadsMax, spritesMax) {
      fitCanvas(width, height, scale);
      fitBatch(quads, quadsMax);
      fitBatch(sprites, spritesMax);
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

    draw(index, from, count) {
      const batch = batches[index];
      const at = batch.used * batch.stride;
      device.queue.writeBuffer(batch.buffer, at, bytes(from, count * batch.stride));
      pass.setPipeline(batch.pipeline);
      pass.setBindGroup(0, groupOf(batch));
      pass.draw(6, count, 0, batch.used);
      batch.used += count;
    },

    end_frame() {
      pass.end();
      device.queue.submit([encoder.finish()]);
    },

    create_atlas(size) {
      atlas?.destroy();
      atlas = device.createTexture({
        size: [size, size],
        format: "r8unorm",
        usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
      });
      sprites.group = undefined;
    },

    write_atlas(x, y, width, height, pixels) {
      const to = { texture: atlas, origin: [x, y] };
      const layout = { bytesPerRow: width };
      device.queue.writeTexture(to, bytes(pixels, width * height), layout, [width, height]);
    },
  };
}

function textImports(bytes) {
  const context = new OffscreenCanvas(64, 64).getContext("2d", { willReadFrequently: true });
  const fonts = [];
  let glyph;

  function setFont(font, size) {
    const { family, weight } = fonts[font];
    context.font = `${weight} ${size}px ${family}`;
    // Otherwise advances are rounded to whole pixels at some sizes.
    context.textRendering = "geometricPrecision";
    // A canvas takes the page's direction, and right to left would draw left of the pen.
    context.direction = "ltr";
  }

  // Bounds come back in whole pixels, too coarse to center text by at its own size.
  function inkOf(font, text) {
    const { inks } = fonts[font];
    let ink = inks.get(text);
    if (ink) return ink;
    setFont(font, INK_SIZE);
    const box = context.measureText(text);
    ink = {
      ascent: box.actualBoundingBoxAscent / INK_SIZE,
      descent: box.actualBoundingBoxDescent / INK_SIZE,
      lineAscent: box.fontBoundingBoxAscent / INK_SIZE,
      lineDescent: box.fontBoundingBoxDescent / INK_SIZE,
    };
    if (inks.size === INKS_MAX) inks.clear();
    inks.set(text, ink);
    return ink;
  }

  const write = (Type, at, values) => {
    const { buffer, byteOffset } = bytes(at, values.length * 4);
    new Type(buffer, byteOffset, values.length).set(values);
  };

  // Ink is INK_COLOR unless the font has colors of its own. Not compared exactly: some browsers
  // add noise to the pixels a page reads, and faint pixels are rounded.
  function isColored(rgba) {
    for (let i = 0; i < rgba.length; i += 4) {
      const off = Math.max(255 - rgba[i], rgba[i + 1], 255 - rgba[i + 2]);
      if (rgba[i + 3] > 127 && off > 31) return true;
    }
    return false;
  }

  function alphaOf(rgba) {
    const alpha = new Uint8Array(rgba.length / 4);
    for (let i = 0; i < alpha.length; i += 1) alpha[i] = rgba[i * 4 + 3];
    return alpha;
  }

  return {
    add_font(at, length, weight) {
      const name = new TextDecoder().decode(bytes(at, length));
      const generic = /mono/i.test(name) ? "ui-monospace, monospace" : "system-ui, sans-serif";
      fonts.push({ family: `${JSON.stringify(name)}, ${generic}`, weight, inks: new Map() });
    },

    font_metrics(font, size, out) {
      const cap = inkOf(font, "H");
      const x = inkOf(font, "x");
      const ems = [cap.lineAscent, cap.lineDescent, cap.ascent, x.ascent];
      write(Float32Array, out, ems.map((em) => em * size));
    },

    measure_glyph(font, size, codePoint, out) {
      const text = String.fromCodePoint(codePoint);
      setFont(font, size);
      const { width } = context.measureText(text);
      const ink = inkOf(font, text);
      write(Float32Array, out, [width, ink.ascent * size, ink.descent * size]);
    },

    raster_glyph(font, size, codePoint, sideMax, out) {
      const text = String.fromCodePoint(codePoint);
      setFont(font, size);
      const ink = context.measureText(text);
      const left = Math.floor(-ink.actualBoundingBoxLeft) - 1;
      const top = Math.floor(-ink.actualBoundingBoxAscent) - 1;
      const width = Math.ceil(ink.actualBoundingBoxRight) + 1 - left;
      const height = Math.ceil(ink.actualBoundingBoxDescent) + 1 - top;
      if (ink.actualBoundingBoxRight <= -ink.actualBoundingBoxLeft) {
        return write(Int32Array, out, [0, 0, 0, 0, 0]);
      }
      if (width > sideMax || height > sideMax) {
        return write(Int32Array, out, [left, top, width, height, 0]);
      }
      const { canvas } = context;
      if (canvas.width < width) canvas.width = width;
      if (canvas.height < height) canvas.height = height;
      setFont(font, size);
      context.fillStyle = INK_COLOR;
      context.clearRect(0, 0, width, height);
      context.fillText(text, -left, -top);
      const rgba = context.getImageData(0, 0, width, height).data;
      const colored = isColored(rgba);
      glyph = colored ? rgba : alphaOf(rgba);
      write(Int32Array, out, [left, top, width, height, colored]);
    },

    read_glyph(to) {
      bytes(to, glyph.length).set(glyph);
    },
  };
}

// Resolves to the app's exports; `lost` is called when the GPU goes away, after which nothing
// more is drawn until the page loads again.
export async function load(canvas, url, lost) {
  const device = await openDevice();
  let app;
  let memory;
  let input;
  let gone = false;
  const stopInput = () => input?.abort();
  const bytes = (at, length) => new Uint8Array(memory.buffer, at, length);
  const zigui = {
    now_ms: () => performance.now(),
    set_cursor(kind) {
      canvas.style.cursor = CURSORS[kind];
    },
    start_input() {
      if (gone) return;
      input = new AbortController();
      listen(canvas, app, input.signal);
    },
    stop_input: stopInput,
    ...gpuImports(device, canvas, bytes),
    ...textImports(bytes),
  };
  const { instance } = await WebAssembly.instantiateStreaming(fetch(url), { zigui });
  app = instance.exports;
  memory = app.memory;
  device.lost.then(() => {
    gone = true;
    stopInput();
  });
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

function listen(canvas, app, signal) {
  const on = (type, handler) => canvas.addEventListener(type, handler, { signal, passive: false });
  // The app has one pointer: while one holds a button, the others are left out.
  let holder;
  const onPointer = (type, handler) => on(type, (event) => {
    const { isPrimary, pointerId, buttons } = event;
    if (!isPrimary || (holder ?? pointerId) !== pointerId) return;
    holder = buttons !== 0 && type !== "pointerleave" ? pointerId : undefined;
    handler(event);
  });
  const move = ({ offsetX, offsetY }, leftHeld) => {
    app.zigui_pointer_move(offsetX, offsetY, leftHeld);
  };
  const press = ({ pointerId, button, offsetX, offsetY }) => {
    // So that a drag goes on outside the canvas.
    canvas.setPointerCapture(pointerId);
    app.zigui_pointer_down(button, offsetX, offsetY);
  };

  // Otherwise the browser takes a finger's drag for a scroll of the page.
  if (getComputedStyle(canvas).touchAction === "auto") {
    canvas.style.touchAction = "pinch-zoom";
    signal.addEventListener("abort", () => { canvas.style.touchAction = ""; });
  }
  signal.addEventListener("abort", () => { canvas.style.cursor = ""; });

  onPointer("pointerdown", (event) => {
    move(event, false);
    press(event);
  });
  onPointer("pointermove", (event) => {
    const { button, buttons } = event;
    move(event, (buttons & 1) !== 0);
    // A button pressed while another is held comes as a move.
    if (button >= 0 && (buttons & [1, 4, 2][button]) !== 0) press(event);
  });
  onPointer("pointerup", (event) => move(event, false));
  onPointer("pointerleave", () => app.zigui_pointer_leave());
  on("contextmenu", (event) => event.preventDefault());
  // A drag would otherwise carry off text that is selected on the page.
  on("dragstart", (event) => event.preventDefault());
  // The middle button would otherwise start to scroll the page.
  on("mousedown", (event) => event.button === 1 && event.preventDefault());

  on("wheel", (event) => {
    // The browser's own zoom, and a pinch on a touchpad.
    if (event.ctrlKey) return;
    event.preventDefault();
    if (holder === undefined) move(event, false);
    const unit = [1, LINE_POINTS, canvas.clientHeight][event.deltaMode];
    let dx = event.deltaX * unit;
    let dy = event.deltaY * unit;
    // Not every browser turns a wheel sideways for Shift itself.
    if (event.shiftKey && dx === 0) [dx, dy] = [dy, 0];
    app.zigui_wheel(-dx, -dy);
  });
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
