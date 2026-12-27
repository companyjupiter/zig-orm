//! Explicit client-side SELECT plans for AWS Emulator's SQLite-backed SQL plane.
//! Never selected implicitly by a production driver.
const std = @import("std");
const orm = @import("root.zig");
const types = @import("types.zig");
fn literal(w: *std.Io.Writer, x: anytype) !void {
    const T = @TypeOf(x);
    if (@typeInfo(T) == .optional) {
        if (x) |v| return literal(w, v);
        return w.writeAll("NULL");
    }
    const Stored = types.Encoded(T);
    if (T != Stored) {
        var none: types.Buffer(T) = undefined;
        return literal(w, types.encode(T, x, &none));
    }
    switch (T) {
        i64 => try w.print("{d}", .{x}),
        bool => try w.writeByte(if (x) '1' else '0'),
        f64 => {
            if (!std.math.isFinite(x)) return error.InvalidValue;
            try w.print("{d}", .{x});
        },
        []const u8 => try w.print("CAST(X'{x}' AS TEXT)", .{x}),
        else => @compileError("unsupported emulator parameter"),
    }
}
fn render(comptime P: type, args: P.Args, buf: []u8) ![:0]const u8 {
    @setEvalBranchQuota(types.branches(P.Args));
    if (!std.mem.startsWith(u8, P.sql, "SELECT ") or std.mem.findAny(u8, P.sql, ";\x00'\\") != null or std.mem.find(u8, P.sql, "--") != null or std.mem.find(u8, P.sql, "/*") != null) return error.InvalidPlan;
    var w = std.Io.Writer.fixed(buf);
    var rest: []const u8 = P.sql;
    inline for (comptime std.meta.fieldNames(P.Args), 0..) |name, i| {
        const marker = if (P.dialect == .postgres) std.fmt.comptimePrint("${d}", .{i + 1}) else "?";
        const at = std.mem.findScalar(u8, rest, marker[0]) orelse return error.InvalidPlan;
        if (!std.mem.startsWith(u8, rest[at..], marker)) return error.InvalidPlan;
        try w.writeAll(rest[0..at]);
        try literal(&w, @field(args, name));
        rest = rest[at + marker.len ..];
        if (rest.len > 0 and std.ascii.isDigit(rest[0])) return error.InvalidPlan;
    }
    if (std.mem.findAny(u8, rest, "$?") != null) return error.InvalidPlan;
    try w.writeAll(rest);
    try w.writeByte(0);
    return buf[0 .. w.end - 1 :0];
}
pub fn prepare(db: anytype, comptime P: type) Plan(@TypeOf(db), P) {
    return .{ .db = db };
}
fn Plan(comptime Db: type, comptime P: type) type {
    if ((Db == orm.Postgres and P.dialect != .postgres) or (Db == orm.MySql and P.dialect != .mysql)) @compileError("wrong emulator dialect");
    return struct {
        db: Db,
        pub fn fetchInto(self: @This(), args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
            var buf: [32768]u8 = undefined;
            return self.db.emulatorRead(try render(P, args, &buf), P.Row, rows, text);
        }
    };
}
pub fn decode(comptime T: type, maybe: ?[]const u8, text: *[]u8) !T {
    if (@typeInfo(T) == .optional) {
        if (maybe == null) return null;
        return try decode(@typeInfo(T).optional.child, maybe, text);
    }
    const v = maybe orelse return error.UnexpectedNull;
    const Stored = types.Encoded(T);
    // Values without slices need no caller storage.
    if (Stored == []const u8 and T != Stored and !types.holdsSlice(T)) return types.decode(T, v);
    if (T != Stored) return types.decode(T, try decode(Stored, v, text));
    return switch (T) {
        i64 => try std.fmt.parseInt(i64, v, 10),
        f64 => try std.fmt.parseFloat(f64, v),
        bool => if (std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "t")) true else if (std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "f")) false else error.ColumnType,
        []const u8 => blk: {
            if (v.len > text.len) return error.TextBufferTooSmall;
            const out = text.*[0..v.len];
            @memcpy(out, v);
            text.* = text.*[v.len..];
            break :blk out;
        },
        else => @compileError("unsupported emulator field"),
    };
}
test "emulator renders typed parameters without SQL delimiters from text" {
    const P = struct {
        pub const dialect = orm.Dialect.postgres;
        pub const Args = @Tuple(&.{ i64, []const u8, ?bool });
        pub const sql = "SELECT $1, $2, $3";
    };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("SELECT -4, CAST(X'273b2d2d' AS TEXT), NULL", try render(P, .{ -4, "';--", null }, &buf));
}

test "emulator supports integers and enums" {
    const Role = enum { admin, member };
    const P = struct {
        pub const dialect = orm.Dialect.mysql;
        pub const Args = @Tuple(&.{ i16, ?Role });
        pub const sql = "SELECT ?, ?";
    };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("SELECT -4, CAST(X'6d656d626572' AS TEXT)", try render(P, .{ -4, .member }, &buf));
    var text: []u8 = &.{};
    try std.testing.expectEqual(200, try decode(u8, "200", &text));
    try std.testing.expectError(error.IntegerOutOfRange, decode(u8, "256", &text));
    try std.testing.expectEqual(Role.admin, (try decode(?Role, "admin", &text)).?);
    try std.testing.expectError(error.InvalidEnum, decode(Role, "owner", &text));
}
