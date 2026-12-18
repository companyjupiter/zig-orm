const std = @import("std");
const orm = @import("orm");
const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });
pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try @import("joins.zig").verify(db, .sqlite);
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER)");
    // Custom plans accept one statement. A trailing command rejects the entire plan.
    const InvalidBatch = struct {
        pub const Args = @Tuple(&.{});
        pub const sql = "INSERT INTO users VALUES(1,'first',NULL); DELETE FROM users";
    };
    try std.testing.expectError(error.MultipleStatements, db.run(InvalidBatch, .{}));
    try std.testing.expectEqual(1, try db.run(Users.insert(.sqlite), .{ 1, "Ada", null }));
    const ByName = Users.createIndex(.sqlite, "users_by_name", &.{.{ .field = .name }}, .{});
    try std.testing.expectEqual(0, try db.run(ByName, .{}));
    try @import("totals.zig").verify(db, .sqlite, Users);
    _ = try db.run(Users.onConflict(.sqlite, &.{.id}, &.{.age}), .{ 1, "ignored", 36 });
    {
        const Find = Users.select(.sqlite, &.{ .name, .age }, .id);
        var rows = try db.query(Find, .{1});
        defer rows.close();
        while (try rows.next()) |user| std.debug.print("{s} age {?d}\n", .{ user.name, user.age });
    }
    _ = try db.run(Users.delete(.sqlite, .id), .{1});
    std.debug.print("{s}\n", .{Users.select(.postgres, &.{.name}, .id).sql});
}
