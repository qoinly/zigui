// Local secret store: a stable per-alias key that never leaves the device (Android:
// sealed by the Keystore; iOS: the keychain, this device only). An app uses it to hold
// the master key for its own encrypted storage without ever persisting that key in the
// clear.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("secure");

// What get_key found. `lost`: a key was kept for the alias but can't be read back (Android:
// its Keystore key is gone, as after a backup restored on a new phone); nothing replaces it
// until reset_key. `unavailable`: the store can't be used now (keep secrets off).
pub const KeyState = enum { ok, lost, unavailable };

// The alias's 32-byte key in `out`, created on first use and unchanged after.
pub fn get_key(alias: []const u8, out: *[32]u8) KeyState {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    if (@hasDecl(impl, "get_key")) return impl.get_key(alias, out);
    p.unsupported("secure.get_key");
}

// A fresh key for `alias` in place of whatever is kept (Android sets the old sealed blob
// aside). Everything sealed under the old key stays sealed under it, so call this only after
// the user agreed to start over; never on its own. False when the store can't be used.
pub fn reset_key(alias: []const u8, out: *[32]u8) bool {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    if (@hasDecl(impl, "reset_key")) return impl.reset_key(alias, out);
    p.unsupported("secure.reset_key");
}

// get_key, true only for a key in hand: a lost key reads as unavailable.
pub fn get_or_create_key(alias: []const u8, out: *[32]u8) bool {
    if (@hasDecl(impl, "get_key")) return get_key(alias, out) == .ok;
    p.unsupported("secure.get_or_create_key");
}
