const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const optimize = b.standardOptimizeOption(.{});

    const zigui = b.dependency("zigui", .{
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "zigui", .module = zigui.module("zigui") }},
        }),
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    const install = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    });
    b.getInstallStep().dependOn(&install.step);
    const scripts = zigui.path("src/platform/web");
    const host = b.addInstallFile(scripts.path(b, "host.js"), "web/zigui.js");
    b.getInstallStep().dependOn(&host.step);
    const webgl = b.addInstallFile(scripts.path(b, "webgl.js"), "web/webgl.js");
    b.getInstallStep().dependOn(&webgl.step);
    b.installDirectory(.{
        .source_dir = b.path("web"),
        .install_dir = .{ .custom = "web" },
        .install_subdir = "",
    });
}
