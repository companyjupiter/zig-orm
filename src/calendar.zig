//! Proleptic Gregorian dates and days since 1970-01-01.
const std = @import("std");
pub const Civil = struct { year: i32, month: u8, day: u8 };

/// Shift years to start in March so the leap day ends each 400-year era.
pub fn fromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = @intCast(yoe + era * 400 + @intFromBool(month <= 2)),
        .month = @intCast(month),
        .day = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1),
    };
}

pub fn toDays(c: Civil) error{InvalidDate}!i64 {
    if (c.month < 1 or c.month > 12 or c.day < 1) return error.InvalidDate;
    const leap = @mod(c.year, 4) == 0 and (@mod(c.year, 100) != 0 or @mod(c.year, 400) == 0);
    const lengths = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (c.day > lengths[c.month - 1]) return error.InvalidDate;
    const month: i64 = c.month;
    const y = @as(i64, c.year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + c.day - 1;
    return era * 146097 + yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy - 719468;
}

/// A UTC instant as the calendar fields that MySQL-family drivers exchange.
pub const Instant = struct { date: Civil, hour: u8 = 0, minute: u8 = 0, second: u8 = 0, micros: u32 = 0 };

const micros_per_day = 86_400_000_000;

pub fn split(unix_micros: i64) Instant {
    // Floor so instants before 1970 stay on their own day.
    const rest: u64 = @intCast(@mod(unix_micros, micros_per_day));
    const seconds = rest / 1_000_000;
    return .{
        .date = fromDays(@divFloor(unix_micros, micros_per_day)),
        .hour = @intCast(seconds / 3600),
        .minute = @intCast(seconds / 60 % 60),
        .second = @intCast(seconds % 60),
        .micros = @intCast(rest % 1_000_000),
    };
}

pub fn join(v: Instant) error{InvalidTimestamp}!i64 {
    if (v.hour > 23 or v.minute > 59 or v.second > 59 or v.micros > 999_999) return error.InvalidTimestamp;
    const days = toDays(v.date) catch return error.InvalidTimestamp;
    const seconds = (@as(i64, v.hour) * 60 + v.minute) * 60 + v.second;
    // The first representable day starts below minInt, so add in a wider type.
    return std.math.cast(i64, @as(i128, days) * micros_per_day + seconds * 1_000_000 + v.micros) orelse error.InvalidTimestamp;
}

/// MySQL-family dates have four-digit years.
pub fn serverYear(date: Civil) error{InvalidDate}!u16 {
    if (date.year < 0 or date.year > 9999) return error.InvalidDate;
    return @intCast(date.year);
}
