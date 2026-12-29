// zigui - library only. Consumers inherit the platform link list, so they do not
// have to repeat it. Examples (e.g. examples/showcase) are standalone builds.
const std = @import("std");
const ios_resource = @import("src/ios_resource.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zigui = b.addModule("zigui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    link_platform(b, zigui, target);

    // Android capability opt-in: each flag gates whether its JNI bridge (and so the
    // napi code that bridge pulls in) compiles into the .so. Off by default; androidApk
    // turns on what the app declares, so a minimal app carries none of them.
    const android_caps = b.addOptions();
    android_cap(b, android_caps, "accessibility", "android_accessibility");
    android_cap(b, android_caps, "notification_listener", "android_notification_listener");
    android_cap(b, android_caps, "broadcast", "android_broadcast");
    android_cap(b, android_caps, "biometric", "android_biometric");
    android_cap(b, android_caps, "qr_scanner", "android_qr_scanner");
    android_cap(b, android_caps, "java_bridge", "android_java_bridge");
    zigui.addOptions("android_caps", android_caps);

    // The iOS app's bundle id, for the simulator's embedded entitlements (iosApp passes it).
    const ios_app = b.addOptions();
    const bundle_id = b.option([]const u8, "ios_bundle_id", "iOS bundle id (iosApp sets it)");
    ios_app.addOption([]const u8, "bundle_id", bundle_id orelse "");
    const swift_bridge = b.option(bool, "ios_swift_bridge", "iOS Swift bridge (iosApp sets it)") orelse false;
    ios_app.addOption(bool, "swift_bridge", swift_bridge);
    zigui.addOptions("ios_app", ios_app);

    // -Dsemantics=false compiles the screen-reader layer out (docs/semantics.md).
    const semantics_options = b.addOptions();
    const semantics_on = b.option(bool, "semantics", "Screen reader support") orelse true;
    semantics_options.addOption(bool, "enabled", semantics_on);
    zigui.addOptions("semantics_options", semantics_options);

    // -Ddev_tools keeps the debug overlay, dumps and semantics lint in a release build: the iOS
    // simulator build is never Debug (docs/debugging.md).
    const zigui_options = b.addOptions();
    const dev_tools = b.option(bool, "dev_tools", "Debug tools in any build") orelse false;
    zigui_options.addOption(bool, "dev_tools", dev_tools);
    zigui.addOptions("zigui_options", zigui_options);

    const zigui_tests = b.addTest(.{ .root_module = zigui });
    const run_zigui_tests = b.addRunArtifact(zigui_tests);

    const test_step = b.step("test", "Run zigui tests");
    test_step.dependOn(&run_zigui_tests.step);
    // The Android bundle's 16 KB alignment check, a host tool.
    const page_align_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/android/page_align.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(page_align_tests).step);

    if (target.result.os.tag != .freestanding) add_examples(b, zigui, target, optimize);
    add_icongen(b);
    add_shadergen(b);
    add_cli(b);
}

// The zigui CLI (`zig-out/bin/zigui`): scaffolds apps and checks the toolchain.
// `zig build cli` installs it; `zig build cli-run -- <args>` runs it in place.
fn add_cli(b: *std.Build) void {
    const cli_root = b.createModule(.{
        .root_source_file = b.path("tools/cli/main.zig"),
        .target = b.graph.host, // a host tool: it runs on the developer's machine
        .optimize = .safe,
    });
    const cli_exe = b.addExecutable(.{ .name = "zigui", .root_module = cli_root });
    const cli_step = b.step("cli", "Build the zigui CLI -> zig-out/bin/zigui");
    cli_step.dependOn(&b.addInstallArtifact(cli_exe, .{}).step);

    const run = b.addRunArtifact(cli_exe);
    run.addPassthruArgs();
    const run_step = b.step("cli-run", "Run the zigui CLI: zig build cli-run -- <args>");
    run_step.dependOn(&run.step);
}

// Recompiles the Linux GLSL to the committed SPIR-V (the icongen pattern: a
// manual step needing glslang on PATH; consumer builds embed the .spv files).
// The clipped stages build twice: as is, and with FRAGMENT_CLIP for GPUs that
// lack shaderClipDistance (`<stage>.fragment_clip.spv`).
fn add_shadergen(b: *std.Build) void {
    const step = b.step("shadergen", "Recompile src/platform/linux/shaders/*.spv from GLSL");
    const dir = "src/platform/linux/shaders/";
    const clipped_stages = [_][]const u8{
        "quad.vert",         "quad.frag",
        "text.vert",         "text.frag",
        "frame.vert",        "frame_rgba.frag",
        "frame_nv12.frag",   "frame_ycbcr.frag",
        "color_sprite.vert", "color_sprite.frag",
        "polyline.vert",     "polyline.frag",
        "line.vert",         "line.frag",
        "ring.vert",         "ring.frag",
    };
    const unclipped_stages = [_][]const u8{
        "blit.vert",   "blit.frag",
        "blur_h.frag", "blur_v.frag",
    };
    for (clipped_stages) |stage| {
        add_shadergen_stage(b, step, b.fmt("{s}{s}", .{ dir, stage }), false);
        add_shadergen_stage(b, step, b.fmt("{s}{s}", .{ dir, stage }), true);
    }
    for (unclipped_stages) |stage| {
        add_shadergen_stage(b, step, b.fmt("{s}{s}", .{ dir, stage }), false);
    }
}

fn add_shadergen_stage(
    b: *std.Build,
    step: *std.Build.Step,
    source: []const u8,
    fragment_clip: bool,
) void {
    const run = b.addSystemCommand(&.{ "glslang", "-V" });
    if (fragment_clip) run.addArg("-DFRAGMENT_CLIP");
    run.addFileArg(b.path(source));
    run.addArg("-o");
    const suffix = if (fragment_clip) ".fragment_clip.spv" else ".spv";
    run.addArg(b.fmt("{s}{s}", .{ source, suffix }));
    run.setCwd(b.path("."));
    run.has_side_effects = true; // rewrites committed source artifacts
    step.dependOn(&run.step);
}

fn link_platform(b: *std.Build, zigui: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    switch (target.result.os.tag) {
        .macos => link_macos(zigui),
        .ios => link_ios(b, zigui),
        .windows => link_windows(zigui),
        .linux => link_linux(zigui),
        .freestanding => if (!target.result.cpu.arch.isWasm())
            @panic("zigui: freestanding is only supported on wasm"),
        else => @panic("zigui: unsupported target OS"),
    }
}

fn link_ios(b: *std.Build, zigui: *std.Build.Module) void {
    zigui.linkFramework("UIKit", .{ .needed = true });
    zigui.linkFramework("Foundation", .{ .needed = true });
    zigui.linkFramework("Metal", .{ .needed = true });
    zigui.linkFramework("QuartzCore", .{ .needed = true });
    zigui.linkFramework("CoreVideo", .{ .needed = true }); // CVMetalTextureCache (zero-copy frames)
    zigui.linkFramework("CoreText", .{ .needed = true });
    zigui.linkFramework("CoreGraphics", .{ .needed = true });
    zigui.linkFramework("LocalAuthentication", .{ .needed = true }); // biometric (Face/Touch ID)
    zigui.linkFramework("AVFoundation", .{ .needed = true }); // camera/microphone permission
    zigui.linkFramework("Photos", .{ .needed = true }); // photo-library permission
    zigui.linkFramework("UserNotifications", .{ .needed = true }); // notification permission
    zigui.linkFramework("Network", .{ .needed = true }); // network reachability (NWPathMonitor)
    zigui.linkFramework("CoreLocation", .{ .needed = true }); // location permission (CLLocationManager)
    zigui.linkFramework("MessageUI", .{ .needed = true }); // sms compose (MFMessageComposeViewController)
    zigui.linkFramework("Security", .{ .needed = true }); // the keychain behind napi.secure
    zigui.link_libc = true;
    ios_sim_paths(b, zigui);
}

// Cross-compiling to iOS, Zig does not auto-detect the SDK the way it does for the
// native target, so point framework/lib/include search at the simulator SDK.
fn ios_sim_paths(b: *std.Build, mod: *std.Build.Module) void {
    const sdk = ios_sim_sdk(b);
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
    mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
    mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk}) });
}

fn ios_sim_sdk(b: *std.Build) []const u8 {
    const out = b.run(&.{ "xcrun", "--sdk", "iphonesimulator", "--show-sdk-path" });
    return std.mem.trimEnd(u8, out, " \r\n");
}

fn link_linux(zigui: *std.Build.Module) void {
    // libwayland-client.so.0 is dlopen'd at runtime (the d3dcompiler_47
    // precedent), so only libc - which carries dlopen - is linked here.
    zigui.link_libc = true;
}

fn link_macos(zigui: *std.Build.Module) void {
    zigui.linkFramework("Cocoa", .{});
    zigui.linkFramework("AppKit", .{});
    zigui.linkFramework("Foundation", .{});
    zigui.linkFramework("Metal", .{});
    zigui.linkFramework("QuartzCore", .{});
    zigui.linkFramework("CoreVideo", .{});
    zigui.linkFramework("CoreText", .{});
    zigui.linkFramework("CoreGraphics", .{});
    zigui.linkFramework("IOKit", .{}); // IOPMAssertion (keep-awake)
    zigui.linkFramework("UserNotifications", .{});
    zigui.link_libc = true;
}

fn link_windows(zigui: *std.Build.Module) void {
    // d3dcompiler_47.dll is loaded at runtime, so it is not linked here.
    zigui.linkSystemLibrary("user32", .{});
    zigui.linkSystemLibrary("gdi32", .{});
    zigui.linkSystemLibrary("d3d11", .{});
    zigui.linkSystemLibrary("dxgi", .{});
    zigui.linkSystemLibrary("dwrite", .{});
    zigui.linkSystemLibrary("dwmapi", .{});
    zigui.linkSystemLibrary("shcore", .{});
    zigui.linkSystemLibrary("ole32", .{});
    zigui.linkSystemLibrary("shell32", .{}); // DragAcceptFiles / DragQueryFileW (file drop)
    zigui.linkSystemLibrary("comdlg32", .{}); // GetOpenFileNameW / GetSaveFileNameW (file pickers)
}

fn add_examples(
    b: *std.Build,
    zigui: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    add_example(b, zigui, target, optimize, .{
        .name = "hello",
        .source = "examples/hello.zig",
        .description = "Build + run the hello example",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "frame-demo",
        .source = "examples/frame_demo.zig",
        .description = "Build + run the external-frame demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "input-demo",
        .source = "examples/input_demo.zig",
        .description = "Build + run the input-capture demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "clipboard-demo",
        .source = "examples/clipboard_demo.zig",
        .description = "Build + run the clipboard demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "display-demo",
        .source = "examples/display_demo.zig",
        .description = "Build + run the display/fullscreen demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "multiwindow-demo",
        .source = "examples/multiwindow_demo.zig",
        .description = "Build + run the multi-window demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "adaptive-demo",
        .source = "examples/adaptive_demo.zig",
        .description = "Build + run the adaptive segmented and choice demo",
    });
    add_example(b, zigui, target, optimize, .{
        .name = "nav-demo",
        .source = "examples/nav_demo.zig",
        .description = "Build + run the navigator (route stack + app-bar) demo",
    });
}

const Example = struct {
    name: []const u8,
    source: []const u8,
    description: []const u8,
};

fn add_example(
    b: *std.Build,
    zigui: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    example: Example,
) void {
    const example_root = b.createModule(.{
        .root_source_file = b.path(example.source),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui", .module = zigui }},
    });
    const example_exe = b.addExecutable(.{
        .name = example.name,
        .root_module = example_root,
    });
    b.installArtifact(example_exe);
    const example_run = b.addRunArtifact(example_exe);
    const example_step = b.step(example.name, example.description);
    example_step.dependOn(&example_run.step);
}

// Android packaging, part of the consumer build-time API. A consumer's build.zig reaches
// this via `@import("zigui")` and calls androidApk once: it cross-compiles the native .so
// for both device ABIs, dexes zigui's shipped Java shell (the activity, plus the
// accessibility service when asked), and packages a signed, installable APK, so the app
// writes zero Java. SDK/NDK/JDK paths come from the environment; the app supplies a manifest
// that points its launch activity at io.qoinly.zigui.ZiguiActivity and sets
// android.app.lib_name to `name`.
pub const AndroidApkOptions = struct {
    // The output library + APK base name; the manifest's android.app.lib_name.
    name: []const u8,
    // The app's root Zig source (imports the "zigui" module).
    source: std.Build.LazyPath,
    // The app's AndroidManifest.xml.
    manifest: std.Build.LazyPath,
    // The app's package / applicationId, for `zig build run`'s am start.
    package_name: []const u8,
    optimize: std.builtin.OptimizeMode,
    // Which device/emulator to install onto: a serial from `adb devices` (adb treats a real
    // device and an emulator alike), or "" for the single connected one.
    device: []const u8 = "",
    // The launch activity component (fully qualified); defaults to the shipped shell.
    activity: []const u8 = "io.qoinly.zigui.ZiguiActivity",
    // The installed APK file name under zig-out/bin.
    out_name: []const u8 = "app.apk",
    // The Play upload bundle's file name under zig-out/bin, built unsigned by
    // `zig build android-bundle` (docs/android.md); "" registers no bundle step.
    bundle_name: []const u8 = "",
    // SDK knobs (match the example defaults).
    ndk_version: []const u8 = "29.0.14206865",
    build_tools: []const u8 = "36.0.0",
    api: u32 = 36,
    min_api: u32 = 26,
    // Dex zigui's accessibility service + compile its default config resource.
    include_accessibility: bool = false,
    // Dex zigui's notification-listener service.
    include_notification_listener: bool = false,
    // Dex zigui's static broadcast receiver (for headless / cold-start broadcasts the
    // app declares in its manifest, e.g. SMS_RECEIVED).
    include_broadcast_receiver: bool = false,
    // Compile the biometric bridge (native callback). The authenticate call lives on
    // the activity; this gates only the native result-callback code.
    include_biometric: bool = false,
    // Dex zigui's hardware-backed secret store (AndroidKeyStore), read via napi.secure.
    include_secure_store: bool = false,
    // Dex zigui's camera QR scanner activity and compile its native decode bridge, for
    // napi.qr. The app's manifest declares the activity and the CAMERA permission.
    include_qr_scanner: bool = false,
    // Dex ZiguiBridge and compile its native queue, for napi.java: the app's own Java
    // (extra_java_dirs) posts messages the app takes with napi.java.take.
    include_java_bridge: bool = false,
    // Dex ZiguiShareProvider, which serves napi.links.share_file's file to the app the user
    // shares it with. The app's manifest declares the provider (docs/android.md).
    include_share_provider: bool = false,
    // Extra module imports for the app's root source, built once per device ABI. The
    // hook runs with the resolved per-ABI target and the zigui module (so a consumer
    // resolves its own dependencies for that exact target), and returns the imports to
    // add alongside "zigui". Lets an app import more than zigui without the packaging
    // being tied to any one dependency.
    extra: ?ExtraImports = null,
    // The app's own Java: directories holding package trees (com/example/Foo.java),
    // compiled with zigui's and dexed into the APK.
    extra_java_dirs: []const std.Build.LazyPath = &.{},
    // Prebuilt class jars (a library's classes.jar): on javac's classpath, dexed in.
    extra_jars: []const std.Build.LazyPath = &.{},
    // Library resources, linked with the manifest; each gets an R class in its package.
    extra_res: []const AndroidRes = &.{},
    // Dex with R8 instead of d8, dropping the code nothing keeps. zigui keeps its own
    // classes, the names of native methods and what the manifest names; an app class
    // reached only from native code needs a keep rule in `pg_confs` (with -dontwarn and
    // each library's rules). The R8 mapping is installed beside the APK.
    shrink: bool = false,
    pg_confs: []const std.Build.LazyPath = &.{},
    // Screen reader support; false compiles it out (docs/semantics.md).
    semantics: bool = true,
    // The debug overlay, dumps and lint in this build too (docs/debugging.md).
    dev_tools: bool = false,
};

// A library's res/ directory and the package its R class belongs to.
pub const AndroidRes = struct {
    package: []const u8,
    dir: std.Build.LazyPath,
};

// More than this many Java dirs, jars, res dirs or rule files means a runaway build.
const android_extra_max = 256;

// The page size native libraries are linked and checked for (tools/android/page_align.zig).
const android_page_size: u64 = 16 * 1024;

// The SDK tools one APK build runs, resolved once from the environment.
const AndroidTools = struct {
    java_home: []const u8,
    android_jar: []const u8,
    aapt2: []const u8,
    d8: []const u8,
    r8_jar: []const u8,
    javac: []const u8,
    java: []const u8,
};

// One named type keeps the androidApk and iosApp hooks identical.
pub const ExtraImports = *const fn (
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    zigui: *std.Build.Module,
) []const std.Build.Module.Import;

// An app root imports a handful of modules; far more means a runaway hook.
const extra_imports_max = 64;

fn root_imports(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    zigui: *std.Build.Module,
    extra: ?ExtraImports,
) []const std.Build.Module.Import {
    const extras = if (extra) |hook| hook(b, target, zigui) else &.{};
    std.debug.assert(extras.len <= extra_imports_max);
    for (extras) |imp| std.debug.assert(!std.mem.eql(u8, imp.name, "zigui"));
    const imports = b.allocator.alloc(std.Build.Module.Import, 1 + extras.len) catch @panic("OOM");
    imports[0] = .{ .name = "zigui", .module = zigui };
    @memcpy(imports[1..], extras);
    return imports;
}

pub fn androidApk(b: *std.Build, opts: AndroidApkOptions) ?*std.Build.Step {
    std.debug.assert(opts.name.len > 0);
    std.debug.assert(opts.min_api <= opts.api);
    const sdk = android_env(b, "ANDROID_HOME") orelse {
        std.debug.print("zigui.androidApk: set ANDROID_HOME to the Android SDK root\n", .{});
        return null;
    };
    const java_home = android_env(b, "JAVA_HOME") orelse {
        std.debug.print("zigui.androidApk: set JAVA_HOME (javac/apksigner need java)\n", .{});
        return null;
    };
    const ndk = android_env(b, "ANDROID_NDK_HOME") orelse
        b.fmt("{s}/ndk/{s}", .{ sdk, opts.ndk_version });
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk});
    const build_tools = b.fmt("{s}/build-tools/{s}", .{ sdk, opts.build_tools });
    const android_jar = b.fmt("{s}/platforms/android-{d}/android.jar", .{ sdk, opts.api });
    const tools: AndroidTools = .{
        .java_home = java_home,
        .android_jar = android_jar,
        .aapt2 = b.fmt("{s}/aapt2", .{build_tools}),
        .d8 = b.fmt("{s}/d8", .{build_tools}),
        .r8_jar = b.fmt("{s}/lib/d8.jar", .{build_tools}),
        .javac = b.fmt("{s}/bin/javac", .{java_home}),
        .java = b.fmt("{s}/bin/java", .{java_home}),
    };

    // One .so per device ABI, assembled into the lib/<abi>/lib<name>.so tree.
    const objcopy = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-objcopy", .{ndk});
    const lib_x86 = android_lib(b, opts, sysroot, "x86_64-linux-android", .x86_64);
    const lib_arm = android_lib(b, opts, sysroot, "aarch64-linux-android", .aarch64);
    const natives = [_]AndroidNative{
        android_native(b, opts, objcopy, lib_x86, "x86_64"),
        android_native(b, opts, objcopy, lib_arm, "arm64-v8a"),
    };
    const tree = b.addWriteFiles();
    for (natives) |native| {
        _ = tree.addCopyFile(native.lib, b.fmt("lib/{s}/lib{s}.so", .{ native.abi, opts.name }));
    }

    const zigui_files = b.dependency("zigui", .{
        .target = b.graph.host,
        .optimize = opts.optimize,
    });
    const linked = android_link(b, opts, tools, zigui_files);
    const dex_dir = android_dex(b, opts, tools, android_java(b, opts, zigui_files), linked);

    // Copy the base APK, then add every classes*.dex + the .so libs STORED (uncompressed)
    // so the loader can mmap them (extractNativeLibs defaults false on modern targets).
    const pack_script =
        "set -e; cp \"$1\" \"$2\"; zip -X -q -j \"$2\" \"$4\"/classes*.dex; " ++
        "OUT=\"$(cd \"$(dirname \"$2\")\" && pwd)/$(basename \"$2\")\"; " ++
        "cd \"$3\"; zip -0 -X -q \"$OUT\" $(find lib -type f)";
    const pack = b.addSystemCommand(&.{ "sh", "-c", pack_script, "package_apk" });
    pack.addFileArg(linked.base_apk); // $1
    const unsigned_apk = pack.addOutputFileArg("unsigned.apk"); // $2
    pack.addDirectoryArg(tree.getDirectory()); // $3
    pack.addDirectoryArg(dex_dir); // $4

    const keystore = android_env(b, "ANDROID_DEBUG_KEYSTORE") orelse
        b.fmt("{s}/debug.keystore", .{sdk});
    const app_apk = android_sign(b, build_tools, java_home, keystore, unsigned_apk);
    const install_apk = android_install(b, opts, app_apk, dex_dir, &natives);
    b.getInstallStep().dependOn(install_apk);

    // `zig build android` builds the APK; the returned launch step (adb install + am start)
    // is what the consumer wires into the `run` dispatcher.
    const build_step = b.step("android", "Build the Android APK");
    build_step.dependOn(install_apk);
    if (opts.bundle_name.len > 0) {
        const bundle = android_bundle(b, opts, tools, zigui_files, .{
            .natives = &natives,
            .lib_tree = tree.getDirectory(),
            .dex_dir = dex_dir,
            .ids = linked.ids.?,
        });
        b.step("android-bundle", "Build the Play upload bundle (.aab), unsigned")
            .dependOn(bundle);
    }
    return android_launch(b, opts, b.fmt("{s}/platform-tools/adb", .{sdk}), app_apk);
}

// The APK into zig-out/bin, and beside it what turns a release crash into names: R8's mapping
// when shrinking, and each optimized library's debug info (lib<name>.<abi>.so.dbg).
fn android_install(
    b: *std.Build,
    opts: AndroidApkOptions,
    app_apk: std.Build.LazyPath,
    dex_dir: std.Build.LazyPath,
    natives: []const AndroidNative,
) *std.Build.Step {
    std.debug.assert(opts.out_name.len > 0);
    std.debug.assert(opts.shrink or opts.pg_confs.len == 0);
    const install_apk = b.addInstallBinFile(app_apk, opts.out_name);
    if (opts.shrink) {
        const stem = if (std.mem.endsWith(u8, opts.out_name, ".apk"))
            opts.out_name[0 .. opts.out_name.len - ".apk".len]
        else
            opts.out_name;
        const map = dex_dir.path(b, "mapping.txt");
        const install_map = b.addInstallBinFile(map, b.fmt("{s}.mapping.txt", .{stem}));
        install_apk.step.dependOn(&install_map.step);
    }
    for (natives) |native| {
        const symbols = native.symbols orelse continue;
        const name = b.fmt("lib{s}.{s}.so.dbg", .{ opts.name, native.abi });
        install_apk.step.dependOn(&b.addInstallBinFile(symbols, name).step);
    }
    return &install_apk.step;
}

// Page-align the stored libs, then sign with the debug key.
fn android_sign(
    b: *std.Build,
    build_tools: []const u8,
    java_home: []const u8,
    keystore: []const u8,
    unsigned_apk: std.Build.LazyPath,
) std.Build.LazyPath {
    std.debug.assert(build_tools.len > 0);
    std.debug.assert(keystore.len > 0);
    const zipalign = b.fmt("{s}/zipalign", .{build_tools});
    const align_cmd = b.addSystemCommand(&.{ zipalign, "-p", "-f", "4" });
    align_cmd.addFileArg(unsigned_apk);
    const aligned_apk = align_cmd.addOutputFileArg("aligned.apk");

    const apksigner = b.fmt("{s}/apksigner", .{build_tools});
    const sign = b.addSystemCommand(&.{
        apksigner,        "sign",
        "--ks-pass",      "pass:android",
        "--ks-key-alias", "androiddebugkey",
        "--key-pass",     "pass:android",
        "--ks",           keystore,
        "--out",
    });
    const app_apk = sign.addOutputFileArg("app.apk");
    sign.addFileArg(aligned_apk);
    // apksigner needs `java` on PATH, not just JAVA_HOME.
    const sign_path = b.fmt("{s}/bin:{s}", .{ java_home, android_env(b, "PATH") orelse "" });
    sign.setEnvironmentVariable("PATH", sign_path);
    return app_apk;
}

// adb install + am start of the launch activity, on `opts.device` or the single one.
fn android_launch(
    b: *std.Build,
    opts: AndroidApkOptions,
    adb: []const u8,
    app_apk: std.Build.LazyPath,
) *std.Build.Step {
    std.debug.assert(opts.package_name.len > 0);
    std.debug.assert(opts.activity.len > 0);
    const adb_install = b.addSystemCommand(&.{adb});
    if (opts.device.len > 0) adb_install.addArgs(&.{ "-s", opts.device });
    adb_install.addArgs(&.{ "install", "-r" });
    adb_install.addFileArg(app_apk);
    const component = b.fmt("{s}/{s}", .{ opts.package_name, opts.activity });
    const adb_start = b.addSystemCommand(&.{adb});
    if (opts.device.len > 0) adb_start.addArgs(&.{ "-s", opts.device });
    adb_start.addArgs(&.{ "shell", "am", "start", "-n", component });
    adb_start.step.dependOn(&adb_install.step);
    return &adb_start.step;
}

// zigui's shipped Java plus the app's, staged into one tree so javac compiles whatever is
// present: the activity always; an optional service only when the app opts in. The
// activity doesn't reference the services, so a minimal app dexes neither.
fn android_java(
    b: *std.Build,
    opts: AndroidApkOptions,
    zigui_files: *std.Build.Dependency,
) std.Build.LazyPath {
    std.debug.assert(opts.extra_java_dirs.len <= android_extra_max);
    std.debug.assert(opts.name.len > 0);
    const java_dir = "src/platform/android/java/io/qoinly/zigui";
    const java_tree = b.addWriteFiles();
    _ = java_tree.addCopyFile(
        zigui_files.path(b.fmt("{s}/ZiguiActivity.java", .{java_dir})),
        "io/qoinly/zigui/ZiguiActivity.java",
    );
    // The broadcast payload decode, shared by the activity's runtime receiver and the
    // static ZiguiBroadcastReceiver; the activity always references it.
    _ = java_tree.addCopyFile(
        zigui_files.path(b.fmt("{s}/ZiguiBroadcast.java", .{java_dir})),
        "io/qoinly/zigui/ZiguiBroadcast.java",
    );
    // The screen readers' view, created by the activity by name on the first frame.
    if (opts.semantics) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiA11y.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiA11y.java",
        );
    }
    if (opts.include_accessibility) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiAccessibilityService.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiAccessibilityService.java",
        );
    }
    if (opts.include_notification_listener) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiNotificationListenerService.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiNotificationListenerService.java",
        );
    }
    if (opts.include_broadcast_receiver) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiBroadcastReceiver.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiBroadcastReceiver.java",
        );
    }
    if (opts.include_secure_store) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiSecureStore.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiSecureStore.java",
        );
    }
    if (opts.include_qr_scanner) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiQrScanActivity.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiQrScanActivity.java",
        );
    }
    if (opts.include_java_bridge) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiBridge.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiBridge.java",
        );
    }
    if (opts.include_share_provider) {
        _ = java_tree.addCopyFile(
            zigui_files.path(b.fmt("{s}/ZiguiShareProvider.java", .{java_dir})),
            "io/qoinly/zigui/ZiguiShareProvider.java",
        );
    }

    const only_java: std.Build.Step.WriteFile.CopyDirectoryOptions = .{
        .include_extensions = &.{".java"},
    };
    for (opts.extra_java_dirs) |dir| _ = java_tree.addCopyDirectory(dir, "", only_java);
    return java_tree.getDirectory();
}

const AndroidLinked = struct {
    base_apk: std.Build.LazyPath,
    // R.java for the manifest's package and each extra_res package; null without extra_res.
    r_java: ?std.Build.LazyPath,
    // Keep rules for what the manifest and resources name; null unless shrinking.
    rules: ?std.Build.LazyPath,
    // The resource ids this link assigned, which the bundle's link reuses so the dexed R
    // classes match its resources; null unless a bundle is built.
    ids: ?std.Build.LazyPath,
};

// aapt2 links the manifest (+ the accessibility config resource when on, + the app's
// library resources as overlays) into the base APK: binary XML + resources.arsc, no libs.
fn android_link(
    b: *std.Build,
    opts: AndroidApkOptions,
    tools: AndroidTools,
    zigui_files: *std.Build.Dependency,
) AndroidLinked {
    std.debug.assert(opts.extra_res.len <= android_extra_max);
    std.debug.assert(tools.aapt2.len > 0);
    const link = b.addSystemCommand(&.{ tools.aapt2, "link", "-I", tools.android_jar });
    link.addArg("--manifest");
    link.addFileArg(opts.manifest);
    link.addArg("-o");
    const base_apk = link.addOutputFileArg("base.apk");
    if (opts.include_accessibility) {
        link.addFileArg(aapt2_compile(b, tools, zigui_files.path("src/platform/android/res")));
    }
    var r_java: ?std.Build.LazyPath = null;
    if (opts.extra_res.len > 0) {
        link.addArg("--auto-add-overlay");
        for (opts.extra_res) |res| {
            std.debug.assert(res.package.len > 0);
            link.addArgs(&.{ "--extra-packages", res.package, "-R" });
            link.addFileArg(aapt2_compile(b, tools, res.dir));
        }
        link.addArg("--java");
        r_java = link.addOutputDirectoryArg("r");
    }
    var rules: ?std.Build.LazyPath = null;
    if (opts.shrink) {
        link.addArg("--proguard");
        rules = link.addOutputFileArg("aapt2-rules.pro");
    }
    var ids: ?std.Build.LazyPath = null;
    if (opts.bundle_name.len > 0) {
        link.addArg("--emit-ids");
        ids = link.addOutputFileArg("ids.txt");
    }
    return .{ .base_apk = base_apk, .r_java = r_java, .rules = rules, .ids = ids };
}

// The bundle's resources: the same link as android_link, in protobuf form (what bundletool
// reads), with the APK link's resource ids so the R classes already dexed stay right.
fn android_link_proto(
    b: *std.Build,
    opts: AndroidApkOptions,
    tools: AndroidTools,
    zigui_files: *std.Build.Dependency,
    ids: std.Build.LazyPath,
) std.Build.LazyPath {
    std.debug.assert(opts.extra_res.len <= android_extra_max);
    std.debug.assert(opts.bundle_name.len > 0);
    const link = b.addSystemCommand(&.{ tools.aapt2, "link", "--proto-format" });
    link.addArgs(&.{ "-I", tools.android_jar });
    link.addArg("--manifest");
    link.addFileArg(opts.manifest);
    link.addArg("--stable-ids");
    link.addFileArg(ids);
    link.addArg("-o");
    const proto_apk = link.addOutputFileArg("base-proto.apk");
    if (opts.include_accessibility) {
        link.addFileArg(aapt2_compile(b, tools, zigui_files.path("src/platform/android/res")));
    }
    if (opts.extra_res.len > 0) {
        link.addArg("--auto-add-overlay");
        for (opts.extra_res) |res| {
            link.addArgs(&.{ "--extra-packages", res.package, "-R" });
            link.addFileArg(aapt2_compile(b, tools, res.dir));
        }
    }
    return proto_apk;
}

// One ABI's library as packed, and its debug info kept apart for the bundle's metadata.
const AndroidNative = struct {
    abi: []const u8,
    lib: std.Build.LazyPath,
    // The library's DWARF alone (objcopy --only-keep-debug); null in a Debug build, which packs
    // the library with its debug info in place.
    symbols: ?std.Build.LazyPath,
};

// An optimized library is linked with its debug info, then packed stripped, with the debug info
// split off for Play to symbolize native crashes; the build id ties the two together.
fn android_native(
    b: *std.Build,
    opts: AndroidApkOptions,
    objcopy: []const u8,
    lib: *std.Build.Step.Compile,
    abi: []const u8,
) AndroidNative {
    std.debug.assert(abi.len > 0);
    std.debug.assert(opts.name.len > 0);
    if (opts.optimize == .debug) {
        return .{ .abi = abi, .lib = lib.getEmittedBin(), .symbols = null };
    }
    const strip = b.addSystemCommand(&.{ objcopy, "--strip-all" });
    strip.addFileArg(lib.getEmittedBin());
    const stripped = strip.addOutputFileArg(b.fmt("lib{s}.so", .{opts.name}));
    const split = b.addSystemCommand(&.{ objcopy, "--only-keep-debug" });
    split.addFileArg(lib.getEmittedBin());
    const symbols = split.addOutputFileArg(b.fmt("lib{s}.so.dbg", .{opts.name}));
    return .{ .abi = abi, .lib = stripped, .symbols = symbols };
}

const AndroidBundleParts = struct {
    // Each ABI's library, checked for 16 KB alignment before it is packed, and its symbols.
    natives: []const AndroidNative,
    // The lib/<abi>/lib<name>.so tree the APK packs.
    lib_tree: std.Build.LazyPath,
    dex_dir: std.Build.LazyPath,
    ids: std.Build.LazyPath,
};

// bundletool keeps native libraries uncompressed in the APKs it makes from the bundle, on
// 16 KB boundaries, so they load in place on a 16 KB page device.
const bundle_config_json =
    \\{
    \\  "optimizations": {
    \\    "uncompressNativeLibraries": { "enabled": true, "alignment": "PAGE_ALIGNMENT_16K" }
    \\  }
    \\}
    \\
;

// The base module laid out as bundletool reads it: manifest/AndroidManifest.xml, resources.pb
// and res/ from the protobuf link, dex/classes*.dex, lib/<abi>/.
const bundle_module_script =
    \\set -e; abs() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
    \\PROTO="$(abs "$1")"; DEX="$(abs "$2")"; LIBS="$(abs "$3")"; OUT="$(abs "$4")"
    \\W="$OUT.d"; rm -rf "$W"; mkdir -p "$W/manifest" "$W/dex"
    \\cd "$W"; unzip -q "$PROTO"; mv AndroidManifest.xml manifest/
    \\cp "$DEX"/classes*.dex dex/
    \\cp -R "$LIBS/lib" .
    \\rm -f "$OUT"
    \\zip -X -q -r "$OUT" manifest dex lib resources.pb $(ls -d res assets 2>/dev/null)
    \\cd /; rm -rf "$W"
;

// bundletool builds the bundle, which must then ask for 16 KB alignment: without it Play's
// APKs from the bundle will not install on a 16 KB page device, though a local test looks fine.
// The jar is found when the step runs, and the step runs on every build (the cache does not see
// BUNDLETOOL_JAR), so a changed jar needs no reconfigure and the check is never skipped.
const bundle_build_script =
    \\set -e; JAVA="$1"; MODULE="$2"; CONFIG="$3"; OUT="$4"; shift 4
    \\BT="${BUNDLETOOL_JAR:?set BUNDLETOOL_JAR to bundletool-all-<version>.jar (docs/android.md)}"
    \\rm -f "$OUT"
    \\"$JAVA" -jar "$BT" build-bundle --modules="$MODULE" --config="$CONFIG" --output="$OUT" "$@"
    \\"$JAVA" -jar "$BT" dump config --bundle="$OUT" | grep -q PAGE_ALIGNMENT_16K || {
    \\  echo "the bundle does not ask for 16 KB native library alignment" >&2; exit 1; }
;

// `zig build android-bundle`: the Play upload bundle (.aab) into zig-out/bin, unsigned. It
// shares the APK's libraries and dex and checks each library's 16 KB alignment and the bundle's
// alignment request. The build never sees the upload key: tools/android/sign-bundle.sh signs
// the bundle afterwards, as a separate step that runs no build code.
fn android_bundle(
    b: *std.Build,
    opts: AndroidApkOptions,
    tools: AndroidTools,
    zigui_files: *std.Build.Dependency,
    parts: AndroidBundleParts,
) *std.Build.Step {
    std.debug.assert(opts.bundle_name.len > 0);
    std.debug.assert(parts.natives.len > 0);
    const page_align = b.addExecutable(.{
        .name = "page_align",
        .root_module = b.createModule(.{
            .root_source_file = zigui_files.path("tools/android/page_align.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const align_check = b.addRunArtifact(page_align);
    for (parts.natives) |native| align_check.addFileArg(native.lib);

    const module = b.addSystemCommand(&.{ "sh", "-c", bundle_module_script, "bundle_module" });
    module.addFileArg(android_link_proto(b, opts, tools, zigui_files, parts.ids)); // $1
    module.addDirectoryArg(parts.dex_dir); // $2
    module.addDirectoryArg(parts.lib_tree); // $3
    const base_zip = module.addOutputFileArg("base.zip"); // $4
    module.step.dependOn(&align_check.step);

    const config = b.addWriteFiles().add("BundleConfig.json", bundle_config_json);
    const build_bundle = b.addSystemCommand(&.{ "sh", "-c", bundle_build_script, "bundle_build" });
    build_bundle.addArg(tools.java); // $1
    build_bundle.addFileArg(base_zip); // $2
    build_bundle.addFileArg(config); // $3
    const unsigned_aab = build_bundle.addOutputFileArg("unsigned.aab"); // $4
    build_bundle.has_side_effects = true;
    // Bundle metadata, which Play keeps and does not serve: each library's debug info, which
    // symbolizes native crashes, and R8's mapping, which deobfuscates Java ones.
    for (parts.natives) |native| {
        const symbols = native.symbols orelse continue;
        build_bundle.addPrefixedFileArg(b.fmt(
            "--metadata-file=com.android.tools.build.debugsymbols/{s}/lib{s}.so.dbg:",
            .{ native.abi, opts.name },
        ), symbols);
    }
    if (opts.shrink) {
        build_bundle.addPrefixedFileArg(
            "--metadata-file=com.android.tools.build.obfuscation/proguard.map:",
            parts.dex_dir.path(b, "mapping.txt"),
        );
    }

    const install = b.addInstallBinFile(unsigned_aab, opts.bundle_name);
    return &install.step;
}

// The res dir is staged through a WriteFile first: a directory argument is cached by its path
// alone, so an edited resource would leave res.zip, R and the APK stale.
fn aapt2_compile(b: *std.Build, tools: AndroidTools, dir: std.Build.LazyPath) std.Build.LazyPath {
    const staged = b.addWriteFiles().addCopyDirectory(dir, "", .{
        // Files an OS or editor leaves in a folder; aapt2 stops on some (a backup~).
        .exclude_extensions = &.{ ".DS_Store", "Thumbs.db", "desktop.ini", "~", ".swp" },
    });
    const compile_res = b.addSystemCommand(&.{ tools.aapt2, "compile", "--dir" });
    compile_res.addDirectoryArg(staged);
    compile_res.addArg("-o");
    return compile_res.addOutputFileArg("res.zip");
}

// zigui's own keep rules for R8: its Java shell is entered from the framework and from
// native code by name, and a kept class's native methods keep their JNI names.
const zigui_keep_rules =
    \\-keep class io.qoinly.zigui.** { *; }
    \\-keepclasseswithmembernames,includedescriptorclasses class * { native <methods>; }
    \\
;

// javac every staged source (+ the R classes) against android.jar and the app's jars, then
// d8 (or R8 when shrinking) the classes and jars into classes*.dex in one directory.
fn android_dex(
    b: *std.Build,
    opts: AndroidApkOptions,
    tools: AndroidTools,
    java_tree: std.Build.LazyPath,
    linked: AndroidLinked,
) std.Build.LazyPath {
    std.debug.assert(opts.extra_jars.len <= android_extra_max);
    std.debug.assert(opts.pg_confs.len <= android_extra_max);
    std.debug.assert(opts.shrink or opts.pg_confs.len == 0);
    // Stays bash 3.2 compatible: macOS's /bin/bash has no mapfile.
    const dex_script =
        \\set -e; JAVAC="$1"; LIB="$2"; D8="$3"; JAVA="$4"; R8="$5"; MIN="$6"; OUT="$7"; shift 7
        \\CL="$OUT.cls"; rm -rf "$CL"; mkdir -p "$CL" "$OUT"
        \\CP="$LIB"; SRC=(); JARS=(); PG=()
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in -src) SRC+=("$2");; -jar) CP="$CP:$2"; JARS+=("$2");;
        \\  -pg) PG+=(--pg-conf "$2");; esac; shift 2
        \\done
        \\JAVA_SRC=()
        \\while IFS= read -r f; do JAVA_SRC+=("$f"); done < <(find "${SRC[@]}" -name '*.java')
        \\"$JAVAC" -nowarn -cp "$CP" -d "$CL" "${JAVA_SRC[@]}"
        \\CLASSES=()
        \\while IFS= read -r f; do CLASSES+=("$f"); done < <(find "$CL" -name '*.class')
        \\if [ -z "$R8" ]; then
        \\  "$D8" --lib "$LIB" --min-api "$MIN" --output "$OUT" "${CLASSES[@]}" "${JARS[@]}"
        \\else
        \\  "$JAVA" -cp "$R8" com.android.tools.r8.R8 --release --lib "$LIB" --min-api "$MIN" \
        \\    --output "$OUT" --pg-map-output "$OUT/mapping.txt" "${PG[@]}" \
        \\    "${CLASSES[@]}" "${JARS[@]}"
        \\fi
    ;
    const dex = b.addSystemCommand(&.{ "bash", "-c", dex_script, "dex" });
    dex.addArgs(&.{ tools.javac, tools.android_jar, tools.d8, tools.java });
    dex.addArg(if (opts.shrink) tools.r8_jar else "");
    dex.addArg(b.fmt("{d}", .{opts.min_api}));
    const dex_dir = dex.addOutputDirectoryArg("dex");
    dex.addArg("-src");
    dex.addDirectoryArg(java_tree);
    if (linked.r_java) |dir| {
        dex.addArg("-src");
        dex.addDirectoryArg(dir);
    }
    for (opts.extra_jars) |jar| {
        dex.addArg("-jar");
        dex.addFileArg(jar);
    }
    if (opts.shrink) {
        dex.addArg("-pg");
        dex.addFileArg(b.addWriteFiles().add("zigui-keep.pro", zigui_keep_rules));
        dex.addArg("-pg");
        dex.addFileArg(linked.rules.?);
        for (opts.pg_confs) |conf| {
            dex.addArg("-pg");
            dex.addFileArg(conf);
        }
    }
    dex.setEnvironmentVariable("JAVA_HOME", tools.java_home);
    return dex_dir;
}

// One dynamic .so for `triple`/`arch`, linking the app source against zigui through
// the NDK sysroot (a libc file points Zig at bionic).
fn android_lib(
    b: *std.Build,
    opts: AndroidApkOptions,
    sysroot: []const u8,
    triple: []const u8,
    arch: std.Target.Cpu.Arch,
) *std.Build.Step.Compile {
    const lib_dir = b.fmt("{s}/usr/lib/{s}/{d}", .{ sysroot, triple, opts.min_api });
    const libc = b.addWriteFiles().add(b.fmt("libc-{s}.txt", .{triple}), b.fmt(
        \\include_dir={s}/usr/include
        \\sys_include_dir={s}/usr/include
        \\crt_dir={s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\gcc_dir={s}
        \\darwin_sdk_dir=
        \\
    , .{ sysroot, sysroot, lib_dir, lib_dir }));

    const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .android });
    const zigui_dep = b.dependency("zigui", .{
        .target = target,
        .optimize = opts.optimize,
        .android_accessibility = opts.include_accessibility,
        .android_notification_listener = opts.include_notification_listener,
        .android_broadcast = opts.include_broadcast_receiver,
        .android_biometric = opts.include_biometric,
        .android_qr_scanner = opts.include_qr_scanner,
        .android_java_bridge = opts.include_java_bridge,
        .semantics = opts.semantics,
        .dev_tools = opts.dev_tools,
    });
    const zigui = zigui_dep.module("zigui");
    const lib = b.addLibrary(.{
        .name = opts.name,
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = opts.source,
            .target = target,
            .optimize = opts.optimize,
            .imports = root_imports(b, target, zigui, opts.extra),
        }),
    });
    var seen: FpSeen = .{};
    keep_frame_pointers(lib.root_module, &seen);
    lib.setLibCFile(libc);
    lib.root_module.addLibraryPath(.{ .cwd_relative = lib_dir });
    lib.root_module.linkSystemLibrary("android", .{});
    lib.root_module.linkSystemLibrary("log", .{});
    lib.root_module.linkSystemLibrary("jnigraphics", .{});
    lib.root_module.link_libc = true;
    // Loadable segments on 16 KB boundaries for every ABI, so the library loads on a 16 KB page
    // device (Google Play requires it); the linker's own default differs by architecture. LLVM
    // and LLD in every mode: Zig's own backend and linker, which a Debug x86_64 build would use,
    // ignore the page size.
    lib.link_z_max_page_size = android_page_size;
    lib.link_z_common_page_size = android_page_size;
    lib.use_llvm = true;
    lib.use_lld = true;
    // Debug info in every mode (android_native strips the packed copy) and a build id, by which
    // Play and a crash's tombstone match a library to its symbols.
    lib.root_module.strip = false;
    lib.build_id = .sha1;
    return lib;
}

// Every module in the app's graph keeps frame pointers, in release builds too: a panic's stack
// walk and a tombstone's unwind follow them, so a release crash still names its callers. The
// seen list, not the flag, marks a module visited, so one already set false still has its
// imports walked.
const FpSeen = struct {
    mods: [256]*std.Build.Module = undefined,
    len: usize = 0,

    fn has(self: *const FpSeen, m: *std.Build.Module) bool {
        for (self.mods[0..self.len]) |s| if (s == m) return true;
        return false;
    }
};

fn keep_frame_pointers(m: *std.Build.Module, seen: *FpSeen) void {
    if (seen.has(m)) return;
    std.debug.assert(seen.len < seen.mods.len); // an app's graph has far fewer modules
    seen.mods[seen.len] = m;
    seen.len += 1;
    m.omit_frame_pointer = false;
    for (m.import_table.values()) |dep| keep_frame_pointers(dep, seen);
    std.debug.assert(seen.has(m));
}

fn android_env(b: *std.Build, name: []const u8) ?[]const u8 {
    return b.graph.environ_map.get(name);
}

// Declares one android-capability dependency option and records it in the options
// module the library imports as `android_caps`. Off unless a consumer opts in.
fn android_cap(b: *std.Build, o: *std.Build.Step.Options, name: []const u8, flag: []const u8) void {
    const on = b.option(bool, flag, "android capability bridge (opt-in)") orelse false;
    o.addOption(bool, name, on);
}

// iOS bundling, part of the consumer build-time API. A consumer's build.zig reaches this
// via `@import("zigui")` and calls iosApp once: it cross-compiles the app for the iOS
// Simulator, assembles a .app from the executable plus the app's Info.plist, and (on
// `zig build run`) installs and launches it on the booted simulator. The simulator needs no code
// signing; a real device build + signing is a separate path. Mirrors androidApk.
pub const IOSAppOptions = struct {
    // The bundle + executable base name; must match Info.plist CFBundleExecutable.
    name: []const u8,
    // The app's root Zig source (imports the "zigui" module).
    source: std.Build.LazyPath,
    // The app's Info.plist.
    info_plist: std.Build.LazyPath,
    // The bundle identifier, for `zig build run`'s simctl launch.
    bundle_id: []const u8,
    optimize: std.builtin.OptimizeMode,
    // Which simulator to install onto: a UDID from `xcrun simctl list`, or "booted" for the
    // running one. Real-device install (devicectl + signing) is a separate path.
    device: []const u8 = "booted",
    // Extra module imports for the app's root source, built for the simulator target alongside
    // zigui (the same hook as androidApk's), so a consumer resolves its own dependencies for
    // the same target.
    extra: ?ExtraImports = null,
    // The app's own Swift files, built together as the module <name>Swift and linked into the
    // app. The Info.plist's MinimumOSVersion must then be 18.0 or later.
    swift_sources: []const std.Build.LazyPath = &.{},
    // System frameworks the app's own code uses beyond zigui's (e.g. "StoreKit").
    frameworks: []const []const u8 = &.{},
    // napi.swift: the app's Zig calls its Swift classes by name and takes what they post
    // through ZiguiBridge. Needs swift_sources.
    include_swift_bridge: bool = false,
    // Screen reader support; false compiles it out (docs/semantics.md).
    semantics: bool = true,
    // The debug overlay, dumps and lint in this build too (docs/debugging.md).
    dev_tools: bool = false,
    // Files copied to the bundle's root under the names given: the icon files the
    // Info.plist names, or anything else the app reads from its bundle.
    resources: []const IOSResource = &.{},
};

// A file for the app bundle and the name it has there (an icon file's name carries its
// scale, such as "AppIcon60x60@2x.png").
pub const IOSResource = struct {
    file: std.Build.LazyPath,
    name: []const u8,
};

// More than this many resources means a runaway build.
const ios_resources_max = 256;

// Null on a non-macOS host: the simulator SDK and simctl come with Xcode, and resolving the SDK
// path at configure time would fail every build there, not just the iOS one.
pub fn iosApp(b: *std.Build, opts: IOSAppOptions) ?*std.Build.Step {
    std.debug.assert(opts.name.len > 0);
    std.debug.assert(opts.bundle_id.len > 0);
    if (opts.include_swift_bridge and opts.swift_sources.len == 0) {
        std.debug.panic("iosApp: include_swift_bridge needs swift_sources", .{});
    }
    if (b.graph.host.result.os.tag != .macos) return null;
    const target = b.resolveTargetQuery(.{
        .cpu_arch = b.graph.host.result.cpu.arch,
        .os_tag = .ios,
        .abi = .simulator,
    });
    const zigui_dep = b.dependency("zigui", .{
        .target = target,
        .optimize = opts.optimize,
        .ios_bundle_id = opts.bundle_id,
        .ios_swift_bridge = opts.include_swift_bridge,
        .semantics = opts.semantics,
        .dev_tools = opts.dev_tools,
    });
    const zigui = zigui_dep.module("zigui");
    const exe = b.addExecutable(.{
        .name = opts.name,
        .root_module = b.createModule(.{
            .root_source_file = opts.source,
            .target = target,
            .optimize = opts.optimize,
            .imports = root_imports(b, target, zigui, opts.extra),
        }),
    });
    ios_sim_paths(b, exe.root_module);
    for (opts.frameworks) |name| exe.root_module.linkFramework(name, .{ .needed = true });
    if (opts.swift_sources.len > 0) ios_swift(b, exe, zigui_dep, opts, target);

    // Assemble <name>.app: the executable plus the Info.plist at the bundle root.
    const app_dir = b.fmt("{s}.app", .{opts.name});
    const bundle = b.addWriteFiles();
    if (opts.swift_sources.len > 0) {
        const check = b.addSystemCommand(&.{"sh"});
        check.addFileArg(zigui_dep.path("tools/ios/ld-previous-check.sh"));
        check.addFileArg(exe.getEmittedBin());
        check.addFileArg(opts.info_plist);
        check.addArg(ios_sim_sdk(b));
        bundle.step.dependOn(&check.step);
    }
    _ = bundle.addCopyFile(exe.getEmittedBin(), b.fmt("{s}/{s}", .{ app_dir, opts.name }));
    _ = bundle.addCopyFile(opts.info_plist, b.fmt("{s}/Info.plist", .{app_dir}));
    std.debug.assert(opts.resources.len <= ios_resources_max);
    for (opts.resources, 0..) |res, i| {
        if (ios_resource.refused(res.name, opts.name)) |why|
            std.debug.panic("iosApp: resource \"{s}\": {s}", .{ res.name, why });
        for (opts.resources[0..i]) |earlier| {
            if (ios_resource.same(earlier.name, res.name))
                std.debug.panic("iosApp: two resources are named \"{s}\"", .{res.name});
        }
        _ = bundle.addCopyFile(res.file, b.fmt("{s}/{s}", .{ app_dir, res.name }));
    }
    const app_path = bundle.getDirectory().path(b, app_dir);

    const install = b.addInstallDirectory(.{
        .source_dir = app_path,
        .install_dir = .bin,
        .install_subdir = app_dir,
    });
    b.getInstallStep().dependOn(&install.step);

    // `zig build ios` builds the bundle; the returned launch step (install + launch on the
    // booted simulator) is what the consumer wires into the `run` dispatcher.
    const build_step = b.step("ios", "Build the iOS .app bundle");
    build_step.dependOn(&install.step);
    const sim_install = b.addSystemCommand(&.{ "xcrun", "simctl", "install", opts.device });
    sim_install.addDirectoryArg(app_path);
    const sim_launch = b.addSystemCommand(&.{
        "xcrun", "simctl", "launch", opts.device, opts.bundle_id,
    });
    sim_launch.step.dependOn(&sim_install.step);
    return &sim_launch.step;
}

// The app's Swift: swiftc builds it into one object (Zig doesn't compile Swift), linked into
// the executable. Zig's linker ignores the object's autolink entries, so every Swift library
// of the SDK is offered and the ones nothing uses are dropped (dead_strip_dylibs, which is
// why zigui's own frameworks are linked as needed). It also ignores the SDK's $ld$previous
// entries, which move a library or a symbol to another install name below some OS version
// (libswift_Builtin_float below 18.0, and later ones up to 26.x), so tools/ios/
// ld-previous-check.sh fails the build when the linked app uses one that applies to its
// MinimumOSVersion. 18.0 is the floor: below it every Swift app hits one.
fn ios_swift(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    zigui_dep: *std.Build.Dependency,
    opts: IOSAppOptions,
    target: std.Build.ResolvedTarget,
) void {
    std.debug.assert(opts.swift_sources.len > 0);
    const sdk = ios_sim_sdk(b);
    const arch: []const u8 = switch (target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x86_64",
        else => std.debug.panic("iosApp: no simulator for {t}", .{target.result.cpu.arch}),
    };
    const swiftc = b.addSystemCommand(&.{ "sh", "-c", IOS_SWIFTC, "swiftc" });
    swiftc.addFileArg(opts.info_plist);
    swiftc.addArgs(&.{ arch, "-sdk", sdk, "-parse-as-library", "-wmo", "-emit-object" });
    swiftc.addArgs(&.{ "-module-name", b.fmt("{s}Swift", .{opts.name}) });
    swiftc.addArg(if (opts.optimize == .debug) "-Onone" else "-O");
    swiftc.addPrefixedDirectoryArg("-I", zigui_dep.path("src/platform/ios/swift/include"));
    if (opts.include_swift_bridge) {
        swiftc.addFileArg(zigui_dep.path("src/platform/ios/swift/ZiguiBridge.swift"));
    }
    for (opts.swift_sources) |src| swiftc.addFileArg(src);
    swiftc.addArg("-o");
    const m = exe.root_module;
    m.addObjectFile(swiftc.addOutputFileArg(b.fmt("{s}Swift.o", .{opts.name})));

    const swift_lib = b.fmt("{s}/usr/lib/swift", .{sdk});
    m.addLibraryPath(.{ .cwd_relative = swift_lib });
    var dir = std.Io.Dir.cwd().openDir(b.graph.io, swift_lib, .{ .iterate = true }) catch
        std.debug.panic("iosApp: no Swift libraries at {s}", .{swift_lib});
    defer dir.close(b.graph.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(b.graph.io) catch |err| std.debug.panic("iosApp: {s}: {t}", .{ swift_lib, err })) |e| {
        if (!std.mem.startsWith(u8, e.name, "libswift") or !std.mem.endsWith(u8, e.name, ".tbd")) continue;
        names.append(b.allocator, b.dupe(e.name[3 .. e.name.len - 4])) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    std.debug.assert(names.items.len > 0);
    for (names.items) |name| m.linkSystemLibrary(name, .{});
    exe.dead_strip_dylibs = true;
}

// sh -c: $1 the Info.plist, $2 the arch, the rest swiftc's. It reads MinimumOSVersion so the
// Swift targets the app's own minimum, and refuses one below 18.0.
const IOS_SWIFTC =
    \\plist="$1"; arch="$2"; shift 2
    \\v="$(plutil -extract MinimumOSVersion raw -o - "$plist")" || exit 1
    \\major="${v%%.*}"
    \\case "$major" in ''|*[!0-9]*) major=0 ;; esac
    \\if [ "$major" -lt 18 ]; then
    \\  echo "iosApp: an app with Swift needs MinimumOSVersion 18.0 or later in its Info.plist (it has '$v')" >&2
    \\  exit 1
    \\fi
    \\exec xcrun --sdk iphonesimulator swiftc -target "$arch-apple-ios$v-simulator" "$@"
;

// The `run` dispatcher, part of the consumer build-time API.
pub const RunTarget = struct {
    name: []const u8,
    // The platform's launch step; null when this host can not build the target (androidApk
    // with no ANDROID_HOME, iosApp off macOS). `run` then fails with a message if that target
    // is the one picked.
    step: ?*std.Build.Step,
};

// Wires one `run` step that dispatches on the first `--` arg: `zig build run -- ios` runs the
// "ios" target. With no arg, the first target runs. The device id (the second arg) is read by
// the caller and passed to the build helper, so it reaches the install/launch command.
pub fn runStep(b: *std.Build, targets: []const RunTarget) void {
    std.debug.assert(targets.len > 0);
    const run = b.step("run", "Run a target on a device: zig build run -- <target> [device]");
    const which = b.option([]const u8, "run-target", "which declared target to run") orelse
        targets[0].name;
    for (targets) |t| {
        if (std.mem.eql(u8, t.name, which)) {
            const step = t.step orelse
                &b.addFail(b.fmt("run: target '{s}' is unavailable on this host", .{which})).step;
            run.dependOn(step);
            return;
        }
    }
    run.dependOn(&b.addFail(b.fmt("run: unknown target '{s}'", .{which})).step);
}

// The high-level app() API, which the CLI scaffolds.
pub const DesktopTarget = struct { name: []const u8 };
pub const AndroidTarget = struct {
    name: []const u8,
    manifest: std.Build.LazyPath,
    package_name: []const u8,
    out_name: []const u8 = "app.apk",
    activity: []const u8 = "io.qoinly.zigui.ZiguiActivity",
    include_accessibility: bool = false,
    include_notification_listener: bool = false,
    include_broadcast_receiver: bool = false,
    include_biometric: bool = false,
    include_secure_store: bool = false,
    include_qr_scanner: bool = false,
    include_java_bridge: bool = false,
    include_share_provider: bool = false,
};
pub const IOSTarget = struct {
    name: []const u8,
    info_plist: std.Build.LazyPath,
    bundle_id: []const u8,
    swift_sources: []const std.Build.LazyPath = &.{},
    frameworks: []const []const u8 = &.{},
    include_swift_bridge: bool = false,
};
pub const AppOptions = struct {
    // The shared root source (src/main.zig); every selected target builds it.
    source: std.Build.LazyPath,
    desktop: ?DesktopTarget = null,
    android: ?AndroidTarget = null,
    ios: ?IOSTarget = null,
};

// Declare the targets; zigui wires the per-platform build steps (`zig build desktop|android|
// ios`) plus one `run` dispatcher (`zig build run -- ios [udid]`) that reads the platform and
// device from the `--` args. The low-level desktopExe/androidApk/iosApp stay for finer control.
pub fn app(b: *std.Build, opts: AppOptions) void {
    const optimize = b.standardOptimizeOption(.{});
    const device = b.option([]const u8, "device", "device id for `zig build run`") orelse "";
    const semantics = b.option(bool, "semantics", "Screen reader support (default on)") orelse true;
    const dev_tools = b.option(bool, "dev_tools", "Debug tools in any build") orelse false;
    var targets: [3]RunTarget = undefined;
    var n: u8 = 0;
    if (opts.desktop) |d| {
        const step = desktop_exe(b, opts.source, d.name, optimize, semantics);
        targets[n] = .{ .name = "desktop", .step = step };
        n += 1;
    }
    if (opts.android) |a| {
        const run = androidApk(b, .{
            .name = a.name,
            .source = opts.source,
            .manifest = a.manifest,
            .package_name = a.package_name,
            .optimize = optimize,
            .device = device,
            .out_name = a.out_name,
            .activity = a.activity,
            .include_accessibility = a.include_accessibility,
            .include_notification_listener = a.include_notification_listener,
            .include_broadcast_receiver = a.include_broadcast_receiver,
            .include_biometric = a.include_biometric,
            .include_secure_store = a.include_secure_store,
            .include_qr_scanner = a.include_qr_scanner,
            .include_java_bridge = a.include_java_bridge,
            .include_share_provider = a.include_share_provider,
            .semantics = semantics,
            .dev_tools = dev_tools,
        });
        targets[n] = .{ .name = "android", .step = run };
        n += 1;
    }
    if (opts.ios) |i| {
        // A Debug iOS build pulls a simulator-absent symbol; force at least ReleaseSmall.
        const ios_optimize = if (optimize == .debug) .small else optimize;
        const run = iosApp(b, .{
            .name = i.name,
            .source = opts.source,
            .info_plist = i.info_plist,
            .bundle_id = i.bundle_id,
            .optimize = ios_optimize,
            .device = if (device.len > 0) device else "booted",
            .swift_sources = i.swift_sources,
            .frameworks = i.frameworks,
            .include_swift_bridge = i.include_swift_bridge,
            .semantics = semantics,
            .dev_tools = dev_tools,
        });
        targets[n] = .{ .name = "ios", .step = run };
        n += 1;
    }
    if (n > 0) runStep(b, targets[0..n]);
}

// The desktop executable + a `desktop` build step; returns its run step for the dispatcher.
pub fn desktopExe(
    b: *std.Build,
    source: std.Build.LazyPath,
    name: []const u8,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step {
    return desktop_exe(b, source, name, optimize, true);
}

fn desktop_exe(
    b: *std.Build,
    source: std.Build.LazyPath,
    name: []const u8,
    optimize: std.builtin.OptimizeMode,
    semantics: bool,
) *std.Build.Step {
    const target = b.standardTargetOptions(.{});
    const zigui_dep = b.dependency("zigui", .{
        .target = target,
        .optimize = optimize,
        .semantics = semantics,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = source,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigui", .module = zigui_dep.module("zigui") }},
        }),
    });
    // Depend on this exe's own install (not the global one), so `run -- desktop` does not drag
    // in a sibling iOS/Android build.
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    const build_step = b.step("desktop", "Build the desktop app");
    build_step.dependOn(&install.step);
    const run = b.addRunArtifact(exe);
    run.step.dependOn(&install.step);
    return &run.step;
}

fn add_icongen(b: *std.Build) void {
    const icongen_root = b.createModule(.{
        .root_source_file = b.path("tools/icongen.zig"),
        .target = b.graph.host, // a host tool: it runs at build time, never ships
        .optimize = .debug,
    });
    const icongen_exe = b.addExecutable(.{ .name = "icongen", .root_module = icongen_root });
    const icongen_step = b.step(
        "icongen",
        "Regenerate src/icon_lucide_data.zig from Lucide SVGs",
    );
    const lucide_dir_option = b.option(
        []const u8,
        "lucide-dir",
        "Lucide SVG icons dir for `zig build icongen`",
    );
    if (lucide_dir_option) |lucide_dir| {
        const run = b.addRunArtifact(icongen_exe);
        run.setCwd(b.path(".")); // it writes the out path relative to the repo root
        run.has_side_effects = true; // rewrites a source file: never skip on cache hit
        run.addArgs(&.{ lucide_dir, "src/icon_lucide_data.zig" });
        icongen_step.dependOn(&run.step);
    } else {
        const fail = b.addFail("icongen needs -Dlucide-dir=<path to Lucide icons>");
        icongen_step.dependOn(&fail.step);
    }
}
