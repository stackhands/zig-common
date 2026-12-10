//! Monotonic clock, proleptic Gregorian civil dates, and RFC 3339 UTC formatting.
const std = @import("std");
const linux = std.os.linux;

/// Monotonic time in milliseconds (`CLOCK_MONOTONIC`).
pub fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Wall-clock UTC epoch seconds (`CLOCK_REALTIME`).
pub fn realtimeSec() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// A calendar date in the proleptic Gregorian calendar.
pub const CivilDate = struct {
    year: i64,
    month: u8,
    day: u8,
};

/// Convert days since 1970-01-01 to a proleptic Gregorian date
/// (Howard Hinnant's civil-from-days algorithm).
pub fn civilFromDays(z_in: i64) CivilDate {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .year = y + @as(i64, @intFromBool(m <= 2)), .month = m, .day = d };
}

/// Convert a proleptic Gregorian date to days since 1970-01-01.
pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = year - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m_adj: u64 = if (month > 2) @as(u64, month) - 3 else @as(u64, month) + 9;
    const doy: u64 = (153 * m_adj + 2) / 5 + @as(u64, day) - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

/// True when `year` is a Gregorian leap year.
pub fn isLeapYear(year: i64) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

/// Number of calendar days in `(year, month)` for `month` in `1..=12`.
pub fn daysInMonth(year: i64, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

/// Format `epoch_sec` as UTC `YYYY-MM-DDTHH:MM:SSZ` into `buf`.
/// Years outside `0..=9999` are clamped into `0..=9999` so output length is
/// always 20 bytes.
pub fn formatRfc3339Utc(buf: *[20]u8, epoch_sec: i64) []const u8 {
    const days = @divFloor(epoch_sec, 86_400);
    const sec_of_day: u64 = @intCast(@mod(epoch_sec, 86_400));
    const civil = civilFromDays(days);
    const y: u32 = if (civil.year < 0) 0 else if (civil.year > 9999) 9999 else @intCast(civil.year);
    const hour: u32 = @intCast(sec_of_day / 3600);
    const min: u32 = @intCast((sec_of_day % 3600) / 60);
    const sec: u32 = @intCast(sec_of_day % 60);
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        y, civil.month, civil.day, hour, min, sec,
    }) catch unreachable;
}

test "civil dates round-trip across leap boundaries" {
    const samples = [_]struct { days: i64, y: i64, m: u8, d: u8 }{
        .{ .days = 0, .y = 1970, .m = 1, .d = 1 },
        .{ .days = -1, .y = 1969, .m = 12, .d = 31 },
        .{ .days = 10957, .y = 2000, .m = 1, .d = 1 },
        .{ .days = 11016, .y = 2000, .m = 2, .d = 29 },
        .{ .days = 19782, .y = 2024, .m = 2, .d = 29 },
        .{ .days = 20795, .y = 2026, .m = 12, .d = 8 },
    };
    for (samples) |s| {
        const c = civilFromDays(s.days);
        try std.testing.expectEqual(s.y, c.year);
        try std.testing.expectEqual(s.m, c.month);
        try std.testing.expectEqual(s.d, c.day);
        try std.testing.expectEqual(s.days, daysFromCivil(s.y, s.m, s.d));
    }
    try std.testing.expectEqual(@as(u8, 29), daysInMonth(2000, 2));
    try std.testing.expectEqual(@as(u8, 28), daysInMonth(1900, 2));
    try std.testing.expectEqual(@as(u8, 29), daysInMonth(2024, 2));
    try std.testing.expectEqual(@as(u8, 28), daysInMonth(2026, 2));
}

test "formatRfc3339Utc formats epoch and modern timestamps" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", formatRfc3339Utc(&buf, 0));
    try std.testing.expectEqualStrings("1969-12-31T23:59:59Z", formatRfc3339Utc(&buf, -1));
    try std.testing.expectEqualStrings("2026-12-08T16:43:05Z", formatRfc3339Utc(&buf, daysFromCivil(2026, 12, 8) * 86_400 + 16 * 3600 + 43 * 60 + 5));
    try std.testing.expect(monotonicMs() >= 0);
}
