import { load } from "./zigui.js";

const { app } = await load(document.querySelector("#app"), "app.wasm", (reason) => {
  document.body.textContent = `The GPU stopped: ${reason}. Reload the page to go on.`;
});
if (!app.start()) throw new Error("the app did not start");
