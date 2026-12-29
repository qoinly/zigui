import { load } from "./zigui.js";

const lost = (reason) => {
  document.body.textContent = `The GPU stopped: ${reason}. Reload the page to go on.`;
};
const { app } = await load(document.querySelector("#app"), "app.wasm", { lost });
if (!app.start()) throw new Error("the app did not start");
