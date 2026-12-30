# External frames

A `frame` node draws a GPU texture you own (a decoded video frame, a remote
screen, a camera feed) and fits it into the layout like any other node. zigui
imports the texture as NV12, does the YUV to RGB conversion in the shader, and never reads the
pixels itself.

You bring the decoder, the network, and the buffer pool; zigui just draws what you
hand it. `examples/frame_demo.zig` is a full producer.

## FrameSource

A `FrameSource` passes frames from your decode thread to zigui's render thread. It
holds a lock-free triple buffer: the decoder publishes the latest frame, the
renderer takes the newest and drops the rest. Neither side waits on the other.

```zig
var source = zigui.FrameSource.init(zigui.renderer_handle());
defer source.deinit();
```

| Method | Thread | What it does |
|---|---|---|
| `init(renderer)` | render | create it over the backend renderer (`renderer_handle()`) |
| `submit_surface(pixel_buffer, meta)` | decode | publish the newest frame; drops any unread one |
| `acquire()` | render | take the newest frame for this draw (`?Current`), or null |
| `deinit()` | render | release the source and its textures |

`renderer_handle()` returns the backend renderer, and only works inside a render
pass. `pixel_buffer` is the platform texture your decoder fills: a `CVPixelBuffer`
(IOSurface-backed NV12) on macOS, a `zigui.FrameSurface` on Windows and Linux. All
three import a producer's GPU texture zero-copy (IOSurface on macOS, dmabuf on
Linux, a same-device or shared NT-handle texture on Windows); a Windows
decode-only array falls back to a GPU-side copy.

## The node

```zig
fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    return zigui.frame(&app.source, .{ .fit = .contain });
}
```

| `FrameOpts` | Type | Default | Meaning |
|---|---|---|---|
| `fit` | `FrameFit` | `.contain` | how the source maps into the node rect |
| `opacity` | `f32` | `1.0` | blend factor |

| `FrameFit` | Meaning |
|---|---|
| `.contain` | scale to fit, keep aspect (letterbox) |
| `.cover` | scale to fill, keep aspect (crop) |
| `.fill` | stretch to the rect, ignore aspect |
| `.native` | 1:1 source pixels, centered |

## Static images

A `frame` is for *live* pixels. For a decoded still (a PNG or JPEG
bundled with the app, an avatar, an icon sheet), use an `ImageSource` and the
`image` node. It uploads one texture once, drops the CPU copy, and (unlike
`frame`) does **not** keep the render loop animating; a still needs no repaint.

```zig
const App = struct { logo: zigui.ImageSource };

// once, at startup (App owns it; it must not move after the first draw):
app.logo = try zigui.ImageSource.decode(gpa, @embedFile("logo.png"));
defer app.logo.deinit();

// in the view:
zigui.image(&app.logo, .{ .fit = .contain })
```

The decoders are pure Zig, no C dependency (PNG and JPEG).
A JPEG may be up to 16384 pixels a side and 128 megapixels, 64 if it is progressive; a larger
one gives `error.Unsupported`. A JPEG cut short decodes to what arrived: the rows so far over
gray, or the whole picture less sharp when it is progressive. Damaged picture data
usually gives a picture too, not an error.

| `ImageSource` method | What it does |
|---|---|
| `decode(gpa, bytes) !ImageSource` | decode PNG or JPEG bytes into an image source |
| `init_rgba(gpa, rgba, width, height) !ImageSource` | take already-decoded 8-bit RGBA (`width*height*4`); the input is not retained |
| `dims() [2]f32` | source pixel size |
| `lost() bool` | the texture went with its GPU device; the image draws nothing until `reload` |
| `reload(bytes) !void` | decode the encoded bytes again after a loss; uploaded on the next draw |
| `deinit()` | free the CPU copy and destroy the GPU texture (call when off-screen) |

An image can lose its texture. On Android the GPU device goes with the surface when the app is
left, and every texture made on it goes too; macOS, iOS and Windows keep theirs. An image keeps
no pixels once uploaded, so its owner hands the encoded bytes over again: check `lost()` while
building the view and call `reload` with the same bytes, and the image is back on that frame.
Keep the bytes as long as the image is shown (an embedded file, the response a view shows).
An image made with `init_rgba` has no bytes to reload from: its owner rebuilds it, `deinit` then
`init_rgba` again from its own pixels, when `lost()` is true.

```zig
if (app.logo.lost()) app.logo.reload(@embedFile("logo.png")) catch {};
```

Video frames follow the same rule. A surface the app feeds pixels to (`init_bgra`, `init_nv12`)
makes its planes again on its next draw by itself. One bound to an outside buffer (a shared
NV12 surface, a dmabuf or an AHardwareBuffer import) reads `lost()` after the device went and
draws nothing: make a new one on the renderer there is now. That holds whether or not it was
drawn before the device went. `zigui.FrameSurface.lost()` is there on Windows too, where it is
always false (the device lives as long as the window); on macOS and iOS a frame is the app's own
`CVPixelBuffer`, which a renderer never loses.

A renderer holds at most 256 images and frames at once, and 64 outside-buffer frames made but
not drawn yet. Past either a new one draws nothing (or, for the second, is freed only by its
owner's `deinit`), and the log says so once. At most 64 renderers (windows) are alive at once;
one more fails to open.

`image(source, opts)` takes the same `FrameOpts` (`fit`, `opacity`) and `FrameFit`
values as `frame` above; it fills its cell (`grow` 1) and letterboxes per `fit`
(default `.contain`). The texture is owned by `source`; the node only references
it. With raw pixels from your own decoder, skip `decode` and hand them to
`init_rgba`.

The GPU scales a texture with a linear filter and no mipmaps, so a picture much larger than its
box comes out soft. For a logo or an icon shown at a fixed size, keep it at 1x, 2x and 3x that
size and draw it with `image_set`, which picks the smallest one at or above the screen's density
(a 150% screen gets the 2x one, shrunk a little), or the nearest one there when some are left
out:

```zig
zigui.image_set(.{ .x1 = &app.logo_1x, .x2 = &app.logo_2x, .x3 = &app.logo_3x }, .{ .fit = .contain })
```

## Colorspace

`submit_surface` takes a `FrameMeta` so the YUV to RGB matrix is built once per format
change, not per pixel.

```zig
source.submit_surface(pixel_buffer, .{ .colorspace = .bt709, .range = .limited });
```

| `FrameMeta` | Type | Default |
|---|---|---|
| `colorspace` | `bt601` \| `bt709` \| `bt2020` | `bt709` |
| `range` | `limited` \| `full` | `limited` |

## Threading

The decode thread calls `submit_surface` as fast as it decodes; the render thread
calls `acquire` once a frame. A slow display never backs up the decoder, and a fast
decoder never starves the display; the extra frames are dropped.
