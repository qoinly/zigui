# iOS

zigui runs on iOS through the same node-tree API as desktop. The backend draws with
Metal (the same renderer as macOS), takes touch input, and reaches the platform
(notifications, clipboard, Face ID, and the rest) through a native-API surface.

It writes **no Swift and no `.m`** of its own: the backend builds its UIKit objects (the app
delegate, the scene delegate, the view controller, the Metal view) at runtime through
the shared Objective-C runtime, the same bridge the macOS backend uses. You supply
Zig, an `Info.plist`, and one call to `zigui.app` (or the low-level `zigui.iosApp`).

The build targets the iOS **Simulator** and needs macOS + Xcode's command-line tools
(`xcrun`). A real-device build (code signing + `devicectl`) is a separate path, not
wired yet. `MinimumOSVersion` is `15.0`, or 18.0 for an app with Swift of its own.

## Building

A consumer build.zig declares its targets with one `zigui.app` call:

```zig
const std = @import("std");
const zigui = @import("zigui");

pub fn build(b: *std.Build) void {
    zigui.app(b, .{
        .source = b.path("src/main.zig"),     // your Zig root, imports "zigui"
        .ios = .{
            .name = "MyApp",                   // matches Info.plist CFBundleExecutable
            .info_plist = b.path("ios/Info.plist"),
            .bundle_id = "com.example.myapp",  // for `zig build run`'s simctl launch
        },
        // .desktop = .{ .name = "MyApp" },    // mix in other targets if you want
    });
}
```

`examples/ios-app` keeps its portable Zig in `src/` and the `Info.plist` in `ios/`,
one folder per platform.

```sh
zig build ios                  # cross-compiles + assembles MyApp.app under zig-out
zig build run -- ios           # installs + launches on the booted simulator
zig build run -- ios <udid>    # ... on a specific simulator (xcrun simctl list)
```

`iosApp` cross-compiles the app for the simulator (arm64 on Apple silicon), assembles
a `.app` from the executable plus the `Info.plist`, and on `run` installs and launches
it with `simctl`. A Debug build is forced to at least `ReleaseSmall` (a Debug iOS build
pulls a MachO-symbolizer symbol the simulator SDK lacks).

`zigui.iosApp` is the low-level helper (one target, finer control); `zigui.app` is the
high-level entry the CLI scaffolds. Its options:

| Option | Default | Meaning |
|---|---|---|
| `name` | required | the bundle + executable name; matches `CFBundleExecutable` |
| `source` | required | the app's root Zig source (imports the `zigui` module) |
| `info_plist` | required | the app's `Info.plist` |
| `bundle_id` | required | the bundle identifier, for `simctl launch` |
| `optimize` | required | the optimize mode |
| `device` | `"booted"` | the simulator UDID to install onto (`xcrun simctl list`) |
| `extra` | `null` | a `zigui.ExtraImports` hook for the app root's imports beyond `zigui`, built for the simulator target (the same hook as androidApk's, see android.md) |
| `swift_sources` | none | the app's own Swift files (see [App Swift and frameworks](#app-swift-and-frameworks)) |
| `frameworks` | none | system frameworks the app's own code uses beyond zigui's |
| `include_swift_bridge` | `false` | `napi.swift`: the app's Zig calls its Swift by name |
| `resources` | none | files copied to the bundle's root, each a `zigui.IOSResource` (`file`, `name`): the app's icon files, or anything else it reads from its bundle (see [App icon](#app-icon)) |

`iosApp` returns null on a host that is not macOS, where Xcode is absent: it resolves the
simulator SDK while `build.zig` is configured, so wiring it unconditionally would otherwise
fail every build there. A consumer wires its iOS steps only when it gets a step back; the
`run` dispatcher fails with "unavailable on this host" if that target is picked.

## App icon

An app's icon is a set of PNG files at the bundle's root that the `Info.plist` names. Pass
the files as `resources`, each under the name iOS looks for: the base name from the plist,
then the scale.

```zig
.resources = &.{
    .{ .file = b.path("icons/ios/AppIcon-120.png"), .name = "AppIcon60x60@2x.png" },
    .{ .file = b.path("icons/ios/AppIcon-180.png"), .name = "AppIcon60x60@3x.png" },
    .{ .file = b.path("icons/ios/AppIcon-152.png"), .name = "AppIcon76x76@2x~ipad.png" },
    .{ .file = b.path("icons/ios/AppIcon-167.png"), .name = "AppIcon83.5x83.5@2x~ipad.png" },
},
```

```xml
<key>CFBundleIcons</key>
<dict>
    <key>CFBundlePrimaryIcon</key>
    <dict>
        <key>CFBundleIconFiles</key>
        <array><string>AppIcon60x60</string></array>
    </dict>
</dict>
<key>CFBundleIcons~ipad</key>
<dict>
    <key>CFBundlePrimaryIcon</key>
    <dict>
        <key>CFBundleIconFiles</key>
        <array>
            <string>AppIcon60x60</string>
            <string>AppIcon76x76</string>
            <string>AppIcon83.5x83.5</string>
        </array>
    </dict>
</dict>
```

The files are square PNGs with no alpha and no rounded corners; iOS masks the shape. This
is the loose-file form, which the simulator reads. A build for the App Store carries its
icon in an asset catalog instead, which `iosApp` does not build.

## Info.plist

A minimal plist names the executable and the bundle, declares the orientations, and
opts into scenes:

```xml
<key>UIApplicationSceneManifest</key>
<dict>
    <key>UIApplicationSupportsMultipleScenes</key>
    <false/>
</dict>
```

The backend is scene-managed: the window is owned by a runtime `UIWindowScene`
delegate, so a rotation resizes the window and the safe-area insets follow. Without the
scene manifest the window never appears. `zigui create --target ios` writes a correct
`Info.plist`.

For iPad, list `2` in `UIDeviceFamily` next to `1` and give the iPad its orientations with
`UISupportedInterfaceOrientations~ipad` (all four, upside down included). Leave
`UIRequiresFullScreen` out: the app then runs in Split View, Slide Over and resizable windows,
and the surface follows every size the system gives it. An empty `UILaunchScreen` dict serves
both devices. Add a usage-description key (`NSCameraUsageDescription`,
`NSFaceIDUsageDescription`, `NSLocationWhenInUseUsageDescription`, ...) for each
permission you request.

## App shape

The view API is identical to desktop; the lifecycle differences are in
[app-window.md](app-window.md#on-ios). `UIApplicationMain` owns the loop and never
returns from `app.run`, so the app state can not be a `main` stack local; give it a
lifetime that outlives `main`:

```zig
const zigui = @import("zigui");

const App = struct { clicks: u32 = 0 };
var state: App = .{};               // module scope - outlives main

pub fn main() !void {
    var app = try zigui.App.init(.{ .title = "My App", .size = .{ 400, 800 } });
    try app.run(&state, .{ .body = render });
}

fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    _ = app;
    return zigui.col(.{ .pad = .lg, .gap = .md }, &.{
        zigui.text("Hello, iOS.", .{ .size = 28 }),
        zigui.button("Tap me", .{ .on_click = zigui.on(App, on_tap) }),
    });
}

fn on_tap(app: *App) void {
    app.clicks += 1;
}
```

`f.body` is already inset past the status bar, the notch / Dynamic Island, and the home
indicator, and the insets follow the orientation (in landscape they move to the side).
A view that wants its content to clear the notch lays out within `f.body`; the top inset
alone is not enough in landscape. There is one fullscreen surface: no extra windows, no
custom chrome.

`examples/ios-app` is a full working app driving the kit and the native APIs.

## Navigation bar

The iOS nav bar is `zigui.cupertino.nav_bar`, or `zigui.adaptive.page` for a screen shared
with Android and desktop. Both float the bar over the body, which scrolls under it. See
[Design languages](design-languages.md).

## Typing

A focused `text_input` or `textarea` raises the soft keyboard on its own. A `text_input` is
edited by a native `UITextField` placed over the kit's box, so the system owns its caret,
selection and dictation. A `textarea` keeps its own text, so the keyboard talks to an empty
view instead: each insertion and deletion reaches the editor as a key event, as Android's
delta mode does. Typing aids (autocorrect, capitals, smart quotes and dashes) are off in
both: they would rewrite names, URLs and code. If the user puts the keyboard away, a tap on
the editor brings it back.

A hardware keyboard (an iPad's keyboard case, a Bluetooth one) types into a focused field as
the soft keyboard does. Its other keys reach the app as key events, with Command as `mods.cmd`,
so shortcuts read from `zigui.key_presses()` (Cmd+K, Cmd+Return) work as on the desktop. A
held key gives one event; it does not repeat. While a `text_input` is focused only Command and
Control chords come through, less the field's own A/C/V/X/Z with either; while a `textarea` is
focused, chords plus the arrows, Home, End, Page Up/Down, forward Delete and Escape.

The layout follows the keyboard as it moves, with UIKit's duration: `zigui.keyboard_inset()`
eases from where it stood to where the keyboard ends, and the loop draws until it arrives. An
iPad keyboard that floats or is split away from the bottom edge leaves the inset at 0. A
focused field below the keyboard's line scrolls up above it. Controls the app floats on the
keyboard (lifted by `keyboard_inset()`) are declared with `zigui.keyboard_riders(h)` on
every frame they show, from any view; from the next frame a focused field is revealed above
them as well.

## Native APIs

Platform integration lives under `zigui.napi.*`, one struct per domain. Every call
degrades to a safe no-op when the permission is missing or the API is unavailable, so a
call is never a crash:

| Domain | Reaches |
|---|---|
| `napi.notifications` | post a local notification, set the badge on the app icon, show a toast |
| `napi.clipboard` | read / write the clipboard |
| `napi.haptics` | the feedback generators (selection, impact, notification), vibrate |
| `napi.device` | battery level, charging, connectivity, app version, a secret kept out of the app switcher and out of recordings (`secure_screen`) |
| `napi.display` | keep-awake, status-bar style, immersive mode, orientation lock, brightness |
| `napi.links` | open a URL, share text |
| `napi.permissions` | query and request camera / mic / photos / notifications / location |
| `napi.picker` | the system document picker: open a file, save one, save bytes from memory ([system.md](system.md#file-picker-a-i)) |
| `napi.biometric` | the Face ID / Touch ID prompt |
| `napi.sms` | open the system composer (the inbox is private, so no read) |
| `napi.qr` | scan a QR code with the camera (needs `NSCameraUsageDescription`); `wipe()` zeroes zigui's copy of a scanned secret (AVFoundation's own results can't be zeroed); `scan_with(prompt, .{ .secret = true })` covers the scanner in the app switcher's picture and while the screen is recorded or mirrored, as `napi.device.secure_screen` does (a screenshot cannot be refused) |
| `napi.secure` | a stable per-alias key in the keychain, this device only |
| `napi.swift` | the app's own Swift, called by name (see [Calling the app's Swift](#calling-the-apps-swift)) |

`napi.secure` needs the keychain, and the keychain needs the app's identifier among its
entitlements. `iosApp` passes the bundle id to zigui, which embeds those entitlements in the
binary the way Xcode does for a simulator build; a device build gets them from its signing.

The status bar's glyphs follow the theme on their own: dark on a light `background`, light
on a dark one, set whenever a theme is applied. `display.status_bar_dark_icons` still
overrides that until the next theme change. The frosted bars (`cupertino.nav_bar`, the
tab bar `adaptive.tab_bar`) follow it too: milky glass on a light theme, smoky glass on a
dark one, solid with Reduce Transparency on (see
[design languages](design-languages.md#glass-and-reduce-transparency)).

`display.orientation(.landscape \| .portrait \| .auto)` locks the interface; because the
window is scene-managed it rotates and reflows the surface immediately. `.auto` allows every
orientation the `Info.plist` lists for the device. The caller owns the policy (per page or
whole app); zigui provides the mechanism. An iPad app that supports multitasking can not be
locked: the system refuses the request and the interface keeps turning with the device.

The async results (a picked file, a biometric outcome) are read once per frame through a
`take_*` poll, so a view stays a pure function of state.

## iPad

- Size classes follow the window, not the device: a third of the screen in Split View is a
  compact width, so `f.size_class()` and a layout built on it switch as the user resizes.
- A trackpad or mouse click is a touch. The pointer hovering moves the kit's pointer (hover
  colors, `hovered_id`), and a two-finger scroll or a wheel scrolls the region under it.
- `links.share_text` and `links.share_file` show their sheet as a popover in the middle of the
  window, as UIKit wants an anchor for one on iPad.
- A window that does not fill the screen (Split View, a windowed app on iPadOS 26 and later)
  has its close, minimize and resize controls in its top left corner, over the top bar's
  row. `f.window_controls` says how much room they take beyond `f.body`: `.left` is how far
  that row's leading content starts past `f.body.origin.x`, `.top` how far the row would move
  down instead (UIKit's safe area adapted to the corner, horizontally or vertically). Both are
  0 in a full-screen scene. `cupertino.nav_bar` (and `adaptive.page`) moves its back button
  and inline title past `.left` on its own; a bar the app draws itself uses the field.

## App Swift and frameworks

Some Apple APIs exist only in Swift (StoreKit 2, much of the newer SDK). An app that needs
them passes its own Swift to `iosApp` (or `zigui.app`'s `.ios`):

```zig
_ = zigui.iosApp(b, .{
    // ...
    .swift_sources = &.{ b.path("ios/swift/Store.swift"), b.path("ios/swift/SignIn.swift") },
    .frameworks = &.{ "StoreKit", "AuthenticationServices" },
    .include_swift_bridge = true,
});
```

- `swift_sources`: compiled together by `swiftc` (from Xcode) as one module, `<name>Swift`,
  into one object that is linked into the app. Zig doesn't compile Swift.
- The app's `Info.plist` must say `MinimumOSVersion` 18.0 or later, and the Swift builds for
  that version. The SDK's libraries note where a library or a symbol lived on older systems
  (`$ld$previous` in their `.tbd` files, from iOS 12 up to 26), and Zig's linker doesn't apply
  those notes. So after linking, the build checks the app against them for its minimum and
  fails, naming the library or symbol, when the app would not start on that version. Below
  18.0 every app with Swift fails it, so the build refuses a lower minimum up front.
- `frameworks`: linked into the app, next to zigui's own (UIKit, Foundation, Metal and the
  ones the native APIs use).
- The Swift runtime and overlays come from the system. Every Swift library in the SDK is
  offered to the linker and the ones the app's Swift doesn't use are left out.

### Calling the app's Swift

With `include_swift_bridge`, the app's Zig calls its Swift by name and the Swift answers with
text messages, the same contract as Android's `napi.java`:

```swift
// ios/swift/Store.swift
import Foundation

@objc(Store) final class Store: NSObject {
    @objc static func start(_ arg: String) {
        Task {
            // ... later, from any thread:
            ZiguiBridge.post("store", "{\"ready\":true}")
        }
    }
}
```

```zig
_ = zigui.napi.swift.call("Store", "start", "{}");

// each frame:
var buf: [zigui.napi.swift.BODY_MAX]u8 = undefined;
while (zigui.napi.swift.take("store", &buf)) |body| handle(body);
```

- `call(class, method, arg)` runs `@objc static func method(_ arg: String)` of the class
  registered as `class` (give it `@objc(Name)` so the name is stable), on the calling thread,
  which is the UI thread from a view or a handler. It returns false when the class or method
  is missing. Long work goes in a `Task`; UIKit work stays on the main actor.
- `ZiguiBridge.post(channel, body)` works from any thread or task. The body crosses as UTF-8,
  up to `BODY_MAX` (64 KiB). Up to 32 messages wait, at most 16 of them on one channel; a
  bigger body, or one arriving when its channel or the queue is full, is dropped and logged,
  and `napi.swift.dropped()` counts them. Each arrival wakes the loop and draws a frame.
- `take(channel, out)` returns the oldest message on that channel, in order. Drain each
  channel with a loop every frame, as above. The inbox zeroes its own copy of a message once
  taken, so `out` holds the last one: when the body is a secret (a sign-in code), zero `out`
  and anything copied from it after use (`std.crypto.secureZero`).
- Swift finds the app's window, for a sheet it presents, from
  `UIApplication.shared.connectedScenes`: the app has one scene and one key window.
- `examples/ios-app` calls a Swift class from its Native tab.

## VoiceOver

VoiceOver, Switch Control and Voice Control read the app through its semantics tree: kit
widgets and clickable boxes need nothing, icon-only buttons need a label. See
[Screen readers](semantics.md). The tree costs nothing while none of them runs.

A text field that is not being edited carries trait bit `1 << 18` besides its label and
value. UIKit has no public trait for a text field that is not a `UITextField`; this bit is its
own undocumented text-entry trait (WebKit sets it on web fields), and with it VoiceOver says
"text field". It is a hint only: if a future iOS drops or reuses the bit, the field still
reads with its label and value, it just stops saying "text field", and removing the bit
from `semantics_bridge.zig` changes nothing else. A field being edited is the real
`UITextField`, which needs no such bit.

## Limitations

- Simulator only: no real-device build (code signing + `devicectl`) yet.
- `sms.read` is impossible (the iOS inbox is private); `accessibility`,
  `notification_listener`, `broadcast`, and headless background events have no iOS
  equivalent and report unsupported.
- One surface in one scene: no extra windows, no custom chrome, no `grab` raw-input
  capture.
- Text is Latin / BMP without shaping (shared with the other backends).
