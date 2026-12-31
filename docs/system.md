# System integration

Clipboard, fullscreen, and display enumeration act on the window drawing the
current frame; call them from a view fn. Everything else the OS exposes
(notifications, haptics, battery, links, the file picker, biometrics, and more)
lives under the native-API namespace `zigui.napi.*`, covered in [Native APIs](#native-apis-napi)
below.

## Clipboard

Write plain text from any platform:

```zig
fn copy(app: *App) void {
    zigui.set_clipboard("hello");   // a Copy button
}
```

`zigui.set_clipboard(s)` is the top-level write. To *read* the clipboard or poll
for outside changes, use the `napi.clipboard` domain (all platforms, desktop
included):

| Call | What it does |
|---|---|
| `napi.clipboard.write(text)` | write `text` (same as `zigui.set_clipboard`) |
| `napi.clipboard.write_sensitive(text, expire_seconds)` | write a secret (a password, a recovery phrase): kept off other devices and clipboard history where the platform allows (macOS: current host only plus the nspasteboard.org concealed and transient markers; iOS: local only; Android: marked sensitive, hidden from the preview on API 33+; Windows: the `ExcludeClipboardContentFromMonitorProcessing` marker and `CanIncludeInClipboardHistory`/`CanUploadToCloudClipboard` set to 0, so it stays out of Win+V history and the cloud clipboard; Linux: X11 and Wayland both offer the `x-kde-passwordManagerHint` = `secret` target beside the text, that managers such as Klipper and CopyQ honour by keeping the clip out of their history), dropped by the system after `expire_seconds` on iOS; still clear it yourself elsewhere |
| `napi.clipboard.read(buf)` | read the clipboard into `buf`, returns the slice |
| `napi.clipboard.changed()` | true once when something *outside* this app changed it |
| `napi.clipboard.has_image()` | desktop: true when the clipboard holds an image |
| `napi.clipboard.read_image(buf)` | desktop: read the image into `buf` as PNG, returns the slice, empty when there is nothing usable |
| `napi.clipboard.write_image(png)` | desktop: put a PNG on the clipboard, returns false when it was not taken |

There is one clipboard for the whole app. `changed()` fires once per change and
your own writes don't count, so poll it once a frame. See
`examples/clipboard_demo.zig`.

The three image calls exist on macOS, Windows and Linux only; using one in an Android or iOS
build is a compile error.

- An image is always PNG to the app: at most `napi.clipboard.image_bytes_max` (32 MiB), 16384
  pixels a side and 33.5 million pixels in all, enough for an 8K screen. Both `read_image` and
  `write_image` refuse a larger one. `buf` has to hold the whole file, or `read_image` returns
  nothing.
- macOS reads PNG and TIFF. Windows reads PNG and bitmaps, and `write_image` offers a bitmap
  beside the PNG when it is in one of the usual 8-bit formats. Linux reads and writes `image/png`
  only.
- TIFF and bitmaps are converted during the call, so read on a paste, not every frame. On an
  Apple silicon Mac a 4K bitmap took 0.1 seconds for a screenshot (under 1 MB as PNG) and 0.2 for
  a photo (10 MB). An 8K screenshot took 0.4 seconds; a detailed 8K photo comes out larger than
  32 MiB, so `read_image` returns nothing.
- On Windows `write_image` unpacks the PNG to make the bitmap. On the same Mac that took 0.06
  seconds for a 4K screenshot, 0.2 for a 4K photo and up to 0.6 for an 8K photo.
- On Linux the other app sends the image while `read_image` waits, for 2 seconds at most. On X11
  `has_image` also asks the other app, once after each clipboard change, and waits up to half a
  second. On Wayland `write_image` returns false until the window has had some input.
- On Linux what the app copied stays on the clipboard while the app runs; on X11, while the window
  it was copied from is open.

On Android, `changed()` compares the clip's timestamp and never reads its content, so it
shows no "pasted" toast. While the app is unfocused, Android 10 and up hide the clipboard
from it; `changed()` then reports nothing, and a change made meanwhile shows on the first
poll back in focus. A clear by another app is not reported. An app that clears its own
clip after a delay should do it in focus, after checking `changed()`: unfocused, it cannot
tell whether the clip is still its own.

On Android the clipboard takes text up to what the system carries (around half a million
characters; past that the write fails and the clipboard keeps its clip), and a NUL or an
emoji in it comes back from `read` as it went in.

`write_sensitive` marks the clip with `EXTRA_IS_SENSITIVE`: from API 33
the system preview hides it, and so do keyboards that honour the flag; older versions ignore
it. Android has no per-clip expiry (13 and up clear the clipboard after about an hour), so
`expire_seconds` is yours to act on.

On Linux, `write_sensitive` keeps the same text targets as `write` (`UTF8_STRING`,
`STRING` on X11; `text/plain;charset=utf-8`, `UTF8_STRING`, `text/plain` on Wayland) and
adds `x-kde-passwordManagerHint`, whose content is `secret`. A clipboard manager that does
not know the hint still records the clip. Linux has no clipboard expiry, so
`expire_seconds` is yours to act on here too. On Wayland every clip also lists an empty
`application/x-zigui-clip-` type, by which the app knows its own clip.

## Fullscreen

```zig
zigui.set_fullscreen(true);   // native fullscreen (its own Space on macOS)
const on = zigui.fullscreen();
```

| Fn | What it does |
|---|---|
| `set_fullscreen(enable)` | toggle native fullscreen on the current window |
| `fullscreen()` | whether the current window is fullscreen |

The custom title band hides while fullscreen and comes back on exit; the `titlebar` view
is not built while it is hidden. An app whose band is its toolbar keeps it with
`.titlebar_in_fullscreen = true` in `App.Options` (or `WindowOptions`): the band keeps its
height, drops the window-control gutter (the OS hides those controls), and `f.titlebar`
spans the full width past `content_left`. On macOS the menu bar and the system title strip
still slide over it while the pointer is at the top edge. On mobile,
edge-to-edge / immersive mode is `napi.display.immersive` instead (below). To
minimize or hide the window, see [Window controls](app-window.md#window-controls).

## Displays

List the monitors to size a stream or place a window per screen.

```zig
var i: u32 = 0;
while (i < zigui.display_count()) : (i += 1) {
    const b = zigui.display_bounds(i);  // BoundsF, in points
    ...
}
```

| Fn | What it does |
|---|---|
| `display_count()` | how many displays there are |
| `display_bounds(i)` | display `i`'s frame in points (`BoundsF`); empty if out of range |

See `examples/display_demo.zig`.

## Native APIs (napi)

`zigui.napi.*` wraps the platform's own APIs. It is a **namespace**, not a set of
flat wrappers, so each call is analyzed lazily: an API a target lacks is a compile
error only where a caller actually uses it. That means you can call
`napi.haptics.vibrate` freely in shared code; it only needs to exist on the
targets you build for.

Availability below: **desktop** = macOS / Windows / Linux, **A** = Android,
**i** = iOS. Platform *setup* (Android manifest entries, iOS `Info.plist` keys,
runtime permissions) is covered in [docs/android.md](android.md) and
[docs/ios.md](ios.md); this is the API catalog.

### Feedback & links (A, i; notifications on desktop)

| Call | What it does |
|---|---|
| `napi.haptics.feedback(kind)` | the system's own haptic for what happened (see below) |
| `napi.haptics.vibrate(ms)` | vibrate for `ms` milliseconds (iOS: one medium impact) |
| `napi.links.open_url(url)` | open a URL in the browser / handler app |
| `napi.links.share_text(text)` | raise the system share sheet |
| `napi.links.share_file(name, mime, bytes)` | share `bytes` as a file named `name` through the share sheet (see below) |
| `napi.links.share_outcome()` | `?ShareOutcome` once the share ends: `.shared`, `.cancelled` (show nothing), `.failed` |
| `napi.notifications.post(title, body)` | post a system notification |
| `napi.notifications.set_badge(count)` | the unread count on the app's icon; 0 clears it (desktop, iOS) |
| `napi.notifications.toast(text)` | a transient overlay message (no permission; Android, iOS) |

`share_file` hands the file to whatever the user picks in the sheet: mail, messages, Save to
Files, AirDrop or Nearby Share, another app. The bytes are copied into a file of the app's own
before the call returns, in a fresh folder per share, under `name`, which must be one plain
file name (no folder part, not hidden, at most 200 bytes of UTF-8); `bytes` is not
empty and at most `share_bytes_max` (64 MiB). One share runs at a time: a call while one is
in flight is ignored. Poll `share_outcome` each frame, as for a save:

```zig
zigui.napi.links.share_file("notes.txt", "text/plain", bytes);
// each frame:
if (zigui.napi.links.share_outcome()) |out| switch (out) {
    .shared => app.toast("Shared.", .success),
    .cancelled => {},
    .failed => app.toast("Couldn't share.", .destructive),
};
```

- **iOS**: the file is written to `tmp/zigui-share/<folder>/name` (file protection complete)
  and the sheet (`UIActivityViewController`, a popover in the middle of the window on iPad)
  gets its URL. A destination the user backs out of leaves the sheet up for another pick; the
  share ends when the sheet does, and then the folder is deleted. If the system never says how
  a sheet ended, `share_outcome` stays null; the next `share_file` ends that share and removes
  its folder, so don't block anything on the outcome. What a share left when the app ended goes
  at the next launch. `mime` is unused; the extension in `name` gives the type.
- **Android**: the file is written to `cacheDir/shared/<folder>/name` and offered as
  `content://<package>.zigui.share/<folder>/name` with a one-time read grant, through the
  chooser. That needs `include_share_provider` and the provider in the manifest
  ([Android](android.md#sharing-a-file)); without it the share fails. The file stays until
  the next share (or, at the activity's start, once it is ten minutes old), as the receiving
  app may read it after the chooser is gone. The intent
  carries `mime`; the provider answers a type query by the extension in `name`. Android tells
  a pick from a dismissed chooser only through the chooser's callback, which can land just
  after the result: a share first reported `.cancelled` may then be reported `.shared`.
- **Desktop**: only `notifications.post` and `notifications.set_badge`; any other call in this
  section is a compile error there.
- **Android**: `notifications.set_badge` is a compile error, as launchers have no common one.

A long title or body is cut: to 255 characters of body and 63 of title on Windows, and to 1024
and 256 bytes on macOS and Linux. By platform:

- **macOS**: the app must run from its `.app` bundle, outside `/tmp`, or `post` does nothing.
  The first `post` asks for permission and is shown once the user allows it.
- **iOS**: ask for the notification permission first; the badge needs it too.
- **Windows**: `post` puts the app's icon in the tray, where it stays until the app quits. The
  badge is drawn over the taskbar button; more than 99 shows as `99+`.
- **Linux**: both need a session bus. Set `App.Options.app_id` to the name of the app's
  `.desktop` file: docks and the notification list find the app by it. The badge shows on docks
  that support it (KDE Plasma, Dash to Dock). Some desktops take the notifications down when the
  app quits.

`haptics.feedback` takes a meaning, not a duration: `.selection` (a value changed),
`.light`, `.medium` and `.heavy` (physical actions of that weight), and `.success`,
`.warning` and `.failure` (a task's outcome). iOS plays its feedback generators, Android
its view haptic constants; both stay quiet when the user turned system haptics off.

### Permissions (A, i)

| Call | What it does |
|---|---|
| `napi.permissions.granted(name)` | whether `name` is granted |
| `napi.permissions.status(name)` | `Status` = `granted`, `not_requested`, `declined`, `declined_permanent` |
| `napi.permissions.request(name)` | raise the OS permission prompt |
| `napi.permissions.declared(out, scratch)` | the permissions the app declares |

Names are `"camera"`, `"microphone"`, `"photos"`, `"notifications"`,
`"location"`, etc.

### File picker (A, i)

| Call | What it does |
|---|---|
| `napi.picker.open_file()` | raise the system document picker |
| `napi.picker.pending()` | whether a pick is in flight |
| `napi.picker.take_file()` | `?PickedFile { name, path }` once the user picks; the picker imports a readable local copy into a folder of its own, kept until the app deletes it (the system may clear tmp and cache); a later pick removes only folders left empty |
| `napi.picker.save_file(name, src_path)` | save `src_path`'s contents where the user picks, named `name` (Android's create-document; iOS's document picker in export mode) |
| `napi.picker.save_bytes(name, mime, bytes)` | save `bytes` from memory where the user picks, named `name`; nothing lands on the app's own disk (A, i and desktop, see below) |
| `napi.picker.save_outcome()` | `?SaveOutcome` once the save ends: `.saved`, `.cancelled` (iOS, Android and the desktops' `save_bytes` tell it apart; show nothing), `.failed` |
| `napi.picker.save_result()` | the same as a bool (`true` saved); read one of the two, each yields once |

On the desktops the window's own open and save dialogs take `Window.FilePickerOptions`:
`allowed_extensions` limits the files shown, and `filter_name` is what the dialog calls them
("Images"); empty shows the patterns themselves (`*.png *.jpg`). Linux (zenity) and
Windows show the name; macOS lists the types alone.

`save_bytes` is for content that must not outlive the save on the device, such as a
secret or a recovery kit. It copies `bytes` before it returns, so wipe your buffer right
after the call (`std.crypto.secureZero`); the copy zigui holds is zeroed once the save is
over, saved, cancelled or failed. One save runs at a time: a call while one is in flight is
ignored. Then poll `save_outcome` as for `save_file`.

```zig
zigui.napi.picker.save_bytes("Recovery Kit.pdf", "application/pdf", pdf);
std.crypto.secureZero(u8, pdf);
// each frame:
if (zigui.napi.picker.save_outcome()) |out| switch (out) {
    .saved => app.toast("Saved.", .success),
    .cancelled => {},
    .failed => app.toast("Couldn't save.", .destructive),
};
```

How each platform saves:

- **Android**: `ACTION_CREATE_DOCUMENT` seeded with `name` and `mime`; the bytes cross JNI
  as one `byte[]` (at most 64 MiB; a larger save fails) the activity writes to the chosen
  content URI and then zeroes. The Java heap may have moved the array before then, so
  an old copy can linger in memory until it is reused; none reaches storage. A failed
  write deletes the document the picker created. If the process dies while the picker is
  up, the bytes are gone, the empty document is deleted and the save reads as failed.
- **iOS**: the export picker only takes file URLs, which would mean staging the bytes in
  the app's tmp. So the document picker opens on folders instead: the user picks one (the
  button reads Open, and the name is not editable there), and the bytes are written from
  memory into it as `name`, or `Kit 2.pdf`, `Kit 3.pdf`, ... for `Kit.pdf` when that is
  taken. The write runs on the main thread through a file coordinator, so a folder of
  iCloud Drive or another file provider gets it through its provider. `mime` is unused;
  the extension in `name` gives the type.
- **Desktop**: the save dialog (`Window.save_file`, filtered to `name`'s extension on
  Windows and Linux), then a direct write to the chosen path with no temp file beside
  it. The dialog is modal, so the outcome is ready when the call returns. A new file is
  created owner-only (`0600`) on macOS and Linux; a file the user chose to replace keeps
  its mode. A failed write removes the file. On Linux a missing `zenity` reads as
  cancelled.

Other desktop file dialogs are separate: see `zigui.Window.open_file` / `save_file`,
or read OS drag-and-drop with `zigui.dropped_files()` ([Input](input.md#file-drop)).

### Trash (macOS)

| Call | What it does |
|---|---|
| `napi.files.move_to_trash(path)` | move the file or folder at the absolute `path` to the Trash; `true` when it is there |

It goes through `NSFileManager`, so Finder's Put Back restores it; nothing is deleted. `false`
when the item is missing, the Trash refused it, or the path is too long or holds a zero byte. Other targets don't
have it yet and fail to compile a call.

### Native alert (macOS)

`zigui.Window.run_alert(.{ .title, .message, .buttons, .style })` shows the system's own modal
alert (`NSAlert`) and returns the index of the button chosen, 0 being the first and default.
On Windows and Linux it shows nothing and returns 0. It blocks until the person answers, so
call it outside a frame, never from a view or a click handler: from a block on the main queue
once the window is up (`dispatch_after_f` on the main queue), as a first-launch question is.
While it is up the main queue waits, so the window keeps its last frame until it closes.

### Display & device (A, i)

`napi.display.keep_awake` also works on desktop; the rest of `display` is mobile.

| Call | What it does |
|---|---|
| `napi.display.keep_awake(on)` | hold the screen awake (all platforms) |
| `napi.display.immersive(on)` | edge-to-edge; hide the system bars |
| `napi.display.status_bar_icons(which)` | `light` / `dark` status-bar icon tint |
| `napi.display.orientation(which)` | lock orientation: `auto`, `portrait`, `landscape`, `sensor` |
| `napi.display.brightness(level)` | screen brightness `0..1`; negative resets to system |
| `napi.device.battery_level()` | battery percent `0..100` |
| `napi.device.charging()` | whether it is charging |
| `napi.device.online()` | any network reachable |
| `napi.device.name(buf)` | the name its owner gave the device (iOS `UIDevice.name`, the generic model since iOS 16; Android's device name); elsewhere the host name; empty when unknown. Any platform; call it on the UI thread |
| `napi.device.network()` | `Network` = `none`, `wifi`, `cellular`, `other` |
| `napi.device.app_version(buf)` | the app's version string into `buf` |
| `napi.device.secure_screen(on)` | while on, the window cannot be captured: Android sets `FLAG_SECURE` (screenshots, recordings, casts and the recent apps picture show it black). Pass the wanted state whenever it changes; a window Android makes again keeps it, a new process starts with it off. iOS cannot refuse a screenshot: while on, the window is covered in the app switcher's picture and while the screen is recorded or mirrored (the user sees the cover too, until the recording stops). Nothing on desktop |
| `napi.device.exclude_from_backup(path)` | keeps a file or folder out of iCloud and computer backups on iOS and Time Machine on macOS; `false` elsewhere (Android uses the app's backup rules, Windows and Linux a cache folder) |

### Local time (all platforms)

| Call | What it does |
|---|---|
| `napi.time.local(unix_secs)` | `Local` = `year`, `month` (1-12), `mday`, `wday` (0 is Sunday), `hour`, `min`, `sec`, `offset_s` (east of UTC) and `day` (local days since 1970-01-01), in the device's time zone |
| `napi.time.at_offset(unix_secs, offset_s)` | the same fields at a given offset |
| `napi.time.reread_zone()` | read the device's zone again (zigui calls it when a window comes back to the front) |

Show dates to people through `local`: `std.time.epoch` reads a stored moment as UTC, so a
key added at 01:50 in UTC+7 would show the day before. Linux, Android, macOS and iOS ask
libc's `localtime_r`; Windows converts with `SystemTimeToTzSpecificLocalTimeEx` and the
zone's dynamic information, so a past date follows the daylight rules of its own year.
Elsewhere, or when the zone can't be read, it is UTC (`offset_s` 0).

glibc reads the zone once and keeps it, so zigui reads it again when a window regains focus
(X11, Wayland), the Android activity regains focus, or a Windows window activates or the
system announces a time change. A long-open app sees a new zone from its next focus.

### Biometric & SMS (A, i)

| Call | What it does |
|---|---|
| `napi.biometric.available()` | whether Face ID / fingerprint is set up |
| `napi.biometric.authenticate(title, subtitle)` | raise the biometric prompt (async) |
| `napi.biometric.result()` | `?Outcome` = `success` / `failed`, read once |
| `napi.sms.send(address, body)` | send an SMS (needs the SMS permission) |
| `napi.sms.read(buf)` | read the inbox into `buf` (needs the read-SMS permission) |

### QR scanner (A)

| Call | What it does |
|---|---|
| `napi.qr.scan(prompt)` | open the camera scanner over the app (it asks for the camera itself) |
| `napi.qr.scan_with(prompt, .{ .secret = true })` | the same for a code that is a secret: Android keeps the scanner's window out of screenshots, recordings, casts and the recent apps card (`FLAG_SECURE`); iOS covers it in the app switcher's picture and while the screen is recorded or mirrored; a platform with neither opens the scanner as `scan` does |
| `napi.qr.result()` | `?Outcome` = `text` (the bytes, valid until the next scan), `cancelled`, `denied`, `unavailable`; read once |
| `napi.qr.wipe()` | zero every copy of the last scan's bytes zigui keeps, for a code that held a secret; `.text` reads as zeros after (managed-memory copies such as the Java string or AVFoundation's results can't be zeroed) |

Android needs `include_qr_scanner` and a manifest entry (see
[docs/android.md](android.md#qr-scanner)). iOS reads codes with the system detector
(AVFoundation) and needs `NSCameraUsageDescription` in the app's `Info.plist`; with no camera
(the simulator) the scan ends `unavailable`. To draw a code, and to read one
from your own frames, see `zigui.qr` in [kit/display.md](kit/display.md#qr_code).

### Secret store (A, i)

| Call | What it does |
|---|---|
| `napi.secure.get_key(alias, out)` | a stable 32-byte key for `alias`, made on first use: `.ok`; `.unavailable` when the platform can not provide one now (keep secrets off then, never fall back to an unstable key); `.lost` when a key was kept but can't be read back (Android: its Keystore key is gone, as after a restored backup) |
| `napi.secure.reset_key(alias, out)` | a fresh key in place of the kept one, `false` on failure; what the old key sealed stays sealed, so only after the user agreed to start over |
| `napi.secure.get_or_create_key(alias, out)` | `get_key(...) == .ok` |

The key never leaves the device: Android seals it with an AndroidKeyStore key (enable
`include_secure_store`, see [docs/android.md](android.md)); iOS keeps it in the keychain,
this device only and readable after the first unlock, so it is not in backups and does not
move to a new phone. Use it as the master key of the app's own encrypted storage.

A key is never replaced on its own. On Android a sealed key reads as `.lost` only when that will
not change: its Keystore key is gone or invalidated, or the blob doesn't match it. A busy or
restarting keystore reads as `.unavailable`, so try again later. `.lost` stays until the app
calls `reset_key`, which sets the old blob aside as `zigui-secure/<alias>.seal.lost-<ms>` (with a
`.gen` note of its Keystore alias) and makes the new key under the next alias, so the old
Keystore key stays and the kept blob can still be opened. `tools/android/secure_store_check.sh`
checks both against a device's real keystore. On iOS a missing item is a first use, so a
restore onto a new phone gets a new key and the app finds its old data sealed under a key it no
longer has: offer the same way to start over there.

### Android-only services

Background integrations that only Android exposes:

| Domain | What it does |
|---|---|
| `napi.accessibility` | an accessibility service: read the screen, inject taps/swipes, global actions (back/home/recents), subscribe to events |
| `napi.notification_listener` | read other apps' posted notifications (`package\ttitle\ttext`) |
| `napi.broadcast` | subscribe to system broadcasts and read their extras |

These need the user to enable the service in system settings; see
[docs/android.md](android.md).

## Background work

Run a heavy job off the UI thread and read its result back in a view with a poll
(cross-platform, `std.Thread`).

```zig
const App = struct { job: zigui.Task(Report) = .{} };

fn start(app: *App) void {
    zigui.background.submit(&app.job, ctx, work);   // work: fn(ctx, *const Cancel) ?Report
}

fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    if (app.job.poll()) |report| app.report = report;   // once, when it finishes
    if (app.job.busy()) zigui.animate();
    ...
}
```

`zigui.Task(T)` is a caller-owned handle: `busy()`, `poll()` (returns the result
once), `request_cancel()`. The worker must **not** call `napi.*` (it is off the UI
thread). On Android a finished job nudges the vsync loop so the poll runs.

## Background events (headless)

Android can deliver a notification or broadcast to the app with no foreground: no
window, maybe no running process. Handle it by defining a root-level function:

```zig
pub fn on_background_event(ev: zigui.BackgroundEvent) void {
    switch (ev) {
        .notification => |n| { ... },   // { package, title, text }
        .broadcast => |b| { ... },      // an action + its extras
    }
}
```

`BackgroundEvent` is dispatched over JNI on a service/receiver thread. Do
storage/network work; do not touch the UI (there may be no surface). See
[docs/android.md](android.md#background-events-headless).
