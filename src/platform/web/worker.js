// Runs one job of the app, in an instance of its own over the app's memory.
async function run({ module, memory, index, stackTop, origin }) {
  // The page is not at hand here: of all the app may ask of it, a job gets the time.
  const page = { now_ms: () => performance.timeOrigin - origin + performance.now() };
  const zigui = new Proxy(page, { get: (own, name) => own[name] ?? (() => 0) });
  const { exports } = await WebAssembly.instantiate(module, { zigui, env: { memory } });
  exports.__stack_pointer.value = stackTop;
  try {
    const isWhole = exports.zigui_run_job(index);
    if (!isWhole) throw new Error("zigui: a background job used more than its 1 MB of stack");
  } catch (error) {
    exports.__stack_pointer.value = stackTop;
    exports.zigui_lose_job(index);
    throw error;
  }
  postMessage("done");
}

onmessage = ({ data }) => run(data).catch(reportError);
