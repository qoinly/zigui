const canvas = document.querySelector("canvas");
const output = document.querySelector("output");

const { instance } = await WebAssembly.instantiateStreaming(fetch("app.wasm"), {
  zigui: { now_ms: () => performance.now() },
});
const app = instance.exports;

let scale = 0;

function resize() {
  scale = devicePixelRatio;
  app.zigui_resize(canvas.clientWidth, canvas.clientHeight, scale);
}

function frame() {
  if (scale !== devicePixelRatio) resize();
  app.zigui_frame();
  output.textContent = `${app.prims_drawn()} primitives`;
  requestAnimationFrame(frame);
}

resize();
if (!app.start()) throw new Error("the app did not start");
new ResizeObserver(resize).observe(canvas);
requestAnimationFrame(frame);
