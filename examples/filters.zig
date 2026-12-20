const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT,age INTEGER)");
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada", 36 });
    _ = try db.run(Users.insert(.sqlite), .{ 2, "Grace", 45 });
    const Adults = Users.find(.sqlite, &.{.name}, .{
        .filters = &.{
            .{ .field = .age, .op = .gte },
            .{ .field = .id, .op = .gt },
        },
        .order_by = .age,
        .direction = .desc,
        .limit = 1,
    });
    var rows = try db.query(Adults, .{ 18, 0 });
    defer rows.close();
    while (try rows.next()) |row| std.debug.print("Oldest adult: {s}\n", .{row.name});
}
