//! Shared behavior for the SQLite, PostgreSQL, DuckDB and MySQL-family C drivers.
const std = @import("std");
const orm = @import("orm");

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    const t = std.testing;
    const Records = orm.Model("orm_contract", struct { id: i64, label: ?[]const u8 });
    _ = try db.run(Records.createTable(d, .{ .temporary = true }), .{});
    const Find = Records.select(d, &.{.label}, .id);
    {
        var empty = try db.query(Find, .{1});
        defer empty.close();
        try t.expect(try empty.next() == null);
        try t.expect(try empty.next() == null);
    }
    _ = try db.run(Records.insert(d), .{ 1, null });
    _ = try db.run(Records.insert(d), .{ 2, "original" });
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        try t.expect((try rows.next()).?.label == null);
        try t.expect(try rows.next() == null);
        try t.expect(try rows.next() == null);
    }
    var owned = try db.fetchOne(std.heap.page_allocator, Find, .{2});
    defer owned.deinit();
    _ = try db.run(Records.update(d, .label, .id), .{ "updated", 2 });
    try t.expectEqualStrings("original", owned.first().?.label.?);
    const Rollback = struct {
        fn cancel(tx: @TypeOf(db), _: void) !void {
            _ = try tx.run(Records.delete(d, .id), .{2});
            return error.Cancelled;
        }
    };
    try t.expectError(error.Cancelled, db.transaction({}, Rollback.cancel));
    var statement = try db.prepareRead(Find);
    defer statement.close();
    for (0..2) |_| {
        var rows = try statement.query(.{2});
        defer rows.close();
        try t.expectEqualStrings("updated", (try rows.next()).?.label.?);
    }
}
