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
// Some soft keyboards tell of no deletion while there is nothing to delete.
const FILLER = " ";
// The app holds 32 keys between frames, and other keys are lost.
const KEYS_PER_FRAME = 16;
// In the order of the app's Phase.
const TOUCH_PHASES = ["pointerdown", "pointermove", "pointerup", "pointercancel"];
// A finger that moved further than this, in CSS pixels, was dragging.
const TAP_SLOP = 10;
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

async function openDevice() {
  const adapter = await navigator.gpu?.requestAdapter();
  if (!adapter) throw new Error("this browser has no WebGPU");
  return adapter.requestDevice();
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
      const code = new TextDecoder().decode(bytes(wgsl, length));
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

    join_glyph(at, length) {
      const text = new TextDecoder().decode(bytes(at, length));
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

const elementsInUse = new WeakSet();

// Draws in a canvas of its own that fills `element`, an empty block of the page. The page sets its
// size: a minimum height, its own or that of the column it grows in, leaves the canvas without a
// height. Resolves to the app's exports and `unload`, which gives back the element and the GPU:
// stop the app first, and call nothing of it after. `lost` is called when the GPU goes away by
// itself; the page can then load again.
export async function load(element, url, lost) {
  if (element.localName === "canvas") throw new Error("give the app an element, not a canvas");
  if (elementsInUse.has(element)) throw new Error("this element already has an app");
  elementsInUse.add(element);
  const canvas = addCanvas(element);
  function release() {
    canvas.remove();
    elementsInUse.delete(element);
  }
  const opening = openDevice();
  try {
    const compiling = WebAssembly.compileStreaming(fetch(url));
    const [device, module] = await Promise.all([opening, compiling]);
    return await start(canvas, device, module, release, lost);
  } catch (error) {
    opening.then((device) => device.destroy(), () => {});
    release();
    throw error;
  }
}

function addCanvas(element) {
  const canvas = element.ownerDocument.createElement("canvas");
  // Each frame sets the pixels from the size in the page, so that size must not come from them.
  // The page's rules for a canvas stay out, but what it says of the element still holds, such as
  // that it is hidden.
  canvas.style = `all: unset !important; display: block !important; width: 100% !important;
    height: 100% !important; contain: size !important; writing-mode: horizontal-tb !important`;
  element.append(canvas);
  return canvas;
}

async function start(canvas, device, module, release, lost) {
  let app;
  let loop;
  let memory;
  const clipboard = { text: "" };
  let editor;
  let input;
  const bytes = (at, length) => new Uint8Array(memory.buffer, at, length);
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
    },
    stop_input: () => input?.abort(),
    place_editor: (...place) => editor.place(...place),
    offer_focus: () => editor.offerFocus(),
    ...clipboardImports(bytes, clipboard),
    ...gpuImports(device, canvas, bytes, () => loop.ended() || app.zigui_redraw()),
    ...textImports(bytes),
  };
  app = (await WebAssembly.instantiate(module, { zigui })).exports;
  memory = app.memory;
  loop = frameLoop(device, canvas, app);

  function end() {
    loop.end();
    input?.abort();
    // Otherwise Firefox may give the page no more frames.
    canvas.getContext("webgpu").unconfigure();
    release();
  }
  device.lost.then(({ message }) => {
    if (loop.ended()) return;
    end();
    lost?.(message);
  });
  function unload() {
    if (loop.ended()) return;
    end();
    device.destroy();
  }
  return { app, unload };
}

// `clipboard.text` is what the user last pasted in the app or the app last copied.
function clipboardImports(bytes, clipboard) {
  return {
    read_clipboard(at, max) {
      return new TextEncoder().encodeInto(clipboard.text, bytes(at, max)).written;
    },
    write_clipboard(at, length) {
      clipboard.text = new TextDecoder().decode(bytes(at, length));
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
  const text = canvas.ownerDocument.createElement("textarea");
  Object.assign(text, { value: FILLER, inputMode: "none", autocomplete: "off", spellcheck: false });
  text.setAttribute("autocapitalize", "off");
  text.setAttribute("autocorrect", "off");
  // Fixed, so that it takes no room in the page. Under 16px a phone zooms in on it.
  text.style = `all: unset !important; position: fixed !important; left: 0 !important;
    top: 0 !important; width: 1px !important; height: 1px !important; opacity: 0 !important;
    font: 16px system-ui !important; white-space: pre !important; overflow: hidden !important;
    pointer-events: none !important; color: fieldtext !important; background: field !important;
    text-decoration: underline !important`;
  canvas.after(text);
  return text;
}

function followCaret(canvas, text) {
  let caret = [0, 0];

  // Measured, as an ancestor may be what a fixed element is placed in, and may scale it.
  function moveToCaret() {
    setStyle(text, "left", "0px");
    setStyle(text, "top", "0px");
    const start = text.getBoundingClientRect();
    const box = canvas.getBoundingClientRect();
    const scale = box.width / canvas.offsetWidth || 1;
    setStyle(text, "left", `${(box.left - start.left) / scale + caret[0]}px`);
    setStyle(text, "top", `${(box.top - start.top) / scale + caret[1]}px`);
  }

  function place(x, y, height, mode, secure) {
    text.inputMode = INPUT_MODES[mode];
    setStyle(text, "-webkit-text-security", secure ? "disc" : "none");
    if (mode === 0 || (caret[0] === x && caret[1] === y)) return;
    caret = [x, y];
    setStyle(text, "height", `${height}px`);
    moveToCaret();
  }

  return { place, moveToCaret };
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

  const { place, moveToCaret } = followCaret(canvas, text);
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
    place,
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

function listenKeys(text, app, { sendKey, typeText }, on) {
  let hasEscaped = false;
  // Some browsers also send the letter of a shortcut they have no use for as text.
  let isMuted = false;

  const unmute = () => {
    isMuted = false;
  };
  on("keyup", unmute);
  on("blur", () => {
    unmute();
    hasEscaped = false;
  });
  on("keydown", (event) => {
    const { key, altKey, ctrlKey, metaKey, shiftKey } = event;
    isMuted = false;
    // 229 is a key that the input method took.
    if (event.isComposing || event.keyCode === 229) {
      hasEscaped = false;
      return;
    }
    // Tab is the app's, so Escape before it is the way out for who has no mouse.
    const isLeaving = hasEscaped && key === "Tab";
    if (key !== "Shift") hasEscaped = key === "Escape";
    if (isLeaving) return;

    const isAltGraph = event.getModifierState("AltGraph");
    const isPrimary = IS_APPLE ? metaKey : ctrlKey && !isAltGraph;
    const isControl = IS_APPLE && ctrlKey;
    const isAlt = altKey && !isAltGraph;
    const named = KEYS.indexOf(key);
    // Alt opens the browser's menus and goes through its history.
    const isBrowserAlt = isAlt && !IS_APPLE && !isPrimary;
    if (isBrowserAlt && (named < 0 || /^Arrow(Left|Right)$/.test(key))) {
      isMuted = true;
      return;
    }
    // Other characters come as text, which an input method may have changed.
    if (named < 0 && (!(isPrimary || isControl) || [...key].length !== 1)) return;
    const letter = key > "~" && /^Key[A-Z]$/.test(event.code) ? event.code[3].toLowerCase() : key;
    const isTools = shiftKey || (IS_APPLE && altKey);
    const kept = isTools ? BROWSER_CHORDS + BROWSER_SHIFT_CHORDS : BROWSER_CHORDS;
    if (isPrimary && kept.includes(letter.toLowerCase())) return;

    event.preventDefault();
    const mods = isPrimary | (shiftKey << 1) | (isAlt << 2) | (isControl << 3);
    // Moves between fields: what came before is for this one, and what follows for the next.
    if (key === "Tab") app.zigui_frame();
    sendKey(Math.max(named, 0), named < 0 ? letter.codePointAt(0) : 0, mods);
    if (key === "Tab") app.zigui_frame();
    // Safari lets a page write to the clipboard only while it handles the key.
    if (isPrimary && /^[cx]$/i.test(letter)) app.zigui_frame();
  });
  on("beforeinput", (event) => {
    // Comes whole when the composition ends.
    if (/Composition/.test(event.inputType)) return;
    event.preventDefault();
    const key = {
      insertLineBreak: "Enter",
      insertParagraph: "Enter",
      deleteContentBackward: "Backspace",
      deleteContentForward: "Delete",
    }[event.inputType];
    if (key) sendKey(KEYS.indexOf(key), 0, 0);
    if (event.inputType === "insertText" && !isMuted) typeText(event.data ?? "");
  });
  return {
    forgetEscape: () => {
      hasEscaped = false;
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
  // A tap or a hold; a finger that drags at once only scrolls.
  let isPress = false;
  const follow = ({ clientX, clientY, timeStamp }) => {
    const moved = Math.hypot(clientX - start.clientX, clientY - start.clientY);
    if (moved >= TAP_SLOP && timeStamp - start.timeStamp < HOLD_MS) isPress = false;
  };
  const press = ({ pointerId, button, offsetX, offsetY, shiftKey }) => {
    // So that a drag goes on outside the canvas.
    canvas.setPointerCapture(pointerId);
    captured = pointerId;
    app.zigui_pointer_down(button, offsetX, offsetY, shiftKey);
  };

  // The app only tells of a change from its first cursor.
  setStyle(canvas, "cursor", CURSORS[0]);
  // Otherwise the browser takes a finger's drag for a scroll of the page.
  setStyle(canvas, "touch-action", "pinch-zoom");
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
      start = event;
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
      follow(event);
      touch(event);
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
    // What the finger last moved is scrolled while it is down, or the release would drop it.
    app.zigui_frame();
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

  on("wheel", (event) => {
    // The browser's own zoom, and a pinch on a touchpad.
    if (event.ctrlKey) return;
    event.preventDefault();
    endLostTouch(event);
    if (!isCaptured()) move(event, false);
    const unit = [1, LINE_POINTS, canvas.clientHeight][event.deltaMode];
    let dx = event.deltaX * unit;
    let dy = event.deltaY * unit;
    // Not every browser turns a wheel sideways for Shift itself.
    if (event.shiftKey && dx === 0) [dx, dy] = [dy, 0];
    app.zigui_wheel(-dx, -dy);
  });
}

function frameLoop(device, canvas, app) {
  const max = device.limits.maxTextureDimension2D;
  let hasEnded = false;
  let isShown = false;
  let hasTold = false;
  let ratio;
  let ratioQuery;
  let next;
  let timer;

  function resize(width, height) {
    isShown = width >= 1 && height >= 1;
    if (width >= 1 && height < 1 && !hasTold) console.warn(NO_HEIGHT, canvas.parentElement);
    // One that was shown once may be closed on purpose.
    hasTold ||= width >= 1;
    app.zigui_resize(width, height, Math.min(ratio, max / width, max / height));
  }

  // Drawn here as well: this runs after the frame callback, so the browser would otherwise
  // show the last frame stretched to the new size.
  const observer = new ResizeObserver(([entry]) => {
    ratio = devicePixelRatio;
    resize(...pointsOf(canvas, entry));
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
    ratioQuery?.removeEventListener("change", observe);
    ratioQuery = matchMedia(`(resolution: ${ratio}dppx)`);
    ratioQuery.addEventListener("change", observe);
  }

  function frame() {
    next = undefined;
    // The query does not report a screen that the developer tools emulate.
    if (ratio !== devicePixelRatio) observe();
    app.zigui_frame();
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

  observe();
  resize(canvas.clientWidth, canvas.clientHeight);
  return { schedule, end, ended: () => hasEnded };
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
