const std = @import("std");
const orm = @import("orm");

/// A NUL in the SQL template must never turn a conditional delete into a full delete.
pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    try @import("contract.zig").verify(db, d);
    if (d == .postgres or d == .duckdb) {
        const NullRow = struct {
            pub const dialect = d;
            pub const sql: [:0]const u8 = "SELECT CAST(NULL AS BIGINT) AS id";
            pub const Args = @Tuple(&.{});
            pub const Row = struct { id: i64 };
        };
        var cursor = try db.query(NullRow, .{});
        defer cursor.close();
        try std.testing.expectError(error.UnexpectedNull, cursor.next());
        try std.testing.expect(try cursor.next() == null);
    }
    const Probe = orm.Model("orm_plan_probe", struct { id: i64 });
    _ = try db.run(Probe.createTable(d, .{ .temporary = true }), .{});
    _ = try db.run(Probe.insert(d), .{1});
    const Write = struct {
        pub const dialect = d;
        pub const Args = @Tuple(&.{});
        pub const Row = void;
        pub const sql: [:0]const u8 = "DELETE FROM orm_plan_probe\x00 WHERE id = 2";
    };
    try std.testing.expectError(error.InvalidSql, db.run(Write, .{}));
    const Read = struct {
        pub const dialect = d;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { id: i64 };
        pub const sql: [:0]const u8 = "SELECT id FROM orm_plan_probe\x00 WHERE id = 2";
    };
    try std.testing.expectError(error.InvalidSql, db.query(Read, .{}));
    try std.testing.expectError(error.InvalidSql, db.prepareRead(Read));
    const Comment = struct {
        pub const dialect = d;
        pub const Args = Read.Args;
        pub const Row = Read.Row;
        pub const sql: [:0]const u8 = "SELECT id FROM orm_plan_probe /*\x00*/";
    };
    try std.testing.expectError(error.InvalidSql, db.prepareRead(Comment));
    if (d == .postgres) {
        var clean = false;
        try std.testing.expectError(error.InvalidSql, db.fetchAndReset(std.heap.page_allocator, Read, .{}, &clean));
        try std.testing.expect(!clean);
    }
    var rows = try db.query(Probe.count(d, .{}), .{});
    defer rows.close();
    try std.testing.expectEqual(1, (try rows.next()).?.total);
}
