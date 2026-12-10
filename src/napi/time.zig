// The calendar and clock in the device's own time zone, for dates shown to a person. A moment
// stored as unix seconds reads as UTC through std.time.epoch, which puts a key added after
// midnight in UTC+7 on the day before. Any platform; UTC where the zone can't be read.
const std = @import("std");
const builtin = @import("builtin");

pub const Local = struct {
    year: i32,
    month: u8, // 1-12
    mday: u8, // 1-31
    wday: u8, // 0 is Sunday
    hour: u8,
    min: u8,
    sec: u8,
    offset_s: i32, // east of UTC
    // Local days since 1970-01-01: two moments share a calendar day when this matches.
    day: i64,
};

pub fn local(unix_secs: i64) Local {
    const off: ?i32 = switch (builtin.os.tag) {
        .linux, .macos, .ios, .freebsd, .openbsd, .netbsd => if (builtin.link_libc) posix_offset(unix_secs) else null,
        .windows => windows_offset(unix_secs),
        else => null,
    };
    const l = at_offset(unix_secs, off orelse 0);
    std.debug.assert(l.day * 86400 <= unix_secs + l.offset_s);
    std.debug.assert(l.mday >= 1 and l.hour < 24);
    return l;
}

// The fields of `unix_secs` seen `offset_s` east of UTC.
pub fn at_offset(unix_secs: i64, offset_s: i32) Local {
    std.debug.assert(offset_s > -24 * 3600 and offset_s < 24 * 3600);
    const t = unix_secs + offset_s;
    const day = @divFloor(t, 86400);
    const in_day: u32 = @intCast(t - day * 86400);
    const c = civil(day);
    std.debug.assert(c.month >= 1 and c.month <= 12);
    return .{
        .year = c.year,
        .month = c.month,
        .mday = c.mday,
        .wday = @intCast(@mod(day + 4, 7)), // 1970-01-01 was a Thursday
        .hour = @intCast(in_day / 3600),
        .min = @intCast(in_day / 60 % 60),
        .sec = @intCast(in_day % 60),
        .offset_s = offset_s,
        .day = day,
    };
}

const Civil = struct { year: i32, month: u8, mday: u8 };

// Days since 1970-01-01 to a proleptic Gregorian date, before 1970 too (Howard Hinnant's
// civil_from_days).
fn civil(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const mday = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    std.debug.assert(mday >= 1 and mday <= 31);
    std.debug.assert(month >= 1 and month <= 12);
    return .{ .year = @intCast(yoe + era * 400 + @intFromBool(month <= 2)), .month = @intCast(month), .mday = @intCast(mday) };
}

// libc `struct tm` (glibc, musl, bionic and Apple, tm_gmtoff and tm_zone included so the size
// matches what localtime_r writes).
const Ctm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(timep: *const c_long, result: *Ctm) ?*Ctm;

fn posix_offset(unix_secs: i64) ?i32 {
    const t: c_long = std.math.cast(c_long, unix_secs) orelse return null;
    var tm: Ctm = undefined;
    if (localtime_r(&t, &tm) == null) return null;
    if (tm.gmtoff <= -24 * 3600 or tm.gmtoff >= 24 * 3600) return null;
    return @intCast(tm.gmtoff);
}

const SystemTime = extern struct {
    year: u16,
    month: u16,
    wday: u16,
    mday: u16,
    hour: u16,
    min: u16,
    sec: u16,
    ms: u16,
};
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(zone: ?*const anyopaque, utc: *const SystemTime, out: *SystemTime) callconv(.winapi) i32;

// Windows has no offset to ask for: convert the moment and see how far it moved. The current
// zone's rules apply, its daylight time included.
fn windows_offset(unix_secs: i64) ?i32 {
    if (unix_secs < 0) return null;
    const u = at_offset(unix_secs, 0);
    const utc: SystemTime = .{
        .year = @intCast(u.year),
        .month = u.month,
        .wday = u.wday,
        .mday = u.mday,
        .hour = u.hour,
        .min = u.min,
        .sec = u.sec,
        .ms = 0,
    };
    var lt: SystemTime = undefined;
    if (SystemTimeToTzSpecificLocalTime(null, &utc, &lt) == 0) return null;
    const lday = days_from_civil(lt.year, lt.month, lt.mday);
    const lsecs = lday * 86400 + @as(i64, lt.hour) * 3600 + @as(i64, lt.min) * 60 + lt.sec;
    const off = lsecs - unix_secs;
    if (off <= -24 * 3600 or off >= 24 * 3600) return null;
    return @intCast(off);
}

fn days_from_civil(year: i64, month: u16, mday: u16) i64 {
    std.debug.assert(month >= 1 and month <= 12);
    std.debug.assert(mday >= 1 and mday <= 31);
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (month > 2) month - 3 else month + 9;
    const doy = @divFloor(153 * mp + 2, 5) + mday - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const testing = std.testing;

test "a moment after midnight east of UTC is on the next day there" {
    // 2026-12-09 18:50 UTC is 01:50 on the 10th in UTC+7.
    const t: i64 = 1796842200;
    const u = at_offset(t, 0);
    try testing.expectEqual(@as(u8, 9), u.mday);
    try testing.expectEqual(@as(u8, 18), u.hour);
    const wib = at_offset(t, 7 * 3600);
    try testing.expectEqual(@as(i32, 2026), wib.year);
    try testing.expectEqual(@as(u8, 12), wib.month);
    try testing.expectEqual(@as(u8, 10), wib.mday);
    try testing.expectEqual(@as(u8, 1), wib.hour);
    try testing.expectEqual(@as(u8, 50), wib.min);
    try testing.expectEqual(@as(u8, 4), wib.wday); // a Thursday
    try testing.expectEqual(u.day + 1, wib.day);
    const west = at_offset(t, -10 * 3600);
    try testing.expectEqual(@as(u8, 9), west.mday);
    try testing.expectEqual(@as(u8, 8), west.hour);
}

test "the calendar holds across leap days, years and the epoch, both ways" {
    var prng = std.Random.DefaultPrng.init(0x7173);
    const rng = prng.random();
    for (0..20_000) |_| {
        const days = rng.intRangeAtMost(i64, -800_000, 800_000);
        const c = civil(days);
        try testing.expectEqual(days, days_from_civil(c.year, c.month, c.mday));
        const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(days, 0) * 86400) };
        if (days < 0) continue;
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        try testing.expectEqual(@as(i32, @intCast(yd.year)), c.year);
        try testing.expectEqual(md.month.numeric(), c.month);
        try testing.expectEqual(@as(u8, md.day_index) + 1, c.mday);
    }
    try testing.expectEqual(Civil{ .year = 2028, .month = 2, .mday = 29 }, civil(days_from_civil(2028, 2, 29)));
    try testing.expectEqual(Civil{ .year = 1969, .month = 12, .mday = 31 }, civil(-1));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn tzset() void;

test "local reads the device's zone" {
    if (builtin.os.tag != .linux or !builtin.link_libc) return error.SkipZigTest;
    _ = setenv("TZ", "WIB-7", 1); // a POSIX zone: needs no tzdata
    tzset();
    const l = local(1796842200);
    try testing.expectEqual(@as(i32, 7 * 3600), l.offset_s);
    try testing.expectEqual(@as(u8, 10), l.mday);
    _ = setenv("TZ", "UTC0", 1);
    tzset();
    try testing.expectEqual(@as(u8, 9), local(1796842200).mday);
}
