const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("orm_items", struct { id: i64, name: []const u8, score: ?f64 });

fn cancel(db: orm.Postgres, id: i64) !void {
    _ = try db.run(Items.delete(.postgres, .id), .{id});
    return error.Cancelled;
}
pub fn main(init: std.process.Init) !void {
    const port = try std.fmt.parseInt(u16, init.environ_map.get("ORM_CRDB_PORT") orelse return error.MissingPort, 10);
    if (port == 0) return error.InvalidPort;
    var buf: [160]u8 = undefined;
    const config = try std.fmt.bufPrintSentinel(&buf, "hostaddr=127.0.0.1 port={d} dbname=defaultdb user=root sslmode=disable connect_timeout=3", .{port}, 0);
    const db = try orm.Postgres.open(config);
    defer db.close();
    const Enable = struct {
        pub const dialect = orm.Dialect.postgres;
        pub const Args = @Tuple(&.{});
        pub const sql: [:0]const u8 = "SET experimental_enable_temp_tables = true";
    };
    _ = try db.run(Enable, .{});
    _ = try db.run(Items.createTable(.postgres, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    try std.testing.expectEqual(2, try db.run(Items.insertMany(.postgres, 2), .{ 1, "별", null, 2, "Ada", 2.5 }));
    try std.testing.expectError(error.Cancelled, db.transaction(1, cancel));
    const Find = Items.checkedSelect(.postgres, "SELECT name, score FROM orm_items WHERE id = ?");
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        const row = (try rows.next()).?;
        try std.testing.expectEqualStrings("별", row.name);
        try std.testing.expect(row.score == null);
    }
    try std.testing.expectEqual(1, try db.run(Items.update(.postgres, .score, .id), .{ 1.25, 1 }));
    var rows = try db.query(Find, .{1});
    defer rows.close();
    try std.testing.expectEqual(@as(?f64, 1.25), (try rows.next()).?.score);
    try std.testing.expectEqual(1, try db.run(Items.delete(.postgres, .id), .{1}));
    try @import("retry.zig").verify(db, "SELECT crdb_internal.force_retry('1h'::INTERVAL)");
    std.debug.print("CockroachDB CRUD and rollback passed\n", .{});
}
