//! Model field types and their conversion to the values drivers exchange.
//! SQLite stores Unix values in UTC and ignores leap seconds.
const std = @import("std");
pub const Decimal = @import("decimal.zig").Decimal;
pub const Blob = struct { bytes: []const u8 };
pub const Uuid = [16]u8;
pub const Date = struct { days_since_epoch: i32 };
pub const Timestamp = struct { unix_micros: i64 };
/// Raw document text. The ORM does not check syntax when writing.
pub const Json = struct {
    text: []const u8,
    pub fn parse(self: Json, comptime T: type, allocator: std.mem.Allocator) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, allocator, self.text, .{ .allocate = .alloc_always });
    }
};

pub fn scalar(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |opt| opt.child,
        else => T,
    };
}

pub const Family = enum { int, float, boolean, text, tag, uuid, blob, date, timestamp, decimal, json };

fn container(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => true,
        else => false,
    };
}

/// A custom type declares Sql, toSql and fromSql.
pub fn isCustom(comptime T: type) bool {
    if (!container(T)) return false;
    const declared = [_]bool{ @hasDecl(T, "Sql"), @hasDecl(T, "toSql"), @hasDecl(T, "fromSql") };
    const n = @as(u8, @intFromBool(declared[0])) + @intFromBool(declared[1]) + @intFromBool(declared[2]);
    if (n == 0) return false;
    if (n != 3) @compileError("custom type requires Sql, toSql and fromSql");
    if (@typeInfo(T.Sql) == .optional or (container(T.Sql) and @hasDecl(T.Sql, "Sql")) or builtin(T.Sql) == null)
        @compileError("Sql must be a built-in non-optional type");
    if (@hasDecl(T, "sql_buffer_len") and containsPointer(T)) @compileError("buffered custom type cannot hold slices");
    return true;
}

fn builtin(comptime T: type) ?Family {
    return switch (T) {
        i16, i32, i64, u8, u16, u32 => .int,
        f64 => .float,
        bool => .boolean,
        []const u8 => .text,
        Uuid => .uuid,
        Blob => .blob,
        Date => .date,
        Timestamp => .timestamp,
        Json => .json,
        else => switch (@typeInfo(T)) {
            .@"enum" => blk: {
                requireExhaustive(T);
                break :blk .tag;
            },
            .@"struct" => if (@hasDecl(T, "is_orm_decimal")) .decimal else null,
            else => null,
        },
    };
}

/// A fixed-size decimal, enum or other value classified by how it is stored.
pub fn family(comptime T: type) Family {
    const Base = if (isCustom(T)) T.Sql else T;
    return builtin(Base) orelse @compileError("unsupported field type: " ++ @typeName(T));
}

/// The value a driver binds or reads.
pub fn Encoded(comptime T: type) type {
    const Base = if (isCustom(T)) T.Sql else T;
    return switch (family(T)) {
        .int => i64,
        .text, .tag => []const u8,
        else => Base,
    };
}

pub fn Buffer(comptime T: type) type {
    return [if (isCustom(T) and @hasDecl(T, "sql_buffer_len")) T.sql_buffer_len else 0]u8;
}

/// Buffered custom types write into buf. It must outlive the binding.
pub fn encode(comptime T: type, value: T, buf: *Buffer(T)) Encoded(T) {
    if (comptime isCustom(T)) {
        const raw: T.Sql = if (comptime @hasDecl(T, "sql_buffer_len")) value.toSql(buf) else value.toSql();
        var none: [0]u8 = .{};
        return encode(T.Sql, raw, &none);
    }
    return if (comptime family(T) == .tag) @tagName(value) else value;
}

pub fn decode(comptime T: type, value: Encoded(T)) !T {
    if (comptime isCustom(T)) return T.fromSql(try decode(T.Sql, value));
    return switch (comptime family(T)) {
        .int => std.math.cast(T, value) orelse return error.IntegerOutOfRange,
        .tag => std.meta.stringToEnum(T, value) orelse return error.InvalidEnum,
        else => value,
    };
}

fn containsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| containsPointer(o.child),
        .array => |a| containsPointer(a.child),
        .@"struct", .@"union" => for (std.meta.fieldNames(T)) |name| {
            if (containsPointer(@FieldType(T, name))) break true;
        } else false,
        else => false,
    };
}

/// Whether a decoded value borrows cursor memory.
pub fn holdsSlice(comptime T: type) bool {
    return comptime containsPointer(T);
}

pub fn uses(comptime P: type, comptime wanted: Family) bool {
    return comptime blk: {
        for (.{ P.Args, P.Row }) |T| {
            if (T == void) continue;
            for (std.meta.fieldNames(T)) |name| if (family(scalar(@FieldType(T, name))) == wanted) break :blk true;
        }
        break :blk false;
    };
}

fn requireExhaustive(comptime T: type) void {
    if (@typeInfo(T).@"enum".mode != .exhaustive) @compileError("enum must be exhaustive");
}
