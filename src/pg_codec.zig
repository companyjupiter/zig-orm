//! PostgreSQL type OIDs and binary values, shared by libpq and the native client.
const std = @import("std");
const types = @import("types.zig");
const calendar = @import("calendar.zig");

const unix_micros_at_2000 = 946_684_800_000_000;
const unix_days_at_2000 = 10_957;
/// The first OID available to user-defined types, such as enums.
const first_user_oid = 16384;

/// Zero lets the server infer the type from the target column. Enums need it to
/// reach native enum columns, timestamps to avoid a session time zone conversion.
pub fn parameterOid(comptime T: type) u32 {
    return switch (comptime types.family(T)) {
        .int => 20,
        .float => 701,
        .boolean => 16,
        .text => 25,
        .blob => 17,
        .uuid => 2950,
        .date => 1082,
        .decimal => 1700,
        // Assigning json to a jsonb column converts it.
        .json => 114,
        .tag, .timestamp => 0,
    };
}

/// Values without a declared type travel as text. A column of another type would
/// reinterpret their binary form instead of rejecting it. libpq ignores the length
/// of text values, so those must end with a zero byte.
pub fn parameterFormat(comptime T: type) u16 {
    return if (parameterOid(T) == 0) 0 else 1;
}

pub fn accepts(comptime T: type, oid: u32) bool {
    return switch (comptime types.family(T)) {
        .int => oid == 20 or oid == 21 or oid == 23,
        .float => oid == 700 or oid == 701,
        .boolean => oid == 16,
        .text => isText(oid),
        .tag => isText(oid) or oid >= first_user_oid,
        .blob => oid == 17,
        .uuid => oid == 2950,
        .date => oid == 1082,
        .timestamp => oid == 1114 or oid == 1184,
        .decimal => oid == 1700,
        .json => oid == 114 or oid == 3802,
    };
}

fn isText(oid: u32) bool {
    return oid == 25 or oid == 1042 or oid == 1043;
}

/// Space for one encoded value. Text and bytes are borrowed instead.
pub fn Scratch(comptime T: type) type {
    return [
        switch (types.family(T)) {
            .int, .float => 8,
            .timestamp => 40,
            .boolean => 1,
            .date => 4,
            .uuid => 16,
            .decimal => 32,
            .text, .tag, .blob, .json => 0,
        }
    ]u8;
}

/// Holds one argument's wire bytes and its custom conversion until execution.
pub fn Slot(comptime T: type) type {
    return struct { scratch: Scratch(T), buffer: types.Buffer(T) };
}

/// One slot per argument, so large batches use only the space they need.
pub fn Slots(comptime Args: type) type {
    @setEvalBranchQuota(types.branches(Args));
    const names = std.meta.fieldNames(Args);
    var list: [names.len]type = undefined;
    for (names, 0..) |name, i| list[i] = Slot(types.scalar(@FieldType(Args, name)));
    return @Tuple(&list);
}

pub fn encode(comptime T: type, value: T, slot: *Slot(T)) ![]const u8 {
    return write(T, types.encode(T, value, &slot.buffer), &slot.scratch);
}

pub fn write(comptime T: type, value: types.Encoded(T), scratch: *Scratch(T)) ![]const u8 {
    switch (comptime types.family(T)) {
        .int => std.mem.writeInt(i64, scratch, value, .big),
        .float => std.mem.writeInt(u64, scratch, @bitCast(value), .big),
        .boolean => scratch[0] = @intFromBool(value),
        .uuid => scratch.* = value,
        .date => {
            const days = std.math.sub(i32, value.days_since_epoch, unix_days_at_2000) catch return error.InvalidDate;
            std.mem.writeInt(i32, scratch, days, .big);
        },
        .timestamp => {
            // 4714-11-24 BC is the first instant PostgreSQL can store.
            if (value.unix_micros < -210_866_803_200_000_000) return error.InvalidTimestamp;
            const v = calendar.split(value.unix_micros);
            // Year 0 is 1 BC. Leading four-digit years parse the same under any DateStyle.
            const bc = v.date.year <= 0;
            const year: u32 = @abs(if (bc) 1 - v.date.year else v.date.year);
            return std.fmt.bufPrintSentinel(scratch, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}+00{s}", .{ year, v.date.month, v.date.day, v.hour, v.minute, v.second, v.micros, if (bc) " BC" else "" }, 0) catch unreachable;
        },
        .decimal => return writeNumeric(types.Encoded(T), value, scratch),
        .text => return checkText(value),
        // Tag names are zero terminated.
        .tag => return value,
        .json => return checkText(value.text),
        .blob => return value.bytes,
    }
    return scratch;
}

fn checkText(text: []const u8) error{InvalidText}![]const u8 {
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidText;
    return text;
}

/// Borrows text and bytes from the message.
pub fn read(comptime T: type, oid: u32, bytes: []const u8) !types.Encoded(T) {
    switch (comptime types.family(T)) {
        .int => return switch (oid) {
            21 => try fixed(i16, bytes),
            23 => try fixed(i32, bytes),
            else => try fixed(i64, bytes),
        },
        .float => return if (oid == 700) @as(f32, @bitCast(try fixed(u32, bytes))) else @bitCast(try fixed(u64, bytes)),
        .boolean => return switch (try fixed(u8, bytes)) {
            0 => false,
            1 => true,
            else => error.ColumnType,
        },
        .text, .tag => return bytes,
        .blob => return .{ .bytes = bytes },
        .uuid => return if (bytes.len == 16) bytes[0..16].* else error.ColumnType,
        .date => {
            const days = try fixed(i32, bytes);
            // The extreme values mean infinity.
            if (days == std.math.minInt(i32) or days == std.math.maxInt(i32)) return error.InvalidDate;
            return .{ .days_since_epoch = std.math.add(i32, days, unix_days_at_2000) catch return error.InvalidDate };
        },
        .timestamp => {
            const micros = try fixed(i64, bytes);
            if (micros == std.math.minInt(i64) or micros == std.math.maxInt(i64)) return error.InvalidTimestamp;
            return .{ .unix_micros = std.math.add(i64, micros, unix_micros_at_2000) catch return error.InvalidTimestamp };
        },
        .decimal => return readNumeric(types.Encoded(T), bytes),
        .json => {
            if (oid != 3802) return .{ .text = bytes };
            if (bytes.len == 0 or bytes[0] != 1) return error.ColumnType;
            return .{ .text = bytes[1..] };
        },
    }
}

fn fixed(comptime I: type, bytes: []const u8) error{ColumnType}!I {
    if (bytes.len != @sizeOf(I)) return error.ColumnType;
    return std.mem.readInt(I, bytes[0..@sizeOf(I)], .big);
}

// Numeric: digit count, weight of the first group, sign and display scale,
// followed by base-10000 groups aligned to the decimal point.
fn writeNumeric(comptime D: type, value: D, out: *[32]u8) ![]const u8 {
    try value.check();
    var rest = @abs(value.unscaled);
    var groups: [11]u16 = undefined; // least significant first
    var n: usize = 0;
    const partial = D.scale % 4;
    if (partial != 0) {
        const unit: u128 = @intCast(comptime power(partial));
        groups[0] = @intCast(rest % unit * (10_000 / unit));
        rest /= unit;
        n = 1;
    }
    while (rest != 0) : (n += 1) {
        groups[n] = @intCast(rest % 10_000);
        rest /= 10_000;
    }
    const fraction = (D.scale + 3) / 4;
    var low: usize = 0;
    while (low < n and groups[low] == 0) low += 1;
    var high = n;
    while (high > low and groups[high - 1] == 0) high -= 1;
    const count = high - low;
    const weight: i16 = if (count == 0) 0 else @as(i16, @intCast(high)) - fraction - 1;
    std.mem.writeInt(u16, out[0..2], @intCast(count), .big);
    std.mem.writeInt(i16, out[2..4], weight, .big);
    std.mem.writeInt(u16, out[4..6], if (value.unscaled < 0) 0x4000 else 0, .big);
    std.mem.writeInt(u16, out[6..8], D.scale, .big);
    for (0..count) |i| std.mem.writeInt(u16, out[8 + 2 * i ..][0..2], groups[high - 1 - i], .big);
    return out[0 .. 8 + 2 * count];
}

fn readNumeric(comptime D: type, bytes: []const u8) !D {
    if (bytes.len < 8) return error.ColumnType;
    const sign = std.mem.readInt(u16, bytes[4..6], .big);
    if (sign != 0 and sign != 0x4000) return error.InvalidDecimal;
    var count: usize = std.mem.readInt(u16, bytes[0..2], .big);
    if (bytes.len != 8 + 2 * count) return error.ColumnType;
    const weight: i32 = std.mem.readInt(i16, bytes[2..4], .big);
    while (count > 0 and std.mem.readInt(u16, bytes[6 + 2 * count ..][0..2], .big) == 0) count -= 1;
    if (count == 0) return .{ .unscaled = 0 };
    var value: i128 = 0;
    // Decimal digits after the point. Negative means trailing integer zeros.
    var digits: i32 = (@as(i32, @intCast(count)) - 1 - weight) * 4;
    for (0..count) |i| {
        var group: i128 = std.mem.readInt(u16, bytes[8 + 2 * i ..][0..2], .big);
        if (group > 9999) return error.ColumnType;
        var unit: i128 = 10_000;
        // Drop padding zeros so 38 significant digits always fit.
        if (i == count - 1) while (@rem(group, 10) == 0) {
            group = @divExact(group, 10);
            unit = @divExact(unit, 10);
            digits -= 1;
        };
        value = std.math.mul(i128, value, unit) catch return error.DecimalOverflow;
        value = std.math.add(i128, value, group) catch return error.DecimalOverflow;
    }
    if (digits < 0) {
        if (digits < -38) return error.DecimalOverflow;
        value = std.math.mul(i128, value, power(@intCast(-digits))) catch return error.DecimalOverflow;
        digits = 0;
    }
    const scale = std.math.cast(u16, digits) orelse return error.DecimalInexact;
    return D.fromScaled(if (sign == 0) value else -value, scale);
}
const power = @import("decimal.zig").power;

const t = std.testing;
fn roundTrip(comptime T: type, value: T, id: u32) !void {
    var scratch: Scratch(T) = undefined;
    var none: types.Buffer(T) = undefined;
    const bytes = try write(T, types.encode(T, value, &none), &scratch);
    try t.expectEqualDeep(value, try types.decode(T, try read(T, id, bytes)));
}
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

test "numeric uses base 10000 groups" {
    const D = types.Decimal(10, 2);
    var scratch: Scratch(D) = undefined;
    try t.expectEqualSlices(u8, &hex("00030001000000020001" ++ "09291a2c"), try write(D, .{ .unscaled = 1234567 }, &scratch));
    try t.expectEqualSlices(u8, &hex("0000000000000002"), try write(D, .{ .unscaled = 0 }, &scratch));
    try t.expectError(error.DecimalOverflow, write(D, .{ .unscaled = 10_000_000_000 }, &scratch));
    inline for (.{ types.Decimal(10, 2), types.Decimal(38, 0), types.Decimal(38, 4), types.Decimal(38, 5), types.Decimal(38, 7), types.Decimal(38, 38), types.Decimal(1, 1) }) |T| {
        const max = @import("decimal.zig").power(T.precision) - 1;
        for ([_]i128{ 0, 1, -1, 9, max, -max, @divTrunc(max, 10), @divTrunc(max, 3) }) |n| try roundTrip(T, .{ .unscaled = n }, 1700);
    }
    const Wide = types.Decimal(38, 4);
    for ([_]i128{ 1, 10_000, 100_000_000, 99_990_000, 10_001 }) |n| try roundTrip(Wide, .{ .unscaled = n }, 1700);
}

test "numeric rejects special and malformed values" {
    const D = types.Decimal(10, 2);
    // NaN, infinity and negative infinity.
    inline for (.{ "00000000c0000000", "00000000d0000000", "00000000f0000000" }) |bad| try t.expectError(error.InvalidDecimal, read(D, 1700, &hex(bad)));
    // 0.005 needs three decimals.
    try t.expectError(error.DecimalInexact, read(D, 1700, &hex("0001ffff000000030032")));
    // 10^8 needs nine integer digits.
    try t.expectError(error.DecimalOverflow, read(D, 1700, &hex("00010002000000000001")));
    try t.expectError(error.DecimalOverflow, read(D, 1700, &hex("00017fff000000000001")));
    try t.expectError(error.DecimalInexact, read(D, 1700, &hex("00018000000000000001")));
    // A digit above 9999, a missing digit and a short header.
    inline for (.{ "0001000000000000ffff", "0002000000000000" ++ "0001", "0000" }) |bad| try t.expectError(error.ColumnType, read(D, 1700, &hex(bad)));
}

test "dates and timestamps cross both epochs" {
    for ([_]i64{ 0, -1, 1, 946_684_799_999_999, 946_684_800_000_000, 253_402_300_799_999_999 }) |n| {
        var wire: [8]u8 = undefined;
        std.mem.writeInt(i64, &wire, n - unix_micros_at_2000, .big);
        inline for (.{ 1184, 1114 }) |id| try t.expectEqual(n, (try read(types.Timestamp, id, &wire)).unix_micros);
    }
    for ([_]i32{ 0, -1, 10_956, 10_957, -354_285, 2_932_896 }) |n| try roundTrip(types.Date, .{ .days_since_epoch = n }, 1082);
    inline for (.{ "7fffffffffffffff", "8000000000000000" }) |bad| try t.expectError(error.InvalidTimestamp, read(types.Timestamp, 1184, &hex(bad)));
    inline for (.{ "7fffffff", "80000000" }) |bad| try t.expectError(error.InvalidDate, read(types.Date, 1082, &hex(bad)));
    var scratch: Scratch(types.Timestamp) = undefined;
    try t.expectError(error.InvalidTimestamp, write(types.Timestamp, .{ .unix_micros = std.math.minInt(i64) }, &scratch));
    inline for (.{ -1, 0, 253_402_300_800_000_000, -62_135_596_800_000_001 }, .{ "1969-12-31 23:59:59.999999+00", "1970-01-01 00:00:00.000000+00", "10000-01-01 00:00:00.000000+00", "0001-12-31 23:59:59.999999+00 BC" }) |n, text| {
        const bytes = try write(types.Timestamp, .{ .unix_micros = n }, &scratch);
        try t.expectEqualStrings(text, bytes);
        try t.expectEqual(0, bytes.ptr[bytes.len]);
    }
    var small: Scratch(types.Date) = undefined;
    try t.expectError(error.InvalidDate, write(types.Date, .{ .days_since_epoch = std.math.minInt(i32) }, &small));
}

test "integers and floats widen from every server width" {
    try t.expectEqual(-2, try read(i64, 21, &hex("fffe")));
    try t.expectEqual(-2, try read(i64, 23, &hex("fffffffe")));
    try t.expectEqual(-2, try read(i64, 20, &hex("fffffffffffffffe")));
    try t.expectEqual(1.5, try read(f64, 700, &hex("3fc00000")));
    try t.expectError(error.ColumnType, read(i64, 23, &hex("fffe")));
    try roundTrip(u32, std.math.maxInt(u32), 20);
    try roundTrip(bool, true, 16);
    try t.expectError(error.ColumnType, read(bool, 16, &hex("02")));
}

test "text, uuid and json check their framing" {
    try roundTrip(types.Uuid, "0123456789abcdef".*, 2950);
    try t.expectError(error.ColumnType, read(types.Uuid, 2950, "short"));
    try t.expectEqualStrings("{}", (try read(types.Json, 114, "{}")).text);
    try t.expectEqualStrings("{}", (try read(types.Json, 3802, "\x01{}")).text);
    try t.expectError(error.ColumnType, read(types.Json, 3802, "\x02{}"));
    try t.expectError(error.ColumnType, read(types.Json, 3802, ""));
    var none: [0]u8 = .{};
    try t.expectError(error.InvalidText, write([]const u8, "a\x00b", &none));
    try t.expectEqualStrings("a\x00b", try write(types.Blob, .{ .bytes = "a\x00b" }, &none));
}

test "columns are accepted by OID" {
    const Role = enum { admin };
    try t.expect(accepts(i64, 23) and accepts(i16, 20) and !accepts(i64, 1700));
    try t.expect(accepts(Role, 25) and accepts(Role, 16384) and !accepts(Role, 20));
    try t.expect(accepts([]const u8, 1042) and !accepts([]const u8, 16384));
    try t.expect(accepts(types.Timestamp, 1114) and accepts(types.Timestamp, 1184) and !accepts(types.Timestamp, 1082));
    // The server infers these from the target column, so they must be text.
    inline for (.{ Role, types.Timestamp }) |T| try t.expect(parameterOid(T) == 0 and parameterFormat(T) == 0);
    try t.expect(parameterOid(types.Json) == 114 and parameterFormat(types.Json) == 1);
}
