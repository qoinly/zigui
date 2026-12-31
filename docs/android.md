# Android

zigui runs on Android through the same node-tree API as desktop. The backend
draws with Vulkan on a `NativeActivity` surface, takes touch and soft-keyboard
input, and reaches the platform (notifications, clipboard, battery, and the rest)
through a native-API surface.

The app writes **no Java**. zigui ships its own activity and services under the
`io.qoinly.zigui` package and the JNI exports they call; you supply Zig, a
manifest, and one `zigui.app` call (or the low-level `zigui.androidApk`).

Targets `minSdk 26` (the Vulkan + `AHardwareBuffer` floor) through `targetSdk 36`,
on both `arm64-v8a` and `x86_64` device ABIs.

## Toolchain

The build shells out to the Android SDK, NDK, and a JDK, located through the
environment. It runs on a Linux host: the NDK's sysroot and `llvm-objcopy` are taken from its
`prebuilt/linux-x86_64` folder.

| Variable | Required | Meaning |
|---|---|---|
| `ANDROID_HOME` | yes | the Android SDK root (`build-tools/`, `platforms/`, `platform-tools/`) |
| `JAVA_HOME` | yes | a JDK; `javac` and `apksigner` need `java` |
| `ANDROID_NDK_HOME` | no | the NDK; defaults to `$ANDROID_HOME/ndk/<ndk_version>` |
| `ANDROID_DEBUG_KEYSTORE` | no | the signing keystore; defaults to `$ANDROID_HOME/debug.keystore` |

The default `build-tools` is `36.0.0` and the default NDK is `29.0.14206865`;
override them through `androidApk` options if your SDK has different versions
installed. The APK is signed with the Android debug key.

Every ABI's library is linked with 16 KB pages (`-z max-page-size=16384` and
`-z common-page-size=16384`), so it loads on a 16 KB page device, which Google Play requires
of apps that target API 35 or higher. The libraries build with LLVM and LLD in every mode,
because Zig's own backend and linker ignore the page size; a Debug Android build is slower for
it than one with Zig's backend would be.

## Building an APK

A consumer build.zig declares the target with one `zigui.app` call (this is what the
CLI scaffolds); it supplies only Zig and a manifest:

```zig
const std = @import("std");
const zigui = @import("zigui");

pub fn build(b: *std.Build) void {
    zigui.app(b, .{
        .source = b.path("src/main.zig"),    // your Zig root, imports "zigui"
        .android = .{
            .name = "my_app",                // the lib name; matches android.app.lib_name
            .manifest = b.path("android/AndroidManifest.xml"),
            .package_name = "com.example.myapp",
            .out_name = "my-app.apk",
        },
    });
}
```

`examples/android-app` keeps its portable Zig in `src/` and the manifest in
`android/`, one folder per platform.

```sh
zig build android                   # writes the signed APK to zig-out/bin
zig build run -- android            # installs + launches on a connected device / emulator
zig build run -- android <serial>   # ... on a specific one (adb devices)
```

`androidApk` (which `app` calls) cross-compiles one `.so` per ABI, dexes zigui's Java
shell, links the manifest with `aapt2`, packs the libs stored + page-aligned (so the
loader mmaps them), aligns, and signs. Call `zigui.androidApk` directly for the full
option set below (NDK / build-tools / API versions); `app`'s `.android` covers the
common fields (`name`, `manifest`, `package_name`, `out_name`, `activity`, the
`include_*` opt-ins).

### Options

| Option | Default | Meaning |
|---|---|---|
| `name` | required | output library + APK base name; the manifest's `android.app.lib_name` |
| `source` | required | the app's root Zig source (imports the `zigui` module) |
| `manifest` | required | the app's `AndroidManifest.xml` |
| `package_name` | required | the app's `applicationId`, used by `zig build run` |
| `optimize` | required | the optimize mode; every mode keeps frame pointers (about 53 KB on arm64), so a release crash's stack walk finds its callers; an optimized build packs its libraries stripped and installs each one's debug info beside the APK as `lib<name>.<abi>.so.dbg`, which names them, for example `llvm-symbolizer --obj=lib<name>.<abi>.so.dbg <offset>` (or `ndk-stack -sym` on a folder holding it renamed to `lib<name>.so`) |
| `activity` | `io.qoinly.zigui.ZiguiActivity` | the launch activity (the shipped shell) |
| `out_name` | `app.apk` | the installed APK file name under `zig-out/bin` |
| `bundle_name` | `""` | the Play upload bundle's file name under `zig-out/bin`; set, it registers `zig build android-bundle`, which builds it unsigned (see [Publishing to Google Play](#publishing-to-google-play)) |
| `ndk_version` | `29.0.14206865` | NDK version under `$ANDROID_HOME/ndk` |
| `build_tools` | `36.0.0` | build-tools version |
| `api` | `36` | the compile/target API |
| `min_api` | `26` | the minimum API |
| `include_accessibility` | `false` | the accessibility service (Java + native) + its config resource |
| `include_notification_listener` | `false` | the notification-listener service (Java + native) |
| `include_broadcast_receiver` | `false` | the static broadcast receiver (headless broadcasts) |
| `include_biometric` | `false` | the biometric result-callback bridge (native) |
| `include_secure_store` | `false` | the hardware-backed secret store (AndroidKeyStore), read via `napi.secure` |
| `include_qr_scanner` | `false` | the camera QR scanner activity (Java + native decode bridge), for `napi.qr` |
| `include_java_bridge` | `false` | `ZiguiBridge` and its native message queue, for `napi.java` (see [Calling the app's Java](#calling-the-apps-java)) |
| `include_share_provider` | `false` | `ZiguiShareProvider`, which serves `napi.links.share_file`'s file (see [Sharing a file](#sharing-a-file)) |
| `device` | `""` | the `adb` serial `zig build run` installs onto; empty = the single connected one |
| `extra` | `null` | an `ExtraImports` hook: the app root's imports beyond `zigui` (see below) |
| `extra_java_dirs` | `&.{}` | directories of the app's own Java package trees, compiled with zigui's (see [App Java and libraries](#app-java-and-libraries)) |
| `extra_jars` | `&.{}` | prebuilt class jars (a library's `classes.jar`), on javac's classpath and dexed in |
| `extra_res` | `&.{}` | library resources, each a `zigui.AndroidRes` (`package`, `dir`), linked with an R class per package |
| `shrink` | `false` | dex with R8 instead of d8, dropping code nothing keeps; installs the R8 mapping beside the APK and puts it in the bundle |
| `pg_confs` | `&.{}` | the app's R8 rule files; only with `shrink` |

The `include_*` options are the capability opt-in. Each off (the default) means the
app compiles **neither** the Java **nor** the native code for that capability; a
minimal app carries zero accessibility / notification-listener / broadcast / biometric /
secure-store / QR-scanner / Java-bridge / share-provider code. The matching `napi.*` calls
degrade to a safe no-op when the capability is not opted in (`links.share_file` reports
`.failed`).

### More modules in the app root

An app that imports more than `zigui` (its own dependencies, build options, embedded
assets) passes `extra`, a `zigui.ExtraImports`:

```zig
fn imports(b: *std.Build, target: std.Build.ResolvedTarget, zigui: *std.Build.Module) []const std.Build.Module.Import {
    const dep = b.dependency("mylib", .{ .target = target }).module("mylib");
    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "mylib", .module = dep }}) catch @panic("OOM");
}
```

androidApk calls it once per device ABI with that ABI's resolved target, so each module is
built for the same target as zigui. `iosApp` takes the same hook. An extra import may not be
named `zigui`.

### Manifest

The manifest names the shipped activity and points its `android.app.lib_name`
meta-data at your `name`:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.example.myapp">

    <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="36" />

    <application android:label="My App">
        <activity
            android:name="io.qoinly.zigui.ZiguiActivity"
            android:exported="true"
            android:configChanges="orientation|keyboardHidden|screenSize|uiMode">
            <meta-data android:name="android.app.lib_name" android:value="my_app" />
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
```

`configChanges` keeps the activity alive across rotation and a dark-mode switch (`uiMode`):
a relaunch would hand the focused field a new, empty editor while the app still thinks it
has the keyboard. Add `smallestScreenSize|screenLayout` for foldables.

### Sharing a file

`napi.links.share_file` offers its file through `ZiguiShareProvider`, a read-only content
provider for the share's own folder in the cache dir (androidx's `FileProvider` does the same,
but zigui takes no androidx). Turn on `include_share_provider` and declare it inside
`<application>`, with the authority `<package>.zigui.share`, so two apps never clash:

```xml
<provider
    android:name="io.qoinly.zigui.ZiguiShareProvider"
    android:authorities="com.example.myapp.zigui.share"
    android:exported="false"
    android:grantUriPermissions="true" />
```

Not exported, so only the app the user shares with reads the file, through the grant the
share gives it, and only that file. A provider declared exported, or without
`grantUriPermissions`, stops the app at launch on purpose (it throws when it is attached), so a
manifest mistake can't hand the file to every app.

Declare a `<uses-permission>` for each native API you call (`VIBRATE`,
`POST_NOTIFICATIONS`, `USE_BIOMETRIC`, the SMS permissions, and so on).

An app on `napi.secure` keeps each key sealed by an AndroidKeyStore key, as
`zigui-secure/<alias>.seal` in its files dir. Backups never carry the Keystore key, so a
restored blob can't be opened and `napi.secure.get_key` reads it as `.lost`. Leave the folder
out of backups with `android:fullBackupContent` (API 30 and lower) and
`android:dataExtractionRules` (31 and up), and a restore starts with a new key instead:

```xml
<!-- res/xml/backup_rules.xml (fullBackupContent) -->
<full-backup-content>
    <exclude domain="file" path="zigui-secure/" />
</full-backup-content>

<!-- res/xml/data_extraction_rules.xml (dataExtractionRules) -->
<data-extraction-rules>
    <cloud-backup><exclude domain="file" path="zigui-secure/" /></cloud-backup>
    <device-transfer><exclude domain="file" path="zigui-secure/" /></device-transfer>
</data-extraction-rules>
```

A blob an older build kept in the files dir itself moves into the folder on its next read. The
move is one way: a build from before it looks for the blob in the files dir, finds none and
makes a new key, so what the old key sealed no longer opens after a downgrade.

## Publishing to Google Play

Play takes an Android App Bundle (`.aab`) signed with the app's upload key, not an APK. With
`bundle_name` set, `zig build android-bundle` builds the bundle unsigned into `zig-out/bin`:

1. links the manifest and resources again in protobuf form (`aapt2 link --proto-format`), with
   the resource ids of the APK's link, so the R classes already dexed still match;
2. checks that every library's loadable segments are aligned to a multiple of 16 KB
   (`tools/android/page_align.zig`), and fails the build if one is not;
3. lays out the base module (`manifest/`, `dex/`, `lib/<abi>/`, `res/`, `resources.pb`) and runs
   `bundletool build-bundle` with native libraries kept uncompressed on 16 KB boundaries
   (`PAGE_ALIGNMENT_16K`), then fails unless `bundletool dump config` shows that alignment.

The bundle also carries what Play needs to read a crash, as metadata it keeps and does not
serve to devices, so nothing has to be uploaded by hand:

| Entry | What it is |
|---|---|
| `BUNDLE-METADATA/com.android.tools.build.debugsymbols/<abi>/lib<name>.so.dbg` | the library's debug info (`llvm-objcopy --only-keep-debug`), which symbolizes native crashes |
| `BUNDLE-METADATA/com.android.tools.build.obfuscation/proguard.map` | R8's mapping, with `shrink`, which deobfuscates Java crashes |

An optimized build links each library with its debug info and a build id, then packs a copy
stripped with `llvm-objcopy --strip-all` from the NDK; the build id ties the packed library to
its `.dbg`. A Debug build packs the library with its debug info in place and adds no symbols.

It needs `BUNDLETOOL_JAR`, the path to `bundletool-all-<version>.jar` from
github.com/google/bundletool/releases, read when the step runs (the step runs on every build, so
a changed jar is picked up). The toolchain variables above (`ANDROID_HOME`, `JAVA_HOME`,
`ANDROID_NDK_HOME`, `ANDROID_DEBUG_KEYSTORE`) are read when the build is configured instead, and
Zig reuses a configuration for the same arguments, so after changing one, change an argument or
clear `.zig-cache` to configure again. The APK path (`zig build android`) is unchanged and still
signs with the debug key.

### Signing the bundle

The build never holds the upload key: a build runs build.zig, every dependency and every
package it pulls in, and none of that should run where the key is. `tools/android/sign-bundle.sh`
signs the unsigned bundle on its own, running only `jarsigner` and `keytool`:

```sh
tools/android/sign-bundle.sh zig-out/bin/my-app.aab my-app-signed.aab
```

The script ships in zigui's `tools/android/`. An app that pulls zigui with `zig fetch` finds it in
the package cache, under the zigui package's folder, which is not a stable path: copy the script
into the app's own tree (and update it with zigui), or run it from a zigui checkout at the same
version.

| Variable | Required | Meaning |
|---|---|---|
| `ZIGUI_UPLOAD_KEYSTORE` | yes | the upload keystore (PKCS12 or JKS) |
| `ZIGUI_UPLOAD_KEY_ALIAS` | yes | the key's alias in it |
| `ZIGUI_UPLOAD_CERT_SHA256` | yes | the upload certificate's SHA-256 fingerprint, as Play Console shows it under App signing |
| `ZIGUI_UPLOAD_STORE_PASS` | yes | the keystore password |
| `ZIGUI_UPLOAD_KEY_PASS` | no | the key password; defaults to the keystore's (one password in PKCS12) |
| `JAVA_HOME` | no | the JDK whose `jarsigner` and `keytool` run |

The script refuses a key whose certificate is not the pinned one, before and after signing, and
always refuses the Android debug key (alias `androiddebugkey` or certificate `CN=Android Debug`),
which is public. After signing it checks that the bundle has exactly one signer, that it
verifies, and that the signer's fingerprint is the pinned one; only then does it write the
output. The passwords go to `jarsigner` and `keytool` by variable name (`-storepass:env`), so
they are never in an argument or on disk, and the script prints no key material.

In CI, keep the two apart: a job without secrets builds the unsigned bundle and passes it on as
an artifact; a job in a protected environment writes the keystore to a temporary file readable
only by its user, runs the script, and deletes the file whether the job passes or fails. Set the
signing variables on the signing step alone, and sign only on a fresh hosted runner: another
process of the same user can read a process's environment.

Play's own rules the app sets in its manifest and build, as Google's pages state them in
December 2026: a `targetSdkVersion` of 36 or higher for a new app or an update (required since
August 31, 2026; the level rises each year), and a `versionCode` above every earlier upload and
at most 2100000000.

To try the bundle on a device before uploading, make the APKs Play would serve and install
them, signed with a test key (bundletool takes the password only as `pass:` or `file:`, so keep
the upload key out of this):

```sh
java -jar "$BUNDLETOOL_JAR" build-apks --local-testing --bundle=my-app-signed.aab \
  --output=my-app.apks --ks=<a test keystore> --ks-key-alias=<alias> --ks-pass=file:<password file>
java -jar "$BUNDLETOOL_JAR" install-apks --apks=my-app.apks
```

From one bundle bundletool makes APK sets for ranges of Android versions (here 26 and up, 29 and
up, 32 and up); a device gets the newest set it can run, so `dumpsys package` on a recent device
reports that set's `minSdk`, not the manifest's.

## App shape

The view API is identical to desktop; the lifecycle differences are in
[app-window.md](app-window.md#on-android). The main one: `run` does not block on
Android (the framework owns the loop and the surface arrives later), so the app
state can not be a `main` stack local; give it a lifetime that outlives `main`:

```zig
const zigui = @import("zigui");

const App = struct { clicks: u32 = 0 };
var state: App = .{};               // module scope - outlives main

pub fn main() !void {
    var app = try zigui.App.init(.{ .title = "My App", .size = .{ 400, 800 } });
    try app.run(&state, .{ .body = render });
}

fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    _ = f;
    return zigui.col(.{ .pad = .lg, .gap = .md }, &.{
        zigui.text("Hello, Android.", .{ .size = 28 }),
        zigui.button("Tap me", .{ .on_click = zigui.on(App, on_tap) }),
    });
}

fn on_tap(app: *App) void {
    app.clicks += 1;
}
```

`f.body` is already inset past the status and navigation bars, and follows them when they
show or hide (coming back from a full-screen app, the bars return under a layout made without
them). There is one fullscreen surface: no extra windows and no custom window chrome.

Back reaches the app only while `handle_back` publishes something to pop or close (a page
over the root, an overlay mirrored onto a `NavStack`): only then is the activity's back
callback registered. At the root it is not, so the system plays its own back-to-home and
the app goes to the background as any other. On API 34 and later the gesture's progress
drives the app's predictive back (see [design-languages.md](design-languages.md)).

`main` runs on every `onCreate`, and Android can create the activity again in the
same process: a returning task, "Don't keep activities", a configuration change the
manifest does not take. The App from the first run keeps going, and the new
activity's surface reaches it (the old activity's late surface destroy is ignored).
The keyboard starts over with the new activity: a focused field raises it again, and
its height comes from the new window, not the old one. So a `main` that loads stores or
starts threads does that once and returns at once after:

```zig
var started = false;

pub fn main() !void {
    if (started) return;
    // load, start threads, App.init, run
    started = true;
}
```

`examples/android-app` is a full working app driving the kit and the native APIs.

### Typing

A focused `text_input` or `textarea` raises the soft keyboard on its own; there is
nothing to wire. Both go through one hidden `EditText` in the shipped activity,
in two modes:

- A `text_input` mirrors the field's value into it (up to 4096 bytes) and reads it
  back as the user types, so the keyboard's suggestions and autocorrect work. A
  password field (`.kind = .password`) is a password to the keyboard whether masked or
  revealed: no suggestions, nothing learned, a masked type while it shows bullets and a
  visible one when revealed (the switch happens in place, keeping the caret, for ASCII).
  Moving to another field clears the secret out of the editor before the keyboard's next
  session starts, and the editor opts out of autofill. A field's `keyboard` picks the rest:
  `.url` raises the URI layout with Go and no suggestions, `.plain` (keys, values, names)
  no suggestions and nothing corrected.
- A `textarea` keeps its text native and uses the hidden field only as a source of
  edits: each change arrives as characters deleted before the caret plus the text
  inserted, delivered as ordinary key events. Its size is not limited by the
  bridge, and its caret, selection, undo and code edits behave as on desktop. The
  keyboard opens without suggestions, since they would rewrite text the field
  cannot see. If Back puts the keyboard away, a tap on the editor brings it back.

Backspace, Enter, Tab, the arrows, Home/End and Page Up/Down from a hardware
keyboard reach a focused `textarea` directly.

The hidden field asks the keyboard never to take the whole screen for a copy of it
(`IME_FLAG_NO_EXTRACT_UI`, `IME_FLAG_NO_FULLSCREEN`): in landscape the field stays where the
app draws it, with the keyboard below.

Neither mode renders continuously while focused: an edit wakes the loop, and
otherwise the only frames are the caret's blink.

A focused field below the keyboard scrolls up above it; `zigui.keyboard_inset()` reports
how far the keyboard reaches, and controls the app floats on it are declared on every frame
they show with `zigui.keyboard_riders(h)`, so from the next frame the field is revealed
above them too. The inset follows the keyboard's own open and close animation frame by frame
(API 30+), and the loop keeps drawing while it moves. `zigui.keyboard_line()` is the window
y such a popup or field stays above: the keyboard's top less last frame's riders.

While a code editor (a `textarea` with `code_edits`) holds the keyboard, `zigui.code_keys(f)`
gives a hud the row of code keys that sits flush on it, `zigui.code_keys_height` (44) tall:
Tab, brackets, quotes and punctuation, and caret arrows that repeat while held. The keys type
into the editor as the keyboard does, so its pairing rules apply, and a press on the row keeps
the editor's focus; a drag across scrolls the row. The row rides on the keyboard: an app
floating more there puts it above the row and declares its own height plus the row's 44 with
`keyboard_riders`. For a view built before the editor, `zigui.code_editor_focused()` says
whether one held the focus last frame (a page can give it more room then), and
`zigui.hide_keyboard()` puts the keyboard away with the focus left in place, as a Done does.
`adaptive.Bar.hidden` (0..1) slides a page's bar up out of its band for such a page.

## Native APIs

Platform integration lives under `zigui.napi.*`, one struct per domain. Every call
degrades to a safe no-op (or a default) when the permission is missing or the JNI
lookup fails, so a call is never a crash:

| Domain | Reaches |
|---|---|
| `napi.notifications` | post a notification, show a toast |
| `napi.clipboard` | read / write the clipboard; see [system.md](system.md#clipboard) |
| `napi.haptics` | the view's haptic feedback constants, vibrate |
| `napi.device` | battery level, charging, connectivity, a window that cannot be captured (`secure_screen`) |
| `napi.display` | keep-awake, status-bar icons, immersive mode, orientation, brightness |
| `napi.links` | open a URL, share text |
| `napi.permissions` | query and request runtime permissions |
| `napi.picker` | the system document picker: open a file, save one, save bytes from memory ([system.md](system.md#file-picker-a-i)) |
| `napi.biometric` | the biometric prompt |
| `napi.accessibility` | gesture injection, screen read, a11y-event subscription |
| `napi.notification_listener` | observe posted notifications |
| `napi.broadcast` | subscribe to system broadcasts; `take()` yields `Broadcast{action, extras}` |
| `napi.sms` | read the inbox, send a message |
| `napi.qr` | scan a QR code with the camera (see [QR scanner](#qr-scanner)) |
| `napi.java` | call the app's own Java and take its answers (see [Calling the app's Java](#calling-the-apps-java)) |

The async results (a picked file, a biometric outcome, a forwarded notification)
are read once per frame through a `take_*` poll, so a view stays a pure function of
state. `napi.broadcast.take()` returns a `Broadcast{ action, extras: []const
KeyValue }`: a broadcast can carry many extras (battery state has ~15), SMS is
decoded to `address`/`body` pairs, and the data URI rides as `data`.

## Background work

Run a heavy job off the UI thread so it never holds a frame. The result rides the
same poll the napi sinks use: a worker writes it into a caller-owned `Task`, and a
view reads it once with `poll`:

```zig
var job: zigui.Task(u64) = .{}; // caller-owned, lives in app state

fn start(app: *App) void {
    if (job.busy()) return;
    // work: fn(*App, *const zigui.background.Cancel) ?u64 (null = cancelled)
    zigui.background.submit(&job, app, work);
}

fn render(f: *zigui.Frame, app: *App) *zigui.Node {
    if (job.poll()) |result| { _ = result; } // once, the frame the job finished
    // ...
}
```

A job runs on its own thread (concurrency is capped; past the cap it runs inline),
and a finished job nudges the loop to render so the poll fires. `request_cancel`
sets a cooperative flag the job checks. The contract: a job is pure Zig / syscalls /
sockets, and it must NOT call `napi.*`. Off the UI thread napi refuses the call (a
one-time logcat warning and a no-op), so a stray call degrades safely instead of
touching a wrong-thread JNIEnv. A job may allocate with `zigui.gpa`, a general allocator that
is safe from any thread on every platform. A finished job also wakes the vsync loop when it is
paused while idle, through an eventfd on the main looper.

## Background events (headless)

Android delivers some events even when the app is not foreground: a posted
notification, or a broadcast the app declares in its manifest (the system
cold-starts the process to deliver). Define `on_background_event` in your root and
zigui calls it with the decoded event, on the delivering thread, with no render loop:

```zig
pub fn on_background_event(ev: zigui.BackgroundEvent) void {
    switch (ev) {
        .notification => |n| log(n.package, n.title, n.text),
        .broadcast => |b| {
            // b.action, plus b.extras (e.g. address= / body= for SMS)
            for (b.extras) |kv| store(kv.key, kv.value);
        },
    }
}
```

The entry is comptime-discovered (the same bridge as `main`), so it resolves whether
or not `main` ran (the cold-start case where no runtime registration could have
happened). The handler is pure Zig over a decoded, borrowed payload (copy what you
keep); like a background job it must not call `napi.*`.

Notifications arrive once the listener is enabled. A broadcast runs headless only
through a manifest-declared receiver (the runtime `napi.broadcast.subscribe` path
delivers only while the process is alive):

```zig
zigui.androidApk(b, .{ .include_broadcast_receiver = true /* ... */ });
```

```xml
<receiver android:name="io.qoinly.zigui.ZiguiBroadcastReceiver" android:exported="true">
    <intent-filter>
        <action android:name="android.provider.Telephony.SMS_RECEIVED" />
    </intent-filter>
    <meta-data android:name="android.app.lib_name" android:value="my_app" />
</receiver>
```

Since API 26 only an allowlist of broadcasts may start a manifest receiver
(`SMS_RECEIVED`, `BOOT_COMPLETED`, ...). A cold start reaches a naturally-killed /
cached process, but NOT one the user force-stopped: Android's stopped-state rule
withholds broadcasts from it until the user relaunches.

## Optional services

The accessibility service and the notification listener are system-bound services
that call back into native code. They are off by default; off means neither the
Java nor the native code is compiled in, so a minimal app ships none of it. Turn one
on at the build (the `include_*` option above) and declare it in the manifest; until
then the matching `napi.*` calls are no-ops.

```zig
zigui.androidApk(b, .{
    // ...
    .include_accessibility = true,
    .include_notification_listener = true,
});
```

```xml
<service
    android:name="io.qoinly.zigui.ZiguiAccessibilityService"
    android:exported="true"
    android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">
    <intent-filter>
        <action android:name="android.accessibilityservice.AccessibilityService" />
    </intent-filter>
    <meta-data android:name="android.accessibilityservice"
        android:resource="@xml/zigui_accessibility_config" />
    <meta-data android:name="android.app.lib_name" android:value="my_app" />
</service>

<service
    android:name="io.qoinly.zigui.ZiguiNotificationListenerService"
    android:exported="true"
    android:permission="android.permission.BIND_NOTIFICATION_LISTENER_SERVICE">
    <intent-filter>
        <action android:name="android.service.notification.NotificationListenerService" />
    </intent-filter>
    <meta-data android:name="android.app.lib_name" android:value="my_app" />
</service>
```

Each service self-loads the app `.so` through its own `android.app.lib_name`
meta-data, so the native callbacks resolve. The user still grants the service in
system settings at runtime; `napi.accessibility.request_enable` and
`napi.notification_listener.request_enable` open the right settings screen.

## QR scanner

`napi.qr.scan(prompt)` opens a full-screen camera scanner over the app; `napi.qr.result()`
returns how it ended, once, on a later frame:

```zig
fn scan(app: *App) void {
    zigui.napi.qr.scan("Scan the code on your other device");
}

// each frame:
if (zigui.napi.qr.result()) |outcome| switch (outcome) {
    .text => |bytes| app.join(bytes), // valid until the next scan; copy it to keep it
    .cancelled => {}, // Back or the close button
    .denied => app.toast("Camera access is off"),
    .unavailable => app.toast("No camera"),
};
```

For a code that holds a secret (a recovery phrase), open it with
`napi.qr.scan_with(prompt, .{ .secret = true })`: the scanner's window then carries
`FLAG_SECURE`, so the camera picture of the code is black in screenshots, screen recordings,
casts and the recent apps card, as the app's own window is under `napi.device.secure_screen`
(the scanner is a second window, which that call does not reach). Call `napi.qr.wipe()` once
the bytes are used: it zeroes every copy zigui keeps (managed-memory copies such as the Java
string can't be zeroed), and the slice `.text` handed out reads as zeros after.

The scanner is its own activity (`ZiguiQrScanActivity`): it asks for `CAMERA` on first
use (a refusal ends the scan as `.denied`), stops the camera in `onPause`, and closes
itself on the first code it reads. It uses Camera2 from the framework, with no library and
no Play Services: a preview plus a small YUV stream (640x480 where the camera offers it),
whose luma plane the pure-Zig decoder in `zigui.qr` reads on the camera thread. Frames are
dropped while one decodes and at most ten a second are tried, so a scan never holds a
core. The decoded bytes stay native (they need not be UTF-8). The `.so` grows by about
22 KB and the dex by about 15 KB (ReleaseSmall).

Opt in at the build and declare the activity and the permission:

```zig
zigui.androidApk(b, .{
    // ...
    .include_qr_scanner = true,
});
```

```xml
<uses-permission android:name="android.permission.CAMERA" />
<uses-feature android:name="android.hardware.camera.any" android:required="false" />

<activity
    android:name="io.qoinly.zigui.ZiguiQrScanActivity"
    android:exported="false"
    android:configChanges="orientation|screenSize|screenLayout|smallestScreenSize|keyboardHidden"
    android:theme="@android:style/Theme.Black.NoTitleBar" />
```

`configChanges` keeps the scanner, and its camera, open across a turn or a fold; without it
the activity is recreated and opens the camera again, still counted as one scan.

Without the option, `scan` reports `.unavailable`. To draw a code for another device to
scan, see [`qr_code`](kit/display.md#qr_code).

## App Java and libraries

An app that needs Java of its own, or an Android library, passes it to `androidApk`. zigui
compiles and links it without Gradle, using only the SDK's own tools:

```zig
_ = zigui.androidApk(b, .{
    // ...
    .extra_java_dirs = &.{b.path("android/java")}, // android/java/com/example/Bridge.java
    .extra_jars = &.{ lib_classes_jar, other_jar },
    .extra_res = &.{.{ .package = "com.example.lib", .dir = lib_res_dir }},
    .shrink = true,
    .pg_confs = &.{ b.path("android/app.pro"), lib_proguard_txt },
});
```

- `extra_java_dirs`: every `.java` under each directory is compiled together with zigui's
  shell, against `android.jar` and `extra_jars`.
- `extra_jars`: compiled against and dexed in. An AAR is a zip: pass its `classes.jar` here,
  its `res/` as `extra_res` and its `proguard.txt` in `pg_confs`. Fetching libraries and
  choosing their versions is the app's job; a class defined in two jars fails the dex.
- `extra_res`: each directory is compiled with `aapt2 compile` and linked as an overlay
  (`-R`, `--auto-add-overlay`), and `aapt2 link --java` writes an R class for the manifest's
  package and for each `package`, compiled with the app's Java.
- `shrink`: R8 (from the build-tools' `lib/d8.jar`) replaces d8. It keeps zigui's classes,
  the names of native methods and what `aapt2 link --proguard` derives from the manifest
  and resources. An app class reached only from native code needs a keep rule in
  `pg_confs` (a class native code loads with `load_app_class`, a method it calls), as do
  each library's `proguard.txt` and `-dontwarn` for classes a library names but doesn't
  ship. R8 renames what it may, so a release stack trace needs its mapping: it is
  installed beside the APK as `<out_name without .apk>.mapping.txt` (for `app.apk`,
  `zig-out/bin/app.mapping.txt`); `retrace` from the SDK's cmdline-tools reads it.

### Calling the app's Java

A library with a Java API (a billing client, an SDK) needs a little Java of the app's own. With
`include_java_bridge`, the app's Zig calls that Java by name and the Java answers with text
messages, so neither side writes JNI:

```java
// android/java/com/example/Store.java
public final class Store {
    public static void start(Activity activity, String arg) {
        // ... later, from any thread:
        ZiguiBridge.post("store", "{\"ready\":true}");
    }
}
```

```zig
_ = zigui.napi.java.call("com.example.Store", "start", "{}");

// each frame:
var buf: [zigui.napi.java.BODY_MAX]u8 = undefined;
while (zigui.napi.java.take("store", &buf)) |body| handle(body);
```

- `call(class, method, arg)` runs `public static void method(Activity, String)` of the app
  class on the UI thread and returns false when the class or method is missing or it threw.
  An API that must run on Android's main thread (most do) is wrapped in
  `activity.runOnUiThread` by the Java side, since zigui's UI thread is the native one.
- `ZiguiBridge.post(channel, body)` works from any thread. The body crosses as UTF-8, up to
  `BODY_MAX` (64 KiB). Up to 32 messages wait, at most 16 of them on one channel; a bigger
  body, or one arriving when its channel or the queue is full, is dropped and logged, and
  `napi.java.dropped()` counts them. Each arrival draws a frame.
- `take(channel, out)` returns the oldest message on that channel, in order. Drain each
  channel with a loop every frame, as above. The inbox zeroes its own copy of a message once
  taken, so `out` holds the last one: when the body is a secret (a sign-in code), zero `out`
  and anything copied from it after use (`std.crypto.secureZero`).
- With `shrink`, keep the called class in `pg_confs` (`-keep class com.example.Store { public
  static *; }`): R8 can't see a call made by name from native code. ZiguiBridge is kept by
  zigui.

Library manifests aren't merged: the app's manifest declares what a library needs (its
permissions, `<queries>`, activities and meta-data). The dex directory may hold
`classes2.dex` and on; every `classes*.dex` is packed.

Without these options the dex is d8 over zigui's own classes and there is no
R class.

## Limitations

- Text is drawn one code point at a time, without shaping: no ligatures or kerning, no
  bidi / RTL. The glyphs come from the platform `Paint` per codepoint, in whatever font
  Android picks for it. A single emoji draws in colour (it is rasterised into an
  `ARGB_8888` bitmap and kept in the colour atlas); an emoji sequence does not combine: a
  skin tone modifier draws as its own swatch after the base, a ZWJ sequence as its members
  side by side, a flag as its two regional indicator letters. A symbol that is text by
  default (a heart, a sun) stays in its text form even with a variation selector after it,
  and a colour glyph that is pure white takes the text colour.
- One fullscreen surface: no extra windows, no custom chrome, no `grab` raw-input
  capture.
- Touch tracks a single pointer (no multi-finger gestures).
