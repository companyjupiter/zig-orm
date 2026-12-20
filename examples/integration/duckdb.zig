const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("items", struct { id: i64, label: []const u8, score: ?f64, active: bool });
pub fn main(init: std.process.Init) !void {
    var db = try orm.DuckDb.open(":memory:");
    defer db.close();
    try @import("plan_text.zig").verify(db, .duckdb);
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
