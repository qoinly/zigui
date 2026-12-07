// Local secret store on iOS: a stable 32-byte key per alias, kept in the keychain as a
// generic password. It stays on this device only (not in backups, not moved to a new
// phone, the way the Android Keystore-sealed key never leaves its device) and is readable
// after the first unlock, so work that runs while the phone is locked still finds it.
// Unavailable when the keychain can not provide the key: the caller keeps its secrets
// unavailable rather than using a key that would change on the next launch. A missing item is
// a first use here (a restore onto a new phone looks the same), so a key never reads as lost.
const std = @import("std");
const KeyState = @import("../../../napi/secure.zig").KeyState;

const SERVICE = "zigui.secure";
const KEY_LEN = 32;

pub fn get_key(alias: []const u8, out: *[KEY_LEN]u8) KeyState {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    switch (copy_existing(alias, out)) {
        .found => return .ok,
        .failed => return .unavailable,
        .missing => {},
    }
    return if (create(alias, out)) .ok else .unavailable;
}

// Deletes the alias's item and makes a fresh key. Only after the user agreed to start over.
pub fn reset_key(alias: []const u8, out: *[KEY_LEN]u8) bool {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    const service = cf_string(SERVICE) orelse return false;
    defer CFRelease(service);
    const account = cf_string(alias) orelse return false;
    defer CFRelease(account);
    const keys = [_]CFTypeRef{ kSecClass, kSecAttrService, kSecAttrAccount };
    const values = [_]CFTypeRef{ kSecClassGenericPassword, service, account };
    const query = cf_dict(&keys, &values) orelse return false;
    defer CFRelease(query);
    const status = SecItemDelete(query);
    if (status != errSecSuccess and status != errSecItemNotFound) return false;
    return create(alias, out);
}

fn create(alias: []const u8, out: *[KEY_LEN]u8) bool {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    var fresh: [KEY_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &fresh); // a key copy left on the stack is a key leaked
    if (SecRandomCopyBytes(null, KEY_LEN, &fresh) != errSecSuccess) return false;
    switch (add(alias, &fresh)) {
        .added => {
            out.* = fresh;
            return true;
        },
        // Another launch won the race: its key is the one to keep.
        .duplicate => return copy_existing(alias, out) == .found,
        .failed => return false,
    }
}

const Found = enum { found, missing, failed };

fn copy_existing(alias: []const u8, out: *[KEY_LEN]u8) Found {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    const service = cf_string(SERVICE) orelse return .failed;
    defer CFRelease(service);
    const account = cf_string(alias) orelse return .failed;
    defer CFRelease(account);
    const keys = [_]CFTypeRef{
        kSecClass,
        kSecAttrService,
        kSecAttrAccount,
        kSecReturnData,
        kSecMatchLimit,
    };
    const values = [_]CFTypeRef{
        kSecClassGenericPassword,
        service,
        account,
        kCFBooleanTrue,
        kSecMatchLimitOne,
    };
    const query = cf_dict(&keys, &values) orelse return .failed;
    defer CFRelease(query);
    var result: CFTypeRef = null;
    const status = SecItemCopyMatching(query, &result);
    if (status == errSecItemNotFound) return .missing;
    if (status != errSecSuccess) return .failed;
    const data = result orelse return .failed;
    defer CFRelease(data);
    // Anything but exactly 32 bytes is not a key this made: refuse it rather than shadow it.
    if (CFDataGetLength(data) != KEY_LEN) return .failed;
    const bytes = CFDataGetBytePtr(data) orelse return .failed;
    @memcpy(out, bytes[0..KEY_LEN]);
    return .found;
}

const Added = enum { added, duplicate, failed };

fn add(alias: []const u8, key: *const [KEY_LEN]u8) Added {
    std.debug.assert(alias.len > 0);
    std.debug.assert(alias.len <= 256);
    const service = cf_string(SERVICE) orelse return .failed;
    defer CFRelease(service);
    const account = cf_string(alias) orelse return .failed;
    defer CFRelease(account);
    const data = CFDataCreate(null, key, KEY_LEN) orelse return .failed;
    defer CFRelease(data);
    const keys = [_]CFTypeRef{
        kSecClass,
        kSecAttrService,
        kSecAttrAccount,
        kSecAttrAccessible,
        kSecValueData,
    };
    const values = [_]CFTypeRef{
        kSecClassGenericPassword,
        service,
        account,
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        data,
    };
    const attrs = cf_dict(&keys, &values) orelse return .failed;
    defer CFRelease(attrs);
    const status = SecItemAdd(attrs, null);
    if (status == errSecDuplicateItem) return .duplicate;
    if (status != errSecSuccess) return .failed;
    return .added;
}

const CFTypeRef = ?*const anyopaque;
const CFIndex = c_long;
const OSStatus = i32;

const errSecSuccess: OSStatus = 0;
const errSecItemNotFound: OSStatus = -25300;
const errSecDuplicateItem: OSStatus = -25299;
const kCFStringEncodingUTF8: u32 = 0x0800_0100;

extern "c" var kSecClass: CFTypeRef;
extern "c" var kSecClassGenericPassword: CFTypeRef;
extern "c" var kSecAttrService: CFTypeRef;
extern "c" var kSecAttrAccount: CFTypeRef;
extern "c" var kSecAttrAccessible: CFTypeRef;
extern "c" var kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: CFTypeRef;
extern "c" var kSecReturnData: CFTypeRef;
extern "c" var kSecMatchLimit: CFTypeRef;
extern "c" var kSecMatchLimitOne: CFTypeRef;
extern "c" var kSecValueData: CFTypeRef;
extern "c" var kCFBooleanTrue: CFTypeRef;
extern "c" var kCFTypeDictionaryKeyCallBacks: anyopaque;
extern "c" var kCFTypeDictionaryValueCallBacks: anyopaque;

extern "c" fn SecItemCopyMatching(query: CFTypeRef, result: *CFTypeRef) OSStatus;
extern "c" fn SecItemAdd(attributes: CFTypeRef, result: ?*CFTypeRef) OSStatus;
extern "c" fn SecItemDelete(query: CFTypeRef) OSStatus;
extern "c" fn SecRandomCopyBytes(rnd: ?*const anyopaque, count: usize, bytes: [*]u8) c_int;
extern "c" fn CFRelease(cf: CFTypeRef) void;
extern "c" fn CFStringCreateWithBytes(
    alloc: CFTypeRef,
    bytes: [*]const u8,
    len: CFIndex,
    encoding: u32,
    is_external: u8,
) CFTypeRef;
extern "c" fn CFDataCreate(alloc: CFTypeRef, bytes: [*]const u8, len: CFIndex) CFTypeRef;
extern "c" fn CFDataGetLength(data: CFTypeRef) CFIndex;
extern "c" fn CFDataGetBytePtr(data: CFTypeRef) ?[*]const u8;
extern "c" fn CFDictionaryCreate(
    alloc: CFTypeRef,
    keys: [*]const CFTypeRef,
    values: [*]const CFTypeRef,
    count: CFIndex,
    key_callbacks: *const anyopaque,
    value_callbacks: *const anyopaque,
) CFTypeRef;

fn cf_string(s: []const u8) CFTypeRef {
    std.debug.assert(s.len > 0);
    std.debug.assert(s.len <= 256);
    return CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), kCFStringEncodingUTF8, 0);
}

fn cf_dict(keys: []const CFTypeRef, values: []const CFTypeRef) CFTypeRef {
    std.debug.assert(keys.len == values.len);
    std.debug.assert(keys.len <= 8);
    return CFDictionaryCreate(
        null,
        keys.ptr,
        values.ptr,
        @intCast(keys.len),
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks,
    );
}
