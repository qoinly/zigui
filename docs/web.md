# Web

A zigui app runs in a browser through the same node-tree API as on the desktop. It is
compiled to WebAssembly and draws with WebGPU, or else WebGL 2, into a canvas inside an
element of your page. This is meant for a gallery, a demo or a playground next to other
content; for a product, the native backends do more.

Where the browser has no WebGPU, the same `app.wasm` is drawn with WebGL 2. Only the edges of
slanted lines look a little different. Browsers offer WebGPU to pages served over HTTPS or from
`localhost`, and nowhere else.

## Building

`examples/web-app` is a complete app. `zig build` there writes five files to `zig-out/web`:

| File | What it is |
|---|---|
| `app.wasm` | the app |
| `zigui.js` | the glue between the app and the browser (`src/platform/web/host.js`) |
| `webgl.js` | loaded by `zigui.js`, from the same folder, only where there is no WebGPU |
| `app.js` | your script, which loads the app |
| `index.html` | your page |

```sh
cd examples/web-app
zig build -Doptimize=small
python3 -m http.server -d zig-out/web
```

Any static server will do, as long as it sends `.wasm` files as `application/wasm`. A page
with a Content Security Policy needs `'wasm-unsafe-eval'` in its `script-src`.

The target is `wasm32-freestanding`, with `exe.entry = .disabled` and `exe.rdynamic = true` so
that the page can call what the app exports:

```zig
export fn start() bool {
    const app = zigui.App.init(.{ .title = "zigui", .size = .{ 800, 600 } }) catch return false;
    app.run(&state, .{ .body = body }) catch return false;
    return true;
}
```

`app.run` returns at once on the web, so the state must outlive `start`: keep it in a
file-level variable. Set `std_options.logFn` as well, because the default writes to stderr,
which a page does not have.

## Loading

```js
import { load } from "./zigui.js";

const { app, unload } = await load(document.querySelector("#app"), "app.wasm");
app.start();
```

`load(element, url, options)` resolves to the app's exports and to `unload`, which gives back
the element and the GPU. Stop the app first (export a function that calls `app.deinit()`) and
call nothing of it afterwards. It rejects when the browser has neither WebGPU nor WebGL 2. An
element holds one app; a page can hold several, though with WebGL 2 a browser takes back the
oldest ones once there are more than it allows, 16 in Chrome.

| Option | Default | Meaning |
|---|---|---|
| `lost` | none | called with a reason when the GPU goes away; the page can then load again |
| `autofocus` | `true` | an app that shows a focused field takes the keyboard, if nothing else on the page has it. `false` waits for a press |
| `height` | none | `"content"` makes the element as high as what the app shows |

The element is empty until the app has loaded, which a phone's connection makes a wait to
notice. Build with `-Doptimize=small`, serve the files compressed, and have the page's head ask
for them, or each is only found once the one before it has come:

```html
<link rel="modulepreload" href="zigui.js">
<link rel="preload" href="app.wasm" as="fetch" type="application/wasm" crossorigin>
```

Let the browser keep the files for a while (`Cache-Control: max-age=600`): with `no-cache`,
Safari asks for `app.wasm` a second time.

Do not stop or unload the app from a `focusout` or `blur` handler: it may be in the middle of
a frame.

## Size

The page sets the size of the element, and the app follows it. The element needs a height:

```css
#app { height: 480px; }
```

`height: 100%` works when every element around it has a height too. A `min-height` alone does
not: the canvas inside then has no height, nothing is drawn, and the console says so.

With `height: "content"` it is the other way around: the element takes the page's width and
becomes as high as what `body` returns needs, frame by frame. To limit it, make the element a
column, without which the app overflows a `max-height`. Past the maximum, a scroll in the app
scrolls:

```css
#app { display: flex; flex-direction: column; min-height: 200px; max-height: 80vh; }
```

The minimum also keeps room for the app while it loads. The height must not follow
`frame.size.height`, which it sets. An overlay gets no more height than the body has. A very high
app costs memory: for a long list, a fixed height and a scroll are better.

## Keyboard

While the app has the keyboard, it gets the keys, Tab included. Escape and then Tab within two
seconds leaves the app for the next thing on the page. A screen reader tells this when it
reaches the app; it takes the app's name from the element's `aria-label` or `aria-labelledby`,
or else from the page's title.

The browser keeps its own shortcuts, except the ones an editor uses and the ones the app asks
for with [`zigui.shortcut`](input.md#keyboard-shortcuts). On Windows and Linux, Alt with a
character and Alt+Left/Right are always the browser's. A code editor's block comment is Ctrl+Alt+/
on Windows too, unless the layout types a character with it.

Text comes through the browser, so input methods and soft keyboards work. While a phone's
keyboard covers the app, `zigui.keyboard_inset()` tells how much of it, and a scroll keeps the
focused field above it, as on Android and iOS. While the page is zoomed in, it stays as it was.
On a Mac, the keys that move the caret follow the Linux rules.

## Mouse wheel

The wheel scrolls what is under the pointer in the app. Where nothing can scroll that way, it
scrolls the page. One turn of the wheel stays with whichever it started on.

`zigui.scroll` and the kit take care of this. Code of your own that reads `wheel_dx` or
`wheel_dy` from a `PaintContext` must call `note_wheel` on it in every frame, or the page gets
the wheel instead:

```zig
pc.note_wheel(.{ x, y, w, h }, 1, offset, max_offset);
```

The number is what the wheel moves: 0 across, 1 down, and 2 where a wheel that turns down moves
something across. Move that by `pc.wheel_across()`, which leaves out a finger that goes down. A
finger's scroll comes as a wheel too, so ask `pc.pointer_over(x, y, w, h)` whether it is meant
for your code, and not `is_hovered`, which is false while a finger scrolls.

## Touch

A finger that sets off up or down scrolls what is under it in the app, or takes the control it
landed on, such as a slider. Where nothing in the app moves that way, it scrolls the page, and
the app's touch is cancelled. Drags to the side are always the app's, and two fingers zoom the
page. A carousel keeps every drag that starts on it, so leave the page some room beside one.

On an iPhone or iPad a scroll coasts and gives at its ends as the system's own scrolls do;
elsewhere it coasts as on Android and stops at the end.

At the top of a page, pulling down can reload it. An app that fills the window turns that off
in the page's style:

```css
body { overscroll-behavior: none; }
```

## Screen readers

A page is not told whether a screen reader runs, so the first thing in the app's element is a
button that only a screen reader and the Tab key find: "Turn on screen reader support".
Pressing it puts an invisible element over the canvas for everything the [semantics
tree](semantics.md) holds, with the ARIA role, name and state that belong to it. Until then the
tree is not built.

Tab goes through these elements and on to the rest of the page, and from a field too, so an
editor gets no Tab while the tree is on. Enter, Space, Escape and a slider's arrow keys work on
them, and zigui draws a ring around the one that has the keyboard. Moving onto one that is out
of view scrolls the app. Shortcuts set with `zigui.shortcut` keep working. Opening a dialog
moves the reader into it, and closing it moves the reader back.

When a control goes away and another takes its id, the new one has the keyboard. Give the rows
of a list a [key](semantics.md#identity), and each keeps its own.

On a phone the elements take the finger instead of the canvas, so with the tree on, a drag
moves no slider. A screen reader's own gestures do.

A field is edited in the one hidden element that takes the keyboard. It has the field's name,
and its value when it gets the keyboard, but moving the caret in it is not read out. Of an
editor of many lines only the name is read.

`-Dsemantics=false` leaves all of it out of the app, and the button with it.

## Clipboard

Ctrl+C, Ctrl+X and Ctrl+V work as on the desktop. A pasted text is cut at 4096 bytes. A
button that pastes can only see what was last copied or pasted inside the app, because a
browser lets a page read the clipboard only with a paste.

## Background jobs

A [`zigui.background`](android.md#background-work) job runs at once, in the frame that submits
it, unless the app is built for threads:

```zig
const wasm = std.Target.wasm;
const target = b.resolveTargetQuery(.{
    .cpu_arch = .wasm32,
    .os_tag = .freestanding,
    .cpu_features_add = wasm.featureSet(&.{ .atomics, .bulk_memory }),
});
// ...
exe.root_module.single_threaded = false;
exe.import_memory = true;
exe.shared_memory = true;
exe.initial_memory = 256 * std.wasm.page_size;
exe.max_memory = 16384 * std.wasm.page_size;
```

The two sizes are the ones that `zigui.js` gives; an app that needs more than the first at its
start changes both there. A job then runs in a worker of its own, which ends with it; past
eight, and from within a job, it runs at once. It has 1 MB of stack. `deinit` waits for the
jobs that still run, and `unload` leaves them running, so cancel a long one first. Put
`src/platform/web/worker.js` next to `zigui.js`, and serve both the page and that file with
these headers, as browsers ask of pages that share memory:

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

Without them the same build works, with its jobs run at once. In an app built for threads,
allocate with `zigui.gpa`: the allocator that Zig has for WebAssembly is for one thread.

## What is missing

- Icons from the `.native` source, which draw nothing; the `.bundled` ones do.
- Video frames, file dialogs, file drops, further windows and the `napi` surface.
- Kerning, ligatures and joined scripts such as Arabic: the browser gives no glyph positions.
- Images wider or higher than 8192 pixels, or than the GPU allows with WebGL 2.
