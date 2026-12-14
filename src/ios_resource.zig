// Which names a file may take at the root of an iOS app bundle (build.zig's iosApp checks
// each resource with this before it copies anything).
const std = @import("std");

// Names the bundle step, the linker or signing write at the bundle's root.
const own = [_][]const u8{
    "Info.plist",
    "Frameworks",
    "_CodeSignature",
    "PkgInfo",
    "embedded.mobileprovision",
};

// Why a resource's name cannot be used, or null: it is a plain file name at the bundle's
// root, never a path out of it, and never over what the bundle holds itself. Names are
// compared without case, as the usual macOS file system does.
pub fn refused(name: []const u8, exe_name: []const u8) ?[]const u8 {
    if (name.len == 0) return "a resource needs a name";
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return "a file name, not a path";
    const dots = std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
    if (dots) return "a file name, not a directory";
    if (std.ascii.eqlIgnoreCase(name, exe_name)) return "the app's executable";
    for (own) |kept| {
        if (std.ascii.eqlIgnoreCase(name, kept)) return "a name the bundle keeps for itself";
    }
    return null;
}

// Whether two resources would land on one file.
pub fn same(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

test "an ios resource is a plain file name the bundle does not keep for itself" {
    const t = std.testing;
    try t.expect(refused("AppIcon60x60@2x.png", "App") == null);
    try t.expect(refused("", "App") != null);
    try t.expect(refused("a/b.png", "App") != null);
    try t.expect(refused("..", "App") != null);
    try t.expect(refused("Info.plist", "App") != null);
    try t.expect(refused("info.plist", "App") != null); // the file system folds case
    try t.expect(refused("App", "App") != null);
    try t.expect(refused("app", "App") != null);
    try t.expect(refused("Frameworks", "App") != null);
    try t.expect(same("Icon.png", "icon.PNG"));
    try t.expect(!same("Icon.png", "Icon2.png"));
}
