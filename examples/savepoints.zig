const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("savepoint_items", struct { id: i64 });

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    const Db = @TypeOf(db);
    const Work = struct {
        fn insert(tx: Db, id: i64) !void {
            _ = try tx.run(Items.insert(d), .{id});
        }
        fn attempt(tx: Db, _: void) !void {
            try insert(tx, 2);
            try insert(tx, 1);
        }
        fn outer(tx: Db, _: void) !void {
            try insert(tx, 1);
            tx.savepoint("retryable", {}, attempt) catch |err| switch (err) {
                error.UniqueViolation => {},
                else => return err,
            };
            try tx.savepoint("retained", @as(i64, 3), insert);
        }
    };
    _ = try db.run(Items.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    try std.testing.expectError(error.TransactionRequired, db.savepoint("outside", @as(i64, 9), Work.insert));
    try db.transaction({}, Work.outer);
    var rows = try db.query(Items.find(d, &.{.id}, .{ .order_by = .id }), .{});
    defer rows.close();
    try std.testing.expectEqual(1, (try rows.next()).?.id);
    try std.testing.expectEqual(3, (try rows.next()).?.id);
    try std.testing.expect(try rows.next() == null);
}
