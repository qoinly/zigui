const BLEND = {
  color: { srcFactor: "src-alpha", dstFactor: "one-minus-src-alpha" },
  alpha: { srcFactor: "one", dstFactor: "one-minus-src-alpha" },
};

// Chromium measures larger text only to 1/64 of its size.
const INK_SIZE = 256;
// No emoji is made of this color alone, as some are of white.
const INK_COLOR = "#f0f";
const INKS_MAX = 1024;
// Glyphs from here on are several characters, below it one code point.
const JOINED_FIRST = 0x110000;
const JOINED_MAX = 4096;

// In the order of the app's CursorKind.
const CURSORS = ["default", "col-resize", "row-resize", "text"];
// In the order of the app's KeyCode, where a character comes first.
const KEYS = [
  "", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Backspace", "Delete", "Enter", "Tab",
  "Escape", "Home", "End", "PageUp", "PageDown",
];
// In the order of the app's EditorMode.
const INPUT_MODES = ["none", "text", "url", "decimal"];
// Chords that stay the browser's: paste, which has an event of its own, reload, the address bar,
// zoom and, with shift (or Option on a Mac), the developer tools.
const BROWSER_CHORDS = "vrl+-=0";
const BROWSER_SHIFT_CHORDS = "ijcu";
const IS_APPLE = /Mac|iP/.test(navigator.platform);
const IS_IOS = CSS.supports("-webkit-touch-callout", "none");
// WebKit on a phone or tablet delays the frame that a touch meets, and shows two pictures drawn
// for one refresh of the screen in the wrong order: https://webkit.org/b/273336. Less than one
// refresh at 120 Hz.
const DRAW_GAP_MS = IS_IOS ? 7 : 0;
// There a touch is followed by a few frames in a row, and one drawn before the first move, this
// long after the touch at most, would keep that move from being drawn with the next.
const TOUCH_START_MS = IS_IOS ? 30 : 0;
// What an editor does with a chord; the text element behind the app would do it to itself.
const EDITOR_CHORDS = "acxyz";
// Some soft keyboards tell of no deletion while there is nothing to delete.
const FILLER = " ";
// The app holds 32 keys between frames, and other keys are lost.
const KEYS_PER_FRAME = 16;
// In the order of the app's Phase.
const TOUCH_PHASES = ["pointerdown", "pointermove", "pointerup", "pointercancel"];
// In CSS pixels, more than the bars that a phone's browser hides while the page scrolls.
const KEYBOARD_MIN = 150;
const ZOOMED_IN = 1.05;
// Escape also closes things in the app, and a Tab long after that is for the app.
const ESCAPE_MS = 2000;
const WAY_OUT = "To leave, press Escape and then Tab.";
// A finger that moved further than this across or down, in points, is dragging, as in the app.
const TAP_SLOP = 8;
// Less than this does not tell yet which way a finger or a touchpad scrolls.
const SCROLL_SLOP = 3;
// A finger that stayed this long before it moved is selecting, not scrolling.
const HOLD_MS = 450;
// The smallest instance buffer, in bytes.
const BUFFER_FLOOR = 2 ** 16;
// The app's Format for a texture that is drawn to.
const TARGET_FORMAT = 3;
const NO_HEIGHT = "zigui: this element has no height, so its app is not drawn. "
  + "Give it a height; a min-height alone does not do.";
// What a browser scrolls for a wheel that counts in lines.
const LINE_POINTS = 16;
const WHEEL_PAUSE_MS = 200;
const WHEEL_FORGET_MS = 1000;

const START_READER = "Turn on screen reader support";
// Long enough for a screen reader to find it.
const SPOKEN_MS = 5000;
// The size of the app's Item, and in the order of its fields and of the app's Role and Action.
const ITEM_WORDS = 21;
const ITEM_STATES = [
  "selected", "disabled", "busy", "focused", "ranged", "scrolling", "across", "active",
];
const TRISTATES = [undefined, "false", "true", "mixed"];
const ROLES = [
  "group", "", "heading", "button", "link", "img", "textbox", "searchbox", "checkbox", "switch",
  "radio", "tab", "slider", "progressbar", "group", "button", "group", "dialog", "tablist", "group",
];
const ACTIONS = ["activate", "increment", "decrement", "dismiss", "long_press"];
const HOLDERS = ["group", "dialog", "tablist"];
const CONTROLS = [
  "button", "link", "textbox", "searchbox", "checkbox", "switch", "radio", "tab", "slider",
];
// A mouse goes through to the canvas. On a phone the screen reader asks the page what is under the
// finger, and WebKit leaves out what lets a press through.
const READER_STYLE = `
  .app { position: absolute; inset: 0; overflow: clip; direction: ltr; outline: none }
  .app > div { opacity: 0 }
  .app div { position: absolute; font: 13px system-ui; white-space: pre-wrap }
  .app .scroll { overflow: auto; scrollbar-width: none }
  .leaf { overflow: clip }
  .speaker { width: 1px; height: 1px; overflow: clip }
  button { position: absolute; left: 8px; top: 8px; padding: 8px 12px; font: 14px system-ui }
  button:not(:focus-visible) { clip-path: inset(50%) }
  button:focus-visible { pointer-events: auto }
  @media (pointer: coarse) { .leaf { pointer-events: auto } }
`;

async function openGpu(canvas) {
  const gpu = await openWebgpu(canvas).catch(() => {});
  if (gpu) return gpu;
  const { openWebgl } = await import("./webgl.js");
  return openWebgl(canvas);
}

// `lost` resolves to the reason when the GPU goes away.
async function openWebgpu(canvas) {
  const adapter = await navigator.gpu?.requestAdapter();
  const device = await adapter?.requestDevice();
  return device && {
    sideMax: device.limits.maxTextureDimension2D,
    lost: device.lost.then(({ message }) => message),
    imports: (bytes, redraw) => gpuImports(device, canvas, bytes, redraw),
    close() {
      // Otherwise Firefox may give the page no more frames.
      canvas.getContext("webgpu").unconfigure();
      device.destroy();
    },
  };
}

function gpuImports(device, canvas, bytes, redraw) {
  const screen = navigator.gpu.getPreferredCanvasFormat();
  const context = canvas.getContext("webgpu");
  context.configure({ device, format: screen, alphaMode: "opaque" });
  // In the order of the app's Format.
  const formats = ["r8unorm", "rgba8unorm", "bgra8unorm", screen];

  const { VERTEX, FRAGMENT } = GPUShaderStage;
  const entries = [
    { visibility: VERTEX, buffer: {} },
    { visibility: VERTEX | FRAGMENT, buffer: { type: "read-only-storage" } },
    { visibility: FRAGMENT, texture: {} },
    { visibility: FRAGMENT, sampler: {} },
  ].map((entry, binding) => ({ ...entry, binding }));
  const plain = device.createBindGroupLayout({ entries: entries.slice(0, 2) });
  const textured = device.createBindGroupLayout({ entries });
  const viewport = device.createBuffer({
    size: 16,
    usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
  });
  const sampler = device.createSampler({ magFilter: "linear", minFilter: "linear" });
  const batches = [];
  const textures = new Map();
  let encoder;
  let pass;

  function fitBatch(batch, count) {
    batch.used = 0;
    const size = Math.max(count * batch.stride, BUFFER_FLOOR);
    if (batch.buffer?.size >= size) return;
    batch.buffer?.destroy();
    batch.buffer = device.createBuffer({
      size: 2 ** Math.ceil(Math.log2(size)),
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
    });
    batch.group = undefined;
  }

  function groupOf(batch, texture) {
    const { layout, buffer } = batch;
    // Nearly every texture is drawn by one batch alone, so each keeps one group.
    const holder = texture ?? batch;
    if (holder.group && holder.buffer === buffer) return holder.group;
    const resources = [{ buffer: viewport }, { buffer }];
    if (texture) resources.push(texture.view, sampler);
    holder.buffer = buffer;
    holder.group = device.createBindGroup({
      layout,
      entries: resources.map((resource, binding) => ({ binding, resource })),
    });
    return holder.group;
  }

  // Setting a canvas size clears it, so it waits for the frame that fills it again.
  function fitCanvas(width, height, scale) {
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
    device.queue.writeBuffer(viewport, 0, new Float32Array([width / scale, height / scale]));
  }

  function destroyTexture(id) {
    textures.get(id)?.texture.destroy();
    textures.delete(id);
  }

  // The GPU tells only later that it had no room. What was drawn with the texture till then is
  // lost, and the rest is drawn without it.
  function dropIfRefused(id, texture) {
    device.popErrorScope().then((error) => {
      if (!error || textures.get(id)?.texture !== texture) return;
      console.warn(`zigui: no room on the GPU for ${texture.width}x${texture.height} pixels`);
      destroyTexture(id);
      redraw();
    }, () => {});
  }

  return {
    create_pipeline(index, wgsl, length, stride, isTextured) {
      const code = decode(bytes(wgsl, length));
      const module = device.createShaderModule({ code });
      const layout = isTextured ? textured : plain;
      const pipeline = device.createRenderPipeline({
        layout: device.createPipelineLayout({ bindGroupLayouts: [layout] }),
        vertex: { module },
        fragment: { module, targets: [{ format: screen, blend: BLEND }] },
      });
      batches[index]?.buffer?.destroy();
      batches[index] = { layout, pipeline, stride, used: 0 };
    },

    create_texture(id, format, width, height) {
      destroyTexture(id);
      const { TEXTURE_BINDING, COPY_DST, RENDER_ATTACHMENT } = GPUTextureUsage;
      device.pushErrorScope("out-of-memory");
      const texture = device.createTexture({
        size: [width, height],
        format: formats[format],
        usage: TEXTURE_BINDING | (format === TARGET_FORMAT ? RENDER_ATTACHMENT : COPY_DST),
      });
      textures.set(id, { texture, view: texture.createView() });
      dropIfRefused(id, texture);
    },

    write_texture(id, x, y, width, height, pixels) {
      const texture = textures.get(id)?.texture;
      if (!texture) return;
      const bytesPerRow = width * (texture.format === "r8unorm" ? 1 : 4);
      const from = bytes(pixels, bytesPerRow * height);
      const to = { texture, origin: [x, y] };
      device.queue.writeTexture(to, from, { bytesPerRow }, [width, height]);
    },

    destroy_texture: destroyTexture,

    begin_frame(width, height, scale, counts) {
      fitCanvas(width, height, scale);
      const { buffer, byteOffset } = bytes(counts, batches.length * 4);
      const instances = new Uint32Array(buffer, byteOffset, batches.length);
      batches.forEach((batch, index) => fitBatch(batch, instances[index]));
      encoder = device.createCommandEncoder();
    },

    begin_pass(target, r, g, b) {
      pass = encoder.beginRenderPass({
        colorAttachments: [{
          view: textures.get(target)?.view ?? context.getCurrentTexture().createView(),
          clearValue: { r, g, b, a: 1 },
          loadOp: "clear",
          storeOp: "store",
        }],
      });
    },

    draw(index, from, count, id) {
      const batch = batches[index];
      if (batch.layout === textured && !textures.has(id)) return;
      const at = batch.used * batch.stride;
      device.queue.writeBuffer(batch.buffer, at, bytes(from, count * batch.stride));
      pass.setPipeline(batch.pipeline);
      pass.setBindGroup(0, groupOf(batch, textures.get(id)));
      pass.draw(6, count, 0, batch.used);
      batch.used += count;
    },

    end_pass() {
      pass.end();
    },

    end_frame() {
      device.queue.submit([encoder.finish()]);
    },
  };
}

function textImports(bytes) {
  const context = new OffscreenCanvas(64, 64).getContext("2d", { willReadFrequently: true });
  const fonts = [];
  const joined = [];
  const joinedIds = new Map();
  let glyph;

  const textOf = (id) => joined[id - JOINED_FIRST] ?? String.fromCodePoint(id);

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
      const name = decode(bytes(at, length));
      const generic = /mono/i.test(name) ? "ui-monospace, monospace" : "system-ui, sans-serif";
      fonts.push({ family: `${JSON.stringify(name)}, ${generic}`, weight, inks: new Map() });
    },

    font_metrics(font, size, out) {
      const cap = inkOf(font, "H");
      const x = inkOf(font, "x");
      const ems = [cap.lineAscent, cap.lineDescent, cap.ascent, x.ascent];
      write(Float32Array, out, ems.map((em) => em * size));
    },

    join_glyph(at, length) {
      const text = decode(bytes(at, length));
      if (!joinedIds.has(text) && joined.length < JOINED_MAX) {
        joinedIds.set(text, JOINED_FIRST + joined.length);
        joined.push(text);
        if (joined.length === JOINED_MAX) console.warn("zigui: new emoji come apart from here on");
      }
      return joinedIds.get(text) ?? 0;
    },

    measure_glyph(font, size, glyphId, out) {
      const text = textOf(glyphId);
      setFont(font, size);
      const { width } = context.measureText(text);
      const ink = inkOf(font, text);
      write(Float32Array, out, [width, ink.ascent * size, ink.descent * size]);
    },

    raster_glyph(font, size, glyphId, sideMax, out) {
      const text = textOf(glyphId);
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

// In pages of 64 KB. An app that is built to share it has to name the same sizes.
const SHARED_MEMORY = { initial: 256, maximum: 16384, shared: true };

const elementsInUse = new WeakSet();

// Draws in a canvas of its own that fills `element`, an empty block of the page. The page sets its
// size: a minimum height, its own or that of the column it grows in, leaves the canvas without a
// height. Resolves to the app's exports and `unload`, which gives back the element and the GPU:
// stop the app first, and call nothing of it after. `lost` is called when the GPU goes away by
// itself; the page can then load again. Without `autofocus` an app that shows a field waits for a
// press before it takes the keyboard. With the `height` "content" the element is as high as what
// the app shows; the page limits that by making the element a column.
export async function load(element, url, { lost, autofocus = true, height } = {}) {
  if (element.localName === "canvas") throw new Error("give the app an element, not a canvas");
  if (elementsInUse.has(element)) throw new Error("this element already has an app");
  elementsInUse.add(element);
  const canvas = addCanvas(element, height === "content");
  function release() {
    canvas.parentElement.remove();
    elementsInUse.delete(element);
  }
  const opening = openGpu(canvas);
  try {
    const compiling = WebAssembly.compileStreaming(fetch(url));
    const [gpu, module] = await Promise.all([opening, compiling]);
    return await start(canvas, gpu, module, release, { lost, autofocus, height });
  } catch (error) {
    opening.then((gpu) => gpu.close(), () => {});
    release();
    throw error;
  }
}

// In a box of its own, for what lies over the canvas to be placed by. The box is not positioned,
// or it would cover a header of the page that stays in sight, and is no div, as pages style those.
function addCanvas(element, fitsContent) {
  const box = element.ownerDocument.createElement("zigui-app");
  const canvas = element.ownerDocument.createElement("canvas");
  // Each frame sets the pixels from the size in the page, so that size must not come from them.
  // The page's rules for a canvas stay out, but what it says of the element still holds, such as
  // that it is hidden.
  const style = `all: unset !important; width: 100% !important; height: 100% !important;
    contain: size !important; writing-mode: horizontal-tb !important`;
  box.style = `${style}; display: grid !important; grid-template: 100% / 100% !important`;
  canvas.style = `${style}; display: block !important; grid-area: 1 / 1 !important`;
  // The app draws nothing without a height, and sets its own with its first frame.
  if (fitsContent) {
    setStyle(box, "height", "1px");
    // For the page to limit it by, in a column.
    setStyle(box, "flex", "1 1 auto");
  }
  box.append(canvas);
  element.append(box);
  return canvas;
}

async function start(canvas, gpu, module, release, { lost, autofocus, height }) {
  let app;
  let loop;
  let memory;
  const clipboard = { text: "" };
  let editor;
  let input;
  let reader;
  const bytes = (at, length) => new Uint8Array(memory.buffer, at, length);
  const drawing = gpu.imports(bytes, () => loop.ended() || app.zigui_redraw());
  const zigui = {
    now_ms: () => performance.now(),
    schedule_frame: (delay) => loop.schedule(delay),
    set_cursor(kind) {
      setStyle(canvas, "cursor", CURSORS[kind]);
    },
    start_input() {
      if (loop.ended()) return;
      input = new AbortController();
      editor = addEditor(canvas, app, clipboard, input.signal);
      listen(canvas, app, editor, input.signal);
      for (const type of ["pointerdown", "pointermove"]) {
        canvas.addEventListener(type, loop.touched, { signal: input.signal });
      }
      // An app may be built without it.
      if (app.zigui_read_out) reader = addReader(canvas, app, editor, bytes, input.signal);
    },
    stop_input: () => input?.abort(),
    scrolls_as_ios: () => IS_IOS,
    fits_content: () => height === "content",
    set_height: (points) => loop.setHeight(points),
    place_editor: (...place) => editor.place(...place),
    offer_focus: () => autofocus && editor.offerFocus(),
    show_element: (at) => reader.show_element(at),
    end_elements: (...end) => reader.end_elements(...end),
    say: (...line) => reader.say(...line),
    ...clipboardImports(bytes, clipboard),
    ...drawing,
    end_frame() {
      drawing.end_frame();
      loop.drawn();
    },
    ...textImports(bytes),
  };
  // An app whose threads share memory asks the page for it.
  const isShared = WebAssembly.Module.imports(module).some(({ kind }) => kind === "memory");
  if (isShared) memory = new WebAssembly.Memory(SHARED_MEMORY);
  zigui.start_job = jobStarter(module, memory, (index) => {
    app.zigui_end_job(index);
    loop.schedule(0);
  });
  app = (await WebAssembly.instantiate(module, { zigui, env: { memory } })).exports;
  memory ??= app.memory;
  loop = frameLoop(gpu.sideMax, canvas, app);

  function end() {
    loop.end();
    input?.abort();
    gpu.close();
    release();
  }
  gpu.lost.then((reason) => {
    if (loop.ended()) return;
    end();
    lost?.(reason);
  });
  function unload() {
    if (!loop.ended()) end();
  }
  return { app, unload };
}

// A worker for each job, as one that waits for the next would cost memory. It is not ended before
// its job, which may be in the middle of a change to the app's memory. `ended` is called when a
// worker is done, or could not be started.
function jobStarter(module, memory, ended) {
  return (index, stackTop) => {
    if (!globalThis.crossOriginIsolated) return false;
    let worker;
    try {
      worker = new Worker(new URL("./worker.js", import.meta.url));
    } catch {
      return false;
    }
    let hasEnded = false;
    worker.onmessage = worker.onerror = () => {
      worker.terminate();
      if (!hasEnded) ended(index);
      hasEnded = true;
    };
    worker.postMessage({ module, memory, index, stackTop, origin: performance.timeOrigin });
    return true;
  };
}

// The decoder takes no memory that is shared.
function decode(view) {
  return new TextDecoder().decode(view.buffer instanceof ArrayBuffer ? view : view.slice());
}

// `clipboard.text` is what the user last pasted in the app or the app last copied.
function clipboardImports(bytes, clipboard) {
  return {
    read_clipboard(at, max) {
      // The encoder writes to no memory that is shared.
      const text = new Uint8Array(max);
      const { written } = new TextEncoder().encodeInto(clipboard.text, text);
      bytes(at, written).set(text.subarray(0, written));
      return written;
    },
    write_clipboard(at, length) {
      clipboard.text = decode(bytes(at, length));
      // Refused in a frame the page does not let write; the app can still paste its own text.
      navigator.clipboard?.writeText(clipboard.text).catch(() => {});
    },
  };
}

// As a rule of the page would otherwise beat it.
function setStyle(element, name, value) {
  element.style.setProperty(name, value, "important");
}

function createEditor(canvas) {
  const page = canvas.ownerDocument;
  const text = page.createElement("textarea");
  Object.assign(text, { value: FILLER, inputMode: "none", autocomplete: "off", spellcheck: false });
  text.setAttribute("autocapitalize", "off");
  text.setAttribute("autocorrect", "off");
  text.ariaLabel = nameOf(canvas);
  text.setAttribute("aria-description", WAY_OUT);
  // Fixed, so that it takes no room in the page. Under 16px a phone zooms in on it.
  text.style = `all: unset !important; position: fixed !important; left: 0 !important;
    top: 0 !important; width: 1px !important; height: 1px !important; opacity: 0 !important;
    font: 16px system-ui !important; white-space: pre !important; overflow: hidden !important;
    pointer-events: none !important; color: fieldtext !important; background: field !important;
    text-decoration: underline !important`;
  canvas.after(text);
  return text;
}

function nameOf(canvas) {
  const page = canvas.ownerDocument;
  const element = canvas.parentElement.parentElement;
  const ids = element.getAttribute("aria-labelledby")?.split(/\s+/) ?? [];
  const labels = ids.map((id) => page.getElementById(id)?.textContent.trim()).filter(Boolean);
  return labels.join(" ") || element.ariaLabel || page.title || "Application";
}

function followCaret(canvas, text, onMode) {
  let caret = [0, 0];

  // Measured, as an ancestor may be what a fixed element is placed in, and may scale it.
  function moveToCaret() {
    setStyle(text, "left", "0px");
    setStyle(text, "top", "0px");
    const start = text.getBoundingClientRect();
    const box = canvas.getBoundingClientRect();
    const scale = scaleOf(canvas, box);
    // A zoom in the page's style also scales what is set here.
    const zoom = canvas.currentCSSZoom ?? 1;
    setStyle(text, "left", `${((box.left - start.left) / scale.x + caret[0]) / zoom}px`);
    setStyle(text, "top", `${((box.top - start.top) / scale.y + caret[1]) / zoom}px`);
  }

  function place(x, y, height, mode, secure) {
    if (text.inputMode !== INPUT_MODES[mode]) onMode();
    text.inputMode = INPUT_MODES[mode];
    setStyle(text, "-webkit-text-security", secure ? "disc" : "none");
    if (mode === 0 || (caret[0] === x && caret[1] === y)) return;
    caret = [x, y];
    setStyle(text, "height", `${height / (canvas.currentCSSZoom ?? 1)}px`);
    moveToCaret();
  }

  return { place, moveToCaret };
}

// A soft keyboard makes the part of the page that shows lower and leaves the page its size.
function followKeyboard(canvas, text, app, signal) {
  const tell = () => {
    if (signal.aborted) return;
    const isTyping = text.getRootNode().activeElement === text && text.inputMode !== "none";
    if (!isTyping) return app.zigui_keyboard(0);
    const { offsetTop, width, height } = visualViewport;
    const [pageWidth, pageHeight] = pageSize(canvas.ownerDocument);
    const zoom = pageWidth / width;
    if (pageHeight - height * zoom <= KEYBOARD_MIN) return app.zigui_keyboard(0);
    // Zoomed in, less of the page shows, but the keyboard covers no more of the app.
    if (zoom > ZOOMED_IN) return;
    const box = canvas.getBoundingClientRect();
    const covered = Math.min(box.bottom - offsetTop - height, box.height);
    app.zigui_keyboard(Math.max(covered / scaleOf(canvas, box).y, 0));
  };
  for (const type of ["resize", "scroll"]) {
    visualViewport.addEventListener(type, tell, { signal });
  }
  // The scroll of an element that the app is in does not bubble, nor leave a shadow root.
  const onScroll = { signal, passive: true, capture: true };
  window.addEventListener("scroll", tell, onScroll);
  text.addEventListener("focus", (event) => {
    for (const node of event.composedPath()) {
      if (node instanceof ShadowRoot) node.addEventListener("scroll", tell, onScroll);
    }
    tell();
  }, { signal });
  // Later, as a press may take the keyboard away and give it back at once.
  text.addEventListener("blur", () => queueMicrotask(tell), { signal });
  return tell;
}

// What of the page shows in the window without a soft keyboard, less the scroll bars.
function pageSize({ scrollingElement: view }) {
  // Without a doctype, a body that scrolls itself leaves none.
  return view ? [view.clientWidth, view.clientHeight] : [innerWidth, innerHeight];
}

// The text element shows what is being composed, and the app gets it when that ends.
function listenComposition(text, app, { typeText, onStart }, on) {
  let isComposing = false;

  function end(composed) {
    if (!isComposing) return;
    isComposing = false;
    text.value = FILLER;
    setStyle(text, "opacity", 0);
    setStyle(text, "width", "1px");
    typeText(composed);
    // The text goes to the field it was composed in, before a press leaves it.
    app.zigui_frame();
  }

  on("compositionstart", () => {
    onStart();
    isComposing = true;
    text.value = "";
    setStyle(text, "opacity", 1);
  });
  on("input", () => {
    if (!isComposing) {
      text.value = FILLER;
      return;
    }
    setStyle(text, "width", "1px");
    setStyle(text, "width", `${text.scrollWidth + 1}px`);
  });
  on("compositionend", ({ data }) => end(data));
  return { end, isOn: () => isComposing };
}

function addEditor(canvas, app, clipboard, signal) {
  const text = createEditor(canvas);
  const on = (type, handler) => text.addEventListener(type, handler, { signal });
  signal.addEventListener("abort", () => text.remove());

  const tellKeyboard = followKeyboard(canvas, text, app, signal);
  // The app hears of it between frames.
  const { place, moveToCaret } = followCaret(canvas, text, () => queueMicrotask(tellKeyboard));
  const { sendKey, typeText, drawBeforeKeys } = keySender(app);
  const { forgetEscape } = listenKeys(text, app, { sendKey, typeText }, on);
  listenPaste(clipboard, app, sendKey, on);
  const onStart = () => {
    forgetEscape();
    moveToCaret();
  };
  const composition = listenComposition(text, app, { typeText, onStart }, on);
  let isRefocusing = false;

  function refocus() {
    // Firefox may end a composition only after the blur.
    const composed = text.value;
    isRefocusing = true;
    text.blur();
    isRefocusing = false;
    composition.end(composed);
    text.focus({ preventScroll: true });
  }

  on("focus", () => app.zigui_focus(true));
  on("blur", () => {
    if (isRefocusing) return;
    composition.end(text.value);
    // The app reads what was typed last, and then shows it: a field takes a text that the page
    // sets next only if that differs from what the app showed.
    app.zigui_frame();
    app.zigui_frame();
    app.zigui_focus(false);
  });

  return {
    element: text,
    place,
    hasFocus: () => text.getRootNode().activeElement === text,
    // The field that the text element stands for, if any.
    describe({ label, value, hint } = {}) {
      text.ariaLabel = label || nameOf(canvas);
      const wayOut = text.tabIndex < 0 ? "" : WAY_OUT;
      const description = [value, hint, wayOut].filter(Boolean).join(". ");
      text.setAttribute("aria-description", description);
    },
    // What is being composed goes to its field, before a press leaves that.
    endComposition() {
      if (composition.isOn()) refocus();
    },
    press() {
      forgetEscape();
      if (composition.isOn()) refocus();
      else text.focus({ preventScroll: true });
      drawBeforeKeys();
    },
    // A browser raises the soft keyboard only while it handles a touch.
    raiseKeyboard() {
      app.zigui_frame();
      if (text.inputMode !== "none") refocus();
    },
    offerFocus() {
      // Once the app has drawn its frame, as it hears of the keyboard between frames.
      queueMicrotask(() => {
        const page = text.ownerDocument;
        // A frame does not see what has the keyboard in the page around it.
        if (window !== window.top && !page.hasFocus()) return;
        if (page.activeElement && page.activeElement !== page.body) return;
        text.focus({ preventScroll: true });
      });
    },
  };
}

// What a key press is to the app, and whether it is the browser's instead.
function readKey(event) {
  const { key, code, altKey, ctrlKey, metaKey, shiftKey } = event;
  const isAltGraph = event.getModifierState("AltGraph");
  const isPrimary = IS_APPLE ? metaKey : ctrlKey && !isAltGraph;
  const isControl = IS_APPLE && ctrlKey;
  const isAlt = altKey && !isAltGraph;
  const named = Math.max(KEYS.indexOf(key), 0);
  const isChar = named === 0;
  const isText = isChar && (!(isPrimary || isControl) || [...key].length !== 1);
  // Option makes a division sign of the slash, but only on a layout that has the slash there.
  const isSlash = IS_APPLE && altKey && code === "Slash" && key === "\u00f7";
  const plain = isSlash ? "/" : /^Key[A-Z]$/.test(code) ? code[3].toLowerCase() : key;
  const letter = key > "~" ? plain : key;
  const mods = isPrimary | (shiftKey << 1) | (isAlt << 2) | (isControl << 3);

  const isSideways = /^Arrow(Left|Right)$/.test(key);
  // Alt opens the browser's menus and goes through its history.
  const isBrowserAlt = isAlt && !IS_APPLE && !isPrimary && (isChar || isSideways);
  const isTabSwitch = (ctrlKey && /^(Tab|Page(Up|Down))$/.test(key))
    || (IS_APPLE && isPrimary && isAlt && isSideways);
  const isTools = shiftKey || (IS_APPLE && altKey);
  const kept = isTools ? BROWSER_CHORDS + BROWSER_SHIFT_CHORDS : BROWSER_CHORDS;
  const isKept = !isText && isChar && isPrimary && kept.includes(letter.toLowerCase());
  return {
    named,
    char: isChar && !isText ? letter.codePointAt(0) : 0,
    mods,
    isPrimary,
    isText,
    isBrowsers: isBrowserAlt || isTabSwitch || isKept,
  };
}

// With Shift only redo is an editor's.
function isEditorChord({ altKey, shiftKey }, char) {
  const letter = String.fromCodePoint(char).toLowerCase();
  return !altKey && (shiftKey ? letter === "z" : EDITOR_CHORDS.includes(letter));
}

function listenKeys(text, app, { sendKey, typeText }, on) {
  let escapedAt = -Infinity;
  // Some browsers also act in the text on a shortcut they have no other use for.
  let isMuted = false;

  const unmute = () => {
    isMuted = false;
  };
  on("keyup", unmute);
  on("blur", () => {
    unmute();
    escapedAt = -Infinity;
  });
  on("keydown", (event) => {
    const { key, altKey } = event;
    isMuted = false;
    // 229 is a key that the input method took.
    if (event.isComposing || event.keyCode === 229) {
      escapedAt = -Infinity;
      return;
    }
    // Tab is the app's, so Escape before it is the way out for who has no mouse.
    const isReaderOn = text.tabIndex < 0;
    const isSoon = event.timeStamp - escapedAt < ESCAPE_MS;
    const isLeaving = key === "Tab" && (isReaderOn || isSoon);
    if (key !== "Shift") escapedAt = key === "Escape" ? event.timeStamp : -Infinity;
    if (isLeaving) return;

    const { named, char, mods, isPrimary, isText, isBrowsers } = readKey(event);
    if (isBrowsers) {
      isMuted = altKey;
      return;
    }
    // Text comes as such, as an input method may have changed it.
    if (isText) return;
    const isEditing = named > 0 || isEditorChord(event, char);
    if (isEditing || app.zigui_keeps_chord(char, mods)) event.preventDefault();
    else isMuted = true;
    // Moves between fields: what came before is for this one, and what follows for the next.
    if (key === "Tab") app.zigui_frame();
    sendKey(named, char, mods);
    if (key === "Tab") app.zigui_frame();
    // Safari lets a page write to the clipboard only while it handles the key.
    if (isPrimary && /^[cx]$/i.test(String.fromCodePoint(char))) app.zigui_frame();
  });
  on("beforeinput", (event) => {
    // Comes whole when the composition ends.
    if (/Composition/.test(event.inputType)) return;
    event.preventDefault();
    if (isMuted) return;
    const key = {
      insertLineBreak: "Enter",
      insertParagraph: "Enter",
      deleteContentBackward: "Backspace",
      deleteContentForward: "Delete",
    }[event.inputType];
    if (key) sendKey(KEYS.indexOf(key), 0, 0);
    if (event.inputType === "insertText") typeText(event.data ?? "");
  });
  return {
    forgetEscape: () => {
      escapedAt = -Infinity;
    },
  };
}

function listenPaste(clipboard, app, sendKey, on) {
  on("paste", (event) => {
    event.preventDefault();
    clipboard.text = event.clipboardData.getData("text/plain").replaceAll("\r\n", "\n");
    sendKey(0, "v".codePointAt(0), 1);
    // Before the clipboard can change again.
    app.zigui_frame();
  });
}

function keySender(app) {
  let count = 0;

  function sendKey(...key) {
    if (count === KEYS_PER_FRAME) {
      app.zigui_frame();
      count = 0;
    }
    count += 1;
    app.zigui_key(...key);
  }

  function typeText(text) {
    for (const char of text) {
      if (char === "\n") sendKey(KEYS.indexOf("Enter"), 0, 0);
      else sendKey(0, char.codePointAt(0), 0);
    }
  }

  // What is typed right after a press goes to the field that the press reaches.
  function drawBeforeKeys() {
    count = KEYS_PER_FRAME;
  }

  return { sendKey, typeText, drawBeforeKeys };
}

function listen(canvas, app, editor, signal) {
  const on = (type, handler) => canvas.addEventListener(type, handler, { signal, passive: false });
  // The app has one pointer: while one is captured, the others are left out.
  let captured = -1;
  const isCaptured = () => canvas.hasPointerCapture(captured);
  let isTouching = false;
  // Its release never comes here once the page took the finger or the canvas left the page.
  const endLostTouch = ({ timeStamp }) => {
    if (!isTouching || isCaptured()) return;
    isTouching = false;
    app.zigui_touch(TOUCH_PHASES.indexOf("pointercancel"), timeStamp / 1000, 0, 0);
  };
  const onPointer = (type, handler) => on(type, (event) => {
    endLostTouch(event);
    const isOther = event.pointerId !== captured && isCaptured();
    if (event.isPrimary && !isOther) handler(event);
  });
  const move = ({ offsetX, offsetY }, leftHeld) => {
    app.zigui_pointer_move(offsetX, offsetY, leftHeld);
  };
  const touch = ({ type, timeStamp, offsetX, offsetY }) => {
    app.zigui_touch(TOUCH_PHASES.indexOf(type), timeStamp / 1000, offsetX, offsetY);
  };
  let start;
  // A tap, or a hold that a control answered: what drags at once or scrolls is neither.
  let isPress = false;
  const follow = ({ clientX, clientY, timeStamp }) => {
    const dx = (clientX - start.x) / start.scale.x;
    const dy = (clientY - start.y) / start.scale.y;
    const far = Math.max(Math.abs(dx), Math.abs(dy));
    if (far <= TAP_SLOP) return;
    const isHeld = timeStamp - start.at >= HOLD_MS && app.zigui_holds_touch();
    if (!isHeld) isPress = false;
  };
  const press = ({ pointerId, button, offsetX, offsetY, shiftKey }) => {
    // So that a drag goes on outside the canvas.
    canvas.setPointerCapture(pointerId);
    captured = pointerId;
    app.zigui_pointer_down(button, offsetX, offsetY, shiftKey);
  };

  // The app only tells of a change from its first cursor.
  setStyle(canvas, "cursor", CURSORS[0]);
  // The browser may scroll the page up and down, and leaves every other drag to the app.
  setStyle(canvas, "touch-action", "pan-y pinch-zoom");
  shareTouch(app, on);
  signal.addEventListener("abort", () => {
    setStyle(canvas, "cursor", "unset");
    setStyle(canvas, "touch-action", "unset");
  });

  onPointer("pointerdown", (event) => {
    // A pen touches with its tip and hovers as a mouse does.
    if (event.pointerType !== "mouse" && event.button === 0) {
      canvas.setPointerCapture(event.pointerId);
      captured = event.pointerId;
      isTouching = true;
      isPress = true;
      const scale = scaleOf(canvas, canvas.getBoundingClientRect());
      start = { x: event.clientX, y: event.clientY, at: event.timeStamp, scale };
      editor.endComposition();
      touch(event);
      return;
    }
    editor.press();
    move(event, false);
    press(event);
  });
  onPointer("pointermove", (event) => {
    if (isTouching) {
      touch(event);
      follow(event);
      return;
    }
    const { button, buttons } = event;
    move(event, (buttons & 1) !== 0);
    // A button pressed while another is held comes as a move.
    if (button >= 0 && (buttons & [1, 4, 2][button]) !== 0) press(event);
  });
  onPointer("pointerup", (event) => {
    if (!isTouching) {
      move(event, false);
      return;
    }
    isTouching = false;
    follow(event);
    if (isPress) editor.press();
    // The release drops what the finger last moved. A coast covers that time, and otherwise it is
    // scrolled first.
    if (!app.zigui_lift(event.timeStamp / 1000)) app.zigui_frame();
    touch(event);
    if (isPress) editor.raiseKeyboard();
  });
  onPointer("pointercancel", (event) => {
    if (isTouching) touch(event);
    isTouching = false;
  });
  onPointer("pointerleave", () => app.zigui_pointer_leave());
  on("contextmenu", (event) => event.preventDefault());
  // A drag would otherwise carry off text that is selected on the page.
  on("dragstart", (event) => event.preventDefault());
  // A press would otherwise take the keyboard away again, and the middle button start to scroll
  // the page.
  on("mousedown", (event) => event.preventDefault());

  listenWheel(canvas, app, on, (event) => {
    endLostTouch(event);
    if (!isCaptured()) move(event, false);
  });
}

// A finger that sets off up or down scrolls the page, unless something in the app takes it. The
// browser has to know by the first moves, and then cancels the pointer that it takes over.
function shareTouch(app, on) {
  let start;
  let isOurs;

  on("touchstart", ({ touches }) => {
    [start] = touches;
    isOurs = undefined;
  });
  on("touchmove", (event) => {
    // Two fingers zoom the page.
    if (event.touches.length > 1 || !event.cancelable) return;
    if (!start) return;
    const { clientX, clientY } = event.touches[0];
    const far = Math.max(Math.abs(clientX - start.clientX), Math.abs(clientY - start.clientY));
    if (isOurs === undefined && far < SCROLL_SLOP) return;
    isOurs ??= takesDrag(app, event.target, start, event.touches[0]);
    if (isOurs) event.preventDefault();
  });
}

function takesDrag(app, canvas, start, { clientX, clientY }) {
  const dx = clientX - start.clientX;
  const dy = clientY - start.clientY;
  if (Math.abs(dx) >= Math.abs(dy) || app.zigui_holds_touch()) return true;
  const box = canvas.getBoundingClientRect();
  const scale = scaleOf(canvas, box);
  const x = (start.clientX - box.left) / scale.x;
  const y = (start.clientY - box.top) / scale.y;
  // What a finger pulls down shows what is above.
  return app.zigui_finger_scrolls(x, y, -dy);
}

// Who a turn of the wheel starts with keeps it: neither a list that comes to its end nor one that
// the page brings under the pointer changes what it moves.
function listenWheel(canvas, app, on, beforeWheel) {
  let lastAt = -Infinity;
  let isDecided = false;
  let isOurs = false;
  let sum = [0, 0];

  on("wheel", (event) => {
    // The browser's own zoom, and a pinch on a touchpad.
    if (event.ctrlKey) return;
    const unit = [1, LINE_POINTS, canvas.clientHeight][event.deltaMode];
    let step = [event.deltaX * unit, event.deltaY * unit];
    // Not every browser turns a wheel sideways for Shift itself.
    if (event.shiftKey && step[0] === 0) step.reverse();
    const pause = event.timeStamp - lastAt;
    if (pause > WHEEL_PAUSE_MS) isDecided = false;
    if (pause > WHEEL_FORGET_MS) sum = [0, 0];
    lastAt = event.timeStamp;
    if (!isDecided) {
      step = sum = [sum[0] + step[0], sum[1] + step[1]];
      const isDown = Math.abs(sum[1]) >= Math.abs(sum[0]);
      const canScroll = (down, by) => app.zigui_can_scroll(down, event.offsetX, event.offsetY, by);
      // The page is already scrolling when an event cannot be cancelled.
      isOurs = event.cancelable && canScroll(isDown, sum[Number(isDown)]);
      const isSmall = Math.hypot(...sum) < SCROLL_SLOP;
      if (event.cancelable && isSmall && (isOurs || canScroll(!isDown, 0))) {
        event.preventDefault();
        return;
      }
      isDecided = true;
      sum = [0, 0];
    }
    if (!isOurs) return;
    event.preventDefault();
    beforeWheel(event);
    app.zigui_wheel(-step[0], -step[1]);
  });
}

// What a screen reader reads the app from. It lies over the canvas and shows nothing, and is empty
// but for a button until the user asks for the rest: a page is not told whether anything reads it,
// and keeping the elements up to date takes time.
function addReader(canvas, app, editor, bytes, signal) {
  const page = canvas.ownerDocument;
  const host = page.createElement("zigui-reader");
  host.style = `all: unset !important; display: block !important; grid-area: 1 / 1 !important;
    position: relative !important; pointer-events: none !important`;
  const shadow = host.attachShadow({ mode: "open" });
  // A page may forbid an element with styles, but not this.
  const sheet = new page.defaultView.CSSStyleSheet();
  sheet.replaceSync(READER_STYLE);
  shadow.adoptedStyleSheets = [sheet];
  const root = page.createElement("div");
  root.className = "app";
  shadow.append(root);
  canvas.after(host);
  signal.addEventListener("abort", () => host.remove());

  const speak = addSpeaker(root);
  const update = readerTree(canvas, root, app, editor, speak, signal);
  const button = page.createElement("button");
  Object.assign(button, { textContent: START_READER, lang: "en" });
  button.addEventListener("click", () => {
    root.setAttribute("role", "group");
    root.ariaLabel = nameOf(canvas);
    root.tabIndex = -1;
    root.focus({ preventScroll: true });
    button.remove();
    // The elements are what Tab goes through from here on.
    editor.element.tabIndex = -1;
    app.zigui_read_out();
  });
  root.append(button);

  let items = [];
  const textAt = (at, length) => decode(bytes(at, length));
  // Elements change once the app has drawn its frame, as that may call the app.
  const afterFrame = (act) => queueMicrotask(() => signal.aborted || act());
  return {
    show_element(at) {
      const { buffer, byteOffset } = bytes(at, ITEM_WORDS * 4);
      items.push(readItem(buffer, byteOffset, textAt));
    },
    end_elements(isNewScreen, focus) {
      const shown = items;
      items = [];
      afterFrame(() => update(shown, isNewScreen, focus));
    },
    say(at, length, isUrgent) {
      const text = textAt(at, length);
      afterFrame(() => speak(text, isUrgent));
    },
  };
}

// The app's Item.
function readItem(buffer, at, textAt) {
  const words = new Uint32Array(buffer, at, ITEM_WORDS);
  const numbers = new Float32Array(buffer, at, ITEM_WORDS);
  const [id, container, identity, hash, role, state] = words;
  return {
    id,
    container,
    identity,
    hash,
    role: ROLES[role],
    is: Object.fromEntries(ITEM_STATES.map((name, bit) => [name, (state >> bit & 1) !== 0])),
    checked: TRISTATES[state >> 8 & 3],
    expanded: TRISTATES[state >> 10 & 3],
    state,
    label: textAt(words[6], words[7]),
    value: textAt(words[8], words[9]),
    hint: textAt(words[10], words[11]),
    rect: numbers.slice(12, 16),
    range: numbers.slice(16, 19),
    scroll: numbers[19],
    scrollMax: numbers[20],
  };
}

function addSpeaker(root) {
  const page = root.ownerDocument;
  const [polite, urgent] = ["polite", "assertive"].map((live) => {
    const region = page.createElement("div");
    region.className = "speaker";
    region.ariaLive = live;
    root.append(region);
    return region;
  });
  return (text, isUrgent) => {
    const line = page.createElement("p");
    line.textContent = text;
    (isUrgent ? urgent : polite).append(line);
    setTimeout(() => line.remove(), SPOKEN_MS);
  };
}

function readerTree(canvas, root, app, editor, speak, signal) {
  const shadow = root.getRootNode();
  const nodes = new Map();
  // The field being edited, what was last pressed or gone to, and that from before a dialog.
  let field;
  let place;
  let before;
  let isMoving = false;

  function edit(node) {
    const { item } = node;
    if (item.is.disabled || (field === item.id && editor.hasFocus())) return;
    field = item.id;
    editor.describe(item);
    editor.press();
    perform(app, nodes, node, "activate");
    editor.raiseKeyboard();
  }

  function act(node, action) {
    if (action === "activate") place = node.item.id;
    if (action !== "activate" || !isField(node.item)) return perform(app, nodes, node, action);
    edit(node);
    return true;
  }

  listenReader(root, app, { nodes, act, isMoving: () => isMoving }, signal);
  root.addEventListener("focusin", ({ target }) => {
    const id = Number(target.dataset.id);
    place = nodes.has(id) ? id : undefined;
  }, { signal });
  editor.element.addEventListener("focus", () => {
    place = field;
  }, { signal });
  // The browser goes on from the field's own element, and not from the one that takes its keys.
  editor.element.addEventListener("keydown", (event) => {
    if (event.key !== "Tab" || event.isComposing || event.ctrlKey || !nodes.has(field)) return;
    moveTo(nodes.get(field));
  }, { signal });

  function moveTo(node) {
    const element = node?.element ?? root;
    if (!element.hasAttribute("tabindex")) element.tabIndex = -1;
    // Moving onto a field is not yet editing it.
    isMoving = true;
    element.focus({ preventScroll: true });
    isMoving = false;
  }

  // What has the identity, or else took the id.
  function nodeFor({ id, identity }) {
    const isSame = ({ item }) => item.identity === identity;
    const node = nodes.get(id);
    return node && isSame(node) ? node : [...nodes.values()].find(isSame) ?? node;
  }

  function followField(items) {
    const item = items.find((it) => it.is.focused && isField(it));
    const isNew = item && item.id !== field;
    field = item?.id;
    editor.describe(item);
    if (isNew && editor.hasFocus()) place = field;
    // The same element of the page has the keyboard for every field, so nothing else tells.
    if (isNew && editor.hasFocus()) speak(item.label, false);
  }

  return (items, isNewScreen, focus) => {
    const active = shadow.activeElement;
    const last = Number(active?.dataset.id);
    const heard = nodes.get(last)?.item.identity;
    const from = { id: place, identity: nodes.get(place)?.item.identity };
    const isShifted = items.length !== nodes.size;
    // Within, a pixel is a point of the app.
    root.style.zoom = 1 / (canvas.currentCSSZoom ?? 1);
    putItems(root, nodes, items);
    const wasEditing = editor.hasFocus() && field !== undefined;
    followField(items);
    const back = before;
    const isMoved = isNewScreen && (active || wasEditing);
    if (isMoved) before = focus === 0 ? undefined : before ?? from;
    if (field !== undefined && editor.hasFocus()) return;
    if (isMoved) {
      moveTo(nodes.get(focus) ?? (back && nodeFor(back)));
    } else if (isShifted && heard !== undefined && nodes.get(last)?.item.identity !== heard) {
      // An element came or went, so the id is another's, and a key press is for the one read out.
      moveTo(nodeFor({ id: last, identity: heard }));
    } else if (active && shadow.activeElement !== active) {
      moveTo(nodes.get(last));
    }
  };
}

function putItems(root, nodes, items) {
  const shown = new Set(items.map(({ id }) => id));
  for (const [id, { element }] of nodes) {
    if (shown.has(id)) continue;
    element.remove();
    nodes.delete(id);
  }
  const ends = new Map();
  for (const item of items) putItem(root, nodes, ends, item);
}

function perform(app, nodes, node, action) {
  // The browser tells of a scroll only with its next frame, and the action is about what shows.
  for (let up = node; up; up = nodes.get(up.item.container)) tellScroll(app, up);
  const { id, identity } = node.item;
  const run = () => app.zigui_perform(id, ACTIONS.indexOf(action), identity);
  if (run()) return true;
  // What has scrolled takes no action until it is drawn.
  app.zigui_frame();
  return run();
}

function tellScroll(app, { element, item }) {
  if (!item.is.scrolling) return;
  const offset = item.is.across ? element.scrollLeft : element.scrollTop;
  if (Math.abs(offset - item.scroll) < 1) return;
  item.scroll = offset;
  app.zigui_scroll_to(item.id, offset);
}

function listenReader(root, app, { nodes, act, isMoving }, signal) {
  const nodeOf = ({ target }) => nodes.get(Number(target.dataset.id));
  const on = (type, handler, capture = false) => root.addEventListener(type, (event) => {
    const node = nodeOf(event);
    if (node) handler(node, event);
  }, { signal, capture });

  on("click", (node) => act(node, "activate"));
  on("focusin", (node) => {
    if (isField(node.item) && !isMoving()) act(node, "activate");
    else app.zigui_ring(node.item.id);
  });
  on("focusout", () => app.zigui_ring(0));
  // A scroll does not bubble.
  on("scroll", (node) => tellScroll(app, node), true);
  root.addEventListener("keydown", (event) => {
    const { char, mods, isBrowsers } = readKey(event);
    if (char && !isBrowsers && app.zigui_keeps_chord(char, mods)) {
      event.preventDefault();
      app.zigui_key(0, char, mods);
      return;
    }
    const node = nodeOf(event);
    if (!node) {
      if (event.key === "Escape") app.zigui_perform(0, ACTIONS.indexOf("dismiss"), 0);
      return;
    }
    const action = actionOf(event, node.item);
    const isDone = action && (event.repeat && action === "activate" || act(node, action));
    // Space would scroll the page.
    if (isDone || (action && event.key === " ")) event.preventDefault();
  }, { signal });
}

function actionOf({ key, altKey, ctrlKey, metaKey, shiftKey }, { role }) {
  if (altKey || ctrlKey || metaKey) return undefined;
  if (key === "Enter" || key === " ") return "activate";
  if (key === "Escape") return "dismiss";
  if (key === "ContextMenu" || (key === "F10" && shiftKey)) return "long_press";
  if (role !== "slider") return undefined;
  if (key === "ArrowUp" || key === "ArrowRight") return "increment";
  return key === "ArrowDown" || key === "ArrowLeft" ? "decrement" : undefined;
}

// `ends` has the last child so far of each element that got one.
function putItem(root, nodes, ends, item) {
  let node = nodes.get(item.id);
  if (node?.item.role !== item.role) {
    node?.element.remove();
    node = { element: root.ownerDocument.createElement("div") };
    node.element.dataset.id = item.id;
    nodes.set(item.id, node);
  }
  const { element, item: last } = node;
  node.item = item;
  if (last?.hash !== item.hash || last.state !== item.state) describeItem(element, item);
  const holder = nodes.get(item.container);
  placeItem(node, holder?.item);

  const parent = holder?.element ?? root;
  const end = ends.get(parent) ?? holder?.filler;
  const next = end ? end.nextSibling : parent.firstChild;
  if (next !== element) parent.insertBefore(element, next);
  ends.set(parent, element);
  if (item.is.scrolling) fitScroll(node, last);
}

function placeItem(node, holder) {
  const [x, y, width, height] = node.item.rect;
  let left = x - (holder?.rect[0] ?? 0);
  let top = y - (holder?.rect[1] ?? 0);
  if (holder?.is.across) left += holder.scroll;
  else top += holder?.scroll ?? 0;
  const place = [left, top, width, height].map((length) => `${length.toFixed(1)}px`);
  if (node.place === place.join()) return;
  node.place = place.join();
  const { style } = node.element;
  [style.left, style.top, style.width, style.height] = place;
}

// Moving onto an element out of view scrolls what holds it, as anywhere in a page.
function fitScroll(node, last) {
  const { element, item } = node;
  if (!node.filler) {
    node.filler = element.ownerDocument.createElement("div");
    element.prepend(node.filler);
  }
  const { across } = item.is;
  const length = `${Math.ceil(item.rect[across ? 2 : 3] + item.scrollMax)}px`;
  node.filler.style.width = across ? length : "1px";
  node.filler.style.height = across ? "1px" : length;
  if (last?.scroll === item.scroll) return;
  if (across) element.scrollLeft = item.scroll;
  else element.scrollTop = item.scroll;
}

const isField = ({ role }) => role === "textbox" || role === "searchbox";

function describeItem(element, item) {
  const { role, is, label, value, hint, range } = item;
  const isHolder = HOLDERS.includes(role);
  const isRanged = role === "slider" || role === "progressbar";
  const isChecked = ["checkbox", "switch", "radio"].includes(role);
  const said = isRanged || isField(item) ? label : [label, value].filter(Boolean).join(", ");
  const isControl = isRanged ? role === "slider" : CONTROLS.includes(role) || is.active;
  const isReachable = isControl && !isHolder && !is.disabled;
  const [min, max, now] = is.ranged ? [...range].map((number) => `${+number.toPrecision(6)}`) : [];
  const percent = max > min ? `${Math.round((now - min) / (max - min) * 100)}%` : "";
  const attributes = {
    role: role === "group" && !label ? "" : role,
    "aria-label": role && said,
    "aria-description": hint,
    "aria-level": role === "heading" && 2,
    "aria-selected": role === "tab" && String(is.selected),
    "aria-current": is.selected && role !== "tab" && !isChecked && "true",
    "aria-checked": isChecked && (item.checked ?? String(is.selected)),
    "aria-expanded": item.expanded,
    "aria-disabled": is.disabled && "true",
    "aria-busy": is.busy && "true",
    "aria-valuemin": isRanged && min,
    "aria-valuemax": isRanged && max,
    "aria-valuenow": isRanged && now,
    "aria-valuetext": isRanged && (value || percent),
    // Taken away, an element that has the keyboard would lose it.
    tabindex: isReachable ? "0" : element.hasAttribute("tabindex") && "-1",
  };
  for (const [name, text] of Object.entries(attributes)) {
    if (text) element.setAttribute(name, text);
    else element.removeAttribute(name);
  }
  element.className = is.scrolling ? "scroll" : isHolder ? "" : "leaf";
  if (!role) element.textContent = said;
  if (isField(item)) element.textContent = value;
}

function frameLoop(sideMax, canvas, app) {
  let hasEnded = false;
  let isShown = false;
  let hasTold = false;
  let ratio;
  let ratioQuery;
  let next;
  let timer;
  let isMeasuring = false;
  let asks = [];
  let flips = 0;
  let drawnAt = -Infinity;
  let touchedAt = -Infinity;

  function resize(width, height) {
    isShown = width >= 1 && height >= 1;
    if (width >= 1 && height < 1 && !hasTold) {
      console.warn(NO_HEIGHT, canvas.parentElement.parentElement);
    }
    // One that was shown once may be closed on purpose.
    hasTold ||= width >= 1;
    app.zigui_resize(width, height, Math.min(ratio, sideMax / width, sideMax / height));
  }

  // Drawn here as well: this runs after the frame callback, so the browser would otherwise
  // show the last frame stretched to the new size.
  const observer = new ResizeObserver(([entry]) => {
    ratio = devicePixelRatio;
    resize(...pointsOf(canvas, entry));
    isMeasuring = true;
    app.zigui_frame();
    isMeasuring = false;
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
    ratioQuery?.removeEventListener("change", observe);
    ratioQuery = matchMedia(`(resolution: ${ratio}dppx)`);
    ratioQuery.addEventListener("change", observe);
  }

  function frame() {
    const startedAt = performance.now();
    if (startedAt - drawnAt < DRAW_GAP_MS || startedAt - touchedAt < TOUCH_START_MS) {
      next = requestAnimationFrame(frame);
      return;
    }
    next = undefined;
    // The query does not report a screen that the developer tools emulate.
    if (ratio !== devicePixelRatio) observe();
    app.zigui_frame();
    // A frame that took long to draw is not close to the next one.
    drawnAt = Math.min(drawnAt, startedAt);
  }

  function schedule(delay) {
    // The app draws nothing without a size, and the observer calls it once there is one.
    if (!isShown || hasEnded || next !== undefined) return;
    clearTimeout(timer);
    if (delay > 0) timer = setTimeout(schedule, delay, 0);
    else next = requestAnimationFrame(frame);
  }

  function end() {
    hasEnded = true;
    ratioQuery.removeEventListener("change", observe);
    observer.disconnect();
    cancelAnimationFrame(next);
    clearTimeout(timer);
  }

  // The page may give less or more, so what it gave is read back for the frame being drawn.
  function setHeight(points) {
    const zoom = canvas.currentCSSZoom ?? 1;
    const asked = { points, across: canvas.clientWidth, at: performance.now() };
    const [last, before] = asks;
    // A scrollbar of the page that comes and goes with the height would do so for good.
    const isBack = before?.points === points && before.across === asked.across
      && last.across !== asked.across && asked.at - before.at < 500;
    flips = isBack ? flips + 1 : 0;
    if (flips > 3 && points < last.points) return;
    asks = [asked, last];
    // A box that changes while it is measured is reported to the page as an error.
    if (isMeasuring) {
      observer.unobserve(canvas);
      requestAnimationFrame(() => hasEnded || observe());
    }
    const side = Math.max(Math.ceil(points * ratio), 1) / ratio;
    setStyle(canvas.parentElement, "height", `${side / zoom}px`);
    // Not in sight: measured once it is.
    if (canvas.clientWidth === 0) return;
    const { width, height } = getComputedStyle(canvas);
    resize(parseFloat(width) * zoom, parseFloat(height) * zoom);
  }

  function drawn() {
    drawnAt = performance.now();
  }

  function touched({ type, pointerType, isPrimary }) {
    if (!isPrimary) return;
    const isLanding = type === "pointerdown" && pointerType !== "mouse";
    touchedAt = isLanding ? performance.now() : -Infinity;
  }

  observe();
  resize(canvas.clientWidth, canvas.clientHeight);
  return { schedule, setHeight, drawn, touched, end, ended: () => hasEnded };
}

// How large a point of the app is on the screen, in CSS pixels, where a transform scales it.
function scaleOf(canvas, box) {
  const zoom = canvas.currentCSSZoom ?? 1;
  const x = box.width / (canvas.offsetWidth * zoom) || 1;
  const y = box.height / (canvas.offsetHeight * zoom) || 1;
  return { x, y };
}

// The box in device pixels is exact, but on an emulated screen it is not in that screen's pixels.
function pointsOf(canvas, { contentRect, devicePixelContentBoxSize: box }) {
  const zoom = canvas.currentCSSZoom ?? 1;
  const points = [contentRect.width * zoom, contentRect.height * zoom];
  if (!box) return points;
  const sides = [box[0].inlineSize, box[0].blockSize];
  const isExact = sides.every((side, i) => Math.abs(side - points[i] * devicePixelRatio) <= 1);
  return isExact ? sides.map((side) => side / devicePixelRatio) : points;
}
