const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("items", struct { id: i64, label: []const u8, score: ?f64, active: bool });
pub fn main(init: std.process.Init) !void {
    var db = try orm.DuckDb.open(":memory:");
    defer db.close();
    try @import("plan_text.zig").verify(db, .duckdb);
    try @import("types.zig").verify(db, init.gpa, .duckdb);
    try foreign(db);
    var diagnostic: orm.Diagnostic = .{};
    db.diagnostic = &diagnostic;
    _ = try db.run(Items.createTable(.duckdb, .{ .primary_key = &.{.id} }), .{});
    try db.checkColumns(Items);
    const Wrong = orm.Model("items", struct { id: i64, label: []const u8, score: ?i64, active: bool });
    try std.testing.expectError(error.DeclaredTypeMismatch, db.checkColumns(Wrong));
    const Required = orm.Model("items", struct { id: i64, label: []const u8, score: f64, active: bool });
    try std.testing.expectError(error.NullabilityMismatch, db.checkColumns(Required));
    try @import("joins.zig").verify(db, init.gpa, .duckdb);
    try std.testing.expectError(error.Cancelled, db.transaction(7, cancel));
    try std.testing.expectError(error.ConstraintViolation, db.transaction(7, duplicate));
    try std.testing.expect(diagnostic.message().len != 0);
    try std.testing.expectEqual(18, diagnostic.code.?.duckdb);
    try std.testing.expectError(error.TransactionAborted, db.transaction(7, caught));
    try db.transaction(7, insert);
    try std.testing.expectEqual(1, try db.run(Items.delete(.duckdb, .id), .{7}));
    const text = "별'\x00text";
    try std.testing.expectEqual(2, try db.run(Items.insertMany(.duckdb, 2), .{ 1, text, null, true, 2, "", 3.5, false }));
    const List = Items.checkedSelect(.duckdb, "SELECT id,label,score,active FROM items ORDER BY id LIMIT ? OFFSET ?");
    {
        var rows = try db.query(List, .{ 2, 0 });
        defer rows.close();
        const first = (try rows.next()).?;
        try std.testing.expect(first.id == 1 and first.active and first.score == null);
        try std.testing.expectEqualStrings(text, first.label);
        const second = (try rows.next()).?;
        try std.testing.expect(second.score == 3.5 and !second.active and second.label.len == 0);
        try std.testing.expect(try rows.next() == null);
    }
    try std.testing.expectEqual(1, try db.run(Items.update(.duckdb, .score, .id), .{ 4.5, 1 }));
    try std.testing.expectEqual(1, try db.run(Items.delete(.duckdb, .id), .{2}));
    var rows = try db.query(Items.select(.duckdb, &.{.score}, .id), .{1});
    defer rows.close();
    try std.testing.expect((try rows.next()).?.score == 4.5);
    const Series = struct {
        pub const dialect = orm.Dialect.duckdb;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { id: i64, label: []const u8 };
        pub const sql: [:0]const u8 = "SELECT i, repeat('value', 5) FROM range(5000) t(i) ORDER BY i";
    };
    var series = try db.query(Series, .{});
    defer series.close();
    var seen: i64 = 0;
    while (try series.next()) |row| {
        try std.testing.expectEqual(seen, row.id);
        try std.testing.expectEqualStrings("valuevaluevaluevaluevalue", row.label);
        seen += 1;
    }
    try std.testing.expectEqual(5000, seen);
    try std.testing.expect(try series.next() == null);
    std.debug.print("DuckDB CRUD passed\n", .{});
}

fn Literal(comptime text: [:0]const u8, comptime T: type) type {
    return struct {
        pub const dialect = orm.Dialect.duckdb;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { v: T };
        pub const sql: [:0]const u8 = "SELECT " ++ text;
    };
}
fn literal(db: orm.DuckDb, comptime text: [:0]const u8, comptime T: type) !T {
    var rows = try db.query(Literal(text, T), .{});
    defer rows.close();
    return (try rows.next()).?.v;
}
/// Column types that the ORM reads but does not create.
fn foreign(db: orm.DuckDb) !void {
    const t = std.testing;
    const Role = @import("types.zig").Role;
    try t.expectEqual(-128, try literal(db, "CAST(-128 AS TINYINT)", i16));
    try t.expectEqual(255, try literal(db, "CAST(255 AS UTINYINT)", u8));
    try t.expectEqual(65535, try literal(db, "CAST(65535 AS USMALLINT)", i64));
    try t.expectEqual(4294967295, try literal(db, "CAST(4294967295 AS UINTEGER)", u32));
    try t.expectEqual(7, try literal(db, "CAST(7 AS UBIGINT)", i32));
    try t.expectError(error.IntegerOutOfRange, literal(db, "CAST(18446744073709551615 AS UBIGINT)", i64));
    try t.expectError(error.IntegerOutOfRange, literal(db, "CAST(256 AS INTEGER)", u8));
    try t.expectEqual(1.5, try literal(db, "CAST(1.5 AS FLOAT)", f64));
    // Each precision range has its own storage width.
    try t.expectEqual(-999, (try literal(db, "CAST(-99.9 AS DECIMAL(4,1))", orm.Decimal(38, 1))).unscaled);
    try t.expectEqual(-12345678900, (try literal(db, "CAST(-1234567.89 AS DECIMAL(9,2))", orm.Decimal(38, 4))).unscaled);
    try t.expectEqual(-123456789012345678, (try literal(db, "CAST(-1234567890123456.78 AS DECIMAL(18,2))", orm.Decimal(18, 2))).unscaled);
    const wide = std.math.maxInt(i64) * 1_000_000_007;
    try t.expectEqual(-wide, (try literal(db, std.fmt.comptimePrint("CAST(-{d} AS DECIMAL(38,0))", .{wide}), orm.Decimal(38, 0))).unscaled);
    try t.expectError(error.DecimalInexact, literal(db, "CAST(1.25 AS DECIMAL(9,2))", orm.Decimal(9, 1)));
    try t.expectEqual(0x8000_0000_0000_0000_0000_0000_0000_0001, std.mem.readInt(u128, &try literal(db, "CAST('80000000-0000-0000-0000-000000000001' AS UUID)", orm.Uuid), .big));
    try t.expectError(error.ColumnType, literal(db, "CAST('2000-01-01 00:00:00+00' AS TIMESTAMPTZ)", orm.Timestamp));
    try t.expectError(error.InvalidTimestamp, literal(db, "CAST('infinity' AS TIMESTAMP)", orm.Timestamp));
    try t.expectError(error.InvalidDate, literal(db, "CAST('-infinity' AS DATE)", orm.Date));

    _ = try db.run(Statement("CREATE TYPE duck_role AS ENUM ('admin', 'member', 'later')"), .{});
    _ = try db.run(Statement("CREATE TEMPORARY TABLE duck_enum(id BIGINT PRIMARY KEY, role duck_role)"), .{});
    const Native = orm.Model("duck_enum", struct { id: i64, role: ?Role });
    try db.checkColumns(Native);
    try t.expectEqual(3, try db.run(Native.insertMany(.duckdb, 3), .{ 1, .member, 2, null, 3, .admin }));
    {
        var rows = try db.query(Native.find(.duckdb, &.{ .id, .role }, .{ .filters = &.{.{ .field = .role }} }), .{.member});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expect(row.id == 1 and row.role == .member);
        try t.expect(try rows.next() == null);
    }
    _ = try db.run(Statement("INSERT INTO duck_enum VALUES (4, 'later')"), .{});
    var rows = try db.query(Native.select(.duckdb, &.{.role}, .id), .{4});
    defer rows.close();
    try t.expectError(error.InvalidEnum, rows.next());
}
fn Statement(comptime text: [:0]const u8) type {
    return struct {
        pub const dialect = orm.Dialect.duckdb;
        pub const Args = @Tuple(&.{});
        pub const Row = void;
        pub const sql = text;
    };
}

fn insert(db: orm.DuckDb, id: i64) !void {
    _ = try db.run(Items.insert(.duckdb), .{ id, "transaction", null, true });
}
fn cancel(db: orm.DuckDb, id: i64) !void {
    try insert(db, id);
    try std.testing.expectError(error.NestedTransaction, db.transaction(id + 1, insert));
    return error.Cancelled;
}
fn duplicate(db: orm.DuckDb, id: i64) !void {
    try insert(db, id);
    try insert(db, id);
}
fn caught(db: orm.DuckDb, id: i64) !void {
    try std.testing.expectError(error.ConstraintViolation, duplicate(db, id));
}
