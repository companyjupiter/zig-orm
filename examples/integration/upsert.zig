const std = @import("std");
const orm = @import("orm");
const Stock = orm.Model("stock", struct { shop: i64, item: i64, label: []const u8, qty: ?i64 });

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    _ = try db.run(Stock.createTable(d, .{ .temporary = true, .primary_key = &.{ .shop, .item } }), .{});
    _ = try db.run(Stock.insert(d), .{ 1, 7, "original", 10 });
    const batch = [_]Stock.Row{
        .{ .shop = 1, .item = 7, .label = "ignored", .qty = null },
        .{ .shop = 2, .item = 7, .label = "new", .qty = 15 },
    };
    if (d == .mysql or d == .mariadb) {
        const Save = Stock.onDuplicateMany(d, batch.len, &.{.qty});
        try std.testing.expectEqual(3, try db.run(Save, Stock.batchArgs(batch.len, &batch)));
        try std.testing.expectEqual(4, try db.run(Save, .{ 1, 7, "keep", 31, 2, 7, "keep", 32 }));
        {
            var changed = try db.query(Stock.find(d, &.{.qty}, .{ .order_by = .shop }), .{});
            defer changed.close();
            try std.testing.expect((try changed.next()).?.qty == 31);
            try std.testing.expect((try changed.next()).?.qty == 32);
        }
        _ = try db.run(Save, Stock.batchArgs(batch.len, &batch));
    } else {
        const Save = Stock.onConflictMany(d, batch.len, &.{ .shop, .item }, &.{.qty});
        try std.testing.expectEqual(2, try db.run(Save, Stock.batchArgs(batch.len, &batch)));
        const Skip = Stock.onConflictMany(d, 2, &.{ .shop, .item }, &.{});
        try std.testing.expectEqual(0, try db.run(Skip, .{ 1, 7, "changed", 42, 2, 7, "changed", 43 }));
    }
    var rows = try db.query(Stock.find(d, &.{ .label, .qty }, .{ .order_by = .shop }), .{});
    defer rows.close();
    const first = (try rows.next()).?;
    try std.testing.expect(first.qty == null);
    try std.testing.expectEqualStrings("original", first.label);
    const second = (try rows.next()).?;
    try std.testing.expect(second.qty == 15);
    try std.testing.expectEqualStrings("new", second.label);
    try std.testing.expect(try rows.next() == null);
}
