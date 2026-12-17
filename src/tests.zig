const std = @import("std");
const orm = @import("root.zig");
const U = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });
const t = std.testing;
test "dialect quoting and parameter order" {
    try t.expectEqualStrings("UPDATE \"users\" SET \"name\" = $1 WHERE \"id\" = $2", U.update(.postgres, .name, .id).sql);
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| try t.expectEqualStrings("SELECT `name` FROM `users` WHERE `id` = ?", U.select(d, &.{.name}, .id).sql);
}
test "bound text, null projection, update and delete" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT NOT NULL,age INTEGER)");
    const hostile = "O'Brien'); DROP TABLE users;--";
    try t.expectEqual(@as(usize, 1), try db.run(U.insert(.sqlite), .{ 1, hostile, null }));
    const Find = U.select(.sqlite, &.{ .age, .name }, .id);
    try t.expect(!@hasField(Find.Row, "id"));
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqualStrings(hostile, row.name);
        try t.expect(row.age == null);
        try t.expect(try rows.next() == null);
    }
    try t.expectEqual(@as(usize, 1), try db.run(U.update(.sqlite, .age, .id), .{ 42, 1 }));
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        try t.expectEqual(@as(?i64, 42), (try rows.next()).?.age);
    }
    try t.expectEqual(@as(usize, 1), try db.run(U.delete(.sqlite, .id), .{1}));
    try t.expectEqual(@as(usize, 0), try db.run(U.delete(.sqlite, .id), .{1}));
}

test "null predicates skip slots and OR returns the highest matching id" {
    const options = U.Options{ .filters = &.{ .{ .field = .id, .op = .lt }, .{ .field = .age, .op = .is_null }, .{ .field = .age, .op = .gte } }, .combine = .any, .order_by = .id, .direction = .desc, .limit = 1 };
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"id\" < $1 OR \"age\" IS NULL OR \"age\" >= $2 ORDER BY \"id\" DESC LIMIT 1", U.find(.postgres, &.{.id}, options).sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER); INSERT INTO users VALUES(1,'a',45),(2,'b',NULL),(3,'c',12)");
    var rows = try db.query(U.find(.sqlite, &.{.id}, options), .{ 2, 40 });
    defer rows.close();
    try t.expectEqual(@as(i64, 2), (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
}
